import Foundation
import Metal
import PeekabooCore

/// `peekaboo-bench pipeline [--corpus DIR] [--trace steady|burst|ab|random|all] [--screen PX] [--quick] [--cold]
/// [--all-previews] [--metadata] [--export]`
///
/// `--cold` starts each trace right after the first image is sharp, without the background preview sweep (as when
/// the user starts browsing a folder at once): first-pixel latency is then measured instead of hidden by a warm
/// preview cache. `--all-previews` restores the old planner rule that also prefetched expensive previews inside the
/// screen-tier window (A/B against the default). `--metadata` gives the folder to the metadata sweep (#168) as the
/// trace starts, as the viewer does once a folder's tags are read: with a large folder it reads all along the trace
/// (one arm per run: A/B against a run without it; the lines end with the files it read during the trace). `--export` exports
/// the folder's photos meanwhile, one after another at 2,048 px, as a batch of them does (#127: `PhotoExporter` on one utility
/// thread, which gives way between two photos), over and over until the trace ends (A/B likewise; the lines end with how many, and how long each took).
///
/// Replays navigation traces against the real decoder and reports, per trace, the share of navigations that found
/// the sharp tier cached (hit rate), time-to-first-pixel, time-to-early (the first screen-or-better tier, an early
/// rendition of a progressive JPEG included) and time-to-sharp (exact) percentiles, decode/waste counts, the
/// main-thread cost of `navigate`, and the pipeline's whole main-thread time per navigation with the longest run-loop
/// iteration (deliveries, evictions, releases, replans: what a key press can queue behind). The corpus defaults to
/// `$PEEKABOO_CORPUS` (its `nav` subfolder when present).
func runPipelineBench(_ args: ArraySlice<String>) throws {
    var corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
    var traceName = "all"
    var screen = 3456
    var quick = false
    var options = ReplayOptions()
    var listing: Int?
    var rest = args
    while let arg = rest.popFirst() {
        switch arg {
        case "--corpus": corpus = rest.popFirst()
        case "--trace": traceName = rest.popFirst() ?? "all"
        case "--screen": screen = Int(rest.popFirst() ?? "") ?? screen
        case "--quick": quick = true
        case "--cold": options.cold = true
        case "--all-previews": options.allPreviews = true
        case "--metadata": options.metadata = true
        case "--export": options.export = true
        case "--listing": listing = Int(rest.popFirst() ?? "") ?? 10_000
        default: throw BenchError.usage("unknown option \(arg)")
        }
    }
    if let listing { return try runListingBench(count: listing) }
    guard let corpus else { throw BenchError.usage("pass --corpus DIR or set PEEKABOO_CORPUS") }
    var folder = URL(fileURLWithPath: corpus)
    if FileManager.default.fileExists(atPath: folder.appendingPathComponent("nav").path) {
        folder = folder.appendingPathComponent("nav")
    }
    guard let device = MTLCreateSystemDefaultDevice() else { throw BenchError.usage("no Metal device") }

    // Folder listing (getattrlistbulk + natural keys), warm.
    _ = try FolderScanner.scan(folder)
    var scanTimes: [Double] = []
    var files: [ImageFile] = []
    for _ in 0..<5 {
        let start = Trace.now()
        files = try FolderScanner.scan(folder)
        scanTimes.append(Trace.ms(since: start))
    }
    guard files.count >= 8 else { throw BenchError.usage("need at least 8 images in \(folder.lastPathComponent)") }
    print("pipeline bench: \(files.count) files, screen \(screen) px, scan median \(fmt(median(scanTimes))) ms"
          + (options.cold ? ", cold (no sweep, no settle)" : "") + (options.allPreviews ? ", all previews" : "")
          + (options.metadata ? ", metadata sweep" : "") + (options.export ? ", exporting" : ""))

    let traces = makeTraces(count: files.count, quick: quick).filter { traceName == "all" || $0.name == traceName }
    guard !traces.isEmpty else { throw BenchError.usage("unknown trace \(traceName)") }
    print("trace    events  hit%  px@0%  first-pixel p50/p90/p99 ms  early p50/p90/p99 ms   sharp p50/p90/p99 ms   decodes"
          + " wasted  nav() p50/p99 µs  main ms/nav max")
    for trace in traces {
        let result = try replay(trace, files: files, device: device, screen: screen, options: options)
        print(result.line(trace.name))
    }
}

private enum BenchError: Error, CustomStringConvertible {
    case usage(String)
    var description: String { if case .usage(let m) = self { return m }; return "" }
}

private struct NavEvent {
    let atMs: Double
    let index: Int
    let isRepeat: Bool
    /// The user stops here (time-to-sharp is measured only for such events).
    let dwell: Bool
}

private struct NavTrace {
    let name: String
    let events: [NavEvent]
    let tailMs: Double
}

private func makeTraces(count: Int, quick: Bool) -> [NavTrace] {
    let scale = quick ? 0.5 : 1.0
    var traces: [NavTrace] = []
    // Steady 1/s forward.
    let steadySteps = min(count - 1, Int(15 * scale))
    traces.append(NavTrace(name: "steady", events: (1...steadySteps).map {
        NavEvent(atMs: Double($0) * 1000, index: $0, isRepeat: false, dwell: true)
    }, tailMs: 1500))
    // Key repeat at 30/s for 2 s, then a dwell; twice.
    var burst: [NavEvent] = []
    var t = 500.0, i = 0
    for _ in 0..<2 {
        for step in 0..<60 where i + 1 < count {
            i += 1
            t += 33.3
            burst.append(NavEvent(atMs: t, index: i, isRepeat: step > 0, dwell: false))
        }
        if let last = burst.popLast() { burst.append(NavEvent(atMs: last.atMs, index: last.index, isRepeat: last.isRepeat, dwell: true)) }
        t += 1500
    }
    traces.append(NavTrace(name: "burst", events: burst, tailMs: 1500))
    // A/B toggling every 700 ms.
    let a = count / 2
    traces.append(NavTrace(name: "ab", events: (1...Int(12 * scale)).map {
        NavEvent(atMs: Double($0) * 700, index: $0 % 2 == 1 ? a + 1 : a, isRepeat: false, dwell: true)
    }, tailMs: 1000))
    // Random jumps with an 800 ms dwell (deterministic LCG).
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    var randomEvents: [NavEvent] = []
    for n in 1...Int(15 * scale) {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        randomEvents.append(NavEvent(atMs: Double(n) * 800, index: Int(seed >> 33) % count, isRepeat: false, dwell: true))
    }
    traces.append(NavTrace(name: "random", events: randomEvents, tailMs: 1200))
    return traces
}

private struct ReplayResult {
    var events = 0
    var hits = 0
    var pixelAtArrival = 0
    var firstPixel: [Double] = []
    /// First screen-or-better tier, an early (approximate) rendition included.
    var early: [Double] = []
    var sharp: [Double] = []
    var censoredSharp = 0
    var decodes = 0
    var wasted = 0
    var navigateMicros: [Double] = []
    /// Main-thread busy time of every run-loop iteration during the trace (ms).
    var mainBusy: [Double] = []
    /// Files the metadata sweep read while the trace played, as far as its batches had landed (they come at most 0.5 s
    /// apart: the last one can be that far behind); what it read while the first image settled is not counted (nil: no
    /// sweep).
    var metadataRead: Int?
    /// How long each photo took that was exported while the trace played (ms; nil: none was to be).
    var exports: [Double]?

    func line(_ name: String) -> String {
        func pct(_ values: [Double]) -> String {
            values.isEmpty ? "—" : [0.5, 0.9, 0.99].map { fmt(percentile(values, $0)) }.joined(separator: "/")
        }
        let hitRate = events == 0 ? 0 : 100 * Double(hits) / Double(events)
        let pixelRate = events == 0 ? 0 : 100 * Double(pixelAtArrival) / Double(events)
        let censored = censoredSharp > 0 ? " (+\(censoredSharp) not sharp)" : ""
        return name.padding(toLength: 9, withPad: " ", startingAt: 0)
            + String(format: "%6d %5.0f %6.0f  ", events, hitRate, pixelRate)
            + pct(firstPixel).padding(toLength: 26, withPad: " ", startingAt: 0)
            + pct(early).padding(toLength: 23, withPad: " ", startingAt: 0)
            + (pct(sharp) + censored).padding(toLength: 23, withPad: " ", startingAt: 0)
            + String(format: "%7d %6d  ", decodes, wasted)
            + "\(fmt(percentile(navigateMicros, 0.5)))/\(fmt(percentile(navigateMicros, 0.99)))".padding(toLength: 16, withPad: " ", startingAt: 0)
            + String(format: "  %.2f %.2f", events == 0 ? 0 : mainBusy.reduce(0, +) / Double(events), mainBusy.max() ?? 0)
            + (metadataRead.map { "  sweep read \($0)" } ?? "")
            + (exports.map { "  exported \($0.count), \(fmt(median($0))) ms each" } ?? "")
    }
}

private struct ReplayOptions {
    var cold = false
    var allPreviews = false
    var metadata = false
    var export = false
}

/// A batch of exports that runs until `end`, on a serial utility queue as the app's.
private final class ExportLoad: @unchecked Sendable {
    private let queue = DispatchQueue(label: "peekaboo.bench.exports", qos: .utility), lock = NSLock()
    private var ends = false, times: [Double] = []

    init(_ files: [ImageFile], _ device: MTLDevice, givingWay: @escaping (_ ends: () -> Bool) -> Void) throws {
        let exporter = PhotoExporter(try ExportRecipe("size=2048"), device: device)
        queue.async { [self] in
            var next = 0
            while true {
                givingWay { lock.withLock { ends } }
                if lock.withLock({ ends }) { return }
                let start = Trace.now()
                if (try? exporter.data(for: ExportPhoto(file: files[next % files.count]))) != nil { times.append(Trace.ms(since: start)) }
                next += 1
            }
        }
    }

    /// Ends it after the photo at hand; returns how long each took.
    func end() -> [Double] {
        lock.withLock { ends = true }
        return queue.sync { times }
    }
}

private func replay(_ trace: NavTrace, files: [ImageFile], device: MTLDevice, screen: Int,
                    options: ReplayOptions) throws -> ReplayResult {
    var config = PipelineConfig(screenLongSide: screen)
    config.monitorsMemoryPressure = false
    if options.cold {
        config.sweepLanes = 0
        config.quickLookSweep = false
        config.tuning.sweepEnabled = false
    }
    if options.allPreviews { config.tuning.screenWindowCheapPreviewsOnly = false }
    let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
    var result = ReplayResult()
    // Measurement of the navigation in progress.
    var target: ImageFile?
    var navigatedAt: UInt64 = 0
    var firstPixelAt: UInt64?
    var earlyAt: UInt64?
    var sharpAt: UInt64?
    var measureSharp = false
    pipeline.onDecoded = { file, image in
        guard file == target else { return }
        let now = Trace.now()
        if firstPixelAt == nil { firstPixelAt = now }
        if image.tier >= .screen && earlyAt == nil { earlyAt = now }
        if image.tier >= .screen && !image.isApproximate && sharpAt == nil { sharpAt = now }
    }
    func finish() {
        guard target != nil else { return }
        if let firstPixelAt { result.firstPixel.append(Double(firstPixelAt &- navigatedAt) / 1e6) }
        if measureSharp {
            if let earlyAt { result.early.append(Double(earlyAt &- navigatedAt) / 1e6) }
            if let sharpAt { result.sharp.append(Double(sharpAt &- navigatedAt) / 1e6) } else { result.censoredSharp += 1 }
        }
    }

    // Open the first image of the trace and let the cache settle, as after opening a file.
    let startIndex = max(0, (trace.events.first?.index ?? 1) - 1)
    pipeline.setFiles(files, index: trace.name == "ab" ? trace.events[0].index : startIndex)
    let current = pipeline.currentFile!
    if options.metadata { pipeline.sweepMetadata(of: files) }
    spinRunLoop(until: Date().addingTimeInterval(5)) { pipeline.best(for: current).map { $0.tier >= .screen } == true }
    if !options.cold { spinRunLoop(until: Date().addingTimeInterval(0.8)) { false } }
    let decodesBefore = pipeline.stats.decodes, wastedBefore = pipeline.stats.wasted
    let metadataBefore = pipeline.metadataPass.read

    // Busy time of each main run-loop iteration (woken → about to sleep) while the trace plays.
    let busy = BusyMeter()
    let observer = CFRunLoopObserverCreateWithHandler(
        nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
        if activity == .afterWaiting { busy.woke = Trace.now() } else { busy.sleeping() }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode) }

    let exports = options.export ? try ExportLoad(files, device, givingWay: pipeline.givingWay()) : nil
    let origin = Trace.now()
    for event in trace.events {
        let due = origin + UInt64(event.atMs * 1e6)
        while Trace.now() < due {
            // Sleep until the event (pipeline work wakes the run loop); polling would count as main-thread time.
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(Double(due &- Trace.now()) / 1e9))
        }
        finish()
        let file = files[event.index]
        let start = Trace.now()
        pipeline.navigate(to: event.index, isRepeat: event.isRepeat)
        result.navigateMicros.append(Double(Trace.now() &- start) / 1e3)
        target = file
        navigatedAt = start
        measureSharp = event.dwell
        firstPixelAt = nil
        earlyAt = nil
        sharpAt = nil
        if let best = pipeline.best(for: file) {
            firstPixelAt = start
            result.pixelAtArrival += 1
            if best.tier >= .screen {
                earlyAt = start
                sharpAt = start
                result.hits += 1
            }
        }
        result.events += 1
    }
    spinRunLoop(until: Date().addingTimeInterval(trace.tailMs / 1000)) { false }
    finish()
    result.decodes = pipeline.stats.decodes - decodesBefore
    result.wasted = pipeline.stats.wasted - wastedBefore
    result.mainBusy = busy.iterations
    result.exports = exports?.end()
    if options.metadata { result.metadataRead = pipeline.metadataPass.read - metadataBefore }
    return result
}

/// Main-thread busy time per run-loop iteration (main thread only).
private final class BusyMeter {
    var woke: UInt64 = 0
    private(set) var iterations: [Double] = []

    func sleeping() {
        guard woke != 0 else { return }
        iterations.append(Double(Trace.now() &- woke) / 1e6)
        woke = 0
    }
}

private func spinRunLoop(until deadline: Date, _ done: () -> Bool) {
    // `done` can only change when pipeline work runs, which wakes the run loop.
    while !done() && Date() < deadline { RunLoop.main.run(mode: .default, before: deadline) }
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

private func median(_ values: [Double]) -> Double { percentile(values, 0.5) }

private func fmt(_ value: Double) -> String {
    if value.isNaN { return "—" }
    return value < 10 ? String(format: "%.1f", value) : String(format: "%.0f", value)
}

/// `--listing N`: folder listing and Finder-order sorting on N synthetic files in a temporary directory, and the other
/// orders of `[general] sort`.
private func runListingBench(count: Int) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-listing-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stems = ["IMG_", "DSC0", "photo (", "Screenshot 2026-11-24 at ", "스크린샷 2026-11-24 오후 ", "P10", "_MG_"]
    // Dates and sizes shuffled against the names (sparse lengths: nothing is written), so that the other orders of
    // `[general] sort` sort as for a real folder, not an array already in order (#118).
    var generator = SystemRandomNumberGenerator()
    let ranks = Array(0..<count).shuffled(using: &generator)
    for i in 0..<count {
        let stem = stems[i % stems.count]
        let name = stem.hasSuffix("(") ? "\(stem)\(i)).jpg" : "\(stem)\(i).\(i % 5 == 0 ? "heic" : "jpg")"
        let path = directory.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: path, contents: nil)
        truncate(path, off_t(1 + (ranks[i] * 7_919) % count) * 1_024)
        var times = [timespec(tv_sec: 1_700_000_000 + ranks[i] * 61, tv_nsec: 0),
                     timespec(tv_sec: 1_700_000_000 + ranks[i] * 61, tv_nsec: 0)]
        utimensat(AT_FDCWD, path, &times, 0)
    }
    func measure(_ label: String, _ body: () throws -> Int) rethrows {
        var times: [Double] = []
        var n = 0
        _ = try body()
        for _ in 0..<7 {
            let start = Trace.now()
            n = try body()
            times.append(Trace.ms(since: start))
        }
        print("\(label.padding(toLength: 46, withPad: " ", startingAt: 0)) n=\(n)  median \(fmt(median(times))) ms")
    }
    print("listing bench: \(count) files")
    try measure("getattrlistbulk (name, type, mtime, flags, id)") { try FolderScanner.listBulk(directory)?.count ?? -1 }
    try measure("FileManager + lstat (fallback)") { try FolderScanner.listWithFileManager(directory).count }
    let names = try FolderScanner.listBulk(directory)!.map(\.name).shuffled()
    measure("natural keys: build only") { names.reduce(0) { $0 + (NaturalSort.key($1)?.count ?? 0) } }
    let unsupported = names.filter { NaturalSort.key($0) == nil }
    if !unsupported.isEmpty { print("names without a fast key: \(unsupported.count), e.g. \(unsupported.prefix(2))") }
    measure("sort: precomputed natural keys") { NaturalSort.sort(names, by: { $0 }).count }
    measure("sort: localizedStandardCompare") { names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.count }
    try measure("FolderScanner.scan (list + filter + sort)") { try FolderScanner.scan(directory).count }
    // `[general] sort` (#118): the other orders arrange the Finder-ordered listing (dates and sizes it returned).
    for order in FileOrder.allCases where order != .name {
        try measure("FolderScanner.scan, sort = \(order.rawValue)") { try FolderScanner.scan(directory, order: order).count }
    }
    // The arrangement alone, what an order adds to the listing at launch.
    let listed = try FolderScanner.scan(directory)
    for order in FileOrder.allCases where order != .name {
        measure("FileOrder.arrange, sort = \(order.rawValue)") { order.arrange(listed).count }
    }
    let same = NaturalSort.sort(names, by: { $0 }) == names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    print("natural keys agree with localizedStandardCompare: \(same)")
}
