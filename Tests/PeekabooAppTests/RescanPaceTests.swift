import XCTest
@testable import PeekabooApp

/// When the changes of a folder are listed while another app fills it (#131), with the time given by the test.
final class RescanPaceTests: XCTestCase {
    /// The times of the listings, in milliseconds, of a folder that changes at `changes`, beside somebody who steps at `steps` and
    /// gives commands at `commands`. The viewer itself wants another listing at `followUps`.
    private func listings(changes: [Int], followUps: [Int] = [], steps: [Int] = [], commands: [Int] = [], photosLeft: Int = 1000,
                          until end: Int) -> [Int] {
        var pace = RescanPace(interval: 2), listed: [Int] = [], last = -1000
        let changes = Set(changes), followUps = Set(followUps), steps = Set(steps), commands = Set(commands)
        for ms in 0...end {
            let now = UInt64(ms + 1) * 1_000_000
            if commands.contains(ms) { pace.startOver(at: now) }
            if changes.contains(ms) { pace.changed(at: now) }
            if followUps.contains(ms) { pace.followUp(at: now) }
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

    /// A photo every three seconds, each with two listings after its own (it is put in order, it is looked at once more): they come
    /// at once and take nothing from the next photo. Among many photos they come with those.
    func testWhatFollowsAListingTakesNoOtherOnesPlace() {
        let photos = Array(stride(from: 0, to: 60_000, by: 3_000)), after = photos.flatMap { [$0 + 300, $0 + 2_100] }
        XCTAssertEqual(listings(changes: photos, followUps: after, until: 70_000), (photos + after).sorted())
        let many = Array(stride(from: 0, to: 60_000, by: 200)), listed = listings(changes: many, followUps: many.map { $0 + 100 }, until: 60_000)
        XCTAssertLessThanOrEqual(listed.count, 60 / 2 + 2 * RescanPace.atOnce)
    }

    /// The user's own command, right after a step and between two others, in a folder that is filled: what it changed shows at once,
    /// and for the next two seconds nothing waits for a pause. The photos of others keep their pace.
    func testWhatACommandDidWaitsForNoPause() {
        let steps = Array(stride(from: 0, to: 60_000, by: 300)), commands = [20_010, 20_310, 20_610, 20_910, 40_010]
        XCTAssertEqual(listings(changes: commands.map { $0 + 60 }, steps: steps, commands: commands, until: 60_000), commands.map { $0 + 60 })
        let arriving = Array(stride(from: 0, to: 60_000, by: 50))
        let listed = listings(changes: arriving, steps: steps, commands: commands, until: 59_000)
        for command in commands { XCTAssertTrue(listed.contains { (command...command + 50).contains($0) }, "\(command): \(listed)") }
        XCTAssertLessThanOrEqual(listed.count, 60 / 2 + RescanPace.atOnce * (commands.count + 1))
        XCTAssertEqual(listed.filter { (30_000..<40_000).contains($0) && !steps.contains($0) }, [], "without a pause, long after the command")
    }

    /// A photo is looked at once more until it is written; one that is written again and again ever less often, until something
    /// comes into the folder.
    func testAPhotoThatIsWrittenForEverIsLookedAtLessAndLess() {
        var pace = RescanPace(interval: 2), looks: [TimeInterval] = []
        pace.changed(at: 1)
        for _ in 0..<60 {
            looks.append(pace.untilNextLook(settle: 2))
            pace.followUp(at: 1, isLook: true)
            pace.begins(at: 1)
        }
        XCTAssertEqual(Array(looks.prefix(8)), [2, 2, 2, 2, 2, 4, 6, 8])
        XCTAssertGreaterThan(looks.reduce(0, +), 3_000, "sixty looks in the first hour, not 1,800")
        pace.followUp(at: 1)
        XCTAssertGreaterThan(pace.untilNextLook(settle: 2), 100)
        pace.changed(at: 1)
        XCTAssertEqual(pace.untilNextLook(settle: 2), 2)
    }

    /// What is asked for twice comes once, at the earlier time, and not at all once it is taken back.
    func testAReminderComesAtTheEarlierTime() {
        let reminder = Reminder(), comes = expectation(description: "it comes")
        reminder.comes(in: 3_600) { XCTFail("the later one") }
        reminder.comes(in: 0.01) { comes.fulfill() }
        reminder.comes(in: 3_600) { XCTFail("the later one") }
        wait(for: [comes], timeout: 60)
        reminder.comes(in: 0.01) { XCTFail("taken back") }
        reminder.cancel()
        let later = expectation(description: "later")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { later.fulfill() }
        wait(for: [later], timeout: 60)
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
