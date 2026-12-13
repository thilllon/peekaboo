import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// RAW+JPEG pairs and `.xmp` sidecars on a headless viewer (#107): a pair is one photo, the JPEG on screen; the Trash, a
/// move, copying the picks and every reject at once take the RAW and the sidecars along, in the background, to the Trash
/// only, and one undo puts them all back. The picks-only view, the filters and the metadata sweep see one photo per pair.
/// The Trash is a folder of the test's (`FileOperations.trashFolder`).
final class PairsTests: ViewerTestCase {
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        FileOperations.movesByCopying = false
        FileOperations.afterCopyingForMove = nil
        super.tearDown()
        FolderScanner.pairsRawJPEG = true
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// `count` pairs `IMG_00.JPG` + `IMG_00.CR3` (a stand-in: never decoded, the JPEG shows), the first with a sidecar.
    @discardableResult
    private func writePairs(_ count: Int) throws -> [URL] {
        let jpegs = (0..<count).map { i in
            writeImage(folder.appendingPathComponent(String(format: "IMG_%02d.JPG", i)), width: 600, height: 400,
                       gray: CGFloat(i % 10) / 10 + 0.05)
        }
        for i in 0..<count {
            try Data("raw \(i)".utf8).write(to: folder.appendingPathComponent(String(format: "IMG_%02d.CR3", i)))
        }
        try Data("<x:xmpmeta/>".utf8).write(to: folder.appendingPathComponent("IMG_00.xmp"))
        return jpegs
    }

    /// Until the file operations have ended and the listing after them has been compared.
    private func settle(_ viewer: ViewerWindowController, since compared: Int, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "the file operation did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after it", line: line)
        spin(0.2)
    }

    /// One photo per pair, the JPEG on screen. ⌘⌫ takes it out at once and its RAW and sidecar go to the Trash with it,
    /// in the background (the listing after it changes nothing); ⌘Z puts all three back, the pair one photo again.
    func testTrashingAPairTakesItsRAWAndSidecarAlongAndOneUndoPutsThemBack() throws {
        let viewer = try makeViewer()
        let jpegs = try writePairs(4)
        openAndWait(viewer, [jpegs[0]])
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_01.JPG", "IMG_02.JPG", "IMG_03.JPG"])
        XCTAssertEqual(viewer.pipeline.files[0].companions, ["IMG_00.CR3", "IMG_00.xmp"])
        // Opening the RAW opens the pair.
        openAndWait(viewer, [folder.appendingPathComponent("IMG_02.CR3")], file: "IMG_02.JPG")
        XCTAssertEqual(viewer.pipeline.files.count, 4)
        viewer.perform(.first)

        var compared = viewer.rescanStats.compared
        let revision = viewer.pipeline.filesRevision
        viewer.perform(.trash)
        XCTAssertEqual(names(viewer), ["IMG_01.JPG", "IMG_02.JPG", "IMG_03.JPG"], "out at once")
        XCTAssertEqual(toastText(viewer), "Moved to Trash with IMG_00.CR3 and IMG_00.xmp · ⌘Z")
        settle(viewer, since: compared)
        XCTAssertEqual(listing(trash), ["IMG_00.CR3", "IMG_00.JPG", "IMG_00.xmp"])
        XCTAssertFalse(listing(folder).contains { $0.hasPrefix("IMG_00") })
        XCTAssertEqual(names(viewer), ["IMG_01.JPG", "IMG_02.JPG", "IMG_03.JPG"], "never the RAW alone")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision + 1, "the listing after it found the set as it was")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)

        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        settle(viewer, since: compared)
        XCTAssertEqual(listing(trash), [])
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_01.JPG", "IMG_02.JPG", "IMG_03.JPG"])
        XCTAssertTrue(spin(5) { viewer.pipeline.files.first?.companions == ["IMG_00.CR3", "IMG_00.xmp"] },
                      "\(viewer.pipeline.files.first?.companions ?? [])")
    }

    /// A move (`file.move:./_keep`) takes the RAW along, and the folder's rescans wait for it: none lists the RAW alone
    /// halfway. Turning `[general] pair_raw_jpeg` off lists both files again, each a photo of its own.
    func testAMoveTakesTheRAWAlongAndPairingOffSplitsThePairs() throws {
        let viewer = try makeViewer()
        let jpegs = try writePairs(3)
        openAndWait(viewer, [jpegs[1]])
        let keep = folder.appendingPathComponent("_keep", isDirectory: true)
        // The RAW's move waits until the test lets it go (moves copy, then delete, as across volumes).
        let gate = DispatchSemaphore(value: 0), reached = DispatchSemaphore(value: 0)
        FileOperations.movesByCopying = true
        FileOperations.afterCopyingForMove = { source in
            guard source.pathExtension == "CR3" else { return }
            reached.signal()
            gate.wait()
        }
        let compared = viewer.rescanStats.compared
        viewer.perform(.move("./_keep"))
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_02.JPG"])
        XCTAssertEqual(reached.wait(timeout: .now() + 10), .success, "the RAW's copy did not begin")
        XCTAssertEqual(listing(keep), ["IMG_01.JPG"])
        viewer.rescanFolder()  // as the folder's watcher does
        spin(0.3)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "held while the pair moves")
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_02.JPG"], "never the RAW alone")
        gate.signal()
        settle(viewer, since: compared)
        XCTAssertEqual(listing(keep), ["IMG_01.CR3", "IMG_01.JPG"])
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_02.JPG"])

        var config = AppConfig.default
        config.pairRawJPEG = false
        viewer.apply(config)
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 4 }, "\(names(viewer))")
        XCTAssertEqual(names(viewer), ["IMG_00.CR3", "IMG_00.JPG", "IMG_02.CR3", "IMG_02.JPG"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "IMG_02.JPG", "the photo on screen stays")
        XCTAssertEqual(viewer.pipeline.files[0].companions, ["IMG_00.xmp"], "the sidecar goes with the RAW")
        viewer.apply(.default)
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 2 }, "\(names(viewer))")
    }

    /// `j` (`view.raw`) on a pair shows its RAW's decode as the full tier (the entry stays the JPEG), and pressed again
    /// the JPEG's; the HUD says `RAW` at 100 %. Opening the RAW from Finder opens the pair set to its RAW's decode. The
    /// stand-in RAW is a JPEG of another size and grey under a `.CR3` name: ImageIO decodes it by content.
    func testViewRAWOnAPairShowsTheRAWsDecodeAndOpeningTheRAWAsksForIt() throws {
        let viewer = try makeViewer()
        let jpeg = writeImage(folder.appendingPathComponent("IMG_00.JPG"), width: 600, height: 400, gray: 0.2)
        let raw = writeImage(folder.appendingPathComponent("IMG_00.CR3"), width: 900, height: 600, gray: 0.8)
        writeImage(folder.appendingPathComponent("IMG_01.JPG"), width: 600, height: 400, gray: 0.5)
        openAndWait(viewer, [jpeg])
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_01.JPG"])
        let file = try XCTUnwrap(viewer.pipeline.currentFile)
        XCTAssertEqual(file.pairedRAW, raw)
        XCTAssertEqual(viewer.menuState(for: .raw), .off)
        func full(_ viewer: ViewerWindowController) -> (width: Int, source: RAWSource?)? {
            guard let image = self.renderer(viewer).image, image.tier == .full else { return nil }
            return (image.pixels.width, image.rawSource)
        }

        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "RAW decode")
        XCTAssertEqual(viewer.menuState(for: .raw), .on)
        XCTAssertTrue(spin(10) { full(viewer)?.source == .raw }, "the RAW's decode did not show")
        XCTAssertEqual(full(viewer)?.width, 900, "the RAW's pixels")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "IMG_00.JPG", "the photo stays the pair's JPEG")

        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Camera JPEG")
        XCTAssertEqual(viewer.menuState(for: .raw), .off)
        XCTAssertTrue(spin(10) { full(viewer).map { $0.source == nil && $0.width == 600 } == true },
                      "the JPEG's full tier did not come back")

        // The other photo has no RAW: the key says so.
        viewer.perform(.next)
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Not a RAW file")

        // Opening the RAW opens the pair, set to its RAW's decode.
        openAndWait(viewer, [raw], file: "IMG_00.JPG")
        XCTAssertEqual(viewer.pipeline.files.count, 2)
        XCTAssertEqual(viewer.menuState(for: .raw), .on)
    }

    /// `file.delete` on a pair deletes the JPEG after an alert that names its companions, and moves the RAW and the sidecar
    /// to the Trash (never deleted); ⌘Z puts those back, the RAW a photo of its own now, with its sidecar.
    func testDeletingAPairDeletesThePhotoAndTrashesItsCompanionsWhichUndoPutsBack() throws {
        let viewer = try makeViewer()
        let jpegs = try writePairs(2)
        openAndWait(viewer, [jpegs[0]])
        var asked: (message: String, informative: String)?
        viewer.confirm = { message, informative, _ in
            asked = (message, informative)
            return true
        }
        var compared = viewer.rescanStats.compared
        viewer.perform(.delete)
        XCTAssertEqual(asked?.message, "Delete “IMG_00.JPG” permanently?")
        XCTAssertTrue(asked?.informative.contains("IMG_00.CR3 and IMG_00.xmp go to the Trash") == true,
                      asked?.informative ?? "not asked")
        XCTAssertEqual(names(viewer), ["IMG_01.JPG"])
        settle(viewer, since: compared)
        XCTAssertEqual(listing(trash), ["IMG_00.CR3", "IMG_00.xmp"], "the companions in the Trash, the photo deleted")
        XCTAssertFalse(listing(folder).contains { $0.hasPrefix("IMG_00") })

        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        XCTAssertTrue(spin(10) { self.names(viewer).contains("IMG_00.CR3") }, "\(self.names(viewer))")
        XCTAssertEqual(viewer.pipeline.files.first?.companions, ["IMG_00.xmp"], "with its sidecar before any listing")
        settle(viewer, since: compared)
        XCTAssertEqual(listing(trash), [])
        XCTAssertEqual(names(viewer), ["IMG_00.CR3", "IMG_01.JPG"])
    }

    /// The picks-only view browses the picked pairs; copying the picks copies their RAWs and sidecars too, and every
    /// reject at once (#109) takes the rejected pairs' RAWs to the Trash with them. The metadata sweep (#168) reads one
    /// photo per pair.
    func testPicksRejectsAndTheSweepWorkOnPairs() throws {
        let selects = root.appendingPathComponent("selects", isDirectory: true)
        let viewer = try makeViewer(toml: "[slots]\nselects = \"\(selects.path)\"\n")
        let jpegs = try writePairs(6)
        let ops = FileOperations()
        try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: jpegs[0])), of: jpegs[0])
        try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: jpegs[3])), of: jpegs[3])
        for url in [jpegs[1], jpegs[4]] {
            try ops.setTags(FileOperations.flag("reject", in: FileOperations.tags(of: url)), of: url)
        }
        guard FileOperations.isPicked(jpegs[0]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [jpegs[0]])
        XCTAssertTrue(spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && picks?.count == 2
        }, "the picks were not read")
        XCTAssertTrue(spin(30) { viewer.pipeline.isMetadataComplete }, "the sweep did not finish")
        XCTAssertEqual(viewer.pipeline.metadataPass.files, 6, "one photo per pair")

        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_03.JPG"])
        viewer.perform(.copyPicks("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(toastText(viewer), "Copied 2 picks to selects · ⌘Z")
        XCTAssertEqual(listing(selects), ["IMG_00.CR3", "IMG_00.JPG", "IMG_00.xmp", "IMG_03.CR3", "IMG_03.JPG"])
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.count, 6)

        viewer.confirm = { _, _, _ in true }
        let compared = viewer.rescanStats.compared
        viewer.perform(.trashRejects)
        settle(viewer, since: compared)
        XCTAssertEqual(listing(trash), ["IMG_01.CR3", "IMG_01.JPG", "IMG_04.CR3", "IMG_04.JPG"])
        XCTAssertEqual(names(viewer), ["IMG_00.JPG", "IMG_02.JPG", "IMG_03.JPG", "IMG_05.JPG"])
    }
}
