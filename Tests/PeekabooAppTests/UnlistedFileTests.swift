import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Opening one file that its folder's listing does not include (Finder's Open With on an SVG, a dropped
/// document, a hidden image).
final class UnlistedFileTests: ViewerTestCase {
    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    func testOpeningAnUnsupportedFileShowsItsErrorAmongItsFolder() throws {
        let viewer = try makeViewer()
        writeImage(folder.appendingPathComponent("a1.jpg"), width: 900, height: 600, gray: 0.3)
        writeImage(folder.appendingPathComponent("a2.jpg"), width: 900, height: 600, gray: 0.6)
        // Bytes no decoder (ImageIO or QuickLook) can read: a valid SVG would get a QuickLook preview, so the error
        // path would depend on the machine's QuickLook generators.
        let svg = folder.appendingPathComponent("logo.svg")
        try Data([0x00, 0xFF, 0x13, 0x37, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03]).write(to: svg)

        viewer.open([svg])
        XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests && self.hudMessage(viewer) != nil })
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "logo.svg", "another image of the folder is shown")
        XCTAssertEqual(names(viewer), ["a1.jpg", "a2.jpg", "logo.svg"])
        XCTAssertTrue(hudMessage(viewer)?.contains("Cannot open “logo.svg”") == true, hudMessage(viewer) ?? "nil")
        XCTAssertNil(renderer(viewer).image)
        let watcher: FolderWatcher? = property(viewer, "folderWatcher")
        XCTAssertEqual(watcher?.directory.standardizedFileURL.path, folder.standardizedFileURL.path,
                       "the folder watcher does not watch the folder")

        // The pipeline stamps it with the size and date it read. A folder event that changes no image (another app
        // writes a text file there) compares the listing with those stamps, not the placeholder's: nothing is replaced.
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.byteSize == 12 }, "never stamped")
        assertEventsThatChangeNoImageChangeNothing(viewer, current: "logo.svg")
        XCTAssertEqual(viewer.pipeline.currentFile?.byteSize, 12, "the placeholder's stamps went back into the set")

        // A change in the folder keeps it in the set, on screen.
        writeImage(folder.appendingPathComponent("a3.jpg"), width: 900, height: 600, gray: 0.9)
        XCTAssertTrue(spin(30) { self.names(viewer).contains("a3.jpg") }, "no rescan (utility queue)")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "logo.svg")
        viewer.perform(.previous)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a3.jpg")
    }

    /// A path typed in Terminal is NFC while the folder lists the name as stored (NFD): the opened file is the
    /// listed one, not a second, unlisted entry (nor the folder's first image).
    func testOpeningAPathInAnotherUnicodeNormalizationUsesTheListedFile() throws {
        let viewer = try makeViewer()
        writeImage(folder.appendingPathComponent("a1.jpg"), width: 900, height: 600, gray: 0.3)
        writeImage(folder.appendingPathComponent("cafe\u{301}.jpg"), width: 900, height: 600, gray: 0.6)
        let stored = try XCTUnwrap(FolderScanner.scan(folder).first { $0.name.hasPrefix("caf") }?.name)
        let typed = "caf\u{E9}.jpg"
        guard Array(stored.unicodeScalars) != Array(typed.unicodeScalars) else {
            throw XCTSkip("the file system stored the name as typed")
        }
        openAndWait(viewer, [folder.appendingPathComponent(typed)])
        spin(0.2)
        XCTAssertEqual(names(viewer).count, 2, "the opened file was listed twice: \(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, typed)
        XCTAssertTrue(viewer.pipeline.currentFile?.name.unicodeScalars.elementsEqual(stored.unicodeScalars) == true)
    }

    /// A hidden image opened on its own stays while it is on screen: the folder's listing leaves it out, at every rescan
    /// too, which must not take it from under the user. Once they have moved on, the next rescan takes it out.
    func testOpeningAHiddenImageKeepsItOnScreen() throws {
        let viewer = try makeViewer()
        writeImage(folder.appendingPathComponent("a1.jpg"), width: 900, height: 600, gray: 0.3)
        writeImage(folder.appendingPathComponent("a2.jpg"), width: 900, height: 600, gray: 0.6)
        let hidden = writeImage(folder.appendingPathComponent(".x.jpg"), width: 900, height: 600, gray: 0.9)
        openAndWait(viewer, [hidden])
        spin(0.2)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, ".x.jpg", "jumped to another image after the listing")
        XCTAssertEqual(viewer.displayedFile?.name, ".x.jpg")
        XCTAssertEqual(names(viewer), [".x.jpg", "a1.jpg", "a2.jpg"])
        XCTAssertNotEqual(viewer.pipeline.currentFile?.fileID, 0, "browsed with what its folder's listing has")

        // Another app writes a text file into the folder, then a photo: the hidden one stays on screen.
        assertEventsThatChangeNoImageChangeNothing(viewer, current: ".x.jpg")
        writeImage(folder.appendingPathComponent("a3.jpg"), width: 900, height: 600, gray: 0.5)
        XCTAssertTrue(spin(30) { self.names(viewer).contains("a3.jpg") }, "no rescan (utility queue)")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, ".x.jpg", "the hidden photo on screen left the set")
        XCTAssertEqual(names(viewer), [".x.jpg", "a1.jpg", "a2.jpg", "a3.jpg"])

        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a1.jpg")
        let before = viewer.rescanStats
        try Data("y".utf8).write(to: folder.appendingPathComponent("notes-after.txt"))
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > before.compared }, "no rescan (utility queue)")
        XCTAssertEqual(names(viewer), ["a1.jpg", "a2.jpg", "a3.jpg"], "moved on from it: it leaves with the listing")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a1.jpg")
    }

    /// Another app writes a text file into the browsed folder (twice): each folder event is compared, and none replaces
    /// the browsing set or moves the photo on screen.
    private func assertEventsThatChangeNoImageChangeNothing(_ viewer: ViewerWindowController, current: String,
                                                           line: UInt = #line) {
        let before = viewer.rescanStats
        let set = names(viewer)
        for i in 0..<2 {
            let stats = viewer.rescanStats
            XCTAssertNoThrow(try Data("x".utf8).write(to: folder.appendingPathComponent("notes\(i).txt")), line: line)
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "no rescan (utility queue)",
                          line: line)
        }
        XCTAssertEqual(viewer.rescanStats.changed, before.changed, "a folder event that changes no image replaced the set",
                       line: line)
        XCTAssertEqual(names(viewer), set, line: line)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, current, line: line)
    }
}
