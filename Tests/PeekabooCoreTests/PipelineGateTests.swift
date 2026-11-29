import CoreGraphics
import XCTest
@testable import PeekabooCore

/// The foreground gate holds prefetch back only while the visible image's own decodes run, and only until it is sharp.
///
/// Told by the order of events first (#85): the slow work of the visible image (a QuickLook probe, its own preview)
/// lasts until the prefetch it must not hold back has started. A gate that waited for it would hold that prefetch until
/// the work gave up, 10 s later. Then by the clock: prefetch starts within `promptMs` of the moment the gate must let
/// it go, once the visible screen tier has returned (with only a QuickLook probe visible, once the jobs are submitted).
/// Neither check counts the visible image's own decode, which a busy machine stretches.
final class PipelineGateTests: PipelineTestCase {
    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DecodeOutcome] = []
        func append(_ outcome: DecodeOutcome) { lock.lock(); items.append(outcome); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
    }

    /// A value one thread sets and another reads.
    private final class Shared<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// Waits on the calling thread (a decode lane's) until `condition` holds, or 10 s; returns whether it held.
    private static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return false }
            usleep(1000)
        }
        return true
    }

    /// The thumbnail QuickLook hands back.
    private static func preview(_ info: ImageInfo?, _ pool: PixelBufferPool) -> DecodedImage? {
        guard let pixels = pool.make(width: 64, height: 48, layout: .bgra8, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        return DecodedImage(pixels: pixels, tier: .preview, fullWidth: info?.orientedWidth ?? 64,
                            fullHeight: info?.orientedHeight ?? 48, orientation: .up, isHDR: false, decodeNanos: 0)
    }

    /// Prefetch starts this soon once nothing holds it back: a decode lane wakes up, after a replan on the main thread
    /// when the image on screen still decodes its own preview. That takes under 1 ms on an idle Mac, under 20 ms with
    /// the tests 9× slower. Loose for CI, where the whole jump to the neighbour's start (the visible decode included)
    /// once took 401 ms; a gate that holds prefetch back for a second fails all the same.
    private static let promptMs = 1000.0

    private func ms(_ from: UInt64, _ to: UInt64) -> Double { Double(Int64(bitPattern: to &- from)) / 1e6 }

    /// A visible QuickLook probe uses no decode resource: prefetch does not wait for it. QuickLook, which takes
    /// 60–500 ms in its own processes for a file it has not seen, answers here once the prefetch has started.
    func testQuickLookProbeDoesNotGatePrefetch() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 20, .full: 40])
        let outcomes = Outcomes()
        let files = makeFiles(2)
        let answered = Shared<Bool?>(nil)  // whether the prefetch had started when QuickLook answered
        let quickLook: DecodeScheduler.QuickLookSource = { [weak decoder] _, _, info, pool, _ in
            answered.value = Self.waitUntil { decoder?.calls(.screen).contains { $0.url == files[1].url } == true }
            return Self.preview(info, pool)
        }
        let scheduler = DecodeScheduler(decoder: decoder, pool: PixelBufferPool(device: device), limits: LaneLimits(),
                                        quickLook: quickLook) { outcomes.append($0) }
        defer { scheduler.stop() }
        let probe = DecodeJob(key: JobKey(url: files[0].url, tier: .preview), file: files[0], prio: -3, kind: .visible,
                              lane: .general, targetLongSide: 256, estimateMs: 1, quickLook: true)
        let prefetch = DecodeJob(key: JobKey(url: files[1].url, tier: .screen), file: files[1], prio: 1000,
                                 kind: .prefetch, lane: .hardware, targetLongSide: 1024, estimateMs: 20)
        let submitted = Trace.now()
        scheduler.submit([probe, prefetch], visible: [probe.key, JobKey(url: files[0].url, tier: .screen)])
        XCTAssertTrue(spin(timeout: 15) { outcomes.count == 2 })
        XCTAssertEqual(answered.value, true, "the prefetch waited for the QuickLook probe")
        let started = decoder.calls(.screen).first.map { ms(submitted, $0.start) } ?? .infinity
        XCTAssertLessThan(started, Self.promptMs, "the prefetch started \(started) ms after the submit")
    }

    /// After a jump to a file whose own preview is expensive, the visible image asks QuickLook while its screen tier
    /// decodes. The screen tier lands first; the neighbours' prefetch starts then, not when QuickLook answers, which it
    /// does here once that screen tier was delivered and the neighbour has started. Its preview, late, is dropped.
    func testNeighboursPrefetchOnceTheVisibleImageIsSharp() throws {
        let decoder = FakeDecoder(latencyMs: [.preview: 300, .screen: 20, .full: 40])
        let files = makeFiles(30, ext: "png")  // PNG: our own preview costs as much as the screen tier
        let sharp = Shared(false)  // the screen tier of the image jumped to was delivered (main thread)
        let answered = Shared<Bool?>(nil)  // whether the neighbour had started when QuickLook answered
        let quickLook: DecodeScheduler.QuickLookSource = { [weak decoder] url, _, info, pool, _ in
            guard url == files[15].url else { return nil }  // no thumbnail for the first image
            answered.value = Self.waitUntil {
                sharp.value && decoder?.calls(.screen).contains { $0.url == files[16].url } == true
            }
            return Self.preview(info, pool)
        }
        let pipeline = makePipeline(decoder, quickLook: quickLook) { config in
            config.quickLookSweep = true
            // Our previews stay expensive however slow the screen tiers a busy runner measures, and nothing of the
            // first image (no speculative full resolution) lands after the jump.
            config.tuning.cheapPreviewRatio = 0
            config.tuning.fullMaxCostMs = -1
        }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 10) { (0...2).allSatisfy { self.has(pipeline, files[$0], .screen) } })
        pipeline.onDecoded = { file, image in if file == files[15], image.tier == .screen { sharp.value = true } }
        let wasted = pipeline.stats.wasted
        pipeline.navigate(to: 15, isRepeat: false)
        XCTAssertTrue(spin(timeout: 15) { pipeline.stats.wasted > wasted }, "QuickLook's preview did not land")
        XCTAssertEqual(answered.value, true, "the neighbour's prefetch waited for the QuickLook probe")
        try assertPrompt(decoder, after: files[15], neighbour: files[16])
        XCTAssertFalse(has(pipeline, files[15], .preview), "a QuickLook preview after the sharp tier is dropped")
    }

    /// The first image of a folder whose preview turns out expensive (no embedded thumbnail; the cost model expects
    /// one): its screen tier lands first and releases the gate, the preview still decoding does not hold it. That
    /// preview decodes here until the neighbour's screen tier has started.
    func testSlowVisiblePreviewDoesNotGateAfterTheScreenTier() throws {
        let decoder = FakeDecoder(latencyMs: [.preview: 300, .screen: 20, .full: 40])
        let files = makeFiles(20)
        let held = Shared<Bool?>(nil)  // whether the neighbour had started when the preview ended
        decoder.hold = { [weak decoder] url, tier in
            guard url == files[0].url, tier == .preview else { return false }
            held.value = Self.waitUntil { decoder?.calls(.screen).contains { $0.url == files[1].url } == true }
            return true
        }
        let pipeline = makePipeline(decoder)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 15) { self.has(pipeline, files[1], .screen) && held.value != nil })
        XCTAssertEqual(held.value, true, "the neighbour's prefetch waited for the preview of the image on screen")
        try assertPrompt(decoder, after: files[0], neighbour: files[1])
    }

    /// `neighbour`'s screen tier started decoding once that of `visible`, the image on screen, had returned, and within
    /// `promptMs` of it.
    private func assertPrompt(_ decoder: FakeDecoder, after visible: ImageFile, neighbour: ImageFile,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let sharp = try XCTUnwrap(decoder.calls(.screen).first { $0.url == visible.url }?.end, file: file, line: line)
        let started = try XCTUnwrap(decoder.calls(.screen).first { $0.url == neighbour.url }?.start, file: file,
                                    line: line)
        let gap = ms(sharp, started)
        XCTAssertGreaterThanOrEqual(gap, 0, "the neighbour started before the image on screen was sharp", file: file,
                                    line: line)
        XCTAssertLessThan(gap, Self.promptMs, "the neighbour started \(gap) ms after the image on screen was sharp",
                          file: file, line: line)
    }
}
