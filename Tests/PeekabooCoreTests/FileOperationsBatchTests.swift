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
        let since = ops.recordedChanges
        let batch = FileOperations.trashAll(photos)  // as on its queue
        let flagged = try ops.setTags(FileOperations.Tags(names: ["Reject"]), of: other)  // meanwhile
        ops.record(batch, since: since)
        XCTAssertEqual(ops.undoStack, [.batch(batch.changes), flagged])
        XCTAssertEqual(try ops.undo(), flagged, "the change made meanwhile first")
        XCTAssertEqual(try ops.undo()?.isBatch, true)
        XCTAssertTrue(photos.allSatisfy(exists))
        // Nothing recorded meanwhile: on top, as `record(_:)` puts it.
        let again = FileOperations.trashAll(photos)
        ops.record(again, since: ops.recordedChanges)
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
}
