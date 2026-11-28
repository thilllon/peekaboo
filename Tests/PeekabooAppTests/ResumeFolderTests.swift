import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Resuming a cull (#100): a folder opened again starts at the photo last shown in it, if that photo is still there as
/// it was; a file opens as itself. The photo on screen is remembered at a pause, when the window closes, before another
/// folder opens and at quit, never during navigation. The positions live in memory (`ResumeMemory`), never in the
/// defaults.
final class ResumeFolderTests: ViewerTestCase {
    private var memory: ResumeMemory!
    private var store: ResumeStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        memory = ResumeMemory()
    }

    /// A viewer of the next launch: a new store on the test's memory, short pauses.
    private func resumingViewer(toml: String? = nil) throws -> ViewerWindowController {
        store = memory.store()
        let viewer = try makeViewer(toml: toml, resumeStore: store)
        viewer.pauseDelay = 0.2
        viewer.quietTime = 0.1
        return viewer
    }

    /// The next launch: this viewer's window closes (which remembers its photo), and a new viewer opens.
    private func relaunch(_ viewer: ViewerWindowController, toml: String? = nil) throws -> ViewerWindowController {
        viewer.window?.close()
        store.flush()
        spin(0.05)
        return try resumingViewer(toml: toml)
    }

    /// The values written so far, once the writes in flight are done.
    private var writes: [Data] {
        store.flush()
        return memory.writes
    }

    /// The files whose frames `viewer` commits from now on, in order.
    private func recordFrames(_ viewer: ViewerWindowController) -> () -> [String] {
        final class Box { var names: [String] = [] }
        let box = Box()
        viewer.tracksFrames = true
        viewer.onFrameCommitted = { record in
            if let name = record.file?.name, box.names.last != name { box.names.append(name) }
        }
        return { box.names }
    }

    private func go(_ viewer: ViewerWindowController, to name: String, line: UInt = #line) {
        guard let index = viewer.pipeline.files.firstIndex(where: { $0.name == name }) else {
            return XCTFail("no \(name)", line: line)
        }
        viewer.perform(.jump(index - viewer.pipeline.index))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == name && viewer.shownTierForTests != nil }, name, line: line)
    }

    // MARK: Opening

    func testAFolderOpensAgainAtThePhotoItWasLeftOn() throws {
        let viewer = try resumingViewer()
        writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")

        // The next launch: the first frame is the photo the folder was left on, and a toast says where browsing resumed
        // and how to go to the first image.
        let next = try relaunch(viewer)
        XCTAssertEqual(writes.count, 1, "the window's close remembered the photo")
        XCTAssertEqual(memory.position(of: folder)?.name, "img07.jpg")
        let frames = recordFrames(next)
        openAndWait(next, [folder], file: "img07.jpg")
        XCTAssertEqual(frames().first, "img07.jpg", "\(frames())")
        XCTAssertEqual(next.pipeline.index, 7)
        XCTAssertTrue(spin(2) { self.toastText(next) == "Resumed at 8/12 · ⌘↑ goes to the first image" },
                      toastText(next) ?? "no toast")
        XCTAssertEqual(writes.count, 1, "the photo resumed at is the one remembered: nothing to write")
        next.perform(.first)
        XCTAssertEqual(next.pipeline.currentFile?.name, "img00.jpg")
    }

    /// At launch the folder is listed in `open`'s own turn, where the first frame is presented: the set starts at the
    /// photo the folder was left on before anything is decoded.
    func testALaunchWithTheFolderStartsAtThePhotoItWasLeftOn() throws {
        let viewer = try resumingViewer()
        writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img09.jpg")
        let next = try relaunch(viewer)
        let frames = recordFrames(next)
        next.presentsSynchronously = true
        next.open([folder])
        next.presentsSynchronously = false
        XCTAssertEqual(next.pipeline.currentFile?.name, "img09.jpg", "in the open's turn")
        XCTAssertFalse(next.isListingPendingForTests)
        XCTAssertTrue(spin(5) { next.displayedFile?.name == "img09.jpg" })
        XCTAssertEqual(frames().first, "img09.jpg")
    }

    func testAFileOpensAsItself() throws {
        let viewer = try resumingViewer()
        let urls = writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        let next = try relaunch(viewer)
        openAndWait(next, [urls[3]])
        XCTAssertEqual(next.pipeline.index, 3)
        // Browsing from a file is browsing its folder: the folder is left on the photo on screen.
        go(next, to: "img05.jpg")
        let third = try relaunch(next)
        openAndWait(third, [folder], file: "img05.jpg")
    }

    /// Fail safe: a photo that is gone or was edited, or another folder at the path (the folder renamed, a new one made
    /// there with the same file names), opens the folder at its first photo. A photo renamed in its folder is found by
    /// its file ID.
    func testThePhotoMustStillBeThereAsItWas() throws {
        var viewer = try resumingViewer()
        let urls = writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        /// Leave the folder on `name` (then the next launch), let `change` happen, and open the folder again.
        func leave(on name: String, then change: () throws -> Void, opensAt expected: String, line: UInt = #line) throws {
            go(viewer, to: name, line: line)
            viewer = try relaunch(viewer)
            try change()
            openAndWait(viewer, [folder], file: expected, line: line)
        }
        // Renamed: under its new name, the last in Finder order.
        try leave(on: "img04.jpg", then: {
            try FileManager.default.moveItem(at: urls[4], to: folder.appendingPathComponent("wedding-04.jpg"))
        }, opensAt: "wedding-04.jpg")
        XCTAssertEqual(viewer.pipeline.index, 11)
        try leave(on: "img06.jpg", then: { try FileManager.default.removeItem(at: urls[6]) }, opensAt: "img00.jpg")
        try leave(on: "img08.jpg", then: { writeImage(urls[8], width: 1300, height: 700, gray: 0.9) }, opensAt: "img00.jpg")
        let moved = root.appendingPathComponent("images-old", isDirectory: true)
        try leave(on: "img09.jpg", then: {
            try FileManager.default.moveItem(at: folder, to: moved)
            writeSequence(12)
        }, opensAt: "img00.jpg")
        // The folder renamed has another path: it opens at its first photo too.
        openAndWait(viewer, [moved], file: "img00.jpg")
    }

    // MARK: Remembering

    /// The photo on screen is written once it has been there a moment: never while the user steps on, and once for a
    /// run of steps.
    func testThePhotoIsRememberedAtAPauseAndNeverWhileNavigating() throws {
        let viewer = try resumingViewer()
        viewer.quietTime = 1  // far longer than any gap between the steps below (50 ms), also on a loaded machine
        writeSequence(30, width: 400, height: 300)
        openAndWait(viewer, [folder], file: "img00.jpg")
        spin(0.6)
        XCTAssertTrue(writes.isEmpty, "the first photo needs no position")
        for _ in 0..<20 {
            viewer.perform(.next)
            spin(0.05)
        }
        XCTAssertTrue(writes.isEmpty, "written while navigating: \(writes.count)")
        XCTAssertTrue(spin(3) { !self.writes.isEmpty })
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(memory.position(of: folder)?.name, viewer.pipeline.currentFile?.name)
        // Nothing more while the photo stays (a zoom changes no position), nor at the close.
        viewer.perform(.zoomIn)
        spin(0.6)
        viewer.window?.close()
        XCTAssertEqual(writes.count, 1)
    }

    func testLeavingAFolderForAnotherRemembersIt() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(4, in: other, prefix: "o")
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        openAndWait(viewer, [other], file: "o00.jpg")
        openAndWait(viewer, [folder], file: "img05.jpg")
    }

    /// Back on its first photo, a folder needs no position: its own is forgotten.
    func testAFolderLeftOnItsFirstPhotoForgetsItsPosition() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        let next = try relaunch(viewer)
        openAndWait(next, [folder], file: "img05.jpg")
        next.perform(.first)
        let third = try relaunch(next)
        XCTAssertEqual(writes.count, 2)
        XCTAssertNil(memory.position(of: folder))
        openAndWait(third, [folder], file: "img00.jpg")
        spin(0.1)
        XCTAssertNotEqual(toastText(third)?.hasPrefix("Resumed"), true)
    }

    /// The picks-only view left on a pick: the folder opens again on it, among every photo.
    func testThePicksOnlyViewIsLeftOnItsPhoto() throws {
        let viewer = try resumingViewer()
        let urls = writeSequence(20, width: 400, height: 300)
        let ops = FileOperations()
        for url in [urls[3], urls[11], urls[15]] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        guard FileOperations.isPicked(urls[3]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [folder], file: "img00.jpg")
        XCTAssertTrue(spin(10) {
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return listing?.isEmpty == false
        }, "the picks were not read")
        viewer.perform(.picksOnly)
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img11.jpg" })
        let next = try relaunch(viewer)
        openAndWait(next, [folder], file: "img11.jpg")
        XCTAssertFalse(next.isPicksOnly)
        XCTAssertEqual(next.pipeline.files.count, 20)
    }

    // MARK: Not resumed

    func testSeveralFoldersOpenedTogetherNeitherResumeNorRemember() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(4, in: other, prefix: "o")
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        openAndWait(viewer, [folder, other], file: "img00.jpg")
        XCTAssertEqual(writes.count, 1, "leaving the folder remembered it")
        go(viewer, to: "o02.jpg")
        spin(0.6)
        let next = try relaunch(viewer)
        XCTAssertEqual(writes.count, 1, "a set of several folders remembers nothing")
        openAndWait(next, [folder, other], file: "img00.jpg")
        openAndWait(next, [other], file: "o00.jpg")
        openAndWait(next, [folder], file: "img05.jpg")
    }

    /// `[view] resume = false`: every folder opens at its first photo, and nothing is remembered; turned on again, the
    /// positions from before it was off still count.
    func testResumeOffOpensAtTheFirstPhotoAndRemembersNothing() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        let off = try relaunch(viewer, toml: "[view]\nresume = false\n")
        XCTAssertEqual(writes.count, 1)
        openAndWait(off, [folder], file: "img00.jpg")
        go(off, to: "img07.jpg")
        spin(0.6)
        let on = try relaunch(off, toml: "[view]\nresume = true\n")
        XCTAssertEqual(writes.count, 1, "remembered with resume off")
        openAndWait(on, [folder], file: "img05.jpg")
    }

    /// No store (tests that give none, the self-test, scripted runs): a folder always opens at its first photo.
    func testAViewerWithoutAStoreRemembersNothing() throws {
        let viewer = try makeViewer()
        writeSequence(6)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img03.jpg")
        viewer.window?.close()
        spin(0.05)
        openAndWait(viewer, [folder], file: "img00.jpg")
    }
}
