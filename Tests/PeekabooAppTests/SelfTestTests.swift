import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The self-test's JSON (`--selftest`, #147): every field scripts read keeps its meaning, and each phase also says
/// where its steps ran (efficiency or performance cores) and what each navigation cost the main thread in all turns.
final class SelfTestTests: ViewerTestCase {
    /// Efficiency CPUs from the device tree, as many as `hw.perflevel1.logicalcpu` says (Apple silicon with two levels).
    func testEfficiencyCoresComeFromTheDeviceTree() throws {
        var levels: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.nperflevels", &levels, &size, nil, 0) == 0, levels > 1 else {
            throw XCTSkip("one performance level")
        }
        var count: Int32 = 0
        size = MemoryLayout<Int32>.size
        XCTAssertEqual(sysctlbyname("hw.perflevel1.logicalcpu", &count, &size, nil, 0), 0)
        let efficiency = CPUClusters.efficiency
        XCTAssertEqual(efficiency.source, "devicetree")
        XCTAssertEqual(efficiency.cpus.count, Int(count), "\(efficiency.cpus.sorted())")
        XCTAssertTrue(efficiency.cpus.allSatisfy { $0 >= 0 && $0 < ProcessInfo.processInfo.processorCount })
        XCTAssertGreaterThanOrEqual(CPUClusters.current(), 0)
        let before = CPUClusters.threadNanos()
        var sink = 0
        for i in 0..<200_000 { sink &+= i &* i }
        XCTAssertGreaterThan(CPUClusters.threadNanos(), before, "\(sink)")
    }

    func testEachPhaseReportsItsCoresAndTheMainThreadPerNavigation() throws {
        let viewer = try makeViewer()
        writeSequence(10, width: 1600, height: 1067)
        let test = SelfTest(folder: folder, viewer: viewer)
        test.stepCounts = (slow: 4, fast: 4)
        test.launchWait = 0.5
        var results: [String: Any]?
        test.onFinish = { results = $0 }
        test.start()
        XCTAssertTrue(spin(30) { results != nil }, "the self-test did not finish")
        let json = try XCTUnwrap(results)
        XCTAssertEqual(json["timed_out"] as? Bool, false)
        XCTAssertEqual(json["cpu_efficiency_cores"] as? [Int], CPUClusters.efficiency.cpus.sorted())
        XCTAssertNotNil(json["cpu_topology"] as? String)
        XCTAssertGreaterThan((json["memory_footprint_mb"] as? NSNumber)?.doubleValue ?? 0, 0)
        XCTAssertGreaterThanOrEqual((json["memory_footprint_peak_mb"] as? NSNumber)?.doubleValue ?? 0,
                                    (json["memory_footprint_mb"] as? NSNumber)?.doubleValue ?? 1)
        for phase in ["nav_3hz", "nav_30hz"] {
            let summary = try XCTUnwrap(json[phase] as? [String: Any], phase)
            // The fields scripts read, as before.
            for key in ["steps", "presented", "stale", "never_shown", "p50_ms", "p95_ms", "max_ms", "main_thread_p50_ms",
                        "main_thread_max_ms", "hit_p50_ms", "commit_p50_ms", "first_tier"] {
                XCTAssertNotNil(summary[key], "\(phase): \(key)")
            }
            let steps = try XCTUnwrap(summary["steps"] as? Int)
            XCTAssertEqual(steps, 4, phase)
            let starts = try XCTUnwrap(summary["step_cpu_start"] as? [Int])
            XCTAssertEqual(starts.count, steps)
            XCTAssertEqual((summary["step_cpu_end"] as? [Int])?.count, steps)
            XCTAssertEqual((summary["step_main_thread_ms"] as? [NSNumber])?.count, steps)
            let perStep = try XCTUnwrap(summary["step_cpu_to_next_ms"] as? [NSNumber])
            XCTAssertEqual(perStep.count, steps - 1, "one interval between two steps")
            let e = try XCTUnwrap(summary["e_start_steps"] as? Int), p = try XCTUnwrap(summary["p_start_steps"] as? Int)
            XCTAssertEqual(e + p, steps, "every step started on a known core: \(starts)")
            XCTAssertEqual(e, starts.filter(CPUClusters.isEfficiency).count)
            XCTAssertNotNil(summary["migrated_steps"] as? Int)
            XCTAssertTrue(e == 0 ? summary["main_thread_e_p50_ms"] is NSNull : summary["main_thread_e_p50_ms"] is NSNumber)
            XCTAssertTrue(p == 0 ? summary["main_thread_p_p50_ms"] is NSNull : summary["main_thread_p_p50_ms"] is NSNumber)
            XCTAssertNotNil(summary["main_thread_p90_ms"] as? NSNumber)
            // CPU time cannot exceed the wall time it was measured in; the interval to the next step includes `perform`.
            let performCPU = try XCTUnwrap((summary["perform_cpu_p50_ms"] as? NSNumber)?.doubleValue)
            let performMax = try XCTUnwrap((summary["main_thread_max_ms"] as? NSNumber)?.doubleValue)
            XCTAssertLessThanOrEqual(performCPU, performMax + 0.05, phase)
            let perNavigation = try XCTUnwrap((summary["main_thread_cpu_per_step_p50_ms"] as? NSNumber)?.doubleValue)
            XCTAssertGreaterThan(perNavigation, 0, phase)
            XCTAssertNotNil(summary["main_thread_cpu_per_step_p90_ms"] as? NSNumber)
            // The step's whole turn: at least `perform`'s CPU time, measured for every step.
            let turns = try XCTUnwrap(summary["step_turn_cpu_ms"] as? [NSNumber], phase)
            XCTAssertEqual(turns.count, steps, phase)
            let turn = try XCTUnwrap((summary["turn_cpu_p50_ms"] as? NSNumber)?.doubleValue, phase)
            XCTAssertGreaterThanOrEqual(turn + 0.01, performCPU, phase)
            XCTAssertTrue(e == 0 ? summary["turn_cpu_e_p50_ms"] is NSNull : summary["turn_cpu_e_p50_ms"] is NSNumber)
            // The gate is read only from a run whose steps mostly started on efficiency cores (10 at least).
            XCTAssertTrue(summary["gate_main_thread_ms"] is NSNull, "\(phase): 4 steps are too few to read the gate from")
        }
    }

    // MARK: --grid (#115)

    private var gridTest: GridSelfTest?

    /// The self-test of the grid with four frames a scroll; `refreshes` stands for its display link, which is given up after
    /// `patience`. (On slow cores a turn may take longer than a short one.)
    private func runGrid(_ photos: Int, steps: Int = 1, returns: Int = 1, patience: TimeInterval = 30, pagePatience: TimeInterval = 60,
                         uiState: ViewerUIState = .inMemory(), thumbnailMaker: ThumbnailLoader.Maker? = nil,
                         prepare: (ViewerWindowController, [URL]) throws -> Void = { _, _ in },
                         refreshes: @escaping (NSView, @escaping (CFTimeInterval, CFTimeInterval) -> Void) -> () -> Void,
                         line: UInt = #line) throws -> [String: Any] {
        let viewer = try makeViewer(uiState: uiState, thumbnailMaker: thumbnailMaker)
        let photosFolder = folder.appendingPathComponent("\(photos)", isDirectory: true)
        let urls = writeSequence(photos, in: photosFolder, width: 120, height: 80)
        let grid = GridSelfTest(viewer: viewer)
        (grid.frames, grid.returns, grid.rest, grid.patience, grid.pagePatience) = (4, returns, 0.05, patience, pagePatience)
        grid.refreshes = refreshes
        gridTest = grid
        try prepare(viewer, urls)
        let test = SelfTest(folder: photosFolder, viewer: viewer, grid: grid)
        test.stepCounts = (slow: steps, fast: steps)
        test.launchWait = 0.2
        var results: [String: Any]?
        test.onFinish = { results = $0 }
        test.start()
        XCTAssertTrue(spin(90) { results != nil }, "the self-test did not finish", line: line)
        viewer.grid?.window?.close()
        let json = try XCTUnwrap(results, line: line)
        XCTAssertEqual(json["timed_out"] as? Bool, false, line: line)
        XCTAssertNil(json["nav_3hz"], "the grid instead of the viewer's steps", line: line)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(json), line: line)
        return try XCTUnwrap(json["grid"] as? [String: Any], line: line)
    }

    /// Refreshes every 2 ms, `ticks` of them in a turn, whose frames show in `ahead` seconds.
    private func timer(ahead: CFTimeInterval, ticks: Int = 1) -> (NSView, @escaping (CFTimeInterval, CFTimeInterval) -> Void) -> () -> Void {
        { _, tick in
            let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
                for _ in 0..<ticks { tick(CACurrentMediaTime() + ahead, 60) }
            }
            RunLoop.main.add(timer, forMode: .common)
            return { timer.invalidate() }
        }
    }

    /// Has the main thread work for `ms`.
    private func work(ms: Double) {
        let end = CPUClusters.threadNanos() + UInt64(ms * 1e6)
        while CPUClusters.threadNanos() < end {}
    }

    /// `act` at the end of every turn of the main thread, before the self-test looks at the turn.
    private func atTheEndOfTurns(_ act: @escaping () -> Void) -> () -> Void {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in act() }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        return { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    private func numbers(_ dictionary: [String: Any]) -> [String: Double] {
        dictionary.compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }

    /// Each part does what it says, and its numbers tell what happened: the test makes frames that last a known time and come
    /// every fourth refresh, has a step stand still, and looks where the page and the windows are. The first of three ways back
    /// has its photo drawn before; the photos of the others cannot be read, and the test says that the last one is on screen.
    func testTheGridIsOpenedScrolledAndSteppedThrough() throws {
        var pages: [[CGFloat]] = [], length: CGFloat = 0, inView = 0, onEfficiency = 0, hasMoved = false
        var places: [GridSelfTest.Place: [(viewer: CGSize, grid: CGSize)]] = [:]
        var index = 0, wasInFront = false, returns = 0, sizes: [CGFloat] = []
        let remembered = ViewerUIState.inMemory()
        remembered.setGridCellSide(320)
        let end = atTheEndOfTurns { [unowned self] in
            guard let viewer, let test = gridTest, let grid = viewer.grid, let window = viewer.window, let gridWindow = grid.window else { return }
            if test.results["first_page_ms"] == nil { inView = grid.tiles.photosInView.count }
            let side = grid.tiles.layout.cell.height
            if sizes.last != side {
                sizes.append(side)
                if sizes.count > 1 { XCTAssertNotNil(test.results["back"], "the parts before are as they were without the sizes") }
            }
            let steps = test.results["steps"] as? [String: Any]
            let frames = (window.frame.size, gridWindow.frame.size)
            if viewer.pipeline.index != index, returns == 0, steps?["beside"] == nil {
                places[steps == nil ? .behind : .beside, default: []].append(frames)
                if steps == nil { usleep(4000) }
            }
            index = viewer.pipeline.index
            if wasInFront, !viewer.gridInFront {
                returns += 1
                usleep(30_000)
                if returns == 3, let file = viewer.pipeline.currentFile { test.presented(file, at: Trace.now() + 20_000_000) }
            }
            wasInFront = viewer.gridInFront
        }
        defer { end() }
        // (More than a page of any display has: 32 columns and 18 rows at 5120 x 2880 points.)
        let grid = try runGrid(700, steps: 2, returns: 3, uiState: remembered, prepare: { _, urls in
            for photo in [10, 13] { try Data("no picture".utf8).write(to: urls[photo]) }
        }, refreshes: { [unowned self] _, tick in
            guard let grid = viewer?.grid else { return {} }
            let clip = grid.scroll.contentView, start = CACurrentMediaTime() + 60
            length = grid.page.frame.height - clip.bounds.height
            pages.append([])
            var firings = 0
            let timer = Timer(timeInterval: 0.002, repeats: true) { [unowned self] _ in
                firings += 1
                work(ms: 2)
                guard firings % 2 == 0, pages[pages.count - 1].count <= 4 else { return }
                let isOnEfficiency = CPUClusters.isEfficiency(CPUClusters.current())
                tick(start + Double(firings / 2) * 4 * 0.008, 0.008)
                if CPUClusters.isEfficiency(CPUClusters.current()) != isOnEfficiency { hasMoved = true }
                pages[pages.count - 1].append(clip.bounds.minY)
                if pages[pages.count - 1].count <= 4, isOnEfficiency { onEfficiency += 1 }
                work(ms: 2)
                usleep(3000)
            }
            RunLoop.main.add(timer, forMode: .common)
            return { timer.invalidate() }
        })
        XCTAssertNil(grid["error"])
        for key in ["open_ms", "open_turn_ms", "first_page_ms"] { XCTAssertGreaterThan(numbers(grid)[key] ?? 0, 0, key) }
        XCTAssertGreaterThan(inView, 0)
        XCTAssertEqual(grid["first_page_photos"] as? Int, inView)
        XCTAssertGreaterThan(grid["surfaces_mb"] as? Int ?? 0, 0)

        let height = try XCTUnwrap((grid["view_pt"] as? [Int])?.last)
        let scrolls = try XCTUnwrap(grid["scroll"] as? [[String: Any]]), steps = [10, 80, 250, Int((Double(height) * 1.4).rounded())]
        XCTAssertEqual(scrolls.map { $0["pt"] as? Int }, steps)
        XCTAssertGreaterThan(length, 0, "every photo is in view")
        for (i, scroll) in scrolls.enumerated() {
            XCTAssertEqual(Array(pages[i].prefix(4)), (1...4).map { GridSelfTest.place(at: $0, step: CGFloat(steps[i]), length: length) },
                           "the page did not go as far")
            let told = numbers(scroll)
            XCTAssertEqual(told["frames"], 4)
            XCTAssertEqual(told["late"], 0)
            XCTAssertEqual(told["missed"], 9, "three refreshes between two frames")
            XCTAssertEqual(told["refresh_ms"], 8)
            XCTAssertNotNil(told["blank_pct"])
            XCTAssertGreaterThan(told["surfaces_mb"] ?? 0, 0)
            // Of a frame: 2 ms of work and 3 of sleep in its turn, and 2 ms of work in the next.
            for (key, ms) in [("main_ms_p50", 5.0), ("main_ms_p95", 5), ("main_ms_max", 5), ("turn_cpu_ms_p50", 2), ("cpu_ms_p50", 4), ("cpu_ms_p95", 4)] {
                XCTAssertGreaterThanOrEqual(told[key] ?? 0, ms - 0.01, key)
            }
        }
        if !hasMoved { XCTAssertEqual(scrolls.reduce(0) { $0 + (numbers($1)["e_start_frames"] ?? -1) }, Double(onEfficiency)) }

        let resized = try XCTUnwrap(grid["sizes"] as? [String: [[String: Any]]])
        XCTAssertEqual(resized.mapValues(\.count), ["larger": 2, "smaller": 2, "whole": 1])
        for (name, times) in resized {
            for time in times.map(numbers) {
                XCTAssertGreaterThan(time["main_cpu_ms"] ?? 0, 0, name)
                XCTAssertGreaterThanOrEqual(time["main_ms"] ?? 0, (time["main_cpu_ms"] ?? 0) - 0.01, name)
                XCTAssertNotNil(time["e_start"], name)
                XCTAssertGreaterThanOrEqual(time["sharp_ms"] ?? 0, time["main_ms"] ?? 0, name)
            }
        }
        XCTAssertEqual(Array(sizes.dropLast()), [160, 200, 160, 200, 160], "from the first size, though another was chosen last")
        XCTAssertLessThan(try XCTUnwrap(sizes.last), 160, "all of them, or as many as fit")
        XCTAssertEqual(viewer?.uiState.gridCellSide(), 0)
        XCTAssertEqual(remembered.gridCellSide(), 320, "nor is any remembered")

        let parts = try XCTUnwrap(grid["steps"] as? [String: [String: Any]])
        XCTAssertEqual(parts.keys.sorted(), ["beside", "covered"])
        for (name, summary) in parts {
            XCTAssertEqual(summary["steps"] as? Int, 2, name)
            XCTAssertEqual(summary["committed"] as? Int, 2, name)
            XCTAssertNotNil(summary["viewer_seen"] as? Bool, name)
        }
        XCTAssertGreaterThanOrEqual(parts["covered"]?["stood_still"] as? Int ?? 0, 2, "each step stood still for 4 ms")
        XCTAssertGreaterThanOrEqual(numbers(parts["covered"] ?? [:])["stood_still_max_ms"] ?? 0, 4)
        let free = try XCTUnwrap((viewer?.window?.screen ?? .main)?.visibleFrame)
        for place in [GridSelfTest.Place.behind, .beside] {
            let expected = GridSelfTest.frames(in: free, place), seen = places[place] ?? []
            XCTAssertEqual(seen.map(\.viewer), Array(repeating: expected.viewer.size, count: 2), "\(place)")
            XCTAssertEqual(seen.map(\.grid), Array(repeating: expected.grid.size, count: 2), "\(place)")
        }

        let back = numbers(try XCTUnwrap(grid["back"] as? [String: Any]))
        XCTAssertEqual(back["times"], 3)
        XCTAssertEqual(back["drawn_before"], 1)
        XCTAssertEqual(back["photo_never_shown"], 1, "a headless window is never presented")
        XCTAssertGreaterThanOrEqual(back["photo_ms_p50"] ?? 0, 50, "on screen 20 ms after a turn of 30")
        XCTAssertGreaterThanOrEqual(back["main_ms_p50"] ?? 0, 30, "the end of the turn is not in it")
        XCTAssertEqual(viewer?.pipeline.index, 13, "two steps twice, and three for each way back")
    }

    /// Every turn ends after the refresh its frame was for, also that of a frame whose turn has the next one too. The second
    /// scroll gets its first refresh when the look that waits for the first one's has been and gone: that ends no other scroll.
    /// (How the first ends does not matter here: slow cores may take longer than its patience.)
    func testATurnThatEndsAfterItsRefreshIsLate() throws {
        let refreshes = timer(ahead: -1, ticks: 2)
        var scrolls = 0
        let grid = try runGrid(12, refreshes: { [unowned self] view, tick in
            scrolls += 1
            gridTest?.patience = scrolls == 1 ? 0.3 : 30
            guard scrolls == 2 else { return refreshes(view, tick) }
            var stop: (() -> Void)?
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { stop = refreshes(view, tick) }
            return { stop?() }
        })
        let told = try XCTUnwrap(grid["scroll"] as? [[String: Any]])
        XCTAssertEqual(told.count, 4)
        XCTAssertEqual(told.dropFirst().map { $0["late"] as? Int }, [4, 4, 4])
    }

    /// No picture comes: the first page is given up, and all that is scrolled past is blank. They come before the third scroll.
    func testPhotosWithoutAPictureAreBlank() throws {
        let recorder = ThumbnailRecorder()
        recorder.hold()
        defer { recorder.release() }
        var scrolls = 0
        let grid = try runGrid(12, pagePatience: 0.3, thumbnailMaker: recorder.maker, refreshes: { [unowned self] view, tick in
            scrolls += 1
            if scrolls == 3 { recorder.release() }
            return timer(ahead: 60)(view) { [unowned self] in
                if scrolls < 3 || viewer?.grid?.tiles.picturesInView.missing == 0 { tick($0, $1) }
            }
        })
        XCTAssertTrue(grid["first_page_ms"] is NSNull)
        XCTAssertEqual(grid["first_page_photos"] as? Int, 12)
        let told = try XCTUnwrap(grid["scroll"] as? [[String: Any]])
        XCTAssertEqual(told.map { numbers($0)["blank_pct"] }, [100, 100, 0, 0])
    }

    /// No display link ever fires (the display sleeps), the grid does not open, or there is nothing to show: it ends by itself.
    func testTheGridsSelfTestEndsWithoutRefreshesAGridOrPhotos() throws {
        let grid = try runGrid(8, patience: 0.3, refreshes: { _, _ in {} })
        let scrolls = try XCTUnwrap(grid["scroll"] as? [[String: Any]])
        XCTAssertEqual(scrolls.map { $0["frames"] as? Int }, [0, 0, 0, 0])
        XCTAssertTrue(scrolls[0]["main_ms_p50"] is NSNull)
        XCTAssertNotNil(grid["back"])
        viewer?.window?.close()

        let closed = try runGrid(8, prepare: { viewer, _ in
            viewer.run([.grid])
            viewer.grid?.window?.close()
            viewer.grid?.window = nil
        }, refreshes: { _, _ in {} })
        XCTAssertEqual(closed["error"] as? String, "the grid did not open")
        viewer?.window?.close()

        let none = try runGrid(0, refreshes: { _, _ in {} })
        XCTAssertEqual(none["error"] as? String, "no photos")
    }

    func testWhereAScrollIsAndWhereTheWindowsAre() {
        let places = (0...7).map { GridSelfTest.place(at: $0, step: 40, length: 100) }
        XCTAssertEqual(places, [0, 40, 80, 80, 40, 0, 40, 80], "down to the end, up again, and so on")
        XCTAssertEqual(GridSelfTest.place(at: 3, step: 1512, length: 0), 0, "every photo is in view")

        let free = CGRect(x: 0, y: 40, width: 1728, height: 1000)
        let covered = GridSelfTest.frames(in: free, .behind), beside = GridSelfTest.frames(in: free, .beside)
        XCTAssertTrue(covered.grid.contains(covered.viewer))
        XCTAssertFalse(beside.grid.intersects(beside.viewer))
        XCTAssertEqual(beside.grid.union(beside.viewer), free)
    }

    func testWhatIsToldOfAScroll() {
        let frames = [
            GridSelfTest.Frame(turnMs: 1, turnCPUMs: 0.5, cpuMs: 2, photos: 50, blank: 10, refreshMs: 8.3),
            GridSelfTest.Frame(turnMs: 2, turnCPUMs: 0.5, cpuMs: 2, missed: 3, photos: 50, refreshMs: 8.3, isOnEfficiencyCore: true),
            GridSelfTest.Frame(turnMs: 3, turnCPUMs: 0.5, cpuMs: 2, photos: 50, refreshMs: 8.3),
            GridSelfTest.Frame(turnMs: 4, turnCPUMs: 0.5, isLate: true, photos: 50, refreshMs: 16.7),  // the last: no refresh ended it
        ]
        let told = numbers(GridSelfTest.summary(of: frames, step: 80, surfaceBytes: 45 << 20))
        let expected: [String: Double] = [
            "pt": 80, "frames": 4, "late": 1, "missed": 3, "main_ms_p50": 3, "main_ms_p95": 4, "main_ms_max": 4,
            "turn_cpu_ms_p50": 0.5, "cpu_ms_p50": 2, "cpu_ms_p95": 2, "blank_pct": 5, "surfaces_mb": 45,
            "refresh_ms": 8.3, "e_start_frames": 1,
        ]
        XCTAssertEqual(told, expected)
        XCTAssertEqual(GridSelfTest.summary(of: [], step: 80, surfaceBytes: 0)["blank_pct"] as? NSNumber, 0)
    }

    func testWhatIsToldOfTheWaysBack() {
        let ways = [
            GridSelfTest.Return(turnMs: 1, wasDrawn: true, seenMs: 5), GridSelfTest.Return(turnMs: 2, photoMs: 9, seenMs: 5, coveredMs: 7),
            GridSelfTest.Return(turnMs: 4, seenMs: 6),
        ]
        XCTAssertEqual(numbers(GridSelfTest.summary(of: ways)), [
            "times": 3, "main_ms_p50": 2, "main_ms_max": 4, "drawn_before": 1, "photo_ms_p50": 9, "photo_never_shown": 1,
            "told_seen_ms_p50": 5, "told_covered_ms_p50": 7,
        ])
        XCTAssertTrue(GridSelfTest.summary(of: [ways[0]])["photo_ms_p50"] is NSNull, "nothing was waited for")
    }
}
