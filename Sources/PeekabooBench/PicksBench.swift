import Foundation
import Metal
import PeekabooCore

/// `peekaboo-bench picks [folder] [--files N]`
///
/// The cost of the picks (#76) on a folder: reading which files carry the Pick tag (off the main thread, at the utility
/// QoS the viewer reads them at; first and warm reads, and the re-read after a rescan, which reads only new and changed
/// files), the main-thread cost of entering and leaving the picks-only view (finding the picks, the pipeline's
/// `setFiles`, putting the view back into the folder) and other filters (#98), also on a pipeline that has swept as the
/// viewer's does, of a photo leaving a filtered set as the user moves on, of taking a selection of every photo along to
/// a new set (#115), and of dropping a replaced listing, and, on a folder of photos, how long after the view (or the
/// filter Yellow) ends the photo next to the one on screen is sharp again (the view's browsing set is the picks: the
/// pipeline sets the others aside, #149, and before that let them go), after a short and a long look at the photo.
/// Without a folder, `--files N` (default 5000) empty files in a temporary directory, one in 50 tagged Pick. A folder
/// is only read: its tags are never written.
func runPicksBench(_ args: ArraySlice<String>) throws {
    var folder: URL?
    var count = 5000
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--files": count = Int(it.next() ?? "") ?? count
        default: folder = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath, isDirectory: true)
        }
    }
    var temporary: URL?
    defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
    if folder == nil {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-picks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tag = try PropertyListSerialization.data(fromPropertyList: ["Pick\n0"], format: .binary, options: 0)
        for i in 0..<count {
            let path = directory.appendingPathComponent(String(format: "IMG_%05d.JPG", i)).path
            FileManager.default.createFile(atPath: path, contents: nil)
            if i % 50 == 0 { _ = tag.withUnsafeBytes { setxattr(path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, tag.count, 0, 0) } }
        }
        temporary = directory
        folder = directory
    }
    guard let folder else { return }
    /// Run `body` on a utility-QoS thread, as the viewer lists the folder and reads the tags, and time it there.
    func onUtility<T>(_ body: @escaping @Sendable () -> T) -> (T, Double) {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (T, Double)?
        DispatchQueue.global(qos: .utility).async {
            let started = Trace.now()
            let value = body()
            result = (value, Trace.ms(since: started))
            done.signal()
        }
        done.wait()
        return result!
    }
    let (scanned, _) = onUtility { try? FolderScanner.scan(folder) }
    guard let files = scanned else {
        throw NSError(domain: "picks", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot list \(folder.path)"])
    }
    print("picks bench: \(files.count) files in \(temporary == nil ? folder.lastPathComponent : "a temporary folder")")

    let (first, firstMs) = onUtility { FileOperations.readPicks(of: files) }
    var warm: [Double] = []
    for _ in 0..<5 { warm.append(onUtility { FileOperations.readPicks(of: files) }.1) }
    let (_, rescanMs) = onUtility { FileOperations.readPicks(of: files, previous: first.listing, known: first.marks) }
    print(String(format: "read (utility QoS): first %.1f ms, warm median %.1f ms (min %.1f), %d picks, %d rejects, %d rated; "
                 + "after a rescan (nothing changed) %.2f ms", firstMs, median(warm), warm.min() ?? .nan, first.picks.count,
                 first.marks.rejectCount, first.marks.ratedCount(atLeast: 1), rescanMs))

    var picks = PickSet()
    picks.beginRead()
    picks.finishRead(first)
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    var config = PipelineConfig()
    config.monitorsMemoryPressure = false
    config.sweepLanes = 0
    config.tuning.sweepEnabled = false
    let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
    let all = picks.filter(files)
    guard !all.isEmpty else { return }
    // On a pick in the middle of the folder (its neighbours decoded, on a folder of photos: as after browsing there).
    let pick = all[all.count / 2]
    let k = files.firstIndex(of: pick)!
    pipeline.setFiles(files, index: k)

    // Entering the view: the picks found by a walk of every file (`filter`, what a refresh of the view does) or through
    // the pipeline's lookup by name (`subset(of:)`, what the toggle does).
    var filterTimes: [Double] = [], lookupTimes: [Double] = []
    var view: [ImageFile] = []
    for _ in 0..<7 {
        var started = Trace.now()
        view = picks.filter(files, keeping: files.first)
        filterTimes.append(Trace.ms(since: started))
        started = Trace.now()
        view = picks.subset(of: files, keeping: files.first) { pipeline.index(of: $0, name: $1) }.files
        lookupTimes.append(Trace.ms(since: started))
    }
    print(String(format: "main thread: the picks of %d files, walking every file (PickSet.filter) %.2f ms, through the "
                 + "pipeline's lookup (PickSet.subset) %.3f ms (medians)",
                 files.count, median(filterTimes), median(lookupTimes)))
    view = picks.subset(of: files, keeping: nil) { pipeline.index(of: $0, name: $1) }.files

    // A replaced listing dropped on the main thread (its last reference: what an open or a rescan did before the
    // lists moved off it), vs. handing it to a utility queue.
    var dropTimes: [Double] = [], handTimes: [Double] = []
    for _ in 0..<5 {
        var (listing, _) = onUtility { (try? FolderScanner.scan(folder)) ?? [] }
        var started = Trace.now()
        listing = []
        dropTimes.append(Trace.ms(since: started))
        (listing, _) = onUtility { (try? FolderScanner.scan(folder)) ?? [] }
        started = Trace.now()
        let box = ListingBox(listing)
        listing = []
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { box.drop() }
        handTimes.append(Trace.ms(since: started))
        _ = listing
    }
    print(String(format: "main thread: dropping a replaced listing of %d files %.2f ms; handing it to a utility queue "
                 + "%.3f ms (medians)", files.count, median(dropTimes), median(handTimes)))

    func sharp(_ file: ImageFile) -> Bool { pipeline.cachedTiers(for: file).contains(.screen) }
    func spin(_ seconds: Double, until done: () -> Bool) -> Double? {
        let started = Trace.now()
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > deadline { return nil }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        return Trace.ms(since: started)
    }
    let neighbour = files[min(k + 1, files.count - 1)]
    let decodes = spin(5) { sharp(pick) && sharp(neighbour) } != nil
    var enter: [Double] = [], leave: [Double] = []
    for _ in 0..<7 {
        var started = Trace.now()
        pipeline.setFiles(view, index: view.firstIndex(of: pick)!)
        enter.append(Trace.ms(since: started))
        _ = spin(0.1) { false }
        var whole = files
        started = Trace.now()
        let positions = PickSet.merge(pipeline.files, into: &whole)
        pipeline.setFiles(whole, index: positions[pipeline.index])
        leave.append(Trace.ms(since: started))
        _ = spin(0.1) { false }
    }
    print(String(format: "main thread: pipeline.setFiles %d → %d files (enter the view) %.2f ms; merge + setFiles "
                 + "%d → %d (leave it) %.2f ms (medians)",
                 files.count, view.count, median(enter), view.count, files.count, median(leave)))

    // The filter (#98), entered from the whole folder as the picks-only view is: the set found through the pipeline's
    // lookup (and the photo on screen in it), then `setFiles`, then leaving it. On the read's picks plus, in memory (no
    // tag is written), a colour on 1 in 20 photos, a reject on 1 in 10 and a rating on 1 in 4: a label keeps a few marked
    // photos (looked up), the unflagged photos most of the folder (the marked ones it leaves out are looked up, the rest
    // copied); with every photo marked the folder is walked. Then changing one filter for another (a walk of the
    // folder), and the lookup a navigation adds for the photo it leaves.
    let yellow = ColorLabels(color: "yellow")!
    var culled = picks
    for (i, file) in files.enumerated() where i % 20 == 7 || i % 10 == 3 || i % 4 == 1 {
        var marks = culled.marks(of: file)
        if i % 20 == 7 { marks.labels = yellow }
        if i % 10 == 3 { marks.reject = true }
        if i % 4 == 1 { marks.rating = 3 }
        culled.set(file, marks: marks)
    }
    var everyPhoto = culled
    for file in files { everyPhoto.set(file, marks: CullMarks(rating: 1, labels: everyPhoto.marks(of: file).labels)) }
    // Medians, with the best of 9 after each: a loaded machine slows some rounds down several times over.
    func timing(_ times: [Double]) -> String { String(format: "%.3f (%.3f)", median(times), times.min() ?? .nan) }
    func measure(_ filter: BrowseFilter, _ marks: PickSet, _ note: String) {
        var find: [Double] = [], enter: [Double] = [], leave: [Double] = []
        var count = 0
        for _ in 0..<9 {
            var started = Trace.now()
            let set = marks.subset(of: files, by: filter, keeping: pick) { pipeline.index(of: $0, name: $1) }
            find.append(Trace.ms(since: started))
            count = set.files.count
            started = Trace.now()
            pipeline.setFiles(set.files, index: set.kept!)
            enter.append(Trace.ms(since: started))
            _ = spin(0.1) { false }
            var whole = files
            started = Trace.now()
            let positions = PickSet.merge(pipeline.files, into: &whole)
            pipeline.setFiles(whole, index: positions[pipeline.index])
            leave.append(Trace.ms(since: started))
            _ = spin(0.1) { false }
        }
        print("main thread: filter \(filter.name) (\(note)): \(count) of \(files.count) files found in \(timing(find)) ms + "
              + "setFiles \(timing(enter)) ms (enter); merge + setFiles \(timing(leave)) ms (leave)")
    }
    let marked = "\(files.filter { !culled.marks(of: $0).isEmpty }.count) marked"
    measure(BrowseFilter(labels: yellow), culled, marked)
    measure(BrowseFilter(flag: .unflagged), culled, marked)
    measure(BrowseFilter(rating: .atLeast(3)), culled, marked)
    measure(BrowseFilter(labels: yellow), everyPhoto, "every photo marked: a walk")
    // From one filter to another: the set from the whole folder by a walk (what `setFilter` does while one is on).
    var change: [Double] = []
    let from = culled.subset(of: files, by: BrowseFilter(labels: yellow), keeping: pick) { pipeline.index(of: $0, name: $1) }
    for _ in 0..<9 {
        pipeline.setFiles(from.files, index: from.kept!)
        _ = spin(0.1) { false }
        var whole = files
        let started = Trace.now()
        PickSet.merge(pipeline.files, into: &whole)
        let set = culled.subset(of: whole, by: BrowseFilter(flag: .noRejects, labels: yellow), keeping: pick)
        pipeline.setFiles(set.files, index: set.kept!)
        change.append(Trace.ms(since: started))
        pipeline.setFiles(files, index: k)
        _ = spin(0.1) { false }
    }
    print("main thread: Yellow → Not rejected, Yellow (merge, walk, setFiles) \(timing(change)) ms")
    // The whole folder again: what the grid's selection (#115) adds as it goes along.
    var unselected: [Double] = [], selected: [Double] = []
    for round in 0..<18 {
        if round % 2 == 0 { pipeline.selection.clear() } else { pipeline.selection.selectAll() }
        let started = Trace.now()
        pipeline.setFiles(files, index: k)
        if round % 2 == 0 { unselected.append(Trace.ms(since: started)) } else { selected.append(Trace.ms(since: started)) }
        _ = spin(0.1) { false }
    }
    pipeline.selection.clear()
    print("main thread: setFiles of the same \(files.count) files, none selected \(timing(unselected)) ms, all selected "
          + "\(timing(selected)) ms")
    var lookups: [Double] = []
    let rejectsHidden = BrowseFilter(flag: .noRejects)
    var kept = 0
    for _ in 0..<7 {
        let started = Trace.now()
        for file in files where culled.matches(file, rejectsHidden) { kept += 1 }
        lookups.append(Trace.ms(since: started) * 1e6 / Double(files.count))
    }
    print(String(format: "main thread: a navigation's check of the photo it leaves (PickSet.matches) %.0f ns (median, %d kept)",
                 median(lookups), kept / 7))
    pipeline.setFiles(files, index: k)

    // The viewer's pipeline sweeps: once it is idle, the slots of the files around the photo on screen have state
    // (tiers, or a decode that failed), which `setFiles` checks against the new set, so the figures above, with the
    // sweep off, are below what the viewer pays. The same filter on such a pipeline, and what a photo that leaves the
    // filtered set costs the navigation that moves on from it: a new set without it (`setFiles`, as the viewer did) or
    // its removal in place (`removeFile`). Each round puts the photo back first.
    var sweeping = PipelineConfig()
    sweeping.monitorsMemoryPressure = false
    let swept = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: sweeping)
    swept.setFiles(files, index: k)
    let idle = IdleFlag()
    swept.runWhenIdle(lane: .cpu) { idle.set() }
    if spin(120, until: { idle.isSet }) == nil { print("swept pipeline: not idle within 120 s") }
    let unflagged = culled.subset(of: files, by: BrowseFilter(flag: .unflagged), keeping: pick) {
        swept.index(of: $0, name: $1)
    }
    var sweptEnter: [Double] = [], sweptLeave: [Double] = []
    for _ in 0..<9 {
        var started = Trace.now()
        swept.setFiles(unflagged.files, index: unflagged.kept!)
        sweptEnter.append(Trace.ms(since: started))
        _ = spin(0.1) { false }
        var whole = files
        started = Trace.now()
        let positions = PickSet.merge(swept.files, into: &whole)
        swept.setFiles(whole, index: positions[swept.index])
        sweptLeave.append(Trace.ms(since: started))
        _ = spin(0.1) { false }
    }
    print("main thread, swept pipeline: filter Unflagged: setFiles \(files.count) → \(unflagged.files.count) files "
          + "\(timing(sweptEnter)) ms (enter); merge + setFiles \(timing(sweptLeave)) ms (leave)")
    // The picks-only view on it: on a folder of photos, the toggle where the most files leave the set with pixels (the
    // sweep's previews), set aside on the way in and back on the way out. Each toggle restarts the prefetch clock, as
    // the viewer's does, and every round starts from a settled pipeline (its sweep done, as the viewer's is after a
    // moment on a photo): a pipeline that lets the files go would otherwise have little left to let go after the first
    // round. Then the decodes from leaving the view until the pipeline settles: what it decodes again of what it let go
    // (each lands on the main thread too).
    let sweptView = picks.subset(of: files, keeping: pick) { swept.index(of: $0, name: $1) }
    sweptEnter = []
    sweptLeave = []
    var redecoded: [Double] = []
    /// Until the decode lanes are idle (`runWhenIdle`), nothing is queued and no decode landed for 300 ms (the sweep).
    func settle() {
        let ready = IdleFlag()
        swept.runWhenIdle(lane: .cpu) { ready.set() }
        _ = spin(30) { ready.isSet }
        var decodes = -1
        let deadline = Date().addingTimeInterval(30)
        while decodes != swept.stats.decodes || swept.queuedDecodes > 0, Date() < deadline {
            decodes = swept.stats.decodes
            _ = spin(0.3) { false }
        }
    }
    for _ in 0..<9 {
        settle()
        var started = Trace.now()
        swept.setFiles(sweptView.files, index: sweptView.kept!)
        sweptEnter.append(Trace.ms(since: started))
        swept.navigate(to: swept.index, isRepeat: false)
        _ = spin(0.1) { false }
        var whole = files
        started = Trace.now()
        let positions = PickSet.merge(swept.files, into: &whole)
        swept.setFiles(whole, index: positions[swept.index])
        sweptLeave.append(Trace.ms(since: started))
        swept.navigate(to: swept.index, isRepeat: false)
        let decodes = swept.stats.decodes
        settle()
        redecoded.append(Double(swept.stats.decodes - decodes))
    }
    print("main thread, swept pipeline: picks-only view: setFiles \(files.count) → \(sweptView.files.count) files "
          + "\(timing(sweptEnter)) ms (enter); merge + setFiles \(timing(sweptLeave)) ms (leave); decoded again after "
          + "leaving \(Int(median(redecoded))) (median); cache \(swept.stats.cachedBytes >> 20) MB")
    swept.setFiles(files, index: k)
    // The user moved on (forwards) from the photo before the one on screen, which left the set, in the middle of the
    // folder and at its start (the removal moves the files after it). The pipeline alone holds its set, as in the
    // viewer (another reference would make the removal copy it).
    let set = unflagged.files.map { $0 }
    for (place, at) in [("in the middle", unflagged.kept!), ("at the start", 2)] {
        let left = set[at - 1]
        var newSet: [Double] = [], inPlace: [Double] = []
        for _ in 0..<9 {
            swept.setFiles(set.map { $0 }, index: at, keepingDirection: true)
            _ = spin(0.1) { false }
            var started = Trace.now()
            var without = swept.files
            if let i = without.firstIndex(of: left) {
                without.remove(at: i)
                swept.setFiles(without, index: at - 1, keepingDirection: true)
            }
            newSet.append(Trace.ms(since: started))
            without = []
            swept.setFiles(set.map { $0 }, index: at, keepingDirection: true)
            _ = spin(0.1) { false }
            started = Trace.now()
            swept.removeFile(at: at - 1)
            inPlace.append(Trace.ms(since: started))
        }
        print("main thread, swept pipeline: a photo leaves the \(set.count) of Unflagged \(place) as the user moves on: "
              + "setFiles of the set without it \(timing(newSet)) ms, removeFile \(timing(inPlace)) ms")
    }
    guard decodes else { return }

    // After a look of `dwell` at a pick, `v` into the view and, after the same look there, `v` out of it: how long
    // until the photo the next key press shows is sharp, the next pick (a cold one, further on in the folder) and then
    // the next photo of the folder, decoded before the view began (set aside, it is sharp at once: "at once" counts the
    // rounds where it was). Prefetch for them starts at the toggle only if the pipeline's navigation clock restarts, as
    // the viewer does; with the clock kept, a look longer than the 2.5 s prefetch horizon leaves cold files cold until the
    // key press. Each setting starts with an empty cache, and each round on another pick, 6 picks further on (beyond
    // what the round before prefetched). Then the same for the filter Yellow (on the marks above), clock restarted.
    func toggles(_ set: [ImageFile], restart: Bool, dwell: Double) -> String {
        let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
        func sharp(_ file: ImageFile) -> Bool { pipeline.cachedTiers(for: file).contains(.screen) }
        var into: [Double] = [], out: [Double] = []
        var atOnce = 0, timeouts = 0
        let rounds = min(3, set.count / 6)
        for round in 0..<rounds {
            let v = round * 6
            let k = files.firstIndex(of: set[v])!
            let next = files[min(k + 1, files.count - 1)]
            pipeline.setFiles(files, index: k)
            pipeline.navigate(to: k, isRepeat: false)
            _ = spin(5) { sharp(set[v]) && sharp(next) }
            _ = spin(dwell) { false }
            pipeline.setFiles(set, index: v)
            if restart { pipeline.navigate(to: v, isRepeat: false) }
            if let ms = spin(4, until: { sharp(set[v + 1]) }) { into.append(ms) } else { timeouts += 1 }
            _ = spin(dwell) { false }
            pipeline.setFiles(files, index: k)
            if restart { pipeline.navigate(to: k, isRepeat: false) }
            if sharp(next) { atOnce += 1 }
            if let ms = spin(4, until: { sharp(next) }) { out.append(ms) } else { timeouts += 1 }
        }
        func describe(_ times: [Double]) -> String {
            times.isEmpty ? "never" : String(format: "%.1f ms (median of %d)", median(times), times.count)
        }
        return String(format: "after a %.1f s look (%@): next one sharp in %@, next photo after leaving in %@, at once in %d"
                      + " of %d%@; cache %d MB", dwell, restart ? "prefetch clock restarted" : "clock kept",
                      describe(into), describe(out), atOnce, rounds,
                      timeouts > 0 ? "; \(timeouts) of \(2 * rounds) not sharp within 4 s" : "",
                      pipeline.stats.cachedBytes >> 20)
    }
    for restart in [false, true] {
        for dwell in [0.3, 3.0] { print("picks-only view toggled " + toggles(view, restart: restart, dwell: dwell)) }
    }
    let yellows = culled.subset(of: files, by: BrowseFilter(labels: yellow), keeping: nil).files
    for dwell in [0.3, 3.0] { print("filter Yellow toggled " + toggles(yellows, restart: true, dwell: dwell)) }
}

/// Set by the pipeline's idle work (another thread), read on the main thread.
private final class IdleFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// Keeps a listing until a utility queue drops it (as the viewer's `Retired`).
private final class ListingBox: @unchecked Sendable {
    private var files: [ImageFile]
    init(_ files: [ImageFile]) { self.files = files }
    func drop() { files.removeAll() }
}

private func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .nan }
    return values.sorted()[values.count / 2]
}
