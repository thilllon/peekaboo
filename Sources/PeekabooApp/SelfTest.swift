import AppKit
import Darwin
import IOKit
import PeekabooCore
import QuartzCore

/// Wall-clock reference points for launch latency.
enum LaunchClock {
    /// Wall time at the top of `main()`.
    static var mainWall: Double = 0

    static func wallNow() -> Double {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    /// Kernel start time of this process (`kinfo_proc.kp_proc.p_starttime`), wall clock.
    static func processStartWall() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let tv = info.kp_proc.p_un.__p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    /// `CACurrentMediaTime`-based timestamp → `Trace.now()` nanoseconds (same mach time base).
    static func traceNanos(fromMediaTime t: CFTimeInterval) -> UInt64 {
        let offset = Double(Trace.now()) / 1e9 - CACurrentMediaTime()
        return UInt64(max(t + offset, 0) * 1e9)
    }
}

/// Which logical CPUs are efficiency cores, for the self-test: macOS runs a mostly idle process's short bursts (a 3 Hz
/// navigation) on them at a low clock, where the same work takes about 3.7× as long as on a performance core (#147).
///
/// Read once from the device tree: every `IODeviceTree:/cpus/cpuN` node carries its `logical-cpu-id` (the number
/// `pthread_cpu_number_np` returns) and its `cluster-type`, "E" or "P" (M4 Pro: CPUs 0–3 are E, 4–13 P). The count is
/// checked against `hw.perflevel1.logicalcpu` (the efficiency level's CPUs); without the device tree, the efficiency CPUs
/// are taken to be numbered first, as on every Apple silicon chip so far.
enum CPUClusters {
    static let efficiency: (cpus: Set<Int>, source: String) = read()

    /// The logical CPU the calling thread runs on now (-1: unknown).
    static func current() -> Int {
        var cpu = 0
        return pthread_cpu_number_np(&cpu) == 0 ? cpu : -1
    }

    static func isEfficiency(_ cpu: Int) -> Bool { efficiency.cpus.contains(cpu) }

    /// The main thread's CPU time so far (ns): it does not advance while the thread waits.
    static func threadNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    private static func read() -> (cpus: Set<Int>, source: String) {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let levelCount = sysctlbyname("hw.perflevel1.logicalcpu", &count, &size, nil, 0) == 0 ? Int(count) : nil
        if let tree = deviceTree(), !tree.isEmpty {
            let agrees = levelCount.map { $0 == tree.count } ?? true
            return (tree, agrees ? "devicetree" : "devicetree (hw.perflevel1.logicalcpu \(levelCount ?? -1))")
        }
        if let levelCount, levelCount > 0 { return (Set(0..<levelCount), "hw.perflevel1.logicalcpu") }
        return ([], "unknown")
    }

    private static func deviceTree() -> Set<Int>? {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return nil }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var efficiency = Set<Int>()
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            let id = IORegistryEntryCreateCFProperty(entry, "logical-cpu-id" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            let type = IORegistryEntryCreateCFProperty(entry, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data
            if let id, type?.first == UInt8(ascii: "E") { efficiency.insert(id.intValue) }
        }
        return efficiency
    }
}

/// `--selftest <folder>`: opens the folder, measures launch → first frame on glass and
/// action → frame-presented latency for synthetic navigation, prints one JSON line, exits 0.
///
/// (a) process start (sysctl `p_starttime`) → first presented frame that shows an image
///     (`CAMetalDrawable` presented handler attached through the view's layer).
/// (b) 40 × `nav.next` at 3/s, then 20 × at 30/s (auto-repeat, like a held key), fewer when the folder ends first
///     (with `[general] wrap` the 3 Hz steps go on from its first image: the steps across the end are measured too).
///     For each step: latency from the `perform` call to the presentation of the first frame showing
///     the target; `stale` counts steps whose target had no pixels at the action (the previous
///     image stayed on screen), `never_shown` steps whose target never reached the glass.
///     Each step also records the CPU it started and ended on (efficiency or performance core,
///     `CPUClusters`), the main thread's CPU time in its whole turn (`perform` and what the turn
///     does after it, until the run loop waits) and from its start to the next step's: what the
///     navigation cost the main thread in every turn, not only inside `perform`. The gate (#147),
///     `gate_main_thread_ms`, is the `perform` median of the steps that started on an efficiency
///     core, read only when at least half of them did: a loaded Mac runs them on performance cores.
///
/// With `--grid`, (b) is the thumbnail grid instead (`GridSelfTest`), under `grid`.
final class SelfTest {
    private struct Step {
        let start: UInt64
        let target: ImageFile
        /// Target pixels were on screen in the frame rendered by the action itself.
        let immediate: Bool
        /// Main-thread time spent inside `perform(.next)` (key handling → frame committed).
        let mainThreadMs: Double
        /// The logical CPU before and after `perform`.
        let cpuStart: Int
        let cpuEnd: Int
        /// The main thread's CPU time at the step's start (ns), and its share inside `perform` (ms).
        let threadStart: UInt64
        let performCPUMs: Double
        /// The main thread's CPU time in the step's whole turn (ms): from its start until the run loop next waits, after
        /// the main-queue blocks the step queued, Core Animation's commit and AppKit's observers (`perform` is only part).
        var turnCPUMs: Double?
        var committed: UInt64?
        var presented: UInt64?
        var tier: Tier?
    }

    private let folder: URL
    private unowned let viewer: ViewerWindowController
    private let grid: GridSelfTest?
    private var firstCommitWall: Double?
    private var firstPresent: (wall: Double, tier: Tier?)?
    private var droppedFrames = 0
    private var redraws = 0
    private var presentedFrames = 0
    private var phase = "launch"
    private var steps: [Step] = []
    private var results: [String: Any] = [:]
    /// Ends each step's turn (`Step.turnCPUMs`): the last observer before the main run loop waits.
    private var turnObserver: CFRunLoopObserver?
    /// Steps of the 3 Hz and the 30 Hz phase (tests run fewer).
    var stepCounts = (slow: 40, fast: 20)
    /// How long to wait for the first frame on glass before navigating anyway (tests: none is ever presented).
    var launchWait: TimeInterval = 5
    /// Called with the results instead of printing them and exiting (tests).
    var onFinish: (([String: Any]) -> Void)?

    init(folder: URL, viewer: ViewerWindowController, grid: GridSelfTest? = nil) {
        self.folder = folder
        self.viewer = viewer
        self.grid = grid
    }

    func start() {
        viewer.tracksFrames = true
        viewer.onFrameCommitted = { [weak self] record in self?.committed(record) }
        viewer.onFramePresented = { [weak self] record, time in self?.presented(record, time) }
        viewer.open([folder])
        // Wait for the first image on glass (or give up after 5 s), then for the listing.
        DispatchQueue.main.asyncAfter(deadline: .now() + launchWait) { [weak self] in
            guard let self, self.phase == "launch" else { return }
            self.phase = "wait-listing"
            self.waitForListing()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (grid == nil ? 60 : 100)) { [weak self] in self?.finish(timedOut: true) }
    }

    private func committed(_ record: FrameRecord) {
        if firstCommitWall == nil, record.file != nil { firstCommitWall = LaunchClock.wallNow() }
        guard let file = record.file, let i = steps.indices.last else { return }
        // Only the last step can wait for its first frame: every step moves to another file.
        if steps[i].committed == nil, steps[i].target == file, record.committed >= steps[i].start {
            steps[i].committed = record.committed
        }
    }

    private func presented(_ record: FrameRecord, _ time: CFTimeInterval) {
        guard time > 0 else {
            droppedFrames += 1
            // The first image frame was dropped: draw it again (a few times at most) so (a)
            // measures a frame on glass. Nothing is ever presented while the display sleeps.
            if firstPresent == nil, record.file != nil, redraws < 3 {
                redraws += 1
                viewer.redraw()
            }
            return
        }
        presentedFrames += 1
        guard let file = record.file else { return }
        if firstPresent == nil {
            let wall = LaunchClock.wallNow() - (CACurrentMediaTime() - time)
            firstPresent = (wall, record.tier)
            if phase == "launch" {
                phase = "wait-listing"
                waitForListing()
            }
        }
        let at = LaunchClock.traceNanos(fromMediaTime: time)
        // Each step's target is another file: the latest step showing `file` is the only one it can be.
        if let i = steps.lastIndex(where: { $0.target == file }), steps[i].presented == nil, record.committed >= steps[i].start {
            steps[i].presented = at
            steps[i].tier = record.tier
        }
        grid?.presented(file, at: at)
    }

    private func waitForListing() {
        if grid == nil ? viewer.pipeline.files.count > 1 : !viewer.listingPending {
            // Let the prefetcher react to the open, as a user would take a moment before the first key.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.runNavigation() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.waitForListing() }
        }
    }

    private func runNavigation() {
        recordLaunch()
        // After every other observer of the turn (Core Animation's commit is at 2,000,000), before the run loop waits.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Int.max) {
            [weak self] _, _ in
            guard let self else { return }
            if let i = self.steps.indices.last, self.steps[i].turnCPUMs == nil {
                self.steps[i].turnCPUMs = Double(CPUClusters.threadNanos() &- self.steps[i].threadStart) / 1e6
            }
            self.grid?.turnEnded()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        turnObserver = observer
        if let grid { return run(grid) }
        phase = "nav_3hz"
        run(count: stepCounts.slow, interval: 1.0 / 3, isRepeat: false) { [weak self] in
            guard let self else { return }
            self.results["nav_3hz"] = self.summarize()
            self.steps.removeAll()
            self.phase = "nav_30hz"
            self.run(count: self.stepCounts.fast, interval: 1.0 / 30, isRepeat: true) { [weak self] in
                guard let self else { return }
                self.results["nav_30hz"] = self.summarize()
                self.finish(timedOut: false)
            }
        }
    }

    private func run(_ grid: GridSelfTest) {
        phase = "grid"
        grid.takeSteps = { [weak self] step, done in
            guard let self else { return }
            self.steps.removeAll()
            self.run(count: self.stepCounts.slow, interval: 1.0 / 3, isRepeat: false, step: step) { [weak self] in
                self.map { done($0.summarize()) }
            }
        }
        grid.run { [weak self] in self?.finish(timedOut: false) }
    }

    /// `step`: how the photo after the one on screen is gone to (nil: by its action).
    private func run(count: Int, interval: Double, isRepeat: Bool, step: (() -> Void)? = nil, then: @escaping () -> Void) {
        var done = 0
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            // With `[general] wrap` (#118) the 3 Hz steps go on across the end (a repeated key stops there).
            let repeats = isRepeat && done > 0
            let pipeline = self.viewer.pipeline
            guard done < count, pipeline.index + 1 < pipeline.files.count || (!repeats && pipeline.neighbour(1) != nil)
            else {
                timer.invalidate()
                // Give the last targets time to land.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { then() }
                return
            }
            let cpuStart = CPUClusters.current()
            let threadStart = CPUClusters.threadNanos()
            let start = Trace.now()
            if let step { step() } else { self.viewer.perform(.next, isRepeat: repeats) }
            let mainThread = Trace.ms(since: start)
            let cpuEnd = CPUClusters.current()
            let performCPU = Double(CPUClusters.threadNanos() &- threadStart) / 1e6
            guard let target = self.viewer.pipeline.currentFile else { return }
            self.steps.append(Step(start: start, target: target, immediate: self.viewer.displayedFile == target,
                                   mainThreadMs: mainThread, cpuStart: cpuStart, cpuEnd: cpuEnd, threadStart: threadStart,
                                   performCPUMs: performCPU))
            // A frame committed inside perform() was reported before the step existed.
            if let last = self.viewer.lastCommittedFrame, last.file == target, last.committed >= start {
                self.steps[self.steps.count - 1].committed = last.committed
            }
            done += 1
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func recordLaunch() {
        let start = LaunchClock.processStartWall()
        func ms(_ wall: Double?) -> Any { wall.map { SelfTest.number(($0 - start) * 1000, digits: 1) } ?? NSNull() }
        results["launch_to_main_ms"] = ms(LaunchClock.mainWall)
        results["launch_to_first_commit_ms"] = ms(firstCommitWall)
        results["launch_to_first_frame_ms"] = ms(firstPresent?.wall)
        results["first_frame_tier"] = firstPresent?.tier.map { "\($0)" } ?? NSNull()
    }

    private func summarize() -> [String: Any] {
        let percentile = SelfTest.percentile
        let latencies = steps.compactMap { s in s.presented.map { Double($0 &- s.start) / 1e6 } }
        let commits = steps.compactMap { s in s.committed.map { Double($0 &- s.start) / 1e6 } }
        let immediate = steps.filter(\.immediate)
        let immediateLatencies = immediate.compactMap { s in s.presented.map { Double($0 &- s.start) / 1e6 } }
        var tiers: [String: Int] = [:]
        for step in steps { if let tier = step.tier { tiers["\(tier)", default: 0] += 1 } }
        // Where each step ran: started on an efficiency or a performance core, and the steps that moved between them.
        let onEfficiency = steps.filter { CPUClusters.isEfficiency($0.cpuStart) }
        let onPerformance = steps.filter { $0.cpuStart >= 0 && !CPUClusters.isEfficiency($0.cpuStart) }
        let migrated = steps.filter { CPUClusters.isEfficiency($0.cpuStart) != CPUClusters.isEfficiency($0.cpuEnd) }
        // The main thread's CPU time from one step's start to the next one's: the navigation's every turn (the frame,
        // the HUD, later decode landings, pyramid levels, the title...), not only `perform`.
        let perStep = zip(steps, steps.dropFirst()).map { Double($1.threadStart &- $0.threadStart) / 1e6 }
        // The gate (#147) is read from the steps that started on an efficiency core, where an idle Mac runs a 3 Hz step:
        // load on the Mac moves steps to performance cores, which would read faster. Without at least half the steps
        // there (and 10), the run says nothing about the gate.
        let gate = onEfficiency.count >= max(10, (steps.count + 1) / 2)
            ? percentile(onEfficiency.map(\.mainThreadMs), 0.5) : NSNull()
        return [
            "steps": steps.count,
            "committed": commits.count,
            "presented": latencies.count,
            "stale": steps.count - immediate.count,
            "never_shown": steps.filter { $0.presented == nil }.count,
            "p50_ms": percentile(latencies, 0.5),
            "p95_ms": percentile(latencies, 0.95),
            "max_ms": latencies.max().map { SelfTest.number($0) } ?? NSNull(),
            "main_thread_p50_ms": percentile(steps.map(\.mainThreadMs), 0.5),
            "main_thread_max_ms": steps.map(\.mainThreadMs).max().map { SelfTest.number($0, digits: 3) } ?? NSNull(),
            "hit_p50_ms": percentile(immediateLatencies, 0.5),
            "commit_p50_ms": percentile(commits, 0.5),
            "first_tier": tiers,
            "main_thread_p90_ms": percentile(steps.map(\.mainThreadMs), 0.9),
            "e_start_steps": onEfficiency.count,
            "p_start_steps": onPerformance.count,
            "migrated_steps": migrated.count,
            "main_thread_e_p50_ms": percentile(onEfficiency.map(\.mainThreadMs), 0.5),
            "main_thread_p_p50_ms": percentile(onPerformance.map(\.mainThreadMs), 0.5),
            "perform_cpu_p50_ms": percentile(steps.map(\.performCPUMs), 0.5),
            "main_thread_cpu_per_step_p50_ms": percentile(perStep, 0.5),
            "main_thread_cpu_per_step_p90_ms": percentile(perStep, 0.9),
            "gate_main_thread_ms": gate,
            "turn_cpu_p50_ms": percentile(steps.compactMap(\.turnCPUMs), 0.5),
            "turn_cpu_e_p50_ms": percentile(onEfficiency.compactMap(\.turnCPUMs), 0.5),
            // Per step, for pooling runs: the CPUs, `perform` (ms), the step's turn's CPU time (ms) and the main thread's
            // CPU time to the next step (ms).
            "step_cpu_start": steps.map(\.cpuStart),
            "step_cpu_end": steps.map(\.cpuEnd),
            "step_main_thread_ms": steps.map { SelfTest.number($0.mainThreadMs, digits: 3) },
            "step_turn_cpu_ms": steps.map { $0.turnCPUMs.map { SelfTest.number($0, digits: 3) } ?? NSNull() },
            "step_cpu_to_next_ms": perStep.map { SelfTest.number($0, digits: 3) },
        ]
    }

    static func percentile(_ values: [Double], _ p: Double) -> Any {
        guard !values.isEmpty else { return NSNull() }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count - 1)).rounded())
        return SelfTest.number(sorted[rank])
    }

    /// Fixed-precision JSON number (JSONSerialization prints Doubles with binary noise).
    static func number(_ value: Double, digits: Int = 2) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.\(digits)f", value))
    }

    /// The process's physical footprint (Activity Monitor's "Memory") and its peak so far, MB.
    private static func footprintMB() -> (now: Double, peak: Double)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    private func finish(timedOut: Bool) {
        guard phase != "done" else { return }
        if firstCommitWall != nil, results["launch_to_main_ms"] == nil { recordLaunch() }
        phase = "done"
        if let turnObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), turnObserver, .commonModes) }
        turnObserver = nil
        grid?.stop()
        if let grid { results["grid"] = grid.results }
        let stats = viewer.pipeline.stats
        results["selftest"] = "peekaboo"
        results["timed_out"] = timedOut
        results["files"] = viewer.pipeline.files.count
        results["frames_presented"] = presentedFrames
        results["frames_dropped"] = droppedFrames
        // Presentation needs an awake, unlocked display with the window on screen.
        results["display_awake"] = CGDisplayIsAsleep(CGMainDisplayID()) == 0
        results["window_visible"] = viewer.window?.occlusionState.contains(.visible) ?? false
        results["pipeline"] = ["hits": stats.hits, "misses": stats.misses, "decodes": stats.decodes,
                               "cached_mb": stats.cachedBytes >> 20]
        results["cpu_efficiency_cores"] = CPUClusters.efficiency.cpus.sorted()
        results["cpu_topology"] = CPUClusters.efficiency.source
        if let footprint = Self.footprintMB() {
            results["memory_footprint_mb"] = Self.number(footprint.now, digits: 0)
            results["memory_footprint_peak_mb"] = Self.number(footprint.peak, digits: 0)
        }
        if let onFinish { return onFinish(results) }
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) {
            print(line)
        }
        fflush(stdout)
        exit(0)
    }
}
