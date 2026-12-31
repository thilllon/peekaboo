import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The undos while photos are copied or moved to another volume (#229), and what would take a photo apart that is being
/// copied (#244), on a headless viewer: a copy is held once the bytes of a file of the test's choice are there. The Trash is a
/// folder of the test's.
final class UndoOrderTests: ViewerTestCase {
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    private var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    private var other: URL { root.appendingPathComponent("other", isDirectory: true) }
    /// What the test holds: let go as it ends, whatever failed.
    private var holds: [Hold] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
        for folder in [folder!, out, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        for hold in holds { hold.release() }
        holds = []
        chmod(out.path, 0o755)
        FileOperations.whileCopying = nil
        FileOperations.afterTrashing = nil
        FileOperations.movesByCopying = false
        ChangedFolders.whileLookingUp = nil
        spin(0.1)
        FileOperations.trashFolder = nil
        super.tearDown()
        FolderScanner.pairsRawJPEG = true
    }

    // MARK: Helpers

    /// Holds what copies or trashes the file of a name, once that is there, the first time only.
    private final class Hold: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var name: String?

        init(_ name: String) { self.name = name }

        func pass(_ url: URL) {
            guard lock.withLock({
                guard name == url.lastPathComponent else { return false }
                name = nil
                return true
            }) else { return }
            reached.signal()
            _ = gate.wait(timeout: .now() + 60)
        }

        var isReached: Bool { reached.wait(timeout: .now()) == .success }
        func release() { gate.signal() }
    }

    /// The next copy of the file `name`, or its next move to another volume (`moves`: from now on they all copy).
    private func holdCopy(of name: String, moves: Bool = false) -> Hold {
        let hold = Hold(name)
        holds.append(hold)
        FileOperations.movesByCopying = moves
        FileOperations.whileCopying = { hold.pass($0) }
        return hold
    }

    private func holdTrash(of name: String) -> Hold {
        let hold = Hold(name)
        holds.append(hold)
        FileOperations.afterTrashing = { hold.pass($0) }
        return hold
    }

    private func reach(_ hold: Hold, line: UInt = #line) {
        XCTAssertTrue(spin(20) { hold.isReached }, "it did not begin", line: line)
    }

    /// Until the viewer has read the folder's tags.
    private func readTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        func areRead() -> Bool { (property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false }
        XCTAssertTrue(spin(20) { areRead() }, "no tags", line: line)
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Until `text` is the toast.
    private func assertToast(_ viewer: ViewerWindowController, _ text: String, line: UInt = #line) {
        XCTAssertTrue(spin(20) { self.toastText(viewer) == text }, "\(toastText(viewer) ?? "-") is not: \(text)", line: line)
    }

    private func idle(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && FileActions.renamesInFlight.isEmpty }, "still busy", line: line)
    }

    /// Until nothing has the photo that is, or was, at `url`, whatever else runs.
    private func letGo(_ viewer: ViewerWindowController, _ url: URL, line: UInt = #line) {
        let actions: FileActions? = property(viewer, "fileActionsMade")
        XCTAssertTrue(spin(20) { actions?.stillCopies([FileOperations.imageFile(at: url)]) == nil }, "still held", line: line)
    }

    /// The folder as it is, asked for rather than waited for.
    private func list(_ viewer: ViewerWindowController, until ready: @escaping () -> Bool, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.rescanFolder(); return ready() }, "\(names(viewer))", line: line)
    }

    private func photos(_ count: Int) throws -> [URL] {
        let urls = writeSequence(count, width: 300, height: 200)
        try FileOperations.write(FileOperations.Tags(names: ["x"]), to: urls[0])
        guard FileOperations.tags(of: urls[0]).names == ["x"] else { throw XCTSkip("volume does not store Finder tags") }
        try FileOperations.write(FileOperations.Tags(names: []), to: urls[0])
        return urls
    }

    /// `P0.JPG` … each with a RAW, and a sidecar for the first.
    private func pairs(_ count: Int) throws -> [URL] {
        let jpegs = (0..<count).map {
            writeImage(folder.appendingPathComponent("P\($0).JPG"), width: 300, height: 200, gray: CGFloat($0) / 10 + 0.1)
        }
        for i in 0..<count { try Data("raw \(i)".utf8).write(to: folder.appendingPathComponent("P\(i).CR3")) }
        try Data("<x:xmpmeta/>".utf8).write(to: folder.appendingPathComponent("P0.xmp"))
        return jpegs
    }

    /// The current photo is flagged Pick, which is a change to undo.
    private func pick(_ viewer: ViewerWindowController, line: UInt = #line) {
        let url = viewer.pipeline.currentFile!.url
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(url) }, "not picked", line: line)
        idle(viewer, line: line)
    }

    // MARK: The order of the undos (#229)

    /// ⌘Z while a photo is on its way, a move to another volume or a copy, alone or with its RAW: it waits, says for what,
    /// and takes that back once it is done. The change before it is not touched.
    func testAnUndoWaitsForThePhotoOnItsWay() throws {
        for (raw, moves) in [(false, true), (true, true), (false, false), (true, false)] {
            let what = "\(raw ? "pair" : "photo") \(moves ? "moved" : "copied")"
            let viewer = try makeViewer()
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try FileManager.default.removeItem(at: url)
            }
            let urls = try raw ? pairs(3) : photos(3)
            openAndWait(viewer, [urls[1]])
            pick(viewer)
            viewer.perform(.previous)
            let name = urls[0].lastPathComponent, before = listing(folder)
            let hold = holdCopy(of: name, moves: moves)
            viewer.perform(moves ? .move(out.path) : .copy(out.path))
            reach(hold)
            viewer.perform(.undo)
            let doing = "still \(moves ? "moving" : "copying") \(name) to out"
            XCTAssertEqual(toastText(viewer), "Undo waits · \(doing)", what)
            // What goes by the listing is refused meanwhile, as an undo that waits for a rename has it.
            viewer.perform(.last)
            viewer.perform(.rename("W"))
            XCTAssertEqual(toastText(viewer), raw ? "Still busy with the last photo: wait for it to finish"
                           : "S\(doing.dropFirst()): wait for it to finish", what)
            spin(0.2)
            XCTAssertTrue(FileOperations.isPicked(urls[1]), "\(what): the change before it")
            hold.release()
            XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Undo: ") == true }, "\(what): \(toastText(viewer) ?? "-")")
            idle(viewer)
            XCTAssertEqual(listing(folder), before, what)
            XCTAssertEqual(listing(out), [], what)
            XCTAssertTrue(FileOperations.isPicked(urls[1]), what)
            list(viewer) { self.names(viewer) == urls.map(\.lastPathComponent) }
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, "\(what): then the change before it")
            viewer.close()
        }
    }

    /// Another photo is marked, and one renamed, while the move runs: ⌘Z takes these back first, at once, then the move; ⇧⌘Z
    /// does them again in their order.
    func testWhatIsDoneDuringAMoveIsUndoneBeforeIt() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[0]])
        let hold = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.move(out.path))
        reach(hold)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) })
        viewer.perform(.next)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("W.jpg") })
        FileOperations.movesByCopying = false

        viewer.perform(.undo)
        assertToast(viewer, "Undo: Rename to W.jpg")
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("img02.jpg") })
        XCTAssertTrue(FileOperations.isPicked(urls[1]))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, "at once, the move still runs")
        XCTAssertFalse(listing(out).contains("img00.jpg"))
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still moving img00.jpg to out")
        viewer.perform(.redo)  // the undo's, then
        XCTAssertEqual(toastText(viewer), "Redo waits · still moving img00.jpg to out")
        hold.release()
        assertToast(viewer, "Redo: Move to out")
        idle(viewer)
        XCTAssertEqual(listing(out), ["img00.jpg"])
        XCTAssertEqual(listing(folder), ["img01.jpg", "img02.jpg"])
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg", "img02.jpg"])
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing to undo")
    }

    /// The move ends before anything is undone: the photo marked while it ran is still undone first.
    func testAMoveThatEndsGoesBelowWhatWasDoneMeanwhile() throws {
        let viewer = try makeViewer()
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        let hold = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.move(out.path))
        reach(hold)
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) })
        hold.release()
        assertToast(viewer, "Moved to out · ⌘Z")
        idle(viewer)
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        XCTAssertEqual(listing(out), ["img00.jpg"])
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Move to out")
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg"])
    }

    /// The move fails: the photo is back, the undo that waited for it does nothing to the change before it, and the next one
    /// takes that back. One that waits for another photo is not dropped.
    func testAMoveThatFailsLeavesNothingToUndo() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[1]])
        pick(viewer)
        viewer.perform(.first)
        let hold = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.move(out.path))
        reach(hold)
        viewer.perform(.undo)
        chmod(out.path, 0o555)
        hold.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot move img00.jpg") == true }, toastText(viewer) ?? "-")
        idle(viewer)
        chmod(out.path, 0o755)
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img02.jpg"])
        XCTAssertTrue(FileOperations.isPicked(urls[1]))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, "nothing to wait for")
        XCTAssertEqual(listing(out), [])

        // The failed copy is not the one the undo waits for.
        let gone = holdCopy(of: "img01.jpg")
        viewer.perform(.last)
        let kept = Hold("img02.jpg")
        holds.append(kept)
        FileOperations.whileCopying = { gone.pass($0); kept.pass($0) }
        viewer.perform(.previous)
        viewer.perform(.copy(other.path))
        reach(gone)
        viewer.perform(.next)
        viewer.perform(.copy(out.path))
        reach(kept)
        viewer.perform(.undo)
        chmod(other.path, 0o555)
        defer { chmod(other.path, 0o755) }
        gone.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy img01.jpg") == true }, toastText(viewer) ?? "-")
        kept.release()
        assertToast(viewer, "Undo: Copy to out")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// Another app saves the photo while it is being moved: the move ends as a copy, and the undo takes the copy away.
    func testAMoveThatEndsAsACopyIsUndoneAsACopy() throws {
        let viewer = try makeViewer()
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        FileOperations.movesByCopying = true
        let hold = Hold("img00.jpg")
        holds.append(hold)
        FileOperations.afterCopyingForMove = { hold.pass($0) }
        defer { FileOperations.afterCopyingForMove = nil }
        viewer.perform(.move(out.path))
        reach(hold)
        viewer.perform(.undo)
        writeImage(urls[0], width: 320, height: 200, gray: 0.9)
        let saved = try Data(contentsOf: urls[0])
        hold.release()
        assertToast(viewer, "Undo: Copy to out")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        XCTAssertEqual(try Data(contentsOf: urls[0]), saved, "the new version is where it was saved")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg"])
    }

    /// Two undos wait, each for its photo. The first that is done at once does not hold up the second.
    func testTheUndosInLineGoOneAfterAnother() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[2]])
        pick(viewer)
        viewer.perform(.first)
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still copying img00.jpg to out")
        hold.release()
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[2]) }, toastText(viewer) ?? "-")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// Two undos wait, each for its photo, and one of the photos fails: the undo that was for that one goes, with those behind
    /// it, which would take back an older change. The undo of the newer photo stays.
    func testAPhotoThatFailsTakesItsOwnUndoAlong() throws {
        for olderFails in [true, false] {
            let viewer = try makeViewer()
            let urls = try photos(3)
            openAndWait(viewer, [urls[2]])
            pick(viewer)
            let older = Hold("img00.jpg"), newer = Hold("img01.jpg")
            holds += [older, newer]
            FileOperations.whileCopying = { older.pass($0); newer.pass($0) }
            viewer.perform(.first)
            viewer.perform(.copy(other.path))
            reach(older)
            viewer.perform(.next)
            viewer.perform(.copy(out.path))
            reach(newer)
            viewer.perform(.undo)
            viewer.perform(.undo)
            XCTAssertEqual(toastText(viewer), "Undo waits · still copying img01.jpg to out")
            let failing = olderFails ? other : out
            chmod(failing.path, 0o555)
            defer { chmod(failing.path, 0o755) }
            (olderFails ? older : newer).release()
            let name = olderFails ? "img00.jpg" : "img01.jpg"
            XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy \(name)") == true }, toastText(viewer) ?? "-")
            (olderFails ? newer : older).release()
            if olderFails { assertToast(viewer, "Undo: Copy to out") }
            idle(viewer)
            spin(0.2)
            XCTAssertEqual(listing(out), [])
            XCTAssertEqual(listing(other), olderFails ? [] : ["img00.jpg"], "no undo was left for it")
            XCTAssertTrue(FileOperations.isPicked(urls[2]), "older than both, and never meant")
            chmod(failing.path, 0o755)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { olderFails ? !FileOperations.isPicked(urls[2]) : self.listing(self.other) == [] })
            idle(viewer)
            viewer.close()
            try FileOperations.write(FileOperations.Tags(names: []), to: urls[2])
        }
    }

    /// An undo fails, late: what waits behind it goes, a redo too, which would do an older change again and cover the reason. So
    /// it is with a rename that fails, before which nothing was undone in line.
    func testARedoBehindAChangeThatFailsDoesNothing() throws {
        for fails in ["undo", "rename"] {
            let viewer = try makeViewer()
            let urls = try photos(3)
            openAndWait(viewer, [urls[0]])
            if fails == "undo" {
                viewer.perform(.rename("W"))
                XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("W.jpg") })
                idle(viewer)
            }
            viewer.perform(.first)
            let marked = viewer.pipeline.currentFile!.url
            pick(viewer)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !FileOperations.isPicked(marked) }, fails)
            if fails == "undo" { chmod(folder.path, 0o555) }
            viewer.perform(fails == "undo" ? .undo : .rename("img02"))
            viewer.perform(.redo)
            XCTAssertEqual(toastText(viewer), "Redo waits for the last rename", fails)
            func isSaid() -> Bool { toastText(viewer)?.contains(fails == "undo" ? "Undo failed: " : "img02.jpg is taken") == true }
            XCTAssertTrue(spin(20) { isSaid() }, "\(fails): \(toastText(viewer) ?? "-")")
            idle(viewer)
            spin(0.2)
            chmod(folder.path, 0o755)
            XCTAssertTrue(isSaid(), "\(fails): \(toastText(viewer) ?? "-")")
            XCTAssertFalse(FileOperations.isPicked(marked), fails)
            // It is not lost.
            viewer.perform(.undo)
            idle(viewer)
            viewer.perform(.redo)
            XCTAssertTrue(spin(20) { fails == "undo" ? self.names(viewer).contains("W.jpg") : FileOperations.isPicked(marked) }, fails)
            idle(viewer)
            viewer.close()
        }
    }

    /// A rename that renames nothing, of a photo or of a batch, which fails, finds nothing to do or is stopped: the undo of a
    /// photo marked meanwhile goes ahead, and the one for the rename goes.
    func testARenameThatRenamesNothingKeepsTheUndosOfNewerChanges() throws {
        for how in ["one", "batch", "stopped"] {
            let viewer = try makeViewer()
            let urls = try photos(4)
            for url in urls[...1] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
            openAndWait(viewer, [urls[3]])
            readTags(viewer)
            viewer.perform(.rate(3))
            XCTAssertTrue(spin(20) { FileOperations.tags(of: urls[3]).names == ["★★★"] })
            viewer.perform(.first)
            let hold = RenameHold(before: "img00.jpg")
            chmod(folder.path, 0o555)
            defer { chmod(folder.path, 0o755) }
            viewer.perform(how == "one" ? .rename("W") : .batch(.picks, .rename("W{index}")))
            hold.wait()
            viewer.perform(.jump(2))
            viewer.perform(.flag("reject"))
            XCTAssertTrue(spin(20) { FileOperations.isRejected(urls[2]) }, how)
            for _ in 1...3 { viewer.perform(.undo) }
            XCTAssertEqual(toastText(viewer), "Undo waits for the last rename", how)
            if how == "stopped" { viewer.perform(.escape) }
            hold.release()
            assertToast(viewer, "Undo: Tags")
            idle(viewer)
            spin(0.2)
            XCTAssertFalse(FileOperations.isRejected(urls[2]), how)
            XCTAssertEqual(FileOperations.tags(of: urls[3]).names, ["★★★"], "\(how): older than the rename")
            XCTAssertEqual(listing(folder), urls.map(\.lastPathComponent), how)
            chmod(folder.path, 0o755)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { FileOperations.tags(of: urls[3]).names == [] }, how)
            viewer.close()
            for url in urls { try FileManager.default.removeItem(at: url) }
        }
    }

    /// The undo of a pair's copy fails, with a redo in line behind it: the toast says why, and stays.
    func testTheReasonOfAnUndoThatFailsStays() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        let hold = holdCopy(of: "P0.xmp")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), "Redo waits · still copying P0.JPG to out")
        FileOperations.trashFolder = URL(fileURLWithPath: "/dev/null/none", isDirectory: true)
        defer { FileOperations.trashFolder = trash }
        hold.release()
        func isSaid() -> Bool { toastText(viewer)?.hasPrefix("Undo failed: ") == true }
        XCTAssertTrue(spin(20) { isSaid() }, toastText(viewer) ?? "-")
        idle(viewer)
        spin(0.2)
        XCTAssertTrue(isSaid(), toastText(viewer) ?? "-")
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// Two undos wait; the first runs when the photo of the second fails: that one goes, and the change before is not touched.
    func testAPhotoThatFailsWhileAnUndoRunsTakesItsOwnUndoAlong() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        openAndWait(viewer, [urls[2]])
        pick(viewer)
        let older = Hold("P0.JPG"), newer = Hold("P1.JPG")
        holds += [older, newer]
        FileOperations.whileCopying = { older.pass($0); newer.pass($0) }
        viewer.perform(.first)
        viewer.perform(.copy(other.path))
        reach(older)
        viewer.perform(.next)
        viewer.perform(.copy(out.path))
        reach(newer)
        viewer.perform(.undo)
        viewer.perform(.undo)
        let undoing = holdTrash(of: "P1.JPG")
        newer.release()
        reach(undoing)
        chmod(other.path, 0o555)
        defer { chmod(other.path, 0o755) }
        older.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy P0.JPG") == true }, toastText(viewer) ?? "-")
        undoing.release()
        assertToast(viewer, "Undo: Copy to out")
        idle(viewer)
        spin(0.2)
        XCTAssertEqual(listing(out), [])
        XCTAssertTrue(FileOperations.isPicked(urls[2]), "older than both, and never meant")
    }

    /// Another photo is marked, or a folder opened, while an undo waits: it is dropped, and the toast says so.
    func testAnUndoThatIsDroppedIsSaid() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[0]])
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        let toast = toastText(viewer) ?? "-"
        XCTAssertTrue(toast.hasSuffix(" · the undo that waited is dropped"), toast)
        viewer.perform(.undo)  // the mark's
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) })
        viewer.perform(.undo)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still copying img00.jpg to out")
        writeImage(other.appendingPathComponent("x.jpg"), width: 60, height: 40, gray: 0.4)
        viewer.open([other.appendingPathComponent("x.jpg")])
        XCTAssertEqual(toastText(viewer), "The undos that waited are dropped")
        XCTAssertTrue(spin(20) { self.names(viewer) == ["x.jpg"] })
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["img00.jpg"])
        // Nothing waited: nothing is said of it.
        viewer.perform(.flag("pick"))
        XCTAssertFalse(toastText(viewer)?.contains("dropped") == true, toastText(viewer) ?? "-")
    }

    // MARK: Nothing waits for ever

    /// The copy stands still (a share that went away). The undo gives it up, says so, and the next ones take back the changes
    /// before it that are not about its photo; once it ends after all, it is undone as any other.
    func testAnUndoGivesUpACopyThatStandsStill() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[0]])
        pick(viewer)
        viewer.perform(.next)
        pick(viewer)
        viewer.perform(.first)
        viewer.commandPatience = 0.5
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still copying img00.jpg to out")
        assertToast(viewer, "Still copying img00.jpg to out · ⌘Z again undoes the change before it")
        XCTAssertTrue(FileOperations.isPicked(urls[1]), "none by itself")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Undo: ") == true }, toastText(viewer) ?? "-")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing else to undo: still copying img00.jpg to out")
        XCTAssertTrue(FileOperations.isPicked(urls[0]), "the photo that is being copied keeps its mark")
        // Another photo's change comes and goes meanwhile.
        viewer.perform(.last)
        viewer.perform(.trash)
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg"])
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { FileManager.default.fileExists(atPath: urls[2].path) }, toastText(viewer) ?? "-")

        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["img00.jpg"])
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Copy to out")
        XCTAssertEqual(listing(out), [])
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[0]) })
    }

    /// A batch refuses the undos while it gets on. When it has stood still for as long as an undo waits, the undo says so,
    /// and the next one goes past it.
    func testAnUndoGoesPastABatchThatStandsStill() throws {
        let viewer = try makeViewer()
        let urls = try photos(4)
        for k in [0, 1] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
        openAndWait(viewer, [urls[3]])
        readTags(viewer)
        viewer.perform(.trash)
        XCTAssertEqual(names(viewer).count, 3)
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copyPicks(out.path))
        reach(hold)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Still copying the picks: wait for it to finish")
        viewer.commandPatience = 0.2
        spin(0.4)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Still copying the picks · ⌘Z again undoes the change before it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[3].path))
        let back = Hold("img03.jpg")
        holds.append(back)
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { back.pass($0) }
        viewer.perform(.undo)
        reach(back)
        // Another batch is told of the one that it waits for, not of the undo, which it does not.
        XCTAssertEqual(toastAfter(viewer, .copyPicks(other.path)), "Still copying the picks: wait for it to finish")
        XCTAssertEqual(toastAfter(viewer, .rename("W")), "Still undoing the last change: wait for it to finish")
        back.release()
        XCTAssertTrue(spin(20) { FileManager.default.fileExists(atPath: urls[3].path) }, toastText(viewer) ?? "-")
        XCTAssertEqual(toastAfter(viewer, .copyPicks(other.path)), "Still copying the picks: wait for it to finish")
        hold.release()
        assertToast(viewer, "Copied 2 picks to out · ⌘Z")
        idle(viewer)
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Copy 2 photos to out")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// The pair's copy stands still. Once an undo has gone past it, it holds no listing either: a rename is undone, its folder is
    /// listed again, and the undo after that one takes back the change before.
    func testAPairThatStandsStillHoldsNoListing() throws {
        let viewer = try makeViewer()
        let urls = try pairs(4)
        openAndWait(viewer, [urls[3]])
        pick(viewer)
        viewer.perform(.previous)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("W.JPG") })
        idle(viewer)
        viewer.perform(.first)
        viewer.commandPatience = 0.5
        let hold = holdCopy(of: "P0.JPG")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.names(viewer) == ["P0.JPG", "P1.JPG", "P2.JPG", "P3.JPG"] }, "\(names(viewer))")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[3]) }, toastText(viewer) ?? "-")
        assertToast(viewer, "Undo: Tags")
        // A rename waits all the same, whatever was undone meanwhile.
        viewer.perform(.last)
        viewer.perform(.rename("Z"))
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// A photo's copy stands still between its JPEG and its RAW, in the folder that is opened then. Listed without the RAW once
    /// an undo has gone past the copy, the photo is not taken away meanwhile, and listed again as the copy ends.
    func testTheFolderOfAPairThatStoodStillIsListedAgain() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        viewer.commandPatience = 0.5
        let hold = holdCopy(of: "P0.CR3")
        viewer.perform(.copy(out.path))
        reach(hold)
        openAndWait(viewer, [out.appendingPathComponent("P0.JPG")])
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish", "its RAW is not known")
        viewer.perform(.undo)
        assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
        let still = "Still copying P0.JPG to out: wait for it to finish"
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && self.toastAfter(viewer, .trash) == still },
                      toastText(viewer) ?? "-")
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, [])
        hold.release()
        idle(viewer)
        // At once: the folder may still be being listed, but the photo never goes without its RAW.
        XCTAssertTrue(spin(20) { self.toastAfter(viewer, .trash)?.hasPrefix("Still reading the folder") == false })
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// The undo of a pair's move stands still between the JPEG and the RAW, and is gone past: the folder lists the JPEG alone.
    /// No copy leaves the RAW behind, by a key, with the picks or by a command, and no rating misses the sidecar.
    func testHalfAPairIsNeitherCopiedNorMarked() throws {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n[slots]\nout = \"\(out.path)\"\n")
        let urls = try pairs(2)
        for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        FileOperations.movesByCopying = true
        viewer.perform(.move(other.path))
        idle(viewer)
        let hold = holdCopy(of: "P0.CR3", moves: true)
        viewer.commandPatience = 0.2
        viewer.perform(.undo)
        reach(hold)
        FileOperations.movesByCopying = false
        spin(0.4)
        XCTAssertEqual(toastAfter(viewer, .undo), "Still undoing the last change · ⌘Z again undoes the change before it")
        list(viewer) { self.names(viewer) == ["P0.JPG", "P1.JPG"] }
        viewer.perform(.first)
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, [])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?)?.count == 2 }, "the picks are not read")
        let still = "Still undoing the last change: wait for it to finish"
        for action: Action in [.copy(out.path), .copyPicks(out.path), .batch(.picks, .copy(out.path)), .rate(5), .flag("none")] {
            XCTAssertEqual(toastAfter(viewer, action), still, action.id)
        }
        for id in ["file.copy:out", "batch.picks:file.copy:out", "meta.rate:5"] {
            var answer: CommandAnswer?
            viewer.run(id) { answer = $0 }
            XCTAssertTrue(spin(20) { answer != nil }, id)
            XCTAssertEqual(answer, .failed(still), id)
        }
        XCTAssertEqual(listing(out), [])
        // A list of actions ends there, as it does at a photo whose folder is not listed yet.
        viewer.run([.rate(5), .next])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P0.JPG")
        // Another photo does not wait.
        viewer.perform(.next)
        viewer.perform(.copy(out.path))
        XCTAssertTrue(spin(20) { self.listing(self.out) == ["P1.CR3", "P1.JPG"] }, toastText(viewer) ?? "-")
        viewer.perform(.rate(4))
        XCTAssertTrue(spin(20) { FileOperations.tags(of: urls[1]).names.contains { $0.contains("★★★★") } })
        hold.release()
        idle(viewer)
        list(viewer) { viewer.pipeline.files.first?.companions.count == 2 }
        viewer.perform(.first)
        XCTAssertTrue(spin(20) { self.toastAfter(viewer, .copy(self.out.path)) != "Still reading the folder: try again in a moment" })
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG"])
    }

    /// What is on its way to the Trash or to another folder is not marked: the mark would be undone before the change that takes
    /// the photo away, and that undo would find no photo. In a folder listed again meanwhile: once an undo has gone past the
    /// Trash of a pair, and as it is opened while a batch moves its photos.
    func testAPhotoThatIsTakenAwayIsNotMarked() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        for k in [0, 1] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        var hold = holdTrash(of: "P0.JPG")
        viewer.perform(.trash)
        reach(hold)
        viewer.commandPatience = 0.2
        viewer.perform(.undo)
        assertToast(viewer, "Still moving P0.JPG to the Trash · ⌘Z again undoes the change before it")
        viewer.commandPatience = 60
        list(viewer) { self.names(viewer) == ["P0.CR3", "P1.JPG", "P2.JPG"] }
        viewer.perform(.first)
        for action: Action in [.rate(3), .label("Red"), .flag("reject"), .copy(out.path)] {
            XCTAssertEqual(toastAfter(viewer, action), "Still moving P0.JPG to the Trash: wait for it to finish", action.id)
        }
        hold.release()
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(FileOperations.tags(of: folder.appendingPathComponent("P0.CR3")).names, [])
        XCTAssertEqual(listing(folder).filter { $0.hasPrefix("P0") }, ["P0.CR3", "P0.JPG", "P0.xmp"])
        XCTAssertEqual(listing(out), [])

        list(viewer) { self.names(viewer) == ["P0.JPG", "P1.JPG", "P2.JPG"] && viewer.pipeline.files[0].companions.count == 2 }
        XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?).map { $0.count == 2 && !$0.isReading } == true })
        hold = holdCopy(of: "P0.JPG", moves: true)
        viewer.perform(.batch(.picks, .move(other.path)))
        reach(hold)
        openAndWait(viewer, [urls[1]])
        XCTAssertEqual(toastAfter(viewer, .rate(3)), "Still moving the picks to other: wait for it to finish")
        openAndWait(viewer, [urls[2]])
        XCTAssertNotEqual(toastAfter(viewer, .rate(3)), "Still moving the picks to other: wait for it to finish", "another photo")
        hold.release()
        idle(viewer)
        XCTAssertEqual(FileOperations.tags(of: other.appendingPathComponent("P1.JPG")).names, ["Pick"])
    }

    /// A photo whose copy stands still is whole where it is copied from: another copy of it and a mark go ahead.
    func testAPhotoWhoseCopyStandsStillIsCopiedAgainAndMarked() throws {
        let viewer = try makeViewer()
        let urls = try pairs(1)
        openAndWait(viewer, [urls[0]])
        viewer.commandPatience = 0.2
        let hold = holdCopy(of: "P0.JPG")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
        let onMain = lookUps()
        viewer.perform(.copy(other.path))
        XCTAssertTrue(spin(20) { self.listing(self.other) == ["P0.CR3", "P0.JPG", "P0.xmp"] }, toastText(viewer) ?? "-")
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !FileOperations.tags(of: urls[0]).names.isEmpty }, toastText(viewer) ?? "-")
        XCTAssertFalse(onMain().contains { $0.path == folder.path }, "its disk may be the one that does not answer")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// The folder is opened again while a lone photo of it is on its way to another volume, and the one a pair is copied to once
    /// an undo has gone past the copy: neither photo is copied nor marked there, where one leaves and the other may lack its RAW.
    func testWhereAPhotoLeavesOrArrivesItIsNeitherCopiedNorMarked() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("P1.CR3"))
        openAndWait(viewer, [urls[1]])
        let leaving = holdCopy(of: "P1.JPG", moves: true)
        viewer.perform(.move(out.path))
        reach(leaving)
        FileOperations.movesByCopying = false
        openAndWait(viewer, [urls[1]])
        for action: Action in [.copy(other.path), .rate(3), .label("Red"), .flag("pick")] {
            XCTAssertEqual(toastAfter(viewer, action), "Still moving P1.JPG to out: wait for it to finish", action.id)
        }
        leaving.release()
        idle(viewer)
        XCTAssertEqual(FileOperations.tags(of: out.appendingPathComponent("P1.JPG")).names, [])

        openAndWait(viewer, [urls[0]])
        let arriving = holdCopy(of: "P0.CR3")
        viewer.perform(.copy(out.path))
        reach(arriving)
        viewer.commandPatience = 0.2
        viewer.perform(.undo)
        assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
        openAndWait(viewer, [out.appendingPathComponent("P0.JPG")])
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, [])
        for action: Action in [.copy(other.path), .rate(3)] {
            XCTAssertEqual(toastAfter(viewer, action), "Still copying P0.JPG to out: wait for it to finish", action.id)
        }
        arriving.release()
        idle(viewer)
        XCTAssertEqual(listing(other), [])
    }

    /// A photo that shares only its name's stem with one that comes back is another photo, also as a pick.
    func testAPhotoBesideOneThatComesBackByTheSameNameIsMarked() throws {
        FolderScanner.pairsRawJPEG = false
        let viewer = try makeViewer(toml: "[general]\npair_raw_jpeg = false\n")
        let urls = try photos(2)
        try Data("<x:xmpmeta/>".utf8).write(to: folder.appendingPathComponent("img00.xmp"))
        openAndWait(viewer, [urls[0]])
        FileOperations.movesByCopying = true
        viewer.perform(.move(out.path))
        idle(viewer)
        XCTAssertEqual(listing(out), ["img00.jpg", "img00.xmp"])
        let beside = writeImage(folder.appendingPathComponent("img00.png"), width: 300, height: 200, gray: 0.7)
        list(viewer) { self.names(viewer) == ["img00.png", "img01.jpg"] }
        let hold = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.undo)
        reach(hold)
        FileOperations.movesByCopying = false
        viewer.perform(.first)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.png")
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !FileOperations.tags(of: beside).names.isEmpty }, toastText(viewer) ?? "-")
        XCTAssertEqual(toastAfter(viewer, .copy(other.path)), "Copied to other · ⌘Z")
        letGo(viewer, beside)
        XCTAssertEqual(listing(other), ["img00.png"])
        XCTAssertEqual(toastAfter(viewer, .trash), "Moved to Trash · ⌘Z")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), ["img00.jpg", "img00.xmp", "img01.jpg"])

        // Nor is it the older photo of the folder that a copy without a RAW goes to, where it gets a number.
        let older = writeImage(out.appendingPathComponent("img01.jpg"), width: 320, height: 200, gray: 0.2)
        openAndWait(viewer, [urls[1]])
        let copy = holdCopy(of: "img01.jpg")
        viewer.perform(.copy(out.path))
        reach(copy)
        openAndWait(viewer, [older])
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !FileOperations.tags(of: older).names.isEmpty }, toastText(viewer) ?? "-")
        copy.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["img01 2.jpg", "img01.jpg"])
    }

    /// The names of a batch are given back, or given again. A photo that waits for its turn stays where it is, whole: it is copied
    /// and marked, and the mark goes with the name, as while they were given first.
    func testAPhotoIsCopiedAndMarkedWhileABatchOfNamesIsUndone() throws {
        for undoing in [true, false] {
            let viewer = try makeViewer()
            for name in listing(folder) + listing(out).map({ "../out/" + $0 }) {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let urls = try photos(3)
            for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
            openAndWait(viewer, [urls[0]])
            readTags(viewer)
            viewer.perform(.batch(.picks, .rename("W{index}")))
            idle(viewer)
            if !undoing {
                viewer.perform(.undo)
                idle(viewer)
            }
            // The last name is given back first, and the first one given again.
            let (at, waiting, landed) = undoing ? ("W2.jpg", "W1.jpg", "img00.jpg") : ("img01.jpg", "img02.jpg", "W3.jpg")
            list(viewer) { self.names(viewer).contains(waiting) }
            let held = RenameHold(before: at)
            viewer.perform(undoing ? .undo : .redo)
            XCTAssertTrue(spin(20) { held.isReached })
            viewer.perform(.jump(names(viewer).firstIndex(of: waiting)! - viewer.pipeline.index))
            XCTAssertEqual(viewer.pipeline.currentFile?.name, waiting)
            XCTAssertEqual(toastAfter(viewer, .copy(out.path)), "Copied to out · ⌘Z")
            XCTAssertTrue(spin(20) { self.listing(self.out) == [waiting] }, toastText(viewer) ?? "-")
            // The keys after the mark go on too.
            viewer.run([.rate(4), undoing ? .next : .previous])
            XCTAssertNotEqual(viewer.pipeline.currentFile?.name, waiting)
            held.release()
            idle(viewer)
            let marked = folder.appendingPathComponent(landed)
            func isRated() -> Bool { FileOperations.tags(of: marked).names.contains { $0.contains("★★★★") } }
            XCTAssertTrue(isRated(), "\(listing(folder))")
            // It was marked after the batch was undone, or done again: that goes first.
            list(viewer) { self.names(viewer).contains(landed) }
            XCTAssertEqual(toastAfter(viewer, .undo), "Undo: Tags")
            XCTAssertFalse(isRated())
            viewer.close()
        }
    }

    /// Another app flags half a pair Pick that an undo has gone past, and the viewer does not know: the copy of the picks, which
    /// reads the flags again, leaves it alone. So it does once that undo has ended (`ended`), while another pair holds the
    /// listing that has its RAW, also when the picker was up as another folder was opened (`isAsked`).
    func testAPickTheViewerDoesNotKnowOfIsNotCopiedInHalf() throws {
        for (ended, isAsked) in [(false, false), (true, false), (true, true)] {
            let viewer = try makeViewer(toml: "[slots]\nother = \"\(other.path)\"\n")
            let urls = try pairs(3)
            try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[1])
            openAndWait(viewer, [urls[0]])
            readTags(viewer)
            FileOperations.movesByCopying = true
            viewer.perform(.move(out.path))
            idle(viewer)
            let half = Hold("P0.CR3"), another = Hold("P2.JPG")
            holds += [half, another]
            FileOperations.whileCopying = { half.pass($0); another.pass($0) }
            viewer.commandPatience = 0.2
            viewer.perform(.undo)
            reach(half)
            spin(0.4)
            XCTAssertEqual(toastAfter(viewer, .undo), "Still undoing the last change · ⌘Z again undoes the change before it")
            list(viewer) { self.names(viewer) == ["P0.JPG", "P1.JPG", "P2.JPG"] }
            XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?).map { $0.count == 1 && !$0.isReading } == true })
            viewer.perform(.last)
            viewer.perform(.move(out.path))
            reach(another)
            FileOperations.movesByCopying = false
            if ended {
                half.release()
                assertToast(viewer, "Undo: Move to out")
                XCTAssertEqual(viewer.pipeline.files.first?.companions, [], "not listed again yet")
            }
            try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[0])
            if isAsked {
                // Another folder is opened while the picker is up: the copy is of the folder it asked about, as it was listed.
                let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
                try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
                writeImage(elsewhere.appendingPathComponent("x.jpg"), width: 60, height: 40, gray: 0.4)
                let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
                actions.pickDestination = { [unowned viewer] menu in
                    self.openAndWait(viewer, [elsewhere.appendingPathComponent("x.jpg")])
                    return menu.items.first { $0.title.hasPrefix("other ") }?.tag
                }
            }
            XCTAssertEqual(toastAfter(viewer, .copyPicks(isAsked ? "ask" : other.path)), "Copying 1 pick to other…")
            assertToast(viewer, ended ? "Still reading the folder: try again in a moment"
                                      : "Still undoing the last change: wait for it to finish")
            XCTAssertEqual(listing(other), [])
            if isAsked { openAndWait(viewer, [urls[0]]) }
            half.release()
            another.release()
            idle(viewer)
            list(viewer) { viewer.pipeline.files.first?.companions.count == 2 }
            XCTAssertTrue(spin(20) { self.toastAfter(viewer, .copyPicks(self.other.path))?.hasPrefix("Copying") == true })
            idle(viewer)
            XCTAssertEqual(listing(other), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG"])
            viewer.close()
            for folder in [folder!, out, other] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// Where a pair is copied to, or put back, is open by another path (a link, another letter case) once an undo has gone past
    /// that: its photo is held as by its own path, with the picks too, and until the folder is listed after the end.
    func testHalfAPairIsKnownByAnyPathToItsFolder() throws {
        let third = root.appendingPathComponent("third", isDirectory: true)
        for (isUndo, isLink) in [(false, true), (true, true), (false, false), (true, false)] {
            let there: URL = isUndo ? folder : out
            var by = root.appendingPathComponent("link", isDirectory: true)
            if isLink {
                try FileManager.default.createSymbolicLink(at: by, withDestinationURL: there)
            } else {
                by = there.deletingLastPathComponent().appendingPathComponent(there.lastPathComponent.uppercased(), isDirectory: true)
                guard by != there, FileManager.default.fileExists(atPath: by.path) else { continue }  // where letter case counts
            }
            defer { if isLink { unlink(by.path) } }
            try FileManager.default.createDirectory(at: third, withIntermediateDirectories: true)
            let viewer = try makeViewer()
            let urls = try pairs(2)
            for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
            openAndWait(viewer, [urls[0]])
            let half = Hold("P0.CR3"), another = Hold("P1.JPG")
            holds += [half, another]
            viewer.commandPatience = 0.2
            if isUndo {
                FileOperations.movesByCopying = true
                viewer.perform(.move(other.path))
                idle(viewer)
                FileOperations.whileCopying = { half.pass($0); another.pass($0) }
                viewer.perform(.undo)
                reach(half)
                spin(0.4)
                viewer.perform(.undo)
            } else {
                FileOperations.whileCopying = { half.pass($0) }
                viewer.perform(.copy(out.path))
                reach(half)
                openAndWait(viewer, [by.appendingPathComponent("P0.JPG")])
                XCTAssertEqual(toastAfter(viewer, .rate(3)), "Still copying P0.JPG to out: wait for it to finish", "before that too")
                viewer.perform(.undo)
                assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
            }
            viewer.commandPatience = 60
            let way = "\(isUndo ? "put back" : "copied"), by \(by.lastPathComponent)"
            openAndWait(viewer, [by.appendingPathComponent("P0.JPG")])
            XCTAssertEqual(viewer.pipeline.currentFile?.companions, [], way)
            readTags(viewer)
            let still = "Still \(isUndo ? "undoing the last change" : "copying P0.JPG to out"): wait for it to finish"
            XCTAssertTrue(spin(20) { self.toastAfter(viewer, .trash) == still }, "\(way): \(toastText(viewer) ?? "-")")  // listed
            for action: Action in [.copy(third.path), .rate(3), .trash, .move(third.path), .copyPicks(third.path)] {
                XCTAssertEqual(toastAfter(viewer, action), still, "\(way): \(action.id)")
            }
            XCTAssertEqual(listing(third), [], way)
            if isUndo {
                // It ends while another photo is on its way, which holds the listing.
                viewer.perform(.next)
                viewer.perform(.move(third.path))
                reach(another)
                half.release()
                assertToast(viewer, "Undo: Move to other")
                XCTAssertEqual(viewer.pipeline.currentFile?.companions, [], way)
                for action: Action in [.copy(out.path), .trash, .copyPicks(out.path)] {
                    XCTAssertEqual(toastAfter(viewer, action), "Still busy with the last photo: wait for it to finish",
                                   "\(way): \(action.id)")
                }
                XCTAssertEqual(listing(out), [], way)
                another.release()
            }
            half.release()
            idle(viewer)
            FileOperations.movesByCopying = false
            XCTAssertTrue(spin(20) { self.toastAfter(viewer, .trash)?.hasPrefix("Still") == false }, way)
            XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z", way)
            idle(viewer)
            viewer.close()
            for folder in [folder!, out, other, third, trash] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// The photos of a batch that was gone past and has done them are free again, by any path to their folder.
    func testWhatABatchThatStandsStillHasDoneIsFreeByAnyPath() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        let hold = holdCopy(of: "P1.CR3")
        viewer.commandPatience = 0.2
        viewer.perform(.copyPicks(out.path))
        reach(hold)
        spin(0.4)
        XCTAssertEqual(toastAfter(viewer, .undo), "Still copying the picks · ⌘Z again undoes the change before it")
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: out)
        for folder in [out, link] {
            openAndWait(viewer, [folder.appendingPathComponent("P0.JPG")])
            XCTAssertEqual(viewer.pipeline.files.map(\.companions.count), [2, 0], folder.lastPathComponent)
            XCTAssertEqual(toastAfter(viewer, .rate(3)).map { $0.hasPrefix("Still") }, false, "\(toastText(viewer) ?? "-")")
            viewer.perform(.next)
            XCTAssertEqual(toastAfter(viewer, .rate(3)), "Still copying the picks: wait for it to finish", folder.lastPathComponent)
        }
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out).count, 7)
    }

    /// The undo of a pair's copy takes the copies away: they are neither copied nor marked. Its redo only reads the originals,
    /// which are; the copies have yet to come.
    func testTheUndoOfACopyPartsTheCopiesAndItsRedoNothing() throws {
        let viewer = try makeViewer()
        let urls = try pairs(1)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.copy(out.path))
        idle(viewer)
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        func still(_ url: URL) -> String? { actions.stillParts([FileOperations.imageFile(at: url)]) }
        let copies = ["P0.JPG", "P0.CR3", "P0.xmp"].map(out.appendingPathComponent)
        let undone = holdTrash(of: "P0.JPG")
        viewer.perform(.undo)
        reach(undone)
        XCTAssertEqual(copies.map(still), Array(repeating: "Still undoing the last change: wait for it to finish", count: 3))
        XCTAssertNil(still(urls[0]))
        undone.release()
        idle(viewer)
        XCTAssertEqual(listing(out), [])

        let redone = holdCopy(of: "P0.JPG")
        viewer.perform(.redo)
        reach(redone)
        XCTAssertEqual(copies.map(still), Array(repeating: "Still redoing the last change: wait for it to finish", count: 3))
        // The original by another path to its folder: it is free for a mark, and stays where it is.
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertNil(still(link.appendingPathComponent("P0.JPG")))
        XCTAssertEqual(actions.stillCopies([FileOperations.imageFile(at: link.appendingPathComponent("P0.JPG"))]),
                       "Still redoing the last change: wait for it to finish")
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !FileOperations.tags(of: urls[0]).names.isEmpty }, toastText(viewer) ?? "-")
        viewer.perform(.copy(other.path))
        XCTAssertTrue(spin(20) { self.listing(self.other) == ["P0.CR3", "P0.JPG", "P0.xmp"] }, toastText(viewer) ?? "-")
        redone.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// A copy got a number, as its name was taken. Its redo looks for a free name again, the same or another: the pair is held by
    /// the one it gets.
    func testARedoIsKnownByTheNameItFinds() throws {
        for isTaken in [false, true] {
            let viewer = try makeViewer()
            let urls = try pairs(1), taken = out.appendingPathComponent("P0.JPG")
            writeImage(taken, width: 60, height: 40, gray: 0.4)
            openAndWait(viewer, [urls[0]])
            viewer.perform(.copy(out.path))
            idle(viewer)
            XCTAssertEqual(listing(out), ["P0 2.CR3", "P0 2.JPG", "P0 2.xmp", "P0.JPG"])
            viewer.perform(.undo)
            idle(viewer)
            if !isTaken { try FileManager.default.removeItem(at: taken) }
            let hold = holdCopy(of: "P0.CR3")
            viewer.perform(.redo)
            reach(hold)
            let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
            let copy = out.appendingPathComponent(isTaken ? "P0 2.JPG" : "P0.JPG")
            XCTAssertEqual(actions.stillParts([FileOperations.imageFile(at: copy)]),
                           "Still redoing the last change: wait for it to finish", copy.lastPathComponent)
            hold.release()
            idle(viewer)
            XCTAssertEqual(listing(out), isTaken ? ["P0 2.CR3", "P0 2.JPG", "P0 2.xmp", "P0.JPG"] : ["P0.CR3", "P0.JPG", "P0.xmp"])
            viewer.close()
            for folder in [folder!, out, trash] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// The cards of two cameras are browsed together, and both have a pick `P0.JPG`, one with its RAW. The copy of the picks and
    /// its redo hold the pair where it comes to, though the other one comes by the same name after it.
    func testAPairIsHeldBesideASinglePhotoOfItsName() throws {
        let viewer = try makeViewer()
        let urls = [try pairs(1)[0], other.appendingPathComponent("P0.JPG")]
        writeImage(urls[1], width: 60, height: 40, gray: 0.4)
        for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
        viewer.open([folder, other])
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && self.names(viewer) == ["P0.JPG", "P0.JPG"] })
        XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?).map { $0.count == 2 && !$0.isReading } == true })
        for doing in ["copying the picks", "redoing the last change"] {
            let hold = holdCopy(of: "P0.CR3")
            viewer.perform(doing.hasPrefix("copying") ? .copyPicks(out.path) : .redo)
            reach(hold)
            XCTAssertTrue(listing(out).contains("P0.JPG"))
            let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
            XCTAssertEqual(actions.stillParts([FileOperations.imageFile(at: out.appendingPathComponent("P0.JPG"))]),
                           "Still \(doing): wait for it to finish")
            hold.release()
            idle(viewer)
            XCTAssertEqual(listing(out), ["P0 2.JPG", "P0.CR3", "P0.JPG", "P0.xmp"])
            viewer.perform(.undo)
            idle(viewer)
            XCTAssertEqual(listing(out), [])
        }
    }

    /// The disk that photos were copied from does not answer any more: the undo, which only takes the copies away, asks nothing
    /// of it. The redo copies from there again.
    func testTheUndoOfACopyLeavesTheDiskOfTheOriginalsAlone() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [try pairs(1)[0]])
        viewer.perform(.copy(out.path))
        idle(viewer)
        let lock = NSLock()
        nonisolated(unsafe) var asked: Set<String> = []
        ChangedFolders.whileLookingUp = { folder in lock.withLock { _ = asked.insert(folder.path) } }
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(lock.withLock { asked }, [out.path])
        viewer.perform(.redo)
        idle(viewer)
        XCTAssertEqual(lock.withLock { asked }, [out.path, folder.path])
        ChangedFolders.whileLookingUp = nil
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// The folders of an operation by other paths than its own: a link, one that is not there yet, nor the folder it goes in, two
    /// that it has for one folder, and the one that it copies from. Its thread asks the disks for them, and it alone goes through
    /// its photos for their folders.
    func testTheFoldersOfAnOperationAreKnownByAnyPath() throws {
        let link = root.appendingPathComponent("link", isDirectory: true), from = root.appendingPathComponent("from", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: out)
        try FileManager.default.createSymbolicLink(at: from, withDestinationURL: folder)
        let new = link.appendingPathComponent("a/b", isDirectory: true), there = out.appendingPathComponent("a/b", isDirectory: true)
        nonisolated(unsafe) var made = 0
        let changed = ChangedFolders(elsewhere: true, copiedFrom: { [self.folder] }) {
            made += 1
            return [self.out, link, new]
        }
        func others(_ folder: URL) -> Set<String> { Set(changed.others(for: folder).map(\.path)) }
        XCTAssertEqual(others(link), [], "nothing is halfway before its thread begins")
        changed.lookUp()
        let before = made, onMain = lookUps()
        XCTAssertEqual(others(link), [out.path])
        XCTAssertEqual(others(out), [link.path])
        XCTAssertEqual(others(folder), [])
        XCTAssertEqual(onMain(), [], "it knows them")
        try FileManager.default.createDirectory(at: there, withIntermediateDirectories: true)
        XCTAssertEqual(others(there), [new.path])
        XCTAssertTrue(changed.has(there))
        XCTAssertEqual(others(from), [folder.path])
        XCTAssertFalse(changed.has(from), "nothing changes there")
        XCTAssertEqual(made, before)
        // A path typed in a shell, to a folder that is gone.
        let gone = ChangedFolders { [URL(fileURLWithPath: "/nowhere/a/..", isDirectory: true)] }
        let isFound = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            gone.lookUp()
            isFound.signal()
        }
        XCTAssertEqual(isFound.wait(timeout: .now() + 20), .success)

        // A pair comes to the folder by the one path, which is open by the other that the operation has for it.
        let jpeg = try pairs(1)[0]
        let pair = ImageFile(url: jpeg, name: "P0.JPG", byteSize: 1, modified: 0, fileID: 0, companions: ["P0.CR3"])
        let photos = PhotosOnTheWay { [PhotosOnTheWay.Photo(pair, leaves: true, to: link)] }
        let half = ImageFile(url: out.appendingPathComponent("P0.JPG"), name: "P0.JPG", byteSize: 1, modified: 0, fileID: 7)
        XCTAssertNil(photos.photo(of: half, parted: true))
        XCTAssertEqual(photos.respelled([half], in: changed).map { photos.photo(of: $0, parted: true) }, [0])
        // No disk is asked where it comes to: a folder of that name would show.
        try FileManager.default.createDirectory(at: out.appendingPathComponent("P0.JPG"), withIntermediateDirectories: true)
        XCTAssertEqual(PhotosOnTheWay.Photo(pair, to: out).to?.hasDirectoryPath, false)
    }

    /// A copy of the picks that has not read yet which photos those are holds the ones the viewer knows of against what would
    /// take them away, but not against a mark or another copy: they stay whole where they are.
    func testAPickIsMarkedBeforeTheCopyHasReadThem() throws {
        let viewer = try makeViewer()
        let urls = try pairs(1)
        try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[0])
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        let hold = Hold(out.lastPathComponent)
        holds.append(hold)
        _ = lookUps(holding: out, by: hold)
        viewer.perform(.copyPicks(out.path))
        reach(hold)
        XCTAssertEqual(toastAfter(viewer, .trash), "Still copying the picks: wait for it to finish")
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { FileOperations.tags(of: urls[0]).names.contains { $0.contains("★★★") } }, toastText(viewer) ?? "-")
        viewer.perform(.copy(other.path))
        XCTAssertTrue(spin(20) { self.listing(self.other) == ["P0.CR3", "P0.JPG", "P0.xmp"] }, toastText(viewer) ?? "-")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// The share that a photo is copied from hangs. The keys about it ask no disk on the main thread, and a list of actions ends
    /// at the one that is refused.
    func testTheKeysOfAPhotoThatIsCopiedAskNoDisk() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        let hold = holdCopy(of: "P0.JPG")
        viewer.perform(.copy(out.path))
        reach(hold)
        nonisolated(unsafe) var asked: [String] = []
        ChangedFolders.whileLookingUp = { if Thread.isMainThread { asked.append($0.lastPathComponent) } }
        let still = "Still copying P0.JPG to out: wait for it to finish"
        for action: Action in [.trash, .delete, .move(other.path), .rename("W")] {
            XCTAssertEqual(toastAfter(viewer, action), still, action.id)
        }
        viewer.run([.move(other.path), .next])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P0.JPG")
        XCTAssertEqual(asked, [])
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !FileOperations.tags(of: urls[0]).names.isEmpty })
        viewer.perform(.copy(other.path))
        XCTAssertFalse(asked.contains(folder.lastPathComponent), "\(asked)")
        XCTAssertTrue(spin(20) { self.listing(self.other) == ["P0.CR3", "P0.JPG", "P0.xmp"] }, toastText(viewer) ?? "-")
        hold.release()
        idle(viewer)
    }

    /// The undo of a pair's move was gone past and ends, or the Trash of a pair fails, while another pair is on its way, which
    /// holds the folder's listing: that one photo waits for it, and the toast says what holds it. The others do not.
    func testOnlyThePhotoThatEndedWaitsForAListingThatIsHeld() throws {
        for fails in [false, true] {
            let viewer = try makeViewer()
            _ = try pairs(6)
            for name in ["P2.CR3", "P3.CR3", "P4.CR3", "P5.CR3"] {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let urls = (0...5).map { folder.appendingPathComponent("P\($0).JPG") }
            for k in [0, 4] { try FileOperations.write(FileOperations.Tags(names: [k == 4 ? "Reject" : "Pick"]), to: urls[k]) }
            openAndWait(viewer, [urls[0]])
            readTags(viewer)
            viewer.confirm = { _, _, _ in true }
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let first = Hold("P0.JPG"), second = Hold("P1.JPG"), redone = Hold("P2.JPG")
            holds += [first, second, redone]
            func show(_ name: String) {
                XCTAssertTrue(spin(20) { self.names(viewer).contains(name) }, "\(name): \(names(viewer))")
                viewer.perform(.jump((names(viewer).firstIndex(of: name) ?? 0) - viewer.pipeline.index))
            }
            FileOperations.movesByCopying = true
            if !fails {
                viewer.perform(.move(out.path))
                idle(viewer)
                show("P2.JPG")
                viewer.perform(.copy(other.path))
                idle(viewer)
                viewer.perform(.undo)
                idle(viewer)
                // The redo of a copy stands still, then the undo of the move. Both are gone past.
                FileOperations.whileCopying = { first.pass($0); second.pass($0); redone.pass($0) }
                viewer.commandPatience = 0.2
                viewer.perform(.redo)
                reach(redone)
                spin(0.4)
                XCTAssertEqual(toastAfter(viewer, .undo), "Still redoing the last change · ⌘Z again undoes the change before it")
                viewer.perform(.undo)
                reach(first)
                spin(0.4)
                XCTAssertEqual(toastAfter(viewer, .undo), "Still undoing the last change · ⌘Z again undoes the change before it")
                viewer.commandPatience = 60
            }
            FileOperations.whileCopying = { first.pass($0); second.pass($0); redone.pass($0) }
            show("P1.JPG")
            viewer.perform(.move(other.path))
            reach(second)
            if fails {
                show("P0.JPG")
                chmod(trash.path, 0o555)
                defer { chmod(trash.path, 0o755) }
                viewer.perform(.trash)
                XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot move P0.JPG to the Trash") == true },
                              toastText(viewer) ?? "-")
            } else {
                first.release()
                assertToast(viewer, "Undo: Move to out")
            }
            spin(0.3)
            show("P0.JPG")
            let held = "Still busy with the last photo: wait for it to finish"
            for action: Action in [.trash, .delete, .move(out.path), .copy(out.path), .rename("W")] {
                XCTAssertEqual(toastAfter(viewer, action), held, "\(action)")
            }
            for action: Action in [.copyPicks(out.path), .batch(.picks, .move(out.path)), .batch(.picks, .trash)] {
                XCTAssertEqual(toastAfter(viewer, action), held, "it is the pick: \(action)")
            }
            show("P3.JPG")
            XCTAssertEqual(toastAfter(viewer, .rename("W")),
                           fails ? held : "Still redoing the last change: wait for it to finish", "names that may come")
            XCTAssertEqual(toastAfter(viewer, .copy(out.path)), "Copied to out · ⌘Z")
            letGo(viewer, urls[3])
            XCTAssertEqual(listing(out), ["P3.JPG"])
            FileOperations.movesByCopying = false
            XCTAssertEqual(toastAfter(viewer, .trash), "Moved to Trash · ⌘Z")
            show("P0.JPG")
            viewer.perform(.trashRejects)  // not of the photo on screen
            XCTAssertTrue(spin(20) { self.listing(self.trash).contains("P4.JPG") }, toastText(viewer) ?? "-")
            show("P5.JPG")
            XCTAssertEqual(toastAfter(viewer, .move(out.path)), "Moved to out · ⌘Z")
            second.release()
            redone.release()
            idle(viewer)
            show("P0.JPG")
            XCTAssertTrue(spin(20) { self.toastAfter(viewer, .trash)?.hasPrefix("Still") == false }, toastText(viewer) ?? "-")
            XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z")
            idle(viewer)
            viewer.close()
            for folder in [folder!, out, other, trash] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// The Trash of a pair fails while a pair of another folder is on its way: that holds no listing of this one, so the photo
    /// that came back waits for no more than its own.
    func testAPhotoThatCameBackIsListedAgainBesideAMoveElsewhere() throws {
        let viewer = try makeViewer()
        let apart = root.appendingPathComponent("apart", isDirectory: true)
        for url in [apart, trash] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let urls = try pairs(2)
        for name in ["P1.JPG", "P1.CR3"] {
            try FileManager.default.moveItem(at: folder.appendingPathComponent(name), to: apart.appendingPathComponent(name))
        }
        openAndWait(viewer, [apart.appendingPathComponent("P1.JPG")])
        let hold = holdCopy(of: "P1.JPG", moves: true)
        viewer.perform(.move(out.path))
        reach(hold)
        openAndWait(viewer, [urls[0]])
        chmod(trash.path, 0o555)
        defer { chmod(trash.path, 0o755) }
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot move P0.JPG to the Trash") == true },
                      toastText(viewer) ?? "-")
        chmod(trash.path, 0o755)
        XCTAssertTrue(spin(20) { self.toastAfter(viewer, .trash)?.hasPrefix("Still") == false }, toastText(viewer) ?? "-")
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z")
        XCTAssertTrue(viewer.isRunningFileOperation, "the other pair is still on its way")
        hold.release()
        idle(viewer)
    }

    /// The toast after `action`, as if there had been none before.
    private func toastAfter(_ viewer: ViewerWindowController, _ action: Action) -> String? {
        hud(viewer).showToast("-")
        viewer.perform(action)
        return toastText(viewer)
    }

    /// The listing after a rename waits for a pair that was copied meanwhile and stands still: the undo gives that up too, and is
    /// not for that pair.
    func testTheListingAfterARenameGivesUpAPairThatStandsStill() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        openAndWait(viewer, [urls[0]])
        viewer.commandPatience = 0.7
        let rename = RenameHold(before: "P0.CR3")
        viewer.perform(.rename("W"))
        rename.wait()
        viewer.perform(.next)
        let hold = holdCopy(of: "P1.JPG")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[2]) })
        rename.release()
        assertToast(viewer, "Renamed to W.JPG with P0.CR3 and P0.xmp · ⌘Z")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits for the last rename")
        assertToast(viewer, "Still copying P1.JPG to out · ⌘Z again undoes the last change")
        XCTAssertTrue(spin(20) { self.names(viewer) == ["P1.JPG", "P2.JPG", "W.JPG"] }, "\(names(viewer))")
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Tags")
        XCTAssertFalse(FileOperations.isPicked(urls[2]))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.names(viewer) == ["P0.JPG", "P1.JPG", "P2.JPG"] }, "\(names(viewer))")
        hold.release()
        idle(viewer)
    }

    /// A rename is never gone past, however long it stands still: the names of its files are not known until it ends.
    func testNoUndoGoesPastARenameThatStandsStill() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        openAndWait(viewer, [urls[2]])
        pick(viewer)
        viewer.perform(.first)
        viewer.commandPatience = 0.3
        let hold = RenameHold(before: "P0.CR3")
        viewer.perform(.rename("W"))
        hold.wait()
        for _ in 1...2 {
            viewer.perform(.undo)
            XCTAssertEqual(toastText(viewer), "Undo waits for the last rename")
            assertToast(viewer, "Still busy with the last photo: wait for it to finish")
        }
        XCTAssertTrue(FileOperations.isPicked(urls[2]))
        hold.release()
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("W.JPG") })
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { FileActions.renamesInFlight.isEmpty && self.names(viewer).contains("P0.JPG") })
        XCTAssertTrue(FileOperations.isPicked(urls[2]), "the rename was the last change")
    }

    /// Marked, moved, and copied from there to a share that hangs: the mark and the move are left where they are, not lost.
    func testTheChangesBeforeACopyThatStandsStillAreNotLost() throws {
        let viewer = try makeViewer()
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        pick(viewer)
        viewer.perform(.move(other.path))
        XCTAssertEqual(listing(other), ["img00.jpg"])
        openAndWait(viewer, [other.appendingPathComponent("img00.jpg")])
        viewer.commandPatience = 0.5
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.undo)
        assertToast(viewer, "Still copying img00.jpg to out · ⌘Z again undoes the change before it")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing else to undo: still copying img00.jpg to out")
        hold.release()
        idle(viewer)
        for text in ["Undo: Copy to out", "Undo: Move to other"] {
            viewer.perform(.undo)
            assertToast(viewer, text)
            idle(viewer)
        }
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg"])
        XCTAssertTrue(FileOperations.isPicked(urls[0]))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[0]) }, toastText(viewer) ?? "-")
    }

    /// The redo of a pair's copy stands still. The undo goes past it, and what that took back is redone, while the pair still
    /// has its place below; no rename begins beside it.
    func testAnUndoGoesPastARedoThatStandsStill() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[2])
        openAndWait(viewer, [urls[1]])
        readTags(viewer)
        pick(viewer)
        viewer.perform(.first)
        viewer.perform(.copy(out.path))
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        let hold = holdCopy(of: "P0.JPG")
        viewer.perform(.redo)
        reach(hold)
        viewer.commandPatience = 0.2
        spin(0.4)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Still redoing the last change · ⌘Z again undoes the change before it")
        XCTAssertTrue(FileOperations.isPicked(urls[1]))
        viewer.commandPatience = 60
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Tags")
        XCTAssertFalse(FileOperations.isPicked(urls[1]))
        viewer.perform(.last)
        for action: Action in [.rename("Z"), .batch(.picks, .rename("Z{index}"))] {
            XCTAssertEqual(toastAfter(viewer, action), "Still redoing the last change: wait for it to finish", "\(action)")
        }
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        XCTAssertTrue(spin(20) { self.toastAfter(viewer, .redo) == "Nothing to redo" }, toastText(viewer) ?? "-")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, "redone after it began: \(toastText(viewer) ?? "-")")
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// The undo of a batch stands still, and is gone past: no batch and no rename begins beside it, whatever else was undone
    /// meanwhile, and the photos it has yet to put back are left alone. Those of the rejects' batch too.
    func testABatchThatStoodStillKeepsItsPhotos() throws {
        let viewer = try makeViewer()
        let urls = try pairs(4)
        for k in [0, 1] { try FileOperations.write(FileOperations.Tags(names: ["Reject"]), to: urls[k]) }
        openAndWait(viewer, [urls[3]])
        readTags(viewer)
        pick(viewer)
        viewer.confirm = { _, _, _ in true }
        // The rejects on their way to the Trash.
        var hold = holdTrash(of: "P0.JPG")
        viewer.perform(.trashRejects)
        reach(hold)
        viewer.commandPatience = 0.2
        spin(0.4)
        XCTAssertEqual(toastAfter(viewer, .undo),
                       "Still moving the rejects to the Trash · ⌘Z again undoes the change before it")
        viewer.commandPatience = 60
        // Listed as it is now, with the RAW of the photo that is halfway.
        list(viewer) { self.names(viewer) == ["P0.CR3", "P1.JPG", "P2.JPG", "P3.JPG"] }
        viewer.perform(.first)
        for name in ["P0.CR3", "P1.JPG"] {
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name)
            XCTAssertEqual(toastAfter(viewer, .trash), "Still moving the rejects to the Trash: wait for it to finish", name)
            viewer.perform(.next)
        }
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(trash), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG"])
        list(viewer) { self.names(viewer) == ["P2.JPG", "P3.JPG"] }

        // Their undo.
        hold = Hold("P1.JPG")
        holds.append(hold)
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { hold.pass($0) }
        viewer.perform(.undo)
        reach(hold)
        FileOperations.movesByCopying = false
        viewer.commandPatience = 0.2
        spin(0.4)
        XCTAssertEqual(toastAfter(viewer, .undo), "Still undoing the last change · ⌘Z again undoes the change before it")
        viewer.commandPatience = 60
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Tags")
        XCTAssertFalse(FileOperations.isPicked(urls[3]))
        for action: Action in [.rename("Z"), .copyPicks(out.path), .batch(.picks, .rename("Z{index}"))] {
            XCTAssertEqual(toastAfter(viewer, action), "Still undoing the last change: wait for it to finish", "\(action)")
        }
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), ["P0.CR3", "P0.JPG", "P0.xmp"] + (1...3).flatMap { ["P\($0).CR3", "P\($0).JPG"] })
    }

    /// What was passed over fails at last, an undo or a copy: no undo in line is for it, so that of another photo stays.
    func testWhatWasPassedOverDropsNoUndo() throws {
        for undone in [true, false] {
            let viewer = try makeViewer()
            let urls = try pairs(3)
            openAndWait(viewer, [urls[0]])
            if undone {
                viewer.perform(.move(out.path))
                idle(viewer)
            }
            let gone = holdCopy(of: "P0.JPG", moves: undone)
            viewer.perform(undone ? .undo : .copy(out.path))
            reach(gone)
            FileOperations.movesByCopying = false
            viewer.commandPatience = 0.3
            spin(0.5)
            viewer.perform(.undo)
            assertToast(viewer, undone ? "Still undoing the last change · ⌘Z again undoes the change before it"
                        : "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
            viewer.commandPatience = 60
            let kept = Hold("P1.JPG")
            holds.append(kept)
            FileOperations.whileCopying = { gone.pass($0); kept.pass($0) }
            if !undone { viewer.perform(.next) }
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "P1.JPG")
            viewer.perform(.copy(other.path))
            reach(kept)
            viewer.perform(.undo)
            XCTAssertEqual(toastText(viewer), "Undo waits · still copying P1.JPG to other")
            if undone {  // another app writes to the photo meanwhile
                let written = try FileHandle(forWritingTo: out.appendingPathComponent("P0.JPG"))
                try written.seekToEnd()
                try written.write(contentsOf: Data([0]))
                try written.close()
            } else {
                chmod(out.path, 0o555)
            }
            gone.release()
            XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix(undone ? "Undo failed: " : "Cannot copy P0.JPG") == true },
                          toastText(viewer) ?? "-")
            kept.release()
            assertToast(viewer, "Undo: Copy to other")
            idle(viewer)
            XCTAssertEqual(listing(other), [])
            viewer.close()
            chmod(out.path, 0o755)
            for name in listing(out) { try FileManager.default.removeItem(at: out.appendingPathComponent(name)) }
        }
    }

    /// The copy of a photo is gone past, and ⌘Z waits for that of another one, which began before it. The first one ends first,
    /// whole or not: the undos in line keep to what they were for, past it and past the mark that photo had before. Then it is
    /// undone in its turn.
    func testAnUndoInLineKeepsToItsPhotoWhenANewerOneEndsFirst() throws {
        for fails in [false, true] {
            let viewer = try makeViewer()
            let urls = try pairs(3)
            openAndWait(viewer, [urls[2]])
            pick(viewer)
            let older = Hold("P0.JPG"), newer = Hold("P1.JPG")
            holds += [older, newer]
            FileOperations.whileCopying = { older.pass($0); newer.pass($0) }
            viewer.perform(.first)
            viewer.perform(.copy(out.path))
            reach(older)
            viewer.perform(.next)
            viewer.perform(.flag("pick"))
            XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) })
            viewer.perform(.copy(other.path))
            reach(newer)
            viewer.commandPatience = 0.3
            viewer.perform(.undo)
            assertToast(viewer, "Still copying P1.JPG to other · ⌘Z again undoes the change before it")
            viewer.commandPatience = 60
            for _ in 1...3 { viewer.perform(.undo) }
            XCTAssertEqual(toastText(viewer), "Undo waits · still copying P0.JPG to out")
            if fails { chmod(other.path, 0o555) }
            hud(viewer).showToast("-")
            newer.release()
            letGo(viewer, urls[1])
            spin(0.3)
            chmod(other.path, 0o755)
            let copied = fails ? [] : ["P1.CR3", "P1.JPG"]
            XCTAssertEqual(listing(other), copied, "no undo in line is for it")
            XCTAssertTrue(FileOperations.isPicked(urls[1]), "nor for what its photo had before")
            XCTAssertEqual(toastText(viewer), fails ? "Cannot copy P1.JPG: Permission denied" : "-")
            older.release()
            // The one of P0, the one of P2's mark, and one for which nothing is left.
            assertToast(viewer, "Nothing else to undo")
            idle(viewer)
            XCTAssertEqual(listing(out), [])
            XCTAssertFalse(FileOperations.isPicked(urls[2]))
            XCTAssertEqual(listing(other), copied)
            XCTAssertTrue(FileOperations.isPicked(urls[1]))
            if !fails {
                viewer.perform(.undo)
                assertToast(viewer, "Undo: Copy to other")
                XCTAssertEqual(listing(other), [])
            }
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) })
            XCTAssertEqual(toastAfter(viewer, .undo), "Nothing to undo")
            viewer.close()
        }
    }

    /// The same when what was gone past is an undo, which fails as its folder is read-only: ⌘Z stays for the move of the other
    /// photo, and is not spent on a second try. When that move does not get on either, the toast says what comes next.
    func testAnUndoInLineIsNotSpentOnAnUndoThatFailed() throws {
        for ends in [true, false] {
            let viewer = try makeViewer()
            let apart = root.appendingPathComponent("apart \(ends)", isDirectory: true)  // the one that can be written to
            try FileManager.default.createDirectory(at: apart, withIntermediateDirectories: true)
            let urls = try pairs(2)
            for name in ["P0.JPG", "P0.CR3", "P0.xmp"] {
                try FileManager.default.moveItem(at: folder.appendingPathComponent(name), to: apart.appendingPathComponent(name))
            }
            openAndWait(viewer, [apart.appendingPathComponent("P0.JPG")])
            let older = holdCopy(of: "P0.JPG", moves: true)
            viewer.perform(.move(out.path))
            reach(older)
            openAndWait(viewer, [urls[1]])
            viewer.perform(.move(other.path))
            letGo(viewer, urls[1])
            XCTAssertEqual(listing(other), ["P1.CR3", "P1.JPG"])
            let newer = Hold("P1.JPG")
            holds.append(newer)
            FileOperations.whileCopying = { newer.pass($0) }
            viewer.commandPatience = 0.3
            viewer.perform(.undo)
            reach(newer)
            spin(0.5)
            XCTAssertEqual(toastAfter(viewer, .undo), "Still undoing the last change · ⌘Z again undoes the change before it")
            viewer.commandPatience = ends ? 60 : 2
            XCTAssertEqual(toastAfter(viewer, .undo), "Undo waits · still moving P0.JPG to out")
            chmod(folder.path, 0o555)
            defer { chmod(folder.path, 0o755) }
            newer.release()
            XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Undo failed: Cannot restore P1.JPG") == true },
                          toastText(viewer) ?? "-")
            if ends {
                older.release()
                assertToast(viewer, "Undo: Move to out")
                idle(viewer)
                XCTAssertEqual(listing(apart), ["P0.CR3", "P0.JPG", "P0.xmp"])
            } else {
                assertToast(viewer, "Still moving P0.JPG to out · ⌘Z again undoes the last change")
            }
            XCTAssertEqual(listing(other), ["P1.CR3", "P1.JPG"])
            chmod(folder.path, 0o755)
            viewer.perform(.undo)
            assertToast(viewer, "Undo: Move to other")
            XCTAssertEqual(listing(folder), ["P1.CR3", "P1.JPG"])
            older.release()
            idle(viewer)
            XCTAssertEqual(listing(out), ends ? [] : ["P0.CR3", "P0.JPG", "P0.xmp"])
            viewer.close()
        }
    }

    /// The copy that an undo waits for fails, and the undo goes: the next one is for the copy it had gone past, which has ended.
    func testWhatWasPassedOverIsNextOnceTheUndoInLineIsDropped() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        let gone = Hold("P0.JPG"), failing = Hold("P1.JPG")
        holds += [gone, failing]
        FileOperations.whileCopying = { gone.pass($0); failing.pass($0) }
        viewer.perform(.copy(out.path))
        reach(gone)
        viewer.commandPatience = 0.3
        spin(0.5)
        viewer.perform(.undo)
        assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
        viewer.commandPatience = 60
        viewer.perform(.next)
        viewer.perform(.copy(other.path))
        reach(failing)
        XCTAssertEqual(toastAfter(viewer, .undo), "Undo waits · still copying P1.JPG to other")
        gone.release()
        letGo(viewer, urls[0])
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
        chmod(other.path, 0o555)
        defer { chmod(other.path, 0o755) }
        failing.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy P1.JPG") == true }, toastText(viewer) ?? "-")
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Copy to out")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// A redo in line is refused, as a photo it is about is still on its way, or was until a moment ago, which the undos go past
    /// all the same: what waits behind it goes, and takes back nothing older.
    func testARedoInLineThatIsRefusedDropsTheRest() throws {
        for ended in [false, true] {
            let viewer = try makeViewer()
            let urls = try pairs(2)
            openAndWait(viewer, [urls[1]])
            pick(viewer)
            viewer.perform(.first)
            let gone = Hold("P0.JPG"), kept = Hold("P1.JPG")
            holds += [gone, kept]
            FileOperations.whileCopying = { gone.pass($0); kept.pass($0) }
            viewer.perform(.copy(out.path))
            reach(gone)
            viewer.commandPatience = 0.3
            spin(0.5)
            viewer.perform(.undo)
            assertToast(viewer, "Still copying P0.JPG to out · ⌘Z again undoes the change before it")
            viewer.commandPatience = 60
            viewer.perform(.flag("pick"))
            XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[0]) })
            viewer.perform(.next)
            viewer.perform(.copy(other.path))
            reach(kept)
            for action in [Action.undo, .undo, .redo, .undo] { viewer.perform(action) }
            if ended {
                gone.release()
                letGo(viewer, urls[0])
            }
            kept.release()
            assertToast(viewer, ended ? "Nothing else to redo" : "Still copying P0.JPG to out: wait for it to finish")
            spin(0.3)
            XCTAssertEqual(listing(other), [])
            XCTAssertFalse(FileOperations.isPicked(urls[0]))
            XCTAssertTrue(FileOperations.isPicked(urls[1]), "older than what the redo was for")
            gone.release()
            idle(viewer)
            viewer.perform(.redo)
            XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[0]) }, toastText(viewer) ?? "-")
            idle(viewer)
            viewer.close()
            for folder in [folder!, out] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// A pair was moved twice. The second move is undone, and the undo of the first one stands still: once that is passed over,
    /// a redo of the second move would take the pair apart. It says what runs, and so does each one until that ends; the redo of
    /// another photo's change goes ahead.
    func testARedoLeavesAPhotoThatAnUndoStillMoves() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[1]])
        pick(viewer)
        viewer.perform(.first)
        viewer.perform(.move(out.path))
        idle(viewer)
        openAndWait(viewer, [out.appendingPathComponent("P0.JPG")])
        viewer.perform(.move(other.path))
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        let whole = ["P0.CR3", "P0.JPG", "P0.xmp"]
        XCTAssertEqual(listing(out), whole)
        let hold = holdCopy(of: "P0.JPG", moves: true)
        viewer.perform(.undo)
        reach(hold)
        FileOperations.movesByCopying = false
        viewer.commandPatience = 0.2
        spin(0.4)
        XCTAssertEqual(toastAfter(viewer, .redo), "Still undoing the last change · ⌘Z again undoes the change before it")
        viewer.commandPatience = 60
        let still = "Still undoing the last change: wait for it to finish"
        for _ in 1...2 { XCTAssertEqual(toastAfter(viewer, .redo), still) }
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Tags")
        XCTAssertFalse(FileOperations.isPicked(urls[1]))
        viewer.perform(.redo)
        assertToast(viewer, "Redo: Tags")
        XCTAssertTrue(FileOperations.isPicked(urls[1]))
        XCTAssertEqual(toastAfter(viewer, .redo), still)
        spin(0.2)
        XCTAssertEqual(listing(other), [])
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), whole + ["P1.CR3", "P1.JPG"])
        for text in ["Redo: Move to out", "Redo: Move to other"] {
            viewer.perform(.redo)
            assertToast(viewer, text)
            idle(viewer)
        }
        XCTAssertEqual(listing(other), whole)
        XCTAssertEqual(toastAfter(viewer, .redo), "Nothing to redo")
    }

    // MARK: A photo that is being copied (#244)

    /// The Trash, a delete, a move and a rename of a photo that is being copied, alone or in a batch, are refused with what
    /// runs, before anything is asked; another photo's go ahead. The copy is whole.
    func testAPhotoThatIsBeingCopiedKeepsItsFiles() throws {
        let viewer = try makeViewer()
        let urls = try pairs(3)
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        viewer.perform(.flag("reject"))
        XCTAssertTrue(spin(20) { FileOperations.isRejected(urls[0]) })
        idle(viewer)
        viewer.confirm = { message, _, _ in XCTFail("asked: \(message)"); return false }
        let hold = holdCopy(of: "P0.JPG")
        viewer.perform(.copy(out.path))
        reach(hold)
        let still = "Still copying P0.JPG to out: wait for it to finish"
        for action: Action in [.trash, .delete, .move(other.path), .rename("W"), .trashRejects, .moveRejects(other.path)] {
            hud(viewer).showToast("-")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), still, "\(action)")
        }
        viewer.perform(.filter("rejects"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["P0.JPG"] }, "\(names(viewer))")
        for each: Action in [.trash, .move(other.path), .rename("W{index}")] {
            let action = Action.batch(.filtered, each)
            hud(viewer).showToast("-")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), still, "\(action)")
        }
        viewer.perform(.filter("none"))
        XCTAssertTrue(spin(20) { self.names(viewer).count == 3 }, "\(names(viewer))")
        // No other photo waits.
        viewer.perform(.last)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P2.JPG")
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { self.listing(self.trash) == ["P2.CR3", "P2.JPG"] }, "\(listing(trash))")
        XCTAssertEqual(listing(folder), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG"])
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
        XCTAssertEqual(listing(other), [])
        viewer.perform(.first)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z", "it is copied")
        idle(viewer)
    }

    /// A RAW is being copied when its JPEG arrives and it becomes a companion of that: what takes the JPEG away would take the
    /// RAW along.
    func testARAWThatIsBeingCopiedIsHeldAsTheCompanionItBecomes() throws {
        let viewer = try makeViewer()
        let jpeg = try pairs(2)[0], early = root.appendingPathComponent("P0.JPG")
        try FileManager.default.moveItem(at: jpeg, to: early)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("P0.xmp"))
        openAndWait(viewer, [folder.appendingPathComponent("P1.JPG")])
        viewer.perform(.first)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P0.CR3")
        let hold = holdCopy(of: "P0.CR3")
        viewer.perform(.copy(out.path))
        reach(hold)
        try FileManager.default.moveItem(at: early, to: jpeg)
        list(viewer) { viewer.pipeline.files.first?.companions == ["P0.CR3"] }
        viewer.perform(.first)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P0.JPG")
        for action: Action in [.trash, .move(other.path), .rename("W")] {
            hud(viewer).showToast("-")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still copying P0.CR3 to out: wait for it to finish", "\(action)")
        }
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3"])
        XCTAssertEqual(listing(folder).filter { $0.hasPrefix("P0") }, ["P0.CR3", "P0.JPG"])
    }

    /// So does the redo of a copy; and the answer to a question comes too late when a copy has begun meanwhile.
    func testARedoneCopyAndOneBegunDuringAQuestionKeepTheirFiles() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.copy(out.path))
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        var hold = holdCopy(of: "P0.JPG")
        viewer.perform(.redo)
        reach(hold)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still redoing the last change: wait for it to finish")
        viewer.perform(.next)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P1.CR3 · ⌘Z")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])

        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        hold = holdCopy(of: "P0.JPG")
        actions.confirmDelete = { [unowned viewer] _, _ in
            viewer.perform(.copy(self.other.path))  // a command of another app
            self.reach(hold)
            return true
        }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P0.JPG")
        viewer.perform(.delete)
        XCTAssertEqual(toastText(viewer), "Still copying P0.JPG to other: wait for it to finish")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), ["P0.CR3", "P0.JPG", "P0.xmp"])
        XCTAssertEqual(listing(other), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// A photo that an undo moves back to where it was, with its RAW, is held as one that is copied, alone or in a batch, by any
    /// path to its folder.
    func testAPhotoThatAnUndoMovesBackKeepsItsFiles() throws {
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        for batch in [false, true] {
            let viewer = try makeViewer()
            let urls = try pairs(4)
            for k in [0, 1, 2] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
            openAndWait(viewer, [urls[1]])
            readTags(viewer)
            FileOperations.movesByCopying = true
            viewer.perform(batch ? .batch(.picks, .move(other.path)) : .move(other.path))
            idle(viewer)
            XCTAssertEqual(listing(other).count, batch ? 7 : 2)
            openAndWait(viewer, [other.appendingPathComponent("P1.JPG")])
            readTags(viewer)
            let hold = holdCopy(of: "P1.JPG", moves: true)
            viewer.perform(.undo)
            reach(hold)
            FileOperations.movesByCopying = false
            let still = "Still undoing the last change: wait for it to finish"
            for action: Action in [.trash, .delete, .move(out.path), .rename("W")] {
                XCTAssertEqual(toastAfter(viewer, action), still, "\(batch) \(action)")
            }
            let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
            func isHeld(_ url: URL) -> Bool { actions.stillCopies([FileOperations.imageFile(at: url)]) == still }
            // Where it comes back to, its RAW alone, and by another path to its folder.
            XCTAssertTrue(isHeld(urls[1]))
            XCTAssertTrue(isHeld(link.appendingPathComponent("P1.JPG")))
            XCTAssertTrue(isHeld(other.appendingPathComponent("P1.CR3")))
            XCTAssertTrue(isHeld(folder.appendingPathComponent("P1 2.CR3")), "its name was taken")
            XCTAssertFalse(isHeld(folder.appendingPathComponent("P1 b.CR3")))
            XCTAssertFalse(isHeld(urls[3]), "another photo")
            // The last one is put back first.
            if batch { XCTAssertEqual([0, 2].map { isHeld(other.appendingPathComponent("P\($0).JPG")) }, [true, false]) }
            hold.release()
            idle(viewer)
            XCTAssertEqual(listing(other), [])
            XCTAssertEqual(listing(folder), ["P0.CR3", "P0.JPG", "P0.xmp"] + (1...3).flatMap { ["P\($0).CR3", "P\($0).JPG"] })
            viewer.close()
        }
    }

    /// The redo of a batch of copies holds what it has yet to copy; and a photo is the same one by another path to its folder.
    func testTheRedoOfABatchHoldsThePhotosItHasYetToCopy() throws {
        let viewer = try makeViewer()
        let urls = try pairs(4)
        for k in [0, 1, 2] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
        openAndWait(viewer, [urls[1]])
        readTags(viewer)
        viewer.perform(.copyPicks(out.path))
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        var hold = holdCopy(of: "P1.JPG")
        viewer.perform(.redo)
        reach(hold)
        for _ in [1, 2] {
            XCTAssertEqual(toastAfter(viewer, .trash), "Still redoing the last change: wait for it to finish")
            viewer.perform(.next)
        }
        XCTAssertEqual(toastAfter(viewer, .trash), "Moved to Trash with P3.CR3 · ⌘Z")
        viewer.perform(.first)
        XCTAssertEqual(toastAfter(viewer, .trash), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z", "it is copied")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG", "P2.CR3", "P2.JPG"])

        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        hold = holdCopy(of: "P1.JPG")
        viewer.perform(.copyPicks(other.path))
        reach(hold)
        openAndWait(viewer, [link.appendingPathComponent("P2.JPG")])
        XCTAssertEqual(toastAfter(viewer, .trash), "Still copying the picks: wait for it to finish")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(other), ["P1.CR3", "P1.JPG", "P2.CR3", "P2.JPG"])
    }

    /// The answer to a batch's question comes too late when a copy of one of its photos has begun meanwhile.
    func testACopyBegunDuringTheQuestionOfABatchKeepsItsFiles() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        for url in urls { try FileOperations.write(FileOperations.Tags(names: ["Reject"]), to: url) }
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        var hold: Hold!
        let copies = { [unowned self, unowned viewer] in
            hold = holdCopy(of: "P0.JPG")
            viewer.perform(.copy(out.path))  // a command of another app
            reach(hold)
        }
        viewer.confirm = { _, _, _ in copies(); return true }
        XCTAssertEqual(toastAfter(viewer, .trashRejects), "Still copying P0.JPG to out: wait for it to finish")
        hold.release()
        idle(viewer)
        viewer.perform(.filter("rejects"))
        XCTAssertTrue(spin(20) { self.names(viewer).count == 2 && !viewer.isListingPendingForTests })
        try FileManager.default.removeItem(at: out)
        viewer.answerRename = { _ in copies(); return "W{index}" }
        XCTAssertEqual(toastAfter(viewer, .batch(.filtered, .rename(nil))), "Still copying P0.JPG to out: wait for it to finish")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG"])
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
    }

    /// A batch holds the photos it has yet to copy, not those it has copied nor the others.
    func testABatchHoldsThePhotosItHasYetToCopy() throws {
        let viewer = try makeViewer()
        let urls = try pairs(4)
        for k in [0, 1, 2] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        let hold = holdCopy(of: "P1.JPG")
        viewer.perform(.next)
        viewer.perform(.copyPicks(out.path))
        viewer.perform(.trash)  // at once, before it has read which photos it copies
        XCTAssertEqual(toastText(viewer), "Still copying the picks: wait for it to finish")
        reach(hold)
        for k in [1, 2] {
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "P\(k).JPG")
            hud(viewer).showToast("-")
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Still copying the picks: wait for it to finish")
            viewer.perform(.next)
        }
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P3.CR3 · ⌘Z", "it is no pick")
        viewer.perform(.first)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash with P0.CR3 and P0.xmp · ⌘Z", "it is copied")
        hold.release()
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp", "P1.CR3", "P1.JPG", "P2.CR3", "P2.JPG"])
    }

    /// Copy a pair, undo the copy, copy it again while the undo still deletes: the second copy would leave out the RAW of the
    /// first, which goes a moment later. It is refused with what runs, alone or in a batch; one to another folder is not.
    func testACopyWaitsForTheUndoInItsFolder() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[0])
        // The same folder by another name.
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: out)
        openAndWait(viewer, [urls[0]])
        readTags(viewer)
        viewer.perform(.copy(out.path))
        idle(viewer)
        let whole = ["P0.CR3", "P0.JPG", "P0.xmp"]
        XCTAssertEqual(listing(out), whole)
        let hold = holdTrash(of: "P0.JPG")
        viewer.perform(.undo)
        reach(hold)
        for action: Action in [.copy(out.path), .copy(link.path)] {
            hud(viewer).showToast("-")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish", "\(action)")
        }
        viewer.perform(.copy(other.path))
        XCTAssertTrue(spin(20) { self.listing(self.other) == whole }, "\(listing(other)), \(toastText(viewer) ?? "-")")
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        viewer.perform(.copy(out.path))
        idle(viewer)
        XCTAssertEqual(listing(out), whole)

        // A pair that goes to the Trash from there, and a photo to another volume; the picks' copy too.
        openAndWait(viewer, [out.appendingPathComponent("P0.JPG")])
        let leaving = holdTrash(of: "P0.JPG")
        viewer.perform(.trash)
        reach(leaving)
        viewer.open([urls[0]])
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && self.names(viewer) == ["P0.JPG", "P1.JPG"] })
        readTags(viewer)
        for action: Action in [.copy(out.path), .copyPicks(out.path)] {
            hud(viewer).showToast("-")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still moving P0.JPG to the Trash: wait for it to finish", "\(action)")
        }
        leaving.release()
        idle(viewer)
        try FileManager.default.copyItem(at: urls[1], to: out.appendingPathComponent("P1.JPG"))
        openAndWait(viewer, [out.appendingPathComponent("P1.JPG")])
        let moving = holdCopy(of: "P1.JPG", moves: true)
        viewer.perform(.move(trash.path))
        reach(moving)
        viewer.open([urls[1]])
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && self.names(viewer) == ["P0.JPG", "P1.JPG"] })
        readTags(viewer)
        viewer.perform(.copy(out.path))
        XCTAssertEqual(toastText(viewer), "Still moving P1.JPG to Trash: wait for it to finish")
        moving.release()
        idle(viewer)
        // A pair that gets another name there.
        writeImage(out.appendingPathComponent("Q.JPG"), width: 60, height: 40, gray: 0.4)
        try Data("raw".utf8).write(to: out.appendingPathComponent("Q.CR3"))
        openAndWait(viewer, [out.appendingPathComponent("Q.JPG")])
        let renaming = RenameHold(before: "Q.CR3")
        viewer.perform(.rename("K"))
        renaming.wait()
        openAndWait(viewer, [urls[1]])
        XCTAssertEqual(toastAfter(viewer, .copy(out.path)), "Still renaming Q.JPG: wait for it to finish")
        renaming.release()
        idle(viewer)
        for name in ["K.JPG", "K.CR3"] { try FileManager.default.removeItem(at: out.appendingPathComponent(name)) }
        readTags(viewer)
        viewer.perform(.copyPicks(out.path))
        idle(viewer)
        XCTAssertEqual(listing(out), whole)
    }

    /// Another app took the RAW, which the copy was asked to take along: it says so by name, and is no plain success.
    func testACopyWithoutItsRAWSaysSo() throws {
        let viewer = try makeViewer(toml: "[slots]\nout = \"\(out.path)\"\n")
        let urls = try pairs(2)
        openAndWait(viewer, [urls[0]])
        // Once the copy has begun: a listing that knew of it before would leave nothing to say.
        let raw = folder.appendingPathComponent("P0.CR3")
        ChangedFolders.whileLookingUp = { [out] in if $0.path == out.path { try? FileManager.default.removeItem(at: raw) } }
        var answer: CommandAnswer?
        viewer.run("file.copy:out") { answer = $0 }
        XCTAssertTrue(spin(20) { answer != nil })
        ChangedFolders.whileLookingUp = nil
        XCTAssertEqual(answer, .failed("Copied to out without P0.CR3 · ⌘Z · P0.CR3 is no longer there"))
        XCTAssertEqual(listing(out), ["P0.JPG", "P0.xmp"])
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(out), [])
    }

    /// The folders that are looked up on the main thread from now on, while `hold` holds what looks up `held` elsewhere.
    private func lookUps(holding held: URL? = nil, by hold: Hold? = nil) -> () -> [URL] {
        let lock = NSLock()
        nonisolated(unsafe) var onMain: [URL] = []
        ChangedFolders.whileLookingUp = { folder in
            guard Thread.isMainThread else { return folder.path == held?.path ? hold?.pass(folder) ?? () : () }
            lock.withLock { onMain.append(folder) }
        }
        return { lock.withLock { onMain } }
    }

    /// A share does not answer the copy that looks for its folder: the viewer does not wait for it, whatever is opened, listed or
    /// copied to there meanwhile.
    func testAFolderThatDoesNotAnswerHoldsNothingUp() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        writeImage(other.appendingPathComponent("x.jpg"), width: 60, height: 40, gray: 0.4)
        openAndWait(viewer, [urls[0]])
        let hold = Hold(out.lastPathComponent)
        holds.append(hold)
        let onMain = lookUps(holding: out, by: hold)
        viewer.perform(.copy(out.path))
        reach(hold)
        let began = Date()
        viewer.open([other.appendingPathComponent("x.jpg")])
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && self.names(viewer) == ["x.jpg"] })
        viewer.rescanFolder()
        viewer.perform(.copy(out.path))
        XCTAssertEqual(toastText(viewer), "Copied to out · ⌘Z")
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertEqual(onMain().map(\.path).filter { $0 == self.out.path }, [])
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp", "x.jpg"])
    }

    /// A busy folder goes by its name on the main thread: a copy there finds out on its own thread that an operation takes files
    /// from it by another name, and fails with what runs.
    func testACopyToABusyFolderFindsWhatChangesItByAnotherName() throws {
        let viewer = try makeViewer()
        let urls = try pairs(2)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: out)
        writeImage(out.appendingPathComponent("Q.JPG"), width: 60, height: 40, gray: 0.4)
        try Data("raw".utf8).write(to: out.appendingPathComponent("Q.CR3"))
        viewer.open([folder, out])
        XCTAssertTrue(spin(20) { self.names(viewer) == ["P0.JPG", "P1.JPG", "Q.JPG"] && !viewer.isListingPendingForTests })
        let copying = holdCopy(of: "P0.JPG")
        viewer.perform(.copy(link.path))
        reach(copying)
        viewer.perform(.last)
        let leaving = holdTrash(of: "Q.JPG")
        viewer.perform(.trash)
        reach(leaving)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "P1.JPG", "\(toastText(viewer) ?? "-")")
        let onMain = lookUps()
        viewer.perform(.copy(link.path))
        XCTAssertEqual(onMain().map(\.path).filter { $0 == link.path }, [])
        assertToast(viewer, "Still moving Q.JPG to the Trash: wait for it to finish")
        for hold in [copying, leaving] { hold.release() }
        idle(viewer)
        XCTAssertEqual(listing(out), ["P0.CR3", "P0.JPG", "P0.xmp"])
        XCTAssertEqual(listing(folder).count, 5, "\(urls)")
    }

    /// A photo is on its way to a folder, which may not answer any more: another one goes there in the background too, and
    /// nothing is asked of the folder on the main thread.
    func testAPhotoGoesToABusyFolderInTheBackground() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[0]])
        // A move is under way there: a copy asks that folder whether the move changes it.
        let moving = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.move(other.path))
        reach(moving)
        let onMain = lookUps()
        viewer.perform(.copy(other.path))
        XCTAssertEqual(toastText(viewer), "Copied to other · ⌘Z")
        XCTAssertEqual(onMain().map(\.path).filter { $0 == other.path }, [])
        moving.release()
        idle(viewer)
        ChangedFolders.whileLookingUp = nil
        FileOperations.movesByCopying = false
        XCTAssertEqual(listing(other), ["img00.jpg", "img01.jpg"])
        for _ in 1...2 {
            viewer.perform(.undo)
            idle(viewer)
        }
        XCTAssertEqual(listing(other), [])
        list(viewer) { self.names(viewer).count == 3 }
        viewer.perform(.first)

        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        viewer.perform(.next)
        viewer.perform(.move(out.path))
        XCTAssertEqual(toastText(viewer), "Moving to out…")
        assertToast(viewer, "Moved to out · ⌘Z")
        XCTAssertTrue(listing(out).contains("img01.jpg"))
        viewer.perform(.undo)
        assertToast(viewer, "Undo: Move to out")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still copying img00.jpg to out")
        hold.release()
        assertToast(viewer, "Undo: Copy to out")
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg", "img02.jpg"])

        // So it is when a redo brings the photo there, or the undo of a move.
        list(viewer) { self.names(viewer).count == 3 }
        let again = holdCopy(of: "img00.jpg")
        viewer.perform(.redo)
        reach(again)
        viewer.perform(.last)
        viewer.perform(.move(out.path))
        XCTAssertEqual(toastText(viewer), "Moving to out…")
        assertToast(viewer, "Moved to out · ⌘Z")
        XCTAssertTrue(listing(out).contains("img02.jpg"))
        again.release()
        idle(viewer)
        viewer.perform(.first)
        viewer.perform(.move(other.path))
        XCTAssertEqual(toastText(viewer), "Moved to other · ⌘Z")
        let back = holdCopy(of: "img00.jpg", moves: true)
        viewer.perform(.undo)
        reach(back)
        FileOperations.movesByCopying = false
        openAndWait(viewer, [out.appendingPathComponent("img02.jpg")])
        viewer.perform(.move(folder.path))
        XCTAssertEqual(toastText(viewer), "Moving to \(folder.lastPathComponent)…")
        assertToast(viewer, "Moved to \(folder.lastPathComponent) · ⌘Z")
        back.release()
        idle(viewer)
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg", "img02.jpg"])
    }

    /// The same when a batch comes there again.
    func testAPhotoGoesToTheFolderOfABatchInTheBackground() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        for k in [0, 1] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[k]) }
        openAndWait(viewer, [urls[2]])
        readTags(viewer)
        viewer.perform(.copyPicks(out.path))
        idle(viewer)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(out), [])
        let hold = holdCopy(of: "img00.jpg")
        viewer.perform(.redo)
        reach(hold)
        viewer.perform(.move(out.path))
        XCTAssertEqual(toastText(viewer), "Moving to out…")
        XCTAssertTrue(spin(20) { self.listing(self.out).contains("img02.jpg") })
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(out), ["img00.jpg", "img01.jpg", "img02.jpg"])
    }

    // MARK: Commands of other apps (#134)

    /// They wait, or fail, as the keys do, with the same words: an undo waits for the photo on its way, what would take apart
    /// a photo that is being copied is an error, and so is the undo that gives up.
    func testCommandsWaitOrFailWithTheSameWords() throws {
        let viewer = try makeViewer(toml: "[slots]\nout = \"\(out.path)\"\nother = \"\(other.path)\"\n")
        let urls = try photos(3)
        openAndWait(viewer, [urls[1]])
        pick(viewer)
        viewer.perform(.first)
        func send(_ id: String) -> () -> CommandAnswer? {
            var answer: CommandAnswer?
            viewer.run(id) { answer = $0 }
            return { answer }
        }
        func assert(_ id: String, _ expected: CommandAnswer, line: UInt = #line) {
            let answer = send(id)
            XCTAssertTrue(spin(20) { answer() != nil }, "\(id): no answer", line: line)
            XCTAssertEqual(answer(), expected, id, line: line)
        }
        var hold = holdCopy(of: "img00.jpg")
        let copy = send("file.copy:out")
        reach(hold)
        XCTAssertNil(copy())
        for id in ["file.trash", "file.move:other", "file.rename:W"] {
            assert(id, .failed("Still copying img00.jpg to out: wait for it to finish"))
        }
        let undo = send("app.undo")
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Undo waits · still copying img00.jpg to out" })
        spin(0.2)
        XCTAssertNil(undo())
        hold.release()
        XCTAssertTrue(spin(20) { undo() != nil })
        XCTAssertEqual(undo(), .text("Undo: Copy to out"))
        XCTAssertEqual(copy(), .text("Copied to out · ⌘Z"))
        XCTAssertTrue(FileOperations.isPicked(urls[1]))

        viewer.commandPatience = 0.5
        hold = holdCopy(of: "img00.jpg")
        viewer.perform(.copy(out.path))
        reach(hold)
        assert("app.undo", .failed("Still copying img00.jpg to out · ⌘Z again undoes the change before it"))
        XCTAssertTrue(FileOperations.isPicked(urls[1]))
        hold.release()
        idle(viewer)
    }
}
