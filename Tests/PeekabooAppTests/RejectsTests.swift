import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Every reject at once (#109), on a headless viewer: `file.trash_rejects` asks first, naming how many, then takes the
/// rejects out of the browsing set in one change of it; `file.move_rejects:<target>` moves them to a slot (a relative one
/// next to each photo). The files go in the background, the folder's rescans wait for the end, and one undo puts them
/// all back. The Trash is a folder of the test's (`FileOperations.trashFolder`): no test fills the user's.
final class RejectsTests: ViewerTestCase {
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Flag `urls` Reject on disk, as `meta.flag:reject` does; skips the test where the volume stores no Finder tags.
    private func reject(_ urls: [URL]) throws {
        for url in urls { try FileOperations.write(FileOperations.Tags(names: [FileOperations.rejectTag]), to: url) }
        guard urls.allSatisfy(FileOperations.isRejected) else { throw XCTSkip("volume does not store Finder tags") }
    }

    /// Until the folder's tags are read.
    private func waitForTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }
        XCTAssertTrue(read, "the folder's tags were not read", line: line)
    }

    private func rejectCount(_ viewer: ViewerWindowController) -> Int {
        let picks: PickSet? = property(viewer, "picks")
        return picks?.rejectCount ?? -1
    }

    /// Run `action` (a batch, its undo or redo) and wait until it has ended and the listing it asks for at its end has
    /// been compared (none runs before: counted from the action on), so that what the set shows is what the folder holds.
    /// `meanwhile` runs right after the action, before the batch can end.
    private func runBatch(_ viewer: ViewerWindowController, _ action: Action, meanwhile: () -> Void = {},
                          line: UInt = #line) {
        let compared = viewer.rescanStats.compared
        viewer.perform(action)
        meanwhile()
        XCTAssertTrue(spin(60) { !viewer.isRunningFileOperation }, "\(action.id) did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after \(action.id)", line: line)
        // The folder events of its last files may list the folder once more.
        spin(0.2)
    }

    /// The confirmation's questions, answered `answer`.
    private func answering(_ viewer: ViewerWindowController, _ answer: Bool) -> () -> [String] {
        var asked: [String] = []
        viewer.confirm = { message, information, button in
            asked.append("\(message) | \(information) | \(button)")
            return answer
        }
        return { asked }
    }

    /// ⇧⌘⌫ asks first, naming how many rejects; no leaves everything as it is. Yes takes every reject out of the browsing
    /// set at once (one change of the pipeline's set), the photo on screen giving way to the next one, and the counter
    /// drops them; the files go to the Trash in the background, and the listing at the end changes nothing. One undo puts
    /// them all back (in the listing at its end, with their flags); a redo trashes them again, and so on.
    func testTrashingEveryRejectAsksThenTakesThemOutAtOnceAndOneUndoPutsThemBack() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12)
        let rejects = [1, 2, 5, 8, 11].map { urls[$0] }
        try reject(rejects)
        openAndWait(viewer, [urls[2]])
        waitForTags(viewer)
        XCTAssertEqual(rejectCount(viewer), 5)
        XCTAssertTrue(hudLine(viewer).contains("✗ 5"), hudLine(viewer))

        var asked = answering(viewer, false)
        viewer.perform(.trashRejects)
        XCTAssertEqual(asked(), ["Move 5 rejects to the Trash? | Every photo of this folder flagged Reject goes to the Trash. "
                                 + "Undo (⌘Z) puts them all back. | Move to Trash"])
        XCTAssertEqual(viewer.pipeline.files.count, 12, "no: nothing changes")
        XCTAssertFalse(viewer.isRunningFileOperation)

        asked = answering(viewer, true)
        let revision = viewer.pipeline.filesRevision
        runBatch(viewer, .trashRejects) {
            XCTAssertEqual(asked().count, 1)
            // At once, in one change of the set: the rejects are out, the photo on screen gave way to the next one.
            XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1)
            XCTAssertEqual(names(viewer), ["img00.jpg", "img03.jpg", "img04.jpg", "img06.jpg", "img07.jpg", "img09.jpg",
                                           "img10.jpg"])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
            XCTAssertEqual(rejectCount(viewer), 0)
            XCTAssertFalse(hudLine(viewer).contains("✗"), hudLine(viewer))
            XCTAssertEqual(toastText(viewer), "Moving 5 rejects to the Trash…")
        }
        XCTAssertEqual(toastText(viewer), "Moved 5 rejects to the Trash · ⌘Z")
        XCTAssertEqual(listing(trash), rejects.map(\.lastPathComponent))
        XCTAssertEqual(listing(folder).count, 7)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1, "the listing at the end found the set as it was")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)

        runBatch(viewer, .undo) { XCTAssertEqual(toastText(viewer), "Undo: moving 5 photos back…") }
        XCTAssertEqual(toastText(viewer), "Undo: Move 5 photos to the Trash")
        XCTAssertEqual(listing(folder).count, 12)
        XCTAssertEqual(listing(trash), [])
        XCTAssertEqual(viewer.pipeline.files.count, 12, "the listing brought them back")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg", "the photo on screen stays")
        XCTAssertTrue(spin(10) { self.rejectCount(viewer) == 5 }, "their flags were not read again: \(rejectCount(viewer))")
        XCTAssertTrue(rejects.allSatisfy(FileOperations.isRejected))

        runBatch(viewer, .redo) {
            XCTAssertEqual(toastText(viewer), "Redo: moving 5 photos to the Trash…")
            XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 7 }, "a redo takes them out as it begins too")
            XCTAssertEqual(rejectCount(viewer), 0)
        }
        XCTAssertEqual(toastText(viewer), "Redo: Move 5 photos to the Trash")
        XCTAssertEqual(listing(trash).count, 5)
        runBatch(viewer, .undo)
        XCTAssertEqual(listing(folder).count, 12)
    }

    /// A relative slot is a folder next to each photo, as a move of that photo alone: the rejects of each folder of a tree
    /// go to its own `_rejects`, which the tree leaves out (the photos there are not photos to cull). No question is asked
    /// (they only move). One undo brings them all back to their folders. The same slot chosen in the picker (`ask`, File ›
    /// Move All Rejects to…) does the same, rather than putting every reject next to the photo on screen.
    func testMovingEveryRejectToARelativeSlotPutsEachNextToItsPhoto() throws {
        let viewer = try makeViewer(toml: "[slots]\nrejects = \"./_rejects\"\n")
        let asked = answering(viewer, true)
        let a = writeSequence(4, in: folder.appendingPathComponent("A"), prefix: "a")
        let b = writeSequence(4, in: folder.appendingPathComponent("B"), prefix: "b")
        try reject([a[0], a[3], b[1]])
        viewer.open([folder])
        XCTAssertTrue(spin(30) { self.names(viewer).count == 8 && !viewer.isListingTree && !viewer.isListingPendingForTests })
        waitForTags(viewer)
        runBatch(viewer, .moveRejects("rejects")) {
            XCTAssertEqual(asked(), [], "a move asks nothing")
            XCTAssertEqual(names(viewer), ["a01.jpg", "a02.jpg", "b00.jpg", "b02.jpg", "b03.jpg"])
        }
        XCTAssertEqual(toastText(viewer), "Moved 3 rejects to _rejects · ⌘Z")
        XCTAssertEqual(listing(folder.appendingPathComponent("A/_rejects")), ["a00.jpg", "a03.jpg"])
        XCTAssertEqual(listing(folder.appendingPathComponent("B/_rejects")), ["b01.jpg"])
        XCTAssertEqual(names(viewer), ["a01.jpg", "a02.jpg", "b00.jpg", "b02.jpg", "b03.jpg"], "the tree leaves _rejects out")

        runBatch(viewer, .undo)
        XCTAssertEqual(listing(folder.appendingPathComponent("A")), ["_rejects", "a00.jpg", "a01.jpg", "a02.jpg", "a03.jpg"])
        XCTAssertEqual(listing(folder.appendingPathComponent("B/_rejects")), [])
        XCTAssertEqual(names(viewer).count, 8)
        XCTAssertTrue(spin(10) { self.rejectCount(viewer) == 3 }, "\(rejectCount(viewer)) rejects")

        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        var menus: [String] = []
        actions.pickDestination = { menu in
            menus.append(menu.title)
            return menu.items.first { $0.title.hasPrefix("rejects ") }?.tag
        }
        runBatch(viewer, .moveRejects("ask"))
        XCTAssertEqual(menus, ["Move 3 Rejects to…"])
        XCTAssertEqual(toastText(viewer), "Moved 3 rejects to _rejects · ⌘Z")
        XCTAssertEqual(listing(folder.appendingPathComponent("A/_rejects")), ["a00.jpg", "a03.jpg"])
        XCTAssertEqual(listing(folder.appendingPathComponent("B/_rejects")), ["b01.jpg"])
    }

    /// The rejects are those the viewer knows, each moved only while it is still flagged Reject: one that another app
    /// unflagged since the folder's read (a tag change raises no folder event) stays where it is and comes back with the
    /// listing at the end; one that cannot move (locked) is named in the summary and comes back too. Undo puts back the
    /// others.
    func testAPhotoNoLongerFlaggedOrThatCannotMoveStaysAndComesBack() throws {
        let viewer = try makeViewer()
        _ = answering(viewer, true)
        let urls = writeSequence(8)
        try reject([urls[1], urls[3], urls[4], urls[6]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        try FileOperations.write(FileOperations.Tags(), to: urls[3])
        XCTAssertEqual(lchflags(urls[4].path, UInt32(UF_IMMUTABLE)), 0)
        defer { lchflags(urls[4].path, 0) }
        runBatch(viewer, .trashRejects) { XCTAssertEqual(viewer.pipeline.files.count, 4) }
        XCTAssertEqual(toastText(viewer), "Moved 2 of 4 rejects to the Trash · 1 no longer flagged Reject, left as it is · "
                       + "1 failed: Cannot move img04.jpg to the Trash: Operation not permitted (it is locked) · ⌘Z")
        XCTAssertEqual(listing(trash), ["img01.jpg", "img06.jpg"])
        XCTAssertEqual(names(viewer), ["img00.jpg", "img02.jpg", "img03.jpg", "img04.jpg", "img05.jpg", "img07.jpg"])
        XCTAssertTrue(spin(10) { self.rejectCount(viewer) == 1 }, "the locked reject counts again: \(rejectCount(viewer))")
        runBatch(viewer, .undo)
        XCTAssertEqual(listing(folder).count, 8)
    }

    /// Several files opened together (#91) are no folder that a listing shows again: the batch's end looks at each of
    /// those it left in place (an unflagged reject comes back), and one undo brings every photo back into the set, with
    /// its flag; a redo takes them out again.
    func testInASetOfFilesOpenedTogetherWhatStaysOrComesBackJoinsTheSet() throws {
        let viewer = try makeViewer()
        _ = answering(viewer, true)
        let urls = writeSequence(6)
        try reject([urls[1], urls[3], urls[4]])
        viewer.open(urls)
        XCTAssertTrue(spin(10) { self.names(viewer).count == 6 && !viewer.isListingPendingForTests }, "\(names(viewer))")
        waitForTags(viewer)
        XCTAssertEqual(rejectCount(viewer), 3)
        try FileOperations.write(FileOperations.Tags(), to: urls[4])
        runBatch(viewer, .trashRejects) { XCTAssertEqual(viewer.pipeline.files.count, 3) }
        XCTAssertEqual(toastText(viewer), "Moved 2 of 3 rejects to the Trash · 1 no longer flagged Reject, left as it is · ⌘Z")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img02.jpg", "img04.jpg", "img05.jpg"], "the unflagged one is back")
        XCTAssertEqual(rejectCount(viewer), 0)

        runBatch(viewer, .undo)
        XCTAssertEqual(listing(folder).count, 6)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "every photo is back")
        XCTAssertTrue(spin(10) { self.rejectCount(viewer) == 2 }, "\(rejectCount(viewer)) rejects")
        // Every file went again: nothing to look at (no folder to list either).
        viewer.perform(.redo)
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "the redo did not end")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img02.jpg", "img04.jpg", "img05.jpg"])
        XCTAssertEqual(listing(trash), ["img01.jpg", "img03.jpg"])
    }

    /// A photo trashed (or flagged) while a batch runs came after it: the first ⌘Z after the batch undoes that, the next
    /// one the batch (its change joins the undo stack as it ends, below what was recorded meanwhile).
    func testAChangeMadeWhileABatchRunsIsUndoneFirst() throws {
        FileOperations.movesByCopying = true
        FileOperations.afterCopyingForMove = { _ in usleep(80_000) }
        defer {
            FileOperations.movesByCopying = false
            FileOperations.afterCopyingForMove = nil
        }
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        try reject([urls[1], urls[2], urls[4], urls[6]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        runBatch(viewer, .moveRejects("./_rejects")) {
            XCTAssertTrue(viewer.isRunningFileOperation)
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z")
        }
        XCTAssertEqual(names(viewer), ["img03.jpg", "img05.jpg", "img07.jpg"])
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo: Move to Trash")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img03.jpg", "img05.jpg", "img07.jpg"])
        runBatch(viewer, .undo) { XCTAssertEqual(toastText(viewer), "Undo: moving 4 photos back…") }
        XCTAssertEqual(listing(folder.appendingPathComponent("_rejects")), [])
        XCTAssertTrue(spin(10) { self.names(viewer).count == 8 }, "\(names(viewer))")
    }

    /// The photo on screen stays (it is no reject) after a look at it longer than the prefetch horizon (2.5 s): its new
    /// neighbours after the batch, and after its undo, are prefetched as after a key press, so that → finds the next
    /// photo sharp. At once: neither waits until the folder is quiet, as an import does.
    func testAfterALongLookTheBatchAndItsUndoPrefetchTheNextPhoto() throws {
        let viewer = try makeViewer()
        var config = viewer.pipeline.config
        config.tuning.quietMs = 60_000
        viewer.pipeline.updateConfig(config)
        _ = answering(viewer, true)
        let urls = writeSequence(40)
        try reject(urls.indices.filter { $0 % 5 != 0 }.map { urls[$0] })
        openAndWait(viewer, [urls[5]])
        waitForTags(viewer)
        spin(3)
        runBatch(viewer, .trashRejects)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img05.jpg")
        let next = viewer.pipeline.files[viewer.pipeline.index + 1]
        XCTAssertEqual(next.name, "img10.jpg")
        XCTAssertTrue(spin(2) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "img10 was not prefetched")
        viewer.perform(.last)  // the photos that come back next to this one were never decoded
        spin(3)
        runBatch(viewer, .undo)
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 40 }, "\(viewer.pipeline.files.count) files")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img35.jpg")
        let back = viewer.pipeline.files[viewer.pipeline.index + 1]
        XCTAssertEqual(back.name, "img36.jpg")
        XCTAssertTrue(spin(2) { viewer.pipeline.cachedTiers(for: back).contains(.screen) }, "img36 was not prefetched")
    }

    /// The Rejects filter begun on a photo that is no reject keeps that photo until the user moves on: with every reject
    /// gone, it keeps nothing else, and ends too (every photo again, on that photo).
    func testTheRejectsFilterBegunOnAnotherPhotoEndsWithTheRejects() throws {
        let viewer = try makeViewer()
        _ = answering(viewer, true)
        let urls = writeSequence(5)
        try reject([urls[2], urls[3]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.filter("rejects"))
        XCTAssertEqual(names(viewer), ["img00.jpg", "img02.jpg", "img03.jpg"])
        runBatch(viewer, .trashRejects) {
            XCTAssertEqual(viewer.menuState(for: .filter("rejects")), .off, "the filter ended")
            XCTAssertEqual(toastText(viewer), "Moving 2 rejects to the Trash… · nothing left in Rejects")
            XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img04.jpg"])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        }
        runBatch(viewer, .undo)
        XCTAssertEqual(names(viewer).count, 5)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
    }

    /// With the Rejects filter on, every reject trashed empties the filtered set: every photo again. Undo brings them
    /// back among every photo. Another batch, an undo or a redo waits while a batch runs (its change joins the undo stack
    /// once it is done), and so does another batch while its undo runs.
    func testTheRejectsFilterEndsAndEverythingElseWaitsForTheBatch() throws {
        let viewer = try makeViewer()
        _ = answering(viewer, true)
        let urls = writeSequence(6)
        try reject([urls[2], urls[3]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.filter("rejects"))
        XCTAssertEqual(names(viewer), ["img00.jpg", "img02.jpg", "img03.jpg"], "the photo on screen stays until the user moves on")
        viewer.perform(.next)
        XCTAssertEqual(names(viewer), ["img02.jpg", "img03.jpg"])
        runBatch(viewer, .trashRejects) {
            XCTAssertEqual(viewer.menuState(for: .filter("rejects")), .off, "the filter ended")
            XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img04.jpg", "img05.jpg"])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
            XCTAssertEqual(toastText(viewer), "Moving 2 rejects to the Trash… · nothing left in Rejects")
            // In the same turn, before the batch can end: it is running.
            let busy = "Still moving the rejects to the Trash: wait for it to finish"
            for action in [Action.undo, .redo, .moveRejects("./_rejects"), .copyPicks("./_picks")] {
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer), busy, action.id)
            }
        }
        runBatch(viewer, .undo) {
            XCTAssertEqual(toastText(viewer), "Undo: moving 2 photos back…")
            for action in [Action.redo, .trashRejects, .moveRejects("./_rejects"), .copyPicks("./_picks")] {
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish", action.id)
            }
        }
        XCTAssertEqual(names(viewer).count, 6)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
    }

    /// The folder is not listed halfway through a batch, nor through its undo or redo, even when its files go slowly (to a
    /// card, say: here 80 ms each, wider apart than the folder watcher's debounce): such a listing would bring back the
    /// rejects not moved yet, and take them out again at the next one. One listing at the end, which changes nothing. A
    /// redo takes the rejects out of the set as it begins, as the batch did, long before its files have moved.
    func testTheFolderIsNotListedHalfwayThroughASlowBatch() throws {
        FileOperations.movesByCopying = true
        let held = Locked(false)
        FileOperations.afterCopyingForMove = { _ in repeat { usleep(80_000) } while held.value }
        defer {
            held.mutate { $0 = false }
            FileOperations.movesByCopying = false
            FileOperations.afterCopyingForMove = nil
        }
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        try reject([urls[1], urls[2], urls[4], urls[6]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        let kept = ["img00.jpg", "img03.jpg", "img05.jpg", "img07.jpg"]
        for action in [Action.moveRejects("./_rejects"), .undo, .redo] {
            let compared = viewer.rescanStats.compared
            held.mutate { $0 = action == .redo }
            viewer.perform(action)
            if action == .redo {
                XCTAssertTrue(spin(1) { self.names(viewer) == kept }, "\(names(viewer))")
                XCTAssertTrue(viewer.isRunningFileOperation, "the redo's files are still moving")
                held.mutate { $0 = false }
            }
            var halfway: [String] = []
            XCTAssertTrue(spin(30) {
                // While it runs: no listing, and the set as the batch made it.
                guard viewer.isRunningFileOperation else { return true }
                if viewer.rescanStats.compared != compared || (action != .undo && self.names(viewer) != kept) {
                    halfway.append("\(viewer.rescanStats.compared - compared) listings, \(self.names(viewer))")
                }
                return false
            }, "\(action.id) did not end")
            XCTAssertEqual(halfway, [], "\(action.id): listed halfway")
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after \(action.id)")
            if action == .undo {
                XCTAssertTrue(spin(10) { self.names(viewer).count == 8 }, "\(names(viewer))")
                XCTAssertEqual(listing(folder.appendingPathComponent("_rejects")), [])
            }
        }
        XCTAssertEqual(names(viewer), kept)
        XCTAssertEqual(listing(folder.appendingPathComponent("_rejects")), ["img01.jpg", "img02.jpg", "img04.jpg", "img06.jpg"])
    }

    /// Nothing to do: no rejects, no tags (`[rating] storage = "none"`), or the folder's tags not read yet.
    func testThereIsNothingToTrashWithoutRejects() throws {
        let viewer = try makeViewer()
        let asked = answering(viewer, true)
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.trashRejects)
        XCTAssertEqual(toastText(viewer), "No rejects: X rejects the photo on screen")
        viewer.perform(.moveRejects("./_rejects"))
        XCTAssertEqual(toastText(viewer), "No rejects: X rejects the photo on screen")
        XCTAssertEqual(asked(), [])
        viewer.window?.close()

        let off = try makeViewer(toml: "[rating]\nstorage = \"none\"\n")
        off.confirm = { _, _, _ in XCTFail("asked"); return false }
        try reject([urls[1]])
        openAndWait(off, [urls[0]])
        spin(0.3)
        off.perform(.trashRejects)
        XCTAssertEqual(toastText(off), "Rejects are off ([rating] storage = \"none\")")
        XCTAssertEqual(listing(folder).count, 3)
    }

    /// The batch costs the main thread one pass over the set and one change of it, whatever the number of rejects, where
    /// one at a time cost a `setFiles` each (seconds for 4,000 of 5,000 photos); the files go off the main thread and the
    /// folder's rescans wait for the end, whose listing changes nothing. One undo, whose listing brings them back in one
    /// change of the set.
    func testTheMainThreadTakesThousandsOfRejectsInOneChangeOfTheSet() throws {
        let viewer = try makeViewer()
        _ = answering(viewer, true)
        let shown = writeImage(folder.appendingPathComponent("IMG_0000.jpg"), width: 900, height: 600, gray: 0.5)
        var rejects: [URL] = []
        for i in 1..<5_000 {
            let url = folder.appendingPathComponent(String(format: "IMG_%04d.jpg", i))
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if rejects.count < 4_000, i % 5 != 0 { rejects.append(url) }
        }
        try reject(rejects)
        openAndWait(viewer, [shown])
        waitForTags(viewer)
        XCTAssertEqual(rejectCount(viewer), 4_000)
        let revision = viewer.pipeline.filesRevision
        let compared = viewer.rescanStats.compared
        let changed = viewer.rescanStats.changed
        let started = Trace.now(), startedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        viewer.perform(.trashRejects)
        let ms = Trace.ms(since: started), cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startedCPU) / 1e6
        XCTAssertEqual(viewer.pipeline.files.count, 1_000)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1, "one change of the set")
        var halfway = 0
        XCTAssertTrue(spin(60) {
            guard viewer.isRunningFileOperation else { return true }
            if viewer.rescanStats.compared != compared { halfway += 1 }
            return false
        }, "the batch did not end")
        XCTAssertEqual(halfway, 0, "the folder was listed during the batch")
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after the batch")
        spin(0.3)
        XCTAssertEqual(viewer.rescanStats.changed, changed)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1, "the listing at the end found the set as it was")
        XCTAssertEqual(listing(trash).count, 4_000)
        print(String(format: "rejects: 4000 of 5000 photos left the set in %.2f ms of the main thread", ms))
        // The thread's own time, as others may have the core meanwhile; what it waited, only roughly.
        XCTAssertLessThan(cpuMs, 100, "a regression guard: 9–11 ms on an M4 Pro (debug build; 2.7–3.5 ms release), 20 s one "
                          + "file at a time")
        XCTAssertLessThan(ms, 3_000, "the main thread waited")

        viewer.perform(.undo)
        XCTAssertTrue(spin(60) { !viewer.isRunningFileOperation }, "the undo did not end")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 5_000 }, "\(viewer.pipeline.files.count) files")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 2, "one change of the set")
        XCTAssertEqual(listing(trash), [])
    }

    /// The help overlay, the File menu and the titles name both actions; ⇧⌘⌫ is the key of the first.
    func testTheRejectsActionsShowTheirKey() throws {
        let section = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "Rate, Label & Pick" })
        XCTAssertTrue(section.lines.contains { $0.keys == "⇧⌘⌫" && $0.title == "Move All Rejects to Trash…" }, "\(section.lines)")
        XCTAssertEqual(KeyLabels.menuChord(for: .trashRejects, in: Keymap.default),
                       KeyChord(key: "backspace", modifiers: [.command, .shift]))
        XCTAssertEqual(KeyLabels.title(.moveRejects("ask")), "Move All Rejects to…")
        XCTAssertEqual(KeyLabels.title(.moveRejects("last")), "Move All Rejects to the Last Folder")
        XCTAssertEqual(KeyLabels.title(.moveRejects("rejects")), "Move All Rejects to rejects")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        let trash = try XCTUnwrap(file.items.first { $0.title == "Move All Rejects to Trash…" })
        XCTAssertEqual(trash.keyEquivalent, "\u{8}")
        XCTAssertEqual(trash.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertNotNil(file.items.first { $0.title == "Move All Rejects to…" })
    }
}
