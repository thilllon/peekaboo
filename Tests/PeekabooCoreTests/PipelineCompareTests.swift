import XCTest
@testable import PeekabooCore

/// Compare mode in the pipeline (#104, `setCompared`): the other photos on screen decode as the current one does, stay
/// cached like it, and get their full tiers within the full-tier budget.
final class PipelineCompareTests: PipelineTestCase {
    /// A photo compared beside the current one, far outside the prefetch windows, has its screen tier decoded as a
    /// visible one, and keeps it under a screen budget that the neighbours' tiers overflow: it is pinned with the current
    /// photo. Compare mode over, it is an ordinary file again: evicted by ETA.
    func testAComparedPhotoDecodesAndStaysPinned() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { config in
            config.screenBudget = 3 << 20
        }
        let files = makeFiles(60)
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { self.has(pipeline, files[10], .screen) })
        spin(for: 0.3)
        XCTAssertFalse(has(pipeline, files[40], .screen), "outside the windows: not prefetched")
        pipeline.setCompared([files[40]], full: false)
        XCTAssertTrue(spin { self.has(pipeline, files[40], .screen) }, "the compared photo's screen tier")
        XCTAssertEqual(Set(pipeline.pinnedFiles.map(\.name)), [files[10].name, files[40].name])
        // Steps fill the budget with the neighbours' screen tiers: the compared one stays.
        for target in 11...14 {
            pipeline.navigate(to: target, isRepeat: false)
            spin(for: 0.15)
            pipeline.setCompared([files[40]], full: false)
        }
        spin(for: 0.3)
        XCTAssertTrue(has(pipeline, files[40], .screen), "pinned: never evicted by budget")
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .screen) - (1 << 20), 3 << 20)
        pipeline.setCompared([], full: false)
        XCTAssertEqual(pipeline.pinnedFiles.map(\.name), [files[14].name])
        for target in [15, 16, 17] {
            pipeline.navigate(to: target, isRepeat: false)
            spin(for: 0.15)
        }
        XCTAssertTrue(spin { !self.has(pipeline, files[40], .screen) }, "not pinned any more: evicted first (farthest ETA)")
    }

    /// With `full`, the compared photos' full tiers decode after the current photo's, in their order, as many as the
    /// full-tier budget holds with it (4000×3000 each here: 48 MB; the budget holds three); the rest only once there is
    /// room. Without it, none. One hardware lane: on two, the second decode may be seen to start before the first.
    func testFullTiersOfComparedPhotosStayWithinTheBudget() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { config in
            config.fullBudget = 150 << 20
            config.hardwareLanes = 1
        }
        let files = makeFiles(20)
        pipeline.setFiles(files, index: 4)
        XCTAssertTrue(spin { self.has(pipeline, files[4], .screen) })
        let others = [files[5], files[6], files[7]]
        pipeline.setCompared(others, full: false)
        XCTAssertTrue(spin { others.allSatisfy { self.has(pipeline, $0, .screen) } })
        spin(for: 0.2)
        XCTAssertEqual(decoder.calls(.full).filter { url in others.contains { $0.url == url.url } }.count, 0, "not asked for")
        pipeline.requestFullResolution()
        pipeline.setCompared(others, full: true)
        XCTAssertTrue(spin { self.has(pipeline, files[4], .full) && self.has(pipeline, files[5], .full)
            && self.has(pipeline, files[6], .full) })
        spin(for: 0.3)
        XCTAssertFalse(has(pipeline, files[7], .full), "beyond the budget: 4 × 48 MB > 150 MB")
        XCTAssertEqual(decoder.calls(.full).map(\.url), files[4...6].map(\.url), "the current photo's full tier first")
        XCTAssertTrue(spin { pipeline.queuedDecodes == 0 })
    }

    /// A compared photo is visible: prefetch waits for its screen tier, as it waits for the current photo's (the first
    /// decodes after the current photo's are the compared ones', ahead of the neighbours').
    func testComparedPhotosDecodeAheadOfPrefetch() {
        let decoder = FakeDecoder(latencyMs: [.preview: 2, .screen: 15, .full: 30])
        let pipeline = makePipeline(decoder) { config in
            config.decodeLanes = 2
            config.reservedLanes = 1
            config.hardwareLanes = 1
            config.generalLanes = 1
        }
        let files = makeFiles(60)
        pipeline.setCompared([files[30], files[31]], full: false)
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { [10, 30, 31].allSatisfy { self.has(pipeline, files[$0], .screen) } })
        let order = decoder.calls(.screen).map(\.url)
        XCTAssertEqual(Set(order.prefix(3)), [files[10].url, files[30].url, files[31].url], "\(order.map(\.lastPathComponent))")
    }

    /// The planner: the compared photos' screen tiers are visible jobs right after the current photo's (a cheap preview
    /// before each), their full tiers prefetch jobs after the current photo's; while skimming their screen tiers wait
    /// for the dwell, as the current photo's does. One that is the cursor's, sharp or out of range plans nothing.
    func testThePlannerPutsComparedPhotosRightAfterTheCurrentOne() {
        let ms: UInt64 = 1_000_000
        var nav = NavModel()
        nav.navigate(to: 100, now: 10_000 * ms, count: 2000, isRepeat: false)
        var c = PlanContext(count: 2000, listingReady: true, cached: { j, t in t == .screen && j == 103 },
                            busy: { _, _ in false }, estimate: { _, t in t == .full ? 60 : t == .screen ? 30 : 4 },
                            cheapPreview: { _ in true }, fullRequested: true, runningWorkMs: 0, decodeBacklog: false,
                            sweepSlots: 0, sweepPaused: false, decodeLanes: 6, reservedLanes: 1)
        c.compared = [101, 102, 103, 100, 5000]
        c.comparedFull = [101]
        let plan = planPrefetch(nav, now: 10_000 * ms + 500 * ms, tuning: PrefetchTuning(), context: c)
        let visible = plan.jobs.filter { $0.kind == .visible }.map { "\($0.index) \($0.tier)" }
        XCTAssertEqual(visible, ["100 preview", "100 screen", "101 preview", "101 screen", "102 preview", "102 screen"])
        let full = plan.jobs.filter { $0.tier == .full }.sorted { $0.prio < $1.prio }.map(\.index)
        XCTAssertEqual(full, [100, 101], "the current photo's full tier first")
        // Skimming: the compared photos' screen tiers wait for the dwell too.
        var skim = NavModel()
        var now = 10_000 * ms
        for k in 0..<8 {
            now += 40 * ms
            skim.navigate(to: 100 + k, now: now, count: 2000, isRepeat: true)
        }
        c.compared = [108, 109]
        c.comparedFull = []
        let skimming = planPrefetch(skim, now: now + ms, tuning: PrefetchTuning(), context: c)
        XCTAssertFalse(skimming.jobs.contains { $0.tier == .screen && [108, 109].contains($0.index) && $0.kind == .visible })
        XCTAssertTrue(skimming.jobs.contains { $0.tier == .preview && $0.index == 108 && $0.kind == .visible })
    }
}
