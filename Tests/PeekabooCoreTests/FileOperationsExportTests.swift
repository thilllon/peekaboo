import XCTest
@testable import PeekabooCore

/// Where an export's file goes (#127), `FileOperations.export`: nothing is replaced and nothing left behind, it never joins
/// another photo, and its undo and redo take only that file away and back.
final class FileOperationsExportTests: XCTestCase {
    private var root: URL!
    private var out: URL!
    private var photo: URL!
    private let ops = FileOperations()
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-exports-\(UUID().uuidString)").resolvingSymlinksInPath()
        out = root.appendingPathComponent("Export", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        photo = root.appendingPathComponent("IMG_1.CR3")
        try Data("the photo".utf8).write(to: photo)
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FileOperations.trashRefusal = nil
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.path)
        try? fm.removeItem(at: root)
    }

    private func export(_ text: String = "a picture", as name: String = "IMG_1.jpg") throws -> FileOperations.Grouped {
        try FileOperations.export(photo, toFolder: out) { (name, Data(text.utf8)) }
    }

    /// The names in the folder, hidden ones too.
    private func listing() -> [String] { (try? fm.contentsOfDirectory(atPath: out.path).sorted()) ?? [] }

    private func text(_ name: String) throws -> String { try String(contentsOf: out.appendingPathComponent(name), encoding: .utf8) }

    private func put(_ name: String, _ text: String = "not of an export") throws {
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: out.appendingPathComponent(name))
    }

    private func message(_ work: () throws -> some Any) -> String? {
        do {
            _ = try work()
            return nil
        } catch {
            return "\(error)"
        }
    }

    private func url(_ change: FileOperations.Change?) -> String? {
        guard case .created(let url, _)? = change else { return nil }
        return url.lastPathComponent
    }

    func testAnExportIsANewFileInAFolderThatIsMade() throws {
        let done = try export()
        XCTAssertEqual(done.change, .created(out.appendingPathComponent("IMG_1.jpg"), trashed: nil))
        XCTAssertEqual(done.byteSize, 9)
        XCTAssertEqual(try text("IMG_1.jpg"), "a picture")
        XCTAssertEqual(listing(), ["IMG_1.jpg"], "no temporary file")
        var st = stat()
        XCTAssertEqual(stat(out.appendingPathComponent("IMG_1.jpg").path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o444, 0o444, "others can read it")
        XCTAssertEqual(try String(contentsOf: photo, encoding: .utf8), "the photo")
    }

    func testNothingIsReplaced() throws {
        try put("IMG_1.jpg")
        try put("img_1 2.JPG")
        XCTAssertEqual(url(try export().change), "IMG_1 3.jpg", "whatever the case of the letters")
        XCTAssertEqual(try text("IMG_1.jpg"), "not of an export")
        // A link that leads nowhere and a folder are taken names too.
        try fm.createSymbolicLink(at: out.appendingPathComponent("b.jpg"), withDestinationURL: root.appendingPathComponent("nowhere"))
        try fm.createDirectory(at: out.appendingPathComponent("b 2.jpg"), withIntermediateDirectories: false)
        XCTAssertEqual(url(try export(as: "b.jpg").change), "b 3.jpg")
        XCTAssertFalse(FileOperations.itemExists(root.appendingPathComponent("nowhere")), "written through the link")
        // One that comes while the picture is made.
        let late = try FileOperations.export(photo, toFolder: out) {
            try put("c.jpg")
            return ("c.jpg", Data("a picture".utf8))
        }
        XCTAssertEqual(url(late.change), "c 2.jpg")
        XCTAssertEqual(try text("c.jpg"), "not of an export")
    }

    /// The JPEG next to a RAW of its name would be taken for that RAW's, which is then hidden behind it and trashed with it; and
    /// a sidecar's marks would be the export's.
    func testAnExportNeverJoinsARAWOrASidecar() throws {
        try put("IMG_1.CR3")
        XCTAssertEqual(url(try export().change), "IMG_1 2.jpg")
        try put("b.xmp")
        XCTAssertEqual(url(try export(as: "b.jpg").change), "b 2.jpg")
        try put("c.jpg.xmp")
        XCTAssertEqual(url(try export(as: "c.jpg").change), "c 2.jpg")
        try put("D.nef")
        try put("d 2.xmp")
        XCTAssertEqual(url(try export(as: "d.jpg").change), "d 3.jpg")
        // Another picture of the name is none of that.
        try put("e.png")
        XCTAssertEqual(url(try export(as: "e.jpg").change), "e.jpg")
        // Nor as it comes back from the Trash.
        let done = try export(as: "f.jpg")
        ops.record(done)
        XCTAssertNotNil(try ops.undo())
        try put("f.CR3")
        XCTAssertEqual(url(try ops.redo()), "f 2.jpg")
        XCTAssertEqual(listing().filter { $0.hasPrefix("f") }, ["f 2.jpg", "f.CR3"])
    }

    /// Asked for twice, the second time makes nothing, not even with a number.
    func testTheSameExportIsThereAlready() throws {
        try put("IMG_1.jpg")
        XCTAssertEqual(url(try export().change), "IMG_1 2.jpg")
        XCTAssertEqual(message { try export() }, "IMG_1 2.jpg is in Export already")
        XCTAssertEqual(url(try export("a PICTURE").change), "IMG_1 3.jpg", "of the same size, but another one")
        XCTAssertEqual(listing(), ["IMG_1 2.jpg", "IMG_1 3.jpg", "IMG_1.jpg"])
        let long = String(repeating: "0123456789abcdef", count: 200_000)
        _ = try export(long, as: "long.jpg")
        XCTAssertEqual(message { try export(long, as: "long.jpg") }, "long.jpg is in Export already")
        XCTAssertEqual(url(try export(long.dropLast() + "!", as: "long.jpg").change), "long 2.jpg", "another one at its end")
    }

    /// The Trash and the disk may let them wait: neither is for the main thread.
    func testItsUndoAndRedoRunElsewhere() throws {
        ops.record(try export())
        let undo = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertEqual(undo.photos.map(\.leaves), [true])
        XCTAssertEqual(undo.photos.flatMap(\.files), [out.appendingPathComponent("IMG_1.jpg")])
        XCTAssertNil(undo.folder)
        try ops.finish(undo, with: FileOperations.perform(undo))
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        XCTAssertEqual(redo.folder, out)
        try ops.finish(redo, with: FileOperations.perform(redo))
        XCTAssertEqual(listing(), ["IMG_1.jpg"])
    }

    func testUndoTrashesTheExportAndRedoBringsItBack() throws {
        ops.record(try export())
        guard case .created(let url, let trashed?)? = try ops.undo() else { return XCTFail("not undone") }
        XCTAssertEqual(url.lastPathComponent, "IMG_1.jpg")
        XCTAssertEqual(listing(), [])
        XCTAssertEqual(try String(contentsOf: trashed, encoding: .utf8), "a picture", "in the Trash, and not deleted")
        XCTAssertTrue(FileOperations.itemExists(photo))
        XCTAssertEqual(try ops.redo(), .created(url, trashed: nil))
        XCTAssertEqual(try text("IMG_1.jpg"), "a picture")
        XCTAssertFalse(FileOperations.itemExists(trashed))
        // As often as one likes, and its name taken meanwhile.
        XCTAssertNotNil(try ops.undo())
        try put("IMG_1.jpg")
        XCTAssertEqual(self.url(try ops.redo()), "IMG_1 2.jpg")
        XCTAssertEqual(try text("IMG_1.jpg"), "not of an export")
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(), ["IMG_1.jpg"])
    }

    func testAnEditedExportStaysOnUndo() throws {
        ops.record(try export())
        try put("IMG_1.jpg", "retouched")
        XCTAssertEqual(message { try ops.undo() }, "IMG_1.jpg was replaced or edited since it was exported: left as it is")
        XCTAssertEqual(try text("IMG_1.jpg"), "retouched")
        // One that is gone, or on a disk without a Trash, holds up no older undo.
        ops.record(try export(as: "b.jpg"))
        try fm.removeItem(at: out.appendingPathComponent("b.jpg"))
        XCTAssertEqual(message { try ops.undo() }, "b.jpg is no longer there")
        XCTAssertEqual(ops.undoStack, [])
        ops.record(try export(as: "c.jpg"))
        (FileOperations.trashFolder, FileOperations.trashRefusal) = (nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP)))
        XCTAssertEqual(message { try ops.undo() }, "Cannot move c.jpg to the Trash: Operation not supported")
        XCTAssertEqual(try text("c.jpg"), "a picture")
        XCTAssertEqual(ops.undoStack, [])
    }

    func testAFolderThatCannotBeWrittenFailsBeforeDecoding() throws {
        try fm.createDirectory(at: out, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o555])
        func isRefused(_ folder: URL, _ why: String) {
            var decoded = false
            let said = message {
                try FileOperations.export(photo, toFolder: folder) {
                    decoded = true
                    return ("IMG_1.jpg", Data())
                }
            }
            XCTAssertEqual(said, "Cannot export IMG_1.CR3: \(why)")
            XCTAssertFalse(decoded, "decoded for nothing")
        }
        isRefused(out, "Permission denied")
        isRefused(out.appendingPathComponent("Web"), "cannot create the folder Web (Permission denied)")
        XCTAssertTrue(FileOperations.itemExists(out), "it was there before")
        try fm.removeItem(at: photo)
        XCTAssertEqual(message { try export() }, "IMG_1.CR3 is no longer there")
    }

    /// A picture that cannot be made, or that does not fit on the disk, leaves nothing: a folder made for it goes too, unless
    /// something else came into it, and one that was there stays.
    func testAShortWriteLeavesNothingBehind() throws {
        XCTAssertEqual(message { try FileOperations.export(photo, toFolder: out) { throw FileOperations.Failure("Damaged file") } },
                       "Cannot export IMG_1.CR3: Damaged file")
        XCTAssertFalse(FileOperations.itemExists(out))
        XCTAssertNotNil(message {
            try FileOperations.export(photo, toFolder: out) {
                try put("other.txt")
                throw FileOperations.Failure("Damaged file")
            }
        })
        XCTAssertEqual(listing(), ["other.txt"])
        try fm.removeItem(at: out.appendingPathComponent("other.txt"))
        var limit = rlimit(), before = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &before), 0)
        let handler = signal(SIGXFSZ, SIG_IGN)
        limit = rlimit(rlim_cur: 100_000, rlim_max: before.rlim_max)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &limit), 0)
        let said = message { try export(String(repeating: "x", count: 300_000)) }
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &before), 0)
        signal(SIGXFSZ, handler)
        XCTAssertEqual(said, "Cannot export IMG_1.CR3: File too large")
        XCTAssertTrue(FileOperations.itemExists(out))
        XCTAssertEqual(listing(), [])
        XCTAssertEqual(url(try export().change), "IMG_1.jpg")
    }
}
