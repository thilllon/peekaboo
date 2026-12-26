import os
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
        FileOperations.beforeRenaming = nil
        FileOperations.renamesExclusively = true
        FolderScanner.pairsRawJPEG = true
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

    /// `{{` and `}}` are braces, so that a name with some can be asked for and kept; a lone `}` is itself.
    func testBracesOfANameAreEscaped() throws {
        XCTAssertEqual(RenameTemplate.escaped("{3F25}"), "{{3F25}}")
        for stem in ["{3F25}", "{date}", "a}b{c", "{{x}}", "}{"] {
            let template = try RenameTemplate(RenameTemplate.escaped(stem))
            XCTAssertEqual(try template.name(for: root.appendingPathComponent(stem + ".jpg"), index: 0, count: 1, capture: nil,
                                             modified: 0), stem + ".jpg")
            XCTAssertFalse(template.readsCapture)
        }
        XCTAssertEqual(try name("{{{stem}}} edited}"), "{IMG_0042} edited}.CR3")
        XCTAssertEqual(Action(id: "file.rename:{{x}}-{index}"), .rename("{{x}}-{index}"))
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
        // Letter case as the volume compares it: `ß` is `SS` there.
        _ = try FileOperations.rename(FileOperations.Rename(url: try make("Straße.jpg"), name: "STRASSE.jpg"))
        XCTAssertEqual(listing(), ["IMG_0042.jpg", "STRASSE.jpg", "hardlink.jpg"])
    }

    /// A batch's names are checked before any is made: two photos that would get one name, or a name another item has (a
    /// photo of the batch too), refuse the whole batch.
    func testConflictsAreFoundBeforeAnyRename() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        let same = [FileOperations.Rename(url: a, name: "x.jpg"), FileOperations.Rename(url: b, name: "X.jpg")]
        XCTAssertEqual(try FileOperations.renameConflict(same)?.message, "a.jpg and b.jpg would both be X.jpg")
        let shifted = [FileOperations.Rename(url: a, name: "b.jpg"), FileOperations.Rename(url: b, name: "c.jpg"),
                       FileOperations.Rename(url: c, name: "d.jpg")]
        let conflict = try XCTUnwrap(try FileOperations.renameConflict(shifted))
        XCTAssertEqual(conflict.message, "a.jpg: b.jpg is taken")
        XCTAssertEqual(conflict.count, 2)
        // The photo's own name, and its own name in another case, are no conflict.
        XCTAssertNil(try FileOperations.renameConflict([FileOperations.Rename(url: a, name: "a.jpg"),
                                                        FileOperations.Rename(url: b, name: "B.jpg")]))
        XCTAssertEqual(listing(), ["a.jpg", "b.jpg", "c.jpg"])
    }

    /// A batch renames each photo with its companions, skips one whose name does not change, and is one change: one undo
    /// puts every name back, one redo renames them all again. A name taken by then fails for that photo alone, which stays.
    func testABatchIsOneChange() throws {
        let photos = try (1...4).map { try make("IMG_000\($0).JPG") }
        let raw = try make("IMG_0001.CR3")
        let template = try RenameTemplate("Day1-{index:2}")
        let files = photos.enumerated().map { i, url in
            ImageFile(url: url, name: url.lastPathComponent, byteSize: 6, modified: 0, fileID: 0,
                      companions: i == 0 ? ["IMG_0001.CR3"] : [])
        }
        var asked = 0
        XCTAssertNil(try template.renames(of: files, captures: CaptureIndex()) { asked += 1; return asked == 3 }, "stopped")
        XCTAssertEqual(asked, 3, "asked before each file")
        var renames = try XCTUnwrap(try template.renames(of: files, captures: CaptureIndex()))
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
    /// another try. A file edited since its rename goes back too (nothing is lost by a name); another file under the new
    /// name does not (the change is dropped).
    func testUndoRefusesATakenOldNameAndAnotherFile() throws {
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
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("b.jpg"))
        try handle.write(contentsOf: Data("edited, longer".utf8))
        try handle.close()
        _ = try ops.undo()
        XCTAssertEqual(listing(), ["a.jpg"], "an edit does not keep the name")
        _ = try ops.redo()
        try make("new.jpg", "another photo")
        XCTAssertEqual(Darwin.rename(root.appendingPathComponent("new.jpg").path, root.appendingPathComponent("b.jpg").path), 0)
        XCTAssertThrowsError(try ops.undo()) {
            XCTAssertEqual("\($0)", "b.jpg was replaced since it was renamed: left as it is")
        }
        XCTAssertTrue(ops.undoStack.isEmpty)
        XCTAssertEqual(listing(), ["b.jpg"])
    }

    // MARK: Stems

    /// The stem is what must be free: another shot's RAW or sidecar of the new stem would become the photo's (#107), and
    /// go to the Trash with it. An image of any other type is in the way too.
    func testAStemOfAnotherShotIsTaken() throws {
        let photo = try make("img00.jpg")
        for other in ["Other.CR3", "Other.xmp", "Other.NEF.xmp", "Other.png"] {
            let file = try make(other)
            XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: photo, name: "other.jpg")), other) {
                XCTAssertEqual("\($0)", "img00.jpg: the name other is taken by \(other)")
            }
            XCTAssertEqual(listing(), [other, "img00.jpg"].sorted())
            try fm.removeItem(at: file)
        }
        // A file that no listing pairs with a photo is not.
        try make("other.txt")
        _ = try FileOperations.rename(FileOperations.Rename(url: photo, name: "other.jpg"))
        XCTAssertEqual(listing(), ["other.jpg", "other.txt"])
    }

    /// Two photos of a batch may not get one stem, whatever their types, unless they share one already (a RAW and a JPEG
    /// browsed apart, `pair_raw_jpeg = false`).
    func testTwoPhotosOfABatchDoNotBecomeAPair() throws {
        let jpeg = try make("IMG_0001.JPG"), raw = try make("DSC_9.CR3"), xmp = try make("DSC_9.xmp")
        let conflict = try XCTUnwrap(try FileOperations.renameConflict([
            FileOperations.Rename(url: jpeg, name: "2024.JPG"), FileOperations.Rename(url: raw, name: "2024.CR3", companions: [xmp]),
        ]))
        XCTAssertEqual(conflict.message, "IMG_0001.JPG and DSC_9.CR3 would both be named 2024")
        XCTAssertEqual(conflict.count, 1)
        let own = try make("DSC_9.JPG")
        let apart = [FileOperations.Rename(url: own, name: "x_DSC_9.JPG"),
                     FileOperations.Rename(url: raw, name: "x_DSC_9.CR3", companions: [xmp])]
        XCTAssertNil(try FileOperations.renameConflict(apart))
        let batch = FileOperations.renameAll(apart)
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(batch.renames[xmp]?.lastPathComponent, "x_DSC_9.xmp")
        XCTAssertEqual(listing(), ["IMG_0001.JPG", "x_DSC_9.CR3", "x_DSC_9.JPG", "x_DSC_9.xmp"])
    }

    /// The listing tells stems that differ in letter case apart, while a lookup on the default volume does not: a sidecar of
    /// such a stem stays with its own shot, no photo gets another shot's stem by a change of case, and two of a batch may
    /// keep theirs apart, not share one.
    func testStemsThatDifferInLetterCaseAreTwoShots() throws {
        let jpeg = try make("IMG_1.JPG"), raw = try make("img_1.CR3"), other = try make("IMG_2.JPG")
        try make("IMG_2.XMP")
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "img_1.JPG"))) {
            XCTAssertEqual("\($0)", "IMG_1.JPG: the name img_1 is taken by img_1.CR3")
        }
        let xmp = try make("img_1.xmp")
        let renames = [FileOperations.Rename(url: jpeg, name: "x-IMG_1.JPG"),
                       FileOperations.Rename(url: raw, name: "x-img_1.CR3", companions: [xmp]),
                       FileOperations.Rename(url: other, name: "x-IMG_2.JPG")]
        XCTAssertNil(try FileOperations.renameConflict(renames))
        let one = [FileOperations.Rename(url: jpeg, name: "x.JPG"), FileOperations.Rename(url: raw, name: "x.CR3", companions: [xmp])]
        XCTAssertEqual(try FileOperations.renameConflict(one)?.message, "IMG_1.JPG and img_1.CR3 would both be named x")
        let ops = FileOperations()
        let batch = FileOperations.renameAll(renames)
        XCTAssertEqual(batch.failures + batch.notes, [])
        XCTAssertNil(batch.renames[root.appendingPathComponent("IMG_1.xmp")], "the JPEG took the other shot's sidecar")
        XCTAssertEqual(listing(), ["x-IMG_1.JPG", "x-IMG_2.JPG", "x-IMG_2.XMP", "x-img_1.CR3", "x-img_1.xmp"])
        ops.record(batch)
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.JPG", "IMG_2.JPG", "IMG_2.XMP", "img_1.CR3", "img_1.xmp"])
        // Its own stem in another case is no other shot's, with the RAW beside it browsed apart.
        try make("IMG_1.CR3")
        FolderScanner.pairsRawJPEG = false
        _ = try FileOperations.rename(FileOperations.Rename(url: root.appendingPathComponent("IMG_2.JPG"), name: "img_2.JPG"))
        XCTAssertEqual(listing().suffix(2), ["img_2.JPG", "img_2.XMP"])
        // Two images of one stem, one of which gets it in another case: the other goes back while that one still has it.
        ops.record(FileOperations.renameAll([FileOperations.Rename(url: try make("b.heic"), name: "B.heic"),
                                             FileOperations.Rename(url: try make("b.png"), name: "c.png")]))
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing().filter { $0.hasPrefix("b") }, ["b.heic", "b.png"])
    }

    /// `W.CR3.xmp` is the sidecar of `W.CR3.jpg`, when there is one, before it is that of `W.CR3`: it stays with it, no RAW
    /// gets a name whose sidecar would be that image's, and a batch does not take along the one it just gave another photo.
    func testASidecarNamedAfterAnImage() throws {
        let raw = try make("W.CR3")
        try make("W.CR3.jpg")
        let xmp = try make("W.CR3.xmp", "of W.CR3.jpg")
        _ = try FileOperations.rename(FileOperations.Rename(url: raw, name: "X.CR3"))
        XCTAssertEqual(listing(), ["W.CR3.jpg", "W.CR3.xmp", "X.CR3"])
        try fm.removeItem(at: xmp)
        let other = try make("a.CR3"), own = try make("a.CR3.xmp")
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: other, name: "W.CR3", companions: [own]))) {
            XCTAssertEqual("\($0)", "a.CR3: the name W.CR3 is taken by W.CR3.jpg")
        }
        let jpeg = try make("c.jpg"), sidecar = try make("c.xmp", "of c.jpg")
        let batch = FileOperations.renameAll([
            FileOperations.Rename(url: jpeg, name: "X.CR3.jpg", companions: [sidecar]),
            FileOperations.Rename(url: root.appendingPathComponent("X.CR3"), name: "Y.CR3"),
        ])
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(listing(), ["W.CR3.jpg", "X.CR3.jpg", "X.CR3.xmp", "Y.CR3", "a.CR3", "a.CR3.xmp"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("X.CR3.xmp"), encoding: .utf8), "of c.jpg")
    }

    /// Undo and redo ask for the whole stem, as the rename did: beside a RAW or a sidecar that another shot brought under it
    /// meanwhile, the photo would be taken for that shot's. They wait for another try; of a batch, that photo alone does.
    func testUndoAndRedoStayClearOfAnotherShot() throws {
        let jpeg = try make("IMG_1.JPG"), other = try make("IMG_2.JPG")
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W-1.JPG")))
        let raw = try make("IMG_1.CR3", "another shot")
        XCTAssertThrowsError(try ops.undo()) {
            XCTAssertEqual("\($0)", "Cannot rename W-1.JPG: the name IMG_1 is taken by IMG_1.CR3")
        }
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_2.JPG", "W-1.JPG"])
        try fm.removeItem(at: raw)
        _ = try ops.undo()
        let xmp = try make("W-1.xmp", "another shot's")
        XCTAssertThrowsError(try ops.redo()) {
            XCTAssertEqual("\($0)", "Cannot rename IMG_1.JPG: the name W-1 is taken by W-1.xmp")
        }
        try fm.removeItem(at: xmp)
        XCTAssertEqual(listing(), ["IMG_1.JPG", "IMG_2.JPG"])
        ops.record(FileOperations.renameAll([FileOperations.Rename(url: jpeg, name: "W-1.JPG"),
                                             FileOperations.Rename(url: other, name: "W-2.JPG")]))
        try make("IMG_2.CR3", "another shot")
        XCTAssertEqual(try undoOnce(ops).failures, ["Cannot rename W-2.JPG: the name IMG_2 is taken by IMG_2.CR3"])
        XCTAssertEqual(listing(), ["IMG_1.JPG", "IMG_2.CR3", "W-2.JPG"])
        XCTAssertEqual(ops.undoStack.count, 1, "kept for another try")
    }

    /// What came to a name that a batch had given away is another shot's, though a photo of that name was beside the others
    /// when they left: the undo pairs none of them with it.
    func testANewcomerIsNotTheNeighbourABatchTookAway() throws {
        let ops = FileOperations()
        func batch(_ first: FileOperations.Rename, _ second: FileOperations.Rename) {
            ops.record(FileOperations.renameAll([first, second]))
        }
        batch(FileOperations.Rename(url: try make("b.DNG"), name: "1.DNG"),
              FileOperations.Rename(url: try make("b.JPG"), name: "2.JPG", companions: [try make("b.CR3")]))
        let jpeg = try make("b.JPG", "another shot")
        XCTAssertEqual(try undoOnce(ops).failures, ["Cannot rename 1.DNG: the name b is taken by b.JPG",
                                                    "Cannot rename 2.JPG: b.JPG is taken"])
        XCTAssertEqual(listing(), ["1.DNG", "2.CR3", "2.JPG", "b.JPG"])
        try fm.removeItem(at: jpeg)
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["b.CR3", "b.DNG", "b.JPG"])
        FolderScanner.pairsRawJPEG = false
        batch(FileOperations.Rename(url: try make("a.nef"), name: "3.nef", companions: [try make("a.xmp")]),
              FileOperations.Rename(url: try make("a.jpg"), name: "4.jpg"))
        let sidecar = try make("a.xmp", "another shot's")
        XCTAssertEqual(try undoOnce(ops).failures, ["Cannot rename 3.xmp: a.xmp is taken (3.nef left as it is)",
                                                    "Cannot rename 4.jpg: the name a is taken by a.xmp"])
        try fm.removeItem(at: sidecar)
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["a.jpg", "a.nef", "a.xmp", "b.CR3", "b.DNG", "b.JPG"])
    }

    /// What is beside a photo's old name without being the listing's to pair with it does not keep the photo from going back:
    /// the sidecar that a shot got since whose stem differs in letter case alone, the one that a RAW left there got since.
    /// Once that RAW is gone, its sidecar would be the photo's.
    func testWhatTheListingWouldNotPairIsNotInTheWayOfAnUndo() throws {
        FolderScanner.pairsRawJPEG = false
        let ops = FileOperations()
        try make("img_1.JPG")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("IMG_1.CR3"), name: "W-1.CR3")))
        try make("img_1.xmp")
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "img_1.JPG", "img_1.xmp"])
        let raw = try make("IMG_2.NEF")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("IMG_2.JPG"), name: "W-2.JPG")))
        let xmp = try make("IMG_2.xmp", "the RAW's")
        try fm.removeItem(at: raw)
        XCTAssertThrowsError(try ops.undo()) {
            XCTAssertEqual("\($0)", "Cannot rename W-2.JPG: the name IMG_2 is taken by IMG_2.xmp")
        }
        try make("IMG_2.NEF")
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(try FolderScanner.scan(root).first { $0.name == "IMG_2.NEF" }?.companions, [xmp.lastPathComponent])
    }

    /// What another app puts beside a photo, under its new stem or the one its sidecar names, after the names of a batch
    /// were checked is told; so is a RAW it took away since the folder was listed.
    func testWhatCameOrWentMeanwhileIsTold() throws {
        let photos = [try make("IMG_1.JPG"), try make("IMG_2.JPG")]
        try make("IMG_1.JPG.xmp")
        FileOperations.beforeRenaming = { [root] _, name in
            guard name == "W-2.JPG" else { return }
            for name in ["W-1.CR3", "W-1.JPG.ARW"] { try? Data("new".utf8).write(to: root!.appendingPathComponent(name)) }
        }
        let batch = FileOperations.renameAll([
            FileOperations.Rename(url: photos[0], name: "W-1.JPG", companions: [root.appendingPathComponent("IMG_1.CR3")]),
            FileOperations.Rename(url: photos[1], name: "W-2.JPG"),
        ])
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(batch.notes, ["IMG_1.CR3 is no longer there", "W-1.CR3 came meanwhile, beside W-1.JPG",
                                     "W-1.JPG.ARW came meanwhile, beside W-1.JPG"])
    }

    /// A folder named like an image is in no listing, so in nobody's way; in a folder that cannot be listed no name is known
    /// to be free, and nothing is renamed.
    func testFoldersInTheWay() throws {
        let photo = try make("a.jpg")
        try fm.createDirectory(at: root.appendingPathComponent("W.CR3"), withIntermediateDirectories: false)
        let renamed = try FileOperations.rename(FileOperations.Rename(url: photo, name: "W.jpg"))
        XCTAssertEqual(renamed.failures, [])
        XCTAssertEqual(chmod(root.path, 0o300), 0)
        defer { chmod(root.path, 0o700) }
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: root.appendingPathComponent("W.jpg"), name: "b.jpg"))) {
            XCTAssertTrue("\($0)".hasPrefix("Cannot list \(root.lastPathComponent): "), "\($0)")
        }
    }

    /// A name holds 255 UTF-16 units of its decomposed form (three for `한`), as APFS counts, whatever its bytes: a photo whose
    /// name is that long is renamed, and goes back.
    func testALongHangulNameGoesBack() throws {
        let stem = String(repeating: "한", count: 83)
        let photo = try make((stem + ".jpg").decomposedStringWithCanonicalMapping)
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: photo, name: "W.jpg")))
        XCTAssertEqual(listing(), ["W.jpg"])
        _ = try ops.undo()
        XCTAssertEqual(listing().map(\.precomposedStringWithCanonicalMapping), [stem + ".jpg"])
        XCTAssertEqual(try name(stem, "a.jpg"), stem + ".jpg")
        XCTAssertThrowsError(try name(stem + "한", "a.jpg"))
        let kana = String(repeating: "か", count: 200) + ".jpg"  // 604 bytes
        _ = try FileOperations.rename(FileOperations.Rename(url: photo, name: kana))
        XCTAssertEqual(listing(), [kana])
    }

    /// The undo of a rename knows its file by volume and inode. A card put in again may come back under another device number:
    /// there it is the file with the size and time it had, too.
    func testAFileOfACardPutInAgainIsStillThatFile() throws {
        var st = stat()
        XCTAssertEqual(lstat(try make("a.jpg").path, &st), 0)
        let renamed = FileOperations.Stamp(st)
        st.st_size += 1
        XCTAssertTrue(FileOperations.Stamp(st).isSameFile(as: renamed), "edited since")
        st.st_dev += 1
        XCTAssertFalse(FileOperations.Stamp(st).isSameFile(as: renamed), "another card's")
        st.st_size -= 1
        XCTAssertTrue(FileOperations.Stamp(st).isSameFile(as: renamed), "put in again")
        st.st_ino += 1
        XCTAssertFalse(FileOperations.Stamp(st).isSameFile(as: renamed), "another file")
    }

    // MARK: A photo and its companions, all or none

    private func undoOnce(_ ops: FileOperations) throws -> FileOperations.SlowResult {
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let result = FileOperations.perform(slow)
        _ = try ops.finish(slow, with: result)
        return result
    }

    /// A companion that cannot be renamed (a locked RAW, a name that is too long, one taken after the check) leaves the
    /// photo and the others as they are; in a batch, the other photos are renamed.
    func testAPhotoIsRenamedWithAllItsCompanionsOrNotAtAll() throws {
        let jpeg = try make("IMG_1.JPG"), raw = try make("IMG_1.CR3"), xmp = try make("IMG_1.CR3.xmp")
        let other = try make("IMG_2.JPG")
        let before = listing()
        let rename = FileOperations.Rename(url: jpeg, name: "W-1.JPG", companions: [raw, xmp])
        XCTAssertEqual(lchflags(raw.path, UInt32(UF_IMMUTABLE)), 0)
        let batch = FileOperations.renameAll([rename, FileOperations.Rename(url: other, name: "W-2.JPG")])
        XCTAssertEqual(lchflags(raw.path, 0), 0)
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.failures, ["Cannot rename IMG_1.CR3: Operation not permitted (it is locked) (IMG_1.JPG left as it is)"])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.CR3.xmp", "IMG_1.JPG", "W-2.JPG"])
        _ = FileOperations.renameAll([FileOperations.Rename(url: root.appendingPathComponent("W-2.JPG"), name: "IMG_2.JPG")])

        let long = String(repeating: "x", count: 251)
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: long + ".JPG", companions: [raw, xmp]))) {
            XCTAssertTrue("\($0)".hasSuffix("is longer than a file name may be"), "\($0)")
        }
        XCTAssertEqual(listing(), before)

        FileOperations.beforeRenaming = { [root] url, name in
            if url == xmp, name == "W-1.CR3.xmp" { try? Data("new".utf8).write(to: root!.appendingPathComponent(name)) }
        }
        var reported: [String] = []
        XCTAssertThrowsError(try FileOperations.rename(rename) { reported.append("\($0.lastPathComponent) > \($1.lastPathComponent)") }) {
            XCTAssertEqual("\($0)", "Cannot rename IMG_1.CR3.xmp: W-1.CR3.xmp is taken (IMG_1.JPG left as it is)")
        }
        XCTAssertEqual(listing(), (before + ["W-1.CR3.xmp"]).sorted(), "those renamed before it have their names back")
        XCTAssertEqual(reported, ["IMG_1.JPG > W-1.JPG", "IMG_1.CR3 > W-1.CR3", "W-1.CR3 > IMG_1.CR3", "W-1.JPG > IMG_1.JPG"],
                       "each name as soon as it changes, one taken back too")
    }

    /// A photo whose rename failed halfway and could not be taken back whole: what kept the new name is told, and is a change
    /// of its own, whose undo (first, before the rest of its batch) puts it back with the rest of the photo. Nothing redoes
    /// that. The same when an undo fails so.
    func testAPhotoThatWasSplitIsPutTogetherAgain() throws {
        let jpeg = try make("IMG_1.JPG"), raw = try make("IMG_1.CR3"), other = try make("IMG_2.JPG")
        // The RAW's new name is taken meanwhile, and the JPEG, renamed before it, is locked by then.
        func fail(_ file: URL, as taken: String, locking renamed: String) {
            FileOperations.beforeRenaming = { [root] url, name in
                guard url == file, name == taken else { return }
                try? Data("new".utf8).write(to: root!.appendingPathComponent(taken))
                lchflags(root!.appendingPathComponent(renamed).path, UInt32(UF_IMMUTABLE))
            }
        }
        func pass(_ taken: String, unlocking renamed: String) throws {
            FileOperations.beforeRenaming = nil
            XCTAssertEqual(lchflags(root.appendingPathComponent(renamed).path, 0), 0)
            try fm.removeItem(at: root.appendingPathComponent(taken))
        }
        let ops = FileOperations()
        fail(raw, as: "W-1.CR3", locking: "W-1.JPG")
        let batch = FileOperations.renameAll([FileOperations.Rename(url: jpeg, name: "W-1.JPG", companions: [raw]),
                                              FileOperations.Rename(url: other, name: "W-2.JPG")])
        XCTAssertEqual(batch.failures, ["Cannot rename IMG_1.CR3: W-1.CR3 is taken (IMG_1.JPG is split: W-1.JPG could not be "
                                        + "renamed back, undo tries again)"])
        XCTAssertEqual(Set(batch.photos.map(\.to.lastPathComponent)), ["W-1.JPG", "W-2.JPG"], "both have other names now")
        ops.record(batch)
        try pass("W-1.CR3", unlocking: "W-1.JPG")
        XCTAssertEqual(listing(), ["IMG_1.CR3", "W-1.JPG", "W-2.JPG"])
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.JPG", "W-2.JPG"])
        XCTAssertEqual(ops.redoStack, [])
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.JPG", "IMG_2.JPG"])

        ops.record(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W-1.JPG", companions: [raw])))
        fail(root.appendingPathComponent("W-1.CR3"), as: "IMG_1.CR3", locking: "IMG_1.JPG")
        XCTAssertThrowsError(try undoOnce(ops))
        try pass("IMG_1.CR3", unlocking: "IMG_1.JPG")
        XCTAssertEqual(listing(), ["IMG_1.JPG", "IMG_2.JPG", "W-1.CR3"])
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_2.JPG", "W-1.CR3", "W-1.JPG"], "together again")
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.JPG", "IMG_2.JPG"])

        // Only a sidecar kept the new name, and the old one is taken once more.
        let xmp = try make("IMG_1.xmp"), rawXMP = try make("IMG_1.CR3.xmp")
        fail(rawXMP, as: "W-1.CR3.xmp", locking: "W-1.xmp")
        let rename = FileOperations.Rename(url: jpeg, name: "W-1.JPG", companions: [xmp, rawXMP])
        let split = try FileOperations.rename(rename)
        XCTAssertTrue(split.isSplit)
        ops.record(split)
        try pass("W-1.CR3.xmp", unlocking: "W-1.xmp")
        try make("IMG_1.xmp", "a newcomer")
        XCTAssertThrowsError(try undoOnce(ops)) { XCTAssertEqual("\($0)", "Cannot rename W-1.xmp: IMG_1.xmp is taken") }
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.CR3.xmp", "IMG_1.JPG", "IMG_1.xmp", "IMG_2.JPG", "W-1.xmp"])
        try fm.removeItem(at: xmp)
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.CR3.xmp", "IMG_1.JPG", "IMG_1.xmp", "IMG_2.JPG"])
    }

    /// The sidecars a photo has by the time it is renamed, or its rename undone or redone, go along whether they were
    /// listed, edited or made since; and one that cannot go back keeps the whole photo under its new name, for another try.
    func testTheSidecarsAPhotoHasByNowGoAlong() throws {
        let raw = try make("a.nef")
        let old = try make("a.xmp", "rated 4")
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: raw, name: "W.nef")))  // listed without its sidecar
        XCTAssertEqual(listing(), ["W.nef", "W.xmp"])
        // Written over, as every sidecar write is, and one more made.
        let written = root.appendingPathComponent("W.xmp")
        try fm.removeItem(at: written)
        try make("W.xmp", "rated 2, longer")
        try make("W.nef.xmp", "darktable's")
        try make("a.xmp", "a newcomer")
        XCTAssertThrowsError(try undoOnce(ops)) {
            XCTAssertEqual("\($0)", "Cannot rename W.xmp: a.xmp is taken (W.nef left as it is)")
        }
        XCTAssertEqual(listing(), ["W.nef", "W.nef.xmp", "W.xmp", "a.xmp"])
        XCTAssertEqual(ops.undoStack.count, 1, "kept for another try")
        try fm.removeItem(at: old)
        let undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures, [])
        XCTAssertEqual(undone.renames.count, 3)
        XCTAssertEqual(listing(), ["a.nef", "a.nef.xmp", "a.xmp"])
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "rated 2, longer")
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        _ = try ops.finish(redo, with: FileOperations.perform(redo))
        XCTAssertEqual(listing(), ["W.nef", "W.nef.xmp", "W.xmp"])
    }

    /// A JPEG renamed alone (opened on its own, #91, or not paired) leaves the RAW of its stem, and the sidecar, which is the
    /// RAW's; told when the listing would have paired them. It goes back beside them, with the sidecars they got since.
    func testAJPEGRenamedAloneLeavesItsRAWAndGoesBackBesideIt() throws {
        let jpeg = try make("a.jpg")
        try make("a.nef")
        try make("a.xmp")
        let ops = FileOperations()
        for (pairs, told) in [(true, ["a.nef keeps its name"]), (false, [])] {
            FolderScanner.pairsRawJPEG = pairs
            let grouped = try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W.jpg"))
            XCTAssertEqual(grouped.failures, told)
            ops.record(grouped)
            XCTAssertEqual(listing().prefix(3), ["W.jpg", "a.nef", pairs ? "a.xmp" : "a.nef.xmp"])
            try make("a.nef.xmp", "darktable's")
            XCTAssertEqual(try undoOnce(ops).failures, [])
            XCTAssertEqual(listing(), ["a.jpg", "a.nef", "a.nef.xmp", "a.xmp"])
        }
    }

    /// What the listing had with a photo, or with no one, and does not go along is told, once; nothing else is.
    func testWhatStaysBehindIsTold() throws {
        func leaves(_ names: [String], beside others: [String], _ line: UInt = #line) throws -> [String] {
            let photos = try names.map { try make($0) }
            for name in others { try make(name) }
            defer { for name in listing() { try? fm.removeItem(at: root.appendingPathComponent(name)) } }
            let batch = FileOperations.renameAll(photos.enumerated().map {
                FileOperations.Rename(url: $1, name: "W\($0).\($1.pathExtension)")
            })
            XCTAssertEqual(batch.count, names.count, "\(batch.failures)", line: line)
            return batch.notes
        }
        // Several images have the stem: its sidecar is no one's.
        XCTAssertEqual(try leaves(["a.png", "a.tif"], beside: ["a.xmp"]), ["a.xmp keeps its name"])
        // A RAW that is not the pair's, or a JPEG beside a pair, stands for itself.
        for photo in ["a.dng", "a.jpg"] {
            XCTAssertEqual(try leaves([photo], beside: ["a.JPEG", "a.cr3", "a.xmp"]), [], photo)
        }
        XCTAssertEqual(try leaves(["a.cr3"], beside: ["a.jpg", "a.jpg.xmp"]), ["a.jpg keeps its name"])

        // A pair whose stem got another RAW and a sidecar since: the listing has the first RAW with the JPEG, and the sidecar.
        for (raw, told) in [("W.arw", "W.arw"), ("W.nef", "W.xmp")] {
            let ops = FileOperations()
            ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("a.jpg"), name: "W.jpg",
                                                                       companions: [try make("a.dng")])))
            try make(raw)
            try make("W.xmp")
            let undone = try undoOnce(ops)
            XCTAssertEqual(undone.failures + undone.notes, ["\(told) keeps its name"])
            XCTAssertEqual(listing(), [raw, "W.xmp", "a.dng", "a.jpg"].sorted())
            for name in listing() { try fm.removeItem(at: root.appendingPathComponent(name)) }
        }
    }

    /// A sidecar a photo got since does not go back (or on) with it to a stem where the listing would take it for the RAW's
    /// that the photo left there, nor to a name it cannot have: it stays, which is told, instead of becoming another photo's
    /// or being in the way of the undo for good. The photo has it again once it has that name again.
    func testASidecarMadeSinceDoesNotBecomeANeighbours() throws {
        FolderScanner.pairsRawJPEG = false
        let ops = FileOperations()
        func redoOnce() throws -> FileOperations.SlowResult {
            let slow = try XCTUnwrap(ops.takeSlowRedo())
            let done = FileOperations.perform(slow)
            _ = try ops.finish(slow, with: done)
            return done
        }
        let jpeg = try make("a.jpg")
        try make("a.nef")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W.jpg")))
        try make("W.xmp", "the JPEG's")
        for sidecars in [[], ["a.xmp"]] {
            for name in sidecars { try make(name, "the RAW's") }
            XCTAssertEqual(try undoOnce(ops).notes, ["W.xmp keeps its name"])
            XCTAssertEqual(listing(), ["W.xmp", "a.jpg", "a.nef"] + sidecars)
            XCTAssertEqual(try redoOnce().notes, [])
            XCTAssertEqual(listing(), ["W.jpg", "W.xmp", "a.nef"] + sidecars)
        }
        // The RAW goes away: the JPEG has its sidecar there, whose new name is taken by the one it left.
        XCTAssertEqual(try undoOnce(ops).notes, ["W.xmp keeps its name"])
        try fm.removeItem(at: root.appendingPathComponent("a.nef"))
        XCTAssertEqual(try redoOnce().notes, ["a.xmp keeps its name"])
        XCTAssertEqual(listing(), ["W.jpg", "W.xmp", "a.xmp"])
        // On the way to the new name: a RAW that came beside the photo there.
        for name in ["W.xmp", "a.xmp"] { try fm.removeItem(at: root.appendingPathComponent(name)) }
        try make("W.nef")
        XCTAssertEqual(try undoOnce(ops).notes, [])
        try make("a.xmp", "the JPEG's")
        XCTAssertEqual(try redoOnce().notes, ["a.xmp keeps its name"])
        XCTAssertEqual(listing(), ["W.jpg", "W.nef", "a.xmp"])
        // In a batch, whose undo puts the RAW back after the JPEG.
        ops.record(FileOperations.renameAll(try [("b.nef", "1.nef"), ("b.jpg", "2.jpg")].map {
            FileOperations.Rename(url: try make($0), name: $1)
        }))
        try make("2.xmp", "the JPEG's")
        XCTAssertEqual(try undoOnce(ops).notes, ["2.xmp keeps its name"])
        XCTAssertEqual(listing(), ["2.xmp", "W.jpg", "W.nef", "a.xmp", "b.jpg", "b.nef"])
        // A new name so long that the sidecar cannot have it.
        let long = String(repeating: "n", count: 250) + ".png"
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("c.png"), name: long)))
        XCTAssertEqual(try undoOnce(ops).failures, [])
        try make("c.png.xmp")
        XCTAssertEqual(try redoOnce().notes, ["c.png.xmp keeps its name"])
        XCTAssertTrue(listing().contains(long))
    }

    /// A mark set, or a copy made, while a batch renames the photos follows them on the undo stack: undone first, the batch
    /// after it. The same for one set while the batch is undone.
    func testChangesMadeWhileABatchRunsFollowIt() throws {
        let photo = try make("a.jpg")
        let ops = FileOperations()
        func tag(_ url: URL, _ name: String) throws {
            try ops.setTags(FileOperations.Tags(names: [name]), of: url)
            guard FileOperations.tags(of: url).names == [name] else { throw XCTSkip("volume does not store Finder tags") }
        }
        let since = ops.recordedChanges
        try tag(photo, "two stars")
        let batch = FileOperations.renameAll([FileOperations.Rename(url: photo, name: "W.jpg")])
        ops.record(batch, since: since)
        let renamed = root.appendingPathComponent("W.jpg")
        guard case .tagged(let url, _, _)? = try ops.undo() else { return XCTFail("the mark is undone first") }
        XCTAssertEqual(url, renamed)
        XCTAssertEqual(FileOperations.tags(of: renamed).names, [])
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        try tag(renamed, "three")
        _ = try ops.finish(slow, with: FileOperations.perform(slow))
        XCTAssertEqual(listing(), ["a.jpg"])
        _ = try ops.undo()
        XCTAssertEqual(FileOperations.tags(of: photo).names, [])
    }

    /// The folder's tag read finds a photo that a rename has taken meanwhile, and its sidecar, and looks up no photo that is
    /// where it was listed.
    func testTheTagReadFollowsARename() throws {
        try FileOperations().setTags(FileOperations.Tags(names: ["Pick"]), of: try make("W.nef"))
        guard FileOperations.isPicked(root.appendingPathComponent("W.nef")) else { throw XCTSkip("volume does not store Finder tags") }
        try make("W.xmp", "<rdf:Description xmp:Rating=\"4\"/>")
        try make("a.jpg")
        let listed = ["a.jpg", "gone.jpg", "img.nef"].map { FileOperations.imageFile(at: root.appendingPathComponent($0)) }
        let asked = OSAllocatedUnfairLock(initialState: Set<String>())
        let marks = FileOperations.marks(of: listed, star: "★", sidecars: true) { [root] url in
            _ = asked.withLock { $0.insert(url.lastPathComponent) }
            return url.lastPathComponent == "img.nef" ? root!.appendingPathComponent("W.nef") : url
        }
        XCTAssertEqual(marks, [CullMarks(), CullMarks(), CullMarks(pick: true, fileRating: 4, fromSidecar: true)])
        XCTAssertEqual(asked.withLock { $0 }, ["gone.jpg", "img.nef"])
    }

    /// Without exclusive renames (some network volumes): a taken name, a dangling link too, is still refused, and a
    /// letter-case rename made.
    func testWithoutExclusiveRenames() throws {
        FileOperations.renamesExclusively = false
        let photo = try make("a.jpg", "mine")
        try make("b.jpg", "theirs")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.jpg").path, withDestinationPath: "/nonexistent")
        for name in ["b.jpg", "link.jpg"] {
            XCTAssertThrowsError(try FileOperations.renameItem(photo, as: name)) {
                XCTAssertEqual("\($0)", "Cannot rename a.jpg: \(name) is taken")
            }
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.jpg"), encoding: .utf8), "theirs")
        // A lookup that fails says nothing: the name is not taken for free.
        let long = String(repeating: "x", count: 300) + ".jpg"
        XCTAssertThrowsError(try FileOperations.renameItem(photo, as: long)) {
            XCTAssertEqual("\($0)", "Cannot rename a.jpg: \(long) is taken")
        }
        XCTAssertEqual(try FileOperations.renameItem(photo, as: "A.jpg").lastPathComponent, "A.jpg")
        XCTAssertEqual(try FileOperations.renameItem(root.appendingPathComponent("A.jpg"), as: "c.jpg").lastPathComponent, "c.jpg")
        XCTAssertEqual(listing(), ["b.jpg", "c.jpg", "link.jpg"])
    }

    /// Stopped (the app quits), an undo ends before its next photo: what is left stays on the stack.
    func testAStoppedUndoKeepsTheRest() throws {
        let photos = try (1...3).map { try make("\($0).jpg") }
        let ops = FileOperations()
        ops.record(FileOperations.renameAll(photos.enumerated().map { FileOperations.Rename(url: $1, name: "W\($0).jpg") }))
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        var done = 0
        _ = try ops.finish(slow, with: FileOperations.perform(slow, stop: { done == 1 }, progress: { done = $0 }))
        XCTAssertEqual(listing(), ["3.jpg", "W0.jpg", "W1.jpg"])
        _ = try undoOnce(ops)
        XCTAssertEqual(listing(), ["1.jpg", "2.jpg", "3.jpg"])
    }
}
