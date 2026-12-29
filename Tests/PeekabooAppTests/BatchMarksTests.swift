import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// A rating, a label or a flag for every pick, or every photo the filter keeps (`batch.*:meta.*`, #115), on a headless viewer:
/// the tags of many photos are one change to undo, whatever the user does meanwhile, and what shows of them follows in one go.
/// The batch is held at a photo of the test's choice, just before it is marked. The Trash is a folder of the test's.
final class BatchMarksTests: ViewerTestCase {
    private var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    /// What the test holds: let go as it ends, whatever failed.
    private var holds: [Hold] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for hold in holds { hold.release() }
        holds = []
        FileOperations.beforeTagging = nil
        FileOperations.whileCopying = nil
        FileOperations.movesByCopying = false
        spin(0.1)
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    // MARK: Helpers

    /// Holds the thread that comes to the file of a name, the first time only.
    private final class Hold: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var name: String?

        init(_ name: String) { self.name = name }

        func pass(_ url: URL) {
            guard !Thread.isMainThread, lock.withLock({
                guard name == url.lastPathComponent else { return false }
                name = nil
                return true
            }) else { return }
            reached.signal()
            _ = gate.wait(timeout: .now() + 60)
        }

        var isReached: Bool { reached.wait(timeout: .now()) == .success }
        func release() { gate.signal() }
    }

    /// The batch, its undo or its redo stops as it is about to write the tags of `name`.
    private func holdMarks(of name: String) -> Hold {
        let hold = Hold(name)
        holds.append(hold)
        FileOperations.beforeTagging = { hold.pass($0) }
        return hold
    }

    /// The folder's tags are not read before `release`.
    private final class HeldReads {
        private let queue = DispatchQueue(label: "held")
        private var isHeld = true

        init(_ viewer: ViewerWindowController) {
            queue.suspend()
            viewer.picksReadQueue = queue
        }

        deinit { release() }

        func release() {
            if isHeld { queue.resume() }
            isHeld = false
        }

        /// Until what was held has run.
        func wait() { queue.sync {} }
    }

    private func reach(_ hold: Hold, line: UInt = #line) {
        XCTAssertTrue(spin(20) { hold.isReached }, "it did not begin", line: line)
    }

    private func picks(_ viewer: ViewerWindowController) -> PickSet { property(viewer, "picks") ?? PickSet() }
    private func revision(_ viewer: ViewerWindowController) -> Int { property(viewer, "marksRevision") ?? -1 }
    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }
    private func parts(_ viewer: ViewerWindowController) -> [String] {
        ((property(hud(viewer), "content") as HUDContent?)?.line ?? "").components(separatedBy: "  ·  ")
    }
    private func tags(_ urls: [URL]) -> [[String]] { urls.map { FileOperations.tags(of: $0).names } }

    /// Until the folder's tags are read, and those a batch wrote.
    private func readTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) {
            (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false && !self.picks(viewer).isReading
                && (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true
        }, "no tags", line: line)
    }

    /// Until nothing runs and what it left is on screen.
    private func settle(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && FileActions.renamesInFlight.isEmpty }, "still busy", line: line)
        readTags(viewer, line: line)
    }

    /// The viewer steps to the photo `name`.
    private func show(_ viewer: ViewerWindowController, _ name: String, line: UInt = #line) {
        viewer.perform(.first)
        for _ in viewer.pipeline.files where viewer.pipeline.currentFile?.name != name { viewer.perform(.next) }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
    }

    private func waitForSharp(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.displayedFile == viewer.pipeline.currentFile
                && viewer.shownTierForTests.map { $0 >= .screen } == true }, "not sharp", line: line)
    }

    /// What `action` says at once.
    private func toastAfter(_ viewer: ViewerWindowController, _ action: Action) -> String? {
        viewer.perform(action)
        return toastText(viewer)
    }

    /// Eight photos, 1, 2, 4, 6 and 7 picked, 2 and 6 with tags of the user's too; open on `current`, tags read. Those of `red`
    /// have that label.
    private func openPicks(at current: Int = 0, red: Set<Int> = []) throws
        -> (viewer: ViewerWindowController, urls: [URL], picked: [URL]) {
        let urls = writeSequence(8, width: 300, height: 200), picked = [1, 2, 4, 6, 7].map { urls[$0] }
        for url in picked { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
        for k in [2, 6] {
            try FileOperations.write(FileOperations.Tags(names: ["Kim", "Pick", "Lee"], colors: ["Lee": 2]), to: urls[k])
        }
        for k in red { try FileOperations.write(FileOperations.label("red", in: FileOperations.tags(of: urls[k])), to: urls[k]) }
        guard picked.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[current]])
        readTags(viewer)
        return (viewer, urls, picked)
    }

    // MARK: What it does

    /// Every pick is rated, the photo that has the rating already is left alone, and the summary says so. The counter takes them
    /// all in one change, and so does it with the one undo and the one redo.
    func testThePicksAreRatedAndUndoneInOneGo() throws {
        let (viewer, urls, picked) = try openPicks()
        viewer.perform(.last)
        viewer.perform(.rate(4))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.picks(viewer).ratedCount(atLeast: 4) == 1 })
        viewer.perform(.first)
        readTags(viewer)
        let before = tags(urls)
        var known = revision(viewer)
        /// Does `action`, whose summary is `text`; then `count` photos have four stars, known all at once.
        func check(_ action: Action, _ start: String, _ text: String, stars count: Int, line: UInt = #line) {
            XCTAssertEqual(toastAfter(viewer, action), start, line: line)
            var seen: Set<Int> = []
            XCTAssertTrue(spin(30) {
                seen.insert(self.picks(viewer).ratedCount(atLeast: 4))
                return !viewer.isRunningFileOperation && !self.picks(viewer).isReading
            }, line: line)
            XCTAssertEqual(seen.subtracting([1, 5]), [], "some of them", line: line)
            XCTAssertEqual(toastText(viewer), text, line: line)
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 4), count, line: line)
            readTags(viewer)
            XCTAssertEqual(revision(viewer), known + 1, "one change of the marks", line: line)
            known = revision(viewer)
        }
        check(.batch(.picks, .rate(4)), "Setting ★★★★ on 5 picks…", "★★★★ on 4 picks · 1 had it already · ⌘Z", stars: 5)
        XCTAssertEqual(tags(picked), [["Pick", "★★★★"], ["Kim", "Pick", "Lee", "★★★★"], ["Pick", "★★★★"],
                                      ["Kim", "Pick", "Lee", "★★★★"], ["Pick", "★★★★"]])
        let after = tags(urls)
        XCTAssertEqual([0, 3, 5].map { after[$0] }, [[], [], []], "the others")
        check(.undo, "Undo: putting back the tags of 4 photos…", "Undo: Tags of 4 photos", stars: 1)
        XCTAssertEqual(tags(urls), before)
        XCTAssertEqual(FileOperations.tags(of: urls[2]).colors["Lee"], 2)
        check(.redo, "Redo: setting the tags of 4 photos…", "Redo: Tags of 4 photos", stars: 5)
        XCTAssertEqual(tags(urls), after)
        check(.undo, "Undo: putting back the tags of 4 photos…", "Undo: Tags of 4 photos", stars: 1)
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { FileOperations.tags(of: urls[7]).names == ["Pick"] }, "then the mark before it")
        XCTAssertEqual(toastAfter(viewer, .undo), "Nothing to undo")
    }

    /// Each kind of mark replaces what the action replaces on one photo, and `none` and 0 clear it.
    func testEachMarkIsSetAndClearedAsOnOnePhoto() throws {
        let (viewer, _, picked) = try openPicks()
        func run(_ action: Action, _ text: String, _ names: [String], line: UInt = #line) {
            viewer.perform(.batch(.picks, action))
            settle(viewer, line: line)
            XCTAssertEqual(toastText(viewer), text, line: line)
            XCTAssertEqual(tags([picked[0], picked[2], picked[4]]), [names, names, names], line: line)
        }
        run(.label("red"), "Label Red on 5 picks · ⌘Z", ["Pick", "Red"])
        XCTAssertTrue(picked.allSatisfy { FileOperations.tags(of: $0).label == 6 })
        XCTAssertEqual(tags([picked[1]]), [["Kim", "Pick", "Lee", "Red"]])
        run(.label("green"), "Label Green on 5 picks · ⌘Z", ["Pick", "Green"])
        run(.rate(2), "★★ on 5 picks · ⌘Z", ["Pick", "Green", "★★"])
        run(.rate(5), "★★★★★ on 5 picks · ⌘Z", ["Pick", "Green", "★★★★★"])
        run(.flag("pick"), "5 picks had Pick already", ["Pick", "Green", "★★★★★"])
        run(.rate(0), "Rating cleared on 5 picks · ⌘Z", ["Pick", "Green"])
        run(.rate(0), "5 picks had no rating", ["Pick", "Green"])
        run(.label("none"), "Label cleared on 5 picks · ⌘Z", ["Pick"])
        XCTAssertTrue(picked.allSatisfy { FileOperations.tags(of: $0).label == 0 })
        run(.flag("reject"), "Reject on 5 picks · ⌘Z", ["Reject"])
        XCTAssertEqual(picks(viewer).rejectCount, 5)
        XCTAssertEqual(tags([picked[1]]), [["Kim", "Lee", "Reject"]])
        XCTAssertEqual(toastAfter(viewer, .batch(.picks, .flag("none"))), "No picks: P picks the photo on screen")
    }

    /// The picks unflagged in the picks-only view: it ends, on the photo on screen, and the summary says so, for as long as it
    /// shows. The undo brings the picks back, not the view.
    func testThePicksUnflaggedEndThePicksOnlyView() throws {
        let (viewer, urls, picked) = try openPicks()
        viewer.perform(.next)
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.count, 5)
        let revision = viewer.pipeline.filesRevision
        var said: [String] = [], seconds: TimeInterval = 0
        hud(viewer).onToast = {
            said.append($0)
            seconds = $1
        }
        viewer.perform(.batch(.filtered, .flag("none")))
        settle(viewer)
        XCTAssertEqual(said, ["Clearing the flag of 5 picks…", "Flag cleared on 5 picks · ⌘Z",
                              "Flag cleared on 5 picks · ⌘Z · no picks left"])
        XCTAssertEqual(seconds, 2.5)
        XCTAssertFalse(viewer.isPicksOnly)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1)
        XCTAssertFalse(picked.contains(where: FileOperations.isPicked))
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 5 photos")
        XCTAssertEqual(picks(viewer).count, 5)
        XCTAssertEqual(tags([urls[6]]), [["Kim", "Pick", "Lee"]])
        XCTAssertEqual(viewer.pipeline.files.count, 8)
    }

    /// Marks that take photos out of the filter make the filtered set anew once, however many they are, and not when they are
    /// written; when they take every photo out, the filter ends, in one change too. The photo on screen stays.
    func testAFilterFollowsTheMarksInOneChange() throws {
        let (viewer, urls, _) = try openPicks(at: 2, red: Set(2..<8))
        viewer.perform(.filter("label:red"))
        XCTAssertEqual(viewer.pipeline.files.count, 6)
        var revision = viewer.pipeline.filesRevision
        // The picks of 2 … 7 and the pick 1, which the filter hides.
        let hold = holdMarks(of: "img07.jpg")
        viewer.perform(.batch(.picks, .label("blue")))
        reach(hold)
        XCTAssertEqual(tags([urls[6]]), [["Kim", "Pick", "Lee", "Blue"]])
        viewer.perform(.last)  // its neighbours' tags are read again
        spin(0.2)
        XCTAssertEqual(viewer.pipeline.files.count, 6, "photos left one by one")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision)
        viewer.perform(.first)
        hold.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), ["img02.jpg", "img03.jpg", "img05.jpg"])
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")

        // Of the two that are left the filter keeps none.
        viewer.perform(.next)
        settle(viewer)
        XCTAssertEqual(names(viewer), ["img03.jpg", "img05.jpg"])
        revision = viewer.pipeline.filesRevision
        viewer.perform(.batch(.filtered, .label("none")))
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Label cleared on 2 photos · ⌘Z · nothing left in Red")
        XCTAssertEqual(viewer.pipeline.files.count, 8)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1)

        // The undo and the redo bring the photos back to the filter, and take them out.
        viewer.perform(.filter("label:blue"))
        XCTAssertEqual(viewer.pipeline.files.count, 6, "five and the photo on screen")
        viewer.perform(.next)
        revision = viewer.pipeline.filesRevision
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision, "of photos it hides")
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 5 photos · nothing left in Blue")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1)
        viewer.perform(.filter("label:red"))
        XCTAssertEqual(viewer.pipeline.files.count, 6)
        viewer.perform(.redo)
        settle(viewer)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 3)
        XCTAssertEqual(names(viewer), ["img03.jpg", "img04.jpg", "img05.jpg"], "with the photo on screen")
    }

    /// Photos that cannot be marked are named and keep their tags, and the others are marked.
    func testAPhotoThatCannotBeMarkedIsNamed() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (viewer, urls, picked) = try openPicks()
        chmod(urls[4].path, 0o444)
        chmod(urls[6].path, 0o444)
        viewer.perform(.batch(.picks, .rate(3)))
        settle(viewer)
        XCTAssertEqual(toastText(viewer),
                       "★★★ on 3 of 5 picks · 2 failed: Cannot tag img04.jpg: Permission denied (+1 more) · ⌘Z")
        XCTAssertEqual(tags([urls[4], urls[6]]), [["Pick"], ["Kim", "Pick", "Lee"]])
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 3)
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 3 photos")
        XCTAssertEqual(tags(picked), [["Pick"], ["Kim", "Pick", "Lee"], ["Pick"], ["Kim", "Pick", "Lee"], ["Pick"]])
    }

    /// Esc ends it before its next photo, and the undo is of those it marked. So does a quit, which waits for the photo it is at.
    func testEscapeAndAQuitStopIt() throws {
        let (viewer, _, picked) = try openPicks()
        let before = tags(picked)
        var hold = holdMarks(of: "img02.jpg")
        viewer.perform(.batch(.picks, .rate(3)))
        reach(hold)
        XCTAssertEqual(toastAfter(viewer, .escape), "Stopping…")
        hold.release()
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "★★★ on 2 of 5 picks · stopped: 3 left as they are · ⌘Z")
        XCTAssertEqual(tags(picked), [["Pick", "★★★"], ["Kim", "Pick", "Lee", "★★★"]] + before[2...])
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 2)
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(tags(picked), before)

        hold = holdMarks(of: "img04.jpg")
        viewer.perform(.batch(.picks, .rate(5)))
        reach(hold)
        let actions: FileActions = try XCTUnwrap(property(viewer, "fileActionsMade"))
        let quit = expectation(description: "nothing runs")
        XCTAssertTrue(actions.stopForQuit { quit.fulfill() })
        hold.release()
        wait(for: [quit], timeout: 30)
        XCTAssertEqual(tags(picked).map(\.last), ["★★★★★", "★★★★★", "★★★★★", "Lee", "Pick"], "whole, with the photo it was at")
    }

    /// `[rating] storage = "none"` refuses it, as it refuses every mark.
    func testWithoutTagsNothingIsMarked() throws {
        let (viewer, urls, _) = try openPicks()
        let before = tags(urls)
        viewer.close()
        let off = try makeViewer(toml: "[rating]\nstorage = \"none\"\n")
        openAndWait(off, [urls[0]])
        XCTAssertEqual(toastAfter(off, .batch(.picks, .rate(3))), "Picks and filters are off ([rating] storage = \"none\")")
        XCTAssertFalse(off.isRunningFileOperation)
        XCTAssertEqual(tags(urls), before)
    }

    // MARK: What the user does meanwhile

    /// A photo that is done can be marked by hand while the batch goes on: that mark came later, so it is undone first, and then
    /// the batch, which gives the photo back what it had before both. Nothing is undone while it runs.
    func testAMarkSetByHandIsUndoneBeforeTheBatch() throws {
        let (viewer, urls, picked) = try openPicks()
        let before = tags(picked)
        viewer.perform(.next)
        readTags(viewer)
        var hold = holdMarks(of: "img07.jpg")
        viewer.perform(.batch(.picks, .rate(4)))
        reach(hold)
        XCTAssertEqual(tags([urls[1]]), [["Pick", "★★★★"]])
        XCTAssertEqual(toastAfter(viewer, .undo), "Still setting ★★★★ on the picks: wait for it to finish")
        viewer.perform(.rate(1))
        XCTAssertEqual(toastText(viewer), "★")
        XCTAssertEqual(tags([urls[1]]), [["Pick", "★"]])
        hold.release()
        settle(viewer)
        XCTAssertEqual(tags([urls[1]]), [["Pick", "★"]], "the batch had done it")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 5)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 4), 4)
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(tags([urls[1]]), [["Pick", "★★★★"]])
        // So does one set after it.
        viewer.perform(.label("red"))
        settle(viewer)
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(tags([urls[1]]), [["Pick", "★★★★"]])
        // While the undo runs, one that is not put back yet waits too.
        hold = holdMarks(of: "img01.jpg")
        viewer.perform(.undo)
        reach(hold)
        XCTAssertEqual(toastAfter(viewer, .rate(1)), "Still undoing the last change: wait for it to finish")
        hold.release()
        settle(viewer)
        XCTAssertEqual(tags(picked), before)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0)
    }

    /// Until the batch has done a photo nothing else marks it, copies it or takes it away; a photo that is not in it, and one that
    /// is done, are free. No second batch begins, and no photo gets another name.
    func testAPhotoItHasYetToDoWaitsForIt() throws {
        let (viewer, urls, picked) = try openPicks()
        viewer.confirm = { _, _, _ in true }
        let hold = holdMarks(of: "img04.jpg"), still = "Still setting ★★★ on the picks: wait for it to finish"
        viewer.perform(.batch(.picks, .rate(3)))
        reach(hold)
        viewer.perform(.last)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img07.jpg")
        for action: Action in [.rate(1), .label("red"), .flag("none"), .copy(out.path), .move(out.path), .trash, .rename("W"),
                               .batch(.picks, .rate(1)), .batch(.picks, .trash), .batch(.picks, .rename("W-{n}")),
                               .copyPicks(out.path), .trashRejects] {
            XCTAssertEqual(toastAfter(viewer, action), still, action.id)
        }
        XCTAssertEqual(tags([urls[7]]), [["Pick"]])
        waitForSharp(viewer)
        viewer.perform(.rotateClockwise)
        XCTAssertEqual(toastAfter(viewer, .saveRotation), still)
        // Not a pick, and one it has done.
        for (name, action) in [("img05.jpg", Action.rate(1)), ("img02.jpg", .move(out.path)), ("img03.jpg", .trash)] {
            show(viewer, name)
            viewer.perform(action)
            XCTAssertNotEqual(toastText(viewer), still, name)
        }
        hold.release()
        settle(viewer)
        XCTAssertTrue(spin(20) { self.names(viewer) == [0, 1, 4, 5, 6, 7].map { "img0\($0).jpg" } })
        settle(viewer)
        XCTAssertEqual(tags([urls[5], out.appendingPathComponent("img02.jpg")]), [["★"], ["Kim", "Pick", "Lee", "★★★"]])
        XCTAssertEqual(picks(viewer).count, 4, "the marks of one that is gone")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 4)
        // The undos: the Trash, the move, the mark by hand, then the batch, on all five photos.
        for _ in 0..<4 {
            viewer.perform(.undo)
            settle(viewer)
        }
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 5 photos")
        XCTAssertEqual(tags(picked), [["Pick"], ["Kim", "Pick", "Lee"], ["Pick"], ["Kim", "Pick", "Lee"], ["Pick"]])
        XCTAssertEqual(tags([urls[5], urls[3]]), [[], []])
        XCTAssertTrue(spin(20) { viewer.rescanFolder(); return self.names(viewer).count == 8 && self.picks(viewer).count == 5 })
        settle(viewer)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0)
    }

    /// A photo that another job takes away is not marked, and then none of them is: the words are those of a mark on it alone. One
    /// that is only copied from its folder is whole there: it is marked.
    func testAPhotoThatAJobHoldsIsNotMarked() throws {
        let (viewer, urls, picked) = try openPicks(at: 1)
        let before = tags(picked)
        let leaving = Hold("img01.jpg")
        holds.append(leaving)
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { leaving.pass($0) }
        viewer.perform(.move(out.path))
        reach(leaving)
        FileOperations.movesByCopying = false
        openAndWait(viewer, [urls[1]])  // the folder lists it as long as it is there
        readTags(viewer)
        XCTAssertEqual(picks(viewer).count, 5)
        XCTAssertEqual(toastAfter(viewer, .batch(.picks, .rate(3))), "Still moving img01.jpg to out: wait for it to finish")
        XCTAssertFalse((property(viewer, "fileActionsMade") as FileActions?)?.isMarking == true)
        XCTAssertEqual(tags(picked), before)
        leaving.release()
        settle(viewer)
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertTrue(spin(20) { viewer.rescanFolder(); return self.names(viewer).count == 8 && self.picks(viewer).count == 5 })
        settle(viewer)

        let copying = Hold("img02.jpg")
        holds.append(copying)
        FileOperations.whileCopying = { copying.pass($0) }
        show(viewer, "img02.jpg")
        viewer.perform(.copy(out.path))
        reach(copying)
        viewer.perform(.batch(.picks, .rate(3)))
        XCTAssertTrue(spin(30) { self.toastText(viewer) == "★★★ on 5 picks · ⌘Z" }, toastText(viewer) ?? "-")
        copying.release()
        settle(viewer)
        XCTAssertEqual(tags(picked).map(\.last), ["★★★", "★★★", "★★★", "★★★", "★★★"])
        // The marks came after the copy: they are undone before it.
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("img02.jpg").path))
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(tags(picked), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("img02.jpg").path))
    }

    /// While a rotation is written into a photo (#126), which has the tags of the file it replaces, no marks are set on many.
    func testARotationBeingWrittenGoesFirst() throws {
        let (viewer, _, picked) = try openPicks(at: 1)
        let writing = Hold("sync")
        holds.append(writing)
        FileOperations.beforeRewriting = { step in
            writing.pass(URL(fileURLWithPath: "/" + step))
            return nil
        }
        defer { FileOperations.beforeRewriting = nil }
        waitForSharp(viewer)
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        reach(writing)
        XCTAssertEqual(toastAfter(viewer, .batch(.picks, .rate(3))),
                       "Still busy with the last photo: wait for it to finish")
        writing.release()
        settle(viewer)
        viewer.perform(.batch(.picks, .rate(3)))
        settle(viewer)
        XCTAssertEqual(tags(picked).map(\.last), ["★★★", "★★★", "★★★", "★★★", "★★★"])
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(tags(picked).map(\.last), ["Pick", "Lee", "Pick", "Lee", "Pick"])
        viewer.perform(.undo)
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Save Rotation")
        XCTAssertEqual(tags([picked[0]]), [["Pick"]])
    }

    /// Until the marks it wrote are read, the photos of a mark are not known: no batch goes by those that had it before. What the
    /// user does to one of them meanwhile holds: a mark, another name, the Trash.
    func testNothingIsLostWhileTheMarksAreRead() throws {
        let (viewer, urls, _) = try openPicks()
        let reads = HeldReads(viewer)
        viewer.perform(.next)
        viewer.perform(.batch(.picks, .rate(3)))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "★★★ on 5 picks · ⌘Z")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0)
        let reading = "Still reading the folder's tags: try again in a moment"
        for action: Action in [.batch(.picks, .flag("none")), .batch(.picks, .trash), .sharePicks, .trashRejects] {
            XCTAssertEqual(toastAfter(viewer, action), reading, action.id)
        }
        // 1: another mark; 2: another name; 4: the Trash.
        viewer.perform(.rate(5))
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 5), 1)
        viewer.perform(.next)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("W.jpg") }, "\(names(viewer))")
        show(viewer, "img04.jpg")
        viewer.perform(.trash)
        XCTAssertEqual(viewer.pipeline.files.count, 7)
        reads.release()
        settle(viewer)
        XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests && !self.picks(viewer).isReading })
        XCTAssertEqual(picks(viewer).count, 4)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 4)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 5), 1)
        let renamed = folder.appendingPathComponent("W.jpg")
        let file = try XCTUnwrap(viewer.pipeline.files.first { $0.name == "W.jpg" })
        XCTAssertEqual(picks(viewer).marks(of: file).rating, 3)
        XCTAssertEqual(tags([urls[1], renamed]), [["Pick", "★★★★★"], ["Kim", "Pick", "Lee", "★★★"]])
        // The Trash, the name, the mark by hand, the batch.
        for _ in 0..<4 {
            viewer.perform(.undo)
            settle(viewer)
        }
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 5 photos")
        XCTAssertEqual(tags([1, 2, 4, 6, 7].map { urls[$0] }),
                       [["Pick"], ["Kim", "Pick", "Lee"], ["Pick"], ["Kim", "Pick", "Lee"], ["Pick"]])
    }

    /// Tags another app set on a photo that is not in the batch, seen while it runs, show with the batch's, also when a read of
    /// the folder that began before them lands in between.
    func testATagSeenWhileItRunsShowsAtItsEnd() throws {
        let (viewer, urls, _) = try openPicks(at: 1)
        let hold = holdMarks(of: "img04.jpg"), reads = HeldReads(viewer)
        writeImage(folder.appendingPathComponent("img08.jpg"), width: 300, height: 200, gray: 0.5)
        XCTAssertTrue(spin(20) { viewer.rescanFolder(); return viewer.pipeline.files.count == 9 && self.picks(viewer).isReading })
        viewer.perform(.batch(.picks, .rate(3)))
        reach(hold)
        try FileOperations.write(FileOperations.Tags(names: ["Reject"]), to: urls[5])
        viewer.tagCacheLimit = 0  // what is known of its neighbours is forgotten at the next one
        for name in ["img05.jpg", "img00.jpg"] {
            show(viewer, name)
            XCTAssertTrue(spin(20) { (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true })
        }
        XCTAssertEqual(picks(viewer).rejectCount, 0)
        reads.release()
        XCTAssertTrue(spin(20) { !self.picks(viewer).isReading })
        hold.release()
        settle(viewer)
        XCTAssertEqual(picks(viewer).rejectCount, 1)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 5)
    }

    /// A filter, or the picks-only view, begun before the marks a batch wrote are read goes by them once they are: until then it
    /// does not say that no photo has them, nor how many it keeps, and a step does not end it.
    func testAFilterBegunWhileTheMarksAreReadWaitsForThem() throws {
        let (viewer, urls, picked) = try openPicks(at: 1, red: [3, 5])
        /// Runs `batch`, whose marks are not read yet as it ends.
        func run(_ batch: Action, _ text: String, line: UInt = #line) -> HeldReads {
            let reads = HeldReads(viewer)
            viewer.perform(batch)
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, line: line)
            XCTAssertEqual(toastText(viewer), text, line: line)
            return reads
        }
        func value() -> String? { (property(viewer, "viewerView") as ViewerView?)?.accessibilityValue() as? String }
        let picks = picked.map(\.lastPathComponent)
        var reads = run(.batch(.picks, .label("blue")), "Label Blue on 5 picks · ⌘Z")
        XCTAssertEqual(toastAfter(viewer, .filter("same")), "Still reading the folder's tags: try again in a moment")
        XCTAssertEqual(toastAfter(viewer, .filter("label:blue")), "Filter: Blue (reading the tags…)")
        XCTAssertEqual(names(viewer), ["img01.jpg"])
        XCTAssertTrue(parts(viewer).contains("Blue …"), "\(parts(viewer))")
        viewer.perform(.next)
        XCTAssertEqual(names(viewer), ["img01.jpg"], "the step ended the filter")
        reads.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), picks)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertTrue(parts(viewer).contains("Blue 1/5"), "\(parts(viewer))")
        viewer.perform(.filter("none"))

        // Picks by the marks before, and no picks by the new ones; then the other way round.
        reads = run(.batch(.picks, .flag("reject")), "Reject on 5 picks · ⌘Z")
        XCTAssertEqual(toastAfter(viewer, .picksOnly), "Picks only (reading the tags…)")
        XCTAssertTrue(parts(viewer).contains("Picks 1/…"), "\(parts(viewer))")
        XCTAssertEqual(value()?.hasPrefix("1 of an unknown number of picks"), true, value() ?? "-")
        reads.release()
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "No picks in this folder")
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        reads = run(.undo, "Undo: Tags of 5 photos")
        XCTAssertEqual(toastAfter(viewer, .picksOnly), "Picks only (reading the tags…)")
        XCTAssertEqual(names(viewer), ["img01.jpg"])
        reads.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), picks)
        XCTAssertTrue(parts(viewer).contains("Picks 1/5"), "\(parts(viewer))")
    }

    /// An undo pressed before the marks of a batch are read takes them back in one change too: a read that finds some of them
    /// undone and some not is left out, that of the batch's end and that of a photo that came meanwhile.
    func testAnUndoPressedWhileTheMarksAreReadShowsNothingHalfway() throws {
        let (viewer, _, _) = try openPicks(at: 1, red: Set(1..<8))
        viewer.perform(.filter("label:red"))
        let red = names(viewer)
        XCTAssertEqual(red.count, 7)
        let reads = HeldReads(viewer)
        viewer.perform(.batch(.filtered, .label("blue")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        drainMainQueue()  // the read waits in its queue
        let hold = holdMarks(of: "img04.jpg")
        viewer.perform(.undo)
        reach(hold)
        reads.release()
        reads.wait()
        drainMainQueue()
        XCTAssertEqual(names(viewer), red)
        writeImage(folder.appendingPathComponent("img08.jpg"), width: 300, height: 200, gray: 0.5)
        XCTAssertTrue(spin(20) {
            viewer.rescanFolder()
            return (self.property(viewer, "picksListing") as [ImageFile]?)?.count == 9 && !self.picks(viewer).isReading
        })
        XCTAssertEqual(names(viewer), red)
        let revision = viewer.pipeline.filesRevision
        hold.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), red)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision)
        XCTAssertEqual(toastAfter(viewer, .batch(.filtered, .label("red"))), "Setting Label Red on 7 photos…")
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "7 photos had Label Red already")
    }

    /// A photo that comes into the folder while a batch, or its undo, runs has the folder read: the marks set so far are not in
    /// it, nor are those of the photos stepped to meanwhile.
    func testAReadOfTheFolderMeanwhileLeavesTheMarksToTheEnd() throws {
        let (viewer, _, _) = try openPicks()
        for (step, action) in [Action.batch(.picks, .rate(3)), .undo].enumerated() {
            let before = picks(viewer).ratedCount(atLeast: 3), hold = holdMarks(of: "img04.jpg")
            viewer.perform(action)
            reach(hold)
            show(viewer, "img02.jpg")
            readTags(viewer)
            writeImage(folder.appendingPathComponent("img1\(step).jpg"), width: 300, height: 200, gray: 0.5)
            XCTAssertTrue(spin(20) {
                viewer.rescanFolder()
                return (self.property(viewer, "picksListing") as [ImageFile]?)?.count == 9 + step && !self.picks(viewer).isReading
            })
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), before, action.id)
            hold.release()
            settle(viewer)
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 5 - before, action.id)
        }
    }

    /// The lines of the photos passed before the batch, which are kept for a step back, are not shown again: a label moves no
    /// count of theirs. Nor are those of its undo.
    func testAStepBackShowsTheNewMarksAtOnce() throws {
        let (viewer, _, picked) = try openPicks()
        let red = FileTags.labelNames[6]
        /// Steps by `action` to photo `name`, whose tags were read ahead; whether its line says Red in the step's own turn.
        func steps(_ action: Action, to name: String, line: UInt = #line) -> Bool {
            readTags(viewer, line: line)
            viewer.perform(action)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
            return parts(viewer).contains { $0.contains(red) }
        }
        /// `action` on every photo, once the steps are no skim any more, during which no neighbour's line is made, and nothing of
        /// the last one is left to do: the neighbours' lines are made anew after it, and their tags read for them, with no step
        /// to do it.
        func run(_ action: Action) {
            XCTAssertTrue(spin(30) {
                !viewer.pipeline.isSkimming && (self.property(viewer, "prepareAfterSkim") as DispatchWorkItem?) == nil
            })
            viewer.perform(action)
            settle(viewer)
        }
        let names = names(viewer), isPicked = names.map { picked.map(\.lastPathComponent).contains($0) }
        for k in 1..<8 { XCTAssertFalse(steps(.next, to: names[k])) }
        run(.batch(.picks, .label("red")))
        for k in (0..<7).reversed() { XCTAssertEqual(steps(.previous, to: names[k]), isPicked[k], names[k]) }
        run(.undo)
        for k in 1..<8 { XCTAssertFalse(steps(.next, to: names[k]), names[k]) }
    }

    /// While an undo or a redo changes the marks before they were read once, a read of the folder says nothing of them: a filter
    /// begun then goes on waiting, whatever else that read finds, and one begun after it waits too.
    func testAFilterWaitsForTheMarksOfAnUndoToo() throws {
        let (viewer, _, picked) = try openPicks(at: 1)
        let picks = picked.map(\.lastPathComponent)
        /// Until `name`, a new photo with `tags`, is in the folder and its tags are read, but not the marks of what runs.
        func add(_ name: String, _ tags: [String], line: UInt = #line) throws {
            let made = writeImage(out.appendingPathComponent(name), width: 300, height: 200, gray: 0.5)
            try FileOperations.write(FileOperations.Tags(names: tags), to: made)
            try FileManager.default.moveItem(at: made, to: folder.appendingPathComponent(name))
            XCTAssertTrue(spin(20) {
                viewer.rescanFolder()
                return (self.property(viewer, "picksListing") as [ImageFile]?)?.contains { $0.name == name } == true
                    && !self.picks(viewer).isReading
            }, line: line)
        }
        func ends(line: UInt = #line) { XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, line: line) }
        // Blue, not blue and blue again, before any of it is read.
        var reads = HeldReads(viewer)
        viewer.perform(.batch(.picks, .label("blue")))
        ends()
        viewer.perform(.undo)
        ends()
        var hold = holdMarks(of: "img04.jpg")
        viewer.perform(.redo)
        reach(hold)
        XCTAssertEqual(toastAfter(viewer, .filter("label:blue")), "Filter: Blue (reading the tags…)")
        reads.release()
        try add("img08.jpg", [])
        XCTAssertEqual(names(viewer), ["img01.jpg"])
        XCTAssertTrue(parts(viewer).contains("Blue …"), "\(parts(viewer))")
        viewer.perform(.filter("none"))
        XCTAssertEqual(toastAfter(viewer, .filter("label:blue")), "Filter: Blue (reading the tags…)")
        hold.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), picks)

        // No picks, and picks again; another app's pick comes meanwhile.
        reads = HeldReads(viewer)
        viewer.perform(.batch(.filtered, .flag("none")))
        ends()
        hold = holdMarks(of: "img04.jpg")
        viewer.perform(.undo)
        reach(hold)
        viewer.perform(.filter("none"))
        XCTAssertEqual(toastAfter(viewer, .picksOnly), "Picks only (reading the tags…)")
        reads.release()
        try add("img09.jpg", ["Pick"])
        hold.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), picks + ["img09.jpg"])
    }

    /// A copy of the picks reads their tags itself: the marks a batch has just set are known with it.
    func testACopyReadsTheMarksToo() throws {
        let (viewer, _, picked) = try openPicks()
        let reads = HeldReads(viewer)
        viewer.perform(.batch(.picks, .rate(3)))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        viewer.perform(.copyPicks(out.path))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && !self.picks(viewer).isReading })
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).sorted(), picked.map(\.lastPathComponent))
        viewer.perform(.batch(.picks, .label("red")))
        reads.release()
        settle(viewer)
        XCTAssertEqual(toastText(viewer), "Label Red on 5 picks · ⌘Z")
    }

    /// Before the marks are read a copy does not go by those before them: nothing says that there are no picks, or that no photo
    /// has the label, when a batch has just set them.
    func testACopyDoesNotSayThatThereIsNothingBeforeTheMarksAreRead() throws {
        let urls = writeSequence(3, width: 300, height: 200), wait = "Still reading the folder's tags: try again in a moment"
        for url in urls { try FileOperations.write(FileOperations.Tags(names: ["★"]), to: url) }
        guard !FileOperations.tags(of: urls[0]).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        /// Marks all three; the marks are not read yet as it ends.
        func run(_ action: Action, line: UInt = #line) -> HeldReads {
            let reads = HeldReads(viewer)
            viewer.perform(action)
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, line: line)
            return reads
        }
        viewer.perform(.filter("rating:1"))
        XCTAssertEqual(names(viewer).count, 3)

        var reads = run(.batch(.filtered, .flag("pick")))
        XCTAssertEqual(toastAfter(viewer, .copyPicks(out.path)), wait)
        reads.release()
        settle(viewer)
        viewer.perform(.copyPicks(out.path))
        settle(viewer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).count, 3)

        reads = run(.batch(.picks, .label("blue")))
        viewer.perform(.filter("label:blue"))
        XCTAssertEqual(toastAfter(viewer, .copyFiltered(out.path)), wait)
        reads.release()
        settle(viewer)
        XCTAssertEqual(names(viewer).count, 3)
    }

    /// The photo on screen goes while a filter waits for the marks: it waits on with the photo that takes its place, and keeps
    /// those that have them.
    func testAFilterThatWaitsForTheMarksOutlivesItsPhoto() throws {
        let (viewer, _, picked) = try openPicks(at: 1), reads = HeldReads(viewer)
        viewer.perform(.batch(.picks, .label("blue")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        viewer.perform(.filter("label:blue"))
        XCTAssertEqual(names(viewer), ["img01.jpg"])
        XCTAssertEqual(toastAfter(viewer, .trash), "Moved to Trash · ⌘Z")
        XCTAssertEqual(names(viewer), ["img02.jpg"])
        XCTAssertTrue(parts(viewer).contains("Blue …"), "\(parts(viewer))")
        reads.release()
        settle(viewer)
        XCTAssertEqual(names(viewer), picked.dropFirst().map(\.lastPathComponent))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertTrue(parts(viewer).contains("Blue 1/4"), "\(parts(viewer))")
    }
}
