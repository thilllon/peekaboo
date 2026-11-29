import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The browsed folder changes on disk while it is shown (folder watcher → rescan).
final class FolderRescanTests: ViewerTestCase {
    /// Renaming the image on screen (in Finder) keeps it on screen under its new name.
    func testRenamingTheImageOnScreenKeepsIt() throws {
        let viewer = try makeViewer()
        let urls = ["a", "b", "c", "d"].map {
            writeImage(folder.appendingPathComponent("\($0).jpg"), width: 900, height: 600, gray: 0.5)
        }
        openAndWait(viewer, [urls[1]])
        try FileManager.default.moveItem(at: urls[1], to: folder.appendingPathComponent("z best.jpg"))
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.contains { $0.name == "z best.jpg" } }, "no rescan")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "z best.jpg")
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "z best.jpg" })
    }

    /// The app's own moves and undos come back as folder events (#148): their listing is compared with the browsing set
    /// off the main thread, which finds that the set reflects them, and the main thread takes nothing. No second pass
    /// over the set (comparing it on the main thread cost every keep and reject 7 ms for 5,000 photos), and the
    /// pipeline's set is not set again.
    func testTheAppsOwnChangesComeBackWithoutASecondPassOverTheSet() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        // A shoot's size, which made the comparison cost milliseconds.
        for i in 0..<5_000 {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        openAndWait(viewer, [urls[1]])
        var shares: [Double] = []
        let actions: [(Action, String)] = [(.move("./_keep"), "img02.jpg"), (.undo, "img01.jpg"),
                                           (.move("./_rejects"), "img02.jpg")]
        for (action, shown) in actions {
            let before = viewer.rescanStats
            viewer.perform(action)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, shown)
            let revision = viewer.pipeline.filesRevision
            // Its folder event (debounced 50 ms); the rescan runs on a utility queue, slow to get a core on a loaded CI
            // machine.
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > before.compared }, "\(action.id): no rescan")
            spin(0.3)  // a later event of the same action
            XCTAssertEqual(viewer.rescanStats.changed, before.changed, "\(action.id): the set was replaced again")
            XCTAssertEqual(viewer.pipeline.filesRevision, revision, "\(action.id): the pipeline's set was set again")
            XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "\(action.id): compared on the main thread")
            shares.append(viewer.rescanStats.mainThreadMs)
        }
        XCTAssertEqual(viewer.pipeline.files.count, 5_003)
        print("rescan: the main thread took the app's own changes in", shares.map { String(format: "%.3f ms", $0) })
        // The share counts freeing what the result still holds there: 0.65 ms when it keeps the listing.
        XCTAssertLessThan(shares.min()!, 0.2, "a regression guard: ~0.004 ms on an M4 Pro (debug build), 2 ms when the "
                          + "comparison runs on the main thread")
    }

    /// Another app's change is compared off the main thread too, and the new set taken with the photo on screen kept.
    func testAnotherAppsChangeIsComparedOffTheMainThread() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[2]])
        let before = viewer.rescanStats
        writeImage(folder.appendingPathComponent("img01b.jpg"), width: 900, height: 600, gray: 0.3)
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.contains { $0.name == "img01b.jpg" } }, "no rescan")
        XCTAssertGreaterThan(viewer.rescanStats.changed, before.changed)
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "compared on the main thread")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertEqual(viewer.pipeline.index, 3)
    }

    /// A listing that started before a file action must not put the moved file back into the browsing set.
    func testFileMovedWhileTheFolderIsListedStaysOut() throws {
        let viewer = try makeViewer()
        // Enough entries that a listing takes a while: the window in which the move happens.
        for i in 0..<12_000 {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        let opened = writeImage(folder.appendingPathComponent("x06000.jpg"), width: 900, height: 600, gray: 0.5)
        openAndWait(viewer, [opened])
        let started = Trace.now()
        _ = try FolderScanner.scan(folder)
        let scanSeconds = Trace.ms(since: started) / 1000

        var reinserted: [String] = []
        for attempt in 0..<6 {
            let moved = try XCTUnwrap(viewer.pipeline.currentFile)
            // A change in the folder starts a (debounced) rescan, and the image is moved away while it lists.
            FileManager.default.createFile(atPath: folder.appendingPathComponent("new\(attempt).jpg").path, contents: nil)
            spin(0.05 + 0.4 * scanSeconds)
            viewer.perform(.move("./_keep"))
            XCTAssertFalse(viewer.pipeline.files.contains(moved), "the move did not remove \(moved.name)")
            // Until the rescans settle, the moved file must never be listed again.
            let deadline = Date().addingTimeInterval(max(0.8, 6 * scanSeconds))
            while Date() < deadline {
                if viewer.pipeline.files.contains(moved) {
                    reinserted.append(moved.name)
                    break
                }
                spin(0.003)
            }
        }
        XCTAssertEqual(reinserted, [], "moved files came back into the browsing set")
    }
}
