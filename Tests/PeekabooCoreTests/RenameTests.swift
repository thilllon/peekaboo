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
        FileOperations.movesByCopying = false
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
            XCTAssertEqual("\(error)", "Cannot rename IMG_0042.CR3: Wedding-001.CR3 is taken (IMG_0042.JPG left as it is)")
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
        XCTAssertEqual(try FileOperations.renameConflict(same)?.message, "a.jpg and b.jpg would both be named X")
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
                XCTAssertEqual("\($0)", "Cannot rename img00.jpg: the name other is taken by \(other)")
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
            XCTAssertEqual("\($0)", "Cannot rename IMG_1.JPG: the name img_1 is taken by img_1.CR3")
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
            XCTAssertEqual("\($0)", "Cannot rename a.CR3: the name W.CR3 is taken by W.CR3.jpg")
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

    /// A photo goes back, and on, beside a RAW or a sidecar that another shot brought under its stem meanwhile, and the
    /// listing takes them for one: that is told, once, and does not keep the photo from its own name.
    func testAnotherShotBesideAPhotoThatGoesBackIsTold() throws {
        let jpeg = try make("IMG_1.JPG"), other = try make("IMG_2.JPG")
        let ops = FileOperations()
        func redoOnce() throws -> FileOperations.SlowResult {
            let slow = try XCTUnwrap(ops.takeSlowRedo())
            let result = FileOperations.perform(slow)
            _ = try ops.finish(slow, with: result)
            return result
        }
        ops.record(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W-1.JPG")))
        let raw = try make("IMG_1.CR3", "another shot")
        var done = try undoOnce(ops)
        XCTAssertEqual(done.failures + done.notes, ["IMG_1.CR3 is beside IMG_1.JPG now"])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.JPG", "IMG_2.JPG"])
        let xmp = try make("W-1.xmp", "another shot's")
        done = try redoOnce()
        XCTAssertEqual(done.failures + done.notes, ["IMG_1.CR3 keeps its name", "W-1.xmp is beside W-1.JPG now"])
        done = try undoOnce(ops)
        XCTAssertEqual(done.failures + done.notes, ["W-1.xmp keeps its name"], "the RAW was beside it when it left")
        for file in [raw, xmp] { try fm.removeItem(at: file) }
        ops.record(FileOperations.renameAll([FileOperations.Rename(url: jpeg, name: "W-1.JPG"),
                                             FileOperations.Rename(url: other, name: "W-2.JPG")]))
        try make("IMG_2.CR3", "another shot")
        done = try undoOnce(ops)
        XCTAssertEqual(done.failures + done.notes, ["IMG_2.CR3 is beside IMG_2.JPG now"])
        XCTAssertEqual(listing(), ["IMG_1.JPG", "IMG_2.CR3", "IMG_2.JPG"])
    }

    /// What came to a name that a batch had given away is another shot's, though a photo of that name was beside the others
    /// when they left: it keeps the photo of that name from going back, and is told beside the one that does.
    func testANewcomerIsNotTheNeighbourABatchTookAway() throws {
        let ops = FileOperations()
        func batch(_ first: FileOperations.Rename, _ second: FileOperations.Rename) {
            ops.record(FileOperations.renameAll([first, second]))
        }
        batch(FileOperations.Rename(url: try make("b.DNG"), name: "1.DNG"),
              FileOperations.Rename(url: try make("b.JPG"), name: "2.JPG", companions: [try make("b.CR3")]))
        let jpeg = try make("b.JPG", "another shot")
        var undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, ["Cannot rename 2.JPG: b.JPG is taken", "b.JPG is beside b.DNG now"])
        XCTAssertEqual(listing(), ["2.CR3", "2.JPG", "b.DNG", "b.JPG"])
        try fm.removeItem(at: jpeg)
        undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, [])
        XCTAssertEqual(listing(), ["b.CR3", "b.DNG", "b.JPG"])
        FolderScanner.pairsRawJPEG = false
        batch(FileOperations.Rename(url: try make("a.nef"), name: "3.nef", companions: [try make("a.xmp")]),
              FileOperations.Rename(url: try make("a.jpg"), name: "4.jpg"))
        let sidecar = try make("a.xmp", "another shot's")
        undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, ["Cannot rename 3.xmp: a.xmp is taken (3.nef left as it is)",
                                                        "a.xmp is beside a.jpg now"])
        try fm.removeItem(at: sidecar)
        undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, [])
        XCTAssertEqual(listing(), ["a.jpg", "a.nef", "a.xmp", "b.CR3", "b.DNG", "b.JPG"])
    }

    /// What is beside a photo's old name without being the listing's to pair with it is not told when the photo goes back: the
    /// sidecar that a shot got since whose stem differs in letter case alone, the one that a RAW left there got since. Once
    /// that RAW is gone, its sidecar is the photo's.
    func testWhatTheListingDoesNotPairIsNotTold() throws {
        FolderScanner.pairsRawJPEG = false
        let ops = FileOperations()
        try make("img_1.JPG")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("IMG_1.CR3"), name: "W-1.CR3")))
        try make("img_1.xmp")
        var undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "img_1.JPG", "img_1.xmp"])
        for (raws, told) in [(["IMG_2.NEF"], []), ([], ["IMG_2.xmp is beside IMG_2.JPG now"])] {
            let raw = try make("IMG_2.NEF")
            ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("IMG_2.JPG"), name: "W-2.JPG")))
            try make("IMG_2.xmp", "the RAW's")
            if raws.isEmpty { try fm.removeItem(at: raw) }
            undone = try undoOnce(ops)
            XCTAssertEqual(undone.failures + undone.notes, told)
            XCTAssertEqual(try FolderScanner.scan(root).first { $0.companions == ["IMG_2.xmp"] }?.name, raws.first ?? "IMG_2.JPG")
            try fm.removeItem(at: root.appendingPathComponent("IMG_2.xmp"))
        }
    }

    /// Another file under the name that a photo's neighbour had is not that neighbour: what the listing takes together with
    /// the photo that goes back is told, unless it was with it when it left (known by its file, not by its name).
    func testANeighboursNameThatAnotherFileHasIsTold() throws {
        let jpeg = try make("IMG_1.JPG"), raw = try make("IMG_1.CR3")
        let ops = FileOperations()
        func leave() throws {
            let renamed = try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "Wedding.JPG"))
            XCTAssertEqual(renamed.failures, ["IMG_1.CR3 keeps its name"])
            ops.record(renamed)
        }
        try leave()
        XCTAssertEqual(try undoOnce(ops).notes, [], "the RAW it left")
        try leave()
        try fm.moveItem(at: raw, to: root.appendingPathComponent("elsewhere"))
        try make("IMG_1.CR3", "another shot")
        let undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures, [])
        XCTAssertEqual(undone.notes, ["IMG_1.CR3 is beside IMG_1.JPG now"])
        // The same of a batch: the JPEG that came is told beside the RAW the listing gives it.
        ops.record(FileOperations.renameAll(try ["b.DNG", "b.CR3"].enumerated().map {
            FileOperations.Rename(url: try make($1), name: "\($0).\($1.suffix(3))")
        }))
        try make("b.JPG", "another shot")
        let batch = try undoOnce(ops)
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(batch.notes, ["b.JPG is beside b.CR3 now"])
    }

    /// A sidecar that the listing gives to a photo that goes back though it was another's, or no one's, is told.
    func testASidecarThatChangesHandsIsTold() throws {
        let ops = FileOperations()
        try make("IMG_2.NEF")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("IMG_2.CR3"), name: "W.CR3")))
        try make("IMG_2.xmp", "the NEF's")
        var undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, ["IMG_2.xmp is beside IMG_2.CR3 now"])
        // No one's while two images shared it: one of them was saved as a new file, and does not go back.
        try make("a.xmp")
        let batch = FileOperations.renameAll(try ["a.HEIC", "a.JPG"].map {
            FileOperations.Rename(url: try make($0), name: "1" + $0)
        })
        XCTAssertEqual(batch.notes, ["a.xmp keeps its name"])
        ops.record(batch)
        try fm.moveItem(at: root.appendingPathComponent("1a.HEIC"), to: root.appendingPathComponent("old"))
        try make("1a.HEIC", "saved")
        undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures, ["1a.HEIC was replaced since it was renamed: left as it is"])
        XCTAssertEqual(undone.notes, ["a.xmp is beside a.JPG now"])
    }

    /// An image that takes a photo's sidecar from it, as neither of two that share a stem has it, is told: one that came to
    /// the old name before the undo, or to the new one while a batch ran.
    func testAnImageThatMakesTheSidecarNoOnesIsTold() throws {
        let ops = FileOperations()
        FileOperations.beforeRenaming = { [root] _, name in
            if name == "W-2.jpg" { try? Data("new".utf8).write(to: root!.appendingPathComponent("W-1.png")) }
        }
        let batch = FileOperations.renameAll([
            FileOperations.Rename(url: try make("a.jpg"), name: "W-1.jpg", companions: [try make("a.xmp")]),
            FileOperations.Rename(url: try make("b.jpg"), name: "W-2.jpg"),
        ])
        FileOperations.beforeRenaming = nil
        XCTAssertEqual(batch.failures + batch.notes, ["W-1.png is beside W-1.jpg now"])
        ops.record(batch)
        try make("a.heic", "another shot")
        let undone = try undoOnce(ops)
        XCTAssertEqual(undone.failures + undone.notes, ["a.heic is beside a.jpg now"])
        XCTAssertEqual(listing(), ["W-1.png", "a.heic", "a.jpg", "a.xmp", "b.jpg"])
        // One that was there all along, and nobody's as long as the photo had its RAW.
        try make("c.png")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("c.jpg"), name: "V.jpg",
                                                                   companions: [try make("c.cr3"), try make("c.xmp")])))
        try fm.removeItem(at: root.appendingPathComponent("V.cr3"))
        XCTAssertEqual(try undoOnce(ops).notes, ["c.png is beside c.jpg now"])
    }

    /// A batch that changes nothing but the letter case leaves nothing behind.
    func testALetterCaseBatchSaysNothing() throws {
        let ops = FileOperations()
        let batch = FileOperations.renameAll(try ["IMG_1.JPG", "IMG_1.CR3"].map {
            FileOperations.Rename(url: try make($0), name: "img_1." + $0.suffix(3))
        })
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.failures + batch.notes, [])
        ops.record(batch)
        XCTAssertEqual(try undoOnce(ops).notes, [])
        XCTAssertEqual(listing(), ["IMG_1.CR3", "IMG_1.JPG"])
    }

    /// A name that another file of the photo still has is free: that file goes first. A photo that got its extension twice,
    /// and a rating since, goes back whole, and again.
    func testAPhotosOwnFilesAreNotInItsWay() throws {
        let raw = try make("a.CR3"), xmp = try make("a.CR3.xmp", "darktable's")
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: raw, name: "a.CR3.CR3", companions: [xmp])))
        try make("a.CR3.xmp", "rated")
        XCTAssertEqual(try undoOnce(ops).failures, [])
        XCTAssertEqual(listing(), ["a.CR3", "a.CR3.xmp", "a.xmp"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.xmp"), encoding: .utf8), "rated")
        _ = try ops.redo()
        XCTAssertEqual(listing(), ["a.CR3.CR3", "a.CR3.CR3.xmp", "a.CR3.xmp"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.CR3.xmp"), encoding: .utf8), "rated")
    }

    /// Photos that shared a stem go back in one undo, whatever the order: what is still to go back is in nobody's way.
    func testABatchGoesBackInOneUndo() throws {
        FolderScanner.pairsRawJPEG = false
        for name in ["{index}.CR3", "{index}.JPG"] {
            let ops = FileOperations()
            for file in ["0.JPG", "0.xmp", "1.CR3", "1.xmp", "1.JPG"] { try make(file) }
            let photos = try FolderScanner.scan(root)
            let renames = try XCTUnwrap(try RenameTemplate(name).renames(of: photos, captures: CaptureIndex()))
            XCTAssertNil(try FileOperations.renameConflict(renames))
            ops.record(FileOperations.renameAll(renames))
            let undone = try undoOnce(ops)
            XCTAssertEqual(undone.failures + undone.notes, [], name)
            XCTAssertEqual(listing(), ["0.JPG", "0.xmp", "1.CR3", "1.JPG", "1.xmp"], name)
        }
    }

    /// A photo that another app renamed in letter case alone since it was listed gets the name it has on disk back when its
    /// RAW cannot follow.
    func testARenameTakenBackGivesTheNameOnDiskBack() throws {
        let jpeg = try make("IMG_1.JPG"), raw = try make("IMG_1.CR3")
        guard pathconf(root.path, _PC_CASE_SENSITIVE) != 1 else { throw XCTSkip("the volume tells letter case apart") }
        XCTAssertEqual(Darwin.rename(jpeg.path, root.appendingPathComponent("img_1.JPG").path), 0)
        FileOperations.beforeRenaming = { [root] url, name in
            if name == "W.CR3" { try? Data("new".utf8).write(to: root!.appendingPathComponent(name)) }
        }
        XCTAssertThrowsError(try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W.JPG", companions: [raw])))
        XCTAssertEqual(listing(), ["IMG_1.CR3", "W.CR3", "img_1.JPG"])
    }

    /// A sidecar whose new name would be too long keeps its photo's names, not the batch's.
    func testASidecarsTooLongNameLeavesThatPhotoAlone() throws {
        let photos = try ["a.JPG", "b.JPG", "c.JPG"].map { try make($0) }
        try make("b.CR3")
        let sidecar = try make("b.CR3.xmp"), before = listing()
        let long = String(repeating: "n", count: 250)
        let renames = photos.enumerated().map { i, url in
            FileOperations.Rename(url: url, name: "\(long)\(i).JPG", companions: i == 1 ? [root.appendingPathComponent("b.CR3"), sidecar] : [])
        }
        XCTAssertNil(try FileOperations.renameConflict(renames))
        let batch = FileOperations.renameAll(renames)
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.failures.map { $0.suffix(43) }, ["b.CR3.xmp: File name too long (b.JPG left as it is)".suffix(43)])
        XCTAssertEqual(listing().filter { $0.hasPrefix("b") }, before.filter { $0.hasPrefix("b") })
    }

    /// What another app puts beside a photo, under its new stem or the one its sidecar names, after the names of a batch
    /// were checked is told; so is a RAW it took away since the folder was listed.
    func testWhatCameOrWentMeanwhileIsTold() throws {
        let photos = [try make("IMG_1.JPG"), try make("IMG_2.JPG")]
        try make("IMG_1.JPG.xmp")
        FileOperations.beforeRenaming = { [root] _, name in
            guard name == "W-2.JPG" else { return }
            // The last under the old name: an import that copies each RAW after its JPEG.
            for name in ["W-1.CR3", "W-1.JPG.ARW", "IMG_2.CR3"] { try? Data("new".utf8).write(to: root!.appendingPathComponent(name)) }
        }
        let batch = FileOperations.renameAll([
            FileOperations.Rename(url: photos[0], name: "W-1.JPG", companions: [root.appendingPathComponent("IMG_1.CR3")]),
            FileOperations.Rename(url: photos[1], name: "W-2.JPG"),
        ])
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(batch.notes, ["IMG_1.CR3 is no longer there", "W-1.CR3 is beside W-1.JPG now",
                                     "W-1.JPG.ARW is beside W-1.JPG now", "IMG_2.CR3 keeps its name"])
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
    /// there it is the file with the size and time it had, too. Another card may get the number of the one before, and has a
    /// photo of that inode: it is the same one only with the size or the birth it had.
    func testAFileOfACardPutInAgainIsStillThatFile() throws {
        var st = stat()
        XCTAssertEqual(lstat(try make("a.jpg").path, &st), 0)
        let renamed = FileOperations.Stamp(st)
        func isSame(_ change: (inout stat) -> Void) -> Bool {
            var now = st
            change(&now)
            return FileOperations.Stamp(now).isSameFile(as: renamed)
        }
        XCTAssertTrue(isSame { ($0.st_size, $0.st_mtimespec.tv_sec) = ($0.st_size + 1, $0.st_mtimespec.tv_sec + 9) }, "edited in place")
        XCTAssertTrue(isSame { ($0.st_birthtimespec.tv_sec, $0.st_mtimespec.tv_sec) = (9, 9) }, "given an older date, on APFS")
        XCTAssertTrue(isSame { $0.st_dev += 1 }, "put in again")
        XCTAssertFalse(isSame { ($0.st_dev, $0.st_size) = ($0.st_dev + 1, $0.st_size + 1) }, "another card's")
        XCTAssertFalse(isSame { ($0.st_size, $0.st_birthtimespec.tv_sec) = ($0.st_size + 1, 9) }, "another card's, under the same number")
        XCTAssertFalse(isSame { $0.st_ino += 1 }, "another file")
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
            XCTAssertEqual("\($0)", "Cannot rename IMG_1.CR3.xmp: File name too long (IMG_1.JPG left as it is)")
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
        for (raw, told) in [("W.arw", ["W.arw keeps its name"]), ("W.nef", [])] {
            let ops = FileOperations()
            ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("a.jpg"), name: "W.jpg",
                                                                       companions: [try make("a.dng")])))
            try make(raw)
            try make("W.xmp")
            let undone = try undoOnce(ops)
            XCTAssertEqual(undone.failures + undone.notes, told)
            XCTAssertEqual(listing(), [raw, told.isEmpty ? "a.xmp" : "W.xmp", "a.dng", "a.jpg"].sorted())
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
        // It goes away before the undo: the sidecar goes back with the JPEG.
        try fm.removeItem(at: root.appendingPathComponent("a.xmp"))
        try make("a.nef")
        XCTAssertEqual(try undoOnce(ops).notes, ["W.xmp keeps its name"])
        XCTAssertEqual(try redoOnce().notes, [])
        try fm.removeItem(at: root.appendingPathComponent("a.nef"))
        XCTAssertEqual(try undoOnce(ops).notes, [])
        XCTAssertEqual(listing(), ["a.jpg", "a.xmp"])
        XCTAssertEqual(try redoOnce().notes, [])
        // On the way to the new name: a RAW that came beside the photo there.
        try fm.removeItem(at: root.appendingPathComponent("W.xmp"))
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
        XCTAssertEqual(try redoOnce().notes, [])
        try fm.removeItem(at: root.appendingPathComponent("1.nef"))  // which no undo puts back then
        XCTAssertEqual(try undoOnce(ops).notes, [])
        XCTAssertEqual(listing(), ["W.jpg", "W.nef", "a.xmp", "b.jpg", "b.xmp"])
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

    /// A photo with its RAW and sidecar, or a batch, is renamed, then moved to another volume: the undo of the move brings
    /// back other files, copies, and the undo of the rename gives these their names all the same. So does every redo and undo
    /// after them.
    func testARenameIsUndoneAfterAMoveToAnotherVolumeIs() throws {
        FileOperations.movesByCopying = true
        let card = root.appendingPathComponent("card", isDirectory: true)
        func onCard() -> [String] { ((try? fm.contentsOfDirectory(atPath: card.path)) ?? []).sorted() }
        let jpeg = try make("a.JPG"), other = try make("b.JPG")
        let companions = [try make("a.CR3"), try make("a.xmp")]
        let named = ["W1.CR3", "W1.JPG", "W1.xmp"].map { root.appendingPathComponent($0) }
        for batch in [false, true] {
            let ops = FileOperations()
            let first = FileOperations.Rename(url: jpeg, name: "W1.JPG", companions: companions)
            if batch {
                ops.record(FileOperations.renameAll([first, FileOperations.Rename(url: other, name: "W2.JPG")]))
                ops.record(FileOperations.moveAll([named[1], root.appendingPathComponent("W2.JPG")],
                                                  companions: [[named[0], named[2]], []], toFolder: { _ in card }))
            } else {
                ops.record(try FileOperations.rename(first))
                ops.record(try FileOperations.transfer(named[1], companions: [named[0], named[2]], toFolder: card, copy: false))
            }
            let left = batch ? ["card"] : ["b.JPG", "card"]
            for _ in 0..<3 {
                XCTAssertEqual(listing(), left)
                XCTAssertEqual(onCard(), named.map(\.lastPathComponent) + (batch ? ["W2.JPG"] : []))
                XCTAssertNotNil(try ops.undo())
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual(listing(), ["a.CR3", "a.JPG", "a.xmp", "b.JPG", "card"], "batch \(batch)")
                XCTAssertNotNil(try ops.redo())
                XCTAssertNotNil(try ops.redo())
            }
            for _ in 0..<2 { _ = try ops.undo() }
        }
    }

    /// Any change of a file that another undo or redo gave back as a new one still knows it: two moves in turn, the rename of
    /// a copy that was put away and is made again. A RAW that a JPEG left is the one that was beside it.
    func testChangesKnowAFileThatCameBackAsAnother() throws {
        FileOperations.movesByCopying = true
        let a = root.appendingPathComponent("a", isDirectory: true), b = root.appendingPathComponent("b", isDirectory: true)
        func files() -> [String] { [a, b].flatMap { d in ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).map { d.lastPathComponent + "/" + $0 } } }
        var ops = FileOperations()
        ops.trashesUndoneCopies = false
        try ops.move(try make("1.jpg"), toFolder: a)
        try ops.move(a.appendingPathComponent("1.jpg"), toFolder: b)
        for _ in 0..<2 {
            for _ in 0..<2 { XCTAssertNotNil(try ops.undo()) }
            XCTAssertEqual(files() + listing(), ["1.jpg", "a", "b"])
            for _ in 0..<2 { XCTAssertNotNil(try ops.redo()) }
            XCTAssertEqual(files(), ["b/1.jpg"])
        }
        try ops.copy(b.appendingPathComponent("1.jpg"), toFolder: a)
        ops.record(try FileOperations.rename(FileOperations.Rename(url: a.appendingPathComponent("1.jpg"), name: "2.jpg")))
        for _ in 0..<2 {
            for _ in 0..<2 { XCTAssertNotNil(try ops.undo()) }
            XCTAssertEqual(files(), ["b/1.jpg"])
            for _ in 0..<2 { XCTAssertNotNil(try ops.redo()) }
            XCTAssertEqual(files(), ["a/2.jpg", "b/1.jpg"])
        }

        ops = FileOperations()
        let pair = [try make("p.CR3"), try make("p.JPG")]
        ops.record(try FileOperations.transfer(pair[1], companions: [pair[0]], toFolder: a, copy: false))
        ops.record(try FileOperations.transfer(a.appendingPathComponent("p.JPG"), companions: [a.appendingPathComponent("p.CR3")],
                                               toFolder: b, copy: false))
        for _ in 0..<2 {
            for _ in 0..<2 { XCTAssertEqual(try undoOnce(ops).failures, []) }
            XCTAssertTrue(pair.allSatisfy { fm.fileExists(atPath: $0.path) }, "the RAW too")
            for _ in 0..<2 { XCTAssertNotNil(try ops.redo()) }
        }

        ops = FileOperations()
        let raw = try make("c.CR3")
        ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("c.JPG"), name: "W.JPG")))
        try ops.move(raw, toFolder: a)
        _ = try ops.undo()
        XCTAssertEqual(try undoOnce(ops).notes, [], "it was beside the photo")
    }

    /// Also by its volume: a photo and its copy on another one, of one size and date, may have one file ID.
    func testAFileThatCameBackAsAnotherIsKnownOnItsVolumeOnly() {
        func stamp(_ volume: Int32, _ id: UInt64) -> FileOperations.Stamp {
            var st = stat()
            (st.st_dev, st.st_ino, st.st_size) = (volume, id, 1)
            return FileOperations.Stamp(st)
        }
        var files = FileOperations.NewFiles()
        files.add(stamp(2, 7), stamp(2, 8))
        for renamed in [false, true] {
            XCTAssertEqual(files.now(stamp(2, 7), renamed: renamed), stamp(2, 8))
            XCTAssertNil(files.now(stamp(1, 7), renamed: renamed))
        }
        XCTAssertEqual(files.now(7, on: 2), 8)
        XCTAssertNil(files.now(7, on: 1))
    }

    /// Only the very file that was renamed or moved: one that replaced it before the move is not, though the move took that
    /// one away and back; nor, for the undo of a move, one edited since.
    func testAFileThatReplacedARenamedOneStaysAfterItsMove() throws {
        FileOperations.movesByCopying = true
        let card = root.appendingPathComponent("card", isDirectory: true), out = root.appendingPathComponent("out", isDirectory: true)
        let ops = FileOperations()
        let named = root.appendingPathComponent("W.jpg")
        for edited in [false, true] {
            ops.record(try FileOperations.rename(FileOperations.Rename(url: try make("a.jpg"), name: "W.jpg")))
            if edited {
                let handle = try FileHandle(forWritingTo: named)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(" and more".utf8))
                try handle.close()
            } else {
                XCTAssertEqual(Darwin.rename(try make("saving", "a new version").path, named.path), 0)
            }
            try ops.move(named, toFolder: card)
            _ = try ops.undo()
            if edited {
                XCTAssertNotNil(try ops.undo(), "edited in place, it is the photo")
                XCTAssertEqual(listing(), ["a.jpg", "card"])
            } else {
                XCTAssertThrowsError(try ops.undo()) {
                    XCTAssertEqual("\($0)", "W.jpg was replaced since it was renamed: left as it is")
                }
                XCTAssertEqual(listing(), ["W.jpg", "card"])
                try fm.removeItem(at: named)
            }
        }
        let onCard = card.appendingPathComponent("a.jpg")
        try ops.move(root.appendingPathComponent("a.jpg"), toFolder: card)
        try Data("edited".utf8).write(to: onCard)
        try ops.move(onCard, toFolder: out)
        _ = try ops.undo()
        XCTAssertThrowsError(try ops.undo()) {
            XCTAssertEqual("\($0)", "a.jpg was replaced or edited since it was moved: left as it is")
        }
        XCTAssertEqual(try String(contentsOf: onCard, encoding: .utf8), "edited")
    }

    /// The photos of a folder that cannot be listed after a rename: one whose place a renamed one has now is gone, in another
    /// letter case too where the volume ignores it, and so is such a RAW. One renamed itself is not, nor one of that name in
    /// another folder, nor one listed by its new name already.
    func testWhatAFolderKeepsThatCannotBeListed() throws {
        let ignoresCase = pathconf(root.path, _PC_CASE_SENSITIVE) != 1
        func file(_ name: String, _ id: UInt64, _ companions: [String] = []) -> ImageFile {
            ImageFile(url: root.appendingPathComponent(name), name: (name as NSString).lastPathComponent, byteSize: 1, modified: 1,
                      fileID: id, companions: companions)
        }
        func kept(_ files: [ImageFile], _ renames: [String: String]) -> [String] {
            Rescan.kept(files, Dictionary(uniqueKeysWithValues: renames.map { (root.appendingPathComponent($0), root.appendingPathComponent($1)) }))
                .map { "\(([$0.name] + $0.companions).joined(separator: "+")) \($0.fileID)" }
        }
        let files = [file("A.JPG", 1, ["A.CR3"]), file("B.JPG", 2), file("X.JPG", 3), file("two/X.JPG", 4)]
        XCTAssertEqual(kept(files, ["A.JPG": "X.JPG", "A.CR3": "X.CR3"]), ["X.JPG+X.CR3 1", "B.JPG 2", "X.JPG 4"])
        XCTAssertEqual(kept(files, ["B.JPG": "x.JPG"]), ["A.JPG+A.CR3 1", "x.JPG 2"] + (ignoresCase ? [] : ["X.JPG 3"]) + ["X.JPG 4"])
        XCTAssertEqual(kept(files, ["A.JPG": "B.JPG", "A.CR3": "B.CR3", "B.JPG": "X.JPG", "X.JPG": "a.JPG"]),
                       ["B.JPG+B.CR3 1", "X.JPG 2", "a.JPG 3", "X.JPG 4"], "each renamed itself")
        XCTAssertEqual(kept(files + [file("W.CR3", 5)], ["W.CR3": "A.CR3"]),
                       ["A.JPG 1", "B.JPG 2", "X.JPG 3", "X.JPG 4", "A.CR3 5"], "another shot's RAW")
        XCTAssertEqual(kept([file("C.JPG", 3), file("W1.JPG", 1, ["W1.CR3"]), file("W2.JPG", 2)],
                            ["A.JPG": "W1.JPG", "A.CR3": "W1.CR3", "B.JPG": "W2.JPG", "C.JPG": "W3.JPG"]),
                       ["W3.JPG 3", "W1.JPG+W1.CR3 1", "W2.JPG 2"], "listed while the batch ran")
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
