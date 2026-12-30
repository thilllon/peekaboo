import XCTest
@testable import PeekabooApp

/// When the changes of a folder are listed while another app fills it (#131), with the time given by the test.
final class RescanPaceTests: XCTestCase {
    /// The times of the listings, in milliseconds, of a folder that changes at `changes`, beside somebody who steps at `steps`.
    private func listings(changes: [Int], steps: [Int] = [], photosLeft: Int = 1000, until end: Int) -> [Int] {
        var pace = RescanPace(interval: 2), listed: [Int] = [], last = -1000
        let changes = Set(changes), steps = Set(steps)
        for ms in 0...end {
            let now = UInt64(ms + 1) * 1_000_000
            if changes.contains(ms) { pace.changed(at: now) }
            var due = pace.wait(at: now, pause: 0.5 - Double(ms - last) / 1000) == 0
            if steps.contains(ms) {
                last = ms
                due = pace.isDueAfterStep(at: now, photosLeft: photosLeft)
            }
            guard due else { continue }
            pace.begins(at: now)
            listed.append(ms)
        }
        return listed
    }

    /// Five photos a second, twenty, and one every 0.7 s, for a minute: one listing in two seconds after the first ones, the
    /// last photo in the last of them, and none once nothing comes any more.
    func testAFolderThatKeepsChangingIsListedEveryTwoSeconds() {
        for gap in [50, 200, 700] {
            let changes = Array(stride(from: 0, to: 60_000, by: gap))
            let listed = listings(changes: changes, until: 90_000)
            XCTAssertEqual(Array(listed.prefix(3)), Array(changes.prefix(3)), "\(gap) ms: the first ones wait for nothing")
            for (one, next) in zip(listed.dropFirst(3), listed.dropFirst(4)) where gap < 500 {
                XCTAssertGreaterThanOrEqual(next - one, 1_999, "\(gap) ms")
            }
            for change in changes {
                let shown = listed.first { $0 >= change }
                XCTAssertLessThanOrEqual((shown ?? .max) - change, 2_001, "\(gap) ms: a photo that came at \(change)")
            }
            XCTAssertLessThanOrEqual(listed.count, 60 / 2 + 4, "\(gap) ms")
        }
    }

    /// What a hand does in Finder is listed as it is done: three photos deleted one after another, or one every two seconds for as
    /// long as it takes.
    func testWhatAHandDoesIsListedAtOnce() {
        let quick = [100, 900, 1_600]
        XCTAssertEqual(listings(changes: quick, until: 20_000), quick)
        let steady = Array(stride(from: 0, to: 60_000, by: 2_000))
        XCTAssertEqual(listings(changes: steady, until: 70_000), steady)
    }

    /// Somebody steps once a second beside twenty photos a second: every listing comes in the pause, half a second after a step.
    func testNoListingWithinHalfASecondOfAStep() {
        let steps = Array(stride(from: 0, to: 60_000, by: 1_000))
        let listed = listings(changes: Array(stride(from: 0, to: 60_000, by: 50)), steps: steps, until: 61_000)
        XCTAssertGreaterThan(listed.count, 25)
        for ms in listed { XCTAssertGreaterThanOrEqual(ms % 1_000, 500, "\(ms) ms") }
    }

    /// Three steps a second, or a key held, leave no pause: what came is listed after ten seconds all the same, with a step, and
    /// before the end of the set at the first step there, and then as often as ever.
    func testSomebodyWhoNeverPausesGetsThePhotosWithAStep() {
        for gap in [33, 330] {
            let steps = Array(stride(from: 0, to: 60_000, by: gap)), changes = Array(stride(from: 5, to: 60_000, by: 50))
            let listed = listings(changes: changes, steps: steps, until: 59_000)
            XCTAssertEqual(listed.count, 5, "\(gap) ms: \(listed)")
            XCTAssertTrue(listed.allSatisfy(Set(steps).contains), "\(gap) ms: \(listed)")
            XCTAssertLessThan(listed.first ?? .max, 10_500)
            let near = listings(changes: changes, steps: steps, photosLeft: 10, until: 59_000)
            XCTAssertGreaterThan(near.count, 25, "\(gap) ms")
            XCTAssertLessThanOrEqual(near.count, 33, "\(gap) ms")
            XCTAssertTrue(near.allSatisfy(Set(steps).contains), "\(gap) ms: \(near)")
        }
    }
}
