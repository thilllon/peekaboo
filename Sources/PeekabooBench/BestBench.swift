import Darwin
import Foundation
import Metal
import PeekabooCore

/// `peekaboo-bench best <folder> [--gap S] [--files N]`
///
/// Would the best frame of each burst (#132, `BestFrames`) have been the one the photographer kept? On a folder that is
/// culled already, opened as the app opens it (its subfolders too): the photos of its bursts (`--gap` seconds apart at
/// most, `[cull] burst_gap`) are decoded and looked at one by one on a utility-QoS thread, and the frames that look alike
/// are compared. Then, for the photos flagged Pick, for those with n stars or more (the Finder tag's, else the XMP
/// sidecar's, else the file's own) and for those not flagged Reject: how often the frame called best was among the ones
/// kept, beside the sharpest, the first, the last and one drawn by chance, the odds that luck does as well, and whether
/// that is enough to build on (the rule is printed). `--files N`: the first N photos only. It only reads, and prints
/// counts and odds: no name, no path, nothing about a single photo.
func runBestBench(_ args: ArraySlice<String>) throws {
    var gap = AppConfig.default.burstGap
    var limit = Int.max
    var path: String?
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--gap": gap = Double(it.next() ?? "") ?? gap
        case "--files": limit = max(1, Int(it.next() ?? "") ?? limit)
        default: path = (arg as NSString).expandingTildeInPath
        }
    }
    guard let path, let device = MTLCreateSystemDefaultDevice() else {
        throw BestBenchError("usage: peekaboo-bench best <folder> [--gap S] [--files N] (needs Metal)")
    }
    var lister = FolderTree.Lister(root: URL(fileURLWithPath: path, isDirectory: true))
    var files: [ImageFile]
    do { files = try lister.listRoot() } catch {
        // The error itself names the folder.
        throw BestBenchError("cannot list the folder: " + (FolderScanner.posixCode(error).map { String(cString: strerror($0)) } ?? "unknown"))
    }
    while let folder = lister.next() { files += folder.files }
    let found = files.count
    files = Array(files.prefix(limit))
    print("best frames of bursts (#132): reads only, prints counts and odds only\n")
    guard !files.isEmpty else { return print("No photos in this folder.") }

    // What was kept, and the bursts.
    let marks = FileOperations.readPicks(of: files, sidecars: true).marks
    let captured = try captures(of: files, device: device)
    let photos = files.map { file -> Photo in
        let own = marks.marks(of: file), metadata = captured.metadata(of: file)
        return Photo(pick: own.pick, reject: own.reject,
                     stars: own.stars > 0 || own.fromSidecar ? own.stars : max(0, metadata?.rating ?? 0), timed: metadata?.time != nil)
    }
    let all = Bursts(files, index: captured, gap: gap)
    let runs = (0..<all.count).map(all.range(of:)).filter { $0.count > 1 }
    let bursts = runs.filter { BestFrames.sizes.contains($0.count) }
    let members = bursts.reduce(0) { $0 + $1.count }
    print("photos: \(files.count)" + (files.count < found ? " (the first of \(found))" : "")
          + ", \(photos.filter { !$0.timed }.count) of them without a capture time")
    print("marks: \(photos.filter(\.pick).count) picks, \(photos.filter { $0.stars > 0 }.count) with stars, "
          + "\(photos.filter(\.reject).count) rejects")
    print("bursts, photos taken at most \(gap.formatted()) s apart: \(bursts.count) with \(members) photos, the longest \(bursts.map(\.count).max() ?? 0)"
          + (runs.count > bursts.count ? "; \(runs.count - bursts.count) of more than \(BestFrames.sizes.upperBound) photos left out" : ""))
    guard members > 0 else { return print("\nNo bursts here, so nothing to compare. The rule to go on is NOT MET by this folder: it says nothing.") }

    // A look at each photo of a burst.
    let started = Trace.now()
    let looks = onUtilityThread { look(at: bursts.flatMap { files[$0] }, device: device) }
    let seen = looks.filter { $0.eyes != nil }
    print(String(format: "looked at: %d photos in %.0f s, %d not readable; medians a photo: %.1f ms, %.1f ms of CPU, %.1f MB of file; "
                 + "without the faces %.1f ms, %.1f ms of CPU", looks.count, Trace.ms(since: started) / 1000, looks.count - seen.count,
                 median(seen.map(\.ms)), median(seen.map(\.cpu)), median(seen.map(\.megabytes)), median(seen.map(\.plainMs)),
                 median(seen.map(\.plainCPU))))
    let widths = seen.compactMap(\.eyes?.faceWidth).filter { $0 > 0 }.sorted()
    print("faces: \(seen.reduce(0) { $0 + $1.eyes!.faces }) in \(widths.count) photos (those at least half as wide as the photo's widest)"
          + (widths.isEmpty ? "" : "; the widest of a photo \(widths[0]) to \(widths.last!) pixels, median \(widths[widths.count / 2]) "
             + "(the rule was made on faces of 40 to 320)"))

    // The frames that look alike.
    var groups: [Group] = []
    var alone = 0, outdone = 0
    var start = 0
    for burst in bursts {
        let own = looks[start..<start + burst.count]
        start += burst.count
        let eyes = own.map(\.eyes)
        // The same groups without the faces: they differ only in the frame that comes first.
        for (group, plain) in zip(BestFrames.groups(eyes), BestFrames.groups(own.map(\.plain))) {
            if group.count == 1 { alone += 1; continue }
            groups.append(Group(photos: group.map { photos[burst.lowerBound + $0] }, looks: group.map { eyes[$0]! },
                                sharpest: group.firstIndex(of: plain[0])!, first: group.firstIndex(of: group.min()!)!,
                                last: group.firstIndex(of: group.max()!)!, facesDecide: BestFrames.facesDecide(in: group, of: eyes)))
        }
        outdone += BestFrames.judge(eyes).filter { $0 == .outdone }.count
    }
    print(String(format: "groups of frames that look alike: %d, %.1f a burst; faces decide in %d, sharpness alone in %d", groups.count,
                 Double(groups.count) / Double(bursts.count), groups.filter(\.facesDecide).count, groups.filter { !$0.facesDecide }.count))
    print("a filter for the best frames would hide \(outdone) photos; \(alone) look like no other of their burst and stay")
    report(photos, groups)
}

/// What the photographer said of a photo.
private struct Photo {
    let pick: Bool, reject: Bool
    let stars: Int
    let timed: Bool
}

/// Frames of a burst that look alike, the one called best first; the places of the sharpest, the first and the last.
private struct Group {
    let photos: [Photo]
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
    let kept: (Photo) -> Bool
    /// The groups with some photos kept and some not, and in how many of them each frame was kept.
    private(set) var groups = 0, best = 0, sharpest = 0, first = 0, last = 0
    /// Groups in which a frame drawn at random would be a kept one, on average.
    private(set) var chance = 0.0
    /// `distribution[n]`: how likely n of the groups' frames, one drawn at random from each, are kept ones.
    private var distribution = [1.0]
    /// Photos with a face, in the groups where faces decide, kept and not; those of them with a closed face although the
    /// best frame has fewer.
    private(set) var faces = (kept: 0, others: 0), closed = (kept: 0, others: 0)

    init(_ name: String, counts: Bool = true, _ kept: @escaping (Photo) -> Bool) {
        self.name = name
        self.counts = counts
        self.kept = kept
    }

    mutating func add(_ group: Group) {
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

/// The table, what its columns mean, and what follows from it.
private func report(_ photos: [Photo], _ groups: [Group]) {
    var rows = [Row("picks") { $0.pick }] + (1...5).map { stars in Row("★\(stars)" + (stars < 5 ? " or more" : "")) { $0.stars >= stars } }
    rows.append(Row("not rejected", counts: false) { !$0.reject })
    rows = rows.filter { row in photos.contains(where: row.kept) && !photos.allSatisfy(row.kept) }
    for i in rows.indices { groups.forEach { rows[i].add($0) } }
    guard !rows.isEmpty else {
        return print("\nNo picks, stars or rejects in this folder, so nothing to compare with. The rule to go on is NOT MET by this folder: it says nothing.")
    }

    print("\nWas the best frame one that was kept?\n")
    print("  kept            photos  groups    best  sharpest   first    last  chance       luck as good  goes on")
    for row in rows {
        func percent(_ hits: Double, _ width: Int) -> String {
            pad(row.groups == 0 ? "-" : "\(Int((hits * 100 / Double(row.groups)).rounded())) %", width)
        }
        print("  " + row.name.padding(toLength: 14, withPad: " ", startingAt: 0) + pad("\(photos.filter(row.kept).count)", 8)
              + pad("\(row.groups)", 8) + percent(Double(row.best), 8) + percent(Double(row.sharpest), 10) + percent(Double(row.first), 8)
              + percent(Double(row.last), 8) + percent(row.chance, 8) + pad(row.groups == 0 ? "-" : odds(row.luck), 19)
              + "  " + (row.counts ? row.objection.map { "no: \($0)" } ?? "YES" : "not asked"))
    }
    print("""

      kept       the photos this row takes for the photographer's choice; photos: how many the folder has of them
      groups     groups of look-alikes with some frames kept and some not: one kept or dropped whole tells nothing
      best       in how many of these groups the frame called best was a kept one
      sharpest   the same for the frame that would be called best without looking at faces
      first, last, chance   the same for the first and the last frame taken, and for any frame, drawn at random
      luck as good   how often luck alone, a frame drawn at random from each group, hits as many kept ones as the best did
    """)

    let withFaces = rows.filter { $0.counts && $0.faces.kept > 0 }
    if !withFaces.isEmpty {
        func share(_ closed: Int, _ faces: Int) -> String {
            "\(closed) of \(faces)" + (faces > 0 ? String(format: " (%.1f %%)", 100 * Double(closed) / Double(faces)) : "")
        }
        print("\nPhotos with more faces whose eyes are closed than the best frame of their group, of the photos with faces in the groups "
              + "where\nfaces decide:")
        for row in withFaces {
            print("  \(row.name): \(share(row.closed.kept, row.faces.kept)) that were kept, \(share(row.closed.others, row.faces.others)) others")
        }
        print("Closed eyes only order the frames. For the app ever to say so of a photo, it may hold for 1 in 50 (2 %) of the kept ones "
              + "at most.")
    }

    let passed = rows.filter { $0.counts && $0.objection == nil }
    print("\nThe rule to go on: a row of picks or stars with \(Row.enough) groups or more, where luck is as good less than once in "
          + "\(Int(1 / Row.odds)) tries\nand the best frame was kept more often than the first and than the last.")
    guard !passed.isEmpty else {
        let judged = rows.filter(\.counts)
        print("It is NOT MET by this folder." + (judged.isEmpty ? " It has no picks and no stars to judge by."
              : judged.contains { $0.groups >= Row.enough } ? ""
              : " It has too few groups to tell: try a folder with more culled bursts (its subfolders count)."))
        return
    }
    print("It is MET by this folder: " + passed.map(\.name).joined(separator: ", ") + ".")
    print(passed.allSatisfy { Double($0.best - $0.sharpest) <= 0.03 * Double($0.groups) }
          ? "- The faces can be left out: in these rows the sharpest frame does as well within 3 points."
          : "- The faces are worth their time: the best frame does over 3 points better than the sharpest.")
    print(passed.allSatisfy { $0.best * 2 >= $0.groups }
          ? "- A filter that shows only the best frames is worth building: it would show a kept frame in half of these groups or more."
          : "- A filter that shows only the best frames is not: in over half of these groups it would hide every kept frame.")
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
