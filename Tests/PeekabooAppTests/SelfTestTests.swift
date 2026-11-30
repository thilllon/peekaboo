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
}
