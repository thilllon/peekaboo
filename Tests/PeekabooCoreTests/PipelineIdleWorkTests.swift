import CoreGraphics
import XCTest
@testable import PeekabooCore

/// What the image list asks of the pipeline: idle work that waits for every decode of the viewer's, keeps off the
/// hardware engines while a sweep job holds them and waits while it is held, whether a sharp tier is still to come, the
/// revision of the set, and the smallest tier held of a file.
final class PipelineIdleWorkTests: PipelineTestCase {
    private final class LockedValue<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
        func mutate(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
    }

    /// Idle work starts once every decode the pipeline planned is done (the image on screen, its prefetch), and runs
    /// one job at a time.
    func testIdleWorkWaitsForEveryDecode() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 40, .full: 60])
        // No speculative full resolution: nothing is decoded after the plan of the open.
        let pipeline = makePipeline(decoder) { config in config.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(20)
        let starts = LockedValue<[(decodesInFlight: Int, decodesMade: Int)]>([])
        let running = LockedValue(0), most = LockedValue(0)
        pipeline.setFiles(files, index: 0)
        for _ in 0..<3 {
            pipeline.runWhenIdle(lane: .hardware) {
                starts.mutate { $0.append((decoder.inFlightNow, decoder.calls.count)) }
                running.mutate { $0 += 1 }
                most.mutate { $0 = max($0, running.value) }
                usleep(20_000)
                running.mutate { $0 -= 1 }
            }
        }
        XCTAssertTrue(spin(timeout: 5) { starts.value.count == 3 })
        spin(for: 0.3)
        XCTAssertGreaterThan(decoder.calls.count, 3, "nothing was decoded")
        for start in starts.value {
            XCTAssertEqual(start.decodesInFlight, 0, "idle work beside a decode")
            XCTAssertEqual(start.decodesMade, decoder.calls.count, "idle work before the pipeline's decodes were done")
        }
        XCTAssertEqual(most.value, 1, "idle jobs ran at once")
        XCTAssertTrue(has(pipeline, files[1], .screen))
    }

    /// Idle work on the hardware engines waits for a sweep job on them; idle work on a core does not. A prefetch job
    /// holds all of it back.
    func testIdleWorkKeepsOffTheEnginesASweepJobHolds() {
        let decoder = FakeDecoder(latencyMs: [.preview: 150, .screen: 150, .full: 150],
                                  lanes: [.preview: .hardware, .screen: .hardware, .full: .hardware])
        var limits = LaneLimits()
        limits.sweepLanes = 1
        // As the pipeline does, every outcome is followed by a plan: here the last jobs submitted, again.
        let plan = LockedValue<(scheduler: DecodeScheduler?, jobs: [DecodeJob])>((nil, []))
        let scheduler = DecodeScheduler(decoder: decoder, pool: PixelBufferPool(device: device), limits: limits) { _ in
            let (scheduler, jobs) = plan.value
            scheduler?.submit(jobs, visible: [])
        }
        defer { scheduler.stop() }
        let files = makeFiles(2)
        let prefetch = DecodeJob(key: JobKey(url: files[0].url, tier: .screen), file: files[0], prio: 10, kind: .prefetch,
                                 lane: .hardware, targetLongSide: 1024, estimateMs: 150)
        let started = Trace.now()
        defer { plan.value = (nil, []) }
        plan.value = (scheduler, [prefetch])
        scheduler.submit([prefetch], visible: [])
        XCTAssertTrue(spin { decoder.inFlightNow == 1 })
        let onCore = LockedValue<UInt64?>(nil), onEngines = LockedValue<UInt64?>(nil)
        _ = scheduler.submitIdle(lane: .hardware) { onEngines.value = Trace.now() }
        _ = scheduler.submitIdle(lane: .cpu) { onCore.value = Trace.now() }
        spin(for: 0.05)
        XCTAssertNil(onCore.value, "idle work beside a prefetch decode")
        // The prefetch decode ends; a sweep job takes the engines before the idle work comes round.
        let sweep = DecodeJob(key: JobKey(url: files[1].url, tier: .preview), file: files[1], prio: 1e6, kind: .sweep,
                              lane: .hardware, targetLongSide: 256, estimateMs: 150)
        plan.value = (scheduler, [sweep])
        scheduler.submit([sweep], visible: [])
        XCTAssertTrue(spin { onCore.value != nil && onEngines.value != nil })
        let sweepStart = decoder.calls(.preview).first?.start ?? 0
        let ms = { (time: UInt64?) in Double((time ?? 0) &- started) / 1e6 }
        XCTAssertGreaterThan(ms(onCore.value), 140, "the idle job on a core did not wait for the prefetch")
        if (onEngines.value ?? 0) > sweepStart {
            XCTAssertGreaterThan(Double((onEngines.value ?? 0) &- sweepStart) / 1e6, 140,
                                 "the idle job on the engines started beside the sweep job on them")
        }
    }

    /// A decode that finishes holds idle work back until the pipeline has seen its outcome and planned again: once the
    /// image on screen is sharp the next plan queues its neighbours, and idle work must not slip in before it.
    func testIdleWorkWaitsForThePlanAfterADecode() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 60, .full: 60])
        let scheduler = DecodeScheduler(decoder: decoder, pool: PixelBufferPool(device: device), limits: LaneLimits()) { _ in }
        defer { scheduler.stop() }
        let file = makeFiles(1)[0]
        let visible = DecodeJob(key: JobKey(url: file.url, tier: .screen), file: file, prio: -2, kind: .visible, lane: .cpu,
                                targetLongSide: 1024, estimateMs: 60)
        scheduler.submit([visible], visible: [visible.key])
        XCTAssertTrue(spin { decoder.inFlightNow == 1 })
        let ran = LockedValue<Bool>(false)
        _ = scheduler.submitIdle(lane: .cpu) { ran.value = true }
        // The decode ends: nothing is queued or running, but its outcome has not been planned on yet.
        XCTAssertTrue(spin { decoder.inFlightNow == 0 && decoder.calls.count == 1 })
        spin(for: 0.15)
        XCTAssertFalse(ran.value, "idle work started between a decode and the plan that follows it")
        // The plan after it has nothing more to decode.
        scheduler.submit([], visible: [])
        XCTAssertTrue(spin { ran.value })
    }

    /// Held idle work (the image list holds it while the viewer decodes the image on screen) waits however idle the
    /// pipeline is, stays queued in its order, and starts once let go; work submitted meanwhile waits with it.
    func testHeldIdleWorkWaitsUntilLetGo() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 20, .full: 20])
        let pipeline = makePipeline(decoder) { config in config.tuning.fullMaxCostMs = 0 }
        pipeline.setFiles(makeFiles(4), index: 0)
        // Idle: work submitted now runs.
        let idle = LockedValue(false)
        pipeline.runWhenIdle(lane: .cpu) { idle.value = true }
        XCTAssertTrue(spin(timeout: 5) { idle.value }, "the pipeline never got idle")
        let ran = LockedValue<[Int]>([])
        pipeline.holdsIdleWork = true
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append(1) } }
        pipeline.runWhenIdle(lane: .hardware) { ran.mutate { $0.append(2) } }
        spin(for: 0.2)
        XCTAssertEqual(ran.value, [], "held idle work started")
        pipeline.holdsIdleWork = true  // again: nothing changes
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append(3) } }
        spin(for: 0.1)
        XCTAssertEqual(ran.value, [])
        pipeline.holdsIdleWork = false
        XCTAssertTrue(spin(timeout: 5) { ran.value == [1, 2, 3] }, "\(ran.value)")
        // Let go, the next job starts without a hold of its own.
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append(4) } }
        XCTAssertTrue(spin(timeout: 5) { ran.value == [1, 2, 3, 4] }, "\(ran.value)")
    }

    /// Idle work dropped before it started never runs; work that ran cannot be dropped.
    func testDroppedIdleWorkNeverRuns() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 200, .full: 200])
        let pipeline = makePipeline(decoder) { config in config.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(4)
        pipeline.setFiles(files, index: 0)
        let ran = LockedValue<[Int]>([])
        let dropped = pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append(1) } }
        XCTAssertTrue(pipeline.cancelWhenIdle(dropped))
        XCTAssertFalse(pipeline.cancelWhenIdle(dropped))
        let kept = pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append(2) } }
        XCTAssertTrue(spin(timeout: 5) { ran.value == [2] })
        XCTAssertFalse(pipeline.cancelWhenIdle(kept))
        spin(for: 0.1)
        XCTAssertEqual(ran.value, [2])
    }

    /// A sharp tier is awaited until it is cached, or until the screen tier fails (the preview then stays).
    func testASharpTierIsAwaitedUntilItLandsOrFails() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 60, .full: 80])
        decoder.failing = ["img0003.jpg"]
        decoder.failingTiers = [.screen, .full]
        let pipeline = makePipeline(decoder)
        let files = makeFiles(10)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(pipeline.awaitsSharpTier(files[0]))
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        XCTAssertFalse(pipeline.awaitsSharpTier(files[0]))
        pipeline.navigate(to: 3, isRepeat: false)
        XCTAssertTrue(spin { self.has(pipeline, files[3], .preview) && pipeline.stats.failures > 0 })
        XCTAssertFalse(pipeline.awaitsSharpTier(files[3]), "a failed screen tier is still awaited")
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .preview)
        let elsewhere = ImageFile(url: URL(fileURLWithPath: "/elsewhere/x.jpg"), name: "x.jpg", byteSize: 1, modified: 1, fileID: 0)
        XCTAssertFalse(pipeline.awaitsSharpTier(elsewhere))
    }

    /// The revision changes with the set and with a file the decode's `stat` restamps, not with a navigation. The
    /// smallest tier held is the preview, else the screen tier; none for another version of the file.
    func testTheRevisionAndTheSmallestTier() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-idle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A real file listed with another size: the decode's `stat` restamps it.
        let url = directory.appendingPathComponent("real.jpg")
        try Data(count: 1000).write(to: url)
        let stamp = try XCTUnwrap(FileStamp.read(url))
        let listed = ImageFile(url: url, name: "real.jpg", byteSize: 999, modified: stamp.modified, fileID: 0)
        let decoder = FakeDecoder()
        decoder.failing = ["img0001.jpg"]
        decoder.failingTiers = [.preview]
        let pipeline = makePipeline(decoder)
        let files = [listed] + makeFiles(3)
        let before = pipeline.filesRevision
        pipeline.setFiles(files, index: 0)
        let listedRevision = pipeline.filesRevision
        XCTAssertNotEqual(listedRevision, before, "a new set kept the revision")
        XCTAssertTrue(spin { pipeline.files[0].byteSize == 1000 }, "not restamped")
        let restamped = pipeline.filesRevision
        XCTAssertNotEqual(restamped, listedRevision, "the restamp kept the revision")
        pipeline.navigate(to: 2, isRepeat: false)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertEqual(pipeline.filesRevision, restamped, "a navigation changed the revision")

        XCTAssertTrue(spin { self.has(pipeline, pipeline.files[0], .preview) && self.has(pipeline, pipeline.files[0], .screen) })
        XCTAssertEqual(pipeline.smallestTier(for: pipeline.files[0])?.tier, .preview)
        XCTAssertNil(pipeline.smallestTier(for: listed), "a tier of another version of the file")
        // img0001's preview fails: its screen tier is the smallest.
        XCTAssertTrue(spin { self.has(pipeline, files[2], .screen) })
        XCTAssertEqual(pipeline.smallestTier(for: files[2])?.tier, .screen)
    }
}
