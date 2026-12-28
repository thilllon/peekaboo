import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// Test double: configurable per-tier latency and lane, records every call. Thread-safe.
final class FakeDecoder: ImageDecoder, @unchecked Sendable {
    struct Call {
        let url: URL
        let tier: Tier
        let start: UInt64
        /// When the decode returned (nil while it runs).
        var end: UInt64?
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _probes: [URL] = []
    private var inFlight: [DecodeLane: Int] = [:]
    private var _maxInFlight: [DecodeLane: Int] = [:]
    private var _maxTotal = 0
    private var total = 0
    var latencyMs: [Tier: Double]
    var lanes: [Tier: DecodeLane]
    var failing: Set<String> = []
    /// The tiers of the `failing` files that fail (all by default).
    var failingTiers: Set<Tier> = Set(Tier.allCases)
    /// Time a metadata probe takes (a slow volume, a RAW file).
    var probeDelayMs: Double = 0
    /// Runs on the decoding thread in place of the latency sleep, for the decodes it returns true for: a test holds
    /// such a decode there until something else has happened.
    var hold: (@Sendable (URL, Tier) -> Bool)?
    /// Pixel size per tier (the pool rounds every buffer up to 1 MB, so each cached tier costs 1 MB).
    let fullWidth: Int, fullHeight: Int

    init(latencyMs: [Tier: Double] = [.preview: 2, .screen: 20, .full: 40],
         lanes: [Tier: DecodeLane] = [.preview: .general, .screen: .hardware, .full: .hardware],
         fullSize: (Int, Int) = (4000, 3000)) {
        self.latencyMs = latencyMs
        self.lanes = lanes
        (fullWidth, fullHeight) = fullSize
    }

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    var probes: [URL] { lock.lock(); defer { lock.unlock() }; return _probes }
    func maxInFlight(_ lane: DecodeLane) -> Int { lock.lock(); defer { lock.unlock() }; return _maxInFlight[lane] ?? 0 }
    var maxTotalInFlight: Int { lock.lock(); defer { lock.unlock() }; return _maxTotal }
    /// Decodes running now.
    var inFlightNow: Int { lock.lock(); defer { lock.unlock() }; return total }

    func calls(_ tier: Tier) -> [Call] { calls.filter { $0.tier == tier } }

    func probe(_ url: URL) throws -> ImageInfo {
        lock.lock(); _probes.append(url); lock.unlock()
        if probeDelayMs > 0 { usleep(useconds_t(probeDelayMs * 1000)) }
        return ImageInfo(pixelWidth: fullWidth, pixelHeight: fullHeight, orientation: .up, typeIdentifier: "public.jpeg",
                         hasAlpha: false, hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        let lane = self.lane(for: url, info: nil, tier: tier)
        lock.lock()
        let call = _calls.count
        _calls.append(Call(url: url, tier: tier, start: Trace.now()))
        inFlight[lane, default: 0] += 1
        total += 1
        _maxInFlight[lane] = max(_maxInFlight[lane] ?? 0, inFlight[lane]!)
        _maxTotal = max(_maxTotal, total)
        let latency = latencyMs[tier] ?? 1
        let fails = failing.contains(url.lastPathComponent) && failingTiers.contains(tier)
        lock.unlock()
        if hold?(url, tier) != true { usleep(useconds_t(latency * 1000)) }
        lock.lock()
        inFlight[lane, default: 1] -= 1
        total -= 1
        _calls[call].end = Trace.now()
        lock.unlock()
        if fails { throw DecodeError.unreadable(url.lastPathComponent) }
        let side = tier == .preview ? 64 : tier == .screen ? 128 : 256
        guard let pixels = pool.make(width: side, height: side * 3 / 4, layout: .bgra8, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw DecodeError.outOfMemory }
        return DecodedImage(pixels: pixels, tier: tier, fullWidth: fullWidth, fullHeight: fullHeight, orientation: .up,
                            isHDR: false, decodeNanos: UInt64(latency * 1e6))
    }

    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { lanes[tier] ?? .general }
}

/// A value shared with other threads.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    func mutate(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}

/// When a wait of `seconds` for a condition gives up. One of a second or more is for something that must happen: it ends when
/// that has happened, and its limit only ends a test that fails, so it is half a minute at least (a thread of a busy Mac may
/// get nothing done for seconds). A shorter one says how long something must not happen, and is taken as it is.
func giveUp(after seconds: TimeInterval) -> Date { Date().addingTimeInterval(seconds < 1 ? seconds : max(seconds, 30)) }

/// Shared helpers for pipeline tests (main-thread run-loop spinning, fake folders).
class PipelineTestCase: XCTestCase {
    var device: MTLDevice!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        self.device = device
    }

    func makeFiles(_ count: Int, ext: String = "jpg") -> [ImageFile] {
        (0..<count).map { i in
            let name = String(format: "img%04d.\(ext)", i)
            return ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name)"), name: name, byteSize: 1000,
                             modified: 1, fileID: UInt64(i + 1))
        }
    }

    func makePipeline(_ decoder: ImageDecoder, configure: (inout PipelineConfig) -> Void = { _ in }) -> ImagePipeline {
        makePipeline(decoder, quickLook: nil, configure: configure)
    }

    /// `quickLook` replaces QuickLook's thumbnail generator (for `quickLookSweep = true`).
    func makePipeline(_ decoder: ImageDecoder, quickLook: DecodeScheduler.QuickLookSource?,
                      configure: (inout PipelineConfig) -> Void = { _ in }) -> ImagePipeline {
        var config = PipelineConfig(screenLongSide: 1024, previewLongSide: 256, memoryBudget: 1 << 30)
        config.readAhead = false
        config.monitorsMemoryPressure = false
        config.sweepLanes = 0
        config.quickLookSweep = false
        configure(&config)
        let pool = PixelBufferPool(device: device)
        if let quickLook { return ImagePipeline(decoder: decoder, pool: pool, config: config, quickLook: quickLook) }
        return ImagePipeline(decoder: decoder, pool: pool, config: config)
    }

    @discardableResult
    func spin(timeout: TimeInterval = 2, until condition: () -> Bool) -> Bool {
        let deadline = giveUp(after: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        return condition()
    }

    func spin(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
    }

    func has(_ pipeline: ImagePipeline, _ file: ImageFile, _ tier: Tier) -> Bool {
        pipeline.cachedTiers(for: file).contains(tier)
    }
}

final class PipelineTests: PipelineTestCase {
    func testVisiblePreviewArrivesBeforeScreenThenNeighboursPrefetch() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(20)
        var arrivals: [(ImageFile, Tier)] = []
        // The sharp tier takes until the preview, asked for beside it, is here (however late this machine gives its thread a
        // turn), or as long as a wait here lasts.
        let hasPreview = LockedValue(false), visible = files[0].url
        decoder.hold = { url, tier in
            guard url == visible, tier == .screen else { return false }
            let deadline = Date().addingTimeInterval(10)
            while !hasPreview.value, Date() < deadline { usleep(1000) }
            return true
        }
        pipeline.onDecoded = { file, image in
            arrivals.append((file, image.tier))
            if file == files[0], image.tier == .preview { hasPreview.value = true }
        }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        let first = arrivals.filter { $0.0 == files[0] }.map(\.1)
        XCTAssertEqual(first.first, .preview, "first pixel comes from the cheap preview")
        XCTAssertTrue(first.contains(.screen))
        XCTAssertTrue(spin { self.has(pipeline, files[1], .screen) }, "next image is prefetched")
        XCTAssertEqual(pipeline.info(for: files[0])?.pixelWidth, 4000, "metadata rides along with the first decode")
        XCTAssertTrue((1...2).contains(decoder.probes.filter { $0 == files[0].url }.count),
                      "probed with the first decode, not with every tier")
        pipeline.navigate(to: 1, isRepeat: false)
        XCTAssertEqual(pipeline.stats.hits, 1)
        XCTAssertEqual(pipeline.best(for: files[1])?.tier, .screen)
    }

    /// `setFiles(keepingDirection:)`: the set changed around the user (the file on screen left it, an undo brought one
    /// back) and put another file on screen, which is no step: browsing backwards stays backwards, at either end too,
    /// and the file it shows counts as a prefetch hit. A new set is a navigation, as before.
    func testASetChangeThatKeepsTheDirectionIsNoStep() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(10)
        pipeline.setFiles(files, index: 6)
        pipeline.navigate(to: 5, isRepeat: false)
        pipeline.navigate(to: 4, isRepeat: false)
        XCTAssertEqual(pipeline.navigation.direction, -1)
        let history = pipeline.navigation.history
        XCTAssertTrue(spin { self.has(pipeline, files[3], .screen) }, "the image behind is prefetched")
        // The file on screen leaves: the one before it shows.
        var without = files
        without.remove(at: 4)
        let hits = pipeline.stats.hits, epoch = pipeline.navigation.epoch
        pipeline.setFiles(without, index: 3, keepingDirection: true)
        XCTAssertEqual(pipeline.currentFile, files[3])
        XCTAssertEqual(pipeline.navigation.direction, -1)
        XCTAssertEqual(pipeline.navigation.history, history)
        XCTAssertEqual(pipeline.navigation.epoch, epoch + 1)
        XCTAssertEqual(pipeline.stats.hits, hits + 1)
        // It comes back on screen (an undo): one image ahead of the cursor, still no step forwards.
        pipeline.setFiles(files, index: 4, keepingDirection: true)
        XCTAssertEqual(pipeline.currentFile, files[4])
        XCTAssertEqual(pipeline.navigation.direction, -1)
        XCTAssertEqual(pipeline.navigation.history, history)
        // Forwards at the last file, which leaves: the one before it shows, and the direction stays forwards.
        pipeline.navigate(to: 8, isRepeat: false)
        pipeline.navigate(to: 9, isRepeat: false)
        pipeline.setFiles(Array(files.prefix(9)), index: 8, keepingDirection: true)
        XCTAssertEqual(pipeline.currentFile, files[8])
        XCTAssertEqual(pipeline.navigation.direction, 1)
        // Another set is a navigation: a jump to its file.
        pipeline.navigate(to: 7, isRepeat: false)
        pipeline.setFiles(Array(files.prefix(3)), index: 0)
        XCTAssertEqual(pipeline.navigation.direction, 1)
        // Wherever the cursor was in the set before: the places of the two sets have nothing to do with each other (#231).
        for (last, steps) in [(1, [1]), (0, [2, 1, 0]), (3, [4, 3]), (2, [3, 2])] {
            pipeline.setFiles(files, index: 9)
            for step in steps { pipeline.navigate(to: step, isRepeat: false) }
            XCTAssertEqual(pipeline.index, last)
            let other = (0..<10).map { ImageFile(url: URL(fileURLWithPath: "/other/\($0).jpg"), name: "\($0).jpg", byteSize: 1, modified: 1, fileID: 0) }
            pipeline.setFiles(other, index: last == 1 || last == 0 ? 0 : 2)
            XCTAssertEqual(pipeline.navigation.direction, 1, "from place \(last)")
            XCTAssertTrue(pipeline.navigation.history.isEmpty, "from place \(last)")
            XCTAssertEqual(pipeline.navigation.emaIntervalMs, 1000, "from place \(last)")
        }
        XCTAssertTrue(pipeline.navigation.history.isEmpty)
    }

    func testQueuedJobsCancelOnJump() {
        let decoder = FakeDecoder(latencyMs: [.preview: 30, .screen: 120, .full: 200])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(200)
        pipeline.setFiles(files, index: 0)
        for i in 1...6 {
            spin(for: 0.15)
            pipeline.navigate(to: i, isRepeat: false)
        }
        let jumpTime = Trace.now()
        pipeline.navigate(to: 150, isRepeat: false)
        XCTAssertTrue(spin(timeout: 3) { self.has(pipeline, files[150], .screen) })
        spin(for: 0.3)
        let late = decoder.calls.filter { $0.start > jumpTime + 2_000_000 }
        XCTAssertFalse(late.isEmpty)
        for call in late {
            let index = files.firstIndex { $0.url == call.url }!
            XCTAssertLessThanOrEqual(abs(index - 150), 48, "queued work of the old window must not start after the jump")
        }
    }

    func testSkimmingDecodesPreviewsOnlyAndScreenAfterDwell() {
        let decoder = FakeDecoder(latencyMs: [.preview: 2, .screen: 60, .full: 100])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(100)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        spin(for: 0.3)
        var visibleAt: [(start: UInt64, index: Int)] = []
        for i in 1...25 {
            pipeline.navigate(to: i, isRepeat: i > 1)
            visibleAt.append((Trace.now(), i))
            spin(for: 0.03)
        }
        let releasedAt = Trace.now()
        let minimumDwellMs = PrefetchTuning().dwellMinMs
        // No screen-tier decode may start for the image on screen before the adaptive dwell while key-repeating
        // (a slow machine may stretch an interval past the dwell; then the decode is legitimate).
        for call in decoder.calls(.screen) where call.start > visibleAt[1].start && call.start < releasedAt {
            let visible = visibleAt.last { $0.start <= call.start }!
            let shownFor = Double(call.start &- visible.start) / 1e6
            if files.firstIndex(where: { $0.url == call.url }) == visible.index {
                XCTAssertGreaterThanOrEqual(shownFor, minimumDwellMs - 1, "screen decode of the visible image while skimming")
            }
        }
        XCTAssertTrue(spin(timeout: 2) { self.has(pipeline, files[25], .screen) }, "visible screen tier arrives after the dwell")
        if let call = decoder.calls(.screen).first(where: { $0.url == files[25].url }), call.start > visibleAt.last!.start {
            let waited = Double(call.start &- visibleAt.last!.start) / 1e6
            XCTAssertGreaterThanOrEqual(waited, minimumDwellMs - 1, "screen tier waits for the adaptive dwell")
        }
        XCTAssertGreaterThan(pipeline.cachedTiers(for: files[24]).count + pipeline.cachedTiers(for: files[20]).count, 0,
                             "previews were shown while skimming")
    }

    func testABPartnerIsPinnedUnderTightBudget() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { config in
            config.screenBudget = 3 << 20
            config.fullBudget = 2 << 20
        }
        let files = makeFiles(40)
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { self.has(pipeline, files[10], .screen) })
        for target in [11, 10, 11, 10, 11] {
            spin(for: 0.25)
            pipeline.navigate(to: target, isRepeat: false)
        }
        XCTAssertTrue(pipeline.navigation.isAB)
        spin(for: 0.6)
        XCTAssertEqual(Set(pipeline.pinnedFiles.map(\.name)), [files[11].name, files[10].name])
        XCTAssertTrue(has(pipeline, files[10], .screen) || has(pipeline, files[10], .full))
        XCTAssertTrue(has(pipeline, files[11], .screen) || has(pipeline, files[11], .full))
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .screen), 3 << 20)
    }

    /// `prefetchHints` (the next and previous burst's first photos, #106): once the neighbours are decoded and nothing
    /// runs, the hinted photos' screen tiers are prefetched (far as they are, they are kept), and a step there is a hit.
    /// Without hints nothing that far is decoded.
    func testHintedPhotosArePrefetchedOnceTheNeighboursAre() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(200)
        pipeline.setFiles(files, index: 50)
        XCTAssertTrue(spin { self.has(pipeline, files[51], .screen) })
        spin(for: 0.3)
        XCTAssertFalse(decoder.calls(.screen).contains { $0.url == files[150].url || $0.url == files[5].url },
                       "nothing far is decoded without hints")
        var asked = 0
        pipeline.prefetchHints = { i in asked += 1; return [i + 100, i - 45] }
        XCTAssertTrue(spin { self.has(pipeline, files[150], .screen) && self.has(pipeline, files[5], .screen) })
        XCTAssertGreaterThan(asked, 0)
        let screens = decoder.calls(.screen).map(\.url)
        let firstHinted = screens.firstIndex(of: files[150].url) ?? 0
        XCTAssertTrue(screens.prefix(firstHinted).contains(files[51].url), "the neighbours came first")
        spin(for: 0.3)
        XCTAssertTrue(has(pipeline, files[150], .screen), "kept, far as it is")
        let hits = pipeline.stats.hits
        pipeline.navigate(to: 150, isRepeat: false)
        XCTAssertEqual(pipeline.stats.hits, hits + 1, "the step to a hinted photo is a hit")
        XCTAssertEqual(pipeline.best(for: files[150])?.tier, .screen)
        // No hints: nothing that far is asked for any more.
        pipeline.prefetchHints = nil
        let calls = decoder.calls(.screen).count
        spin(for: 0.3)
        XCTAssertFalse(decoder.calls(.screen).dropFirst(calls).contains { $0.url == files[105].url })
    }

    func testEvictionKeepsBudgetAndDropsFarthestETA() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { config in
            config.screenBudget = 4 << 20
            config.previewBudget = 64 << 20
        }
        let files = makeFiles(60)
        pipeline.setFiles(files, index: 0)
        for i in 1...20 {
            spin(for: 0.12)
            pipeline.navigate(to: i, isRepeat: false)
        }
        spin(for: 0.3)
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .screen), 4 << 20)
        XCTAssertGreaterThan(pipeline.stats.evictions, 0)
        XCTAssertTrue(has(pipeline, files[20], .screen), "current image is pinned")
        XCTAssertFalse(has(pipeline, files[2], .screen), "far behind (largest ETA) goes first")
        let cached = Tier.allCases.reduce(0) { $0 + pipeline.cachedBytes(for: $1) }
        XCTAssertEqual(pipeline.stats.cachedBytes, cached)
    }

    /// Steps that go burst after burst (`browsingOrder`: eight cameras in turn) decode the burst's photos alone, each once: what
    /// is ahead there is neither dropped when it lands nor evicted from a budget that is over, though its position is the
    /// farthest: the other cameras' photos decoded before go first. Memory pressure keeps the photos nearest there too. While
    /// the bursts are being made again what is decoded stays.
    func testWhatIsKeptGoesByTheBursts() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { config in
            config.screenBudget = 6 << 20
            config.sweepLanes = 0
        }
        let cameras = 8, files = makeFiles(cameras * 20)
        var entries: [URL: CaptureIndex.Entry] = [:]
        for (i, file) in files.enumerated() {
            entries[file.url] = CaptureIndex.Entry(stamp: FileStamp(file)!, metadata: CaptureMetadata(
                time: CaptureTime(local: Double(i / cameras)), camera: "camera \(i % cameras)"))
        }
        let bursts = Bursts(files, index: CaptureIndex(entries: entries, isComplete: true), gap: 2, interleaved: true)
        var order = BrowsingOrder.positions
        pipeline.browsingOrder = { order }
        func photo(_ k: Int) -> ImageFile { files[3 + k * cameras] }  // the fourth camera's
        pipeline.setFiles(files, index: 3)
        let before = [files[2], files[4], files[5]]  // decoded before the user turns to the bursts
        XCTAssertTrue(spin { ([files[3]] + before).allSatisfy { self.has(pipeline, $0, .screen) } })
        order = .bursts(bursts)
        pipeline.prefetchHintsChanged()
        XCTAssertTrue(spin { self.has(pipeline, photo(1), .screen) && self.has(pipeline, photo(2), .screen) })
        spin(for: 0.3)
        XCTAssertTrue([0, 1, 2].allSatisfy { has(pipeline, photo($0), .screen) }, "evicted for other cameras' photos")
        for k in 1...15 {
            spin(for: 0.15)
            XCTAssertTrue(spin { self.has(pipeline, photo(k), .screen) }, "\(k) not decoded ahead")
            pipeline.navigate(to: 3 + k * cameras, isRepeat: false, heading: 1)
        }
        spin(for: 0.3)
        XCTAssertGreaterThan(pipeline.stats.evictions, 0)
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .screen), 6 << 20)
        let decoded = decoder.calls(.screen).map(\.url)
        XCTAssertEqual(decoded.count, Set(decoded).count, "decoded again: \(decoded.map(\.lastPathComponent))")
        // And the last of the third camera's, which lies before the first of the fourth's.
        XCTAssertTrue(Set(decoded).isSubset(of: (0..<20).map { photo($0).url } + (before + [files[2 + 19 * cameras]]).map(\.url)),
                      "\(decoded.map(\.lastPathComponent))")
        for k in [14, 16] { XCTAssertTrue(has(pipeline, photo(k), .screen), "\(k)") }
        XCTAssertFalse(has(pipeline, photo(3), .screen), "far behind goes first")

        // The bursts are being made again, over budget: nothing goes, nor is anything new decoded ahead.
        order = .unknown
        pipeline.prefetchHintsChanged()
        let evictions = pipeline.stats.evictions
        var config = pipeline.config
        config.screenBudget = 3 << 20
        pipeline.updateConfig(config)
        spin(for: 0.3)
        XCTAssertEqual(pipeline.stats.evictions, evictions)
        XCTAssertEqual(decoder.calls(.screen).count, decoded.count)
        order = .bursts(bursts)
        config.screenBudget = 32 << 20
        pipeline.updateConfig(config)
        pipeline.handleMemoryPressure(critical: false)
        XCTAssertTrue(has(pipeline, photo(14), .screen), "one step away")
        for k in 0..<11 { XCTAssertFalse(has(pipeline, photo(k), .screen), "\(k)") }
    }

    func testMemoryPressureTrimsTiers() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 3, .full: 5])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(300)
        pipeline.setFiles(files, index: 100)
        XCTAssertTrue(spin { self.has(pipeline, files[100], .screen) })
        for i in 101...110 {
            spin(for: 0.1)
            pipeline.navigate(to: i, isRepeat: false)
        }
        XCTAssertTrue(spin { self.has(pipeline, files[110], .screen) })
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.has(pipeline, files[110], .full) })
        spin(for: 0.2)
        pipeline.handleMemoryPressure(critical: false)
        for (i, file) in files.enumerated() where i != 110 {
            XCTAssertFalse(has(pipeline, file, .full), "warning drops full resolution of other images")
            if abs(i - 110) > 4 { XCTAssertFalse(has(pipeline, file, .screen)) }
        }
        pipeline.handleMemoryPressure(critical: true)
        for (i, file) in files.enumerated() where i != 110 {
            XCTAssertFalse(has(pipeline, file, .screen), "critical keeps only the current sharp tiers")
            if abs(i - 110) > 32 { XCTAssertFalse(has(pipeline, file, .preview)) }
        }
        XCTAssertTrue(has(pipeline, files[110], .full))
        XCTAssertEqual(pipeline.stats.cachedBytes, Tier.allCases.reduce(0) { $0 + pipeline.cachedBytes(for: $1) })
    }

    func testSetFilesKeepsCacheForSurvivingFiles() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(10)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[1], .screen) && self.has(pipeline, files[0], .screen) })
        let screenDecodesOfOne = { decoder.calls(.screen).filter { $0.url == files[1].url }.count }
        let before = screenDecodesOfOne()
        // Delete image 0: image 1 becomes current at index 0 and must not be decoded again.
        let survivors = Array(files.dropFirst())
        pipeline.setFiles(survivors, index: 0)
        XCTAssertTrue(pipeline.cachedTiers(for: files[0]).isEmpty, "removed files leave the set (set aside)")
        XCTAssertTrue(has(pipeline, files[1], .screen))
        XCTAssertEqual(pipeline.best(for: survivors[0])?.tier, .screen)
        spin(for: 0.1)
        XCTAssertEqual(screenDecodesOfOne(), before, "the surviving screen tier is reused")
        // A file that changed on disk is decoded again.
        let changed = ImageFile(url: files[1].url, name: files[1].name, byteSize: 2000, modified: 2, fileID: 2)
        pipeline.setFiles([changed] + Array(survivors.dropFirst()), index: 0)
        XCTAssertFalse(has(pipeline, changed, .screen))
        XCTAssertTrue(spin { self.has(pipeline, changed, .screen) })
    }

    /// What replacing the set may free, collected from the cached files alone: the best tier of every file that has
    /// pixels, as looking each file of the set up gives it, and of every file set aside.
    func testCachedBestIsTheBestTierOfEveryCachedFile() {
        let pipeline = makePipeline(FakeDecoder())
        let files = makeFiles(40)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) && self.has(pipeline, files[1], .screen) })
        let looked = files.compactMap { pipeline.best(for: $0) }.map { ObjectIdentifier($0.pixels) }
        XCTAssertGreaterThan(looked.count, 1)
        XCTAssertEqual(Set(pipeline.cachedBest.map { ObjectIdentifier($0.pixels) }), Set(looked))
        XCTAssertEqual(pipeline.cachedBest.count, looked.count)
        pipeline.setFiles([files[0]], index: 0)
        XCTAssertEqual(Set(pipeline.cachedBest.map { ObjectIdentifier($0.pixels) }), Set(looked), "set aside")
        pipeline.setFiles([], index: 0, settingAside: false)
        XCTAssertTrue(pipeline.cachedBest.isEmpty)
    }

    /// Files are indexed by name (unique within a folder); a set opened from several folders may repeat a name, and
    /// each file still keeps its own tiers.
    func testFilesWithTheSameNameInDifferentFoldersStayApart() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = ["a", "b", "c"].enumerated().map { i, folder in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/x.jpg"), name: "x.jpg", byteSize: 1000,
                      modified: 1, fileID: UInt64(i + 1))
        }
        pipeline.setFiles(files, index: 1)
        XCTAssertTrue(spin { files.allSatisfy { self.has(pipeline, $0, .screen) } })
        spin(for: 0.1)
        for file in files {
            XCTAssertEqual(decoder.calls(.screen).filter { $0.url == file.url }.count, 1, file.url.path)
        }
        pipeline.setFiles([files[0], files[2]], index: 1)
        XCTAssertTrue(has(pipeline, files[0], .screen))
        XCTAssertTrue(has(pipeline, files[2], .screen))
        XCTAssertTrue(pipeline.cachedTiers(for: files[1]).isEmpty, "a removed file leaves the set (set aside)")
        XCTAssertEqual(pipeline.currentFile?.url, files[2].url)
    }

    /// Folders that share their names (camera folders opened together): every file is found at its own place, by name
    /// and, for a name that repeats, among the files of that name by its URL. A URL listed twice, which no set does
    /// (`BrowseSet` gives every file one place), is found at one of its places: the last, so that a repeat costs one
    /// hash of its name.
    func testEveryFileOfFoldersSharingTheirNamesIsFoundAtItsPlace() {
        let pipeline = makePipeline(FakeDecoder())
        let files = (0..<3).flatMap { folder in
            (0..<50).map { i in
                let name = String(format: "IMG_%04d.jpg", i)
                return ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/\(name)"), name: name, byteSize: 1000,
                                 modified: 1, fileID: UInt64(folder * 100 + i + 1))
            }
        }
        pipeline.setFiles(files, index: 0)
        for (i, file) in files.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
        XCTAssertNil(pipeline.index(of: URL(fileURLWithPath: "/peekaboo-test/3/IMG_0000.jpg")))
        pipeline.setFiles(files + [files[120]], index: 0)
        XCTAssertEqual(pipeline.index(of: files[120].url), 150)
        for (i, file) in files.enumerated() where i != 120 { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
    }

    /// `removeFile(at:)`, as the user moves on from a photo that left a filtered set: the set loses that file in place.
    /// The others keep their tiers (nothing is decoded again) and their places in the lookup, the file on screen stays
    /// with the direction of travel, the removed file's pixels are set aside, the byte counts and the cache's eviction
    /// follow the moved indices, and a decode of the removed file that was running when it left is wasted.
    func testRemovingAFileInPlaceKeepsEveryOtherFile() {
        let decoder = FakeDecoder()
        // A file without pixels (it fails) makes a gap in the cache: the files after it are found only where they
        // moved.
        let files = makeFiles(16)
        decoder.failing = [files[6].name]
        let gate = DispatchSemaphore(value: 0)
        decoder.hold = { url, tier in
            guard url == files[8].url, tier == .screen else { return false }
            gate.wait()
            return true
        }
        let pipeline = makePipeline(decoder)
        pipeline.setFiles(files, index: 4)
        XCTAssertTrue(spin { [3, 4, 5].allSatisfy { self.has(pipeline, files[$0], .screen) } })
        pipeline.navigate(to: 5, isRepeat: false)
        XCTAssertTrue(spin { self.has(pipeline, files[7], .screen) })
        XCTAssertTrue(spin { decoder.calls(.screen).contains { $0.url == files[8].url } },
                      "the held decode did not start")
        XCTAssertTrue(pipeline.cachedTiers(for: files[6]).isEmpty)
        let screenDecodes = decoder.calls(.screen).count
        let revision = pipeline.filesRevision, direction = pipeline.navigation.direction
        let history = pipeline.navigation.history
        XCTAssertFalse(pipeline.cachedTiers(for: files[4]).isEmpty)
        func assertCache(_ expected: [ImageFile], line: UInt = #line) {
            XCTAssertEqual(pipeline.stats.cachedBytes, Tier.allCases.reduce(0) { $0 + pipeline.cachedBytes(for: $1) },
                           line: line)
            // The best tiers of the set's files, and one per file set aside.
            let inSet = Set(expected.compactMap { pipeline.best(for: $0) }.map { ObjectIdentifier($0.pixels) })
            let cached = pipeline.cachedBest.map { ObjectIdentifier($0.pixels) }
            XCTAssertTrue(inSet.isSubset(of: cached), "the cached indices did not move with the files", line: line)
            XCTAssertEqual(cached.count, inSet.count + pipeline.setAsideFiles.count, line: line)
        }

        // The photo left behind leaves; the one on screen moves down one place.
        pipeline.removeFile(at: 4)
        var expected = files
        expected.remove(at: 4)
        XCTAssertEqual(pipeline.files.map(\.url), expected.map(\.url))
        XCTAssertEqual(pipeline.currentFile, files[5])
        XCTAssertEqual(pipeline.index, 4)
        XCTAssertEqual(pipeline.navigation.cursor, 4)
        XCTAssertEqual(pipeline.navigation.direction, direction)
        XCTAssertEqual(pipeline.navigation.history, history)
        XCTAssertNotEqual(pipeline.filesRevision, revision)
        XCTAssertTrue(pipeline.cachedTiers(for: files[4]).isEmpty, "the removed file leaves the set")
        XCTAssertFalse(pipeline.setAsideTiers(for: files[4]).isEmpty, "the removed file's pixels are not set aside")
        XCTAssertNil(pipeline.index(of: files[4].url))
        for (i, file) in expected.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.name) }
        for k in [3, 5, 7] { XCTAssertTrue(has(pipeline, files[k], .screen), files[k].name) }
        assertCache(expected)

        // A file after the one on screen leaves while it decodes: the decode is wasted, and nothing else.
        let wasted = pipeline.stats.wasted
        pipeline.removeFile(at: 7)  // files[8]
        XCTAssertEqual(pipeline.index, 4)
        gate.signal()
        XCTAssertTrue(spin { pipeline.stats.wasted > wasted }, "the removed file's decode was kept")
        XCTAssertTrue(pipeline.cachedTiers(for: files[8]).isEmpty)
        expected.remove(at: 7)
        for (i, file) in expected.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.name) }
        spin(for: 0.2)
        assertCache(expected)
        let again = decoder.calls(.screen).dropFirst(screenDecodes).filter { call in
            [3, 5, 7].contains { files[$0].url == call.url }
        }
        XCTAssertTrue(again.isEmpty, "decoded again: \(again.map(\.url.lastPathComponent))")
        // Browsing goes on in the set as it is now; neither the file on screen nor a place outside the set is removed.
        let hits = pipeline.stats.hits
        pipeline.navigate(to: 6, isRepeat: false)
        XCTAssertEqual(pipeline.currentFile, files[7])
        XCTAssertEqual(pipeline.stats.hits, hits + 1, "its moved screen tier is found at its new place")
        pipeline.removeFile(at: 6)
        pipeline.removeFile(at: 99)
        XCTAssertEqual(pipeline.files.count, expected.count)
        // Eviction sees the moved indices: a critical trim keeps only the file on screen's sharp tiers.
        pipeline.handleMemoryPressure(critical: true)
        for file in expected where file != files[7] { XCTAssertFalse(has(pipeline, file, .screen), file.name) }
        XCTAssertTrue(has(pipeline, files[7], .screen))
        assertCache(expected)
    }

    /// `permute`, the slideshow's shuffle and its way back (#123): the same files in another order, every tier moved with
    /// its file (nothing decoded again, nothing set aside), the lookup and the cache's indices at the new places (names
    /// shared by several folders too, and after a removal in place), the file on screen on screen at its new place with
    /// the direction of travel; an order that is not a permutation changes nothing.
    func testPermutingTheSetMovesEveryFileWithItsTiers() {
        let decoder = FakeDecoder()
        let files = (0..<2).flatMap { folder in
            (0..<8).map { i in
                let name = String(format: "IMG_%04d.jpg", i)
                return ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/\(name)"), name: name, byteSize: 1000,
                                 modified: 1, fileID: UInt64(folder * 100 + i + 1))
            }
        }
        let pipeline = makePipeline(decoder)
        pipeline.setFiles(files, index: 4)
        XCTAssertTrue(spin { [3, 4, 5].allSatisfy { self.has(pipeline, files[$0], .screen) } })
        spin(for: 0.2)
        let screenDecodes = decoder.calls(.screen).count
        let bytes = pipeline.stats.cachedBytes
        let direction = pipeline.navigation.direction
        let revision = pipeline.filesRevision
        XCTAssertFalse(pipeline.permute([0, 1]), "not every position")
        XCTAssertFalse(pipeline.permute(Array(repeating: 0, count: files.count)), "a position twice")
        XCTAssertEqual(pipeline.files, files)
        XCTAssertEqual(pipeline.filesRevision, revision)

        let order = [4] + Array((0..<files.count).filter { $0 != 4 }.reversed())
        XCTAssertTrue(pipeline.permute(order))
        let shuffled = order.map { files[$0] }
        XCTAssertEqual(pipeline.files, shuffled)
        XCTAssertNotEqual(pipeline.filesRevision, revision)
        XCTAssertEqual(pipeline.index, 0)
        XCTAssertEqual(pipeline.currentFile, files[4])
        XCTAssertEqual(pipeline.navigation.cursor, 0)
        XCTAssertEqual(pipeline.navigation.direction, direction)
        for (i, file) in shuffled.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
        for k in [3, 4, 5] { XCTAssertTrue(has(pipeline, files[k], .screen), files[k].name) }
        XCTAssertEqual(pipeline.stats.cachedBytes, bytes)
        XCTAssertTrue(pipeline.setAsideFiles.isEmpty)
        // A step lands on a file decoded before at its new place.
        let hits = pipeline.stats.hits
        pipeline.navigate(to: shuffled.firstIndex(of: files[5])!, isRepeat: false)
        XCTAssertEqual(pipeline.stats.hits, hits + 1)

        // Back, after a file left in place: the lookup counts places again.
        let gone = pipeline.files.firstIndex(of: files[10])!
        pipeline.removeFile(at: gone)
        var current = pipeline.files
        let shown = pipeline.currentFile
        let back = current.indices.sorted { files.firstIndex(of: current[$0])! < files.firstIndex(of: current[$1])! }
        XCTAssertTrue(pipeline.permute(back))
        current = back.map { current[$0] }
        XCTAssertEqual(pipeline.files, files.filter { $0 != files[10] })
        XCTAssertEqual(pipeline.files, current)
        XCTAssertEqual(pipeline.currentFile, shown)
        for (i, file) in current.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
        for k in [3, 4, 5] { XCTAssertTrue(has(pipeline, files[k], .screen), files[k].name) }
        spin(for: 0.2)
        let again = decoder.calls(.screen).dropFirst(screenDecodes).filter { call in
            [3, 4, 5].contains { files[$0].url == call.url }
        }
        XCTAssertTrue(again.isEmpty, "decoded again: \(again.map(\.url.path))")
        // Eviction sees the moved indices.
        pipeline.handleMemoryPressure(critical: true)
        for file in current where file != shown { XCTAssertFalse(has(pipeline, file, .screen), file.url.path) }
        XCTAssertTrue(has(pipeline, shown!, .screen))
    }

    /// The lookup after removals from a set of folders that share their names: the first file of a name and a later
    /// one (each found among the files of its name by its URL) leave, and every other file is found at its new place.
    func testRemovingFilesOfSharedNamesKeepsTheLookup() {
        let pipeline = makePipeline(FakeDecoder())
        let files = (0..<3).flatMap { folder in
            (0..<5).map { i in
                let name = String(format: "IMG_%04d.jpg", i)
                return ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/\(name)"), name: name,
                                 byteSize: 1000, modified: 1, fileID: UInt64(folder * 100 + i + 1))
            }
        }
        pipeline.setFiles(files, index: 14)
        var expected = files
        for i in [1, 6, 0, 10] {  // folder 0's IMG_0001, folder 1's IMG_0002, folder 0's IMG_0000, folder 2's IMG_0003
            pipeline.removeFile(at: i)
            expected.remove(at: i)
            for (k, file) in expected.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), k, file.url.path) }
        }
        XCTAssertEqual(pipeline.files.map(\.url), expected.map(\.url))
        XCTAssertEqual(pipeline.currentFile, files[14])
        for file in files where !expected.contains(file) { XCTAssertNil(pipeline.index(of: file.url), file.url.path) }
        // A URL listed twice is found at its last place; that place leaves, and the first one is found again.
        pipeline.setFiles(files + [files[7]], index: 14)
        pipeline.removeFile(at: 15)
        XCTAssertEqual(pipeline.files.map(\.url), files.map(\.url))
        for (k, file) in files.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), k, file.url.path) }
        pipeline.removeFile(at: 2)
        pipeline.removeFile(at: 2)
        XCTAssertEqual(pipeline.index(of: files[4].url), 2)
        XCTAssertEqual(pipeline.index(of: files[14].url), 12)
        XCTAssertEqual(pipeline.currentFile, files[14])
    }

    func testOpenedFileSurvivesFolderListing() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 80, .full: 100])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(30)
        let opened = ImageFile(url: files[7].url, name: files[7].name, byteSize: 0, modified: 0, fileID: 0)
        pipeline.setFiles([opened], index: 0)
        spin(for: 0.02)
        pipeline.setFiles(files, index: 7)
        XCTAssertTrue(spin { self.has(pipeline, files[7], .screen) })
        XCTAssertEqual(decoder.calls(.screen).filter { $0.url == files[7].url }.count, 1,
                       "the running decode of the opened file is kept, not restarted")
    }

    func testLaneCaps() {
        let decoder = FakeDecoder(latencyMs: [.preview: 15, .screen: 40, .full: 60],
                                  lanes: [.preview: .general, .screen: .hardware, .full: .hardware])
        let pipeline = makePipeline(decoder)
        let files = makeFiles(120)
        pipeline.setFiles(files, index: 0)
        for i in 1...12 {
            spin(for: 0.06)
            pipeline.navigate(to: i, isRepeat: false)
        }
        spin(for: 0.5)
        XCTAssertLessThanOrEqual(decoder.maxInFlight(.hardware), 2, "two hardware engines")
        XCTAssertGreaterThan(decoder.maxInFlight(.hardware), 0)
        XCTAssertLessThanOrEqual(decoder.maxInFlight(.general), 5, "general ImageIO: 4 + 1 for the visible image")
        XCTAssertLessThanOrEqual(decoder.maxTotalInFlight, 6, "six decode lanes")
    }

    func testRequestFullResolutionAndSpeculativeFull() {
        let decoder = FakeDecoder(fullSize: (8000, 6000))
        let pipeline = makePipeline(decoder)
        let files = makeFiles(5, ext: "png")  // 48 MP PNG: full resolution is expensive, never speculative
        pipeline.setFiles(files, index: 0)
        pipeline.requestFullResolution()  // a preview on screen: ignored until the screen tier is there
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        spin(for: 0.5)
        XCTAssertFalse(has(pipeline, files[0], .full))
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.has(pipeline, files[0], .full) })
        XCTAssertEqual(pipeline.best(for: files[0])?.tier, .full)

        let jpegs = makeFiles(5)  // JPEG: cheap enough for a speculative full decode after the dwell
        let other = makePipeline(FakeDecoder())
        other.setFiles(jpegs, index: 0)
        XCTAssertTrue(spin { self.has(other, jpegs[0], .screen) })
        XCTAssertFalse(has(other, jpegs[0], .full))
        XCTAssertTrue(spin(timeout: 2) { self.has(other, jpegs[0], .full) }, "speculative full after a 400 ms dwell")
    }

    func testFailuresAreReportedOnceAndNotRetried() {
        let decoder = FakeDecoder()
        decoder.failing = ["img0000.jpg"]
        let pipeline = makePipeline(decoder)
        let files = makeFiles(5)
        var failures: [ImageFile] = []
        pipeline.onFailed = { file, _ in failures.append(file) }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { !failures.isEmpty })
        spin(for: 0.6)
        XCTAssertEqual(failures, [files[0]])
        XCTAssertEqual(decoder.calls(.screen).filter { $0.url == files[0].url }.count, 1)
        XCTAssertGreaterThan(pipeline.stats.failures, 0)
    }

    func testSweepFillsPreviewsOnUtilityLanes() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { config in
            config.sweepLanes = 4
            config.previewBudget = 160 << 20
            // The sweep only takes previews the cost model calls cheap, and the model learns from measured times:
            // on a slow CI machine the fake 1 ms previews measure above the 8 ms threshold. Call every preview cheap.
            config.tuning.cheapPreviewMs = .infinity
        }
        let files = makeFiles(400)
        pipeline.setFiles(files, index: 200)
        // Utility-QoS lanes can be slow on a loaded machine: generous timeouts.
        XCTAssertTrue(spin(timeout: 10) { pipeline.stats.sweepDecodes > 50 }, "sweep decodes: \(pipeline.stats.sweepDecodes)")
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[200 + 40], .preview) && self.has(pipeline, files[200 - 40], .preview) },
                      "the sweep reaches beyond the prefetch windows")
        spin(for: 0.3)
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .preview), 160 << 20)
    }

    func testSweepTakesExpensivePreviewsFromQuickLook() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-ql-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for i in 0..<10 {
            let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: CGFloat(i) / 4, green: 0.5, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            let url = directory.appendingPathComponent("q\(i).png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let files = try FolderScanner.scan(directory)
        // PNG previews cost a whole decode (24 MP ≈ 150 ms, inflate-bound): only QuickLook may fill them in the background.
        let decoder = FakeDecoder(latencyMs: [.preview: 300, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { config in
            config.sweepLanes = 2
            config.quickLookSweep = true
        }
        pipeline.setFiles(files, index: 0)
        // Files beyond the screen window keep a preview only.
        let previewOnly = { files.filter { pipeline.cachedTiers(for: $0) == [.preview] } }
        let served = spin(timeout: 15) { !previewOnly().isEmpty }
        guard served else { throw XCTSkip("QuickLook produced no thumbnail in this environment") }
        let previewed = previewOnly()
        XCTAssertGreaterThan(pipeline.stats.quickLookPreviews, 0)
        XCTAssertFalse(decoder.calls(.preview).contains { call in previewed.contains { $0.url == call.url } },
                       "QuickLook previews must not cost our own preview decode")
        XCTAssertEqual(pipeline.best(for: previewed[0])?.fullWidth, 4000, "layout size comes from the probed metadata")
    }
}
