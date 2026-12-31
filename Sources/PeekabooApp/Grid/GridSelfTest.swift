import AppKit
import PeekabooCore
import QuartzCore

/// `--selftest <folder> --grid` (#115): the thumbnail grid on a real screen. It opens after the listing, is scrolled at every
/// refresh of its screen, photos are gone through from it with the viewer covered by it and beside it, the viewer is brought
/// forward from behind it, and its cells get other sizes: last, so that the parts before are as they were in earlier versions.
///
/// The app sees its own part alone: when its main thread was done with a frame, not whether the window server showed it in time
/// (Instruments' Animation Hitches do), nor what a photo that was uncovered looked like for a refresh (a camera does). A page
/// is scrolled here as the scroller does it, by its place: what a trackpad's events cost on top is not in it.
///
/// Main thread only. The display link is the one thing tests cannot reach (`refreshes`).
final class GridSelfTest {
    /// A frame of a scroll: the turn of the main thread that a refresh began.
    struct Frame {
        /// Until the main thread waits again, Core Animation's commit included: how long, and how much of it it worked.
        var turnMs = 0.0, turnCPUMs = 0.0
        /// The turn ended after the refresh its frame was for.
        var isLate = false
        /// What the main thread worked until the next frame, turns that take in pictures and painted rows included.
        var cpuMs: Double?
        /// Refreshes since the frame before that nothing was drawn for: the main thread had no time to hear of them.
        var missed = 0
        /// The photos in view, and those of them without a picture yet.
        var photos = 0, blank = 0
        /// From one refresh to the next, and whether the frame began on an efficiency core: what a frame's times are compared by.
        var refreshMs = 0.0, isOnEfficiencyCore = false
    }

    /// Frames of each scroll, and how far each goes (points; the last one: screens). Tests take fewer.
    var frames = 240
    static let scrolls: [CGFloat] = [10, 80, 250], screens: CGFloat = 1.4
    /// How often the viewer is brought forward.
    var returns = 5
    /// How long everything rests before each part: the pictures land, and the surfaces of the rows gone by are let go.
    var rest: TimeInterval = 1.2
    /// How long nothing may happen before a part is given up (no display link fires while the display sleeps), and how long the
    /// photos of the first page may take to get their pictures.
    var patience: TimeInterval = 2, pagePatience: TimeInterval = 5
    /// Goes 40 photos on, 3 a second, and tells what the self-test tells of steps.
    var takeSteps: (_ step: @escaping () -> Void, _ done: @escaping ([String: Any]) -> Void) -> Void = { _, done in done([:]) }
    /// Has `tick` called at every refresh of the view's screen, until what it answers is called.
    var refreshes: (NSView, _ tick: @escaping (_ target: CFTimeInterval, _ period: CFTimeInterval) -> Void) -> () -> Void
        = ScreenRefreshes.start

    private(set) var results: [String: Any] = [:]
    private unowned let viewer: ViewerWindowController
    private var grid: GridWindowController? { viewer.grid }
    private var then: () -> Void = {}
    /// When the turn began, and what the main thread had worked by then.
    private var turn = (began: UInt64(0), cpu: UInt64(0))
    private var turnObserver: CFRunLoopObserver?
    private var occlusionObservers: [NSObjectProtocol] = []

    init(viewer: ViewerWindowController) { self.viewer = viewer }

    /// Everything, one part after the other; `then` when it is over, or cannot go on (`results["error"]`).
    func run(then: @escaping () -> Void) {
        self.then = then
        guard !viewer.pipeline.files.isEmpty else { return end("no photos") }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, Int.min) {
            [weak self] _, _ in self?.turn = (Trace.now(), CPUClusters.threadNanos())
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        turnObserver = observer
        viewer.window?.setFrameAutosaveName("")  // where the windows are put is not remembered
        // The cells have their first size, whichever was chosen last, and that one stays the one remembered.
        viewer.uiState.gridCellSide = { 0 }
        viewer.uiState.setGridCellSide = { _ in }
        place(.behind)
        after(rest) { $0.open() }
    }

    /// Ends it, wherever it is.
    func stop() {
        stopRefreshes?()
        stopRefreshes = nil
        turnObserver.map { CFRunLoopRemoveObserver(CFRunLoopGetMain(), $0, .commonModes) }
        turnObserver = nil
        occlusionObservers.forEach(NotificationCenter.default.removeObserver)
        occlusionObservers = []
        then = {}
    }

    private func end(_ error: String? = nil) {
        if let error { results["error"] = error }
        let then = then
        stop()
        then()
    }

    private func after(_ seconds: TimeInterval, _ go: @escaping (GridSelfTest) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self, self.turnObserver != nil { go(self) }
        }
    }

    /// The main thread is about to wait: every other observer of the turn has run (`SelfTest`).
    func turnEnded() {
        let ms = Trace.ms(since: turn.began), cpuMs = Double(CPUClusters.threadNanos() &- turn.cpu) / 1e6
        stood.count(ms - cpuMs)
        if let started = opening {
            if results["open_turn_ms"] == nil { results["open_turn_ms"] = SelfTest.number(Trace.ms(since: started)) }
            if let page = grid?.tiles.picturesInView, page.photos > 0, page.missing == 0 { pageIsWhole(after: Trace.ms(since: started)) }
        }
        if let grid, let size = resizing {
            if size.turn == nil { resizing?.turn = (Trace.ms(since: size.began), Double(CPUClusters.threadNanos() &- size.cpu) / 1e6) }
            if grid.tiles.loader.pendingCount == 0 { resized(sharpAfter: Trace.ms(since: size.began)) }
        }
        if let started = returning {
            returning = nil
            ways[ways.count - 1].turnMs = Trace.ms(since: started)
        }
        frameEnded()
    }

    /// How often and how long the main thread stood still within a turn, by 2 ms and more: it waited for something, or other
    /// work had its core.
    struct Stood {
        var times = 0, longestMs = 0.0
        mutating func count(_ ms: Double) {
            if ms >= 2 { times += 1 }
            longestMs = max(longestMs, ms)
        }
    }
    private var stood = Stood()

    // MARK: Windows

    /// Where the viewer is: behind the grid, 60 points smaller on every side, or beside it.
    enum Place { case behind, beside }

    /// The windows on a screen whose free part is `free`.
    static func frames(in free: CGRect, _ place: Place) -> (viewer: CGRect, grid: CGRect) {
        switch place {
        case .behind: return (free.insetBy(dx: 60, dy: 60), free)
        case .beside:
            let sides = free.divided(atDistance: (free.width / 2).rounded(.down), from: .minXEdge)
            return (sides.slice, sides.remainder)
        }
    }

    private func place(_ place: Place) {
        guard let free = (viewer.window?.screen ?? .main)?.visibleFrame else { return }
        let frames = Self.frames(in: free, place)
        for (window, var frame) in [(viewer.window, frames.viewer), (grid?.window, frames.grid)] {
            if viewer.presentation == .headless { frame.origin = NSWindow.offScreenOrigin(for: frame.size) }
            window?.setFrame(frame, display: false)
        }
    }

    private func isSeen(_ window: NSWindow?) -> Bool { window?.occlusionState.contains(.visible) ?? false }

    // MARK: Opening

    private var opening: UInt64?

    private func open() {
        let started = Trace.now()
        opening = started
        viewer.run([.grid])
        results["open_ms"] = SelfTest.number(Trace.ms(since: started))
        guard let grid, let window = grid.window, window.isVisible else { return end("the grid did not open") }
        window.setFrameAutosaveName("")
        after(pagePatience) { if $0.opening != nil { $0.pageIsWhole(after: nil) } }
    }

    /// Every photo in view has its picture (nil: not in `pagePatience`).
    private func pageIsWhole(after ms: Double?) {
        opening = nil
        results["first_page_ms"] = ms.map { SelfTest.number($0) } ?? NSNull()
        results["first_page_photos"] = grid?.tiles.picturesInView.photos ?? 0
        place(.behind)
        after(rest) {
            guard let grid = $0.grid else { return }
            let view = grid.scroll.contentView.bounds.size
            $0.results["view_pt"] = [Int(view.width), Int(view.height)]
            $0.results["scale"] = Int(grid.window?.backingScaleFactor ?? 0)
            $0.results["surfaces_mb"] = grid.tiles.surfaceBytes >> 20
            $0.scroll(Self.scrolls + [(view.height * Self.screens).rounded()])
        }
    }

    // MARK: Scrolling

    private var scrolled: [Frame] = [], step: CGFloat = 0, surfaceBytes = 0
    /// Of the frame under way: when it began, what the main thread had worked by then, and the refresh it is for.
    private var frame: (began: UInt64, cpu: UInt64, target: CFTimeInterval)?
    private var stopRefreshes: (() -> Void)?
    /// How far each of the scrolls still to come goes in a frame.
    private var scrollsLeft: [CGFloat] = []

    /// Where the page is at frame `frame` of a scroll by `step` points each: down to its end (`length`), up again, and so on.
    static func place(at frame: Int, step: CGFloat, length: CGFloat) -> CGFloat {
        guard length > 0 else { return 0 }
        let way = (CGFloat(frame) * step).truncatingRemainder(dividingBy: 2 * length)
        return way <= length ? way : 2 * length - way
    }

    private func scroll(_ steps: [CGFloat]) {
        guard let step = steps.first, let grid else { return self.steps(.behind) }
        scrollsLeft = Array(steps.dropFirst())
        (scrolled, surfaceBytes, frame) = ([], 0, nil)
        self.step = step
        scroll(grid, to: 0)
        after(rest) {
            $0.stopRefreshes = $0.refreshes(grid.page) { [weak test = $0] in test?.refresh(target: $0, period: $1) }
            $0.watch(after: 0, scrollsLeft: steps.count - 1)
        }
    }

    private func scroll(_ grid: GridWindowController, to y: CGFloat) {
        grid.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        grid.scroll.reflectScrolledClipView(grid.scroll.contentView)
    }

    /// No refresh for a while: the display sleeps, or the window cannot be seen. (`left` tells this scroll from the next.)
    private func watch(after count: Int, scrollsLeft left: Int) {
        after(patience) {
            guard $0.stopRefreshes != nil, $0.scrollsLeft.count == left else { return }
            if $0.scrolled.count == count { $0.scrollEnded() } else { $0.watch(after: $0.scrolled.count, scrollsLeft: left) }
        }
    }

    /// A refresh of the screen, whose frame shows at `target`.
    private func refresh(target: CFTimeInterval, period: CFTimeInterval) {
        guard let grid, stopRefreshes != nil else { return }
        frameEnded()  // (the main thread did not wait since the frame before)
        let cpu = CPUClusters.threadNanos()
        var missed = 0
        if let last = frame {
            scrolled[scrolled.count - 1].cpuMs = Double(cpu &- last.cpu) / 1e6
            missed = max(0, Int(((target - last.target) / max(period, 0.001)).rounded()) - 1)
        }
        guard scrolled.count < frames else { return scrollEnded() }
        frame = (Trace.now(), cpu, target)
        scrolled.append(Frame(missed: missed, refreshMs: period * 1000,
                              isOnEfficiencyCore: CPUClusters.isEfficiency(CPUClusters.current())))
        let length = grid.page.frame.height - grid.scroll.contentView.bounds.height
        scroll(grid, to: Self.place(at: scrolled.count, step: step, length: length))
    }

    private func frameEnded() {
        guard let frame, let i = scrolled.indices.last, scrolled[i].photos == 0, let grid else { return }
        scrolled[i].turnMs = Trace.ms(since: frame.began)
        scrolled[i].turnCPUMs = Double(CPUClusters.threadNanos() &- frame.cpu) / 1e6
        scrolled[i].isLate = CACurrentMediaTime() > frame.target
        let page = grid.tiles.picturesInView
        (scrolled[i].photos, scrolled[i].blank) = (max(page.photos, 1), page.missing)
        surfaceBytes = max(surfaceBytes, grid.tiles.surfaceBytes)
    }

    private func scrollEnded() {
        stopRefreshes?()
        stopRefreshes = nil
        frame = nil
        results["scroll"] = (results["scroll"] as? [[String: Any]] ?? [])
            + [Self.summary(of: scrolled, step: step, surfaceBytes: surfaceBytes)]
        scroll(scrollsLeft)
    }

    static func summary(of frames: [Frame], step: CGFloat, surfaceBytes: Int) -> [String: Any] {
        let turns = frames.map(\.turnMs), photos = frames.reduce(0) { $0 + $1.photos }
        return [
            "pt": Int(step), "frames": frames.count, "late": frames.count(where: \.isLate),
            "missed": frames.reduce(0) { $0 + $1.missed },
            "main_ms_p50": SelfTest.percentile(turns, 0.5), "main_ms_p95": SelfTest.percentile(turns, 0.95),
            "main_ms_max": SelfTest.percentile(turns, 1),
            "turn_cpu_ms_p50": SelfTest.percentile(frames.map(\.turnCPUMs), 0.5),
            "cpu_ms_p50": SelfTest.percentile(frames.compactMap(\.cpuMs), 0.5),
            "cpu_ms_p95": SelfTest.percentile(frames.compactMap(\.cpuMs), 0.95),
            "blank_pct": SelfTest.number(photos == 0 ? 0 : 100 * Double(frames.reduce(0) { $0 + $1.blank }) / Double(photos), digits: 1),
            "surfaces_mb": surfaceBytes >> 20,
            "refresh_ms": SelfTest.percentile(frames.map(\.refreshMs), 0.5), "e_start_frames": frames.count(where: \.isOnEfficiencyCore),
        ]
    }

    // MARK: Sizes

    /// From 160 points to 200 and back, twice; then every photo of the folder in view, as far as they fit.
    private var sizesLeft: [(name: String, action: Action)]
        = [("larger", .zoomIn), ("smaller", .zoomOut), ("larger", .zoomIn), ("smaller", .zoomOut), ("whole", .zoomFit)]
    /// The size the cells just got: when, on which core, and how long until the main thread waited again (`turn`), and how much of
    /// that it worked.
    private var resizing: (began: UInt64, cpu: UInt64, isOnEfficiencyCore: Bool, turn: (ms: Double, cpuMs: Double)?)?

    private func resize() {
        guard let size = sizesLeft.first else { return end() }
        after(rest) {
            let count = $0.sizesLeft.count
            $0.resizing = (Trace.now(), CPUClusters.threadNanos(), CPUClusters.isEfficiency(CPUClusters.current()), nil)
            $0.viewer.run([size.action])
            $0.after($0.pagePatience) { if $0.resizing != nil, $0.sizesLeft.count == count { $0.resized(sharpAfter: nil) } }
        }
    }

    /// Every picture wanted for the size is there (nil: not in `pagePatience`).
    private func resized(sharpAfter ms: Double?) {
        guard let size = resizing else { return }
        let name = sizesLeft.removeFirst().name
        resizing = nil
        var sizes = results["sizes"] as? [String: [[String: Any]]] ?? [:]
        sizes[name, default: []].append([
            "main_ms": SelfTest.number(size.turn?.ms ?? 0), "main_cpu_ms": SelfTest.number(size.turn?.cpuMs ?? 0),
            "e_start": size.isOnEfficiencyCore, "sharp_ms": ms.map { SelfTest.number($0) } ?? NSNull(),
        ])
        results["sizes"] = sizes
        resize()
    }

    // MARK: Steps

    private func steps(_ place: Place) {
        self.place(place)
        after(rest) {
            $0.stood = Stood()
            $0.takeSteps({ [viewer = $0.viewer] in viewer.run([.next]) }, { [weak test = $0] in
                test?.stepsEnded($0, place)
            })
        }
    }

    private func stepsEnded(_ summary: [String: Any], _ place: Place) {
        guard turnObserver != nil else { return }
        var steps = results["steps"] as? [String: Any] ?? [:]
        steps[place == .behind ? "covered" : "beside"] = summary.merging([
            "viewer_seen": isSeen(viewer.window), "stood_still": stood.times, "stood_still_max_ms": SelfTest.number(stood.longestMs),
        ]) { $1 }
        results["steps"] = steps
        if place == .behind { return self.steps(.beside) }
        self.place(.behind)
        after(rest) { $0.goBack() }
    }

    // MARK: The way back

    /// The viewer comes forward from behind the grid.
    struct Return {
        /// Until the main thread waits again, Core Animation's commit included.
        var turnMs = 0.0
        /// The photo gone to last was drawn before, behind the grid: no frame of it need follow. Else, until one was on screen.
        var wasDrawn = false, photoMs: Double?
        /// How long after the windows were ordered the app was told that the viewer is seen, or covered.
        var seenMs: Double?, coveredMs: Double?
    }
    private var ways: [Return] = [], ordered: UInt64?
    /// The viewer was brought forward in this turn, then.
    private var returning: UInt64?
    /// A frame of a photo reached the screen (`SelfTest`).
    private var newest: (file: ImageFile, shown: UInt64?)?

    func presented(_ file: ImageFile, at time: UInt64) {
        if newest?.file == file, newest?.shown == nil { newest?.shown = time }
    }

    private func goBack() {
        occlusionObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: viewer.window, queue: nil) { [weak self] _ in
                guard let self, let ordered = self.ordered, let i = self.ways.indices.last else { return }
                let ms = Trace.ms(since: ordered)
                if !self.isSeen(self.viewer.window) { self.ways[i].coveredMs = ms } else if self.ways[i].seenMs == nil { self.ways[i].seenMs = ms }
            })
        goBack(returns)
    }

    private func goBack(_ left: Int) {
        guard left > 0, let grid else { return backEnded() }
        // Three photos on, the last of them a moment before the viewer comes forward, as a double click does it.
        for i in 0..<3 {
            after(0.1 * Double(i)) {
                $0.viewer.run([.next])
                $0.newest = $0.viewer.pipeline.currentFile.map { ($0, nil) }
            }
        }
        after(0.35) {
            let started = Trace.now(), drawn = $0.viewer.lastCommittedFrame?.file, wasDrawn = drawn != nil && drawn == $0.newest?.file
            $0.ways.append(Return(wasDrawn: wasDrawn))
            $0.ordered = started
            $0.returning = started
            $0.viewer.run([.grid])
            $0.after(0.4) {
                if !wasDrawn { $0.ways[$0.ways.count - 1].photoMs = $0.newest?.shown.map { (Double($0) - Double(started)) / 1e6 } }
                $0.ordered = Trace.now()
                grid.window?.isVisible == true ? $0.viewer.run([.grid]) : ()
                $0.after(0.4) { $0.goBack(left - 1) }
            }
        }
    }

    private func backEnded() {
        results["back"] = Self.summary(of: ways)
        resize()
    }

    static func summary(of ways: [Return]) -> [String: Any] {
        func median(_ value: (Return) -> Double?) -> Any { SelfTest.percentile(ways.compactMap(value), 0.5) }
        return [
            "times": ways.count, "main_ms_p50": median { $0.turnMs }, "main_ms_max": SelfTest.percentile(ways.map(\.turnMs), 1),
            "drawn_before": ways.count(where: \.wasDrawn), "photo_ms_p50": median { $0.photoMs },
            "photo_never_shown": ways.count { !$0.wasDrawn && $0.photoMs == nil },
            "told_seen_ms_p50": median { $0.seenMs }, "told_covered_ms_p50": median { $0.coveredMs },
        ]
    }
}

/// The refreshes of the screen a view is on.
private final class ScreenRefreshes: NSObject {
    private let tick: (CFTimeInterval, CFTimeInterval) -> Void

    private init(_ tick: @escaping (CFTimeInterval, CFTimeInterval) -> Void) { self.tick = tick }

    static func start(_ view: NSView, _ tick: @escaping (CFTimeInterval, CFTimeInterval) -> Void) -> () -> Void {
        let link = view.displayLink(target: ScreenRefreshes(tick), selector: #selector(refreshed(_:)))
        link.follow(view.window?.screen)
        link.add(to: .main, forMode: .common)
        return { link.invalidate() }
    }

    @objc private func refreshed(_ link: CADisplayLink) { tick(link.targetTimestamp, link.targetTimestamp - link.timestamp) }
}
