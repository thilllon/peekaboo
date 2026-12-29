import ImageIO
import XCTest
@testable import PeekabooCore

/// Many files as one change (#109): `trashAll`, `moveAll` and `copyAll` make a batch, recorded as one entry of the undo
/// stack, whose undo puts every file back and whose redo does it again, each file with the checks of its own change. On
/// temporary directories; the Trash is a folder of the test's (`FileOperations.trashFolder`).
final class FileOperationsBatchTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var trash: URL { root.appendingPathComponent("Trash") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-batch-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root.appendingPathComponent("shoot"), withIntermediateDirectories: true)
        FileOperations.trashFolder = trash
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        if let walker = fm.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(relative).path)
            }
        }
        try? fm.removeItem(at: root)
    }

    @discardableResult
    private func make(_ relative: String, _ contents: String = "pixels") throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileOperations.itemExists(url) }

    private func listing(_ relative: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(relative).path)) ?? []).sorted()
    }

    /// `perform` on another thread, as the app runs it.
    private func performOffTheMainThread(_ slow: FileOperations.SlowChange) -> FileOperations.SlowResult {
        final class Box: @unchecked Sendable { var result: FileOperations.SlowResult? }
        let box = Box()
        let done = expectation(description: "perform")
        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread)
            box.result = FileOperations.perform(slow)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return box.result!
    }

    func testABatchIsOneChangeThatOneUndoPutsBackAndOneRedoDoesAgain() throws {
        let photos = try (1...3).map { try make("shoot/p\($0).jpg", "p\($0)") }
        var progress: [Int] = []
        let batch = FileOperations.trashAll(photos, progress: { progress.append($0) })
        XCTAssertEqual(progress, [1, 2, 3])
        XCTAssertEqual(batch.count, 3)
        XCTAssertEqual(batch.skipped, 0)
        XCTAssertEqual(batch.failures, [])
        XCTAssertEqual(listing("Trash"), ["p1.jpg", "p2.jpg", "p3.jpg"])
        XCTAssertFalse(photos.contains(where: exists))
        let ops = FileOperations()
        ops.record(batch)
        XCTAssertEqual(ops.undoStack, [.batch(batch.changes)], "one change")
        XCTAssertEqual(batch.changes.map { change -> URL? in
            if case .trashed(let original, _) = change { return original }
            return nil
        }, photos)

        // Undone here (`undo()`), or taken off the stack to run elsewhere (`takeSlowUndo`, which always takes a batch).
        let undone = try XCTUnwrap(try ops.undo())
        guard case .batch(let back) = undone else { return XCTFail("\(undone)") }
        XCTAssertEqual(back.count, 3)
        XCTAssertTrue(photos.allSatisfy(exists))
        XCTAssertEqual(listing("Trash"), [])
        XCTAssertEqual(ops.undoStack, [])
        XCTAssertEqual(ops.redoStack, [undone])
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        XCTAssertFalse(redo.isUndo)
        XCTAssertEqual(redo.change, undone)
        let redone = performOffTheMainThread(redo)
        XCTAssertEqual(redone.inPlace, [], "every file went again")
        _ = try ops.finish(redo, with: redone)
        XCTAssertFalse(photos.contains(where: exists))
        let undo = try XCTUnwrap(ops.takeSlowUndo())
        let putBack = performOffTheMainThread(undo)
        XCTAssertEqual(putBack.inPlace, photos, "every file is back in its folder")
        XCTAssertEqual(try ops.finish(undo, with: putBack).isBatch, true)
        XCTAssertTrue(photos.allSatisfy(exists))
        XCTAssertNil(try ops.undo())

        // A batch made by hand is recorded with its files' identities noted then.
        let moved = try ops.move(photos[0], toFolder: root.appendingPathComponent("keep"))
        XCTAssertNotNil(try ops.undo())
        ops.record(.batch([try FileOperations.transfer(photos[0], toFolder: root.appendingPathComponent("keep"), copy: false)]))
        XCTAssertEqual(ops.undoStack, [.batch([moved])])
        try Data("edited".utf8).write(to: root.appendingPathComponent("keep/p1.jpg"))
        XCTAssertThrowsError(try ops.undo()) { error in
            XCTAssertEqual("\(error)", "p1.jpg was replaced or edited since it was moved: left as it is")
        }
    }

    /// Each file of a batch's undo follows the rules of its own change: one that can never come back (gone from the Trash,
    /// replaced since) is dropped and named; one that may succeed later (a read-only folder) stays on the undo stack, as
    /// a batch of those files; the others are put back and can be redone together.
    func testABatchUndoDropsWhatCanNeverComeBackAndKeepsWhatMayLater() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let photos = [try make("shoot/a/a1.jpg"), try make("shoot/a/a2.jpg"), try make("shoot/b/b1.jpg"),
                      try make("shoot/b/b2.jpg")]
        let batch = FileOperations.trashAll(photos)
        let ops = FileOperations()
        ops.record(batch)
        guard case .trashed(_, let trashedB1) = batch.changes[2] else { return XCTFail("\(batch.changes)") }
        try fm.removeItem(at: trashedB1)  // what emptying the Trash does
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.appendingPathComponent("shoot/a").path)
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let result = performOffTheMainThread(slow)
        XCTAssertEqual(result.failures, ["Cannot restore a1.jpg: Permission denied", "Cannot restore a2.jpg: Permission denied",
                                         "b1.jpg is no longer in the Trash"])
        let undone = try ops.finish(slow, with: result)
        guard case .batch(let back) = undone else { return XCTFail("\(undone)") }
        XCTAssertEqual(back.count, 1)
        XCTAssertTrue(exists(photos[3]))
        XCTAssertEqual(ops.redoStack, [undone])
        guard case .batch(let kept)? = ops.undoStack.last else { return XCTFail("\(ops.undoStack)") }
        XCTAssertEqual(kept, Array(batch.changes.prefix(2)), "the files that may come back stay, for another try")

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("shoot/a").path)
        XCTAssertNotNil(try ops.undo())
        XCTAssertTrue(exists(photos[0]) && exists(photos[1]))
        XCTAssertEqual(ops.undoStack, [])
        XCTAssertEqual(ops.redoStack.count, 2)
        // A batch none of whose files can come back throws, naming the first.
        try fm.removeItem(at: photos[0])
        try fm.removeItem(at: photos[1])
        XCTAssertThrowsError(try ops.redo()) { error in XCTAssertEqual("\(error)", "a1.jpg is no longer there") }
        XCTAssertEqual(ops.redoStack.count, 1)
    }

    /// `moveAll` moves each file into its own folder (a relative slot, next to each photo), asks `skipping` right before
    /// each file that is there (true leaves it as it is), and names the files it could not move. One undo puts them back.
    func testMoveAllPutsEachFileInItsFolderAndSkipsWhatItIsAskedTo() throws {
        let a = [try make("shoot/a/a1.jpg"), try make("shoot/a/a2.jpg")]
        let b = try make("shoot/b/b1.jpg")
        let gone = root.appendingPathComponent("shoot/b/gone.jpg")
        let batch = FileOperations.moveAll(a + [b, gone], toFolder: { url in
            url.deletingLastPathComponent().appendingPathComponent("_rejects")
        }, skipping: { url in
            XCTAssertNotEqual(url, gone, "only a file that is there is asked about")
            return url == a[1]
        })
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.skipped, 1)
        XCTAssertEqual(batch.failures, ["gone.jpg is no longer there"])
        XCTAssertEqual(listing("shoot/a"), ["_rejects", "a2.jpg"])
        XCTAssertEqual(listing("shoot/a/_rejects"), ["a1.jpg"])
        XCTAssertEqual(listing("shoot/b/_rejects"), ["b1.jpg"])
        let ops = FileOperations()
        ops.record(batch)
        ops.record(FileOperations.Batch())  // a batch that did nothing is no change
        XCTAssertEqual(ops.undoStack.count, 1)
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing("shoot/a"), ["_rejects", "a1.jpg", "a2.jpg"])
        XCTAssertEqual(listing("shoot/b"), ["_rejects", "b1.jpg"])
    }

    /// `copyAll`'s copies are one change too (copying every pick): its undo puts the copies away, never a file that
    /// replaced one or the originals.
    func testCopyAllRecordsItsCopiesAsOneChange() throws {
        let photos = try (1...3).map { try make("shoot/c\($0).jpg", "c\($0)") }
        try make("selects/c1.jpg", "another c1")
        let result = FileOperations.copyAll(photos, toFolder: root.appendingPathComponent("selects"))
        XCTAssertEqual(result.batch.count, 3)
        XCTAssertEqual(result.renamed, 1)
        let ops = FileOperations()
        ops.trashesUndoneCopies = false
        ops.record(result.batch)
        try Data("edited".utf8).write(to: root.appendingPathComponent("selects/c3.jpg"))
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let done = performOffTheMainThread(slow)
        XCTAssertEqual(done.failures, ["c3.jpg was replaced or edited since it was copied: left as it is"])
        _ = try ops.finish(slow, with: done)
        XCTAssertEqual(listing("selects"), ["c1.jpg", "c3.jpg"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("selects/c1.jpg"), encoding: .utf8), "another c1")
        XCTAssertTrue(photos.allSatisfy(exists))
    }

    /// Copies on a volume without a Trash (a network share) can never be put away: the undo leaves each as it is, names
    /// it, and drops the batch, so that the next undo goes on to the change before it (a flag, say) rather than failing
    /// on the copies for the rest of the session.
    func testCopiesOnAVolumeWithoutATrashLeaveTheUndoOfWhatCameBefore() throws {
        let photos = try (1...2).map { try make("shoot/k\($0).jpg", "k\($0)") }
        let ops = FileOperations()
        // What `FileManager.trashItem` says on a volume without a Trash.
        ops.trashCopy = { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
        let flagged = try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: photos[0])
        ops.record(FileOperations.copyAll(photos, toFolder: root.appendingPathComponent("share")).batch)
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let result = performOffTheMainThread(slow)
        XCTAssertEqual(result.failures, ["Cannot move the copy k1.jpg to the Trash (its volume has none): left as it is",
                                         "Cannot move the copy k2.jpg to the Trash (its volume has none): left as it is"])
        XCTAssertEqual(try ops.finish(slow, with: result), .batch([]))
        XCTAssertEqual(listing("share"), ["k1.jpg", "k2.jpg"], "the copies stay")
        XCTAssertEqual(ops.undoStack, [flagged], "the next undo reaches the flag")
        XCTAssertEqual(ops.redoStack, [])
    }

    /// A batch tells which of its files are in their folders as it ends (a set of files opened on their own looks at
    /// each, #91): those it skipped or could not move, those its undo put back, those its redo left where they were.
    func testABatchNamesTheFilesItLeftInTheirFoldersOrPutBack() throws {
        let photos = try (1...3).map { try make("shoot/r\($0).jpg") }
        let gone = root.appendingPathComponent("shoot/gone.jpg")
        let batch = FileOperations.trashAll(photos + [gone], skipping: { $0 == photos[1] })
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.inPlace, [photos[1], gone], "skipped, or failed (a gone one included)")
        let ops = FileOperations()
        ops.record(batch)
        let undo = try XCTUnwrap(ops.takeSlowUndo())
        let undone = performOffTheMainThread(undo)
        XCTAssertEqual(undone.inPlace.map(\.path), [photos[0], photos[2]].map(\.path), "put back")
        try ops.finish(undo, with: undone)
        XCTAssertEqual(lchflags(photos[2].path, UInt32(UF_IMMUTABLE)), 0)
        defer { lchflags(photos[2].path, 0) }
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        let redone = performOffTheMainThread(redo)
        XCTAssertEqual(redone.failures, ["Cannot move r3.jpg to the Trash: Operation not permitted (it is locked)"])
        XCTAssertEqual(redone.inPlace.map(\.path), [photos[2].path], "left where it was")
        XCTAssertFalse(exists(photos[0]))
    }

    /// A batch runs elsewhere while the user goes on (a photo flagged, or trashed): those changes came after it, so they
    /// stay above it on the undo stack, and the next undo reaches them first.
    func testABatchGoesBelowTheChangesRecordedWhileItRan() throws {
        let photos = try (1...2).map { try make("shoot/s\($0).jpg") }
        let other = try make("shoot/other.jpg")
        let ops = FileOperations()
        let place = ops.begin()
        let batch = FileOperations.trashAll(photos)  // as on its queue
        let flagged = try ops.setTags(FileOperations.Tags(names: ["Reject"]), of: other)  // meanwhile
        ops.record(batch, at: place)
        XCTAssertEqual(ops.undoStack, [.batch(batch.changes), flagged])
        XCTAssertEqual(try ops.undo(), flagged, "the change made meanwhile first")
        XCTAssertEqual(try ops.undo()?.isBatch, true)
        XCTAssertTrue(photos.allSatisfy(exists))
        // Nothing recorded meanwhile: on top, as `record(_:)` puts it.
        let next = ops.begin(), again = FileOperations.trashAll(photos)
        ops.record(again, at: next)
        XCTAssertEqual(ops.undoStack, [.batch(again.changes)])
        XCTAssertEqual(ops.redoStack, [])
    }

    /// While a batch's undo runs elsewhere, a change recorded meanwhile stays on top, and the batch can no longer be
    /// redone (as for one file's).
    func testAChangeRecordedWhileABatchUndoRunsStaysOnTop() throws {
        let photos = try (1...2).map { try make("shoot/q\($0).jpg") }
        let ops = FileOperations()
        ops.record(FileOperations.trashAll(photos))
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        let other = try make("other/o.jpg")
        try ops.setTags(FileOperations.Tags(names: ["Reject"]), of: other)
        _ = try ops.finish(slow, with: performOffTheMainThread(slow))
        XCTAssertTrue(photos.allSatisfy(exists))
        XCTAssertEqual(ops.undoStack, [.tagged(other, before: FileOperations.Tags(), after: FileOperations.Tags(names: ["Reject"]))])
        XCTAssertEqual(ops.redoStack, [])
    }

    /// Esc (#124): `stop` ends a batch before its next file. What it did stays one change, whose undo puts back only that;
    /// the rest are left in place, counted as stopped.
    func testAStoppedBatchKeepsWhatItDidAndLeavesTheRest() throws {
        let photos = try (1...5).map { try make("shoot/p\($0).jpg", "p\($0)") }
        var done = 0
        let batch = FileOperations.trashAll(photos, stop: { done == 2 }, progress: { done = $0 })
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.stopped, 3)
        XCTAssertEqual(batch.inPlace, Array(photos[2...]))
        XCTAssertEqual(listing("shoot"), ["p3.jpg", "p4.jpg", "p5.jpg"])
        let operations = FileOperations()
        operations.record(batch)
        let slow = try XCTUnwrap(operations.takeSlowUndo())
        _ = try operations.finish(slow, with: performOffTheMainThread(slow))
        XCTAssertEqual(listing("shoot"), ["p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg", "p5.jpg"])

        var copiedCount = 0
        let copied = FileOperations.copyAll(photos, toFolder: root.appendingPathComponent("out"), stop: { copiedCount == 1 },
                                            progress: { copiedCount = $0 })
        XCTAssertEqual(copied.copied, 1)
        XCTAssertEqual(copied.stopped, 4)
        XCTAssertEqual(listing("out"), ["p1.jpg"])
    }

    /// An `exec:` batch (#124): the template runs once per file, in order, each waited for, `{index}` and `{count}`
    /// counting among the batch's files; a failure is named by file and the others go on; `stop` ends it there.
    func testExecAllRunsTheTemplateOnEachFileInOrder() throws {
        let photos = try ["a b.jpg", "c'd.jpg", "e.jpg"].map { try make("shoot/\($0)") }
        let log = root.appendingPathComponent("log.txt")
        let template = "printf '%s %s/%s\\n' {name} {index} {count} >> " + FileOperations.shellQuote(log.path)
            + "; test {stem} != e || { echo no e >&2; exit 2; }"
        var progress: [Int] = []
        let result = FileOperations.execAll(template, files: photos) { progress.append($0) }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "a b.jpg 1/3\nc'd.jpg 2/3\ne.jpg 3/3\n")
        XCTAssertEqual(progress, [1, 2, 3])
        XCTAssertEqual(result.succeeded, 2)
        XCTAssertEqual(result.failures, ["e.jpg: no e"])
        XCTAssertEqual(result.stopped, 0)

        var ran = 0
        let stopped = FileOperations.execAll("true", files: photos, stop: { ran == 1 }) { ran = $0 }
        XCTAssertEqual(stopped.succeeded, 1)
        XCTAssertEqual(stopped.stopped, 2)
    }

    /// Each command of an `exec:` batch runs at utility QoS (a `Process` does not take its queue's), and `running` hands
    /// it over: terminated, it ends with what it started (`sleep 30` in the shell's group), and counts as stopped.
    func testExecAllRunsAtUtilityQoSAndATerminatedCommandIsStopped() throws {
        let photos = try (1...3).map { try make("shoot/p\($0).jpg") }
        var qos: [QualityOfService] = []
        var handed: [Bool] = []
        let ran = FileOperations.execAll("true", files: photos, running: { process in
            handed.append(process != nil)
            if let process { qos.append(process.qualityOfService) }
        })
        XCTAssertEqual(ran.succeeded, 3)
        XCTAssertEqual(qos, [.utility, .utility, .utility])
        XCTAssertEqual(handed, [true, false, true, false, true, false], "each process, then nil once it ended")

        var stop = false
        let started = Date()
        let stopped = FileOperations.execAll("sleep 30; true", files: photos, stop: { stop }, running: { process in
            guard let process else { return }
            stop = true
            FileOperations.terminate(process)
        })
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the command was not terminated")
        XCTAssertEqual(stopped.succeeded, 0)
        XCTAssertEqual(stopped.failures, [])
        XCTAssertEqual(stopped.stopped, 3)
    }

    // MARK: Marks (#115)

    /// The entries of the tag attribute as they are stored, in their order, and Finder's label number.
    private struct Stored: Equatable, CustomStringConvertible {
        var entries: [String] = []
        var label = 0
        var description: String { "\(entries) \(label)" }
    }

    private func stored(_ url: URL) -> Stored {
        Stored(entries: FileOperations.tagEntries(atPath: url.path) ?? [], label: FileOperations.finderLabel(atPath: url.path))
    }

    /// Photos of the user's own tags, a rating between two of them, a colour with its label, and one without any.
    private func makeTagged() throws -> [ImageFile] {
        let tags = [FileOperations.Tags(names: ["Kim", "★★", "Lee"], colors: ["Lee": 2]),
                    FileOperations.Tags(names: ["Blue", "Reject", "zu drucken"], label: 4, colors: ["Blue": 4]),
                    FileOperations.Tags()]
        let photos = try tags.enumerated().map { i, tags in
            let url = try make("shoot/t\(i).jpg")
            try FileOperations.write(tags, to: url)
            return FileOperations.imageFile(at: url)
        }
        guard stored(photos[0].url).entries.count == 3 else { throw XCTSkip("volume does not store Finder tags") }
        return photos
    }

    private func rated(_ stars: Int) -> (FileOperations.Tags) -> FileOperations.Tags {
        { FileOperations.rating(stars, star: "★", in: $0) }
    }

    /// Undoes, or redoes, what is on top of its stack, elsewhere; why each file failed.
    private func step(_ operations: FileOperations, undo: Bool, line: UInt = #line) throws -> [String] {
        let slow = try XCTUnwrap(undo ? operations.takeSlowUndo() : operations.takeSlowRedo(), line: line)
        XCTAssertTrue(slow.isMarks, line: line)
        let result = performOffTheMainThread(slow)
        _ = try operations.finish(slow, with: result)
        return result.failures
    }

    /// Many photos marked are one change (#115). Its undo gives each photo the tags it had, all of them, the user's own too, in
    /// their order, with their colours and its label; its redo marks them again; a photo that is not among them keeps its own.
    func testTagAllWritesUndoesAndRedoesEveryPhoto() throws {
        let photos = try makeTagged(), other = try make("shoot/other.jpg")
        try FileOperations.write(FileOperations.Tags(names: ["★", "Kim"]), to: other)
        let before = photos.map { stored($0.url) }, others = stored(other)
        let label = { FileOperations.label("red", in: $0) }, flag = { FileOperations.flag("pick", in: $0) }
        let sets: [((FileOperations.Tags) -> FileOperations.Tags, [Stored])] = [
            (rated(3), [Stored(entries: ["Kim\n0", "Lee\n2", "★★★\n0"]),
                        Stored(entries: ["Blue\n4", "Reject\n0", "zu drucken\n0", "★★★\n0"], label: 4),
                        Stored(entries: ["★★★\n0"])]),
            (label, [Stored(entries: ["Kim\n0", "★★\n0", "Lee\n2", "Red\n6"], label: 6),
                     Stored(entries: ["Reject\n0", "zu drucken\n0", "Red\n6"], label: 6), Stored(entries: ["Red\n6"], label: 6)]),
            (flag, [Stored(entries: ["Kim\n0", "★★\n0", "Lee\n2", "Pick\n0"]),
                    Stored(entries: ["Blue\n4", "zu drucken\n0", "Pick\n0"], label: 4), Stored(entries: ["Pick\n0"])]),
        ]
        for (change, after) in sets {
            var progress: [Int] = []
            let batch = FileOperations.tagAll(photos, progress: { progress.append($0) }, change: change)
            let operations = FileOperations()
            XCTAssertEqual(batch.failures, [])
            XCTAssertEqual(batch.count, 3)
            XCTAssertEqual(progress, [1, 2, 3])
            XCTAssertEqual(photos.map { stored($0.url) }, after)
            operations.record(batch)
            XCTAssertEqual(operations.undoStack.count, 1)
            for _ in 0..<2 {
                XCTAssertEqual(try step(operations, undo: true), [])
                XCTAssertEqual(photos.map { stored($0.url) }, before)
                XCTAssertEqual(try step(operations, undo: false), [])
                XCTAssertEqual(photos.map { stored($0.url) }, after)
            }
            XCTAssertNotNil(try operations.undo(), "here too")
            XCTAssertEqual(photos.map { stored($0.url) }, before)
            XCTAssertEqual(stored(other), others)
        }
        // What another app set between the batch and its undo gives way to the tags from before the batch.
        let operations = FileOperations()
        operations.record(FileOperations.tagAll(photos, change: rated(3)))
        try FileOperations.write(FileOperations.Tags(names: ["Print", "★★★"], label: 2), to: photos[0].url)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(photos.map { stored($0.url) }, before)
    }

    /// A photo that has the marks already is left alone, whatever the order of its tags, and is no part of the undo: marks set
    /// on it by hand since stay.
    func testTagAllSkipsPhotosThatHaveTheTags() throws {
        let photos = try makeTagged()
        let batch = FileOperations.tagAll(photos, change: rated(2))
        XCTAssertEqual(batch.skipped, 1)
        XCTAssertEqual(batch.changes.map { change -> URL? in
            if case .tagged(let url, _, _) = change { return url }
            return nil
        }, photos[1...].map(\.url))
        XCTAssertEqual(stored(photos[0].url).entries, ["Kim\n0", "★★\n0", "Lee\n2"], "it was written")
        let operations = FileOperations()
        operations.record(batch)
        try FileOperations.write(FileOperations.Tags(names: ["★★★★★"]), to: photos[0].url)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(stored(photos[0].url).entries, ["★★★★★\n0"])
        // Colours and the label count: a tag called Blue is not yet the label Blue.
        try FileOperations.write(FileOperations.Tags(names: ["Blue"]), to: photos[2].url)
        let blue = FileOperations.tagAll(photos, change: { FileOperations.label("blue", in: $0) })
        XCTAssertEqual([blue.count, blue.skipped], [2, 1])
        XCTAssertEqual(stored(photos[2].url), Stored(entries: ["Blue\n4"], label: 4))
        // Nothing to change: nothing to undo.
        let none = FileOperations.tagAll(photos, change: { FileOperations.label("blue", in: $0) })
        XCTAssertEqual([none.count, none.skipped], [0, 3])
        operations.record(none)
        XCTAssertEqual(operations.undoStack, [])
    }

    /// `stop` ends it between two photos: the first keeps its marks and is the change to undo, the others have the tags they had.
    func testTagAllStopsBetweenPhotosAndRecordsWhatItDid() throws {
        let photos = try makeTagged(), before = photos.map { stored($0.url) }
        var done = 0
        let batch = FileOperations.tagAll(photos, stop: { done == 1 }, progress: { done = $0 }, change: rated(4))
        XCTAssertEqual([batch.count, batch.stopped], [1, 2])
        XCTAssertEqual(stored(photos[0].url).entries, ["Kim\n0", "Lee\n2", "★★★★\n0"])
        XCTAssertEqual(photos[1...].map { stored($0.url) }, Array(before[1...]))
        let operations = FileOperations()
        operations.record(batch)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(photos.map { stored($0.url) }, before)
    }

    /// Tags that cannot be read would be lost if they were written over, and a photo is never half marked: it is named and has
    /// the tags it had, and the others are marked.
    func testTagAllLeavesAPhotoItCannotReadOrWriteAsItIs() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let tagged = try makeTagged()
        /// The photo at `i` of new ones, changed by `spoil`, keeps its tags; the reason it is named with.
        func failure(_ i: Int, change: @escaping (FileOperations.Tags) -> FileOperations.Tags, _ spoil: (String) throws -> Void,
                     line: UInt = #line) throws -> String {
            for (photo, tags) in zip(tagged, [["Kim", "★★"], ["Lee"], ["Pick"]]) {
                try FileOperations.write(FileOperations.Tags(names: tags), to: photo.url)
            }
            let path = tagged[i].url.path
            try spoil(path)
            let bytes = attribute(path)
            let batch = FileOperations.tagAll(tagged, change: change)
            FileOperations.beforeTagging = nil
            chmod(path, 0o644)
            XCTAssertEqual(batch.count, 2, line: line)
            XCTAssertEqual(batch.failures.count, 1, line: line)
            if let bytes { XCTAssertEqual(attribute(path), bytes, line: line) }
            for (k, photo) in tagged.enumerated() where k != i {
                XCTAssertNotEqual(stored(photo.url).entries.count, 1, "it was not marked", line: line)
            }
            return batch.failures.first ?? ""
        }
        defer { FileOperations.beforeTagging = nil }
        let red = { FileOperations.label("red", in: $0) }
        XCTAssertEqual(try failure(1, change: red) { chmod($0, 0o444) }, "Cannot tag t1.jpg: Permission denied")
        XCTAssertEqual(try failure(1, change: red) { chmod($0, 0o200) }, "Cannot read the tags of t1.jpg: Permission denied")
        XCTAssertEqual(FileOperations.tags(of: tagged[1].url).names, ["Lee"])
        // What another app wrote there is no list of tags.
        let broken = try failure(1, change: red) { XCTAssertEqual(setxattr($0, FileOperations.tagAttribute, "tags?", 5, 0, 0), 0) }
        XCTAssertTrue(broken.hasPrefix("Cannot read the tags of t1.jpg: "), broken)
        // Its label fails once its names are written.
        var turns = 0
        let half = try failure(0, change: red) { path in
            FileOperations.beforeTagging = { url in
                guard url.path == path else { return }
                turns += 1
                chmod(path, turns == 2 ? 0o444 : 0o644)
            }
        }
        XCTAssertTrue(half.hasPrefix("Cannot label t0.jpg: "), half)
        XCTAssertEqual(turns, 3)
        XCTAssertEqual(stored(tagged[0].url), Stored(entries: ["Kim\n0", "★★\n0"]))
        // One that is gone.
        try fm.removeItem(at: tagged[2].url)
        XCTAssertEqual(FileOperations.tagAll(tagged, change: rated(1)).failures, ["t2.jpg is no longer there"])
        XCTAssertFalse(exists(tagged[2].url))
    }

    private func attribute(_ path: String) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let size = getxattr(path, FileOperations.tagAttribute, &bytes, bytes.count, 0, 0)
        return size < 0 ? nil : Data(bytes[..<size])
    }

    /// A RAW alone, and a RAW+JPEG pair whose sidecar Lightroom wrote.
    private func makeRAWs() throws -> (photos: [ImageFile], raws: [URL]) {
        let raws = [try make("shoot/a.CR3"), try make("shoot/b.CR3")], jpeg = try make("shoot/b.JPG")
        try make("shoot/b.xmp", """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description \
            rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" \
            xmp:Rating="4" xmp:Label="Blue" crs:Exposure2012="+0.35"/></rdf:RDF></x:xmpmeta>
            """)
        try FileOperations.write(FileOperations.Tags(names: ["x"]), to: jpeg)
        guard stored(jpeg).entries == ["x\n0"] else { throw XCTSkip("volume does not store Finder tags") }
        return ([FileOperations.imageFile(at: raws[0]),
                 FileOperations.imageFile(at: jpeg).with(companions: ["b.CR3", "b.xmp"])], raws)
    }

    /// `xmp:Rating`, `xmp:Label` and Lightroom's exposure in the sidecar of `raw`; nil without one.
    private func sidecar(_ raw: URL) -> [String?]? {
        guard let data = try? Data(contentsOf: XMPSidecar.url(for: raw)),
              let metadata = CGImageMetadataCreateFromXMPData(data as CFData) else { return nil }
        return ["xmp:Rating", "xmp:Label", "crs:Exposure2012"].map {
            CGImageMetadataCopyStringValueWithPath(metadata, nil, $0 as CFString) as String?
        }
    }

    /// With a `sidecar` property the RAW's sidecar, a pair's too, is written, undone and redone with its photo, each in one turn
    /// of `guarding`. It is written also for a photo whose tags are right already.
    func testTagAllWritesAndUndoesTheSidecarWithItsPhoto() throws {
        let (photos, raws) = try makeRAWs()
        let operations = FileOperations()
        var turns = 0
        let guarding: FileOperations.RenameGuard = { work in
            turns += 1
            work { _, _ in XCTFail("nothing is renamed") }
        }
        operations.record(FileOperations.tagAll(photos, sidecar: .rating, guarding: guarding, change: rated(2)))
        XCTAssertEqual(turns, 2)
        XCTAssertEqual(sidecar(raws[0]), ["2", nil, nil])
        XCTAssertEqual(sidecar(raws[1]), ["2", "Blue", "+0.35"])
        XCTAssertEqual(stored(photos[1].url).entries, ["x\n0", "★★\n0"])
        for _ in 0..<2 {
            let undo = try XCTUnwrap(operations.takeSlowUndo())
            XCTAssertTrue(undo.changesFolder, "a listing would see the sidecars halfway")
            turns = 0
            try operations.finish(undo, with: FileOperations.perform(undo, guarding: guarding))
            XCTAssertEqual(turns, 2)
            XCTAssertEqual(sidecar(raws[0]), ["0", nil, nil])
            XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
            XCTAssertEqual(stored(photos[1].url).entries, ["x\n0"])
            let redo = try XCTUnwrap(operations.takeSlowRedo())
            try operations.finish(redo, with: FileOperations.perform(redo, guarding: guarding))
            XCTAssertEqual(turns, 4)
            XCTAssertEqual(sidecar(raws[0]), ["2", nil, nil])
            XCTAssertEqual(sidecar(raws[1]), ["2", "Blue", "+0.35"])
            XCTAssertEqual(stored(photos[1].url).entries, ["x\n0", "★★\n0"])
        }
        // Lightroom rates one 5: its tags are right, its sidecar is not. The redo's undo gives back what it said by then.
        try XMPSidecar.write(XMPSidecar.Edit(rating: .some(5)), for: raws[1])
        let again = FileOperations.tagAll(photos, sidecar: .rating, change: rated(2))
        XCTAssertEqual([again.count, again.skipped], [1, 1])
        XCTAssertEqual(sidecar(raws[1]), ["2", "Blue", "+0.35"])
        operations.record(again)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(sidecar(raws[1]), ["5", "Blue", "+0.35"])
        try XMPSidecar.write(XMPSidecar.Edit(rating: .some(1)), for: raws[1])
        XCTAssertEqual(try step(operations, undo: false), [])
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(sidecar(raws[1]), ["1", "Blue", "+0.35"])
        // Marks alone change nothing that a listing shows.
        operations.record(FileOperations.tagAll(photos, change: rated(3)))
        XCTAssertEqual(try XCTUnwrap(operations.takeSlowUndo()).changesFolder, false)
    }

    /// The sidecar of a photo that could not be marked is not written, by the batch, its undo or its redo. One that cannot be
    /// read is left as it is and named, and its photo keeps its marks, as with a mark on one photo.
    func testTagAllLeavesTheSidecarOfAFailedPhotoAlone() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (photos, raws) = try makeRAWs()
        chmod(photos[1].url.path, 0o444)
        var batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(2))
        XCTAssertEqual(batch.failures, ["Cannot tag b.JPG: Permission denied"])
        XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
        chmod(photos[1].url.path, 0o644)

        batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(3))
        let operations = FileOperations()
        operations.record(batch)
        chmod(photos[1].url.path, 0o444)
        XCTAssertEqual(try step(operations, undo: true), ["Cannot tag b.JPG: Permission denied"])
        XCTAssertEqual(sidecar(raws[1]), ["3", "Blue", "+0.35"], "undone without its photo")
        XCTAssertEqual(sidecar(raws[0]), ["2", nil, nil])
        chmod(photos[1].url.path, 0o644)
        XCTAssertEqual(try step(operations, undo: true), [], "it stayed, for another try")
        XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])

        let garbage = Data("no xmp".utf8)
        try garbage.write(to: XMPSidecar.url(for: raws[1]))
        batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(5))
        XCTAssertEqual(batch.failures, ["Cannot read b.xmp: left as it is"])
        XCTAssertEqual(batch.count, 2)
        operations.record(batch)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(stored(photos[1].url).entries, ["x\n0"])
        XCTAssertEqual(try Data(contentsOf: XMPSidecar.url(for: raws[1])), garbage)
    }

    /// Locked in Finder, or by the camera; false lets it go.
    private func lock(_ url: URL, _ isLocked: Bool = true) {
        XCTAssertEqual(chflags(url.path, isLocked ? UInt32(UF_IMMUTABLE) : 0), 0, url.lastPathComponent)
    }

    /// Marks that change nothing but a sidecar leave the photo's tags alone, and so do their undo and their redo: tags set since
    /// stay, and a photo locked since does not keep the undo from its sidecar and from the changes before.
    func testTheUndoOfASidecarAloneDoesNotTouchTheTags() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (photos, raws) = try makeRAWs(), jpeg = photos[1].url, other = try make("shoot/other.jpg")
        let operations = FileOperations()
        try operations.setTags(FileOperations.Tags(names: ["Earlier"]), of: other)
        try FileOperations.write(FileOperations.Tags(names: ["★★", "Kim"]), to: jpeg)
        let batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(2))
        XCTAssertEqual([batch.count, batch.skipped, batch.failures.count], [2, 0, 0])
        XCTAssertEqual(stored(jpeg).entries, ["★★\n0", "Kim\n0"])
        XCTAssertEqual(sidecar(raws[1]), ["2", "Blue", "+0.35"])
        operations.record(batch)
        // In Finder: another tag, and the lock.
        try FileOperations.write(FileOperations.Tags(names: ["★★", "Kim", "Delivered"]), to: jpeg)
        lock(jpeg)
        defer { lock(jpeg, false) }
        for _ in 0..<2 {
            XCTAssertEqual(try step(operations, undo: true), [])
            XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
            XCTAssertEqual(stored(jpeg).entries, ["★★\n0", "Kim\n0", "Delivered\n0"])
            XCTAssertEqual(stored(raws[0]).entries, [])
            XCTAssertEqual(try step(operations, undo: false), [])
            XCTAssertEqual(sidecar(raws[1]), ["2", "Blue", "+0.35"])
            XCTAssertEqual(stored(jpeg).entries, ["★★\n0", "Kim\n0", "Delivered\n0"])
        }
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertNotNil(try operations.undo(), "the change before the batch")
        XCTAssertEqual(stored(other).entries, [])
    }

    /// A photo whose tags cannot be written is not marked, though its tags are right and only its sidecar is not: it is named, as
    /// a mark on it alone would name it, and its sidecar is left. One that has all of it already is no failure.
    func testTheSidecarOfALockedPhotoIsLeftAlone() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (photos, raws) = try makeRAWs(), jpeg = photos[1].url
        for (spoil, mend, reason) in [
            ({ self.lock(jpeg) }, { self.lock(jpeg, false) }, "Operation not permitted"),
            ({ XCTAssertEqual(chmod(jpeg.path, 0o444), 0) }, { XCTAssertEqual(chmod(jpeg.path, 0o644), 0) }, "Permission denied"),
        ] {
            spoil()
            defer { mend() }
            XCTAssertThrowsError(try FileOperations().setTags(FileOperations.Tags(names: ["x"]), of: jpeg)) {
                XCTAssertEqual("\($0)", "Cannot tag b.JPG: \(reason)")
            }
            var batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(0))
            XCTAssertEqual(batch.failures, ["Cannot tag b.JPG: \(reason)"])
            XCTAssertEqual([batch.count, batch.skipped], [0, 1])
            batch = FileOperations.tagAll(photos, sidecar: .pick, change: { FileOperations.flag("none", in: $0) })
            XCTAssertEqual([batch.count, batch.skipped, batch.failures.count], [0, 2, 0])
            XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
        }
    }

    /// A sidecar that cannot be written as its photo's tags are undone, or done again, is named and stays for another try, alone:
    /// the photo's tags are right by then. That of a RAW that is gone does not.
    func testASidecarThatCannotFollowNowWaitsForAnotherTry() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (photos, raws) = try makeRAWs(), xmp = XMPSidecar.url(for: raws[1]), jpeg = photos[1].url
        let operations = FileOperations(), refused = ["Cannot write b.xmp: Operation not permitted"]
        operations.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(1)))
        defer { chflags(xmp.path, 0) }
        // The tags of both and the sidecar of one, then nothing but the other one's.
        lock(xmp)
        for _ in 0..<3 {
            XCTAssertEqual(try step(operations, undo: true), refused)
            XCTAssertEqual(photos.map { stored($0.url).entries }, [[], ["x\n0"]])
            XCTAssertEqual(raws.map { sidecar($0)?[0] }, ["0", "1"])
            XCTAssertEqual([operations.undoStack.count, operations.redoStack.count], [1, 1])
        }
        lock(xmp, false)
        try FileOperations.write(FileOperations.Tags(names: ["x", "Kim"]), to: jpeg)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
        XCTAssertEqual(stored(jpeg).entries, ["x\n0", "Kim\n0"])
        try FileOperations.write(FileOperations.Tags(names: ["x"]), to: jpeg)
        XCTAssertEqual(operations.undoStack, [])
        // Two redos do it all again, and two undos take it back.
        for _ in 0..<2 {
            for _ in 0..<2 { XCTAssertEqual(try step(operations, undo: false), []) }
            XCTAssertEqual(operations.redoStack, [])
            XCTAssertEqual(raws.map { sidecar($0)?[0] }, ["1", "1"])
            XCTAssertEqual(photos.map { stored($0.url).entries }, [["★\n0"], ["x\n0", "★\n0"]])
            for _ in 0..<2 { XCTAssertEqual(try step(operations, undo: true), []) }
            XCTAssertEqual(raws.map { sidecar($0)?[0] }, ["0", "4"])
            XCTAssertEqual(photos.map { stored($0.url).entries }, [[], ["x\n0"]])
        }

        // A redo that cannot write it.
        let again = FileOperations()
        again.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(1)))
        XCTAssertEqual(try step(again, undo: true), [])
        lock(xmp)
        for _ in 0..<2 {
            XCTAssertEqual(try step(again, undo: false), refused)
            XCTAssertEqual(stored(jpeg).entries, ["x\n0", "★\n0"])
            XCTAssertEqual([again.undoStack.count, again.redoStack.count], [1, 1])
        }
        lock(xmp, false)
        XCTAssertEqual(try step(again, undo: false), [])
        XCTAssertEqual(sidecar(raws[1]), ["1", "Blue", "+0.35"])
        for _ in 0..<2 { XCTAssertEqual(try step(again, undo: true), []) }
        XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
        XCTAssertEqual(stored(jpeg).entries, ["x\n0"])

        // The RAW of the pair went, with its sidecar: nothing to wait for.
        let last = FileOperations()
        last.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(1)))
        try fm.removeItem(at: raws[1])
        try fm.removeItem(at: xmp)
        XCTAssertEqual(try step(last, undo: true), ["Cannot write b.xmp: b.CR3 is no longer there"])
        XCTAssertEqual(last.undoStack, [])
        XCTAssertEqual(stored(jpeg).entries, ["x\n0"])
    }

    /// Another app left something in the sidecar's place that is none, after a batch or its undo: what to write back into is gone
    /// for good. It is told once, and neither the undo nor the redo of what was done before waits for it. One that may be read
    /// again is not given up.
    func testASidecarThatIsNoneAnyMoreHoldsNothingUp() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let (photos, raws) = try makeRAWs(), xmp = XMPSidecar.url(for: raws[1]), bytes = try Data(contentsOf: xmp)
        let jpeg = photos[1].url, other = try make("shoot/other.jpg"), told = ["Cannot read b.xmp: left as it is"]
        let damages: [(String, () throws -> Void)] = [
            ("cut off", { try bytes.prefix(200).write(to: xmp) }),
            ("empty", { try Data().write(to: xmp) }),
            ("too large", { try (bytes + Data(repeating: 32, count: XMPSidecar.maxSize)).write(to: xmp) }),
            ("a folder", { try self.fm.createDirectory(at: xmp, withIntermediateDirectories: false) })]
        for (name, damage) in damages {
            // The tags of the pair change with its sidecar, or that alone.
            for tags in [["x"], ["x", "★"]] {
                func start() throws -> FileOperations {
                    for url in [xmp, XMPSidecar.url(for: raws[0])] { try? fm.removeItem(at: url) }
                    try bytes.write(to: xmp)
                    for url in [raws[0], other] { try FileOperations.write(FileOperations.Tags(), to: url) }
                    try FileOperations.write(FileOperations.Tags(names: tags), to: jpeg)
                    let operations = FileOperations()
                    try operations.setTags(FileOperations.Tags(names: ["Earlier"]), of: other)
                    operations.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(1)))
                    return operations
                }
                var operations = try start()
                try fm.removeItem(at: xmp)
                try damage()
                XCTAssertEqual(try step(operations, undo: true), told, name)
                XCTAssertEqual(stored(jpeg).entries, tags.map { $0 + "\n0" }, name)
                XCTAssertEqual(operations.undoStack.count, 1, "\(name): the change before is out of reach")
                _ = try operations.undo()
                XCTAssertEqual(stored(other).entries, [], name)

                operations = try start()
                XCTAssertEqual(try step(operations, undo: true), [], name)
                try fm.removeItem(at: xmp)
                try damage()
                XCTAssertEqual(try step(operations, undo: false), told, name)
                XCTAssertEqual(operations.redoStack, [], name)
            }
        }
        // Not to be read just now.
        try fm.removeItem(at: xmp)
        try bytes.write(to: xmp)
        try FileOperations.write(FileOperations.Tags(names: ["x"]), to: jpeg)
        let operations = FileOperations()
        operations.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(1)))
        defer { chmod(xmp.path, 0o644) }
        chmod(xmp.path, 0)
        for _ in 0..<2 { XCTAssertEqual(try step(operations, undo: true), told) }
        chmod(xmp.path, 0o644)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(sidecar(raws[1]), ["4", "Blue", "+0.35"])
        XCTAssertEqual(operations.undoStack, [])
    }

    /// A sidecar that says it already is not written, and none is made to say that a RAW has no flag, no label or no rating: such
    /// a photo had it, unless its tags say otherwise. The rating a RAW carries itself is one to clear.
    func testNoSidecarIsWrittenThatHasNothingNewToSay() throws {
        let (photos, raws) = try makeRAWs(), xmp = XMPSidecar.url(for: raws[1])
        let bytes = try Data(contentsOf: xmp), item = try XCTUnwrap(FileOperations.Stamp(xmp.path))
        /// Clears, or sets, it on both: how many got it, and how many had it.
        func run(_ property: XMPSidecar.Edit.Property,
                 _ change: @escaping (FileOperations.Tags) -> FileOperations.Tags) -> [Int] {
            let batch = FileOperations.tagAll(photos, sidecar: property, change: change)
            XCTAssertEqual(batch.failures, [])
            return [batch.count, batch.skipped]
        }
        XCTAssertEqual(run(.pick) { FileOperations.flag("none", in: $0) }, [0, 2])
        XCTAssertEqual(listing("shoot"), ["a.CR3", "b.CR3", "b.JPG", "b.xmp"])
        // Flagged and rated before the setting was on: the tags alone are cleared.
        try FileOperations.write(FileOperations.Tags(names: ["Pick", "★★★"]), to: raws[0])
        XCTAssertEqual(run(.pick) { FileOperations.flag("none", in: $0) }, [1, 1])
        try FileOperations.write(FileOperations.Tags(names: ["x", "★★★★"]), to: photos[1].url)
        XCTAssertEqual(run(.rating, rated(4)), [1, 1])  // a's stars become four; b has them in both
        XCTAssertEqual(sidecar(raws[0]), ["4", nil, nil])
        XCTAssertEqual(try Data(contentsOf: xmp), bytes)
        XCTAssertEqual(FileOperations.Stamp(xmp.path)?.inode, item.inode)
        try fm.removeItem(at: XMPSidecar.url(for: raws[0]))
        // As Lightroom writes no label and no flag, and a sidecar without a rating.
        try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description \
            rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/" \
            xmp:Label="" xmpDM:pick="0"/></rdf:RDF></x:xmpmeta>
            """.utf8).write(to: xmp)
        try FileOperations.write(FileOperations.Tags(), to: raws[0])
        try FileOperations.write(FileOperations.Tags(), to: photos[1].url)
        let empty = FileOperations.Stamp(xmp.path)?.inode
        XCTAssertEqual(run(.pick) { FileOperations.flag("none", in: $0) }, [0, 2])
        XCTAssertEqual(run(.label) { FileOperations.label("none", in: $0) }, [0, 2])
        XCTAssertEqual(run(.rating, rated(0)), [0, 2])
        XCTAssertEqual(FileOperations.Stamp(xmp.path)?.inode, empty)
        XCTAssertEqual(listing("shoot"), ["a.CR3", "b.CR3", "b.JPG", "b.xmp"])

        // RAWs that the camera rated four stars (ImageIO reads a JPEG by its bytes): a has no sidecar, b's has no rating.
        for raw in raws { try XMPSidecarTests.jpeg(rating: 4).write(to: raw) }
        guard CaptureMetadata.read(raws[0])?.rating == 4 else { throw XCTSkip("ImageIO does not read this stand-in's rating") }
        let operations = FileOperations(), batch = FileOperations.tagAll(photos, sidecar: .rating, change: rated(0))
        XCTAssertEqual([batch.count, batch.skipped], [2, 0])
        XCTAssertEqual(raws.map { sidecar($0)?[0] }, ["0", "0"])
        operations.record(batch)
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(raws.map(XMPSidecar.rating(for:)), [4, nil])
    }

    /// The photos of a batch of marks, and their RAWs, get other names while a batch of names that began before it still runs: its
    /// undo finds them, tags and sidecars.
    func testABatchOfTagsFollowsARename() throws {
        let (photos, _) = try makeRAWs()
        let operations = FileOperations(), place = operations.begin()
        operations.record(FileOperations.tagAll(photos, sidecar: .rating, change: rated(2)))
        let renamed = FileOperations.renameAll([
            FileOperations.Rename(url: photos[1].url, name: "W-1.JPG", companions: photos[1].companionURLs),
        ])
        XCTAssertEqual(renamed.failures, [])
        operations.record(renamed, at: place)
        let jpeg = root.appendingPathComponent("shoot/W-1.JPG"), raw = root.appendingPathComponent("shoot/W-1.CR3")
        XCTAssertEqual(stored(jpeg).entries, ["x\n0", "★★\n0"])
        XCTAssertEqual(try step(operations, undo: true), [])
        XCTAssertEqual(stored(jpeg).entries, ["x\n0"])
        XCTAssertEqual(sidecar(raw), ["4", "Blue", "+0.35"])
    }
}
