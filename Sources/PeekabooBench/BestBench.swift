import Darwin
import Foundation
import Metal
import PeekabooCore

/// `peekaboo-bench best <folder> [--gap S] [--files N]`
///
/// Would the best frame of each burst (#132, `BestFrames`) have been the one the photographer kept? On a folder that is
/// culled already, opened as the app opens it (its subfolders too, but a photo in two folders or formats counts once): the
/// photos of its bursts (`--gap` seconds apart at most, `[cull] burst_gap`) are decoded and looked at one by one on a
/// utility-QoS thread, and the frames that look alike are compared. Then, for the photos flagged Pick, for those with n
/// stars or more (the Finder tag's, else the XMP sidecar's, else the file's own) and for those not flagged Reject: how
/// often the frame called best was among the ones kept, beside the sharpest, the first, the last and one drawn by chance,
/// the odds that luck does as well, and whether that is enough to build on (the rule is printed). `--files N`: the first N
/// photos only. It only reads, and prints counts and odds: no name, no path, nothing about a single photo.
func runBestBench(_ args: ArraySlice<String>) throws { try bestBench(args) { print($0) } }

/// `runBestBench`, its output line by line to `say` (tests).
func bestBench(_ args: ArraySlice<String>, say: (String) -> Void) throws {
    // The output names no folder, so an argument left out in silence would never be noticed.
    guard let options = BestOptions(args) else {
        throw BestBenchError("usage: peekaboo-bench best <folder> [--gap S] [--files N]: one folder, S a number of seconds (0 or more, "
                             + "as in 1.5), N a number of photos (1 or more)")
    }
    guard let device = MTLCreateSystemDefaultDevice() else { throw BestBenchError("needs Metal") }
    var lister = FolderTree.Lister(root: URL(fileURLWithPath: options.folder, isDirectory: true))
    var files: [ImageFile]
    do { files = try lister.listRoot() } catch {
        // The error itself names the folder.
        throw BestBenchError("cannot list the folder: " + (FolderScanner.posixCode(error).map { String(cString: strerror($0)) } ?? "unknown"))
    }
    while let folder = lister.next() { files += folder.files }
    let found = files.count
    files = Array(files.prefix(options.limit))
    say("""
    best frames of bursts (#132): reads only, prints counts and odds only

    The question: does Peekaboo find the best frame of a burst well enough to build that into the viewer? Here it is asked
    of a folder that is culled already: was the frame it calls best one that was kept?
    The best frame: of the frames of a burst that look alike, those much less sharp than the sharpest are left out; of the
    rest it is the one with the fewest people whose eyes are closed, then the sharper. Without people it is the sharpest.

    """)
    guard !files.isEmpty else { return say("No photos in this folder.") }

    // What was kept, and the bursts.
    let marks = FileOperations.readPicks(of: files, sidecars: true).marks
    let captured = try captures(of: files, device: device)
    var photos = files.map { file -> BestPhoto in
        let own = marks.marks(of: file), metadata = captured.metadata(of: file)
        return BestPhoto(pick: own.pick, reject: own.reject,
                         stars: own.stars > 0 || own.fromSidecar ? own.stars : max(0, metadata?.rating ?? 0), taken: metadata?.time?.local)
    }
    say("photos: \(files.count)" + (files.count < found ? " (the first of \(found))" : "")
        + ", \(photos.filter { $0.taken == nil }.count) of them without a capture time")
    let listed = files.count
    (files, photos) = withoutCopies(files, photos, in: Bursts(files, index: captured, gap: options.gap))
    if files.count < listed {
        say("copies: \(listed - files.count) of them are in another folder or format too (the same name, taken in the same second) and left "
            + "out, so that a burst counts once; a photo without marks takes its copy's")
    }
    let all = Bursts(files, index: captured, gap: options.gap)
    let runs = (0..<all.count).map(all.range(of:)).filter { $0.count > 1 }
    let bursts = runs.filter { BestFrames.sizes.contains($0.count) }
    let members = bursts.reduce(0) { $0 + $1.count }
    say("marks: \(photos.filter(\.pick).count) picks, \(photos.filter { $0.stars > 0 }.count) with stars, "
        + "\(photos.filter(\.reject).count) rejects")
    say("bursts, photos taken at most \(options.gap.formatted()) s apart: \(bursts.count) with \(members) photos, the longest \(bursts.map(\.count).max() ?? 0)"
        + (runs.count > bursts.count ? "; \(runs.count - bursts.count) of more than \(BestFrames.sizes.upperBound) photos left out" : ""))
    guard members > 0 else { return say("\nNo bursts here, so nothing to compare.\n" + notMet) }

    // A look at each photo of a burst.
    let started = Trace.now()
    let looks = onUtilityThread { look(at: bursts.flatMap { files[$0] }, device: device) }
    let seen = looks.filter { $0.eyes != nil }
    say(String(format: "looked at: %d photos in %.0f s, %d not readable; medians a photo: %.1f ms, %.1f ms of CPU, %.1f MB of file; "
               + "without the faces %.1f ms, %.1f ms of CPU", looks.count, Trace.ms(since: started) / 1000, looks.count - seen.count,
               median(seen.map(\.ms)), median(seen.map(\.cpu)), median(seen.map(\.megabytes)), median(seen.map(\.plainMs)),
               median(seen.map(\.plainCPU))))
    let widths = seen.compactMap(\.eyes?.faceWidth).filter { $0 > 0 }.sorted()
    say("faces: \(seen.reduce(0) { $0 + $1.eyes!.faces }) in \(widths.count) photos (those at least half as wide as the photo's widest)"
        + (widths.isEmpty ? "" : "; the widest of a photo \(widths[0]) to \(widths.last!) pixels, median \(widths[widths.count / 2]) "
           + "(the rule was made on faces of 40 to 320)"))

    // The frames that look alike.
    var groups: [BestGroup] = []
    var alone = 0, outdone = 0
    var start = 0
    for burst in bursts {
        let own = looks[start..<start + burst.count]
        start += burst.count
        let eyes = own.map(\.eyes)
        // The same groups without the faces: they differ only in the frame that comes first.
        for (group, plain) in zip(BestFrames.groups(eyes), BestFrames.groups(own.map(\.plain))) {
            if group.count == 1 { alone += 1; continue }
            groups.append(BestGroup(photos: group.map { photos[burst.lowerBound + $0] }, looks: group.map { eyes[$0]! },
                                    sharpest: group.firstIndex(of: plain[0])!, first: group.firstIndex(of: group.min()!)!,
                                    last: group.firstIndex(of: group.max()!)!, facesDecide: BestFrames.facesDecide(in: group, of: eyes)))
        }
        outdone += BestFrames.judge(eyes).filter { $0 == .outdone }.count
    }
    say(String(format: "groups of frames that look alike: %d, %.1f a burst; faces decide in %d, sharpness alone in %d", groups.count,
               Double(groups.count) / Double(bursts.count), groups.filter(\.facesDecide).count, groups.filter { !$0.facesDecide }.count))
    say("a filter for the best frames would hide \(outdone) photos; \(alone) look like no other of their burst and stay")
    say(bestReport(photos, groups))
}

/// What the command line asks for; nil when it is not understood.
struct BestOptions: Equatable {
    var folder = "", gap = AppConfig.default.burstGap, limit = Int.max

    init?(_ args: ArraySlice<String>) {
        var folders: [String] = []
        var it = args.makeIterator()
        while let arg = it.next() {
            switch arg {
            case "--gap":
                guard let value = it.next().flatMap(Double.init), value >= 0, value.isFinite else { return nil }
                gap = value
            case "--files":
                guard let value = it.next().flatMap({ Int($0) }), value > 0 else { return nil }
                limit = value
            default:
                guard !arg.isEmpty, !arg.hasPrefix("-") else { return nil }
                folders.append((arg as NSString).expandingTildeInPath)
            }
        }
        guard folders.count == 1 else { return nil }
        folder = folders[0]
    }
}

/// What the photographer said of a photo.
struct BestPhoto: Equatable {
    var pick = false, reject = false
    var stars = 0
    /// When it was taken, in seconds on the camera's clock (`CaptureTime.local`).
    var taken: Double?
}

/// `files` with each photo once. One that is in two folders of the tree (the exports of a shoot, its RAWs and its JPEGs, a
/// backup, the selects of many shoots) would count its burst twice, as if somebody had chosen twice, and the odds with it;
/// one in two formats that the listing does not pair, a TIFF beside its JPEG, would be compared with itself.
/// It is known by its name without the extension and the second it was taken in, not by its camera: an export may leave that
/// out. The copy that stays is the one with the most of its burst (`bursts`, those of `files`) in its own folder, since a
/// kept frame belongs with the ones it was chosen from; of two such the one in the larger folder, then the first. Without
/// marks it takes its copy's.
func withoutCopies(_ files: [ImageFile], _ photos: [BestPhoto], in bursts: Bursts) -> (files: [ImageFile], photos: [BestPhoto]) {
    struct Shot: Hashable { let name: String, second: Double }
    /// A burst may run on into the next folder: only its photos in one folder.
    struct Run: Hashable { let folder: String, burst: Int }
    let runs = files.indices.map { Run(folder: files[$0].url.deletingLastPathComponent().path, burst: bursts.burst(containing: $0)) }
    let names = files.map { ($0.name as NSString).deletingPathExtension.lowercased() }
    /// How many photos each burst or folder has, counted by name: in files, a part of a burst in two formats may outnumber
    /// the whole one.
    func sizes<Place: Hashable>(_ place: (Run) -> Place) -> [Place: Int] {
        Dictionary(grouping: files.indices) { place(runs[$0]) }.mapValues { Set($0.map { names[$0] }).count }
    }
    let lengths = sizes { $0 }, folders = sizes(\.folder)
    func rank(_ i: Int) -> (Int, Int, Int) { (-lengths[runs[i]]!, -folders[runs[i].folder]!, i) }
    var photos = photos, seen: [Shot: Int] = [:], copies: Set<Int> = []
    for i in files.indices.sorted(by: { rank($0) < rank($1) }) {
        guard let taken = photos[i].taken else { continue }
        let shot = Shot(name: names[i], second: taken.rounded(.down))
        guard let original = seen[shot] else { seen[shot] = i; continue }
        copies.insert(i)
        let kept = photos[original]
        if !kept.pick, !kept.reject, kept.stars == 0 { photos[original] = photos[i] }
    }
    let left = files.indices.filter { !copies.contains($0) }
    return (left.map { files[$0] }, left.map { photos[$0] })
}

/// Frames of a burst that look alike, the one called best first; the places of the sharpest, the first and the last.
struct BestGroup {
    let photos: [BestPhoto]
    let looks: [FrameLook]
    let sharpest: Int, first: Int, last: Int
    let facesDecide: Bool
}

/// How the frame called best did against one set of kept photos.
private struct Row {
    /// Go on from this many groups, with odds under `odds`.
    static let enough = 50, odds = 0.01

    let name: String
    /// Rejects left out say little about which frame is the best: not part of the rule.
    let counts: Bool
    let kept: (BestPhoto) -> Bool
    /// The groups with some photos kept and some not, and in how many of them each frame was kept.
    private(set) var groups = 0, best = 0, sharpest = 0, first = 0, last = 0
    /// The same of those groups in which faces decide: only there may the best frame be another than the sharpest.
    private(set) var faced = (groups: 0, best: 0, sharpest: 0)
    /// Groups in which a frame drawn at random would be a kept one, on average.
    private(set) var chance = 0.0
    /// `distribution[n]`: how likely n of the groups' frames, one drawn at random from each, are kept ones.
    private var distribution = [1.0]
    /// Photos with a face, in the groups where faces decide, kept and not; those of them with a closed face although the
    /// best frame has fewer.
    private(set) var faces = (kept: 0, others: 0), closed = (kept: 0, others: 0)

    init(_ name: String, counts: Bool = true, _ kept: @escaping (BestPhoto) -> Bool) {
        self.name = name
        self.counts = counts
        self.kept = kept
    }

    mutating func add(_ group: BestGroup) {
        let kept = group.photos.map(self.kept), share = Double(kept.filter { $0 }.count) / Double(kept.count)
        if group.facesDecide {
            for (look, kept) in zip(group.looks, kept) where look.faces > 0 {
                let worse = look.closed > group.looks[0].closed ? 1 : 0
                if kept { faces.kept += 1; closed.kept += worse } else { faces.others += 1; closed.others += worse }
            }
        }
        guard share > 0, share < 1 else { return }
        groups += 1
        if kept[0] { best += 1 }
        if kept[group.sharpest] { sharpest += 1 }
        if kept[group.first] { first += 1 }
        if kept[group.last] { last += 1 }
        if group.facesDecide {
            faced.groups += 1
            if kept[0] { faced.best += 1 }
            if kept[group.sharpest] { faced.sharpest += 1 }
        }
        chance += share
        distribution = zip(distribution + [0], [0] + distribution).map { $0 * (1 - share) + $1 * share }
    }

    /// How likely a frame drawn at random from each group is a kept one as often as the best frame was, or more often.
    var luck: Double { min(1, distribution.dropFirst(best).reduce(0, +)) }

    /// Why this row does not say to go on; nil: it does.
    var objection: String? {
        if groups < Self.enough { return "\(groups) of \(Self.enough) groups needed" }
        if luck >= Self.odds { return "luck may do as well" }
        if best <= first { return "the first does as well" }
        if best <= last { return "the last does as well" }
        return nil
    }
}

/// For a folder with nothing to compare.
private let notMet = "This folder does not tell whether to go on and build this into Peekaboo: the rule for that is NOT MET."

/// The table, what its columns mean, and what follows from it.
func bestReport(_ photos: [BestPhoto], _ groups: [BestGroup]) -> String {
    var rows = [Row("picks") { $0.pick }] + (1...5).map { stars in Row("★\(stars)" + (stars < 5 ? " or more" : "")) { $0.stars >= stars } }
    rows.append(Row("not rejected", counts: false) { !$0.reject })
    rows = rows.filter { row in photos.contains(where: row.kept) && !photos.allSatisfy(row.kept) }
    for i in rows.indices { groups.forEach { rows[i].add($0) } }
    guard !rows.isEmpty else {
        return (photos.contains { $0.pick || $0.reject || $0.stars > 0 }
                ? "\nAll photos of this folder carry the same marks: none was left out, so nothing to compare with.\n"
                : "\nNo picks, stars or rejects in this folder, so nothing to compare with.\n") + notMet
    }

    var lines = ["\nWas the best frame one that was kept?\n",
                 "  kept            photos  groups    best  sharpest   first    last  chance       luck as good  goes on"]
    for row in rows {
        func percent(_ hits: Double, _ width: Int) -> String {
            pad(row.groups == 0 ? "-" : "\(Int((hits * 100 / Double(row.groups)).rounded())) %", width)
        }
        lines.append("  " + row.name.padding(toLength: 14, withPad: " ", startingAt: 0) + pad("\(photos.filter(row.kept).count)", 8)
                     + pad("\(row.groups)", 8) + percent(Double(row.best), 8) + percent(Double(row.sharpest), 10)
                     + percent(Double(row.first), 8) + percent(Double(row.last), 8) + percent(row.chance, 8)
                     + pad(row.groups == 0 ? "-" : odds(row.luck), 19)
                     + "  " + (row.counts ? row.objection.map { "no: \($0)" } ?? "YES" : "not asked"))
    }
    lines.append("""

      kept       the photos this row takes for the photographer's choice; photos: how many the folder has of them
      groups     groups of look-alikes with some frames kept and some not: one kept or dropped whole tells nothing
      best       in how many of these groups the frame Peekaboo calls best was a kept one
      sharpest   the same for the frame it would call best without looking at faces
      first, last, chance   the same for the first and the last frame taken, and for any frame, drawn at random
      luck as good   how often luck alone, a frame drawn at random from each group, hits as many kept ones as the best did, or more
      goes on    whether the row meets the rule below, or what it lacks; not asked: that a photo was not rejected says little
                 about which frame is the best
    """)

    let withFaces = rows.filter { $0.counts && $0.faces.kept > 0 }
    if !withFaces.isEmpty {
        func share(_ closed: Int, _ faces: Int) -> String {
            "\(closed) of \(faces)" + (faces > 0 ? String(format: " (%.1f %%)", 100 * Double(closed) / Double(faces)) : "")
        }
        lines.append("\nPhotos with more faces whose eyes are closed than the best frame of their group, of the photos with faces in the "
                     + "groups where\nfaces decide:")
        for row in withFaces {
            lines.append("  \(row.name): \(share(row.closed.kept, row.faces.kept)) that were kept, "
                         + "\(share(row.closed.others, row.faces.others)) others")
        }
        lines.append("Closed eyes only order the frames. For the app ever to say so of a photo, it may hold for 1 in 50 (2 %) of the kept "
                     + "ones at most.")
    }

    let judged = rows.filter(\.counts), passed = judged.filter { $0.objection == nil }
    lines.append("\nThe rule to go on, which means to build this into Peekaboo: a row of picks or stars with \(Row.enough) groups or more, "
                 + "where luck is\nas good less than once in \(Int(1 / Row.odds)) tries and the best frame was kept more often than the first "
                 + "and than the last.")
    guard !passed.isEmpty else {
        var why = ""
        if judged.isEmpty {
            why = photos.contains { $0.pick || $0.stars > 0 }
                ? " All its photos carry the same pick and stars: none was left out to judge by."
                : " It has no picks and no stars to judge by."
        } else if !judged.contains(where: { $0.groups >= Row.enough }) {
            why = " It has too few groups to tell: try a folder with more culled bursts (its subfolders\ncount; a photo that is in two of "
                + "them counts once)."
        }
        lines.append("It is NOT MET by this folder." + why)
        return lines.joined(separator: "\n")
    }
    /// The rows in question by name, each with what `more` says of it.
    func names(_ rows: [Row], _ more: (Row) -> String = { _ in "" }) -> String { rows.map { $0.name + more($0) }.joined(separator: ", ") }
    lines.append("It is MET by this folder: " + names(passed) + ".")
    if judged.count > 1 {
        lines.append("- Every row gives luck another chance: with all six, about 1 folder in 30 passes in some row although its marks have "
                     + "nothing to do\n  with the best frame. A single YES near 1 in \(Int(1 / Row.odds)) while the other rows say no is weak: try "
                     + "a second folder.")
    }
    // As many groups as the rule asks for: one of 50 is 2 points, one of 33 would be over 3 already.
    let faced = passed.filter { $0.faced.groups >= Row.enough }
    let helped = faced.filter { ($0.faced.best - $0.faced.sharpest) * 100 > 3 * $0.faced.groups }
    func hits(_ rows: [Row]) -> String { names(rows) { " (\($0.faced.best) and \($0.faced.sharpest) of \($0.faced.groups))" } }
    if faced.isEmpty {
        lines.append("- Whether to look for faces this folder cannot tell: that takes \(Row.enough) groups in which they decide, and these rows "
                     + "have fewer:\n  \(names(passed) { " (\($0.faced.groups) of \($0.groups))" }).")
    } else if helped.isEmpty {
        lines.append("- The faces can be left out: in the groups in which they decide the best frame was kept at most 3 points more often than "
                     + "the\n  sharpest: \(hits(faced)).")
    } else {
        lines.append("- The faces are worth their time: in the groups in which they decide the best frame was kept over 3 points more often "
                     + "than\n  the sharpest: \(hits(helped)).")
    }
    let hiding = passed.filter { $0.best * 2 < $0.groups }
    if hiding.isEmpty {
        lines.append("- A filter that shows only the best frames is worth building: in each of these rows it would show a kept frame in half "
                     + "of\n  the groups or more.")
    } else {
        lines.append("- A filter that shows only the best frames is not worth building: it would hide every kept frame in over half of the "
                     + "groups\n  of " + names(hiding) { " (\($0.groups - $0.best) of \($0.groups))" } + ".")
    }
    return lines.joined(separator: "\n")
}

/// 0.0123 as `1 in 81`, rounded down: an odd that fails the rule's 1 in 100 never shows as that.
private func odds(_ luck: Double) -> String {
    if luck >= 0.1 { return "\(Int(luck * 100)) %" }
    return luck < 1e-6 ? "< 1 in a million" : "1 in \(Int(1 / luck))"
}

private func pad(_ text: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - text.count)) + text }

/// The capture times and ratings of `files`, read as the viewer reads them: by the metadata sweep of a pipeline.
private func captures(of files: [ImageFile], device: MTLDevice) throws -> CaptureIndex {
    var config = PipelineConfig()
    config.monitorsMemoryPressure = false
    config.sweepLanes = 0
    config.tuning.sweepEnabled = false
    let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
    // A batch lands every half second while it reads: two minutes without one, and it is stuck.
    var deadline = Date().addingTimeInterval(120)
    pipeline.onCaptureMetadata = { deadline = Date().addingTimeInterval(120) }
    pipeline.setFiles(files, index: 0)
    pipeline.sweepMetadata(of: files)
    while !pipeline.isMetadataComplete {
        guard Date() < deadline else { throw BestBenchError("the capture times could not be read") }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
    }
    return pipeline.captureIndex
}

/// A photo looked at with its faces and without; nil when it cannot be decoded.
private struct Look {
    var eyes: FrameLook?, plain: FrameLook?
    var ms = 0.0, cpu = 0.0, plainMs = 0.0, plainCPU = 0.0
    var megabytes = 0.0
}

private func look(at files: [ImageFile], device: MTLDevice) -> [Look] {
    let decoder = ImageIODecoder(), pool = PixelBufferPool(device: device)
    /// Wall time and the CPU time of the process, in which nothing else runs, in ms.
    func clock() -> (ms: Double, cpu: Double) { (Double(Trace.now()) / 1e6, Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6) }
    return files.enumerated().map { n, file in
        if isatty(STDERR_FILENO) != 0, n % 20 == 0 { fputs("\r\(n) of \(files.count) photos looked at\r", stderr) }
        return autoreleasepool {
            var look = Look()
            let began = clock()
            guard let image = try? decoder.decode(file.url, tier: .screen, targetLongSide: FrameLook.longSide, pool: pool) else { return look }
            let decoded = clock()
            look.eyes = FrameLook(image)
            let looked = clock()
            look.plain = FrameLook(image, eyes: false)
            let ended = clock()
            (look.ms, look.cpu) = (looked.ms - began.ms, looked.cpu - began.cpu)
            (look.plainMs, look.plainCPU) = (decoded.ms - began.ms + ended.ms - looked.ms, decoded.cpu - began.cpu + ended.cpu - looked.cpu)
            look.megabytes = Double(file.byteSize) / 1e6
            return look
        }
    }
}

/// `body` on a thread of the priority the pass will have (the main thread waits).
private func onUtilityThread<T>(_ body: @escaping () -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    var result: T?
    let thread = Thread {
        result = body()
        done.signal()
    }
    thread.qualityOfService = .utility
    thread.start()
    done.wait()
    return result!
}

private func median(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }

private struct BestBenchError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
