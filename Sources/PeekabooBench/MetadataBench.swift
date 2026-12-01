import Darwin
import Foundation
import ImageIO
import Metal
import PeekabooCore

/// `peekaboo-bench metadata [file|folder …] [--copies N] [--files N]`
///
/// The metadata sweep (#168). Per file: `CaptureMetadata.read` (what the sweep reads of each file: its properties, no
/// pixels) on fresh APFS clones of the file, which are not in the page cache (cold: what the read takes from the internal
/// SSD), then on the same clones again (warm), on one utility-QoS thread as the sweep reads, with the bytes each read
/// brought in from the disk; for RAW files also the read through the primary image (what the decoder's probe asks),
/// which brings in the embedded previews. Medians of N clones (default 20). Then whole folders of N files (default
/// 5,000) made of clones of each family's samples: the time from `ImagePipeline.sweepMetadata(of:)` to an index of the
/// whole folder, cold (fresh clones) and warm (a second pipeline over the same files), with the main thread's share (the
/// batches it takes, and the longest run-loop turn meanwhile). The preview sweep is off there, so that the files are the
/// metadata sweep's to read (in the app its probes cover a few hundred photos around the one on screen). Without
/// arguments: the RAW, HEIC and JPEG samples of `$PEEKABOO_CORPUS` (default ~/Library/Caches/peekaboo-corpus). Cold-card
/// numbers (SD cards, external disks) belong to #169.
func runMetadataBench(_ args: ArraySlice<String>) throws {
    var copies = 20
    var folderSize = 5000
    var paths: [String] = []
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--copies": copies = max(1, Int(it.next() ?? "") ?? copies)
        case "--files": folderSize = max(0, Int(it.next() ?? "") ?? folderSize)
        default: paths.append((arg as NSString).expandingTildeInPath)
        }
    }
    let corpus = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/peekaboo-corpus").path)
    var samples: [URL] = []
    if paths.isEmpty {
        samples = imageFiles(in: corpus.appendingPathComponent("raw"))
            + imageFiles(in: corpus.appendingPathComponent("formats")).filter { $0.pathExtension.lowercased() == "heic" }
            + ["jpeg_12mp_4000x3000.jpg", "jpeg_24mp_5947x3964.jpg", "jpeg_50mp_8688x5792.jpg"]
                .map { corpus.appendingPathComponent("jpeg/\($0)") }
            + [corpus.appendingPathComponent("navsrc/nav_src_elephants_50mp.jpg")]
        samples = samples.filter { FileManager.default.fileExists(atPath: $0.path) }
    } else {
        for path in paths {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            samples += isDirectory.boolValue ? imageFiles(in: URL(fileURLWithPath: path)) : [URL(fileURLWithPath: path)]
        }
    }
    guard !samples.isEmpty else {
        throw MetadataBenchError.usage("usage: peekaboo-bench metadata [file|folder …] [--copies N] [--files N]")
    }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-metadata-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    print("metadata bench: \(samples.count) files, \(copies) fresh clones each, one utility-QoS thread; medians")

    // Per file.
    print("file".padding(toLength: 44, withPad: " ", startingAt: 0)
          + "family      MB   cold ms  disk KB   warm ms   through the primary image (cold ms, disk KB)")
    var byFamily: [String: (cold: [Double], warm: [Double], kb: [Double])] = [:]
    for (n, sample) in samples.enumerated() {
        let clones = try (0..<copies).map { try clone(sample, into: scratch, name: "c\(n)_\($0)") }
        defer { for url in clones { try? FileManager.default.removeItem(at: url) } }
        let family = familyName(sample)
        _ = onUtility { CaptureMetadata.read(sample) }  // ImageIO's plugin for the format, once (a RAW plugin: ~100 ms)
        var cold: [Double] = [], warm: [Double] = [], kb: [Double] = []
        var found: CaptureMetadata?
        for url in clones {
            let before = diskBytesRead()
            let (metadata, ms) = onUtility { CaptureMetadata.read(url) }
            kb.append(Double(diskBytesRead() - before) / 1024)
            cold.append(ms)
            found = metadata
        }
        for url in clones { warm.append(onUtility { CaptureMetadata.read(url) }.1) }
        var line = sample.lastPathComponent.padding(toLength: 44, withPad: " ", startingAt: 0)
            + family.padding(toLength: 6, withPad: " ", startingAt: 0)
            + String(format: "%7.1f %9.3f %8.0f %9.3f", fileMB(sample), median(cold), median(kb), median(warm))
        if family == "RAW" {
            let fresh = try (0..<min(copies, 5)).map { try clone(sample, into: scratch, name: "p\(n)_\($0)") }
            defer { for url in fresh { try? FileManager.default.removeItem(at: url) } }
            var primary: [Double] = [], primaryKB: [Double] = []
            for url in fresh {
                let before = diskBytesRead()
                primary.append(onUtility { readThroughPrimaryImage(url) }.1)
                primaryKB.append(Double(diskBytesRead() - before) / 1024)
            }
            line += String(format: "   %9.3f %8.0f", median(primary), median(primaryKB))
        }
        let what = [found?.time != nil ? "time" : nil, found?.rating != nil ? "rating" : nil,
                    found?.subjectArea != nil ? "area" : nil, found?.camera != nil ? "camera" : nil].compactMap { $0 }
        print(line + "   [\(what.joined(separator: " "))]")
        byFamily[family, default: ([], [], [])].cold += cold
        byFamily[family, default: ([], [], [])].warm += warm
        byFamily[family, default: ([], [], [])].kb += kb
    }
    for (family, times) in byFamily.sorted(by: { $0.key > $1.key }) {
        print(String(format: "%@: cold median %.3f ms (%.3f–%.3f), %.0f KB; warm median %.3f ms (%.3f–%.3f)", family,
                     median(times.cold), times.cold.min() ?? 0, times.cold.max() ?? 0, median(times.kb),
                     median(times.warm), times.warm.min() ?? 0, times.warm.max() ?? 0))
    }

    // Whole folders.
    guard folderSize > 0, let device = MTLCreateSystemDefaultDevice() else { return }
    let families = Dictionary(grouping: samples, by: familyName)
    for (family, members) in families.sorted(by: { $0.key > $1.key }) {
        let folder = scratch.appendingPathComponent("folder-\(family)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<folderSize {
            let sample = members[i % members.count]
            _ = try clone(sample, into: folder, name: String(format: "IMG_%05d", i))
        }
        let files = try FolderScanner.scan(folder)
        for pass in ["cold", "warm"] {
            let result = sweep(files, device: device)
            print(String(format: "%d %@ files (%@): %.2f s to the whole index (%.3f ms a file), %d read, %d known from the "
                         + "decodes; main thread %.2f ms in %d batches, longest turn %.2f ms", files.count, family, pass,
                         result.seconds, result.seconds * 1000 / Double(max(result.read, 1)), result.read, result.known,
                         result.mainMs, result.batches, result.longestMs))
        }
    }
}

private enum MetadataBenchError: Error, CustomStringConvertible {
    case usage(String)
    var description: String { if case .usage(let text) = self { return text }; return "" }
}

/// RAW, HEIC or JPEG (other formats: their extension).
private func familyName(_ url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "heic", "heif", "hif", "avif": return "HEIC"
    case "jpg", "jpeg": return "JPEG"
    case "cr3", "cr2", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "dng", "3fr", "fff", "rwl", "iiq":
        return "RAW"
    default: return url.pathExtension.uppercased()
    }
}

/// The sweep of `files` from the first image sharp to the whole index, on a pipeline as the viewer's (the preview sweep
/// off), and the main thread's busy time meanwhile.
private func sweep(_ files: [ImageFile], device: MTLDevice) -> (seconds: Double, read: Int, known: Int, mainMs: Double,
                                                                 batches: Int, longestMs: Double) {
    var config = PipelineConfig()
    config.monitorsMemoryPressure = false
    config.sweepLanes = 0
    config.tuning.sweepEnabled = false
    let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
    pipeline.setFiles(files, index: 0)
    let first = files[0]
    spinRunLoop(seconds: 10) { pipeline.cachedTiers(for: first).contains(.screen) }
    spinRunLoop(seconds: 1) { false }  // the neighbours' decodes
    var batches = 0
    pipeline.onCaptureMetadata = { batches += 1 }
    let busy = MainThreadBusy()
    let observer = CFRunLoopObserverCreateWithHandler(
        nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
        if activity == .afterWaiting { busy.woke = Trace.now() } else { busy.sleeping() }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode) }
    let started = Trace.now()
    pipeline.sweepMetadata(of: files)
    spinRunLoop(seconds: 600) { pipeline.isMetadataComplete }
    let seconds = Double(Trace.now() &- started) / 1e9
    return (seconds, pipeline.metadataPass.read, pipeline.metadataPass.known, busy.total, batches, busy.longest)
}

/// Main-thread busy time per run-loop iteration (main thread only).
private final class MainThreadBusy {
    var woke: UInt64 = 0
    private(set) var total = 0.0
    private(set) var longest = 0.0

    func sleeping() {
        guard woke != 0 else { return }
        let ms = Double(Trace.now() &- woke) / 1e6
        total += ms
        longest = max(longest, ms)
        woke = 0
    }
}

/// The first image's properties through `CGImageSourceGetPrimaryImageIndex`, as the decoder's probe asks for them.
private func readThroughPrimaryImage(_ url: URL) -> Bool {
    autoreleasepool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return false }
        return CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options) != nil
    }
}

/// An APFS clone of `url` (it shares the blocks, not the page cache: its reads go to the disk), or a copy.
private func clone(_ url: URL, into directory: URL, name: String) throws -> URL {
    let destination = directory.appendingPathComponent("\(name).\(url.pathExtension)")
    if copyfile(url.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE | COPYFILE_DATA)) != 0 {
        try FileManager.default.copyItem(at: url, to: destination)
    }
    return destination
}

/// Bytes this process has read from disks so far.
private func diskBytesRead() -> UInt64 {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? info.ri_diskio_bytesread : 0
}

private func fileMB(_ url: URL) -> Double {
    Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) / 1e6
}

/// Run `body` on a utility-QoS thread, as the sweep reads, and time it there.
private func onUtility<T>(_ body: @escaping @Sendable () -> T) -> (T, Double) {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: (T, Double)?
    let thread = Thread {
        let started = Trace.now()
        let value = body()
        result = (value, Trace.ms(since: started))
        done.signal()
    }
    thread.qualityOfService = .utility
    thread.start()
    done.wait()
    return result!
}

/// The main run loop sleeps until work arrives (a batch is a main-queue block): its busy time is the pipeline's alone.
private func spinRunLoop(seconds: Double, until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while !done() && Date() < deadline { RunLoop.main.run(mode: .default, before: deadline) }
}

/// Images of `folder` (not its subfolders), in name order.
private func imageFiles(in folder: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".md") }.sorted().map { folder.appendingPathComponent($0) }
}

private func median(_ values: [Double]) -> Double { values.isEmpty ? .nan : values.sorted()[values.count / 2] }
