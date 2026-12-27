import XCTest
@testable import PeekabooCore

/// RAW+JPEG pairs and `.xmp` sidecars (#107): the listing makes a pair one entry, the JPEG's, with the RAW and the
/// sidecars as its companions; a trash, a move, a copy and the batches take them along, to the Trash only, as one change
/// whose undo puts them all back. The Trash is a folder of the test's (`FileOperations.trashFolder`).
final class CompanionTests: XCTestCase {
    private var root: URL!
    private var shoot: URL { root.appendingPathComponent("shoot", isDirectory: true) }
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-pairs-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: shoot, withIntermediateDirectories: true)
        FileOperations.trashFolder = trash
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FolderScanner.pairsRawJPEG = true
        try? fm.removeItem(at: root)
    }

    @discardableResult
    private func make(_ names: String..., in folder: URL? = nil) throws -> [URL] {
        let folder = folder ?? shoot
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.map { name in
            let url = folder.appendingPathComponent(name)
            try Data("bytes of \(name)".utf8).write(to: url)
            return url
        }
    }

    private func listing(_ folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func entries(_ files: [ImageFile]) -> [String] {
        files.map { ([$0.name] + $0.companions).joined(separator: " + ") }
    }

    // MARK: Listing

    /// A photo by the names after a rename (#125), without a listing: with the RAW and the sidecar that were renamed when it
    /// was, or like it were not.
    func testTheNamesAfterARename() {
        func url(_ name: String) -> URL { shoot.appendingPathComponent(name, isDirectory: false) }
        let file = ImageFile(url: url("A.JPG"), name: "A.JPG", byteSize: 1, modified: 2, fileID: 3, companions: ["A.CR3", "A.xmp"])
        func after(_ renames: [String: String]) -> [String] {
            let now = file.following(Dictionary(uniqueKeysWithValues: renames.map { (url($0), url($1)) }))
            XCTAssertEqual([now.name, "\(now.byteSize)", "\(now.fileID)"], [now.url.lastPathComponent, "1", "3"])
            return [now.name] + now.companions
        }
        XCTAssertEqual(after(["A.JPG": "W.JPG", "A.CR3": "W.CR3", "A.xmp": "W.xmp", "B.JPG": "A.JPG"]), ["W.JPG", "W.CR3", "W.xmp"])
        XCTAssertEqual(after(["B.JPG": "C.JPG"]), ["A.JPG", "A.CR3", "A.xmp"])
        XCTAssertEqual(after(["A.JPG": "W.JPG", "A.xmp": "W.xmp"]), ["W.JPG", "W.xmp"], "split: the RAW stayed")
        XCTAssertEqual(after(["A.CR3": "W.CR3"]), ["A.JPG", "A.xmp"], "split: the RAW went")
    }

    /// One entry per pair, the JPEG's, in Finder order; each sidecar with the photo it describes (the pair, else the RAW
    /// of its stem, else the one image of that stem; `name.ext.xmp` with that image); everything else as before.
    func testAPairIsOneEntryTheJPEGsWithTheRAWAndTheSidecars() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "IMG_0002.JPG", "IMG_0003.NEF", "IMG_0003.xmp",
                 "IMG_0004.ARW", "IMG_0004.ARW.xmp", "IMG_0004.jpg", "IMG_0005.png", "IMG_0005.tif", "IMG_0005.xmp",
                 "IMG_0006.heic", "IMG_0006.XMP", "IMG_0010.dng", "IMG_0010.jpeg", "IMG_0010 2.jpg", "notes.txt",
                 "orphan.xmp")
        let files = try FolderScanner.scan(shoot)
        XCTAssertEqual(entries(files), [
            "IMG_0001.JPG + IMG_0001.CR3 + IMG_0001.xmp",
            "IMG_0002.JPG",
            "IMG_0003.NEF + IMG_0003.xmp",
            "IMG_0004.jpg + IMG_0004.ARW + IMG_0004.ARW.xmp",
            "IMG_0005.png",  // two images of that stem, no RAW: its sidecar goes with neither
            "IMG_0005.tif",
            "IMG_0006.heic + IMG_0006.XMP",
            "IMG_0010 2.jpg",
            "IMG_0010.jpeg + IMG_0010.dng",
        ])
        XCTAssertEqual(files[0].companionURLs, [shoot.appendingPathComponent("IMG_0001.CR3"),
                                                shoot.appendingPathComponent("IMG_0001.xmp")])
        // A folder opened with its subfolders lists each folder the same way.
        let (treeFiles, _) = try FolderScanner.scanTree(shoot)
        XCTAssertEqual(entries(treeFiles), entries(files))
        // Opening the RAW of a pair, or a sidecar, opens the pair.
        let opened = try FolderScanner.browse([shoot.appendingPathComponent("IMG_0004.ARW")])
        XCTAssertEqual(opened.files[opened.index].name, "IMG_0004.jpg")
        XCTAssertFalse(opened.unlisted)
    }

    /// A camera RAW goes by its name's extension, in any case; the companion that is one is the pair's RAW.
    func testACameraRAWIsKnownByItsName() {
        func file(_ name: String, _ companions: String...) -> ImageFile {
            ImageFile(url: shoot.appendingPathComponent(name), name: name, byteSize: 1, modified: 0, fileID: 1,
                      companions: companions)
        }
        for name in ["IMG_0001.CR3", "a.dng", "결혼식 1.Nef", "a.jpg.ARW"] { XCTAssertTrue(file(name).isRAW, name) }
        for name in ["IMG_0001.JPG", "a.cr3.jpg", "a.cr3 2", "a.", "cr3", ".CR3", ""] { XCTAssertFalse(file(name).isRAW, name) }
        XCTAssertEqual(file("a.jpg", "a.xmp", "a.CR3").pairedRAW, shoot.appendingPathComponent("a.CR3"))
        XCTAssertNil(file("a.jpg", "a.xmp").pairedRAW)
    }

    /// `[general] pair_raw_jpeg = false`: a RAW and a JPEG are two entries, and a sidecar goes with the RAW of its stem.
    func testPairingOffListsBothAndTheSidecarGoesWithTheRAW() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "IMG_0002.JPG")
        FolderScanner.pairsRawJPEG = false
        XCTAssertEqual(entries(try FolderScanner.scan(shoot)),
                       ["IMG_0001.CR3 + IMG_0001.xmp", "IMG_0001.JPG", "IMG_0002.JPG"])
        FolderScanner.pairsRawJPEG = true
        XCTAssertEqual(entries(try FolderScanner.scan(shoot)), ["IMG_0001.JPG + IMG_0001.CR3 + IMG_0001.xmp", "IMG_0002.JPG"])
    }

    /// A RAW or a sidecar that comes or goes is a change of the folder: the rescan's comparison sees it, for one folder
    /// and for a set of several.
    func testARescanSeesACompanionComeAndGo() throws {
        try make("IMG_0001.JPG", "IMG_0002.JPG")
        let before = try FolderScanner.scan(shoot)
        try make("IMG_0001.CR3")
        let after = try FolderScanner.scan(shoot)
        XCTAssertEqual(after.map(\.name), before.map(\.name), "the same entries")
        XCTAssertFalse(Rescan.sameVersions(after, before))
        XCTAssertFalse(BrowseSet.sameFiles(after[...], before))
        let rescan = Rescan(folder: after, browsing: before, unlisted: nil, shown: before[1])
        XCTAssertEqual(rescan.outcome, .changed(files: after, shown: 1))
        XCTAssertEqual(after[0].companions, ["IMG_0001.CR3"])
        XCTAssertTrue(Rescan.sameVersions(after, try FolderScanner.scan(shoot)))
    }

    // MARK: File operations

    /// The Trash takes the pair's RAW and its sidecar along (into the Trash, never deleted); one undo puts all three back,
    /// one redo trashes them again. A companion that is gone meanwhile is left out.
    func testTrashTakesTheCompanionsAlongAndOneUndoPutsThemBack() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "IMG_0002.JPG")
        let file = try XCTUnwrap(try FolderScanner.scan(shoot).first)
        let operations = FileOperations()
        let grouped = try FileOperations.trash(file.url, companions: file.companionURLs)
        operations.record(grouped)
        XCTAssertEqual(grouped.failures, [])
        XCTAssertEqual(listing(shoot), ["IMG_0002.JPG"])
        XCTAssertEqual(listing(trash), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp"])
        XCTAssertEqual(try String(contentsOf: trash.appendingPathComponent("IMG_0001.CR3"), encoding: .utf8),
                       "bytes of IMG_0001.CR3", "in the Trash as it was")
        XCTAssertEqual(operations.undoStack.count, 1, "one change")

        let slow = try XCTUnwrap(operations.takeSlowUndo(), "several files: off the main thread")
        XCTAssertTrue(slow.changesFolder)
        try operations.finish(slow, with: FileOperations.perform(slow))
        XCTAssertEqual(listing(shoot), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "IMG_0002.JPG"])
        XCTAssertEqual(listing(trash), [])
        XCTAssertEqual(operations.redoStack.count, 1)

        XCTAssertNotNil(try operations.redo())
        XCTAssertEqual(listing(shoot), ["IMG_0002.JPG"])
        XCTAssertEqual(listing(trash), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp"])
        XCTAssertNotNil(try operations.undo())
        XCTAssertEqual(listing(trash), [])

        // The sidecar went meanwhile: the rest goes, and nothing fails.
        try fm.removeItem(at: shoot.appendingPathComponent("IMG_0001.xmp"))
        let again = try FileOperations.trash(file.url, companions: file.companionURLs)
        XCTAssertEqual(again.failures, [])
        XCTAssertEqual(listing(trash), ["IMG_0001.CR3", "IMG_0001.JPG"])
    }

    /// A move takes the companions into the same folder, under the name the photo got there (a taken name: `IMG_0001
    /// 2.JPG` takes `IMG_0001 2.CR3` along); one undo puts them back under their names. A copy copies them too.
    func testAMoveTakesTheCompanionsAlongUnderThePhotosNewName() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp")
        let keep = shoot.appendingPathComponent("_keep", isDirectory: true)
        try make("IMG_0001.JPG", in: keep)
        let file = try XCTUnwrap(try FolderScanner.scan(shoot).first)
        let operations = FileOperations()
        let moved = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: keep, copy: false)
        operations.record(moved)
        XCTAssertEqual(moved.failures, [])
        XCTAssertEqual(listing(keep), ["IMG_0001 2.CR3", "IMG_0001 2.JPG", "IMG_0001 2.xmp", "IMG_0001.JPG"])
        XCTAssertEqual(listing(shoot), ["_keep"])
        XCTAssertNotNil(try operations.undo())
        XCTAssertEqual(listing(shoot), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "_keep"])
        XCTAssertEqual(listing(keep), ["IMG_0001.JPG"])

        let selects = root.appendingPathComponent("Selects", isDirectory: true)
        let copied = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: selects, copy: true)
        operations.record(copied)
        XCTAssertEqual(listing(selects), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp"])
        XCTAssertEqual(listing(shoot), ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "_keep"])
        operations.trashesUndoneCopies = false
        XCTAssertNotNil(try operations.undo())
        XCTAssertEqual(listing(selects), [], "the undo puts every copy away")
    }

    /// The destination has another shot's RAW of the photo's name, but not its JPEG (two bodies, a card counter reset):
    /// the photo and its companions all take the first stem free for every one of them, so that the moved JPEG never
    /// pairs with that other RAW. The same for `moveAll` (every reject) and `copyAll` (copying the picks).
    func testAMoveWhereOnlyACompanionsNameIsTakenRenamesThemAll() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp", "IMG_0002.CR3", "IMG_0002.JPG", "IMG_0003.JPG",
                 "IMG_0003.NEF")
        let keep = shoot.appendingPathComponent("_keep", isDirectory: true)
        try make("IMG_0001.CR3", "IMG_0002.xmp", "IMG_0003.NEF", "IMG_0003 2.NEF", in: keep)
        let files = try FolderScanner.scan(shoot)
        XCTAssertEqual(entries(files), ["IMG_0001.JPG + IMG_0001.CR3 + IMG_0001.xmp", "IMG_0002.JPG + IMG_0002.CR3",
                                        "IMG_0003.JPG + IMG_0003.NEF"])
        let operations = FileOperations()
        let moved = try FileOperations.transfer(files[0].url, companions: files[0].companionURLs, toFolder: keep, copy: false)
        operations.record(moved)
        XCTAssertEqual(moved.failures, [])
        XCTAssertEqual(listing(keep), ["IMG_0001 2.CR3", "IMG_0001 2.JPG", "IMG_0001 2.xmp", "IMG_0001.CR3",
                                       "IMG_0002.xmp", "IMG_0003 2.NEF", "IMG_0003.NEF"])
        XCTAssertEqual(try String(contentsOf: keep.appendingPathComponent("IMG_0001.CR3"), encoding: .utf8),
                       "bytes of IMG_0001.CR3", "the other RAW as it was")
        XCTAssertEqual(entries(try FolderScanner.scan(keep)).first, "IMG_0001 2.JPG + IMG_0001 2.CR3 + IMG_0001 2.xmp")
        XCTAssertNotNil(try operations.undo())
        XCTAssertEqual(listing(shoot).filter { $0.hasPrefix("IMG_0001") }, ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp"])

        // Every reject at once: a sidecar's name taken there (the pair has none) changes nothing; the NEF's name taken,
        // and its next one, give the pair the third.
        let batch = FileOperations.moveAll(files[1...].map(\.url), companions: files[1...].map(\.companionURLs),
                                           toFolder: { _ in keep })
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(listing(keep), ["IMG_0001.CR3", "IMG_0002.CR3", "IMG_0002.JPG", "IMG_0002.xmp", "IMG_0003 2.NEF",
                                       "IMG_0003 3.JPG", "IMG_0003 3.NEF", "IMG_0003.NEF"])

        // Copying the picks: the copy of the JPEG takes the stem its RAW's copy can have too. The other shot's RAW there
        // has bytes of its own: with this RAW's size and bytes, a modification time ending in 00 ns (1 run in 100) made
        // `freeName` take it for an earlier copy of this RAW, and the copy keep its name.
        let selects = root.appendingPathComponent("Selects", isDirectory: true)
        try make("IMG_0001.CR3", in: selects)
        try Data("bytes of another shot's IMG_0001.CR3".utf8).write(to: selects.appendingPathComponent("IMG_0001.CR3"))
        let copied = FileOperations.copyAll([files[0].url], companions: [files[0].companionURLs], toFolder: selects)
        XCTAssertEqual(copied.renamed, 1)
        XCTAssertEqual(copied.firstRenamed, "IMG_0001 2.JPG")
        XCTAssertEqual(listing(selects), ["IMG_0001 2.CR3", "IMG_0001 2.JPG", "IMG_0001 2.xmp", "IMG_0001.CR3"])
    }

    /// An undo whose companion cannot follow the photo (gone from the Trash) still puts the photo back, says why the
    /// companion stayed, and names the companions it did put back, for the photo's entry.
    func testAnUndoSaysWhichCompanionCouldNotFollow() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001.xmp")
        let file = try XCTUnwrap(try FolderScanner.scan(shoot).first)
        let operations = FileOperations()
        operations.record(try FileOperations.trash(file.url, companions: file.companionURLs))
        try fm.removeItem(at: trash.appendingPathComponent("IMG_0001.CR3"))
        let slow = try XCTUnwrap(operations.takeSlowUndo())
        let result = FileOperations.perform(slow)
        try operations.finish(slow, with: result)
        XCTAssertEqual(listing(shoot), ["IMG_0001.JPG", "IMG_0001.xmp"])
        XCTAssertEqual(result.failures, ["IMG_0001.CR3 is no longer in the Trash"])
        XCTAssertEqual(result.companionsBack, ["IMG_0001.xmp"])
        // The redo trashes what came back, and says nothing of the RAW it no longer has.
        let redo = try XCTUnwrap(operations.takeSlowRedo())
        let redone = FileOperations.perform(redo)
        try operations.finish(redo, with: redone)
        XCTAssertEqual(redone.failures, [])
        XCTAssertEqual(listing(shoot), [])
    }

    /// The photo itself cannot go: nothing moves, the companions stay.
    func testThePhotoFailingLeavesTheCompanions() throws {
        try make("IMG_0001.CR3", "IMG_0001.JPG")
        let file = try XCTUnwrap(try FolderScanner.scan(shoot).first)
        try fm.removeItem(at: file.url)
        XCTAssertThrowsError(try FileOperations.trash(file.url, companions: file.companionURLs))
        XCTAssertEqual(listing(shoot), ["IMG_0001.CR3"])
        XCTAssertEqual(listing(trash), [])
    }

    /// A companion listed that is gone by the time of a copy or a move (a rename is past it, say, #125) is told: the photo
    /// went without it. For the Trash it is where it was going.
    func testACompanionThatIsGoneIsTold() throws {
        try make("A.CR3", "A.JPG", "A.xmp")
        let file = try XCTUnwrap(try FolderScanner.scan(shoot).first)
        try fm.removeItem(at: shoot.appendingPathComponent("A.CR3"))
        let selects = root.appendingPathComponent("Selects", isDirectory: true)
        let copied = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: selects, copy: true)
        XCTAssertEqual(copied.failures, ["A.CR3 is no longer there"])
        XCTAssertEqual(listing(selects), ["A.JPG", "A.xmp"])
        XCTAssertEqual(try FileOperations.trash(file.url, companions: file.companionURLs).failures, [])
        XCTAssertEqual(listing(shoot), [])
    }

    /// Every reject at once (#109) and copying the picks take each photo's companions along; one undo of the batch puts
    /// them all back.
    func testBatchesTakeTheCompanionsAlong() throws {
        try make("A.CR3", "A.JPG", "A.xmp", "B.JPG", "C.NEF", "C.jpg")
        let files = try FolderScanner.scan(shoot)
        XCTAssertEqual(entries(files), ["A.JPG + A.CR3 + A.xmp", "B.JPG", "C.jpg + C.NEF"])
        let operations = FileOperations()
        let batch = FileOperations.trashAll(files.map(\.url), companions: files.map(\.companionURLs))
        XCTAssertEqual(batch.count, 3, "three photos")
        XCTAssertEqual(batch.failures, [])
        operations.record(batch)
        XCTAssertEqual(listing(shoot), [])
        XCTAssertEqual(listing(trash), ["A.CR3", "A.JPG", "A.xmp", "B.JPG", "C.NEF", "C.jpg"])
        let slow = try XCTUnwrap(operations.takeSlowUndo())
        let result = FileOperations.perform(slow)
        try operations.finish(slow, with: result)
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(listing(shoot), ["A.CR3", "A.JPG", "A.xmp", "B.JPG", "C.NEF", "C.jpg"])

        let rejects = shoot.appendingPathComponent("_rejects", isDirectory: true)
        let moved = FileOperations.moveAll([files[2].url], companions: [files[2].companionURLs], toFolder: { _ in rejects })
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(listing(rejects), ["C.NEF", "C.jpg"])

        let selects = root.appendingPathComponent("Selects", isDirectory: true)
        let copied = FileOperations.copyAll(files.prefix(2).map(\.url), companions: files.prefix(2).map(\.companionURLs),
                                            toFolder: selects)
        XCTAssertEqual(copied.copied, 2)
        XCTAssertEqual(listing(selects), ["A.CR3", "A.JPG", "A.xmp", "B.JPG"])
        // Again: the folder holds them all, nothing more is copied.
        let again = FileOperations.copyAll(files.prefix(2).map(\.url), companions: files.prefix(2).map(\.companionURLs),
                                           toFolder: selects)
        XCTAssertEqual(again.alreadyThere, 2)
        XCTAssertEqual(listing(selects), ["A.CR3", "A.JPG", "A.xmp", "B.JPG"])
    }
}
