import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// How long a thread is blocked while it works (waiting on a lock, a semaphore, a reply, a timer, a drawable), as
/// opposed to running or waiting to run: a thread of its own reads the thread's scheduling state
/// (`thread_basic_info.run_state`) every 40 µs or so meanwhile, at a few percent of a core (a small runner keeps its
/// cores for the work measured). To the scheduler, a thread that a busy machine keeps waiting to run is running: a load
/// is not counted, as CPU time does not count it. Only a span between two readings that both saw the thread waiting
/// counts, less the CPU time the thread took in it (exact there: a thread's times are brought up to date when it stops
/// running, and it had stopped at both readings), and only between the first and the last mark: a reader that a load
/// keeps off the CPU misses part of a wait rather than counting the thread's work. (Before, a reading that caught a
/// wait of some µs near the end of the work and the reading after it, which always finds the thread waiting for the
/// reader in `measure`, counted all the work between them as blocked: with a reading every 0.5–1 ms, as a busy or
/// virtual machine may give, 0.4–1.4 ms of an action, #178.)
final class BlockedTime: @unchecked Sendable {
    private enum Phase { case idle, start, sampling, stop, done, quit }
    private struct Reading {
        var time: UInt64
        var waiting: Bool
        /// The thread's CPU time (user and system), in ns, as its last stop left it.
        var cpu: UInt64
    }

    private let thread: mach_port_t
    private let condition = NSCondition()
    private var phase = Phase.idle
    /// The readings of the measurement under way, in `CLOCK_UPTIME_RAW` nanoseconds: 2.6 s of them at most (later ones
    /// are left out, so a wait is missed, never made up). Written by the reading thread, read once it stopped.
    private let readings = UnsafeMutableBufferPointer<Reading>.allocate(capacity: 1 << 16)
    private var count = 0

    /// Measures `thread` (the calling one by default) until `stop()`.
    init(of thread: pthread_t = pthread_self()) {
        self.thread = pthread_mach_thread_np(thread)
        let reader = Thread { [self] in read() }
        reader.qualityOfService = .userInteractive
        reader.start()
    }

    deinit { readings.deallocate() }

    /// Runs `body` on the thread measured and returns how long that thread was blocked in each part of it, in ms:
    /// `body` ends a part when it calls the closure it is given, and the last one when it returns.
    func measure(_ body: (_ split: () -> Void) -> Void) -> [Double] {
        condition.lock()
        phase = .start
        condition.broadcast()
        while phase != .sampling { condition.wait() }
        condition.unlock()
        var marks: [UInt64] = []
        marks.reserveCapacity(8)
        marks.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        body { marks.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
        marks.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        condition.lock()
        phase = .stop
        while phase != .done { condition.wait() }
        phase = .idle
        let read = count
        condition.unlock()
        var blocked = [Double](repeating: 0, count: marks.count - 1)
        for i in 1..<max(read, 1) where readings[i - 1].waiting && readings[i].waiting {
            let (before, after) = (readings[i - 1], readings[i])
            // At a reading before the first mark or after the last one, the thread waits in `measure` itself.
            guard before.time >= marks[0], after.time <= marks[marks.count - 1], after.time > before.time else {
                continue
            }
            // The part of the span the thread did not run, spread over the parts the span covers.
            let span = after.time - before.time, ran = after.cpu > before.cpu ? after.cpu - before.cpu : 0
            guard span > ran else { continue }
            let share = Double(span - ran) / Double(span)
            for part in blocked.indices {
                let start = max(before.time, marks[part]), end = min(after.time, marks[part + 1])
                if end > start { blocked[part] += Double(end - start) * share }
            }
        }
        return blocked.map { $0 / 1e6 }
    }

    /// Ends the reading thread.
    func stop() {
        condition.lock()
        phase = .quit
        condition.broadcast()
        condition.unlock()
    }

    private func read() {
        condition.lock()
        defer { condition.unlock() }
        while true {
            while phase != .start, phase != .quit { condition.wait() }
            guard phase == .start else { return }
            count = 0
            phase = .sampling
            condition.broadcast()
            var stopping = false
            while !stopping {
                condition.unlock()
                if count > 0 { usleep(20) }
                let (waiting, cpu) = state(), time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                condition.lock()
                if count < readings.count {
                    readings[count] = Reading(time: time, waiting: waiting, cpu: cpu)
                    count += 1
                }
                stopping = phase == .stop
            }
            phase = .done
            condition.broadcast()
        }
    }

    /// Whether the thread waits for something (`TH_STATE_WAITING`, or uninterruptibly: it neither runs nor is ready
    /// to), and its CPU time in ns.
    private func state() -> (waiting: Bool, cpu: UInt64) {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (false, 0) }
        let us = (Int64(info.user_time.seconds) + Int64(info.system_time.seconds)) * 1_000_000
            + Int64(info.user_time.microseconds) + Int64(info.system_time.microseconds)
        let waiting = info.run_state == TH_STATE_WAITING || info.run_state == TH_STATE_UNINTERRUPTIBLE
        return (waiting, UInt64(max(us, 0)) * 1000)
    }
}

/// A move of a navigation-cost test: its actions in turn, each measured, from photo `start` of the browsing set (its
/// index there), which each side goes to first. `before`, ahead of each action, is not measured. `view` (the
/// picks-only view) is entered before the move goes to `start` and left after its last action, on both sides.
struct NavigationMove {
    var name: String
    var start: Int
    var view: Action? = nil
    var before: Action? = nil
    var actions: [Action]
    var rounds: Int
}

/// What `measureNavigation` measured, by move, side (0, 1) and action, in each measured round: the two parts of the
/// main thread's wall time that are an action's own, its CPU time and the time it was blocked (`BlockedTime`, also
/// split into the navigation, the display pass and the commit); the wall time itself; and how much each counter grew in
/// the action's turn.
struct NavigationCosts {
    enum Part: Int, CaseIterable { case cpu, wall, blocked, blockedInNavigation, blockedInDisplay, blockedInCommit }

    let moves: [NavigationMove]
    /// What the two sides are, as the messages say it: "with the list closed", "with the list open".
    let sides: (String, String)
    /// [part][move][side][action][round], in ms.
    fileprivate var samples: [[[[[Double]]]]]
    /// [move][side][action][round][counter].
    fileprivate var counts: [[[[[Int]]]]]

    fileprivate init(moves: [NavigationMove], sides: (String, String)) {
        self.moves = moves
        self.sides = sides
        let empty = moves.map { [[[Double]]](repeating: [[Double]](repeating: [], count: $0.actions.count), count: 2) }
        samples = Array(repeating: empty, count: Part.allCases.count)
        counts = moves.map { [[[[Int]]]](repeating: [[[Int]]](repeating: [], count: $0.actions.count), count: 2) }
    }

    /// What move `m` costs on side `s`: the median over its actions of each one's best round.
    func cost(_ part: Part, _ m: Int, _ s: Int) -> Double {
        let best = samples[part.rawValue][m][s].map { $0.min() ?? .infinity }.sorted()
        return best[best.count / 2]
    }

    /// The most that counter `c` grew in the turn of one of move `m`'s actions on side `s`, in its measured rounds.
    func most(_ c: Int, _ m: Int, _ s: Int) -> Int { counts[m][s].joined().map { $0[c] }.max() ?? 0 }

    /// How much counter `c` grew in the turns of all of move `m`'s actions on side `s`, in its measured rounds.
    func total(_ c: Int, _ m: Int, _ s: Int) -> Int { counts[m][s].joined().map { $0[c] }.reduce(0, +) }

    /// The time blocked tells a wait that side 1 adds only where a navigation on side 0 waits for next to nothing
    /// itself (0.24 ms at most on an M4 Pro). A virtual machine's does (CI: up to 3 ms, in the navigation), and more on
    /// one side or the other from one run to the next, by up to 3 ms either way: there the bound is not asserted, and
    /// the times are printed all the same.
    var boundsWaits: Bool { blockedOnSide0 < 0.5 }

    /// The most that a move's navigation is blocked on side 0 (its best rounds).
    var blockedOnSide0: Double { moves.indices.map { cost(.blocked, $0, 0) }.max() ?? 0 }

    /// What move `m` costs on each side, for the log.
    func report(_ m: Int) -> String {
        func ms(_ part: Part, _ s: Int) -> String { String(format: "%.3f", cost(part, m, s)) }
        func both(_ part: Part) -> String { "\(ms(part, 0)), \(ms(part, 1)) ms" }
        let move = moves[m]
        return "navigation main thread, \(move.name) (best of \(move.rounds) rounds, median of \(move.actions.count) "
            + "actions): \(sides.0) \(ms(.cpu, 0)) ms, \(sides.1) \(ms(.cpu, 1)) ms CPU, blocked \(both(.blocked)) (in "
            + "the navigation \(both(.blockedInNavigation)); display pass \(both(.blockedInDisplay)); commit "
            + "\(both(.blockedInCommit)); wall \(both(.wall)))"
    }

    /// Move `m` costs side 1 at most `factor` times the CPU time it costs side 0, or `plus` ms more; and side 1 waits
    /// for nothing more in the turn: a wait it adds (a lock or a queue it shares with another thread, a sleep) costs no
    /// CPU time and holds the frame back all the same. At most 1 ms more, where that can be told (`boundsWaits`).
    func assertBounds(_ m: Int, factor: Double = 2, plus: Double = 1, file: StaticString = #filePath,
                      line: UInt = #line) {
        let move = moves[m]
        let side0 = cost(.cpu, m, 0)
        XCTAssertLessThan(cost(.cpu, m, 1), max(factor * side0, side0 + plus), "\(move.name) costs more \(sides.1)",
                          file: file, line: line)
        if boundsWaits {
            XCTAssertLessThan(cost(.blocked, m, 1), cost(.blocked, m, 0) + 1, "\(move.name) waits longer \(sides.1)",
                              file: file, line: line)
        }
    }
}

extension ViewerTestCase {
    /// Until the image on screen is sharp, the pipeline has nothing more to decode (its neighbours are cached), and the
    /// main-queue turns queued meanwhile (the image list's scroll or reload, its thumbnails) have run; then a few
    /// frames' time, for the drawables of the frames before to come back, as after a pause between two key presses.
    /// With `step`, at a user's pace: first until the skim interval (120 ms) has passed since the last navigation, and
    /// twice that less the average interval (`emaIntervalMs`: a step averages it with its own interval, so steps back
    /// to back halve it). A step then leaves the average at the skim interval or above, and the pipeline takes it for a
    /// step whatever the rhythm before: in its turn a step prepares its three neighbours and draws their info lines
    /// ahead, a skim only the next one's line (the rest once it ends). Then until the HUD has drawn the boxes of those
    /// lines too. False, with the failure recorded, when that never came about (at `point`): a test stops there, as
    /// every wait after it would last its whole deadline (hours, over the hundreds of settles of its rounds).
    func settleNavigation(_ viewer: ViewerWindowController, step: Bool = false,
                          _ point: @autoclosure () -> String) -> Bool {
        let pipeline = viewer.pipeline
        let skim = pipeline.config.tuning.skimIntervalMs
        guard !step || spin(10, until: {
            let navigation = pipeline.navigation
            return navigation.msSinceNav(now: Trace.now()) >= max(skim, 2 * skim - navigation.emaIntervalMs)
        }) else {
            XCTFail("no pause for a step, \(point())")
            return false
        }
        guard spin(10, until: {
            viewer.displayedFile == pipeline.currentFile && viewer.shownTierForTests.map { $0 >= .screen } == true
        }) else {
            XCTFail("the image on screen is not sharp, \(point())")
            return false
        }
        let idle = Locked(false)
        pipeline.runWhenIdle(lane: .cpu) { idle.mutate { $0 = true } }
        guard spin(10, until: { idle.value }) else {
            XCTFail("the pipeline did not get idle (idle work held: \(pipeline.holdsIdleWork)), \(point())")
            return false
        }
        guard !step || spin(10, until: { !self.hud(viewer).isDrawing }) else {
            XCTFail("the HUD's boxes were not drawn, \(point())")
            return false
        }
        drainMainQueue()
        spin(0.03)
        return true
    }

    /// What `action` costs the main thread in its turn, with the window's layout and display pass and the Core
    /// Animation commit after it, in ms by `NavigationCosts.Part`: its CPU time (`CLOCK_THREAD_CPUTIME_ID`), its wall
    /// time, and the time it was blocked (`meter`), in all and in each of the action, the display pass and the commit.
    func measureTurn(_ window: NSWindow, _ meter: BlockedTime, _ action: () -> Void) -> [Double] {
        var cpuMs = 0.0, wallMs = 0.0
        let blockedMs = meter.measure { split in
            let started = Trace.now(), startedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            split()
            window.displayIfNeeded()
            split()
            CATransaction.flush()
            cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startedCPU) / 1e6
            wallMs = Trace.ms(since: started)
        }
        return [cpuMs, wallMs, blockedMs.reduce(0, +)] + blockedMs
    }

    /// What the actions of `moves` cost the main thread on two sides of a comparison (`side` puts the viewer on side 0
    /// or 1: the image list closed or open, the whole folder or a filter on), measured so that a busy machine slows
    /// both sides alike (#153, #160): in rounds, each of which makes every move on both sides back to back (the order
    /// swaps from move to move and from round to round), so that the rounds of a move spread over the whole test, each
    /// action from the same settled state (`settleNavigation`). A first round is not measured: the images the moves go
    /// to are decoded then, so that the first measured round starts as every round after it does (a jump to an image
    /// not decoded yet presents nothing, and costs less). `arrive` runs once a move is on its start photo, before it
    /// settles: what puts the viewer in the same state there on both sides. With `steps`, every action comes at a
    /// user's pace (`settleNavigation`), so that the pipeline takes a navigation for a step, never a skim, whatever
    /// `arrive` did: an action after which it skims all the same fails the test. Each action is measured with the
    /// window's layout and display pass and the Core Animation commit (`measureTurn`); `counters` are read before and
    /// after it, outside the measurement. Nil, with the failure recorded, when an action did not settle or, with
    /// `steps`, was a skim.
    func measureNavigation(_ viewer: ViewerWindowController, _ moves: [NavigationMove], sides: (String, String),
                           steps: Bool = false, side: (Int) -> Void, arrive: () -> Void = {},
                           counters: () -> [Int] = { [] }) -> NavigationCosts? {
        guard let window = viewer.window else {
            XCTFail("no window")
            return nil
        }
        var costs = NavigationCosts(moves: moves, sides: sides)
        let meter = BlockedTime()
        defer { meter.stop() }
        for round in -1..<(moves.map(\.rounds).max() ?? 0) {
            for (m, move) in moves.enumerated() where round < move.rounds {
                // Side 0 then side 1, or 1 then 0: swapped from one round, and one move, to the next.
                for s in (round + m + 2) % 2 == 0 ? [0, 1] : [1, 0] {
                    side(s)
                    if let view = move.view { viewer.perform(view) }
                    viewer.perform(.jump(move.start - viewer.pipeline.index))
                    arrive()
                    let place = "\(move.name), round \(round), \(s == 0 ? sides.0 : sides.1)"
                    guard settleNavigation(viewer, step: steps, "at the start of \(place)") else { return nil }
                    for (k, action) in move.actions.enumerated() {
                        if let before = move.before {
                            viewer.perform(before)
                            guard settleNavigation(viewer, step: steps, "before action \(k) of \(place)") else {
                                return nil
                            }
                        }
                        let counted = counters()
                        let parts = measureTurn(window, meter) { viewer.perform(action) }
                        guard !steps || !viewer.pipeline.isSkimming else {
                            let average = Int(viewer.pipeline.navigation.emaIntervalMs.rounded())
                            XCTFail("action \(k) of \(place) was a skim (average interval \(average) ms)")
                            return nil
                        }
                        if round >= 0 {
                            for part in NavigationCosts.Part.allCases {
                                costs.samples[part.rawValue][m][s][k].append(parts[part.rawValue])
                            }
                            costs.counts[m][s][k].append(zip(counters(), counted).map { $0 - $1 })
                        }
                        guard settleNavigation(viewer, step: steps, "after action \(k) of \(place)") else { return nil }
                    }
                    if let view = move.view { viewer.perform(view) }
                }
            }
        }
        side(0)
        if !costs.boundsWaits {
            print(String(format: "navigation main thread: a navigation is blocked %.3f ms here ", costs.blockedOnSide0)
                  + "\(sides.0): the time blocked \(sides.1) is not bounded")
        }
        return costs
    }
}
