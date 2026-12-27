import XCTest
@testable import PeekabooCore

/// An undo and a redo keep a photo together with its RAW and its sidecars, as the change itself does (#215): under one name
/// stem that is free for all of them, never beside another shot's file, with the sidecars written since.
final class PairUndoTests: XCTestCase {
    private var root: URL!
    private var shoot: URL!
    private var keep: URL!
    private var trash: URL!
    private var ops: FileOperations!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-pair-undo-\(UUID().uuidString)").resolvingSymlinksInPath()
        try startOver()
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FileOperations.movesByCopying = false
        FileOperations.afterCopyingForMove = nil
        FolderScanner.pairsRawJPEG = true
        try? fm.removeItem(at: root)
    }

    private func startOver() throws {
        try? fm.removeItem(at: root)
        (shoot, keep, trash) = (root.appendingPathComponent("shoot", isDirectory: true),
                                root.appendingPathComponent("keep", isDirectory: true),
                                root.appendingPathComponent("trash", isDirectory: true))
        for folder in [shoot!, keep!, trash!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        FileOperations.trashFolder = trash
        ops = FileOperations()
        ops.trashesUndoneCopies = false
    }

    private func write(_ names: String..., of shot: String = "this shot", in folder: URL? = nil) throws {
        for name in names {
            try Data("\(name) of \(shot)".utf8).write(to: (folder ?? shoot).appendingPathComponent(name))
        }
    }

    private func bytes(_ name: String, in folder: URL) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    private func listing(_ folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// Each photo of `folder` with its companions, as the viewer lists them.
    private func photos(_ folder: URL) throws -> [String] {
        try FolderScanner.scan(folder).map { ([$0.name] + $0.companions).joined(separator: " + ") }.sorted()
    }

    private enum Kind: CaseIterable { case trash, move, copy }

    /// Trash, move or copy every photo of the shoot to `keep`, one by one or as one batch, and record it.
    private func change(_ kind: Kind, batch: Bool) throws {
        let files = try FolderScanner.scan(shoot), urls = files.map(\.url), companions = files.map(\.companionURLs)
        let keep = keep!
        guard batch else {
            for (url, companions) in zip(urls, companions) {
                let done = kind == .trash ? try FileOperations.trash(url, companions: companions)
                    : try FileOperations.transfer(url, companions: companions, toFolder: keep, copy: kind == .copy)
                XCTAssertEqual(done.failures, [])
                ops.record(done)
            }
            return
        }
        let done: FileOperations.Batch
        switch kind {
        case .trash: done = FileOperations.trashAll(urls, companions: companions)
        case .move: done = FileOperations.moveAll(urls, companions: companions, toFolder: { _ in keep })
        case .copy: done = FileOperations.copyAll(urls, companions: companions, toFolder: keep).batch
        }
        XCTAssertEqual(done.failures, [])
        ops.record(done)
    }

    /// The steps of the issue: the folder holds another shot's RAW (or sidecar) of the photo's name, and the redo of a move
    /// and of a copy, for one photo and for a batch, gives the pair the stem the first one did.
    func testARedoGivesThePhotoOneFreeStemAgain() throws {
        for (kind, batch, other) in [Kind.move, .copy].flatMap({ kind in
            [(kind, false, "CR3"), (kind, true, "CR3"), (kind, false, "xmp"), (kind, true, "xmp")]
        }) {
            try startOver()
            let why = "\(kind) with a .\(other)\(batch ? ", batch" : "")"
            try write("IMG_1.JPG", "IMG_1.\(other)")
            if batch { try write("IMG_2.JPG", "IMG_2.\(other)") }
            try write("IMG_1.\(other)", of: "another shot", in: keep)
            let there = listing(shoot)
            var want = ["IMG_1 2.JPG", "IMG_1 2.\(other)", "IMG_1.\(other)"]
            if batch { want += ["IMG_2.JPG", "IMG_2.\(other)"] }
            try change(kind, batch: batch)
            for round in 1...3 {
                XCTAssertEqual(listing(keep), want.sorted(), "\(why), \(round)")
                XCTAssertEqual(bytes("IMG_1.\(other)", in: keep), "IMG_1.\(other) of another shot", why)
                XCTAssertEqual(bytes("IMG_1 2.\(other)", in: keep), "IMG_1.\(other) of this shot", why)
                XCTAssertEqual(listing(shoot), kind == .copy ? there : [], why)
                XCTAssertNotNil(try ops.undo(), why)
                XCTAssertEqual(listing(shoot), there, why)
                XCTAssertEqual(listing(keep), ["IMG_1.\(other)"], why)
                XCTAssertNotNil(try ops.redo(), why)
            }
        }
    }

    /// Another shot's RAW came into the photo's folder since: the undo of a move and of the Trash puts the pair beside it
    /// under one free stem too, and says where.
    func testAnUndoGivesThePhotoOneFreeStemBack() throws {
        for (kind, batch) in [(Kind.move, false), (.move, true), (.trash, false), (.trash, true)] {
            try startOver()
            let why = "\(kind)\(batch ? ", batch" : "")"
            try write("IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp")
            if batch { try write("IMG_2.CR3", "IMG_2.JPG") }
            try change(kind, batch: batch)
            try write("IMG_1.CR3", of: "another shot")
            let undone = try XCTUnwrap(ops.undo())
            var want = ["IMG_1 2.JPG + IMG_1 2.CR3 + IMG_1 2.xmp", "IMG_1.CR3"]
            if batch { want.append("IMG_2.JPG + IMG_2.CR3") }
            XCTAssertEqual(try photos(shoot), want, why)
            XCTAssertEqual(bytes("IMG_1.CR3", in: shoot), "IMG_1.CR3 of another shot", why)
            XCTAssertEqual(bytes("IMG_1 2.CR3", in: shoot), "IMG_1.CR3 of this shot", why)
            XCTAssertEqual(listing(kind == .trash ? trash : keep), [], why)
            guard case .batch(let parts) = undone, batch else { continue }
            switch parts[0] {
            case .moved(let from, _), .trashed(let from, _): XCTAssertEqual(from.lastPathComponent, "IMG_1 2.JPG")
            default: XCTFail("\(parts[0])")
            }
        }
    }

    /// A sidecar that another app, or a rating, wrote since goes along with its photo, and so does one that was edited:
    /// back with the undo of a move, there with a redo.
    func testASidecarWrittenSinceGoesAlong() throws {
        for (kind, batch) in Kind.allCases.flatMap({ [($0, false), ($0, true)] }) {
            try startOver()
            let why = "\(kind)\(batch ? ", batch" : "")", there: URL = kind == .trash ? trash : keep
            try write("IMG_1.CR3")
            try change(kind, batch: batch)
            if kind == .move {
                try write("IMG_1.xmp", of: "the rating", in: keep)
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual(try photos(shoot), ["IMG_1.CR3 + IMG_1.xmp"], why)
                XCTAssertEqual(listing(keep), [], why)
            } else {
                XCTAssertNotNil(try ops.undo())
            }
            try write("IMG_1.xmp", of: "another app")
            XCTAssertNotNil(try ops.redo())
            XCTAssertEqual(listing(there), ["IMG_1.CR3", "IMG_1.xmp"], why)
            XCTAssertEqual(bytes("IMG_1.xmp", in: there), "IMG_1.xmp of another app", why)
            XCTAssertEqual(listing(shoot), kind == .copy ? ["IMG_1.CR3", "IMG_1.xmp"] : [], why)

            // It is one of the photo's files from then on. Edited where the move put it, it comes back as it is.
            if kind == .move { try write("IMG_1.xmp", of: "a later rating", in: keep) }
            XCTAssertNotNil(try ops.undo())
            XCTAssertEqual(listing(there), [], why)
            XCTAssertEqual(bytes("IMG_1.xmp", in: shoot), "IMG_1.xmp of \(kind == .move ? "a later rating" : "another app")", why)
        }
    }

    /// What was there when the photo came is not its own, nor is the sidecar of another photo that lies there: both stay.
    func testAnUndoLeavesTheSidecarsOfOthers() throws {
        try write("IMG_1.JPG")
        try write("IMG_1.xmp", of: "another shot", in: keep)
        try change(.move, batch: false)
        XCTAssertEqual(try photos(keep), ["IMG_1.JPG + IMG_1.xmp"], "as the folder lists it")
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(shoot), ["IMG_1.JPG"])
        XCTAssertEqual(listing(keep), ["IMG_1.xmp"])

        // A JPEG browsed apart from its RAW came beside the RAW of its name, which got a sidecar since.
        FolderScanner.pairsRawJPEG = false
        try startOver()
        try write("IMG_1.JPG")
        try write("IMG_1.CR3", in: keep)
        try change(.move, batch: false)
        try write("IMG_1.xmp", of: "the RAW", in: keep)
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(shoot), ["IMG_1.JPG"])
        XCTAssertEqual(listing(keep), ["IMG_1.CR3", "IMG_1.xmp"])
    }

    /// A photo opened on its own goes without its sidecar, and so does its redo; one written after the undo goes along.
    func testARedoLeavesTheSidecarThatStayed() throws {
        for kind in Kind.allCases {
            try startOver()
            let there: URL = kind == .trash ? trash : keep, original = shoot.appendingPathComponent("IMG_1.CR3")
            try write("IMG_1.CR3", "IMG_1.xmp")
            ops.record(kind == .trash ? try FileOperations.trash(original, companions: [])
                       : try FileOperations.transfer(original, companions: [], toFolder: keep, copy: kind == .copy))
            for round in 1...2 {
                XCTAssertEqual(listing(there), ["IMG_1.CR3"], "\(kind), \(round)")
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual(listing(shoot), ["IMG_1.CR3", "IMG_1.xmp"], "\(kind), \(round)")
                XCTAssertNotNil(try ops.redo())
            }
            XCTAssertNotNil(try ops.undo())
            try write("IMG_1.CR3.xmp", of: "another app")
            XCTAssertNotNil(try ops.redo())
            XCTAssertEqual(listing(there), ["IMG_1.CR3", "IMG_1.CR3.xmp"], "\(kind)")
        }
    }

    /// The change on top of the stack undone or redone, and what it told of the photo's companions.
    private func again(undo: Bool) throws -> [String] {
        guard let slow = undo ? ops.takeSlowUndo() : ops.takeSlowRedo() else {
            XCTAssertNotNil(try undo ? ops.undo() : ops.redo())
            return []
        }
        let done = FileOperations.perform(slow)
        try ops.finish(slow, with: done)
        return done.failures
    }

    /// On a volume that ignores letter case the sidecar `img_1.xmp` of another shot answers for `IMG_1.xmp`: it stays, whether
    /// the photo never had one or its own is gone since.
    func testTheSidecarOfAShotInAnotherLetterCaseStays() throws {
        try XCTSkipIf(pathconf(root.path, _PC_CASE_SENSITIVE) == 1, "needs a volume that ignores letter case")
        for (kind, undo, had, batch) in [(Kind.move, true), (.move, false), (.copy, false), (.trash, false)].flatMap({ kind, undo in
            [(kind, undo, false, false), (kind, undo, false, true), (kind, undo, true, false), (kind, undo, true, true)]
        }) {
            try startOver()
            let why = "\(undo ? "undo" : "redo") of a \(kind)\(batch ? ", batch" : "")\(had ? ", its own gone" : "")"
            let there: URL = kind == .trash ? trash : keep, before = undo ? keep! : shoot!
            try write("IMG_1.CR3")
            if had { try write("IMG_1.xmp") }
            try change(kind, batch: batch)
            if !undo { XCTAssertNotNil(try ops.undo(), why) }
            if had { try fm.removeItem(at: before.appendingPathComponent("IMG_1.xmp")) }
            try write("img_1.jpg", "img_1.xmp", of: "another shot", in: before)
            XCTAssertEqual(try again(undo: undo), had ? ["IMG_1.xmp is no longer \(undo ? "in keep" : "there")"] : [], why)
            XCTAssertEqual(listing(before), (kind == .copy ? ["IMG_1.CR3"] : []) + ["img_1.jpg", "img_1.xmp"], why)
            XCTAssertEqual(bytes("img_1.xmp", in: before), "img_1.xmp of another shot", why)
            XCTAssertEqual(listing(undo ? shoot : there), ["IMG_1.CR3"], why)
        }
    }

    /// A sidecar goes along with its photo though another app wrote to it, but the changes before that one know it as it was:
    /// the undo of the copy that made it leaves it, and says so, however often the move was undone and redone since.
    func testAnEditedSidecarIsNoLongerTheCopyThatWasMade() throws {
        for (n, redone, rounds) in (0..<4).flatMap({ n in [(n, false, 0), (n, false, 1), (n, false, 2), (n, true, 0), (n, true, 1)] }) {
            try startOver()
            let copying = n & 1 != 0, atomic = n & 2 != 0
            let why = "\(atomic ? "saved anew" : "written to")\(redone ? " before the redo" : "")\(copying ? ", by copying" : ""), \(rounds)"
            let last = root.appendingPathComponent("last", isDirectory: true)
            try write("IMG_1.CR3", "IMG_1.xmp")
            try change(.copy, batch: false)
            FileOperations.movesByCopying = copying
            defer { FileOperations.movesByCopying = false }
            let copies = ["IMG_1.CR3", "IMG_1.xmp"].map { keep.appendingPathComponent($0) }
            ops.record(try FileOperations.transfer(copies[0], companions: [copies[1]], toFolder: last, copy: false))
            if redone { XCTAssertEqual(try again(undo: true), [], why) }
            let sidecar = (redone ? keep : last).appendingPathComponent("IMG_1.xmp")
            try Data("hours of work".utf8).write(to: sidecar, options: atomic ? .atomic : [])
            if redone { XCTAssertEqual(try again(undo: false), [], why) }
            for _ in 0..<rounds {
                XCTAssertEqual(try again(undo: true), [], why)
                XCTAssertEqual(try again(undo: false), [], why)
            }
            XCTAssertEqual(try again(undo: true), [], why)
            XCTAssertEqual(listing(keep), ["IMG_1.CR3", "IMG_1.xmp"], why)
            XCTAssertEqual(try again(undo: true), ["IMG_1.xmp was replaced or edited since it was copied: left as it is"], why)
            XCTAssertEqual(listing(keep), ["IMG_1.xmp"], why)
            XCTAssertEqual(bytes("IMG_1.xmp", in: keep), "hours of work", why)
            XCTAssertEqual(listing(shoot), ["IMG_1.CR3", "IMG_1.xmp"], why)
        }
    }

    /// A photo that cannot come back now tells why it cannot, and nothing of its files, which stay with it. The undo that is made
    /// tells which one is gone.
    func testAPhotoThatStaysTellsOneReason() throws {
        try write("IMG_1.CR3", "IMG_1.JPG")
        try change(.move, batch: true)
        try fm.removeItem(at: keep.appendingPathComponent("IMG_1.CR3"))
        XCTAssertEqual(chmod(shoot.path, 0o555), 0)
        XCTAssertEqual(try again(undo: true), ["Cannot restore IMG_1.JPG: Permission denied"])
        XCTAssertEqual(chmod(shoot.path, 0o755), 0)
        XCTAssertEqual(try again(undo: true), ["IMG_1.CR3 is no longer in keep"])
        XCTAssertEqual(listing(shoot), ["IMG_1.JPG"])
    }

    /// The copy that a redo makes anew is another file when the first one is still there, moved on: a later change of that takes
    /// the whole pair again, not without its RAW.
    func testACopyMadeAnewIsNotTheOneThatWasMovedOn() throws {
        let last = root.appendingPathComponent("last", isDirectory: true)
        try write("IMG_1.CR3", "IMG_1.JPG")
        try change(.copy, batch: false)
        let pair = ["IMG_1.JPG", "IMG_1.CR3"]
        let copies = pair.map { keep.appendingPathComponent($0) }, moved = pair.map { last.appendingPathComponent($0) }
        ops.record(try FileOperations.transfer(copies[0], companions: [copies[1]], toFolder: last, copy: false))
        try write("IMG_1.JPG", of: "an editor", in: last)
        ops.record(try FileOperations.trash(moved[0], companions: [moved[1]]))
        XCTAssertEqual(try again(undo: true), [])
        XCTAssertThrowsError(try again(undo: true), "the move of a photo that was edited since")
        XCTAssertEqual(try again(undo: true), [], "the copy, which is not there any more")
        XCTAssertEqual(listing(keep), [])
        XCTAssertEqual(try again(undo: false), [])
        XCTAssertEqual(listing(keep), ["IMG_1.CR3", "IMG_1.JPG"])
        XCTAssertEqual(try again(undo: false), [])
        XCTAssertEqual(listing(last), [])
        XCTAssertEqual(listing(trash), ["IMG_1.CR3", "IMG_1.JPG"])
    }

    /// A RAW saved anew while it was moved to another volume was copied, and stays: undone, its copy goes and the photo comes
    /// back to it.
    func testAMoveThatCopiedTheRAWIsUndoneFileByFile() throws {
        FileOperations.movesByCopying = true
        try write("IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp")
        FileOperations.afterCopyingForMove = { source in
            guard source.pathExtension == "CR3" else { return }
            try? Data("saved again".utf8).write(to: source, options: .atomic)
        }
        try change(.move, batch: false)
        FileOperations.afterCopyingForMove = nil
        XCTAssertEqual(listing(keep), ["IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp"])
        XCTAssertEqual(listing(shoot), ["IMG_1.CR3"])
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(keep), [])
        XCTAssertEqual(listing(shoot), ["IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp"])
        XCTAssertEqual(bytes("IMG_1.CR3", in: shoot), "saved again")
    }
}
