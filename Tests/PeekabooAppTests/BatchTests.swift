import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The batch runner (#124), on a headless viewer: `batch.picks:<action>` and `batch.filtered:<action>` run a file action or
/// an `exec:` template on every pick, or every photo the filter keeps, in the background with progress toasts and a
/// summary. Esc stops it before its next photo; a trash or a move is one undo; what the commands write into the folder
/// is listed once, at the end. The commands are harmless ones in the test's folder, the Trash is a folder of the test's,
/// and no app is ever opened.
final class BatchTests: ViewerTestCase {
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Flag `urls` Pick (and label them, when `label`), as the actions do; skips the test where the volume stores no tags.
    private func mark(_ urls: [URL], label: String? = nil) throws {
        for url in urls {
            var tags = FileOperations.flag("pick", in: FileOperations.tags(of: url))
            if let label { tags = FileOperations.label(label, in: tags, labelNames: NSWorkspace.shared.fileLabels) }
            try FileOperations.write(tags, to: url)
        }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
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

    /// Run `action` and wait until it has ended and the listing it asks for at its end has been compared. `meanwhile` runs
    /// right after the action, before the batch can end.
    private func runBatch(_ viewer: ViewerWindowController, _ action: Action, meanwhile: () -> Void = {},
                          line: UInt = #line) {
        let compared = viewer.rescanStats.compared
        viewer.perform(action)
        meanwhile()
        XCTAssertTrue(spin(60) { !viewer.isRunningFileOperation }, "\(action.id) did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after \(action.id)", line: line)
    }

    /// Eight photos, 1, 2, 4, 6 and 7 picked; open on 0, tags read.
    private func openPicks(_ viewer: ViewerWindowController, label: String? = nil) throws -> [URL] {
        let urls = writeSequence(8, width: 300, height: 200)
        try mark([1, 2, 4, 6, 7].map { urls[$0] }, label: label)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        return urls
    }

    /// An `exec:` on the picks runs once per pick, in their order, `{index}` and `{count}` counting among them. Its
    /// outputs land in the folder browsed while it runs, a file every 50 ms: the rescans wait for its end, which lists the
    /// folder once and brings them all in (gate 2), where each output would have listed it again.
    func testExecOnThePicksRunsOncePerPickAndListsTheFolderOnce() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let template = "cp {path} {dir}/out-{index}of{count}-{name}; sleep 0.05"
        let compared = viewer.rescanStats.compared
        runBatch(viewer, .batch(.picks, .exec(template))) {
            // A long command shows its first 47 characters.
            XCTAssertEqual(toastText(viewer), "Running cp {path} {dir}/out-{index}of{count}-{name}; sl… on 5 picks…")
        }
        XCTAssertEqual(toastText(viewer), "Ran cp {path} {dir}/out-{index}of{count}-{name}; sl… on 5 picks")
        XCTAssertEqual(listing(folder).filter { $0.hasPrefix("out-") },
                       ["out-1of5-img01.jpg", "out-2of5-img02.jpg", "out-3of5-img04.jpg", "out-4of5-img06.jpg",
                        "out-5of5-img07.jpg"])
        // The outputs' late folder events may list it once more, never once per output.
        spin(0.5)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 2, "the outputs listed the folder each")
        XCTAssertEqual(viewer.pipeline.files.count, 13, "the end's listing brought the outputs in")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
    }

    /// A command that fails on some photos says so by name in the summary; the others ran.
    func testAFailingExecIsNamedInTheSummary() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        runBatch(viewer, .batch(.picks, .exec("[ {stem} != img04 ] || ! echo nope >&2")))
        XCTAssertEqual(toastText(viewer), "Ran [ {stem} != img04 ] || ! echo nope >&2 on 4 of 5 picks · 1 failed: img04.jpg: nope")
    }

    /// Esc stops a batch before its next photo, and does nothing else (the window stays open); the summary says how many
    /// it left.
    func testEscStopsTheBatchBeforeItsNextPhoto() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let template = "touch {dir}/../ran-{index}; sleep 0.3"
        runBatch(viewer, .batch(.picks, .exec(template))) {
            XCTAssertTrue(spin(5) { FileManager.default.fileExists(atPath: self.root.appendingPathComponent("ran-1").path) })
            viewer.perform(.escape)
            XCTAssertEqual(toastText(viewer), "Stopping…")
        }
        let ran = listing(root).filter { $0.hasPrefix("ran-") }.count
        XCTAssertLessThan(ran, 5)
        XCTAssertEqual(toastText(viewer), "Ran \(template) on \(ran) of 5 picks · stopped: \(5 - ran) not run")
        XCTAssertEqual(viewer.window?.isVisible, true, "Esc only stopped the batch")
        viewer.perform(.escape)
        XCTAssertNotEqual(toastText(viewer), "Stopping…", "nothing runs any more: Esc is Esc again")
    }

    /// A trash of the picks asks first, naming how many, then takes them out of the browsing set at once; one undo puts
    /// them all back.
    func testTrashingThePicksAsksThenOneUndoPutsThemBack() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        var asked: [String] = []
        viewer.confirm = { message, information, button in
            asked.append("\(message) | \(information) | \(button)")
            return false
        }
        viewer.perform(.batch(.picks, .trash))
        XCTAssertEqual(asked, ["Move 5 picks to the Trash? | Every photo of this folder flagged Pick goes to the Trash. "
                               + "Undo (⌘Z) puts them all back. | Move to Trash"])
        XCTAssertEqual(viewer.pipeline.files.count, 8, "no: nothing changes")

        viewer.confirm = { _, _, _ in true }
        runBatch(viewer, .batch(.picks, .trash)) {
            XCTAssertEqual(names(viewer), ["img00.jpg", "img03.jpg", "img05.jpg"])
            XCTAssertEqual(toastText(viewer), "Moving 5 picks to the Trash…")
        }
        XCTAssertEqual(toastText(viewer), "Moved 5 picks to the Trash · ⌘Z")
        XCTAssertEqual(listing(trash), [1, 2, 4, 6, 7].map { urls[$0].lastPathComponent })

        runBatch(viewer, .undo)
        XCTAssertEqual(listing(folder).count, 8)
        XCTAssertEqual(viewer.pipeline.files.count, 8)
    }

    /// A move of the photos the filter keeps goes to the target folder, one undo; a copy is the filter's copy; an open
    /// with hands every photo to the app at once.
    func testMoveCopyAndOpenTheFilteredPhotos() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6, width: 300, height: 200)
        try mark([urls[1], urls[3]], label: "yellow")
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)

        viewer.perform(.batch(.filtered, .trash))
        XCTAssertEqual(toastText(viewer), "No filter on: View › Filter chooses one")
        XCTAssertFalse(viewer.canPerform(.batch(.filtered, .trash), plainKeyEquivalent: false, keyWindow: nil))
        viewer.perform(.filter("label:yellow"))
        XCTAssertTrue(viewer.canPerform(.batch(.filtered, .trash), plainKeyEquivalent: false, keyWindow: nil))

        var opened: [([String], String)] = []
        viewer.openedInApp = { urls, app in opened.append((urls.map(\.lastPathComponent), app.lastPathComponent)) }
        viewer.perform(.batch(.filtered, .openWith("/System/Applications/Preview.app")))
        XCTAssertEqual(opened.map(\.0), [["img01.jpg", "img03.jpg"]])
        XCTAssertEqual(opened.map(\.1), ["Preview.app"])
        XCTAssertEqual(toastText(viewer), "Opening 2 photos in Preview")

        let copies = root.appendingPathComponent("copies")
        viewer.perform(.batch(.filtered, .copy(copies.path)))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Copied 2 photos to copies · ⌘Z")
        XCTAssertEqual(listing(copies), ["img01.jpg", "img03.jpg"])

        let out = root.appendingPathComponent("out")
        runBatch(viewer, .batch(.filtered, .move(out.path)))
        XCTAssertEqual(toastText(viewer), "Moved 2 photos to out (new folder) · ⌘Z")
        XCTAssertEqual(listing(out), ["img01.jpg", "img03.jpg"])
        XCTAssertEqual(listing(folder), ["img00.jpg", "img02.jpg", "img04.jpg", "img05.jpg"])
        runBatch(viewer, .undo)
        XCTAssertEqual(listing(out), [])
        XCTAssertEqual(listing(folder).count, 6)
    }

    /// With no picks, nothing runs.
    func testNoPicksRunsNothing() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 300, height: 200)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.batch(.picks, .exec("touch {dir}/../never")))
        XCTAssertEqual(toastText(viewer), "No picks: P picks the photo on screen")
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("never").path))
    }
}
