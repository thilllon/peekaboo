import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Renaming on a headless viewer (#125): the photo on screen in the rename sheet (a test answers it; none is shown), or
/// the picks with one template, in the background, with their RAW and sidecars (#107). Never over another file; one undo
/// puts every name back; the photo on screen stays on screen under its new name with what is decoded of it, the picks
/// stay picks, and the folder is listed once at the end.
final class RenameViewerTests: ViewerTestCase {
    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Until the file operations have ended and the listing after them has been compared.
    private func settle(_ viewer: ViewerWindowController, since compared: Int, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "the rename did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after it", line: line)
    }

    /// The pixels on screen now, once a sharp tier has landed.
    private func sharpPixels(_ viewer: ViewerWindowController, line: UInt = #line) -> PixelBuffer? {
        var best: DecodedImage?
        let sharp = spin(10) {
            best = viewer.pipeline.currentFile.flatMap(viewer.pipeline.best(for:))
            return best.map { $0.tier != .preview } ?? false
        }
        XCTAssertTrue(sharp, "the photo on screen did not get sharp", line: line)
        return best?.pixels
    }

    /// Flag `urls` Pick, as the actions do; skips the test where the volume stores no tags.
    private func pick(_ urls: [URL]) throws {
        for url in urls { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    private func waitForTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }
        XCTAssertTrue(read, "the folder's tags were not read", line: line)
    }

    /// F2 asks in a sheet prefilled with the name without its extension; the photo is renamed (extension kept) and stays
    /// on screen at its place under its new name with the pixels it had (nothing decoded again). ⌘Z puts the name back,
    /// the photo still on screen; a cancelled sheet renames nothing.
    func testRenamingThePhotoOnScreenKeepsItOnScreenAndUndoes() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5)
        openAndWait(viewer, [urls[2]])
        let pixels = try XCTUnwrap(sharpPixels(viewer))
        var asked: [FileActions.RenameQuestion] = []
        viewer.answerRename = { asked.append($0); return nil }
        viewer.perform(.rename(nil))
        XCTAssertEqual(asked.map(\.text), ["img02"])
        XCTAssertEqual(asked.first?.title, "Rename “img02.jpg”")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent), "cancelled: nothing renamed")

        var compared = viewer.rescanStats.compared
        viewer.answerRename = { _ in "zz Wedding" }
        viewer.perform(.rename(nil))
        settle(viewer, since: compared)
        XCTAssertEqual(toastText(viewer), "Renamed to zz Wedding.jpg · ⌘Z")
        XCTAssertEqual(listing(), ["img00.jpg", "img01.jpg", "img03.jpg", "img04.jpg", "zz Wedding.jpg"])
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img03.jpg", "img04.jpg", "zz Wedding.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "zz Wedding.jpg", "the photo stays on screen")
        XCTAssertTrue(viewer.pipeline.best(for: viewer.pipeline.currentFile!)?.pixels === pixels, "nothing decoded again")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)

        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo: Rename to zz Wedding.jpg")
        settle(viewer, since: compared)
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertTrue(viewer.pipeline.best(for: viewer.pipeline.currentFile!)?.pixels === pixels, "nothing decoded again")

        // A name another file has renames nothing.
        viewer.perform(.rename("img03"))
        XCTAssertTrue(spin(10) { toastText(viewer) == "img02.jpg: img03.jpg is taken" }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
    }

    /// `shift+f2` renames every pick with one template, in the browsing set's order, each with its RAW and sidecar (#107),
    /// in the picks-only view: the picks stay picks under their new names, the photo on screen stays, and one ⌘Z puts
    /// every name back. The folder is listed once for the whole batch.
    func testRenamingThePicksTakesTheirCompanionsAndUndoesInOneStep() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        for i in [1, 3] { try Data("raw \(i)".utf8).write(to: folder.appendingPathComponent(String(format: "img%02d.CR3", i))) }
        try Data("<x:xmpmeta/>".utf8).write(to: folder.appendingPathComponent("img03.xmp"))
        try pick([urls[1], urls[3], urls[4]])
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["img01.jpg", "img03.jpg", "img04.jpg"])
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        let pixels = try XCTUnwrap(sharpPixels(viewer))

        var asked: FileActions.RenameQuestion?
        viewer.answerRename = { asked = $0; return "Day1-{index:2}" }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename(nil)))
        XCTAssertEqual(asked?.title, "Rename 3 Picks")
        XCTAssertEqual(asked?.text, "{date}_{index:3}")
        settle(viewer, since: compared)
        XCTAssertEqual(toastText(viewer), "Renamed 3 picks · ⌘Z")
        XCTAssertEqual(listing(), ["Day1-01.CR3", "Day1-01.jpg", "Day1-02.CR3", "Day1-02.jpg", "Day1-02.xmp", "Day1-03.jpg",
                                   "img00.jpg", "img02.jpg", "img05.jpg"])
        XCTAssertEqual(names(viewer), ["Day1-01.jpg", "Day1-02.jpg", "Day1-03.jpg"], "still the picks-only view")
        XCTAssertEqual(viewer.pipeline.files.map(\.companions), [["Day1-01.CR3"], ["Day1-02.CR3", "Day1-02.xmp"], []])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "Day1-02.jpg")
        XCTAssertTrue(viewer.pipeline.best(for: viewer.pipeline.currentFile!)?.pixels === pixels, "nothing decoded again")
        spin(0.5)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 2, "the renames listed the folder each")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        XCTAssertTrue(FileOperations.isPicked(folder.appendingPathComponent("Day1-03.jpg")))

        let undone = viewer.rescanStats.compared
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo: renaming 3 photos back…")
        settle(viewer, since: undone)
        XCTAssertEqual(toastText(viewer), "Undo: Rename 3 photos")
        XCTAssertEqual(listing(), ["img00.jpg", "img01.CR3", "img01.jpg", "img02.jpg", "img03.CR3", "img03.jpg", "img03.xmp",
                                   "img04.jpg", "img05.jpg"])
        XCTAssertEqual(names(viewer), ["img01.jpg", "img03.jpg", "img04.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
    }

    /// A template that would give two picks one name, or a name another file has, renames nothing at all and says why.
    func testACollidingTemplateRenamesNothing() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        try pick([urls[0], urls[2]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("same")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg and img02.jpg would both be same.jpg · {index} numbers them")
        viewer.perform(.batch(.picks, .rename("img{index:2}")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg: img01.jpg is taken")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        spin(0.2)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 1)
    }
}
