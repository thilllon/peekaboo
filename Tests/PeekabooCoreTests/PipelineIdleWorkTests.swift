import CoreGraphics
import XCTest
@testable import PeekabooCore

/// What the image list asks of the pipeline: idle work that waits for every decode of the viewer's and for the end of a skim,
/// keeps off the hardware engines while a sweep job holds them and waits while it is held, whether a sharp tier is still to
/// come, the revision of the set, and the tier held of a file for a thumbnail.
///
/// Told by the order of events (#155), not by how long a decode or a wait takes: a decode that idle work must wait for
/// runs until the test lets it go (`FakeDecoder.hold`), and the idle work that must then start does so within
/// `promptMs` of the moment the scheduler lets it. Waits for what must happen give up after 10 s only: a busy runner
/// stretches every decode and every wake-up.
final class PipelineIdleWorkTests: PipelineTestCase {
    /// Closed until the test opens it; a decoding thread waits on it (10 s at most, so that a test that fails never
    /// leaves a decode waiting).
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var isOpen = false

        func open() {
            condition.lock()
            isOpen = true
            condition.broadcast()
            condition.unlock()
        }

        func wait() {
            let deadline = giveUp(after: 10)
            condition.lock()
            while !isOpen, condition.wait(until: deadline) {}
            condition.unlock()
        }
    }

    /// Idle work starts this soon once nothing holds it back: the idle thread is woken by the change that lets it
    /// start (a plan, a job that ends, the end of a hold), after a main-queue hop and a plan when the pipeline makes
    /// it. Under 1 ms on an idle Mac; loose for CI, as `PipelineGateTests.promptMs`. Idle work woken by a timer, or by
    /// the next change only, fails it.
    private static let promptMs = 1000.0

    private func ms(_ from: UInt64, _ to: UInt64) -> Double { Double(Int64(bitPattern: to &- from)) / 1e6 }

    /// Idle work starts once every decode the pipeline planned is done (the image on screen, its prefetch), and runs
    /// one job at a time.
    func testIdleWorkWaitsForEveryDecode() throws {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 40, .full: 60])
        // No speculative full resolution: nothing is decoded after the plan of the open.
        let pipeline = makePipeline(decoder) { config in config.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(20)
        let starts = LockedValue<[(decodesInFlight: Int, decodesMade: Int, at: UInt64)]>([])
        let running = LockedValue(0), most = LockedValue(0)
        pipeline.setFiles(files, index: 0)
        for _ in 0..<3 {
            pipeline.runWhenIdle(lane: .hardware) {
                starts.mutate { $0.append((decoder.inFlightNow, decoder.calls.count, Trace.now())) }
                running.mutate { $0 += 1 }
                most.mutate { $0 = max($0, running.value) }
                usleep(20_000)
                running.mutate { $0 -= 1 }
            }
        }
        XCTAssertTrue(spin(timeout: 10) { starts.value.count == 3 }, "the idle work did not run")
        spin(for: 0.3)  // room for a decode that would start after the idle work
        XCTAssertGreaterThan(decoder.calls.count, 3, "nothing was decoded")
        for start in starts.value {
            XCTAssertEqual(start.decodesInFlight, 0, "idle work beside a decode")
            XCTAssertEqual(start.decodesMade, decoder.calls.count, "idle work before the pipeline's decodes were done")
        }
        XCTAssertEqual(most.value, 1, "idle jobs ran at once")
        XCTAssertTrue(has(pipeline, files[1], .screen))
        let after = ms(try XCTUnwrap(decoder.calls.compactMap(\.end).max()), try XCTUnwrap(starts.value.first?.at))
        XCTAssertLessThan(after, Self.promptMs, "idle work started \(after) ms after the last decode")
    }

    /// Nor does a batch of exports take its next photo while a decode runs (#127), unless it is to end, or has waited long enough.
    func testAJobGivesWayToTheDecodes() throws {
        let files = makeFiles(6), goes = Gate(), returned = LockedValue<UInt64?>(nil)
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 1, .full: 1])
        decoder.hold = { url, _ in
            if url == files[0].url { goes.wait() }
            return true
        }
        defer { goes.open() }
        let pipeline = makePipeline(decoder)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.contains { $0.url == files[0].url } })
        pipeline.givingWay(atMost: 60)({ true })
        pipeline.givingWay(atMost: 0.05)({ false })
        XCTAssertFalse(has(pipeline, files[0], .preview), "decoded already")
        let way = pipeline.givingWay(atMost: 60)
        Thread.detachNewThread {
            way { false }
            returned.value = Trace.now()
        }
        spin(for: 0.2)
        let opened = Trace.now()
        XCTAssertNil(returned.value, "it did not wait")
        goes.open()
        XCTAssertTrue(spin(timeout: 10) { returned.value != nil }, "it waits on")
        XCTAssertGreaterThan(try XCTUnwrap(returned.value), opened)
        XCTAssertTrue(has(pipeline, files[0], .screen) && has(pipeline, files[1], .screen), "before the decodes were done")
    }

    /// No idle work starts in a skim, over photos that are decoded already too, whose plans have nothing to decode; it starts
    /// once the skim ends, without another navigation.
    func testIdleWorkWaitsForTheEndOfASkim() throws {
        let pipeline = makePipeline(FakeDecoder(latencyMs: [.preview: 1, .screen: 1, .full: 1]))
        let files = makeFiles(8)
        pipeline.setFiles(files, index: 0)
        for i in [3, 7, 0] {  // every photo decoded, wherever the prefetch ends
            pipeline.navigate(to: i, isRepeat: false)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[i], .screen) })
            spin(for: 0.15)
        }
        let started = LockedValue<UInt64?>(nil)
        for i in 1...7 {
            pipeline.navigate(to: i, isRepeat: i > 1)
            if i == 2 { pipeline.runWhenIdle(lane: .cpu) { started.value = Trace.now() } }
            if i < 7 { spin(for: 0.05) }
        }
        let last = Trace.now()
        XCTAssertTrue(started.value == nil, "idle work started in a skim")
        XCTAssertTrue(spin(timeout: 10) { started.value != nil }, "idle work never started after the skim")
        let after = ms(last, try XCTUnwrap(started.value)), interval = pipeline.config.tuning.skimIntervalMs
        XCTAssertGreaterThan(after, interval - 5, "idle work started \(after) ms after the last step")
        XCTAssertLessThan(after, interval + Self.promptMs)
    }

    /// Idle work on the hardware engines waits for a sweep job on them; idle work on a core does not. A prefetch job
    /// holds all of it back. The prefetch decode and the sweep job each run until the test lets them go.
    func testIdleWorkKeepsOffTheEnginesASweepJobHolds() throws {
        let decoder = FakeDecoder(lanes: [.preview: .hardware, .screen: .hardware, .full: .hardware])
        let files = makeFiles(2)
        let prefetchGoes = Gate(), sweepGoes = Gate()
        decoder.hold = { url, _ in
            (url == files[0].url ? prefetchGoes : sweepGoes).wait()
            return true
        }
        var limits = LaneLimits()
        limits.sweepLanes = 1
        // As the pipeline does, every outcome is seen (`acknowledge`) and followed by a plan: the jobs still to decode.
        let plan = LockedValue<(scheduler: DecodeScheduler?, jobs: [DecodeJob])>((nil, []))
        let pool = PixelBufferPool(device: device)
        let scheduler = DecodeScheduler(decoder: decoder, pool: pool, limits: limits) { outcome in
            plan.mutate { $0.jobs.removeAll { $0.key == outcome.job.key } }
            let (scheduler, jobs) = plan.value
            scheduler?.acknowledge(outcome.job.key)
            scheduler?.submit(jobs, visible: [])
        }
        defer {
            plan.value = (nil, [])
            prefetchGoes.open()
            sweepGoes.open()
            scheduler.stop()
        }
        let prefetch = DecodeJob(key: JobKey(url: files[0].url, tier: .screen), file: files[0], prio: 10, kind: .prefetch,
                                 lane: .hardware, targetLongSide: 1024, estimateMs: 150)
        plan.value = (scheduler, [prefetch])
        scheduler.submit([prefetch], visible: [])
        XCTAssertTrue(spin(timeout: 10) { decoder.calls(.screen).count == 1 }, "the prefetch decode did not start")
        // A sweep job takes the engines beside the prefetch decode: the sweep lanes are counted apart.
        let sweep = DecodeJob(key: JobKey(url: files[1].url, tier: .preview), file: files[1], prio: 1e6, kind: .sweep,
                              lane: .hardware, targetLongSide: 256, estimateMs: 150)
        plan.mutate { $0.jobs = [sweep] }
        scheduler.submit([sweep], visible: [])
        XCTAssertTrue(spin(timeout: 10) { decoder.calls(.preview).count == 1 }, "the sweep job did not start")
        let onEngines = LockedValue<UInt64?>(nil), onCore = LockedValue<UInt64?>(nil)
        _ = scheduler.submitIdle(lane: .hardware) { onEngines.value = Trace.now() }
        _ = scheduler.submitIdle(lane: .cpu) { onCore.value = Trace.now() }
        spin(for: 0.05)  // room for idle work that would start beside the prefetch decode
        XCTAssertTrue(onCore.value == nil, "idle work beside a prefetch decode")
        XCTAssertTrue(onEngines.value == nil, "idle work beside a prefetch decode")
        // The prefetch decode ends: the idle job on a core starts beside the sweep job, the one on the engines waits.
        prefetchGoes.open()
        XCTAssertTrue(spin(timeout: 10) { onCore.value != nil }, "the idle job on a core waited for the sweep job")
        spin(for: 0.05)  // room for the idle job on the engines to start beside the sweep job
        XCTAssertTrue(onEngines.value == nil, "the idle job on the engines started beside the sweep job on them")
        sweepGoes.open()
        XCTAssertTrue(spin(timeout: 10) { onEngines.value != nil }, "the idle job on the engines never started")
        // Each idle job started after the decode it waited for had returned, and promptly.
        let onCoreAfter = ms(try XCTUnwrap(decoder.calls(.screen).first?.end), try XCTUnwrap(onCore.value))
        let onEnginesAfter = ms(try XCTUnwrap(decoder.calls(.preview).first?.end), try XCTUnwrap(onEngines.value))
        XCTAssertGreaterThan(onCoreAfter, 0, "the idle job on a core started beside the prefetch decode")
        XCTAssertGreaterThan(onEnginesAfter, 0, "the idle job on the engines started beside the sweep job on them")
        XCTAssertLessThan(onCoreAfter, Self.promptMs,
                          "the idle job on a core started \(onCoreAfter) ms after the prefetch decode")
        XCTAssertLessThan(onEnginesAfter, Self.promptMs,
                          "the idle job on the engines started \(onEnginesAfter) ms after the sweep job")
    }

    /// The preview sweep starts no job while an idle one runs or may start, and goes on after the last of them: beside it the
    /// reads of a thumbnail's decode starve. Not for a deferred job (a face search), nor for idle work that waits for the
    /// viewer: in a skim, or while it is held. An idle job dropped while it waits lets the sweep go on at once.
    func testTheSweepWaitsForIdleWork() throws {
        let decoder = FakeDecoder(latencyMs: [.preview: 1], lanes: [.preview: .general, .screen: .hardware])
        let files = makeFiles(12), engineGoes = Gate(), sweepGoes = Gate()
        decoder.hold = { url, tier in
            guard tier == .screen || url == files[0].url else { return false }
            (tier == .screen ? engineGoes : sweepGoes).wait()
            return true
        }
        var limits = LaneLimits()
        limits.sweepLanes = 2
        let scheduler = DecodeScheduler(decoder: decoder, pool: PixelBufferPool(device: device), limits: limits) { _ in }
        defer {
            sweepGoes.open()
            engineGoes.open()
            scheduler.stop()
        }
        func sweep(_ range: Range<Int>, tier: Tier = .preview, skimming: Bool = false) {
            scheduler.submit(range.map { i in
                DecodeJob(key: JobKey(url: files[i].url, tier: tier), file: files[i], prio: 1e6 + Double(i), kind: .sweep,
                          lane: tier == .screen ? .hardware : .general, targetLongSide: 256, estimateMs: 50)
            }, visible: [], skimming: skimming)
        }
        func swept(_ count: Int) -> Bool { decoder.calls.count == count }

        // Two idle jobs beside a sweep job that runs already: the other lane takes none until both are done.
        sweep(0..<1)
        XCTAssertTrue(spin(timeout: 10) { swept(1) }, "the sweep did not start")
        let goes = [Gate(), Gate()], started = LockedValue(0)
        for gate in goes {
            _ = scheduler.submitIdle(lane: .cpu) {
                started.mutate { $0 += 1 }
                gate.wait()
            }
        }
        for (i, gate) in goes.enumerated() {
            XCTAssertTrue(spin(timeout: 10) { started.value == i + 1 })
            sweep(1..<4)
            spin(for: 0.05)  // room for a sweep job that would start
            XCTAssertTrue(swept(1), "a sweep job started beside idle work")
            gate.open()
        }
        XCTAssertTrue(spin(timeout: 10) { swept(4) }, "the sweep did not go on after the idle work")

        // Beside a deferred job that runs it goes on.
        let deferredGoes = Gate()
        _ = scheduler.submitIdle(lane: .cpu, deferred: true) {
            started.mutate { $0 += 1 }
            deferredGoes.wait()
        }
        XCTAssertTrue(spin(timeout: 10) { started.value == 3 })
        sweep(4..<6)
        XCTAssertTrue(spin(timeout: 10) { swept(6) }, "the sweep waits for a deferred job")
        deferredGoes.open()

        // Idle work that waits for the end of a skim, or is held, does not hold it back either.
        sweep(6..<6, skimming: true)
        let waiting = scheduler.submitIdle(lane: .cpu) { started.mutate { $0 += 1 } }
        sweep(6..<8, skimming: true)
        XCTAssertTrue(spin(timeout: 10) { swept(8) }, "the sweep waits in a skim")
        scheduler.holdIdle(true)
        sweep(8..<10)
        XCTAssertTrue(spin(timeout: 10) { swept(10) }, "the sweep waits for idle work that is held")
        XCTAssertTrue(scheduler.cancelIdle(waiting))
        scheduler.holdIdle(false)
        XCTAssertEqual(started.value, 3)

        // A job that waits for the engines, which a sweep job holds: the sweep starts no other, until it is dropped.
        sweepGoes.open()
        sweep(10..<11, tier: .screen)
        XCTAssertTrue(spin(timeout: 10) { swept(11) })
        let onEngines = scheduler.submitIdle(lane: .hardware) {}
        sweep(11..<12)
        spin(for: 0.05)
        XCTAssertTrue(swept(11), "a sweep job started before idle work that waits for the engines")
        let dropped = Trace.now()
        XCTAssertTrue(scheduler.cancelIdle(onEngines))
        XCTAssertTrue(spin(timeout: 10) { swept(12) }, "the sweep never went on")
        XCTAssertLessThan(ms(dropped, try XCTUnwrap(decoder.calls.last?.start)), Self.promptMs)
    }

    /// Idle work for a small picture of a file whose preview the sweep has queued, or makes, waits for it and does not hold the
    /// sweep back: whoever wants the picture drops the work when the preview lands. It starts when the sweep is done with the file
    /// and nobody did.
    func testIdleWorkForAFileTheSweepIsAboutToMakeWaitsForIt() throws {
        let decoder = FakeDecoder(lanes: [.preview: .general])
        let files = makeFiles(4), goes = [Gate(), Gate()], farGoes = Gate()
        decoder.hold = { url, _ in
            goes[url == files[0].url ? 0 : 1].wait()
            return true
        }
        var limits = LaneLimits()
        limits.sweepLanes = 1
        let plan = LockedValue<(scheduler: DecodeScheduler?, jobs: [DecodeJob])>((nil, []))
        let scheduler = DecodeScheduler(decoder: decoder, pool: PixelBufferPool(device: device), limits: limits) { outcome in
            plan.mutate { $0.jobs.removeAll { $0.key == outcome.job.key } }
            let (scheduler, jobs) = plan.value
            scheduler?.acknowledge(outcome.job.key)
            scheduler?.submit(jobs, visible: [])
        }
        defer {
            plan.value = (nil, [])
            (goes + [farGoes]).forEach { $0.open() }
            scheduler.stop()
        }
        let jobs = (0..<2).map { i in
            DecodeJob(key: JobKey(url: files[i].url, tier: .preview), file: files[i], prio: 1e6 + Double(i), kind: .sweep,
                      lane: .general, targetLongSide: 256, estimateMs: 50)
        }
        plan.value = (scheduler, jobs)
        scheduler.submit(jobs, visible: [])
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.count == 1 }, "the sweep did not start")
        // One for each file of the sweep, one for a file it does not come to: that one starts, though it was handed over last.
        let started = LockedValue<[Int]>([])
        for i in 0..<2 { _ = scheduler.submitIdle(lane: .cpu, for: files[i].url) { started.mutate { $0.append(i) } } }
        _ = scheduler.submitIdle(lane: .cpu, for: files[3].url) {
            started.mutate { $0.append(3) }
            farGoes.wait()
        }
        XCTAssertTrue(spin(timeout: 10) { started.value == [3] }, "\(started.value)")
        goes[0].open()
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.first?.end != nil })
        spin(for: 0.05)
        XCTAssertEqual(decoder.calls.count, 1, "a sweep job started beside idle work")
        farGoes.open()
        // The first file's preview is made: its idle job starts, and the sweep goes on with the second file after it.
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.count == 2 }, "the sweep waits for idle work that waits for it")
        spin(for: 0.05)
        XCTAssertEqual(started.value, [3, 0], "idle work decoded the file the sweep decodes")
        goes[1].open()
        XCTAssertTrue(spin(timeout: 10) { started.value == [3, 0, 1] }, "\(started.value)")
    }

    /// A pipeline of 60 photos around the 13th, those from the 10th to the 16th decoded and every preview the windows of a step
    /// among them reach made: such a step has nothing to decode. Its sweep, on one lane, stays at its first file from the 26th
    /// on until `sweepGoes` opens.
    private func pipelineInItsSweep(_ files: [ImageFile], _ sweepGoes: Gate) -> (ImagePipeline, FakeDecoder) {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 1], lanes: [.preview: .general, .screen: .hardware])
        let far = Set(files[25...].map(\.url))
        decoder.hold = { url, _ in
            guard far.contains(url) else { return false }
            sweepGoes.wait()
            return true
        }
        let pipeline = makePipeline(decoder) { config in
            config.sweepLanes = 1
            config.tuning.fullMaxCostMs = 0
            config.tuning.cheapPreviewMs = .infinity
            config.tuning.skimIntervalMs = 0  // the steps here are as quick as the decodes
            // The same windows however slowly this machine steps.
            config.tuning.screenMaxAhead = 2
            config.tuning.previewMaxAhead = 4
            config.tuning.screenHorizonMs = 60_000
            config.tuning.previewHorizonMs = 60_000
        }
        pipeline.setFiles(files, index: 9)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[9], .screen) })
        for i in [10, 11, 12, 13, 14, 15, 14, 13, 12] {
            pipeline.navigate(to: i, isRepeat: false)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[i], .screen) })
        }
        XCTAssertTrue(spin(timeout: 10) { files[7...17].allSatisfy { !pipeline.cachedTiers(for: $0).isEmpty } })
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.contains { far.contains($0.url) } }, "the sweep did not get there")
        return (pipeline, decoder)
    }

    /// The plan that answers a step leaves the sweep out for a moment (`Plan.sweepFollows`). Over photos that are decoded it
    /// is empty, but idle work for a file the sweep had queued goes on waiting for it.
    func testIdleWorkForAFileOfTheSweepWaitsAcrossAStep() throws {
        let files = makeFiles(60), sweepGoes = Gate()
        defer { sweepGoes.open() }
        let (pipeline, decoder) = pipelineInItsSweep(files, sweepGoes)
        let started = LockedValue<UInt64?>(nil), url = files[30].url
        pipeline.runWhenIdle(lane: .cpu, for: url) { started.value = Trace.now() }
        spin(for: 0.05)  // room for idle work that would start
        XCTAssertTrue(started.value == nil, "idle work beside the sweep that is to make its file")
        let made = decoder.calls.count
        for i in [13, 12, 11] {
            pipeline.navigate(to: i, isRepeat: false)
            spin(for: 0.05)
            XCTAssertTrue(started.value == nil, "idle work for a file of the sweep started in the plan of a step")
        }
        let more = decoder.calls.dropFirst(made).map { "\($0.url.lastPathComponent) \($0.tier)" }
        XCTAssertEqual(more, [], "the steps had something to decode: idle work waited for that")
        sweepGoes.open()
        XCTAssertTrue(spin(timeout: 10) { started.value != nil }, "idle work never started")
        let preview = try XCTUnwrap(decoder.calls(.preview).first { $0.url == url }?.end, "the sweep did not make the file")
        XCTAssertGreaterThan(ms(preview, try XCTUnwrap(started.value)), 0, "idle work started before the sweep made its file")
    }

    /// Idle work for a file that no sweep comes to starts soon after a step, without another step: a file the sweep has made,
    /// and any file when there is no sweep.
    func testIdleWorkForAFileStartsAfterAStepWithoutASweep() throws {
        func startsSoon(_ pipeline: ImagePipeline, _ file: ImageFile, _ what: String) throws {
            let started = LockedValue<UInt64?>(nil), stepped = Trace.now()
            pipeline.navigate(to: 13, isRepeat: false)
            pipeline.runWhenIdle(lane: .cpu, for: file.url) { started.value = Trace.now() }
            XCTAssertTrue(spin(timeout: 10) { started.value != nil }, "idle work never started: \(what)")
            XCTAssertLessThan(ms(stepped, try XCTUnwrap(started.value)), Self.promptMs, what)
            pipeline.navigate(to: 12, isRepeat: false)
            spin(for: 0.05)
        }
        let files = makeFiles(60), sweepGoes = Gate()
        defer { sweepGoes.open() }
        let (pipeline, _) = pipelineInItsSweep(files, sweepGoes)
        try startsSoon(pipeline, files[12], "a file whose preview is made")
        let config = pipeline.config
        var off = config
        off.tuning.sweepEnabled = false
        pipeline.updateConfig(off)
        try startsSoon(pipeline, files[30], "the sweep is off")
        off = config
        off.sweepLanes = 0
        pipeline.updateConfig(off)
        try startsSoon(pipeline, files[30], "the sweep has no lanes")
        pipeline.updateConfig(config)
        pipeline.handleMemoryPressure(critical: false)
        try startsSoon(pipeline, files[30], "the sweep is paused")
    }

    /// A decode that finishes holds idle work back until the pipeline has seen its outcome and planned again: once the
    /// image on screen is sharp the next plan queues its neighbours, and idle work must not slip in before it, even
    /// when the plan before had nothing to queue. A plan made before the pipeline saw an outcome does not count: two
    /// decodes end together, and the plan that the first outcome queued is submitted once the second one has ended,
    /// before the pipeline handles it.
    func testIdleWorkWaitsForThePlanAfterADecode() throws {
        let decoder = FakeDecoder(lanes: [.preview: .cpu, .screen: .cpu, .full: .cpu])
        let files = makeFiles(2)
        let firstGoes = Gate(), secondGoes = Gate()
        decoder.hold = { url, _ in
            (url == files[0].url ? firstGoes : secondGoes).wait()
            return true
        }
        let delivered = LockedValue(0)
        let pool = PixelBufferPool(device: device)
        let scheduler = DecodeScheduler(decoder: decoder, pool: pool, limits: LaneLimits()) { _ in
            delivered.mutate { $0 += 1 }
        }
        defer {
            firstGoes.open()
            secondGoes.open()
            scheduler.stop()
        }
        let jobs = files.map { file in
            DecodeJob(key: JobKey(url: file.url, tier: .screen), file: file, prio: 10, kind: .prefetch, lane: .cpu,
                      targetLongSide: 1024, estimateMs: 60)
        }
        scheduler.submit(jobs, visible: [])
        XCTAssertTrue(spin(timeout: 10) { decoder.calls.count == 2 }, "the decodes did not start")
        let ran = LockedValue<UInt64?>(nil)
        _ = scheduler.submitIdle(lane: .cpu) { ran.value = Trace.now() }
        // A plan while both run, with nothing to queue (the pipeline makes one for another outcome, a preview's).
        scheduler.submit([], visible: [])
        // Both decodes end: nothing is queued or running, but no plan has followed their outcomes yet.
        firstGoes.open()
        secondGoes.open()
        XCTAssertTrue(spin(timeout: 10) { delivered.value == 2 }, "the decodes did not end")
        spin(for: 0.1)  // room for idle work that would start before the plan
        XCTAssertTrue(ran.value == nil, "idle work started between a decode and the plan that follows it")
        // The pipeline has seen the first outcome; the plan it queued has nothing more to decode.
        scheduler.acknowledge(jobs[0].key)
        scheduler.submit([], visible: [])
        spin(for: 0.1)
        XCTAssertTrue(ran.value == nil, "idle work started after a plan made before the pipeline saw an outcome")
        // The pipeline has seen the second one; the plan after it has nothing more to decode either.
        scheduler.acknowledge(jobs[1].key)
        let planned = Trace.now()
        scheduler.submit([], visible: [])
        XCTAssertTrue(spin(timeout: 10) { ran.value != nil }, "idle work did not start after the plan")
        let after = ms(planned, try XCTUnwrap(ran.value))
        XCTAssertLessThan(after, Self.promptMs, "idle work started \(after) ms after the plan")
    }

    /// Held idle work (the image list holds it while the viewer decodes the image on screen) waits however idle the
    /// pipeline is, stays queued in its order, and starts once let go; work submitted meanwhile waits with it.
    func testHeldIdleWorkWaitsUntilLetGo() throws {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 20, .full: 20])
        let pipeline = makePipeline(decoder) { config in config.tuning.fullMaxCostMs = 0 }
        pipeline.setFiles(makeFiles(4), index: 0)
        // Idle: work submitted now runs.
        let idle = LockedValue(false)
        pipeline.runWhenIdle(lane: .cpu) { idle.value = true }
        XCTAssertTrue(spin(timeout: 10) { idle.value }, "the pipeline never got idle")
        let ran = LockedValue<[(job: Int, at: UInt64)]>([])
        pipeline.holdsIdleWork = true
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append((1, Trace.now())) } }
        pipeline.runWhenIdle(lane: .hardware) { ran.mutate { $0.append((2, Trace.now())) } }
        spin(for: 0.2)
        XCTAssertEqual(ran.value.map { $0.job }, [], "held idle work started")
        pipeline.holdsIdleWork = true  // again: nothing changes
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append((3, Trace.now())) } }
        spin(for: 0.1)
        XCTAssertEqual(ran.value.map { $0.job }, [])
        let letGo = Trace.now()
        pipeline.holdsIdleWork = false
        XCTAssertTrue(spin(timeout: 10) { ran.value.count == 3 }, "\(ran.value.map { $0.job })")
        XCTAssertEqual(ran.value.map { $0.job }, [1, 2, 3])
        let after = ms(letGo, try XCTUnwrap(ran.value.first?.at))
        XCTAssertLessThan(after, Self.promptMs, "held idle work started \(after) ms after it was let go")
        // Let go, the next job starts without a hold of its own.
        pipeline.runWhenIdle(lane: .cpu) { ran.mutate { $0.append((4, Trace.now())) } }
        XCTAssertTrue(spin(timeout: 10) { ran.value.count == 4 }, "\(ran.value.map { $0.job })")
        XCTAssertEqual(ran.value.map { $0.job }, [1, 2, 3, 4])
    }

    /// Deferred idle work (the face searches, #105) starts after every other idle job that may start, even ones submitted
    /// later, and does not keep the metadata sweep waiting while it waits (`isIdle`); one that runs does.
    func testDeferredIdleWorkGoesLast() throws {
        let scheduler = DecodeScheduler(decoder: FakeDecoder(), pool: PixelBufferPool(device: device), limits: LaneLimits()) { _ in }
        defer { scheduler.stop() }
        scheduler.submit([], visible: [])  // a plan with nothing to decode
        scheduler.holdIdle(true)
        let ran = LockedValue<[Int]>([])
        let deferredGoes = Gate()
        _ = scheduler.submitIdle(lane: .general, deferred: true) {
            deferredGoes.wait()
            ran.mutate { $0.append(1) }
        }
        XCTAssertTrue(scheduler.isIdle, "deferred work that waits keeps the metadata sweep waiting")
        _ = scheduler.submitIdle(lane: .cpu) { ran.mutate { $0.append(2) } }
        XCTAssertFalse(scheduler.isIdle)
        _ = scheduler.submitIdle(lane: .general, deferred: true) { ran.mutate { $0.append(3) } }
        _ = scheduler.submitIdle(lane: .cpu) { ran.mutate { $0.append(4) } }
        scheduler.holdIdle(false)
        XCTAssertTrue(spin(timeout: 10) { ran.value == [2, 4] }, "\(ran.value)")
        spin(for: 0.05)
        XCTAssertFalse(scheduler.isIdle, "deferred work that runs")
        deferredGoes.open()
        XCTAssertTrue(spin(timeout: 10) { ran.value == [2, 4, 1, 3] }, "\(ran.value)")
        XCTAssertTrue(spin(timeout: 10) { scheduler.isIdle })
    }

    /// Idle work dropped before it started never runs; work that ran cannot be dropped. The pipeline decodes when the
    /// first job is dropped (the open queued the image on screen, synchronously): it cannot have started.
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
        XCTAssertTrue(spin(timeout: 10) { ran.value == [2] }, "\(ran.value)")
        XCTAssertFalse(pipeline.cancelWhenIdle(kept))
        spin(for: 0.1)
        XCTAssertEqual(ran.value, [2])
    }

    /// A sharp tier is awaited until it is cached, or until the screen tier fails (the preview then stays).
    func testASharpTierIsAwaitedUntilItLandsOrFails() {
        let decoder = FakeDecoder(latencyMs: [.preview: 5, .screen: 60, .full: 80])
        decoder.failing = ["img0003.jpg"]
        decoder.failingTiers = [.screen, .full]
        // The previews stay cheap however long a busy runner takes for these: the image jumped to gets one. Otherwise
        // the cost model, which learns from what the decodes take, may find them expensive and decode only the screen
        // tier, which fails here (#155: the 5 ms preview measured 40 ms, the 60 ms screen tier 106 ms).
        let pipeline = makePipeline(decoder) { config in config.tuning.cheapPreviewMs = .infinity }
        let files = makeFiles(10)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(pipeline.awaitsSharpTier(files[0]))
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .screen) })
        XCTAssertFalse(pipeline.awaitsSharpTier(files[0]))
        pipeline.navigate(to: 3, isRepeat: false)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[3], .preview) && pipeline.stats.failures > 0 })
        XCTAssertFalse(pipeline.awaitsSharpTier(files[3]), "a failed screen tier is still awaited")
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .preview)
        let elsewhere = ImageFile(url: URL(fileURLWithPath: "/elsewhere/x.jpg"), name: "x.jpg", byteSize: 1, modified: 1, fileID: 0)
        XCTAssertFalse(pipeline.awaitsSharpTier(elsewhere))
    }

    /// The revision changes with the set and with a file the decode's `stat` restamps, not with a navigation. The
    /// tier held for a thumbnail is the smallest with enough pixels, else the largest; none for another version of the file.
    func testTheRevisionAndTheTierForAThumbnail() throws {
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
        XCTAssertTrue(spin(timeout: 10) { pipeline.files[0].byteSize == 1000 }, "not restamped")
        XCTAssertEqual(pipeline.files[0].fileID, stamp.fileID, "which file it is stayed unknown")
        let restamped = pipeline.filesRevision
        XCTAssertNotEqual(restamped, listedRevision, "the restamp kept the revision")
        pipeline.navigate(to: 2, isRepeat: false)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertEqual(pipeline.filesRevision, restamped, "a navigation changed the revision")

        XCTAssertTrue(spin(timeout: 10) {
            self.has(pipeline, pipeline.files[0], .preview) && self.has(pipeline, pipeline.files[0], .screen)
        })
        let preview = try XCTUnwrap(pipeline.tier(for: pipeline.files[0], atLeast: 1))
        XCTAssertEqual(preview.tier, .preview)
        let side = max(preview.pixels.width, preview.pixels.height)
        XCTAssertEqual(pipeline.tier(for: pipeline.files[0], atLeast: side)?.tier, .preview)
        XCTAssertEqual(pipeline.tier(for: pipeline.files[0], atLeast: side + 1)?.tier, .screen, "a preview that is too small")
        XCTAssertEqual(pipeline.tier(for: pipeline.files[0], atLeast: 1 << 20)?.tier, .screen, "not the largest there is")
        XCTAssertNil(pipeline.tier(for: listed, atLeast: 1), "a tier of another version of the file")
        // img0001's preview fails: its screen tier is the smallest.
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[2], .screen) })
        XCTAssertEqual(pipeline.tier(for: files[2], atLeast: 1)?.tier, .screen)
        // Where it was listed is only where it is looked for first.
        for position in [2, 1, 9, -1] {
            XCTAssertEqual(pipeline.tier(for: files[2], at: position, atLeast: 1)?.tier, .screen, "at \(position)")
        }
    }

    /// Folders with the same names in each (001.jpg, 002.jpg …): the tier of a photo whose position is known costs what it does
    /// among names of their own. By name it is looked for among all the photos that share it.
    func testATierIsFoundWhereThePhotoWasListed() {
        let costs = [false, true].map { shares -> Double in
            let files = (0..<2000).map { i -> ImageFile in
                let name = shares ? "001.jpg" : "\(i).jpg"
                return ImageFile(url: URL(fileURLWithPath: "/nowhere/f\(i)/\(name)"), name: name, byteSize: 1, modified: 1,
                                 fileID: UInt64(i + 1))
            }
            let pipeline = makePipeline(FakeDecoder())
            pipeline.setFiles(files, index: 1990)
            return (0..<40).map { _ in
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                for i in 100..<120 { XCTAssertNil(pipeline.tier(for: files[i], at: i, atLeast: 1)) }
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 2e4
            }.min()!
        }
        print(String(format: "a tier by its position: %.2f µs, %.2f among 2,000 of one name", costs[0], costs[1]))
        XCTAssertLessThan(costs[1], 5 * costs[0])
    }
}
