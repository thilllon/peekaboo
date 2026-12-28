import XCTest
@testable import PeekabooCore

/// A change made off the owning thread (a copy, a move to another volume, a photo with its RAW, a batch) has its place on the
/// undo stack from its start (#229): `FileOperations.begin`, `record(_:at:)`, `drop`, `passOver`.
final class UndoPlaceTests: XCTestCase {
    private var root: URL!
    private var out: URL!
    private let ops = FileOperations()
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-places-\(UUID().uuidString)").resolvingSymlinksInPath()
        out = root.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        try? fm.removeItem(at: root)
    }

    private func make(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileOperations.itemExists(url) }

    private func copy(_ url: URL) throws -> FileOperations.Grouped {
        try FileOperations.transfer(url, companions: [], toFolder: out, copy: true)
    }

    private func about(_ url: URL) -> (URL) -> Bool { { $0 == url } }

    /// Each change at the place where it began, whichever ends first; the next undo waits for the newest while it is made.
    func testAChangeIsUndoneWhereItBegan() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        XCTAssertNil(ops.undoAwaits)
        let first = ops.begin(about(a))
        XCTAssertEqual(ops.undoAwaits, first)
        XCTAssertNil(try ops.undo(), "nothing to take back yet")
        let trashed = try ops.trash(c)
        XCTAssertNil(ops.undoAwaits, "the change made since comes first")
        let second = ops.begin(about(b))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(ops.undoAwaits, second)
        XCTAssertEqual(ops.undoStack, [trashed], "only what is done")

        let copyOfB = try copy(b), copyOfA = try copy(a)
        ops.record(copyOfB, at: second)
        XCTAssertNil(ops.undoAwaits)
        ops.record(copyOfA, at: first)
        XCTAssertEqual(ops.undoStack, [copyOfA.change, trashed, copyOfB.change])
        XCTAssertEqual(try ops.undo(), copyOfB.change)
        XCTAssertEqual(try ops.undo(), trashed)
        XCTAssertEqual(try ops.undo(), copyOfA.change)
        XCTAssertNil(try ops.undo())
        XCTAssertEqual([a, b, c].map(exists), [true, true, true])
    }

    /// A change that fails leaves nothing: neither an entry nor a gap, and another one that runs keeps its place.
    func testAChangeThatFailsLeavesNothing() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        let before = try ops.trash(c)
        let failing = ops.begin(about(a)), other = ops.begin(about(b))
        ops.drop(failing)
        XCTAssertEqual(ops.undoAwaits, other)
        ops.drop(failing)
        XCTAssertEqual(ops.undoAwaits, other, "it is gone already")
        let copied = try copy(b)
        ops.record(copied, at: other)
        XCTAssertEqual(ops.undoStack, [before, copied.change])
        // A batch that did nothing, either.
        let empty = ops.begin()
        ops.record(FileOperations.trashAll([a], skipping: { _ in true }), at: empty)
        XCTAssertNil(ops.undoAwaits)
        XCTAssertEqual(ops.undoStack, [before, copied.change])
    }

    /// What could be redone can be again when nothing came of the changes begun since; not after one that was made.
    func testWhatCouldBeRedoneComesBackWhenTheChangeFails() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        let trashed = try ops.trash(c)
        _ = try ops.undo()
        let first = ops.begin(about(a))
        XCTAssertEqual(ops.redoStack, [], "a new change came after it")
        XCTAssertNil(try ops.redo())
        let second = ops.begin(about(b))
        ops.drop(first)
        XCTAssertEqual(ops.redoStack, [], "the second one may be made")
        ops.drop(second)
        XCTAssertEqual(ops.redoStack, [trashed])

        let third = ops.begin(about(a))
        ops.record(try copy(a), at: third)
        XCTAssertEqual(ops.redoStack, [])

        _ = try ops.undo()
        XCTAssertEqual(ops.redoStack.count, 1)
        let fourth = ops.begin(about(a))
        _ = try ops.trash(b)
        ops.drop(fourth)
        XCTAssertEqual(ops.redoStack, [], "a photo was trashed since")
    }

    /// An undo goes past a change that may never be done, to the newest one that is not about its files, off the owning
    /// thread; done after all, it is undone from where it began.
    func testAnUndoGoesPastAChangeThatIsGivenUp() throws {
        let a = try make("a.jpg"), b = try make("b.jpg")
        let oldest = try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: b)
        guard FileOperations.isPicked(b) else { throw XCTSkip("volume does not store Finder tags") }
        let mark = try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: a)
        let place = ops.begin(about(a))
        XCTAssertNil(ops.takeSlowUndo(), "an undo of a mark takes no time")
        ops.passOver(place)
        ops.passOver(place)
        XCTAssertNil(ops.undoAwaits)
        let slow = try XCTUnwrap(ops.takeSlowUndo(), "nothing is asked of a disk on this thread")
        XCTAssertEqual(slow.change, oldest, "the mark of the photo that is copied stays")
        XCTAssertEqual(try ops.finish(slow, with: FileOperations.perform(slow)), oldest)
        XCTAssertFalse(FileOperations.isPicked(b))
        XCTAssertTrue(FileOperations.isPicked(a))
        XCTAssertNil(ops.takeSlowUndo())
        XCTAssertNil(try ops.undo(), "nothing else")

        let copied = try copy(a)
        ops.record(copied, at: place)
        XCTAssertNil(ops.takeSlowUndo(), "nothing is passed over any more")
        XCTAssertEqual(ops.undoStack, [mark, copied.change])
        XCTAssertEqual(try ops.undo(), copied.change)
        XCTAssertEqual(try ops.undo(), mark)
        XCTAssertFalse(FileOperations.isPicked(a))
    }

    /// Whether the next undo renames photos is asked of the one that is next: a print (#133) holds that one back alone.
    func testTheNextUndoRenames() throws {
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
        XCTAssertFalse(ops.changesPhotosNext(undo: true))
        let renamed = try FileOperations.rename(FileOperations.Rename(url: a, name: "d.jpg"))
        ops.record(renamed)
        XCTAssertTrue(ops.changesPhotosNext(undo: true))
        let place = ops.begin(about(b))
        XCTAssertFalse(ops.changesPhotosNext(undo: true), "it waits for the copy")
        ops.passOver(place)
        XCTAssertTrue(ops.changesPhotosNext(undo: true), "it goes past the copy")
        try ops.trash(c)
        XCTAssertFalse(ops.changesPhotosNext(undo: true))
        let undoing = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertFalse(ops.changesPhotosNext(undo: true), "it waits for the undo that runs")
        _ = try ops.finish(undoing, with: FileOperations.perform(undoing))
        XCTAssertTrue(ops.changesPhotosNext(undo: true))
        XCTAssertFalse(ops.changesPhotosNext(undo: false))
        ops.drop(place)
    }

    /// The undos go past every change of the photo that is given up, by the names it had too (#229): its mark was made before it
    /// was moved, or renamed, to where it is copied from. Done or not, they are undone from there, and those of other photos at
    /// once.
    func testAnUndoGoesPastTheWholeHistoryOfThePhoto() throws {
        let between = root.appendingPathComponent("between", isDirectory: true)
        let last = root.appendingPathComponent("last", isDirectory: true)
        let histories = [(["move"], true), (["rename"], true), (["move", "rename", "move"], true), (["move", "move"], false)]
        for (steps, done) in histories {
            let what = "\(steps) \(done)"
            let ops = FileOperations()
            var photo = try make("a.jpg")
            let b = try make("b.jpg")
            let other = try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: b)
            guard FileOperations.isPicked(b) else { throw XCTSkip("volume does not store Finder tags") }
            try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: photo)
            var folders = [between, last]
            for step in steps {
                if step == "move" {
                    let folder = folders.removeFirst()
                    try ops.move(photo, toFolder: folder)
                    photo = folder.appendingPathComponent(photo.lastPathComponent)
                } else {
                    ops.record(try FileOperations.rename(FileOperations.Rename(url: photo, name: "w.jpg", companions: [])))
                    photo = photo.deletingLastPathComponent().appendingPathComponent("w.jpg")
                }
            }
            XCTAssertTrue(exists(photo), what)
            let history = ops.undoStack
            XCTAssertEqual(history.count, steps.count + 2, what)
            let place = ops.begin(about(photo))
            ops.passOver(place)
            let slow = try XCTUnwrap(ops.takeSlowUndo(), what)
            XCTAssertEqual(slow.change, other, "\(what): the photo's own changes stay")
            XCTAssertEqual(try ops.finish(slow, with: FileOperations.perform(slow)), other)
            XCTAssertNil(ops.takeSlowUndo(), "\(what): nothing of another photo is left")
            XCTAssertEqual(ops.undoStack, Array(history.dropFirst()), what)

            if done { ops.record(try copy(photo), at: place) } else { ops.drop(place) }
            for _ in 0..<(steps.count + (done ? 1 : 0)) { XCTAssertNotNil(try ops.undo(), what) }
            XCTAssertTrue(exists(root.appendingPathComponent("a.jpg")), what)
            XCTAssertTrue(FileOperations.isPicked(root.appendingPathComponent("a.jpg")), what)
            XCTAssertNotNil(try ops.undo(), what)
            XCTAssertFalse(FileOperations.isPicked(root.appendingPathComponent("a.jpg")), what)
            XCTAssertNil(try ops.undo(), what)
        }
    }

    /// What came after a change on its way: the undos of the changes made since, what the undos go past left out, and the redos of
    /// those undone since, that of an undo which still runs too.
    func testWhatCameAfterAChange() throws {
        func since(_ place: FileOperations.Place) -> [Int]? { ops.since(place).map { [$0.undos, $0.redos] } }
        let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg"), d = try make("d.jpg")
        try ops.trash(d)
        XCTAssertNotNil(try ops.undo())
        let older = ops.begin(about(a)), newer = ops.begin(about(b))
        XCTAssertEqual(since(older), [1, 0], "what was undone before it is none of these")
        try ops.trash(c)
        XCTAssertEqual(since(older), [2, 0])
        XCTAssertEqual(since(newer), [1, 0])
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(since(older), [1, 1])
        XCTAssertNotNil(try ops.redo())
        let newest = ops.begin(about(d))
        XCTAssertEqual(since(older), [3, 0])
        ops.passOver(newer)
        XCTAssertEqual(since(older), [2, 0])
        XCTAssertNil(since(newer), "no undo waits for it any more")
        ops.drop(newest)
        XCTAssertNil(since(newest))
        let undoing = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertEqual(since(older), [0, 1], "it is as good as undone")
        _ = try ops.finish(undoing, with: FileOperations.perform(undoing))
        XCTAssertEqual(since(older), [0, 1])
        let redoing = try XCTUnwrap(ops.takeSlowRedo())
        XCTAssertEqual(since(older), [1, 0], "and this one as good as done")
        _ = try ops.finish(redoing, with: FileOperations.perform(redoing))
        XCTAssertEqual(since(older), [1, 0])
        ops.drop(older)
        XCTAssertNil(since(older))
    }

    /// A redo leaves the files of a change that was passed over alone until that ends, an undo or a copy; one about other files
    /// goes ahead.
    func testARedoWaitsForWhatWasPassedOver() throws {
        let between = root.appendingPathComponent("between", isDirectory: true)
        let photo = try make("a.jpg"), raw = try make("a.CR3"), other = try make("b.jpg")
        let trashed = try ops.trash(other)
        var moves: [FileOperations.Change] = []
        for (from, to) in [(root!, between), (between, out!)] {
            let files = [photo, raw].map { from.appendingPathComponent($0.lastPathComponent) }
            let moved = try FileOperations.transfer(files[0], companions: [files[1]], toFolder: to, copy: false)
            ops.record(moved)
            moves.append(moved.change)
        }
        XCTAssertEqual(try ops.undo(), moves[1])
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertEqual(slow.change, moves[0])
        XCTAssertEqual(slow.folder?.path, root.path)
        XCTAssertNil(ops.redoAwaits)
        ops.passOver(slow.place)
        XCTAssertEqual(ops.redoAwaits, slow.place)
        XCTAssertNil(ops.takeSlowRedo())
        XCTAssertNil(try ops.redo())
        XCTAssertEqual(try ops.undo(), trashed)
        XCTAssertNil(ops.redoAwaits, "another photo")
        XCTAssertEqual(try ops.redo(), trashed)
        XCTAssertEqual(ops.redoAwaits, slow.place)
        _ = try ops.finish(slow, with: FileOperations.perform(slow))
        XCTAssertNil(ops.redoAwaits)
        for move in moves { XCTAssertEqual(try ops.redo(), move) }
        XCTAssertEqual([photo, raw].map { exists(out.appendingPathComponent($0.lastPathComponent)) }, [true, true])

        let moved = out.appendingPathComponent("a.jpg"), copying = ops.begin(about(moved))
        try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: moved)
        XCTAssertNotNil(try ops.undo())
        XCTAssertNil(ops.redoAwaits)
        ops.passOver(copying)
        XCTAssertEqual(ops.redoAwaits, copying)
        ops.drop(copying)
        let another = ops.begin(about(other))
        ops.passOver(another)
        let alsoCopying = ops.begin(about(moved))
        XCTAssertNotNil(try ops.setTags(FileOperations.Tags(names: ["Reject"]), of: moved))
        XCTAssertNotNil(try ops.undo())
        XCTAssertNil(ops.redoAwaits, "its photo is on its way, but an undo would wait for that")
        ops.drop(alsoCopying)
        ops.drop(another)
        XCTAssertEqual(FileOperations.tags(of: moved).names, [])
    }

    /// What was passed over ends while undos wait in line, whatever came of it: they go past it as before, and past what its photo
    /// had before that, and a redo about it still waits. It is on the stacks, at its place, once no undo waits.
    func testWhatWasPassedOverKeepsItsPlaceWhileUndosWait() throws {
        for how in ["copied", "failed", "undone", "not undone"] {
            let ops = FileOperations()
            let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
            defer { for name in ["a.jpg", "b.jpg"] { try? fm.removeItem(at: out.appendingPathComponent(name)) } }
            try? FileOperations.write(FileOperations.Tags(names: []), to: b)
            let trashed = try ops.trash(c)
            let older = ops.begin(about(a))
            let mark = try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: b)
            var place = ops.begin(about(b)), slow: FileOperations.SlowChange?
            if how.hasSuffix("undone") {
                ops.record(try FileOperations.transfer(b, companions: [], toFolder: out, copy: false), at: place)
                // Marked where it is now, and undone: the next one to redo.
                try ops.setTags(FileOperations.Tags(names: ["Reject"]), of: out.appendingPathComponent("b.jpg"))
                XCTAssertNotNil(try ops.undo())
                let other = ops.begin(about(c))  // passed over too, so that the undo of the move runs elsewhere
                ops.passOver(other)
                slow = try XCTUnwrap(ops.takeSlowUndo())
                ops.drop(other)
                place = slow!.place
            }
            ops.passOver(place)
            ops.undosWait = true
            XCTAssertEqual(ops.undoAwaits, older, how)
            let stacks = (ops.undoStack, ops.redoStack)
            var ended: FileOperations.Change?
            switch how {
            case "copied":
                let copied = try copy(b)
                ops.record(copied, at: place)
                ended = copied.change
            case "failed": ops.drop(place)
            default:
                if how == "not undone" { chmod(root.path, 0o555) }
                let result = FileOperations.perform(slow!)
                chmod(root.path, 0o755)
                if how == "undone" {
                    XCTAssertEqual(try ops.finish(slow!, with: result), slow!.change)
                } else {
                    XCTAssertThrowsError(try ops.finish(slow!, with: result), "told at once")
                    ended = slow!.change
                }
            }
            XCTAssertTrue(ops.keepsEnded, how)
            XCTAssertEqual(ops.undoAwaits, older, how)
            XCTAssertEqual(ops.since(older).map { [$0.undos, $0.redos] }, slow == nil ? [0, 0] : [0, 1], how)
            XCTAssertEqual(ops.undoStack, stacks.0, how)
            XCTAssertEqual(ops.redoStack, stacks.1, how)
            XCTAssertEqual(ops.redoAwaits, slow?.place, how)
            let copied = try copy(a)
            ops.record(copied, at: older)
            for change in [copied.change, trashed] { XCTAssertEqual(try ops.undo(), change, how) }
            XCTAssertNil(try ops.undo(), "\(how): nothing else")
            XCTAssertTrue(ops.keepsEnded, how)

            ops.undosWait = false
            XCTAssertFalse(ops.keepsEnded, how)
            XCTAssertNil(ops.redoAwaits, how)
            XCTAssertEqual(ops.undoStack, [mark] + (ended.map { [$0] } ?? []), how)
            XCTAssertEqual(ops.redoStack.suffix(2), [copied.change, trashed], how)
            XCTAssertEqual(ops.redoStack.contains { $0 == slow?.change }, how == "undone", how)
            XCTAssertEqual(try ops.undo(), ended ?? mark, how)
        }
    }

    /// What is undone past a change that is given up does not cost what was undone before it began: when nothing comes of that
    /// one, all of it can be redone, in order; when it is made, only what was undone since.
    func testNothingUndoneIsLostWhenAnUndoWentPastAChange() throws {
        for fails in [true, false] {
            let ops = FileOperations()
            let a = try make("a.jpg"), b = try make("b.jpg"), c = try make("c.jpg")
            let first = try ops.trash(b), second = try ops.trash(c)
            XCTAssertEqual(try ops.undo(), second)
            let place = ops.begin(about(a))
            ops.passOver(place)
            XCTAssertEqual(try ops.undo(), first)
            XCTAssertEqual(ops.redoStack, [first], "undone since")
            if fails { ops.drop(place) } else { ops.record(try copy(a), at: place) }
            XCTAssertEqual(ops.redoStack, fails ? [second, first] : [first])
            XCTAssertNotNil(try ops.redo())
            XCTAssertEqual([b, c].map(exists), [false, true])
            let again = try ops.redo()
            XCTAssertEqual(again == nil, !fails)
            XCTAssertEqual(exists(c), !fails)
        }
    }

    /// An undo that is given up and ends after the one that went past it: the redos do the changes again in their order. One that
    /// fails has its change back in its place; a redo too, whose change can be redone again.
    func testAnUndoThatEndsLateIsRedoneInItsOrder() throws {
        let photos = try (1...2).map { try make("s\($0).jpg") }, other = try make("other.jpg")
        let before = try ops.trash(other)
        ops.record(FileOperations.trashAll(photos))
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        ops.passOver(slow.place)
        let next = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertEqual(next.change, before)
        _ = try ops.finish(next, with: FileOperations.perform(next))
        _ = try ops.finish(slow, with: FileOperations.perform(slow))
        XCTAssertEqual(ops.redoStack.count, 2)
        XCTAssertEqual(ops.redoStack.last, before, "undone last")

        // The batch's redo is given up in its turn, another change is undone, and then the redo fails.
        XCTAssertNotNil(try ops.redo())
        XCTAssertFalse(exists(other))
        let redo = try XCTUnwrap(ops.takeSlowRedo())
        XCTAssertFalse(redo.isUndo)
        ops.passOver(redo.place)
        let undo = try XCTUnwrap(ops.takeSlowUndo())
        _ = try ops.finish(undo, with: FileOperations.perform(undo))
        XCTAssertTrue(exists(other))
        chmod(root.path, 0o555)
        let failed = FileOperations.perform(redo)
        chmod(root.path, 0o755)
        _ = try? ops.finish(redo, with: failed)
        XCTAssertEqual(ops.redoStack.count, 2, "\(failed.failures)")
        XCTAssertNotNil(try ops.redo())
        XCTAssertEqual(([other] + photos).map(exists), [false, true, true], "the change undone last comes first")
        XCTAssertNotNil(try ops.redo())
        XCTAssertEqual(photos.map(exists), [false, false])
    }

    /// The undos go past the undo of a batch in time that grows with its photos, not with their square (15 s for 4,000 before).
    func testGoingPastTheUndoOfABatchIsQuick() throws {
        let count = 3000
        var folders: [URL] = []
        for name in ["one", "two"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let urls = (0..<count).map { folder.appendingPathComponent("\($0).jpg") }
            for url in urls { fm.createFile(atPath: url.path, contents: nil) }
            ops.record(FileOperations.moveAll(urls, toFolder: { _ in self.out.appendingPathComponent(name, isDirectory: true) }))
            folders.append(folder)
        }
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        ops.passOver(slow.place)
        let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        XCTAssertNil(ops.undoAwaits)
        XCTAssertNil(ops.since(slow.place))
        let next = try XCTUnwrap(ops.takeSlowUndo())
        let ms = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1e6
        XCTAssertFalse(next.isUndo && next.place == slow.place)
        XCTAssertLessThan(ms, 1000)
        print("the next undo past the undo of a batch of \(count) photos: \(String(format: "%.1f", ms)) ms of the owning thread")
        // The photos it holds, in the order it does them, by the names they have and get.
        XCTAssertEqual(slow.photos.count, count)
        XCTAssertEqual(slow.folder?.path, folders[1].path)
        XCTAssertEqual(slow.photos.first?.to, folders[1].appendingPathComponent("\(count - 1).jpg"))
        let first = out.appendingPathComponent("two/\(count - 1).jpg")
        XCTAssertEqual(slow.photos.first?.files, [first, folders[1].appendingPathComponent("\(count - 1).jpg")])
        XCTAssertEqual(slow.photos.first?.fileID, FileOperations.imageFile(at: first).fileID)
    }

    /// An undo that runs elsewhere holds the place of its change too.
    func testAnUndoThatRunsElsewhereHoldsThePlaceOfItsChange() throws {
        let photos = try (1...2).map { try make("s\($0).jpg") }, other = try make("other.jpg")
        let before = try ops.trash(other)
        ops.record(FileOperations.trashAll(photos))
        let slow = try XCTUnwrap(ops.takeSlowUndo())
        XCTAssertEqual(ops.undoAwaits, slow.place)
        XCTAssertNil(try ops.undo(), "not the change before it")
        XCTAssertFalse(exists(other))
        _ = try ops.finish(slow, with: FileOperations.perform(slow))
        XCTAssertNil(ops.undoAwaits)
        XCTAssertEqual(ops.redoStack.count, 1)
        XCTAssertEqual(try ops.undo(), before)
        XCTAssertTrue(exists(other))

        // What it undid can be redone when nothing comes of a change begun meanwhile, and not when one was made.
        let third = try make("third.jpg")
        for fails in [true, false] {
            while try ops.redo() != nil {}
            let again = try XCTUnwrap(ops.takeSlowUndo()), copy = ops.begin(about(third))
            _ = try ops.finish(again, with: FileOperations.perform(again))
            XCTAssertEqual(ops.redoStack, [], "a change is on its way")
            if fails { ops.drop(copy) } else { ops.record(try self.copy(third), at: copy) }
            XCTAssertEqual(ops.redoStack.count, fails ? 1 : 0)
        }
    }

    /// The companions that a copy is without, by name: gone before it, or not to be copied.
    func testACopyNamesTheCompanionsItIsWithout() throws {
        let photo = try make("a.jpg"), raw = root.appendingPathComponent("a.CR3"), sidecar = try make("a.xmp")
        let copied = try FileOperations.transfer(photo, companions: [raw, sidecar], toFolder: out, copy: true)
        XCTAssertEqual(copied.left, ["a.CR3"])
        XCTAssertEqual(copied.failures, ["a.CR3 is no longer there"])
        XCTAssertTrue(exists(out.appendingPathComponent("a.xmp")))
        let again = try FileOperations.transfer(photo, companions: [sidecar], toFolder: out, copy: true)
        XCTAssertEqual(again.left, [], "there already, or copied")
    }
}
