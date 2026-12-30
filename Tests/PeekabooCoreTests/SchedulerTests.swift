import XCTest
@testable import PeekabooCore

/// The pure planner and navigation model (deterministic: synthetic clocks, closures for the cache).
final class SchedulerTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    /// A model that arrived at `cursor` by unit steps of `intervalMs`; returns the model and the time of the last step.
    private func steady(_ cursor: Int, steps: Int = 8, intervalMs: Double, direction: Int = 1,
                        isRepeat: Bool = false, count: Int = 2000) -> (NavModel, UInt64) {
        var nav = NavModel()
        var now: UInt64 = 10_000 * ms
        var position = cursor - direction * steps
        nav.navigate(to: position, now: now, count: count, isRepeat: false)
        for _ in 0..<steps {
            now += UInt64(intervalMs * 1e6)
            position += direction
            nav.navigate(to: position, now: now, count: count, isRepeat: isRepeat)
        }
        return (nav, now)
    }

    private func context(count: Int = 2000, cached: Set<Int> = [], costs: [Tier: Double] = [.preview: 4, .screen: 30, .full: 60],
                         sweepSlots: Int = 0) -> PlanContext {
        PlanContext(count: count, listingReady: true,
                    cached: { j, t in t == .screen && cached.contains(j) }, busy: { _, _ in false },
                    estimate: { _, t in costs[t]! }, cheapPreview: { _ in true }, fullRequested: false,
                    runningWorkMs: 0, decodeBacklog: false, sweepSlots: sweepSlots, sweepPaused: false,
                    decodeLanes: 6, reservedLanes: 1)
    }

    private func offsets(_ plan: Plan, _ tier: Tier, cursor: Int, kind: JobKind = .prefetch) -> [Int] {
        plan.jobs.filter { $0.tier == tier && $0.kind == kind }.map { $0.index - cursor }
    }

    func testSteadyWindows() {
        let (nav, now) = steady(100, intervalMs: 1000)
        XCTAssertEqual(nav.emaIntervalMs, 1000, accuracy: 1)
        let plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: context())
        // Visible image: preview then screen, both ahead of all prefetch.
        XCTAssertEqual(plan.jobs.filter { $0.kind == .visible }.map(\.tier), [.preview, .screen])
        // I_eff = 1 s: screen ahead K1 = 3 but ETA ≤ 2.5 s keeps +1, +2; behind −1 (1.6 s); preview +1 (1 s ≤ 1.5 s).
        XCTAssertEqual(Set(offsets(plan, .screen, cursor: 100)), [1, 2, -1])
        XCTAssertEqual(Set(offsets(plan, .preview, cursor: 100)), [1])
    }

    /// An expensive preview (a reduced hardware decode, as costly as the screen tier) is not prefetched for a neighbour
    /// whose screen tier is planned: it would land after it and take an engine slot. Outside the screen window, and
    /// while skimming, previews stay; `screenWindowCheapPreviewsOnly = false` restores the old rule.
    func testExpensivePreviewsAreNotPrefetchedInsideTheScreenWindow() {
        let (nav, now) = steady(100, steps: 12, intervalMs: 150)
        var c = context()
        c.cheapPreview = { _ in false }
        let plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: c)
        let screen = Set(offsets(plan, .screen, cursor: 100))
        let previews = Set(offsets(plan, .preview, cursor: 100))
        XCTAssertFalse(screen.isEmpty)
        XCTAssertTrue(previews.isDisjoint(with: screen), "previews \(previews) overlap screen \(screen)")
        XCTAssertFalse(previews.isEmpty, "previews beyond the screen window are still prefetched")

        var legacy = PrefetchTuning()
        legacy.screenWindowCheapPreviewsOnly = false
        let old = planPrefetch(nav, now: now + ms, tuning: legacy, context: c)
        XCTAssertTrue(Set(offsets(old, .preview, cursor: 100)).isSuperset(of: screen.filter { $0 > 0 }))

        // Skimming: the preview is what will be shown, expensive or not.
        let (skimNav, skimNow) = steady(100, steps: 12, intervalMs: 33, isRepeat: true)
        let skim = planPrefetch(skimNav, now: skimNow + ms, tuning: PrefetchTuning(), context: c)
        XCTAssertTrue(offsets(skim, .preview, cursor: 100).contains(1))
    }

    /// Where a key may jump next (`PlanContext.hints`, the next and previous burst's first photos, #106): their screen
    /// tiers are planned only once the image on screen is sharp, the windows have nothing left to plan, no decode runs
    /// and the user does not skim, after every other prefetch; a hint already sharp, the image on screen and one out of
    /// the set are not.
    func testHintsArePlannedOnlyWhenNothingElseIs() {
        let (nav, now) = steady(100, intervalMs: 1000)
        let settled = Set(90...110)
        var c = context(cached: settled)
        c.hints = [190, 10, 100, 2500]
        var plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: c)
        let hinted = plan.jobs.filter { $0.prio >= 1e5 }
        XCTAssertEqual(hinted.map(\.index), [190, 10])
        XCTAssertTrue(hinted.allSatisfy { $0.tier == .screen && $0.kind == .prefetch })
        XCTAssertEqual(plan.jobs.count, 2, "\(plan.jobs)")
        // The windows still have work: not yet.
        c = context()
        c.hints = [190]
        plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: c)
        XCTAssertFalse(plan.jobs.contains { $0.index == 190 })
        XCTAssertFalse(plan.jobs.isEmpty)
        // A decode runs: not yet.
        c = context(cached: settled)
        c.hints = [190]
        c.runningWorkMs = 30
        XCTAssertTrue(planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: c).jobs.isEmpty)
        // Already sharp: nothing.
        c = context(cached: settled.union([190]))
        c.hints = [190]
        XCTAssertTrue(planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: c).jobs.isEmpty)
        // Skimming: not while the keys repeat.
        let (fast, then) = steady(100, steps: 12, intervalMs: 30, isRepeat: true)
        c = context(cached: settled)
        c.hints = [190]
        XCTAssertFalse(planPrefetch(fast, now: then + ms, tuning: PrefetchTuning(), context: c).jobs.contains { $0.index == 190 })
    }

    /// In a set whose steps go burst after burst (`BrowsingOrder.bursts`: four cameras in turn, one burst each) the windows
    /// and the sweep are those of a folder of one camera, over the places of that order: none of another camera's photos
    /// beside the cursor, and no way round the ends of a set that wraps. While the bursts are being made there are none.
    func testTheWindowsGoByTheBursts() {
        // The burst's middle, its last photo and the last photo of all; then a set smaller than the windows, where a way
        // round the ends would count the farthest photo ahead as one behind.
        expectWindowsByTheBursts(cameras: 4, each: 50, places: [70, 99, 199])
        expectWindowsByTheBursts(cameras: 2, each: 3, places: [1, 2, 5])
    }

    /// The same where the steps go through some of the photos (`BrowsingOrder.subset`, #115): the windows, the sweep and the photo
    /// looked at in turns with this one are those of a folder that holds no others.
    func testTheWindowsGoByTheSubset() {
        for (each, stride, places) in [(200, 37, [70, 99, 199]), (6, 500, [1, 2, 5])] {  // (as for the bursts)
            let count = each * stride
            var photos = PhotoSelection(size: count)
            for i in 0..<each { photos.toggle(i * stride + 11) }
            func photo(_ place: Int) -> Int { place * stride + 11 }
            for (interval, isRepeat) in [(1000.0, false), (150, false), (33, true)] {
                for place in places {
                    for (direction, wraps) in [(1, false), (-1, false), (1, true)] where place + direction < each {
                        let isInTurns = interval == 150 && place - direction < each
                        var (single, now) = steady(place, steps: 12, intervalMs: interval, direction: direction, isRepeat: isRepeat, count: each)
                        if isInTurns {
                            for step in [-direction, 0] {
                                now += 150 * ms
                                single.navigate(to: place + step, now: now, count: each, isRepeat: false)
                            }
                        }
                        now += 700 * ms
                        let expected = planPrefetch(single, now: now, tuning: PrefetchTuning(), context: context(count: each, sweepSlots: 40))
                        single.reindex(to: photo(place))
                        if wraps { single.wrap(around: count) }
                        var c = context(count: count, sweepSlots: 40)
                        c.order = .subset(PhotoSubset(photos))
                        let plan = planPrefetch(single, now: now, tuning: PrefetchTuning(), context: c)
                        let what = "\(each) of \(count) photos, \(interval) ms, place \(place), \(direction), wraps \(wraps)"
                        XCTAssertEqual(plan.screenWindow, expected.screenWindow.map(photo), what)
                        XCTAssertEqual(plan.previewWindow, expected.previewWindow.map(photo), what)
                        XCTAssertFalse(plan.screenWindow.isEmpty, what)
                        if isInTurns { XCTAssertEqual(plan.jobs.filter { $0.tier == .full }.count, 2, what) }
                        func jobs(_ plan: Plan, _ position: (Int) -> Int) -> [String] {
                            plan.jobs.map { "\(position($0.index)) \($0.tier) \($0.kind)" + (isInTurns ? "" : " \($0.prio)") }.sorted()
                        }
                        XCTAssertEqual(jobs(plan) { $0 }, jobs(expected, photo), what)
                    }
                }
            }
        }
    }

    private func expectWindowsByTheBursts(cameras: Int, each: Int, places: [Int]) {
        let count = cameras * each
        let files = (0..<count).map { i in
            ImageFile(url: URL(fileURLWithPath: "/photos/\(i).jpg"), name: "\(i).jpg", byteSize: 1, modified: 1, fileID: UInt64(i))
        }
        var entries: [URL: CaptureIndex.Entry] = [:]
        for (i, file) in files.enumerated() {
            entries[file.url] = CaptureIndex.Entry(stamp: FileStamp(file)!, metadata: CaptureMetadata(
                time: CaptureTime(local: Double(i / cameras)), camera: "camera \(i % cameras)"))
        }
        let bursts = Bursts(files, index: CaptureIndex(entries: entries, isComplete: true), gap: 2, interleaved: true)
        func photo(_ place: Int) -> Int { place / each + place % each * cameras }
        XCTAssertEqual((0..<count).map(bursts.photo), (0..<count).map(photo), "camera after camera")

        for (interval, isRepeat) in [(1000.0, false), (150, false), (33, true)] {
            for place in places {
                for (direction, wraps) in [(1, false), (-1, false), (1, true)] where place + direction < count {
                    var (single, now) = steady(place, steps: 12, intervalMs: interval, direction: direction, isRepeat: isRepeat, count: count)
                    now += 700 * ms
                    let expected = planPrefetch(single, now: now, tuning: PrefetchTuning(), context: context(count: count, sweepSlots: 40))
                    single.reindex(to: photo(place))
                    if wraps { single.wrap(around: count) }
                    var c = context(count: count, sweepSlots: 40)
                    c.order = .bursts(bursts)
                    var plan = planPrefetch(single, now: now, tuning: PrefetchTuning(), context: c)
                    let what = "\(count) photos, \(interval) ms, place \(place), \(direction), wraps \(wraps)"
                    XCTAssertEqual(plan.screenWindow, expected.screenWindow.map(photo), what)
                    XCTAssertEqual(plan.previewWindow, expected.previewWindow.map(photo), what)
                    XCTAssertFalse(plan.screenWindow.isEmpty, what)
                    XCTAssertEqual(plan.jobs.map { "\($0.index) \($0.tier) \($0.kind) \($0.prio)" },
                                   expected.jobs.map { "\(photo($0.index)) \($0.tier) \($0.kind) \($0.prio)" }, what)
                    c.order = .unknown
                    plan = planPrefetch(single, now: now, tuning: PrefetchTuning(), context: c)
                    XCTAssertEqual(plan.screenWindow + plan.previewWindow, [], what)
                    XCTAssertTrue(plan.jobs.allSatisfy { $0.kind != .prefetch || $0.tier == .full }, "\(what): \(plan.jobs)")
                    XCTAssertTrue(plan.jobs.contains { $0.kind == .visible && $0.index == photo(place) }, what)
                }
            }
        }
    }

    /// The windows of a user who rests: a look past the horizon plans 3 screen tiers ahead and 2 behind, one after another
    /// (the next photo's beside any other decode), and the previews beside the photo, however long it takes and whatever the
    /// pace was before (#262).
    func testARestPlansTheNeighboursHoweverLongTheLook() {
        var tuning = PrefetchTuning()
        tuning.fullMaxCostMs = 0  // no full tier
        for interval in [33.0, 150, 1000, 2000, 5000] {
            for direction in [1, -1] {
                let (nav, now) = steady(100, intervalMs: interval, direction: direction, isRepeat: interval < 100)
                for look in [2501.0, 10_000, 3_600_000] {
                    let what = "\(interval) ms, \(direction), a look of \(look) ms", at = now + UInt64(look * 1e6)
                    var c = context(cached: [100]), sharp: Set<Int> = [100], order: [Int] = []
                    var plan = planPrefetch(nav, now: at, tuning: tuning, context: c)
                    XCTAssertEqual(offsets(plan, .preview, cursor: 100).map { $0 * direction }, [1, -1], what)
                    // Kept once they land.
                    XCTAssertTrue(plan.screenWindow.allSatisfy { nav.eta($0, now: at, tuning: tuning) <= tuning.screenHorizonMs }, what)
                    while let next = offsets(plan, .screen, cursor: 100).first, order.count < 10 {
                        XCTAssertEqual(offsets(plan, .screen, cursor: 100).count, 1, what)
                        XCTAssertEqual(plan.screenWindow, [100 + next], "read ahead: \(what)")
                        c.runningWorkMs = 30
                        let beside = offsets(planPrefetch(nav, now: at, tuning: tuning, context: c), .screen, cursor: 100)
                        XCTAssertEqual(beside, order.isEmpty ? [direction] : [], what)
                        sharp.insert(100 + next)
                        order.append(next * direction)
                        c = context(cached: sharp)
                        plan = planPrefetch(nav, now: at, tuning: tuning, context: c)
                    }
                    XCTAssertEqual(order, [1, -1, 2, -2, 3], what)
                    XCTAssertTrue(plan.jobs.isEmpty, "\(what): \(plan.jobs)")
                    XCTAssertNil(plan.wakeAfterMs, what)
                }
            }
        }
    }

    /// While the photo on screen is not sharp, a rest reads no neighbour's file ahead: it would share the card or volume with it.
    func testARestReadsNothingAheadBesideThePhotoOnScreen() {
        let (nav, now) = steady(100, intervalMs: 1000)
        for work in [0.0, 30] {
            var c = context()
            c.runningWorkMs = work
            let plan = planPrefetch(nav, now: now + 10_000 * ms, tuning: PrefetchTuning(), context: c)
            XCTAssertEqual(offsets(plan, .screen, cursor: 100), [1])
            XCTAssertEqual(plan.screenWindow, [])
        }
    }

    /// Other neighbours that a filter, a batch or an import brings are planned as after a step to the photo on screen, side by
    /// side, whatever the look so far left of the windows; the look goes on.
    func testNewNeighboursArePlannedAsAfterAStep() {
        let tuning = PrefetchTuning()
        for interval in [150.0, 400, 1000, 2000] {
            for look in [1300.0, 1900, 2499, 10_000] {
                let (stepped, start) = steady(100, intervalMs: interval)
                var nav = stepped
                let now = start + UInt64(look * 1e6)
                nav.takeNeighbours(now: now)
                XCTAssertEqual(nav.lastNav, start)
                XCTAssertEqual(nav.epoch, stepped.epoch)
                for later in [0, 200, 1300, 2499] as [UInt64] {
                    let plan = planPrefetch(nav, now: now + later * ms, tuning: tuning, context: context(cached: [100]))
                    let after = planPrefetch(stepped, now: start + later * ms, tuning: tuning, context: context(cached: [100]))
                    let ahead = { (plan: Plan) in plan.jobs.filter { $0.tier != .full && $0.index != 100 } }
                    XCTAssertEqual(ahead(plan), ahead(after), "\(interval) ms, a look of \(look) ms, \(later) ms after")
                    XCTAssertEqual(plan.screenWindow, after.screenWindow)
                }
                XCTAssertTrue(nav.rests(now: now + 2501 * ms, tuning: tuning))
            }
        }
    }

    /// What the budgets let go of at rest is not planned again, and nothing farther off either, for which there is no more room;
    /// nor is a photo a key may jump to, which would take the place of a neighbour.
    func testARestPlansNothingFartherThanWhatTheBudgetsLetGo() {
        var tuning = PrefetchTuning()
        tuning.fullMaxCostMs = 0  // no full tier
        let (nav, now) = steady(100, intervalMs: 1000)
        func planned(sharp: Set<Int>, letGo: Int?) -> [Int] {
            var c = context(cached: sharp)
            c.busy = { j, tier in tier == .screen && j == letGo }
            c.letGo = c.busy
            c.hints = [150]
            let plan = planPrefetch(nav, now: now + 10_000 * ms, tuning: tuning, context: c)
            XCTAssertNil(plan.wakeAfterMs)
            return offsets(plan, .screen, cursor: 100)
        }
        XCTAssertEqual(planned(sharp: [100, 101, 99], letGo: nil), [2])
        XCTAssertEqual(planned(sharp: [100, 101, 99], letGo: 102), [])
        XCTAssertEqual(planned(sharp: [100, 101, 99, 102], letGo: 98), [])
        XCTAssertEqual(planned(sharp: [100, 101, 99, 102], letGo: 103), [-2])
        XCTAssertEqual(planned(sharp: Set(98...102), letGo: 103), [])
        XCTAssertEqual(planned(sharp: Set(98...103), letGo: nil), [50])
    }

    /// Before the rest the plans are those of a planner that knows none: the same jobs in the same order, at any pace.
    func testTheRestChangesNoPlanBeforeIt() {
        let tuning = PrefetchTuning()
        var without = tuning
        without.restIntervalMs = .infinity
        for interval in [22.0, 33, 60, 110, 125, 200, 400, 700, 1000, 1500, 2000, 3500] {
            for direction in [1, -1] {
                let (nav, now) = steady(100, steps: 12, intervalMs: interval, direction: direction, isRepeat: interval < 120)
                for look in [0.5, 10, 45, 119, 121, 400, 999, 1249, 1251, 1500, 1900, 2200, 2499] {
                    let at = now + UInt64(look * 1e6), what = "\(interval) ms, \(direction), a look of \(look) ms"
                    for cached: Set<Int> in [[], [100], [100, 100 + direction], [100, 101, 102, 103, 99]] {
                        let c = context(cached: cached, sweepSlots: 20)
                        let plan = planPrefetch(nav, now: at, tuning: tuning, context: c)
                        let other = planPrefetch(nav, now: at, tuning: without, context: c)
                        XCTAssertEqual(plan.jobs, other.jobs, what)
                        XCTAssertEqual(plan.screenWindow, other.screenWindow, what)
                    }
                }
            }
        }
    }

    /// Where the horizon leaves a photo of the windows out, a plan follows as the rest begins; where all are sharp, none does.
    func testAPlanFollowsAsTheRestBeginsWhereItHasSomethingToDecode() {
        var tuning = PrefetchTuning()
        tuning.fullMaxCostMs = 0  // nor one for the full tier
        let (nav, now) = steady(100, intervalMs: 1000)
        let left = planPrefetch(nav, now: now + 2000 * ms, tuning: tuning, context: context(cached: [100, 101, 99]))
        XCTAssertEqual(left.wakeAfterMs ?? 0, 500, accuracy: 0.5)
        XCTAssertNil(planPrefetch(nav, now: now + 2000 * ms, tuning: tuning, context: context(cached: Set(90...110))).wakeAfterMs)
    }

    /// A rest plans no neighbour while it is held (an import) or the horizons are 0 (a closed window), and asks for no plan of
    /// its own; a step meanwhile plans what it always did.
    func testARestThatIsHeldPlansNoNeighbour() {
        let (nav, now) = steady(100, intervalMs: 1000)
        var tuning = PrefetchTuning()
        tuning.fullMaxCostMs = 0  // no full tier
        var held = context(cached: [100])
        held.restHeld = true
        var plan = planPrefetch(nav, now: now + 10_000 * ms, tuning: tuning, context: held)
        XCTAssertTrue(plan.jobs.isEmpty, "\(plan.jobs)")
        XCTAssertNil(plan.wakeAfterMs)
        XCTAssertEqual(planPrefetch(nav, now: now + ms, tuning: tuning, context: held).jobs,
                       planPrefetch(nav, now: now + ms, tuning: tuning, context: context(cached: [100])).jobs)
        (tuning.screenHorizonMs, tuning.previewHorizonMs) = (0, 0)
        for look in [1, 1000, 10_000] as [UInt64] {
            plan = planPrefetch(nav, now: now + look * ms, tuning: tuning, context: context(cached: [100]))
            XCTAssertTrue(plan.jobs.isEmpty, "\(plan.jobs)")
            XCTAssertNil(plan.wakeAfterMs)
        }
    }

    func testFastWindowsGrowWithVelocity() {
        let (nav, now) = steady(100, steps: 12, intervalMs: 150)
        let plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: context())
        let ie = nav.iEff(now: now + ms, tuning: PrefetchTuning())
        let k1 = min(max(2 + Int((250 / ie).rounded(.up)), 2), 12)
        let k0 = min(max(4 + Int((1000 / ie).rounded(.up)), 4), 48)
        let screenAhead = offsets(plan, .screen, cursor: 100).filter { $0 > 0 }
        let previewAhead = offsets(plan, .preview, cursor: 100).filter { $0 > 0 }
        // Windows are bounded by count (K1/K0) and by the ETA horizons (2.5 s / 1.5 s).
        XCTAssertEqual(screenAhead.max(), min(k1, Int(2500 / ie)))
        XCTAssertEqual(previewAhead.max(), min(k0, Int(1500 / ie)))
        XCTAssertGreaterThan(k0, 4)
        XCTAssertLessThanOrEqual(offsets(plan, .screen, cursor: 100).filter { $0 < 0 }.count, 2)
        XCTAssertLessThanOrEqual(offsets(plan, .preview, cursor: 100).filter { $0 < 0 }.count, 4)
    }

    func testEarliestDeadlineFirstPreviewBeforeScreen() {
        let (nav, now) = steady(100, steps: 12, intervalMs: 150)
        let plan = planPrefetch(nav, now: now + ms, tuning: PrefetchTuning(), context: context())
        let prefetch = plan.jobs.filter { $0.kind == .prefetch }
        XCTAssertEqual(prefetch.map(\.prio), prefetch.map(\.prio).sorted(), "prefetch must be deadline ordered")
        for job in prefetch where job.tier == .screen {
            guard let preview = prefetch.firstIndex(where: { $0.index == job.index && $0.tier == .preview }) else { continue }
            XCTAssertLessThan(preview, prefetch.firstIndex(of: job)!, "preview of \(job.index) must precede its screen tier")
        }
    }

    func testSkimmingDefersVisibleScreenUntilDwell() {
        let (nav, now) = steady(100, steps: 20, intervalMs: 33, isRepeat: true)
        let tuning = PrefetchTuning()
        XCTAssertTrue(nav.isSkimming(now: now + 5 * ms, tuning: tuning))
        let during = planPrefetch(nav, now: now + 5 * ms, tuning: tuning, context: context())
        XCTAssertEqual(during.jobs.filter { $0.kind == .visible }.map(\.tier), [.preview], "skimming shows previews only")
        let dwell = tuning.dwellMs(ema: nav.emaIntervalMs)
        XCTAssertEqual(dwell, min(max(1.5 * nav.emaIntervalMs, 40), 120), accuracy: 0.001)
        XCTAssertEqual(during.wakeAfterMs ?? 0, dwell - 5, accuracy: 0.5)
        let after = planPrefetch(nav, now: now + UInt64((dwell + 1) * 1e6), tuning: tuning, context: context())
        XCTAssertTrue(after.jobs.contains { $0.kind == .visible && $0.tier == .screen })
    }

    func testFeasibilityLeadsTheTarget() {
        // 30/s with a 150 ms screen tier: the next images are passed before their decode could finish.
        let (nav, now) = steady(100, steps: 20, intervalMs: 33, isRepeat: true)
        let plan = planPrefetch(nav, now: now + 5 * ms, tuning: PrefetchTuning(),
                                context: context(costs: [.preview: 10, .screen: 150, .full: 400]))
        let screen = offsets(plan, .screen, cursor: 100).filter { $0 > 0 }.sorted()
        XCTAssertFalse(screen.contains(1))
        XCTAssertFalse(screen.contains(2))
        XCTAssertFalse(screen.isEmpty, "screen tier should aim at images reached as their decode finishes")
        XCTAssertGreaterThanOrEqual(screen.first ?? 0, 4)
        // Previews still cover the whole fast window.
        XCTAssertGreaterThan(offsets(plan, .preview, cursor: 100).filter { $0 > 0 }.count, 20)
    }

    /// While skimming, the screen tier of an image just passed looks feasible (its reversal ETA is ≥ 900 ms), but its
    /// decode cannot be aborted: a long one (progressive JPEG) started for every image passed was still running beside
    /// the decode of the image the user stopped on. Short (hardware) decodes of the images passed stay planned.
    func testSkimmingSkipsLongDecodesOfImagesPassed() {
        let (nav, now) = steady(100, steps: 20, intervalMs: 33, isRepeat: true)
        let tuning = PrefetchTuning()
        XCTAssertTrue(nav.isSkimming(now: now + 5 * ms, tuning: tuning))
        let hardware: [Tier: Double] = [.preview: 4, .screen: 45, .full: 50]
        let progressive: [Tier: Double] = [.preview: 32, .screen: 250, .full: 290]
        let cheap = planPrefetch(nav, now: now + 5 * ms, tuning: tuning, context: context(costs: hardware))
        XCTAssertEqual(Set(offsets(cheap, .screen, cursor: 100).filter { $0 < 0 }), [-1, -2])
        let costly = planPrefetch(nav, now: now + 5 * ms, tuning: tuning, context: context(costs: progressive))
        XCTAssertEqual(offsets(costly, .screen, cursor: 100).filter { $0 < 0 }, [], "long decodes of images passed")
        XCTAssertTrue(offsets(costly, .preview, cursor: 100).contains(-1), "the images passed keep their previews")
        // The bound is the decode with every lane busy, against `skimBehindMaxMs`.
        var loose = tuning
        loose.skimBehindMaxMs = 250 * (1 + tuning.alpha * 5)
        let allowed = planPrefetch(nav, now: now + 5 * ms, tuning: loose, context: context(costs: progressive))
        XCTAssertEqual(Set(offsets(allowed, .screen, cursor: 100).filter { $0 < 0 }), [-1, -2])
        // Once the user stops, the image passed is prefetched whatever it costs.
        let (stopped, stoppedAt) = steady(100, intervalMs: 1000)
        let settled = planPrefetch(stopped, now: stoppedAt + ms, tuning: tuning, context: context(costs: progressive))
        XCTAssertTrue(offsets(settled, .screen, cursor: 100).contains(-1))
    }

    func testABToggleDetectionAndPartnerETA() {
        var nav = NavModel()
        var now: UInt64 = 1000 * ms
        nav.navigate(to: 5, now: now, count: 100, isRepeat: false)
        for target in [6, 5, 6, 5] {
            now += 700 * ms
            nav.navigate(to: target, now: now, count: 100, isRepeat: false)
        }
        XCTAssertTrue(nav.isAB)
        XCTAssertEqual(nav.abPartner, 6)
        XCTAssertEqual(nav.eta(6, now: now, tuning: PrefetchTuning()), nav.iEff(now: now, tuning: PrefetchTuning()), accuracy: 0.001)
    }

    func testJumpResetsVelocity() {
        var (nav, now) = steady(100, intervalMs: 50)
        XCTAssertLessThan(nav.emaIntervalMs, 100)
        now += 50 * ms
        nav.navigate(to: 500, now: now, count: 2000, isRepeat: false)
        XCTAssertEqual(nav.emaIntervalMs, 1000)
        XCTAssertTrue(nav.history.isEmpty)
        nav.navigate(to: 1999, now: now + ms, count: 2000, isRepeat: false)
        XCTAssertEqual(nav.direction, -1, "End jumps travel backwards")
    }

    /// Home, End and the jumps head the way they move (#102): the heading sets the direction, also for a move of one
    /// image the other way (Home from the second image, End from the one before last), and the velocity starts over.
    /// A jump of one image in its heading is a step.
    func testHomeEndAndJumpsHeadTheWayTheyMove() {
        var (nav, now) = steady(1, intervalMs: 300, direction: -1)
        XCTAssertEqual(nav.direction, -1)
        now += 300 * ms
        nav.navigate(to: 0, now: now, count: 2000, isRepeat: false, heading: 1)
        XCTAssertEqual(nav.direction, 1, "Home from the second image goes on forwards")
        XCTAssertEqual(nav.emaIntervalMs, 1000)
        XCTAssertTrue(nav.history.isEmpty)
        (nav, now) = steady(1998, intervalMs: 300)
        nav.navigate(to: 1999, now: now + 300 * ms, count: 2000, isRepeat: false, heading: -1)
        XCTAssertEqual(nav.direction, -1, "End from the image before last goes on backwards")
        (nav, now) = steady(500, intervalMs: 300, direction: -1)
        nav.navigate(to: 510, now: now + 300 * ms, count: 2000, isRepeat: false, heading: 1)
        XCTAssertEqual(nav.direction, 1, "a jump ahead")
        (nav, now) = steady(500, intervalMs: 300)
        nav.navigate(to: 490, now: now + 300 * ms, count: 2000, isRepeat: false, heading: -1)
        XCTAssertEqual(nav.direction, -1, "a jump back, which went forwards before")
        nav.navigate(to: 0, now: now + 600 * ms, count: 2000, isRepeat: false, heading: -1)
        XCTAssertEqual(nav.direction, -1, "a jump back to the first image")
        (nav, now) = steady(500, intervalMs: 300, direction: -1)
        nav.navigate(to: 499, now: now + 300 * ms, count: 2000, isRepeat: false, heading: -1)
        XCTAssertEqual(nav.history.count, 6, "a jump of one image back is a step, in the history")
        XCTAssertEqual(nav.history.last, -1)
        XCTAssertLessThan(nav.emaIntervalMs, 400, "the rhythm goes on")
    }

    /// No move with a heading (the slideshow starts on the photo on screen, #123) sets the direction alone: the rhythm
    /// and the history stay, and the clock starts again, so the next photo that way is planned at once.
    func testAHeadingWithoutAMoveSetsTheDirectionAlone() {
        var (nav, now) = steady(500, intervalMs: 300, direction: -1)
        let ema = nav.emaIntervalMs, history = nav.history
        now += 5000 * ms
        nav.navigate(to: 500, now: now, count: 2000, isRepeat: false, heading: 1)
        XCTAssertEqual(nav.direction, 1)
        XCTAssertEqual(nav.cursor, 500)
        XCTAssertEqual(nav.emaIntervalMs, ema)
        XCTAssertEqual(nav.history, history)
        XCTAssertEqual(nav.msSinceNav(now: now), 0)
        XCTAssertLessThan(nav.eta(501, now: now, tuning: PrefetchTuning()), nav.eta(499, now: now, tuning: PrefetchTuning()))
        // Without a heading, no move changes nothing of the direction.
        nav.navigate(to: 500, now: now + ms, count: 2000, isRepeat: false)
        XCTAssertEqual(nav.direction, 1)
    }

    /// The browsing set changing around the cursor (a removal, an undo) is no step: the direction, the rhythm and the
    /// A/B history stay, while the navigation clock and the epoch move on.
    func testARepositionKeepsTheDirectionAndTheRhythm() {
        var (nav, now) = steady(100, intervalMs: 300, direction: -1)
        let before = nav
        now += 2000 * ms
        nav.reposition(to: 101, now: now)
        XCTAssertEqual(nav.cursor, 101)
        XCTAssertEqual(nav.direction, -1)
        XCTAssertEqual(nav.emaIntervalMs, before.emaIntervalMs)
        XCTAssertEqual(nav.history, before.history)
        XCTAssertEqual(nav.lastNav, now)
        XCTAssertEqual(nav.epoch, before.epoch + 1)
        nav.reposition(to: 99, now: now + ms)
        XCTAssertEqual(nav.direction, -1, "not a step forwards or backwards")
        XCTAssertEqual(nav.history, before.history)
    }

    func testBehindETAIncludesReversalPenalty() {
        let (nav, now) = steady(100, intervalMs: 1000)
        let tuning = PrefetchTuning()
        XCTAssertEqual(nav.eta(101, now: now, tuning: tuning), 1000, accuracy: 1)
        XCTAssertEqual(nav.eta(99, now: now, tuning: tuning), 1600, accuracy: 1)
    }

    func testSweepRingOrderAndPausedWhileSkimming() {
        let (nav, now) = steady(100, intervalMs: 1000)
        let plan = planPrefetch(nav, now: now + 30 * ms, tuning: PrefetchTuning(), context: context(sweepSlots: 10))
        let sweep = plan.jobs.filter { $0.kind == .sweep }
        XCTAssertEqual(sweep.count, 10)
        XCTAssertTrue(sweep.allSatisfy { $0.tier == .preview })
        let distances = sweep.map { abs($0.index - 100) }
        XCTAssertEqual(distances, distances.sorted(), "ring order around the cursor")
        let (fast, fastNow) = steady(100, steps: 20, intervalMs: 33, isRepeat: true)
        let skim = planPrefetch(fast, now: fastNow + ms, tuning: PrefetchTuning(), context: context(sweepSlots: 10))
        XCTAssertTrue(skim.jobs.allSatisfy { $0.kind != .sweep }, "sweep pauses while skimming")
    }

    /// The ring scan visits up to 2×1024 files; the pass that answers a key press leaves it out, a wake runs it.
    func testSweepWaitsForThePassAfterTheNavigation() {
        let (nav, now) = steady(100, intervalMs: 1000)
        let tuning = PrefetchTuning()
        let atKey = planPrefetch(nav, now: now + ms, tuning: tuning, context: context(sweepSlots: 10))
        XCTAssertTrue(atKey.jobs.allSatisfy { $0.kind != .sweep }, "the key press waits for the sweep's ring scan")
        XCTAssertTrue(atKey.sweepFollows)
        XCTAssertEqual(atKey.wakeAfterMs ?? .infinity, tuning.sweepAfterNavMs - 1, accuracy: 0.5)
        let later = planPrefetch(nav, now: now + UInt64(tuning.sweepAfterNavMs + 1) * ms, tuning: tuning,
                                 context: context(sweepSlots: 10))
        XCTAssertEqual(later.jobs.filter { $0.kind == .sweep }.count, 10)
        XCTAssertFalse(later.sweepFollows)
        // Where no sweep is to come, nothing is told to wait for it.
        var paused = context(sweepSlots: 10), off = tuning
        paused.sweepPaused = true
        off.sweepEnabled = false
        for (tuning, context) in [(tuning, paused), (tuning, context(sweepSlots: 0)), (off, context(sweepSlots: 10))] {
            XCTAssertFalse(planPrefetch(nav, now: now + ms, tuning: tuning, context: context).sweepFollows)
        }
    }

    func testSpeculativeFullAfterDwellWhenCheap() {
        // Just opened (no rhythm yet): the fixed dwell.
        var nav = NavModel()
        let now: UInt64 = 10_000 * ms
        nav.navigate(to: 100, now: now, count: 2000, isRepeat: false)
        let tuning = PrefetchTuning()
        let early = planPrefetch(nav, now: now + 100 * ms, tuning: tuning, context: context(cached: [100]))
        XCTAssertFalse(early.jobs.contains { $0.tier == .full })
        XCTAssertEqual(early.wakeAfterMs ?? 0, 300, accuracy: 1)
        let late = planPrefetch(nav, now: now + 401 * ms, tuning: tuning, context: context(cached: [100]))
        XCTAssertTrue(late.jobs.contains { $0.tier == .full && $0.index == 100 })
        let costly = planPrefetch(nav, now: now + 401 * ms, tuning: tuning,
                                  context: context(cached: [100], costs: [.preview: 4, .screen: 30, .full: 900]))
        XCTAssertFalse(costly.jobs.contains { $0.tier == .full }, "expensive full resolution waits for zoom intent")
    }

    /// Stepping at ~420 ms per image, a fixed 400 ms dwell started a full decode just before every key press (all of
    /// them wasted). While the user steps at a rhythm, the full tier is speculated once they stay clearly longer.
    func testSpeculativeFullFollowsTheRhythm() {
        let tuning = PrefetchTuning()
        let (nav, now) = steady(100, intervalMs: 420)
        let dwell = tuning.fullDwellMs(for: nav)
        XCTAssertEqual(dwell, 1.5 * nav.emaIntervalMs, accuracy: 0.001)
        let usual = planPrefetch(nav, now: now + 401 * ms, tuning: tuning, context: context(cached: [100]))
        XCTAssertFalse(usual.jobs.contains { $0.tier == .full }, "speculated before the user usually leaves")
        XCTAssertEqual(usual.wakeAfterMs ?? 0, dwell - 401, accuracy: 0.5)
        let lingering = planPrefetch(nav, now: now + UInt64((dwell + 1) * 1e6), tuning: tuning, context: context(cached: [100]))
        XCTAssertTrue(lingering.jobs.contains { $0.tier == .full && $0.index == 100 })
        // Slow browsing: capped.
        let (slow, _) = steady(100, intervalMs: 2000)
        XCTAssertEqual(tuning.fullDwellMs(for: slow), 1500, accuracy: 0.001)
        // A/B toggling keeps both full tiers pinned: the fixed dwell.
        var ab = NavModel()
        var t: UInt64 = 1000 * ms
        ab.navigate(to: 5, now: t, count: 100, isRepeat: false)
        for target in [6, 5, 6, 5] {
            t += 300 * ms
            ab.navigate(to: target, now: t, count: 100, isRepeat: false)
        }
        XCTAssertTrue(ab.isAB)
        XCTAssertEqual(tuning.fullDwellMs(for: ab), tuning.fullDwellMs)
    }

    func testCostModelLearnsAndScales() {
        var costs = CostModel()
        let url = URL(fileURLWithPath: "/x/a.png")
        XCTAssertGreaterThan(costs.estimate(url: url, info: nil, tier: .preview), 100, "PNG previews are not cheap")
        costs.record(url: url, info: nil, tier: .preview, ms: 2, concurrency: 1)
        XCTAssertEqual(costs.estimate(url: url, info: nil, tier: .preview), 2, accuracy: 0.001)
        costs.record(url: url, info: nil, tier: .preview, ms: 12, concurrency: 1)
        XCTAssertEqual(costs.estimate(url: url, info: nil, tier: .preview), 0.7 * 2 + 0.3 * 12, accuracy: 0.001)
        XCTAssertEqual(CostModel.family(of: URL(fileURLWithPath: "/x/b.CR3")), .raw)
    }
}
