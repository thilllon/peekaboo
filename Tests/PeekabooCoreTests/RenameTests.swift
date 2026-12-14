import XCTest
@testable import PeekabooCore

/// Renaming (#125): the template's placeholders and the names it refuses, and `FileOperations`' renames of a photo with
/// its companions and of a batch: never over another item, one change that one undo puts back whole. On temporary
/// directories.
final class RenameTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-rename-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    @discardableResult
    private func make(_ name: String, _ contents: String = "pixels") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func listing() -> [String] { ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }

    private func name(_ template: String, _ file: String = "IMG_0042.CR3", index: Int = 0, count: Int = 1,
                      capture: CaptureMetadata? = nil, modified: Double = 0) throws -> String {
        try RenameTemplate(template).name(for: root.appendingPathComponent(file), index: index, count: count,
                                          capture: capture, modified: modified)
    }

    // MARK: The template

    /// Every placeholder: the name's parts, the place in the batch (padded on request) and the capture metadata, whose
    /// camera name leaves out the body's serial number. The extension always stays.
    func testPlaceholders() throws {
        // 2024-08-20 12:15:58.48 on the camera's clock.
        let capture = CaptureMetadata(time: CaptureTime(local: 1_724_156_158.48, offsetMinutes: 120),
                                      camera: "Canon EOS R5m2 #032021001234")
        XCTAssertEqual(try name("{date}_{time}", capture: capture), "2024-08-20_121558.CR3")
        XCTAssertEqual(try name("{year}{month}{day}-{hour}{minute}{second}", capture: capture), "20240820-121558.CR3")
        XCTAssertEqual(try name("{camera} {stem}", capture: capture), "Canon EOS R5m2 IMG_0042.CR3")
        XCTAssertEqual(try name("Wedding-{index:3}-of-{count}", index: 6, count: 40), "Wedding-007-of-40.CR3")
        XCTAssertEqual(try name("{index}", index: 1233, count: 2000), "1234.CR3")
        XCTAssertEqual(try name("{name}"), "IMG_0042.CR3.CR3")
        XCTAssertEqual(try name("{ext}-{stem}"), "CR3-IMG_0042.CR3")
        XCTAssertEqual(try name("plain name"), "plain name.CR3")
        XCTAssertEqual(try name("no extension", "README"), "no extension")
        XCTAssertTrue(try RenameTemplate("{date}").readsCapture)
        XCTAssertFalse(try RenameTemplate("{stem}-{index:2}").readsCapture)
        XCTAssertTrue(try RenameTemplate("{stem}-{index:2}").numbers)
        XCTAssertFalse(try RenameTemplate("{date}").numbers)
    }

    /// A photo without a capture time takes its modification time in this Mac's time zone; one that names no camera, an
    /// empty `{camera}`.
    func testWithoutCaptureMetadata() throws {
        let modified = 1_700_000_000.0
        let date = Date(timeIntervalSince1970: modified)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let expected = String(format: "%04d-%02d-%02d_%02d%02d%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
        XCTAssertEqual(try name("{date}_{time}", modified: modified), expected + ".CR3")
        XCTAssertEqual(try name("{camera}_{stem}", capture: CaptureMetadata()), "_IMG_0042.CR3")
        XCTAssertEqual(try name("{camera}_{stem}", capture: CaptureMetadata(camera: "#1234")), "_IMG_0042.CR3")
    }

    /// One file name: `/` and `:` become `-`, white space around it goes; an empty, hidden or too long name and an
    /// unknown placeholder are refused.
    func testNamesItRefuses() throws {
        XCTAssertEqual(try name("  a/b:c  "), "a-b-c.CR3")
        XCTAssertEqual(try name("{camera}", capture: CaptureMetadata(camera: "AC/DC 1:1")), "AC-DC 1-1.CR3")
        XCTAssertThrowsError(try name("   "))
        XCTAssertThrowsError(try name("{camera}"))  // empty
        XCTAssertThrowsError(try name(".hidden"))
        XCTAssertThrowsError(try name(String(repeating: "x", count: 252)))
        XCTAssertEqual(try name(String(repeating: "x", count: 251)).utf8.count, 255)
        XCTAssertThrowsError(try RenameTemplate("{foo}")) { error in
            XCTAssertTrue("\(error)".hasPrefix("unknown placeholder {foo}"), "\(error)")
        }
        XCTAssertThrowsError(try RenameTemplate("{index:0}"))
        XCTAssertThrowsError(try RenameTemplate("{index:10}"))
        XCTAssertThrowsError(try RenameTemplate("a{stem"))
    }

    /// `file.rename` asks; `file.rename:<template>` renames without asking, and runs as a batch. A template the rename
    /// would refuse is no action (the config says why: `ConfigTests`).
    func testActions() throws {
        XCTAssertEqual(Action(id: "file.rename"), .rename(nil))
        XCTAssertEqual(Action(id: "file.rename:{date}_{index:3}"), .rename("{date}_{index:3}"))
        XCTAssertEqual(Action.rename("{date}_{index:3}").id, "file.rename:{date}_{index:3}")
        XCTAssertEqual(Action.rename(nil).id, "file.rename")
        XCTAssertEqual(Action(id: "batch.picks:file.rename"), .batch(.picks, .rename(nil)))
        XCTAssertEqual(Action(id: "batch.filtered:file.rename:{stem}-{index}"), .batch(.filtered, .rename("{stem}-{index}")))
        XCTAssertNil(Action(id: "file.rename:{foo}"))
        XCTAssertTrue(Action.rename(nil).isBatchable)
    }

    // MARK: Renaming files

    /// A photo is renamed with its companions under the new stem (a sidecar named after the RAW too); one undo puts every
    /// name back, one redo renames them again.
    func testARenameTakesTheCompanionsAlongAndUndoesWhole() throws {
        let jpeg = try make("IMG_0042.JPG"), raw = try make("IMG_0042.CR3"), xmp = try make("IMG_0042.xmp")
        let rawXMP = try make("IMG_0042.CR3.xmp")
        try make("other.jpg")
        let ops = FileOperations()
        let grouped = try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "Wedding-001.JPG",
                                                                      companions: [raw, xmp, rawXMP]))
        XCTAssertTrue(grouped.failures.isEmpty)
        XCTAssertEqual(grouped.change, .renamed(from: jpeg, to: root.appendingPathComponent("Wedding-001.JPG")))
        ops.record(grouped)
        XCTAssertEqual(listing(), ["Wedding-001.CR3", "Wedding-001.CR3.xmp", "Wedding-001.JPG", "Wedding-001.xmp", "other.jpg"])
        // With companions it runs off the main thread.
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let undone = try ops.finish(slow, with: FileOperations.perform(slow))
        XCTAssertEqual(undone, .renamed(from: jpeg, to: root.appendingPathComponent("Wedding-001.JPG")))
        XCTAssertEqual(listing(), ["IMG_0042.CR3", "IMG_0042.CR3.xmp", "IMG_0042.JPG", "IMG_0042.xmp", "other.jpg"])
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        _ = try ops.finish(redo, with: FileOperations.perform(redo))
        XCTAssertEqual(listing(), ["Wedding-001.CR3", "Wedding-001.CR3.xmp", "Wedding-001.JPG", "Wedding-001.xmp", "other.jpg"])
    }

    /// Nothing is ever renamed over another item: a name the photo or a companion would take that is taken (a dangling
    /// symbolic link included) renames nothing at all.
    func testATakenNameRenamesNothing() throws {
        let jpeg = try make("IMG_0042.JPG", "mine"), raw = try make("IMG_0042.CR3", "raw")
        try make("Wedding-001.CR3", "someone else's")
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "Wedding-001.JPG",
                                                                             companions: [raw]))) { error in
            XCTAssertEqual("\(error)", "IMG_0042.CR3: Wedding-001.CR3 is taken")
        }
        XCTAssertEqual(listing(), ["IMG_0042.CR3", "IMG_0042.JPG", "Wedding-001.CR3"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Wedding-001.CR3"), encoding: .utf8), "someone else's")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.JPG").path, withDestinationPath: "/nonexistent")
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "link.JPG")))
        // The exclusive rename itself, for a name taken after the check.
        XCTAssertThrowsError(try FileOperations.renameItem(jpeg, as: "Wedding-001.CR3")) { error in
            XCTAssertEqual("\(error)", "Cannot rename IMG_0042.JPG: Wedding-001.CR3 is taken")
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Wedding-001.CR3"), encoding: .utf8), "someone else's")
    }

    /// A name that differs only in letter case is the file's own (on a volume that ignores case): it is renamed. Another
    /// hard link to the same file is another name, and taken.
    func testALetterCaseRenameIsTheFilesOwn() throws {
        let jpeg = try make("img_0042.jpg")
        let renamed = try FileOperations.renameItem(jpeg, as: "IMG_0042.jpg")
        XCTAssertEqual(listing(), ["IMG_0042.jpg"])
        try fm.linkItem(at: renamed, to: root.appendingPathComponent("hardlink.jpg"))
        XCTAssertThrowsError(try FileOperations.renameItem(renamed, as: "hardlink.jpg"))
        XCTAssertEqual(listing(), ["IMG_0042.jpg", "hardlink.jpg"])
    }

    /// A batch's names are checked before any is made: two photos that would get one name, or a name another item has (a
    /// photo of the batch too), refuse the whole batch.
    func testConflictsAreFoundBeforeAnyRename() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        let same = [FileOperations.Rename(url: a, name: "x.jpg"), FileOperations.Rename(url: b, name: "X.jpg")]
        XCTAssertEqual(FileOperations.renameConflict(same)?.message, "a.jpg and b.jpg would both be X.jpg")
        let shifted = [FileOperations.Rename(url: a, name: "b.jpg"), FileOperations.Rename(url: b, name: "c.jpg"),
                       FileOperations.Rename(url: c, name: "d.jpg")]
        let conflict = try XCTUnwrap(FileOperations.renameConflict(shifted))
        XCTAssertEqual(conflict.message, "a.jpg: b.jpg is taken")
        XCTAssertEqual(conflict.count, 2)
        // The photo's own name, and its own name in another case, are no conflict.
        XCTAssertNil(FileOperations.renameConflict([FileOperations.Rename(url: a, name: "a.jpg"),
                                                    FileOperations.Rename(url: b, name: "B.jpg")]))
        XCTAssertEqual(listing(), ["a.jpg", "b.jpg", "c.jpg"])
    }

    /// A batch renames each photo with its companions, skips one whose name does not change, and is one change: one undo
    /// puts every name back, one redo renames them all again. A name taken by then fails for that photo alone, which stays.
    func testABatchIsOneChange() throws {
        let photos = try (1...4).map { try make("IMG_000\($0).JPG") }
        let raw = try make("IMG_0001.CR3")
        let template = try RenameTemplate("Day1-{index:2}")
        var renames = try template.renames(of: photos.enumerated().map { i, url in
            ImageFile(url: url, name: url.lastPathComponent, byteSize: 6, modified: 0, fileID: 0,
                      companions: i == 0 ? ["IMG_0001.CR3"] : [])
        }, captures: CaptureIndex())
        XCTAssertEqual(renames[0].companions, [raw])
        renames[2] = FileOperations.Rename(url: photos[2], name: "IMG_0003.JPG")  // unchanged
        try make("Day1-04.JPG")  // taken after the check
        let ops = FileOperations()
        let batch = FileOperations.renameAll(renames)
        ops.record(batch)
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.skipped, 1)
        XCTAssertEqual(batch.failures, ["Cannot rename IMG_0004.JPG: Day1-04.JPG is taken"])
        XCTAssertEqual(batch.inPlace, [photos[2], photos[3]])
        XCTAssertEqual(listing(), ["Day1-01.CR3", "Day1-01.JPG", "Day1-02.JPG", "Day1-04.JPG", "IMG_0003.JPG", "IMG_0004.JPG"])
        let undo = try XCTUnwrap(ops.takeSlowUndo())
        let undone = FileOperations.perform(undo)
        XCTAssertEqual(undone.inPlace, [photos[0], photos[1]])
        _ = try ops.finish(undo, with: undone)
        XCTAssertEqual(listing(), ["Day1-04.JPG", "IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.JPG", "IMG_0003.JPG", "IMG_0004.JPG"])
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        _ = try ops.finish(redo, with: FileOperations.perform(redo))
        XCTAssertEqual(listing(), ["Day1-01.CR3", "Day1-01.JPG", "Day1-02.JPG", "Day1-04.JPG", "IMG_0003.JPG", "IMG_0004.JPG"])
    }

    /// Undo never renames over a file that took the old name meanwhile: it fails, and the rename stays on the stack for
    /// another try. A file edited since its rename is left as it is (the change is dropped).
    func testUndoRefusesATakenOldNameAndAnEditedFile() throws {
        let a = try make("a.jpg")
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: a, name: "b.jpg")))
        try make("a.jpg", "a newcomer")
        XCTAssertThrowsError(try ops.undo()) { XCTAssertEqual("\($0)", "Cannot rename b.jpg: a.jpg is taken") }
        XCTAssertEqual(ops.undoStack.count, 1, "kept for another try")
        try fm.removeItem(at: root.appendingPathComponent("a.jpg"))
        XCTAssertEqual(try ops.undo(), .renamed(from: a, to: root.appendingPathComponent("b.jpg")))
        XCTAssertEqual(listing(), ["a.jpg"])
        _ = try ops.redo()
        XCTAssertEqual(listing(), ["b.jpg"])
        try Data("edited, longer".utf8).write(to: root.appendingPathComponent("b.jpg"))
        XCTAssertThrowsError(try ops.undo())
        XCTAssertTrue(ops.undoStack.isEmpty, "an edited file is left as it is")
        XCTAssertEqual(listing(), ["b.jpg"])
    }
}
