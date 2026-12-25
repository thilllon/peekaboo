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
        let conflict = try XCTUnwrap(FileOperations.renameConflict([
            FileOperations.Rename(url: jpeg, name: "2024.JPG"), FileOperations.Rename(url: raw, name: "2024.CR3", companions: [xmp]),
        ]))
        XCTAssertEqual(conflict.message, "IMG_0001.JPG and DSC_9.CR3 would both be named 2024")
        XCTAssertEqual(conflict.count, 1)
        let own = try make("DSC_9.JPG")
        let apart = [FileOperations.Rename(url: own, name: "x_DSC_9.JPG"),
                     FileOperations.Rename(url: raw, name: "x_DSC_9.CR3", companions: [xmp])]
        XCTAssertNil(FileOperations.renameConflict(apart))
        let batch = FileOperations.renameAll(apart)
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(batch.renames[xmp]?.lastPathComponent, "x_DSC_9.xmp")
        XCTAssertEqual(listing(), ["IMG_0001.JPG", "x_DSC_9.CR3", "x_DSC_9.JPG", "x_DSC_9.xmp"])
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
        XCTAssertThrowsError(try FileOperations.rename(rename)) {
            XCTAssertEqual("\($0)", "Cannot rename IMG_1.CR3.xmp: W-1.CR3.xmp is taken (IMG_1.JPG left as it is)")
        }
        XCTAssertEqual(listing(), (before + ["W-1.CR3.xmp"]).sorted(), "those renamed before it have their names back")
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

    /// An unlisted `<stem>.xmp` is the RAW's when a JPEG of that stem is renamed alone.
    func testAJPEGDoesNotTakeTheSidecarOfARAWBesideIt() throws {
        let jpeg = try make("a.jpg")
        try make("a.nef")
        try make("a.xmp")
        _ = try FileOperations.rename(FileOperations.Rename(url: jpeg, name: "W.jpg"))
        XCTAssertEqual(listing(), ["W.jpg", "a.nef", "a.xmp"])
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
        XCTAssertThrowsError(try FileOperations.renameItem(photo, as: String(repeating: "x", count: 300) + ".jpg"))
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
        _ = try ops.finish(slow, with: FileOperations.perform(slow, stop: { done == 1 }) { done = $0 })
        XCTAssertEqual(listing(), ["3.jpg", "W0.jpg", "W1.jpg"])
        _ = try undoOnce(ops)
        XCTAssertEqual(listing(), ["1.jpg", "2.jpg", "3.jpg"])
    }
}
