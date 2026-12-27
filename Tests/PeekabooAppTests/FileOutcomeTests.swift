import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// How results of file actions (move, undo, redo) change the browsing set and the image on screen.
final class FileOutcomeTests: ViewerTestCase {
    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    /// Redo of a move of another file than the one on screen keeps the image being viewed.
    func testRedoOfAnotherFilesMoveKeepsTheCurrentImage() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, prefix: "f")
        openAndWait(viewer, [urls[2]])
        viewer.perform(.move("./_keep"))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "f03.jpg")
        viewer.perform(.undo)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "f02.jpg")
        viewer.perform(.jump(5))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "f07.jpg")

        viewer.perform(.redo)
        XCTAssertFalse(names(viewer).contains("f02.jpg"), "redo did not move f02 again")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "f07.jpg", "the viewer jumped away from the image on screen")
    }

    /// Undo of a move made in another folder puts the file back on disk without injecting it into the folder now
    /// being browsed.
    func testUndoAfterOpeningAnotherFolderKeepsItsSet() throws {
        let viewer = try makeViewer()
        let a = writeSequence(3, in: folder.appendingPathComponent("a"), prefix: "a")
        let b = writeSequence(3, in: folder.appendingPathComponent("b"), prefix: "b")
        openAndWait(viewer, [a[1]])
        viewer.perform(.move("./_keep"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a[1].path))
        openAndWait(viewer, [b[0]])
        XCTAssertEqual(names(viewer), ["b00.jpg", "b01.jpg", "b02.jpg"])

        viewer.perform(.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a[1].path), "undo did not restore a01")
        XCTAssertEqual(names(viewer), ["b00.jpg", "b01.jpg", "b02.jpg"], "a file of another folder was injected")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b00.jpg")
    }

    /// A folder of `count` photos on another disk, as far as Peekaboo can tell: below /Volumes, by way of the entry that the
    /// startup disk has there.
    private func writeCard(_ count: Int) throws -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        guard let startup = entries.first(where: { (try? FileManager.default.destinationOfSymbolicLink(atPath: "/Volumes/\($0)")) == "/" })
        else { throw XCTSkip("no link to the startup disk in /Volumes") }
        let names = writeSequence(count, in: folder.appendingPathComponent("card"), prefix: "c").map(\.lastPathComponent)
        let card = URL(fileURLWithPath: "/Volumes/\(startup)\(folder.resolvingSymlinksInPath().path)/card", isDirectory: true)
        return names.map { card.appendingPathComponent($0, isDirectory: false) }
    }

    /// On a card or a share, one photo's undo and redo look at the disk first (#216), and land in the viewer at once as they do on the
    /// startup disk (but for a copy made once more, which copies in the background on either).
    func testAnUndoOnAnotherDiskLandsAsOnThisOne() throws {
        FileOperations.trashFolder = folder.appendingPathComponent("trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let photo = try writeCard(3)[1], viewer = try makeViewer()
        openAndWait(viewer, [photo])
        func isPicked() -> Bool { FileOperations.isPicked(photo) }
        func isThere() -> Bool { FileManager.default.fileExists(atPath: photo.path) }
        let copy = photo.deletingLastPathComponent().appendingPathComponent("copies/c01.jpg")
        for (action, isDone, undone, redone) in [
            (Action.flag("pick"), isPicked, "Undo: Tags", "Redo: Tags"),
            (.trash, { !isThere() }, "Undo: Move to Trash", "Redo: Move to Trash"),
            (.move("./_keep"), { !isThere() }, "Undo: Move to _keep", "Redo: Move to _keep"),
            (.copy("./copies"), { FileManager.default.fileExists(atPath: copy.path) }, "Undo: Copy to copies", "Redo: Copy to copies"),
        ] as [(Action, () -> Bool, String, String)] {
            let before = names(viewer)
            viewer.perform(action)
            XCTAssertTrue(spin(5) { isDone() && !viewer.isRunningFileOperation }, action.id)
            let after = names(viewer)
            for _ in 1...2 {
                viewer.perform(.undo)
                XCTAssertFalse(isDone(), action.id)
                XCTAssertFalse(viewer.isRunningFileOperation, action.id)
                XCTAssertEqual(toastText(viewer), undone)
                XCTAssertEqual(names(viewer), before, action.id)
                viewer.perform(.redo)
                XCTAssertTrue(action == .copy("./copies") || !viewer.isRunningFileOperation, action.id)
                XCTAssertTrue(spin(5) { isDone() && !viewer.isRunningFileOperation }, action.id)
                XCTAssertEqual(toastText(viewer), redone)
                XCTAssertEqual(names(viewer), after, action.id)
            }
            viewer.perform(.undo)
            XCTAssertFalse(isDone(), action.id)
        }
    }

    /// The undo of a pair's copy takes two copies away, in the background: it does not say that it copies.
    func testTheUndoOfAPairsCopyDoesNotSayItCopies() throws {
        let photo = writeSequence(2, prefix: "p")[0], viewer = try makeViewer()
        try Data("raw".utf8).write(to: photo.deletingPathExtension().appendingPathExtension("CR3"))
        openAndWait(viewer, [photo])
        let copies = folder.appendingPathComponent("copies").path
        func copied() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: copies)) ?? []).filter { !$0.hasPrefix(".") }.count }
        FileOperations.trashFolder = folder.appendingPathComponent("trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        viewer.perform(.copy("./copies"))
        XCTAssertTrue(spin(5) { !viewer.isRunningFileOperation })
        XCTAssertEqual(copied(), 2)
        viewer.perform(.undo)
        XCTAssertTrue(viewer.isRunningFileOperation)
        XCTAssertNotEqual(toastText(viewer), "Undo: copying to copies…")
        XCTAssertTrue(spin(5) { !viewer.isRunningFileOperation })
        XCTAssertEqual(copied(), 0)
        XCTAssertEqual(toastText(viewer), "Undo: Copy to copies")
    }

    /// A sidecar that an undo of its own puts back beside its photo (a card was pulled in the photo's) is no photo to show, and nor is
    /// one whose redo fails.
    func testASidecarThatComesBackAloneIsNoPhoto() throws {
        let photos = writeSequence(3, prefix: "p"), viewer = try makeViewer()
        openAndWait(viewer, [photos[1]])
        XCTAssertFalse(viewer.isRunningFileOperation)  // makes them
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        let operations: FileOperations = try XCTUnwrap(property(actions, "operations"))
        let sidecar = photos[2].deletingPathExtension().appendingPathExtension("xmp")
        let keep = folder.appendingPathComponent("keep", isDirectory: true), moved = keep.appendingPathComponent("p02.xmp")
        try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
        try Data("a rating".utf8).write(to: moved)
        operations.record(.moved(from: sidecar, to: moved))
        func assertUnchanged(_ toast: String, line: UInt = #line) {
            XCTAssertTrue(spin(5) { !viewer.isRunningFileOperation }, line: line)
            XCTAssertEqual(toastText(viewer), toast, line: line)
            XCTAssertEqual(names(viewer), photos.map(\.lastPathComponent), line: line)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "p01.jpg", line: line)
        }
        viewer.perform(.undo)
        assertUnchanged("Undo: Move to keep")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        try Data("another rating".utf8).write(to: sidecar)
        viewer.perform(.redo)
        assertUnchanged("Redo failed: p02.xmp was replaced or edited since it was moved back: left as it is")
    }

    /// The name and the path that are copied have the letters that the folder stores, not those of a URL (#216).
    func testACopiedNameHasTheLettersOfItsFolder() throws {
        let photo = writeSequence(1, prefix: "p")[0], viewer = try makeViewer()
        XCTAssertFalse(viewer.isRunningFileOperation)  // makes them
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("peekaboo-copy-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        actions.pasteboard = { pasteboard }
        let folder = photo.deletingLastPathComponent().path + "/", stem = "\u{ACB0}\u{D63C} caf\u{E9}"
        for name in [stem.precomposedStringWithCanonicalMapping, stem.decomposedStringWithCanonicalMapping].map({ $0 + ".jpg" }) {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder) { XCTAssertEqual(rename(folder + file, folder + name), 0) }
            openAndWait(viewer, [URL(fileURLWithPath: folder + name)])
            for (action, copied) in [(Action.copyName, name), (.copyPath, folder + name)] {
                viewer.perform(action)
                XCTAssertEqual(pasteboard.string(forType: .string).map { Array($0.utf8) }, Array(copied.utf8), action.id)
            }
        }
    }

    /// Keys pressed right after ⌘Z on a slow card find the photo as that left it, in their order: a rating, the Trash, another
    /// ⌘Z.
    func testAKeyRightAfterAnUndoOnASlowDiskComesAfterIt() throws {
        let trash = folder.appendingPathComponent("trash", isDirectory: true)
        FileOperations.trashFolder = trash
        FileOperations.beforeTagging = { _ in usleep(20_000) }
        defer { FileOperations.trashFolder = nil; FileOperations.beforeTagging = nil }
        let card = try writeCard(4), viewer = try makeViewer()
        openAndWait(viewer, [card[0]])
        func tags(_ url: URL) -> [String] { FileOperations.tags(of: url).names }
        func press(_ actions: Action...) {
            for action in actions { viewer.perform(action) }
            XCTAssertTrue(spin(5) { !viewer.isRunningFileOperation })
        }
        press(.rate(5), .undo, .rate(3))
        XCTAssertEqual(tags(card[0]), ["★★★"])
        press(.undo)
        XCTAssertEqual(tags(card[0]), [], "not the rating undone before")

        press(.flag("pick"), .rate(5), .undo, .undo, .label("red"))
        XCTAssertEqual(tags(card[0]), ["Red"])

        press(.next, .rate(5), .undo, .trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z")
        XCTAssertEqual(tags(trash.appendingPathComponent("c01.jpg")), [])

        for stars in 1...3 { viewer.perform(.rate(stars)) }
        press(.undo, .undo, .undo)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "c02.jpg")
        XCTAssertEqual(tags(card[2]), [])
        press(.redo, .redo, .redo)
        XCTAssertEqual(tags(card[2]), ["★★★"])
    }
}
