import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Right after a photo is opened its folder is still being listed (#217), and nobody knows its RAW and sidecars yet: what
/// would leave them behind waits, what is about the photo's own file goes ahead, and whatever the app did meanwhile, the
/// set is right after the listing. Photos opened as files stand for themselves (#91). The Trash is a folder of the test's.
final class PendingListingTests: ViewerTestCase {
    private static let waits = "Still reading the folder: try again in a moment"
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    private var other: URL { root.appendingPathComponent("other", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
        writeSequence(1, in: other, prefix: "o", width: 300, height: 200)
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        FileOperations.movesByCopying = false
        FileOperations.afterCopyingForMove = nil
        FileOperations.afterTrashing = nil
        FileOperations.beforeRenaming = nil
        super.tearDown()
        FolderScanner.pairsRawJPEG = true
    }

    /// The listing of a folder about to be opened, held once it is read: what happens until `land` is not in it.
    private final class HeldListing: @unchecked Sendable {
        private let read = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)

        init(_ viewer: ViewerWindowController) {
            viewer.volumeIdentifier = .init { [self] _ in  // asked for once the folder is read
                read.signal()
                _ = go.wait(timeout: .now() + 30)
                return nil
            }
        }

        var isRead: Bool { read.wait(timeout: .now()) == .success }
        func land() { go.signal() }
    }

    /// A viewer whose folder listings can be held: only one that remembers positions asks for the volume.
    private func makeHoldingViewer(toml: String? = nil) throws -> ViewerWindowController {
        try makeViewer(toml: toml, resumeStore: ResumeMemory().store())
    }

    /// Open `url` and hold its folder's listing, read as it is now.
    private func openHeld(_ viewer: ViewerWindowController, _ url: URL, line: UInt = #line) -> HeldListing {
        let held = HeldListing(viewer)
        viewer.open([url])
        XCTAssertTrue(spin(20) { held.isRead }, "the folder was not listed", line: line)
        viewer.volumeIdentifier = .init { _ in nil }
        XCTAssertTrue(viewer.isListingPendingForTests, line: line)
        return held
    }

    /// Let the open's listing show, and run `act` in that turn: a listing after it is not there yet.
    private func land(_ held: HeldListing, _ viewer: ViewerWindowController, line: UInt = #line, _ act: @escaping () -> Void) {
        held.land()
        asSoonAs({ !viewer.isListingPendingForTests }, line: line, act)
    }

    /// Moves copy, then delete, as across volumes, and wait once `name` is copied, until `go`.
    private final class HeldMove: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        private var was = false

        init(of name: String) {
            FileOperations.movesByCopying = true
            FileOperations.afterCopyingForMove = { [self] source in
                guard source.lastPathComponent == name else { return }
                reached.signal()
                _ = gate.wait(timeout: .now() + 30)
            }
        }

        /// From then on; asked on the main thread.
        var isThere: Bool {
            was = was || reached.wait(timeout: .now()) == .success
            return was
        }
        func go() {
            gate.signal()
            FileOperations.movesByCopying = false
            FileOperations.afterCopyingForMove = nil
        }
    }

    /// A batch that trashes the rejects waits once `name` is in the Trash, until `go`.
    private final class HeldTrash: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        private var was = false

        init(of name: String) {
            FileOperations.afterTrashing = { [self] url in
                guard url.lastPathComponent == name else { return }
                reached.signal()
                _ = gate.wait(timeout: .now() + 30)
            }
        }

        /// From then on; asked on the main thread.
        var isThere: Bool {
            was = was || reached.wait(timeout: .now()) == .success
            return was
        }
        func go() {
            gate.signal()
            FileOperations.afterTrashing = nil
        }
    }

    /// Open `top` with its subfolders, as at launch: its first images are listed in this turn, the others show in later ones.
    private func openTree(_ viewer: ViewerWindowController, _ top: URL, line: UInt = #line) {
        viewer.presentsSynchronously = true
        viewer.open([top])
        viewer.presentsSynchronously = false
        XCTAssertFalse(viewer.isListingPendingForTests, line: line)
        XCTAssertTrue(viewer.isListingTree, line: line)
    }

    private func reject(_ jpegs: [URL]) throws {
        try requireTags(jpegs[0])
        for url in jpegs { try FileOperations.write(FileOperations.flag("reject", in: FileOperations.Tags()), to: url) }
    }

    /// Until the folder's marks are known: what acts on the rejects is refused before that.
    private func waitForTheTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false }, "the tags were not read",
                      line: line)
    }

    /// Empty folders again, but `other`.
    private func startOver(_ more: URL...) throws {
        for directory in [folder!, trash] + more { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// The Trash holds `files`, and nothing runs any more.
    private func trashed(_ viewer: ViewerWindowController, _ files: [String], _ what: String = "", line: UInt = #line) {
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, what, line: line)
        XCTAssertEqual(listing(trash), files, what, line: line)
    }

    /// `stem.JPG` with `stem.CR3`, a stand-in, and `stem.xmp`. Returns the JPEG.
    @discardableResult
    private func writePair(_ stem: String, in directory: URL? = nil) throws -> URL {
        let directory = directory ?? folder!
        try Data("RAW".utf8).write(to: directory.appendingPathComponent(stem + ".CR3"))
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8).write(to: directory.appendingPathComponent(stem + ".xmp"))
        return writeImage(directory.appendingPathComponent(stem + ".JPG"), width: 600, height: 400, gray: 0.4)
    }

    private func listing(_ directory: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (directory ?? folder).path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// The photos of the set, each with its companions: `A.JPG + A.CR3 + A.xmp`.
    private func pairs(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { ([$0.name] + $0.companions).joined(separator: " + ") }
    }

    /// The set becomes `expected`, and stays so.
    private func settles(_ viewer: ViewerWindowController, _ expected: [String], line: UInt = #line) {
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && !viewer.isRunningFileOperation }, line: line)
        spin(10) { self.pairs(viewer) == expected }
        XCTAssertEqual(pairs(viewer), expected, line: line)
        spin(0.4)  // the folder's events
        XCTAssertEqual(pairs(viewer), expected, "it did not stay so", line: line)
    }

    private func requireTags(_ url: URL) throws {
        try FileOperations.write(FileOperations.Tags(names: ["probe"]), to: url)
        guard !FileOperations.tags(of: url).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        try FileOperations.write(FileOperations.Tags(), to: url)
    }

    // MARK: What waits for the listing

    /// The Trash, a delete, a move, a copy and a rename of the photo opened, by its JPEG or by its RAW, say what to wait
    /// for and do nothing, neither ask. Once the folder is listed each takes the RAW and the sidecar along.
    func testWhatTakesTheRAWAlongWaitsForTheListing() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let all = ["A.CR3", "A.JPG", "A.xmp"]
        let steps: [(Action, disk: () -> [String], after: [String])] = [
            (.trash, { self.listing(self.trash) }, all),
            (.delete, { self.listing(self.trash) }, ["A.CR3", "A.xmp"]),
            (.move(keep.path), { self.listing(keep) }, all),
            (.copy(keep.path), { self.listing(keep) }, all),
            (.rename("W"), { self.listing().filter { $0.hasPrefix("W") } }, ["W.CR3", "W.JPG", "W.xmp"]),
        ]
        let viewer = try makeHoldingViewer()
        viewer.answerRename = { _ in XCTFail("asked before the folder is listed"); return nil }
        for (action, disk, after) in steps {
            for opened in ["A.JPG", "A.CR3"] {
                for directory in [folder!, keep, trash] { try? FileManager.default.removeItem(at: directory) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try writePair("A")
                try writePair("B")
                let before = listing()
                let held = openHeld(viewer, folder.appendingPathComponent(opened))
                viewer.confirm = { _, _, _ in XCTFail("asked before the folder is listed"); return true }
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer), Self.waits, "\(action.id) of \(opened)")
                XCTAssertEqual(viewer.pipeline.files.map(\.name), [opened], action.id)
                XCTAssertFalse(viewer.isRunningFileOperation, action.id)
                XCTAssertEqual(listing(), before, action.id)
                held.land()
                settles(viewer, ["A.JPG + A.CR3 + A.xmp", "B.JPG + B.CR3 + B.xmp"])
                viewer.confirm = { _, _, _ in true }
                viewer.perform(action)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && disk() == after }, "\(action.id) of \(opened): \(disk())")
                openAndWait(viewer, [other], file: "o00.jpg")
            }
        }
    }

    /// The photo on screen is the last folder's while the one just opened is listed: nothing happens to it either.
    func testThePhotoOfTheFolderBeforeIsLeftAloneWhileAnotherIsListed() throws {
        let viewer = try makeHoldingViewer()
        openAndWait(viewer, [try writePair("A")])
        let held = openHeld(viewer, other)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), Self.waits)
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp"])
        held.land()
        settles(viewer, ["o00.jpg"])

        // As it is when several folders open at once, also a photo whose own folder was not listed.
        let folders = [other, root.appendingPathComponent("more", isDirectory: true)]
        writeSequence(1, in: folders[1], prefix: "p", width: 300, height: 200)
        viewer.open([folder.appendingPathComponent("A.JPG")])
        viewer.open(folders)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), Self.waits)
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp"])
        settles(viewer, ["o00.jpg", "p00.jpg"])
    }

    /// Finder opens a photo that a folder of the set has only just got: its folder is listed again first.
    func testAPhotoTheSetHasNotListedWaitsForItsFolder() throws {
        let viewer = try makeViewer()
        try writePair("A")
        openAndWait(viewer, [folder, other], file: "A.JPG")
        let new = try writePair("B")
        for action in [Action.trash, .move(root.appendingPathComponent("keep").path), .rename("W")] {
            viewer.open([other.appendingPathComponent("o00.jpg")])
            try FileManager.default.removeItem(at: new)
            XCTAssertTrue(spin(20) { self.pairs(viewer) == ["A.JPG + A.CR3 + A.xmp", "B.CR3 + B.xmp", "o00.jpg"] })
            writeImage(new, width: 600, height: 400, gray: 0.4)
            viewer.open([new])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG")
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still reading the folders: try again in a moment", action.id)
            settles(viewer, ["A.JPG + A.CR3 + A.xmp", "B.JPG + B.CR3 + B.xmp", "o00.jpg"])
        }
        viewer.perform(.trash)
        settles(viewer, ["A.JPG + A.CR3 + A.xmp", "o00.jpg"])
        XCTAssertEqual(listing(trash), ["B.CR3", "B.JPG", "B.xmp"])
    }

    /// The RAW of a pair opened from Finder in a set or a tree that lists the pair: the pair shows, set to its RAW's decode, as
    /// it does in one folder, and goes whole.
    func testTheRAWOfAListedPairOpenedInTheSetIsThePair() throws {
        for (name, tree) in [("set", false), ("tree", true)] {
            try startOver()
            for stem in ["A", "B"] { try writePair(stem) }
            let sub = folder.appendingPathComponent("sub", isDirectory: true)
            writeSequence(1, in: sub, prefix: "s", width: 300, height: 200)
            let viewer = try makeViewer(toml: "[general]\nrecursive = \(tree)\n")
            let b = "B.JPG + B.CR3 + B.xmp", others = ["A.JPG + A.CR3 + A.xmp", tree ? "s00.jpg" : "o00.jpg"]
            viewer.open(tree ? [folder] : [folder, other])
            settles(viewer, [others[0], b, others[1]])
            viewer.open([folder.appendingPathComponent("B.CR3")])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.CR3", name)
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Still reading the folders: try again in a moment", name)
            XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests })
            settles(viewer, [others[0], b, others[1]])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG", name)
            XCTAssertEqual(viewer.menuState(for: .raw), .on, name)
            viewer.perform(.trash)
            trashed(viewer, ["B.CR3", "B.JPG", "B.xmp"], name)
            settles(viewer, others)
            viewer.window?.close()
        }
    }

    /// The same in one folder, when the RAW is opened just before the undo of its rename: by the name the undo gives back to it,
    /// which the folder's listing does not have, and by the one it has until then.
    func testTheRAWOfAPairWhoseRenameIsUndoneMeanwhileIsThePair() throws {
        let viewer = try makeHoldingViewer()
        viewer.answerRename = { _ in "E" }
        for opened in ["D.CR3", "E.CR3"] {
            try startOver()
            try writePair("D")
            openAndWait(viewer, [folder.appendingPathComponent("D.JPG")])
            viewer.perform(.rename(nil))
            settles(viewer, ["E.JPG + E.CR3 + E.xmp"])
            openAndWait(viewer, [other], file: "o00.jpg")
            let held = openHeld(viewer, folder.appendingPathComponent(opened))
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing() == ["D.CR3", "D.JPG", "D.xmp"] }, "\(listing())")
            held.land()
            settles(viewer, ["D.JPG + D.CR3 + D.xmp"])
            XCTAssertEqual(viewer.menuState(for: .raw), .on, opened)
            viewer.perform(.trash)
            trashed(viewer, ["D.CR3", "D.JPG", "D.xmp"], opened)
        }
    }

    /// Finder opens a photo that a folder of the set has only just got, while a photo of the set moves: the set's folders are
    /// listed once it has gone, and the photo waits for that.
    func testAPhotoTheSetHasNotListedWaitsWhileAMoveHoldsTheListing() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let viewer = try makeViewer()
        try writePair("A")
        openAndWait(viewer, [folder, other], file: "A.JPG")
        let move = HeldMove(of: "A.CR3")
        viewer.perform(.move(keep.path))
        XCTAssertTrue(spin(20) { move.isThere })
        XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests })
        viewer.open([try writePair("B")])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG")
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish")
        XCTAssertEqual(listing().filter { $0.hasPrefix("B") }, ["B.CR3", "B.JPG", "B.xmp"])
        move.go()
        settles(viewer, ["B.JPG + B.CR3 + B.xmp", "o00.jpg"])
        viewer.perform(.trash)
        trashed(viewer, ["B.CR3", "B.JPG", "B.xmp"])
    }

    /// The same while a batch trashes photos of a folder that is not in the set: neither the listing nor the photo waits for it.
    func testAPhotoTheSetHasNotListedDoesNotWaitForABatchElsewhere() throws {
        let third = root.appendingPathComponent("third", isDirectory: true), copies = root.appendingPathComponent("copies", isDirectory: true)
        try FileManager.default.createDirectory(at: third, withIntermediateDirectories: true)
        let jpegs = try ["T", "U"].map { try writePair($0, in: third) }
        try reject([jpegs[0]])
        try writePair("A")
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        openAndWait(viewer, [jpegs[1]])
        waitForTheTags(viewer)
        let batch = HeldTrash(of: "T.JPG")
        viewer.perform(.trashRejects)
        XCTAssertTrue(spin(20) { batch.isThere })
        openAndWait(viewer, [folder, other], file: "A.JPG")
        viewer.open([try writePair("B")])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG")
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still reading the folders: try again in a moment")
        let all = ["A.JPG + A.CR3 + A.xmp", "B.JPG + B.CR3 + B.xmp", "o00.jpg"]
        XCTAssertTrue(spin(10) { self.pairs(viewer) == all }, "\(pairs(viewer))")
        XCTAssertTrue(viewer.isRunningFileOperation)
        viewer.perform(.copy(copies.path))
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied to copies with B.CR3 and B.xmp"), true, toastText(viewer) ?? "")
        // Its end, as the set is listed once more, leaves nothing due.
        batch.go()
        for _ in 0..<2_000 where listing(trash).count < 3 { usleep(5_000) }
        usleep(100_000)
        viewer.open([folder, other])
        settles(viewer, all)
        XCTAssertTrue(spin(5) { !viewer.isListingAgainForTests })
        XCTAssertEqual(listing(copies), ["B.CR3", "B.JPG", "B.xmp"])
    }

    /// The same for several photos opened one after another, each of which the set lists only once a batch there has ended.
    func testEveryPhotoOpenedBeforeTheSetListsItWaits() throws {
        let jpegs = try ["A", "B"].map { try writePair($0) }
        try reject([jpegs[0]])
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        openAndWait(viewer, [folder, other], file: "A.JPG")
        waitForTheTags(viewer)
        let batch = HeldTrash(of: "A.JPG")
        viewer.perform(.trashRejects)
        XCTAssertTrue(spin(20) { batch.isThere })
        let new = try ["X", "Y"].map { try writePair($0) }
        for photo in new + new {
            viewer.open([photo])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, photo.lastPathComponent)
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Still moving the rejects to the Trash: wait for it to finish", photo.lastPathComponent)
        }
        XCTAssertEqual(listing(trash), ["A.JPG"])
        // A photo opened as a file, or of a folder that lists it, does not wait.
        viewer.open([other.appendingPathComponent("o00.jpg")])
        viewer.perform(.copy(root.appendingPathComponent("copies").path))
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied to copies"), true, toastText(viewer) ?? "")
        batch.go()
        settles(viewer, ["B", "X", "Y"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + ["o00.jpg"])
        viewer.open([new[0]])
        viewer.perform(.trash)
        trashed(viewer, ["A", "X"].flatMap { ["\($0).CR3", "\($0).JPG", "\($0).xmp"] })
    }

    /// A photo opened by its name in another letter case, as a shell allows, is the photo its folder lists: there once, by the
    /// name it has, with its RAW and its sidecar. So is the pair whose RAW is opened that way.
    func testAPhotoOpenedInAnotherLetterCaseIsTheOneListed() throws {
        guard pathconf(folder.path, _PC_CASE_SENSITIVE) != 1 else { throw XCTSkip("this volume tells letter case") }
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        let a = "A.JPG + A.CR3 + A.xmp", b = "Bé.JPG + Bé.CR3 + Bé.xmp"
        for (what, more) in [("folder", []), ("set", ["o00.jpg"]), ("tree", ["s00.jpg"])] {
            for name in ["bé.jpg", "BÉ.cr3"] {
                try startOver()
                for stem in ["A", "Bé"] { try writePair(stem) }
                if what == "tree" { writeSequence(1, in: sub, prefix: "s", width: 300, height: 200) }
                let viewer = try makeViewer(toml: "[general]\nrecursive = \(what == "tree")\n")
                if what != "folder" {
                    viewer.open(what == "tree" ? [folder] : [folder, other])
                    settles(viewer, [a, b] + more)
                }
                viewer.open([folder.appendingPathComponent(name)])
                XCTAssertEqual(viewer.pipeline.currentFile?.name, name, what)
                viewer.perform(.trash)
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Still reading the folder"), true, "\(name) in a \(what)")
                settles(viewer, [a, b] + more)
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "Bé.JPG", "\(name) in a \(what)")
                XCTAssertEqual(viewer.menuState(for: .raw), name.hasSuffix("cr3") ? .on : .off, "\(name) in a \(what)")
                viewer.perform(.trash)
                trashed(viewer, ["Bé.CR3", "Bé.JPG", "Bé.xmp"], "\(name) in a \(what)")
                settles(viewer, [a] + more)
                viewer.window?.close()
            }
        }
    }

    /// The listing that gives it that name leaves its pixels and its zoom as they are, however late it comes, and decodes nothing
    /// again. The RAW of a pair is another file than the JPEG that takes its place: that one is decoded.
    func testAPhotoOpenedInAnotherLetterCaseKeepsItsPixels() throws {
        guard pathconf(folder.path, _PC_CASE_SENSITIVE) != 1 else { throw XCTSkip("this volume tells letter case") }
        for stem in ["A", "B"] { try writePair(stem) }
        writeImage(folder.appendingPathComponent("B.CR3"), width: 900, height: 600, gray: 0.8)
        for name in ["b.jpg", "b.cr3"] {
            let viewer = try makeHoldingViewer(toml: "[view]\nresume = false\n")
            let held = openHeld(viewer, folder.appendingPathComponent(name))
            XCTAssertTrue(spin(20) { viewer.shownTierForTests == .screen }, name)
            viewer.perform(.zoomSet(3))
            var scale = 0.0
            XCTAssertTrue(spin(10) {  // until the zoom has settled
                defer { scale = self.renderer(viewer).effectiveScale }
                self.spin(0.2)
                return scale == self.renderer(viewer).effectiveScale
            }, name)
            let same = name == "b.jpg"
            land(held, viewer) { [self] in
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG", name)
                XCTAssertEqual(viewer.displayedFile?.name, same ? "B.JPG" : "b.cr3", name)
                XCTAssertEqual(viewer.pipeline.currentFile.map(viewer.pipeline.cachedTiers)?.contains(.screen), same, name)
                if same { XCTAssertEqual(renderer(viewer).effectiveScale, scale, accuracy: 1e-6) }
            }
            XCTAssertTrue(spin(20) { viewer.displayedFile?.name == "B.JPG" && viewer.shownTierForTests != nil }, name)
            if same {
                XCTAssertFalse(spin(0.5) { viewer.shownTierForTests.map { $0 < .screen } ?? true })
                XCTAssertEqual(renderer(viewer).effectiveScale, scale, accuracy: 1e-6)
            }
            XCTAssertEqual(pairs(viewer), ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" }, name)
            viewer.window?.close()
        }
    }

    /// One that cannot be decoded says so under its own name, also when the user comes back to it: nothing decodes it again.
    func testAPhotoOpenedInAnotherLetterCaseKeepsItsError() throws {
        guard pathconf(folder.path, _PC_CASE_SENSITIVE) != 1 else { throw XCTSkip("this volume tells letter case") }
        for stem in ["A", "C"] { try writePair(stem) }
        let damaged = folder.appendingPathComponent("B.JPG")
        try Data("not a photo".utf8).write(to: damaged)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: damaged.path)
        for what in ["folder", "set"] {
            let viewer = try makeHoldingViewer()
            if what == "set" { openAndWait(viewer, [folder, other], file: "A.JPG") }
            let typed = folder.appendingPathComponent("b.jpg")
            let held = what == "folder" ? openHeld(viewer, typed) : nil
            if held == nil { viewer.open([typed]) }
            XCTAssertTrue(spin(20) { self.hudMessage(viewer)?.hasPrefix("Cannot open") == true }, what)
            held?.land()
            func saysSo(_ when: String) {
                XCTAssertTrue(spin(10) { self.hudMessage(viewer)?.hasPrefix("Cannot open “B.JPG”\n") == true },
                              "\(what) \(when): \(hudMessage(viewer) ?? "no message")")
                XCTAssertEqual(viewer.displayedFile?.name, "B.JPG", "\(what) \(when)")
                XCTAssertFalse(isLoading(viewer), "\(what) \(when)")
            }
            saysSo("once listed")
            viewer.perform(.next)
            XCTAssertTrue(spin(20) { viewer.displayedFile?.name == "C.JPG" && viewer.shownTierForTests.map { $0 >= .screen } == true }, what)
            viewer.perform(.previous)
            saysSo("after a step away and back")
            viewer.window?.close()
        }
    }

    /// Marks set by the name it was opened by are its own once it is listed, and count once, although its tags are still being read
    /// by that name then, and although the user has moved on from it, as with auto-advance. Their undo reaches it, and so does the
    /// rating that lands in its sidecar after that.
    func testAPhotoOpenedInAnotherLetterCaseHasItsMarksOnce() throws {
        guard pathconf(folder.path, _PC_CASE_SENSITIVE) != 1 else { throw XCTSkip("this volume tells letter case") }
        for (what, single, movesOn) in [("folder", false, false), ("set", false, false), ("set", false, true),
                                        ("folder", true, false), ("set", true, false)] {
            let name = single ? "B.CR3" : "B.JPG", case_ = "\(name) in a \(what)\(movesOn ? ", left" : "")"
            try startOver()
            for stem in ["A", "B"] { try writePair(stem) }
            if single {  // a sidecar that can be written to
                try FileManager.default.removeItem(at: folder.appendingPathComponent("B.xmp"))
                try XMPSidecar.write(XMPSidecar.Edit(label: "Red"), for: folder.appendingPathComponent(name))
            }
            try requireTags(folder.appendingPathComponent(name))
            // (A RAW of a pair waits for the listing: here it is a photo of its own.)
            let viewer = try makeHoldingViewer(toml: single ? "[general]\npair_raw_jpeg = false\n[rating]\nxmp = true\n" : nil)
            if what == "set" {
                viewer.open([folder, other])
                settles(viewer, (single ? ["A.CR3 + A.xmp", "A.JPG", "B.CR3 + B.xmp", "B.JPG"]
                                 : ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" }) + ["o00.jpg"])
            }
            let typed = folder.appendingPathComponent(name.lowercased())
            if what == "folder" { openHeld(viewer, typed).land() } else { viewer.open([typed]) }
            usleep(200_000)  // the listing waits for this turn to end; what is read from now on lands after it
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name.lowercased(), case_)
            viewer.perform(.flag("pick"))
            viewer.perform(.rate(4))
            if movesOn { viewer.perform(.previous) }
            func marks(_ expected: Int, _ when: String) {
                XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && !viewer.isRunningFileOperation }, case_)
                func picks() -> PickSet { property(viewer, "picks")! }
                func hasStars() -> Bool? {
                    let line: [URL: String] = property(viewer, "tagSummaries")!
                    return viewer.pipeline.files.first { $0.name == name }.flatMap { line[$0.url] }?.contains("★★★★")
                }
                // The marks are read from the file by the name it is listed by, in the background; and stay so.
                spin(20) { picks().ratedCount(atLeast: 1) == expected && hasStars() == (expected == 1) }
                spin(0.5)
                XCTAssertEqual(viewer.pipeline.currentFile?.name, movesOn ? "A.JPG" : name, "\(case_) \(when)")
                XCTAssertEqual(picks().urls.map(\.lastPathComponent), expected == 0 ? [] : [name], "\(case_) \(when)")
                XCTAssertEqual(picks().ratedCount(atLeast: 1), expected, "\(case_) \(when)")
                XCTAssertEqual(hasStars(), expected == 1, "\(case_) \(when)")
            }
            marks(1, "once listed")
            viewer.perform(.undo)
            viewer.perform(.undo)
            marks(0, "after the undo")
            viewer.window?.close()
        }
    }

    /// The photo of the set before is still on screen while a folder just opened is listed, and the lines of its neighbours
    /// read their tags only then: a pick among them is not one of that folder's. A photo opened shows its own at once.
    func testAPickOfTheSetBeforeIsNotCounted() throws {
        let before = writeSequence(6, in: other, prefix: "o", width: 300, height: 200)
        try requireTags(before[5])
        try writePair("A")
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: before[5])
        for urls in [[folder!], [folder!, trash]] {
            let what = urls.count == 1 ? "folder" : "set"
            let viewer = try makeHoldingViewer()
            func picks() -> [String] { (property(viewer, "picks") as PickSet?)?.urls.map(\.lastPathComponent) ?? ["?"] }
            openAndWait(viewer, [other], file: "o00.jpg")
            XCTAssertTrue(spin(20) { picks() == ["o05.jpg"] }, what)
            let held = HeldListing(viewer)
            viewer.perform(.jump(4))  // the pick is a neighbour now, whose tags no line has read
            viewer.open(urls)
            if what == "folder" {  // (the listing of a set cannot be held)
                XCTAssertTrue(spin(20) { held.isRead }, what)
                spin(0.5)
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "o04.jpg", what)
                XCTAssertNotNil((property(viewer, "tagSummaries") as [URL: String]?)?[before[5]], "\(what): not read")
                XCTAssertEqual(picks(), [], "\(what), while it is listed")
            }
            held.land()
            XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "A.JPG" && !viewer.isListingPendingForTests }, what)
            spin(0.5)
            XCTAssertEqual(picks(), [], what)
            viewer.window?.close()
        }
        let viewer = try makeHoldingViewer()
        let held = openHeld(viewer, before[5])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?)?.count == 1 }, "the pick opened shows as one")
        held.land()
    }

    // MARK: A listing that is out of date as it shows

    /// Several folders opened together show the first one's photos while the others are listed: those wait when a batch, or its
    /// undo, has a photo there halfway, as they do once all is listed. When nothing runs there, culling begins at once.
    func testThePhotosOfTheFirstFolderOfASetWaitForTheBatchThere() throws {
        let copies = root.appendingPathComponent("copies", isDirectory: true)
        for (batch, undoing) in [(true, false), (true, true), (false, false)] {
            let what = "a batch \(batch), undoing \(undoing)"
            try startOver(copies)
            let jpegs = try ["A", "B", "C"].map { try writePair($0) }
            try reject([jpegs[0]])
            let viewer = try makeViewer()
            viewer.confirm = { _, _, _ in true }
            openAndWait(viewer, [jpegs[2]])
            waitForTheTags(viewer)
            var trash: HeldTrash?, back: HeldMove?
            if undoing {
                viewer.perform(.trashRejects)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, what)
                back = HeldMove(of: "A.CR3")
                viewer.perform(.undo)
            } else if batch {
                trash = HeldTrash(of: "A.JPG")
                viewer.perform(.trashRejects)
            }
            XCTAssertTrue(spin(20) { !batch || trash?.isThere ?? back?.isThere == true }, what)
            openAndWait(viewer, [other], file: "o00.jpg")
            let before = listing(), halfway = batch ? undoing ? "A.JPG" : "A.CR3" : "A.JPG"
            // An empty folder before it is an item of the set too.
            let empty = root.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            viewer.presentsSynchronously = true  // as at launch: the first images are there in this turn
            viewer.open([empty, folder, other])
            viewer.presentsSynchronously = false
            XCTAssertTrue(viewer.isListingPendingForTests, what)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, halfway, what)
            viewer.perform(.copy(copies.path))
            if batch {
                XCTAssertEqual(toastText(viewer), Self.waits, what)
                asSoonAs({ !viewer.isListingPendingForTests }) { [self] in
                    XCTAssertEqual(viewer.pipeline.currentFile?.name, halfway, what)
                    viewer.perform(.move(copies.path))
                    XCTAssertEqual(toastText(viewer), "Still \(undoing ? "undoing the last change" : "moving the rejects to the Trash"): "
                                   + "wait for it to finish", what)
                }
                XCTAssertEqual(listing(), before, what)
                XCTAssertEqual(listing(copies), [], what)
                viewer.open([other.appendingPathComponent("o00.jpg")])
                viewer.perform(.copy(copies.path))
            }
            XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied to copies"), true, "\(what): \(toastText(viewer) ?? "")")
            trash?.go()
            back?.go()
            settles(viewer, (undoing || !batch ? "ABC" : "BC").map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + ["o00.jpg"])
            viewer.window?.close()
        }
    }

    /// A command of another app is not refused as a key is: it waits until the photo has its RAW and its sidecar.
    func testACommandWaitsForThePhotosCompanions() throws {
        let jpegs = try ["A", "B", "C"].map { try writePair($0) }
        try reject([jpegs[0]])
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        openAndWait(viewer, [jpegs[2]])
        waitForTheTags(viewer)
        let batch = HeldTrash(of: "A.JPG")
        viewer.perform(.trashRejects)
        XCTAssertTrue(spin(20) { batch.isThere })
        openAndWait(viewer, [other], file: "o00.jpg")
        openAndWait(viewer, [jpegs[2]])
        let before = listing()
        XCTAssertEqual(before.filter { $0.hasPrefix("C") }.count, 3)
        var answers: [CommandAnswer] = []
        viewer.commandPatience = 0.5
        viewer.run(Action.trash.id) { answers.append($0) }
        XCTAssertEqual(answers, [])
        XCTAssertTrue(spin(20) { !answers.isEmpty })
        XCTAssertEqual(answers, [.failed("Still moving the rejects to the Trash: wait for it to finish")])
        viewer.commandPatience = 60
        viewer.run(Action.trash.id) { answers.append($0) }
        spin(0.3)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(listing(), before)
        batch.go()
        XCTAssertTrue(spin(20) { answers.count == 2 })
        XCTAssertEqual(listing().filter { !$0.hasPrefix("B") }, [], "\(answers)")
        settles(viewer, ["B.JPG + B.CR3 + B.xmp"])
    }

    /// The RAW of a listed pair, or a photo by its name in another letter case, is opened into a set or a tree: a command sent
    /// then is about that photo, also once it is listed as the pair, or by its own name.
    func testACommandIsAboutThePhotoOpenedAsItIsListed() throws {
        for (opened, tree) in [("B.CR3", false), ("B.CR3", true), ("b.jpg", false)] {
            if opened == "b.jpg", pathconf(root.path, _PC_CASE_SENSITIVE) == 1 { continue }  // this volume tells letter case
            let what = "\(opened) into a \(tree ? "tree" : "set")"
            try startOver()
            for stem in ["A", "B"] { try writePair(stem) }
            writeSequence(1, in: folder.appendingPathComponent("sub", isDirectory: true), prefix: "s", width: 300, height: 200)
            let viewer = try makeViewer(toml: "[general]\nrecursive = \(tree)\n")
            viewer.open(tree ? [folder] : [folder, other])
            settles(viewer, ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + [tree ? "s00.jpg" : "o00.jpg"])
            viewer.open([folder.appendingPathComponent(opened)])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, opened, what)
            var answers: [CommandAnswer] = []
            viewer.run(Action.trash.id) { answers.append($0) }
            XCTAssertTrue(spin(20) { !answers.isEmpty }, what)
            XCTAssertEqual(answers, [.text("Moved to Trash with B.CR3 and B.xmp · ⌘Z")], what)
            settles(viewer, ["A.JPG + A.CR3 + A.xmp", tree ? "s00.jpg" : "o00.jpg"])
            viewer.window?.close()
        }
    }

    /// A mark set on the RAW of a pair, opened as a file of its own, is undone after its folder was opened: the pair keeps the
    /// marks of its JPEG.
    func testTheUndoOfAMarkOfARAWLeavesThePairsMarks() throws {
        let jpeg = try writePair("B")
        try requireTags(jpeg)
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: jpeg)
        let raw = folder.appendingPathComponent("B.CR3"), lone = other.appendingPathComponent("o00.jpg")
        let viewer = try makeViewer()
        viewer.open([raw, lone])  // (the RAW is a stand-in: nothing of it is drawn)
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && viewer.pipeline.currentFile?.name == "B.CR3" })
        viewer.perform(.flag("reject"))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        openAndWait(viewer, [folder], file: "B.JPG")
        func picks() -> PickSet { property(viewer, "picks") ?? PickSet() }
        XCTAssertTrue(spin(20) { picks().count == 1 })
        viewer.perform(.undo)
        XCTAssertEqual(picks().urls.map(\.lastPathComponent), ["B.JPG"])
        spin(0.5)
        XCTAssertEqual(picks().urls.map(\.lastPathComponent), ["B.JPG"])
        XCTAssertEqual(FileOperations.tags(of: raw), FileOperations.Tags())
    }

    /// The redo of a pair's move fails, as when its disk is ejected: nothing changed in the folder, which has no event to list it
    /// again for, and the photo that comes back has its RAW and its sidecar all the same.
    func testAPhotoWhoseRedoFailsIsWholeAgain() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        for what in ["folder", "set", "tree"] {
            try startOver(keep)
            let jpegs = try ["A", "B"].map { try writePair($0) }
            if what == "tree" { writeSequence(1, in: sub, prefix: "s", width: 300, height: 200) }
            let viewer = try makeViewer(toml: "[general]\nrecursive = \(what == "tree")\n")
            openAndWait(viewer, what == "folder" ? [jpegs[0]] : what == "set" ? [folder, other] : [folder], file: "A.JPG")
            let all = ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + (what == "set" ? ["o00.jpg"] : what == "tree" ? ["s00.jpg"] : [])
            settles(viewer, all)
            viewer.perform(.move(keep.path))
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            viewer.perform(.undo)
            settles(viewer, all)
            try FileManager.default.removeItem(at: keep)
            try Data().write(to: keep)  // no folder can be made there
            spin(0.5)
            XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests }, what)
            viewer.perform(.redo)
            asSoonAs({ !viewer.isRunningFileOperation }) { [self] in
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Redo failed: Cannot move A.JPG"), true, "\(what): \(toastText(viewer) ?? "")")
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG", what)
                viewer.perform(.trash)
                XCTAssertEqual(toastText(viewer), "Still reading the folder\(what == "folder" ? "" : "s"): try again in a moment", what)
            }
            settles(viewer, all)
            viewer.perform(.trash)
            trashed(viewer, ["A.CR3", "A.JPG", "A.xmp"], what)
            viewer.window?.close()
        }
    }

    /// The same while the first folder of a set shows and the others are listed. A photo that an undo brings back meanwhile does
    /// not wait, nor do those of another folder for one that could not go.
    func testAPhotoWhoseRedoFailsWhileASetIsListedWaitsForItsRAW() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let jpegs = try ["A", "B"].map { try writePair($0) }
        let single = writeImage(folder.appendingPathComponent("C.JPG"), width: 600, height: 400, gray: 0.4)
        let viewer = try makeHoldingViewer()
        for (photo, action) in [(single, Action.trash), (jpegs[0], .move(keep.path))] {
            openAndWait(viewer, [photo])
            viewer.perform(action)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests })
        }
        for _ in 0..<2 {
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests })
        }
        settles(viewer, ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + ["C.JPG"])
        try FileManager.default.removeItem(at: keep)
        try Data().write(to: keep)  // no folder can be made there
        openAndWait(viewer, [other], file: "o00.jpg")
        viewer.presentsSynchronously = true  // as at launch: the first images are there in this turn
        viewer.open([folder, other])
        viewer.presentsSynchronously = false
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        // Each redo changes the set shown, so that the listing under way then, which waits for this thread, is taken again.
        viewer.perform(.redo)  // the trash of C.JPG
        usleep(300_000)
        var toast: String?, asked = 0
        viewer.confirm = { _, _, _ in
            asked += 1
            return false
        }
        DispatchQueue.main.async { [self] in
            viewer.perform(.undo)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "C.JPG")
            XCTAssertTrue(viewer.isListingPendingForTests)
            viewer.perform(.delete)
            XCTAssertEqual(asked, 1, toastText(viewer) ?? "")
            viewer.perform(.redo)
            viewer.perform(.redo)  // the move of A.JPG
            usleep(300_000)
            func look() {
                DispatchQueue.main.async { [self] in
                    guard !viewer.isRunningFileOperation else { return look() }
                    XCTAssertEqual(toastText(viewer)?.hasPrefix("Redo failed: Cannot move A.JPG"), true, toastText(viewer) ?? "")
                    XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
                    XCTAssertTrue(viewer.isListingPendingForTests)
                    viewer.perform(.trash)
                    toast = toastText(viewer)
                }
            }
            look()
        }
        XCTAssertTrue(spin(20) { toast != nil })
        XCTAssertEqual(toast, "Still reading the folders: try again in a moment")
        settles(viewer, ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + ["o00.jpg"])
        openAndWait(viewer, [folder], file: "A.JPG")
        let held = openHeld(viewer, other.appendingPathComponent("o00.jpg"))
        viewer.perform(.redo)  // it fails again
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Redo failed: Cannot move A.JPG"), true, toastText(viewer) ?? "")
        land(held, viewer) { XCTAssertFalse(viewer.isListingAgainForTests) }
        openAndWait(viewer, [jpegs[0]])
        viewer.perform(.trash)
        trashed(viewer, ["A.CR3", "A.JPG", "A.xmp", "C.JPG"])
    }

    /// A pair is on its way into the folder opened, its JPEG there already, its RAW not: whatever would leave the RAW behind
    /// waits, as the listing shows and for as long as the move takes, then takes it along.
    func testAPairOnItsWayInWaitsForItsRAW() throws {
        let busy = "Still busy with the last photo: wait for it to finish"
        for several in [false, true] {
            let keep = root.appendingPathComponent("keep-\(several)", isDirectory: true)
            try startOver()
            let viewer = try makeHoldingViewer(toml: "[rating]\nxmp = true\n")
            openAndWait(viewer, [try writePair("A")])
            let move = HeldMove(of: "A.CR3")
            viewer.perform(.move(keep.path))
            XCTAssertTrue(spin(20) { move.isThere })
            XCTAssertEqual(listing(keep), ["A.JPG"])
            func refused(_ actions: [Action], _ when: String) {
                for action in actions {
                    viewer.perform(action)
                    XCTAssertEqual(toastText(viewer), busy, "\(action.id) \(when)")
                }
            }
            if several {
                // A photo opened as a file beside the folder stands for itself (#91), but the photos of the set are not all known.
                let file = writeSequence(1, in: root.appendingPathComponent("more", isDirectory: true), prefix: "m", width: 300, height: 200)
                viewer.open([file[0], keep])
                asSoonAs({ !viewer.isListingPendingForTests }) { [self] in
                    refused([.rename("W")], "as the listing shows")
                    viewer.perform(.trash)
                    XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z")
                }
                viewer.open([keep, other])
                asSoonAs({ !viewer.isListingPendingForTests }) { refused([.trash], "as the listing shows") }
            } else {
                land(openHeld(viewer, keep.appendingPathComponent("A.JPG")), viewer) { refused([.trash], "as the listing shows") }
            }
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
            spin(0.6)
            refused([.trash, .delete, .move(folder.path), .copy(folder.path), .rename("W"), .rate(4)], "while it moves")
            XCTAssertEqual(listing(keep), ["A.JPG"])
            move.go()
            settles(viewer, ["A.JPG + A.CR3 + A.xmp"] + (several ? ["o00.jpg"] : []))
            viewer.perform(.trash)
            trashed(viewer, ["A.CR3", "A.JPG", "A.xmp"] + (several ? ["m00.jpg"] : []), "several \(several)")
            viewer.window?.close()
        }
    }

    /// An undo has put the JPEG back, not yet its RAW, when their folder is read, and is done when the listing shows.
    func testAPairAnUndoHadHalfBackWaitsForTheNextListing() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let jpegs = try ["A", "B"].map { try writePair($0) }
        let viewer = try makeHoldingViewer()
        openAndWait(viewer, [jpegs[0]])
        viewer.perform(.move(keep.path))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(keep).count == 3 })
        openAndWait(viewer, [other], file: "o00.jpg")
        let undo = HeldMove(of: "A.CR3")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { undo.isThere })
        let held = openHeld(viewer, jpegs[0])
        undo.go()
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        land(held, viewer) { [self] in
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), Self.waits)
        }
        settles(viewer, ["A.JPG + A.CR3 + A.xmp", "B.JPG + B.CR3 + B.xmp"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        viewer.perform(.trash)
        trashed(viewer, ["A.CR3", "A.JPG", "A.xmp"])
    }

    /// The pairs are turned on while the folder is listed: its listing has none.
    func testPairsTurnedOnMeanwhileWaitForTheNextListing() throws {
        let viewer = try makeHoldingViewer(toml: "[general]\npair_raw_jpeg = false\n")
        let held = openHeld(viewer, try writePair("A"))
        viewer.apply(.default)
        land(held, viewer) { [self] in
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), Self.waits)
        }
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])

        viewer.window?.close()

        // In a set also with a photo on screen that was opened as a file, for what is about all of them.
        let files = try makeViewer(toml: "[general]\npair_raw_jpeg = false\n")
        spin(0.5)  // the events of the files written are over: nothing else has the folder listed
        files.open([other.appendingPathComponent("o00.jpg"), folder])
        files.apply(.default)
        XCTAssertTrue(files.isListingPendingForTests)
        asSoonAs({ !files.isListingPendingForTests }) { [self] in
            files.perform(.rename("W"))
            XCTAssertEqual(toastText(files), "Still reading the folders: try again in a moment")
        }
        settles(files, ["o00.jpg", "A.JPG + A.CR3 + A.xmp"])
        files.perform(.rename("W"))
        settles(files, ["W.jpg", "A.JPG + A.CR3 + A.xmp"])
    }

    /// A listing after the open's that began before a redo has the photo that it took: it is not taken for the set.
    func testAListingBegunBeforeARedoIsNotShown() throws {
        for name in ["A.jpg", "B.jpg"] { writeImage(folder.appendingPathComponent(name), width: 300, height: 200, gray: 0.3) }
        let a = folder.appendingPathComponent("A.jpg"), away = root.appendingPathComponent("A.jpg")
        let viewer = try makeHoldingViewer()
        openAndWait(viewer, [a])
        viewer.perform(.trash)
        viewer.perform(.undo)
        settles(viewer, ["A.jpg", "B.jpg"])
        openAndWait(viewer, [other], file: "o00.jpg")
        // The open's listing does not have the photo, the one after it does.
        try FileManager.default.moveItem(at: a, to: away)
        let held = openHeld(viewer, folder.appendingPathComponent("B.jpg"))
        try FileManager.default.moveItem(at: away, to: a)
        var off = AppConfig.default
        off.pairRawJPEG = false
        viewer.apply(off)
        let compared = viewer.rescanStats.compared
        land(held, viewer) { [self] in
            XCTAssertEqual(pairs(viewer), ["B.jpg"])
            usleep(200_000)  // the listing after it is read, and waits for the main thread
            viewer.perform(.redo)
            XCTAssertEqual(listing(trash), ["A.jpg"])
        }
        asSoonAs({ viewer.rescanStats.compared > compared }) { [self] in XCTAssertEqual(pairs(viewer), ["B.jpg"]) }
        settles(viewer, ["B.jpg"])
        viewer.apply(.default)
    }

    /// The pairs are turned on, and an undo starts as the listing shows: the next listing may find its pair halfway, and the
    /// photo on screen waits for the one after the undo.
    func testAnUndoBegunAsTheListingShowsHoldsIt() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let jpegs = try ["A", "B"].map { try writePair($0) }
        let viewer = try makeHoldingViewer(toml: "[general]\npair_raw_jpeg = false\n")
        viewer.apply(.default)
        openAndWait(viewer, [jpegs[0]])
        viewer.perform(.move(keep.path))
        settles(viewer, ["B.JPG + B.CR3 + B.xmp"])
        var config = AppConfig.default
        config.pairRawJPEG = false
        viewer.apply(config)
        openAndWait(viewer, [other], file: "o00.jpg")
        let held = openHeld(viewer, jpegs[1]), undo = HeldMove(of: "A.CR3")
        viewer.apply(.default)
        land(held, viewer) { viewer.perform(.undo) }
        XCTAssertTrue(spin(20) { undo.isThere })
        // (Another may be due by now, for the folder's events: it waits for the undo.)
        XCTAssertTrue(spin(20) { self.property(viewer, "rescanInFlight") == false })
        let compared = viewer.rescanStats.compared
        viewer.rescanFolder()  // as the folder's watcher does
        spin(0.3)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "held while the pair comes back")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG")
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish")
        undo.go()
        settles(viewer, ["A.JPG + A.CR3 + A.xmp", "B.JPG + B.CR3 + B.xmp"])
        viewer.perform(.trash)
        trashed(viewer, ["A.CR3", "A.JPG", "A.xmp"])
    }

    /// A batch may run for minutes: what waits for it are the photos of the folders it changes, opened meanwhile by any path. A
    /// JPEG is marked all the same, but for one that the batch, or its undo, has yet to take away (#229); a rename takes none.
    /// Any other folder is browsed as if none ran.
    func testABatchHoldsThePhotosOfItsFoldersOnly() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        let more = root.appendingPathComponent("more", isDirectory: true)
        continueAfterFailure = false
        let link = root.appendingPathComponent("link", isDirectory: true), up = root.appendingPathComponent("up", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        try FileManager.default.createSymbolicLink(at: up, withDestinationURL: root)
        let keepByLink = up.appendingPathComponent("keep", isDirectory: true)
        let copies = root.appendingPathComponent("copies", isDirectory: true)
        try requireTags(try writePair("A"))
        let viewer = try makeHoldingViewer()
        viewer.confirm = { _, _, _ in true }
        /// Whether the photo on screen takes a rating, which it loses again.
        func isMarked() -> Bool {
            viewer.perform(.rate(4))
            defer { viewer.perform(.rate(0)) }
            return toastText(viewer) == "★★★★"
        }
        // (The folders named by links once, the one it makes among them; and a target taken from each photo's folder.)
        for (action, into) in [(Action.moveRejects(keepByLink.path), keep), (.batch(.picks, .move("../keep")), keep),
                               (.batch(.picks, .move("last")), keep), (.trashRejects, nil),
                               (.batch(.picks, .rename("W{index}")), nil)] {
            for undoing in [false, true] {
                let what = "\(action.id), undoing \(undoing)"
                try startOver(keep, more)
                for stem in ["A", "B", "C"] { try writePair(stem) }
                writeSequence(3, in: more, prefix: "m", width: 300, height: 200)
                for stem in ["A", "B"] {
                    let jpeg = folder.appendingPathComponent(stem + ".JPG")
                    let flag = action == .trashRejects || action == .moveRejects(keepByLink.path) ? "reject" : "pick"
                    try FileOperations.write(FileOperations.flag(flag, in: FileOperations.Tags()), to: jpeg)
                }
                viewer.open([other])
                openAndWait(viewer, [(action == .moveRejects(keepByLink.path) ? link : folder).appendingPathComponent("C.JPG")])
                spin(0.3)
                if action == .batch(.picks, .move("last")) {
                    viewer.perform(.copy(keepByLink.path))
                    XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, what)
                }
                if undoing {
                    viewer.perform(action)
                    XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, what)
                }
                // Halfway through the first photo it takes, or puts back.
                let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
                let hold: @Sendable () -> Void = {
                    reached.signal()
                    _ = go.wait(timeout: .now() + 30)
                }
                switch action {
                case .trashRejects where !undoing: FileOperations.afterTrashing = { if $0.pathExtension == "JPG" { hold() } }
                case .batch(.picks, .rename): FileOperations.beforeRenaming = { url, _ in if url.pathExtension == "CR3" { hold() } }
                default:
                    FileOperations.movesByCopying = true
                    FileOperations.afterCopyingForMove = { if $0.pathExtension == "CR3" { hold() } }
                }
                viewer.perform(undoing ? .undo : action)
                XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success }, what)

                // (A toast says how far it is every half second: that is no reason to list the folder again.)
                let held = openHeld(viewer, more.appendingPathComponent("m00.jpg"))
                spin(0.7)
                land(held, viewer) { [self] in
                    viewer.perform(.trash)
                    XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z", what)
                }
                XCTAssertEqual(viewer.pipeline.files.map(\.name), ["m01.jpg", "m02.jpg"], what)
                // Nor does its listing, when the open's was out of date.
                openAndWait(viewer, [other], file: "o00.jpg")
                let stale = openHeld(viewer, more.appendingPathComponent("m01.jpg"))
                var off = AppConfig.default
                off.pairRawJPEG = false
                viewer.apply(off)
                viewer.apply(.default)
                land(stale, viewer) { [self] in
                    viewer.perform(.trash)
                    XCTAssertEqual(toastText(viewer)?.hasPrefix("Still "), true, what)
                }
                XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests }, what)
                viewer.perform(.copy(copies.path))
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied"), true, "\(what): \(toastText(viewer) ?? "")")
                for opened in [folder!, link] + (into.map { [$0, keepByLink] } ?? []) {
                    guard let photo = listing(opened).first(where: { $0.hasSuffix(".JPG") }) else {
                        XCTAssertEqual(opened.lastPathComponent, "keep", what)
                        continue
                    }
                    openAndWait(viewer, [opened.appendingPathComponent(photo)])
                    // (Halfway, a photo that arrives is known by the path it goes to: `UndoOrderTests`.)
                    let isSource = opened == folder || opened == link, isRename = action == .batch(.picks, .rename("W{index}"))
                    if isRename || isSource != undoing {
                        XCTAssertEqual(isMarked(), isRename, "\(what) \(opened.lastPathComponent): \(toastText(viewer) ?? "")")
                    }
                    if isSource {
                        openAndWait(viewer, [opened.appendingPathComponent("C.JPG")])
                        XCTAssertTrue(isMarked(), "\(what) \(opened.lastPathComponent), not in it: \(toastText(viewer) ?? "")")
                        openAndWait(viewer, [opened.appendingPathComponent(photo)])
                    }
                    viewer.perform(.trash)
                    XCTAssertEqual(toastText(viewer)?.hasPrefix("Still "), true, "\(what) \(opened.lastPathComponent): \(toastText(viewer) ?? "")")
                    openAndWait(viewer, [more], file: "m01.jpg")
                    viewer.perform(.copy(copies.path))
                    XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied"), true, what)
                }
                (FileOperations.afterTrashing, FileOperations.beforeRenaming, FileOperations.afterCopyingForMove) = (nil, nil, nil)
                FileOperations.movesByCopying = false
                go.signal()
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            }
        }
    }

    /// The folder opened holds the folder a batch, or its undo, is at, listed after the first images: its photos wait for the
    /// listing after the batch, those of the other subfolders do not.
    func testThePhotosOfALaterSubfolderWaitForTheBatchThere() throws {
        let copies = root.appendingPathComponent("copies", isDirectory: true)
        for (own, undoing) in [(false, false), (true, false), (false, true), (true, true)] {
            let what = "a photo of its own \(own), undoing \(undoing)"
            try startOver(copies)
            let cards = ["Card A", "Card B"].map { folder.appendingPathComponent($0, isDirectory: true) }
            for (card, stems) in zip(cards, [["A", "B"], ["K", "L", "M"]]) {
                try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
                for stem in stems { try writePair(stem, in: card) }
            }
            if own { writeImage(folder.appendingPathComponent("R.jpg"), width: 300, height: 200, gray: 0.5) }
            try reject(["K", "L"].map { cards[1].appendingPathComponent($0 + ".JPG") })
            let viewer = try makeViewer()
            viewer.confirm = { _, _, _ in true }
            openAndWait(viewer, [cards[1].appendingPathComponent("M.JPG")])
            waitForTheTags(viewer)
            var trash: HeldTrash?, back: HeldMove?
            if undoing {
                viewer.perform(.trashRejects)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, what)
                back = HeldMove(of: "K.CR3")
                viewer.perform(.undo)
            } else {
                trash = HeldTrash(of: "K.JPG")
                viewer.perform(.trashRejects)
            }
            XCTAssertTrue(spin(20) { trash?.isThere ?? back?.isThere == true }, what)
            openAndWait(viewer, [other], file: "o00.jpg")
            openTree(viewer, folder)
            XCTAssertTrue(spin(20) { !viewer.isListingTree }, what)
            let halfway = undoing ? "K.JPG" : "K.CR3", before = listing(cards[1])
            XCTAssertTrue(before.contains(halfway) && !before.contains(undoing ? "K.CR3" : "K.JPG"), "\(what): \(before)")
            for _ in 0..<2 {
                viewer.open([cards[1].appendingPathComponent(halfway)])
                XCTAssertEqual(viewer.pipeline.currentFile?.name, halfway, what)
                viewer.perform(.move(copies.path))
                XCTAssertEqual(toastText(viewer), "Still \(undoing ? "undoing the last change" : "moving the rejects to the Trash"): "
                               + "wait for it to finish", what)
                XCTAssertEqual(listing(cards[1]), before, what)
                viewer.open([cards[0].appendingPathComponent("A.JPG")])
                viewer.perform(.copy(copies.path))
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied to copies with A.CR3 and A.xmp"), true, "\(what): \(toastText(viewer) ?? "")")
                spin(0.4)
            }
            trash?.go()
            back?.go()
            let first = own ? ["R.jpg"] : []
            func whole(_ stems: String) -> [String] { stems.map { "\($0).JPG + \($0).CR3 + \($0).xmp" } }
            settles(viewer, first + whole(undoing ? "ABKLM" : "ABM"))
            viewer.open([cards[1].appendingPathComponent("M.JPG")])
            viewer.perform(.trash)
            trashed(viewer, (undoing ? "M" : "KLM").flatMap { ["\($0).CR3", "\($0).JPG", "\($0).xmp"] }, what)
            viewer.window?.close()
        }
    }

    /// Culling goes on while the subfolders are listed: a move under way takes its photo from a folder that is listed already,
    /// and neither the photos there nor those of the folders listed meanwhile wait for it.
    func testCullingGoesOnWhileTheSubfoldersAreListed() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true), copies = root.appendingPathComponent("copies", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for stem in ["A", "B", "C"] { try writePair(stem) }
        try writePair("S", in: sub)
        let viewer = try makeViewer()
        openTree(viewer, folder)
        let move = HeldMove(of: "A.CR3")
        viewer.perform(.move(keep.path))
        for listed in [false, true] {
            if listed { XCTAssertTrue(spin(20) { move.isThere && !viewer.isListingTree }) }
            for photo in [folder.appendingPathComponent("B.JPG")] + (listed ? [sub.appendingPathComponent("S.JPG")] : []) {
                viewer.open([photo])
                XCTAssertEqual(viewer.pipeline.currentFile?.url, photo)
                viewer.perform(.copy(copies.path))
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Copied to copies with"), true, "\(photo.lastPathComponent): \(toastText(viewer) ?? "")")
            }
        }
        move.go()
        settles(viewer, ["B", "C", "S"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" })
    }

    /// The listing that photos wait for is made when the Trash has the photo that was going there from their folder, though a
    /// batch runs elsewhere, and though the folder's last event came before that.
    func testAFolderIsListedOnceItsPhotoIsGoneThoughABatchRunsElsewhere() throws {
        let third = root.appendingPathComponent("third", isDirectory: true)
        try FileManager.default.createDirectory(at: third, withIntermediateDirectories: true)
        try reject([try writePair("T", in: third)])
        try writePair("U", in: third)
        for stem in ["A", "B"] { try writePair(stem) }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        openAndWait(viewer, [third.appendingPathComponent("U.JPG")])
        waitForTheTags(viewer)
        let batch = HeldTrash(of: "T.JPG")
        viewer.perform(.trashRejects)
        XCTAssertTrue(spin(20) { batch.isThere })
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        let last = HeldTrash(of: "A.xmp")
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { last.isThere })
        openAndWait(viewer, [other], file: "o00.jpg")
        openAndWait(viewer, [folder.appendingPathComponent("B.JPG")])
        spin(0.5)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Still moving the rejects to the Trash: wait for it to finish")
        last.go()
        XCTAssertTrue(spin(10) { !viewer.isListingAgainForTests })
        XCTAssertEqual(pairs(viewer), ["B.JPG + B.CR3 + B.xmp"])
        XCTAssertTrue(viewer.isRunningFileOperation)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash with B.CR3 and B.xmp · ⌘Z")
        batch.go()
        trashed(viewer, ["A", "B", "T"].flatMap { ["\($0).CR3", "\($0).JPG", "\($0).xmp"] })
    }

    /// The folder's own events have it listed as the undo of a batch begins, which has a photo back without its RAW when that
    /// listing is read: it is not shown.
    func testAListingUnderWayAsAnUndoBeginsIsNotShown() throws {
        for inSet in [false, true] {
            try startOver()
            let jpegs = try ["A", "B", "C"].map { try writePair($0) }
            try reject(Array(jpegs[0...1]))
            let viewer = try makeViewer()
            viewer.confirm = { _, _, _ in true }
            openAndWait(viewer, inSet ? [folder, other] : [folder], file: "A.JPG")
            waitForTheTags(viewer)
            let more = inSet ? ["o00.jpg"] : []
            viewer.perform(.trashRejects)
            settles(viewer, ["C.JPG + C.CR3 + C.xmp"] + more)
            XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests })
            let undo = HeldMove(of: "A.CR3"), compared = viewer.rescanStats.compared
            viewer.rescanFolder()
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { undo.isThere && self.property(viewer, "rescanInFlight") == false })
            spin(0.3)
            XCTAssertEqual(viewer.rescanStats.compared, compared, "in a set: \(inSet)")
            XCTAssertEqual(pairs(viewer), ["C.JPG + C.CR3 + C.xmp"] + more)
            undo.go()
            settles(viewer, ["A", "B", "C"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" } + more)
            viewer.window?.close()
        }
    }

    /// A rename that waits for an undo names what that waits for: a rename in another folder.
    func testWhatWaitsForAnOperationElsewhereSaysSo() throws {
        let third = root.appendingPathComponent("third", isDirectory: true)
        try FileManager.default.createDirectory(at: third, withIntermediateDirectories: true)
        try writePair("T", in: third)
        try writePair("A")
        let viewer = try makeViewer()
        openAndWait(viewer, [third.appendingPathComponent("T.JPG")])
        spin(0.3)
        let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        FileOperations.beforeRenaming = { url, _ in
            guard url.lastPathComponent == "T.CR3" else { return }
            reached.signal()
            _ = go.wait(timeout: .now() + 30)
        }
        viewer.perform(.rename("V"))
        XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success })
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits for the last rename")
        viewer.perform(.rename("W"))
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish")
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp"])
        go.signal()
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
        XCTAssertTrue(spin(20) { self.listing(third) == ["T.CR3", "T.JPG", "T.xmp"] }, "\(listing(third))")
    }

    /// An `exec:` batch moves no photo: the photos of the folder opened meanwhile do not wait.
    func testAnExecBatchHoldsNoPhoto() throws {
        try requireTags(try writePair("A"))
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: folder.appendingPathComponent("A.JPG"))
        let viewer = try makeHoldingViewer()
        viewer.confirm = { _, _, _ in true }
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        spin(0.3)
        let stop = root.appendingPathComponent("stop")
        viewer.perform(.batch(.picks, .exec("while [ ! -e '\(stop.path)' ]; do sleep 0.05; done")))
        XCTAssertTrue(viewer.isRunningFileOperation)
        openAndWait(viewer, [other], file: "o00.jpg")
        land(openHeld(viewer, folder.appendingPathComponent("A.JPG")), viewer) { [self] in
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Moved to Trash with A.CR3 and A.xmp · ⌘Z")
        }
        try Data().write(to: stop)
        trashed(viewer, ["A.CR3", "A.JPG", "A.xmp"])
    }

    // MARK: What goes ahead

    /// Share, drag out, open with and `exec:` hand out the file on screen alone, listed or not.
    func testWhatIsHandedOutIsThePhotosOwnFileListedOrNot() throws {
        let viewer = try makeHoldingViewer()
        let jpeg = try writePair("A")
        var handed: [URL] = []
        viewer.showSharePicker = { urls, _, _ in handed += urls }
        viewer.openedInApp = { urls, _ in handed += urls }
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        func handOut(_ name: String) {
            handed = []
            viewer.perform(.share)
            viewer.perform(.openWith("/System/Applications/Preview.app"))
            handed += [viewer.viewer(view, dragOutFileAt: CGPoint(x: view.bounds.midX, y: view.bounds.midY))].compactMap { $0 }
            XCTAssertEqual(handed, [jpeg, jpeg, jpeg], name)
            let ran = root.appendingPathComponent(name)
            viewer.perform(.exec("echo {path} {index} {count} > '\(ran.path)'"))
            XCTAssertTrue(spin(20) { (try? String(contentsOf: ran, encoding: .utf8)) == "\(jpeg.path) 1 1\n" }, name)
        }
        let held = openHeld(viewer, jpeg)
        handOut("before")
        held.land()
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
        handOut("after")
    }

    /// Photos opened as files stand for themselves (#91): the Trash and a move take them at once, their RAWs stay, and the
    /// set's listing does not bring them back. One undo each puts them back at their places. A file opened with its own
    /// folder is a photo of that folder: it waits.
    func testPhotosOpenedAsFilesDoNotWait() throws {
        let viewer = try makeViewer()
        let jpegs = try ["A", "B", "C"].map { try writePair($0) }
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        viewer.open([jpegs[2], jpegs[1], jpegs[0]])
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z")
        settles(viewer, ["B.JPG", "A.JPG"])
        XCTAssertEqual(listing(trash), ["C.JPG"])
        viewer.perform(.undo)
        settles(viewer, ["C.JPG", "B.JPG", "A.JPG"])

        viewer.open([other])
        viewer.open([jpegs[0], jpegs[1]])
        XCTAssertTrue(viewer.isListingPendingForTests)
        viewer.perform(.move(keep.path))
        settles(viewer, ["B.JPG"])
        XCTAssertEqual(listing(keep), ["A.JPG"])
        viewer.perform(.undo)
        settles(viewer, ["A.JPG", "B.JPG"])
        XCTAssertEqual(listing().count, 9)

        viewer.open([other])
        viewer.open([jpegs[0], other, folder])
        XCTAssertTrue(viewer.isListingPendingForTests)
        viewer.perform(.trash)
        XCTAssertEqual(toastText(viewer), Self.waits)
        settles(viewer, ["o00.jpg"] + ["A", "B", "C"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" })
        XCTAssertEqual(listing(trash), [])
    }

    /// So does one opened with its own folder by another path: a symbolic link, or another letter case.
    func testAPhotoOpenedWithItsFolderByAnotherPathWaits() throws {
        let jpeg = try writePair("A")
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let upper = root.appendingPathComponent(folder.lastPathComponent.uppercased(), isDirectory: true)
        var spelled = [("link", link)]
        if FileManager.default.fileExists(atPath: upper.path) { spelled.append(("letter case", upper)) }
        for (what, directory) in spelled {
            let viewer = try makeViewer()
            viewer.open([jpeg, other, URL(fileURLWithPath: directory.path, isDirectory: true)])
            XCTAssertTrue(viewer.isListingPendingForTests)
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), Self.waits, what)
            XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && !viewer.isListingAgainForTests }, what)
            XCTAssertEqual(listing(trash), [], what)
            viewer.window?.close()
        }
    }

    /// With auto-advance a mark that has to wait does not go on to the next photo either.
    func testAMarkThatWaitsDoesNotGoOn() throws {
        try requireTags(try writePair("A"))
        for stem in ["B", "C"] { try writePair(stem) }
        let big = root.appendingPathComponent("big", isDirectory: true)
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        for i in 0..<2_000 { try Data().write(to: big.appendingPathComponent("b\(i).jpg")) }
        let raws = ["A", "B", "C"].map { folder.appendingPathComponent($0 + ".CR3") }
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        var isPending = false
        for _ in 0..<20 where !isPending {  // (unless all of it was listed first)
            openAndWait(viewer, [other], file: "o00.jpg")
            viewer.open(raws + [big, folder])
            asSoonAs({ viewer.pipeline.files.count >= 3 }) { [self] in
                isPending = viewer.isListingPendingForTests
                guard isPending else { return }
                XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: 35, characters: "p")))
                XCTAssertEqual(toastText(viewer), "Still reading the folders: try again in a moment")
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.CR3")
                viewer.perform(.next)
                XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.CR3")
            }
        }
        XCTAssertTrue(isPending)
        for raw in raws { XCTAssertEqual(FileOperations.tags(of: raw).names, []) }
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
    }

    /// A mark set before the listing is the photo's after it: a JPEG's own Finder tags take it at once. What goes elsewhere
    /// once the pair is known waits: the marks of its RAW (the pair has its JPEG's), and with `[rating] xmp` those that
    /// its RAW's sidecar takes too.
    func testMarksWaitOnlyWhereThePairWouldNotHaveThem() throws {
        for (xmp, pairing, opened, waits) in [(false, true, "A.JPG", false), (false, true, "A.CR3", true),
                                              (true, true, "A.JPG", true), (true, true, "A.CR3", true),
                                              (true, false, "A.JPG", false), (true, false, "A.CR3", false)] {
            let what = "xmp \(xmp), pairing \(pairing), \(opened)"
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let jpeg = try writePair("A"), file = folder.appendingPathComponent(opened)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("A.xmp"))
            try requireTags(jpeg)
            let viewer = try makeHoldingViewer(toml: "[general]\npair_raw_jpeg = \(pairing)\n[rating]\nxmp = \(xmp)\n")
            let held = openHeld(viewer, file)
            for action in [Action.rate(4), .label("red"), .flag("pick")] {
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer) == Self.waits, waits, "\(what) \(action.id): \(toastText(viewer) ?? "")")
            }
            XCTAssertEqual(FileOperations.tags(of: file).names.isEmpty, waits, what)
            viewer.perform(.next)  // as with auto-advance: the photo is not the last one, and the refusal stays
            XCTAssertEqual(toastText(viewer), Self.waits, what)
            held.land()
            let sidecar = xmp && (pairing || opened == "A.CR3")
            settles(viewer, pairing ? ["A.JPG + A.CR3"] : [sidecar ? "A.CR3 + A.xmp" : "A.CR3", "A.JPG"])
            if waits { for action in [Action.rate(4), .label("red"), .flag("pick")] { viewer.perform(action) } }
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            XCTAssertTrue(FileOperations.isPicked(pairing ? jpeg : file), what)
            XCTAssertEqual(XMPSidecar.rating(for: folder.appendingPathComponent("A.CR3")), sidecar ? 4 : nil, what)
            viewer.window?.close()
        }
    }

    // MARK: The set after the listing

    /// ⇧⌘Z trashes the photo opened again while its folder is listed: the listing, read before or after, does not bring it
    /// back, and its neighbour shows. The only photo of its folder leaves the folder empty.
    func testAPhotoARedoTakesAwayMeanwhileStaysAway() throws {
        for held in [true, false] {
            for (paired, single) in [(true, false), (false, false), (true, true)] {
                let what = "held \(held), paired \(paired), alone \(single)"
                for directory in [folder!, trash] { try? FileManager.default.removeItem(at: directory) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // (Third in the folder: the direction of travel is not what the change of folders makes of a step.)
                let others = single ? [] : ["A", "A2", "C"]
                for stem in others { try writePair(stem) }
                let photo = try writePair("B")
                if !paired { for ext in ["CR3", "xmp"] { try FileManager.default.removeItem(at: folder.appendingPathComponent("B." + ext)) } }
                let viewer = try makeHoldingViewer()
                openAndWait(viewer, [photo])
                viewer.perform(.trash)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).contains("B.JPG") }, what)
                viewer.perform(.undo)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] }, what)
                openAndWait(viewer, [other], file: "o00.jpg")
                let listed = held ? openHeld(viewer, photo) : nil
                if !held { viewer.open([photo]) }
                XCTAssertTrue(viewer.isListingPendingForTests)
                viewer.perform(.redo)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).contains("B.JPG") }, what)
                let changed = viewer.rescanStats.changed
                listed?.land()
                settles(viewer, others.map { "\($0).JPG + \($0).CR3 + \($0).xmp" })
                XCTAssertEqual(viewer.pipeline.currentFile?.name, single ? nil : "C.JPG", what)
                if held { XCTAssertEqual(viewer.rescanStats.changed, changed, "\(what): it showed until the next listing") }
                XCTAssertEqual(hudMessage(viewer), single ? "No images in “images”\nDrop images here or press ⌘O" : nil, what)
                viewer.window?.close()
            }
        }
    }

    /// The same for a photo of a subfolder, read before the redo and shown after it, whether the first images show already or
    /// not. What the undo brings back meanwhile is there with the listing after the subfolders', which its folder waits for.
    func testAPhotoARedoTakesFromALaterSubfolderStaysAway() throws {
        for (paired, alone, showing) in [(true, false, true), (false, false, true), (false, true, true), (false, false, false)] {
            let what = "paired \(paired), alone \(alone), first images showing \(showing)"
            try startOver()
            let sub = folder.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            writeImage(folder.appendingPathComponent("R.jpg"), width: 300, height: 200, gray: 0.5)
            let photo = sub.appendingPathComponent("X.JPG")
            if paired { try writePair("X", in: sub) } else { writeImage(photo, width: 300, height: 200, gray: 0.5) }
            if !alone { try writePair("Y", in: sub) }
            let left = ["R.jpg"] + (alone ? [] : ["Y.JPG + Y.CR3 + Y.xmp"])
            let all = [left[0], paired ? "X.JPG + X.CR3 + X.xmp" : "X.JPG"] + left[1...]
            let viewer = try makeViewer()
            openAndWait(viewer, [photo])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] }, what)
            openAndWait(viewer, [other], file: "o00.jpg")
            if showing { openTree(viewer, folder) } else { viewer.open([folder]) }
            usleep(200_000)  // the subfolder is read, and waits for the main thread
            viewer.perform(.redo)
            if !paired {  // (a pair leaves the set once the redo is done)
                asSoonAs({ !viewer.isListingPendingForTests && !viewer.isListingTree }) { [self] in XCTAssertEqual(pairs(viewer), left, what) }
            }
            settles(viewer, left)
            XCTAssertEqual(listing(trash).contains("X.JPG"), true, what)

            openAndWait(viewer, [other], file: "o00.jpg")
            if showing { openTree(viewer, folder) } else { viewer.open([folder]) }
            usleep(200_000)
            viewer.perform(.undo)
            if !alone, !paired {
                asSoonAs({ !viewer.isListingPendingForTests && !viewer.isListingTree }) { [self] in
                    XCTAssertEqual(pairs(viewer), left, what)
                    viewer.open([sub.appendingPathComponent("Y.JPG")])
                    viewer.perform(.trash)
                    XCTAssertEqual(toastText(viewer), "Still reading the folders: try again in a moment", what)
                }
            }
            settles(viewer, all)
            viewer.window?.close()
        }
    }

    /// The first images left the set and the later ones the disk: nothing shows, and the message stays.
    func testASubfolderWithoutItsPhotosShowsNothing() throws {
        let sub = folder.appendingPathComponent("sub", isDirectory: true), photo = sub.appendingPathComponent("X.JPG")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for url in [folder.appendingPathComponent("R.jpg"), photo] { writeImage(url, width: 300, height: 200, gray: 0.5) }
        let viewer = try makeViewer()
        openAndWait(viewer, [photo])
        viewer.perform(.trash)
        viewer.perform(.undo)
        openAndWait(viewer, [other], file: "o00.jpg")
        openTree(viewer, folder)
        usleep(200_000)
        viewer.perform(.redo)
        viewer.perform(.trash)
        asSoonAs({ !viewer.isListingTree }) { [self] in
            XCTAssertEqual(pairs(viewer), [])
            XCTAssertEqual(hudMessage(viewer)?.hasPrefix("No images in"), true, hudMessage(viewer) ?? "no message")
        }
        settles(viewer, [])
        XCTAssertEqual(listing(trash), ["R.jpg", "X.JPG"])
    }

    /// The undo of a copy, and its redo, change the folder the copy is in, which is listed meanwhile.
    func testTheUndoOfACopyMeanwhileIsInTheSet() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        for (paired, held) in [(false, true), (false, false), (true, true), (true, false)] {
            let what = "paired \(paired), held \(held)"
            try startOver(keep)
            writeSequence(1, in: keep, prefix: "k", width: 300, height: 200)
            let jpeg = folder.appendingPathComponent("X.JPG")
            if paired { try writePair("X") } else { writeImage(jpeg, width: 300, height: 200, gray: 0.5) }
            let viewer = try makeHoldingViewer()
            openAndWait(viewer, [jpeg])
            viewer.perform(.copy(keep.path))
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(keep).count == (paired ? 4 : 2) }, what)
            for (action, after) in [(Action.undo, ["k00.jpg"]), (.redo, ["k00.jpg", paired ? "X.JPG + X.CR3 + X.xmp" : "X.JPG"])] {
                openAndWait(viewer, [other], file: "o00.jpg")
                let listed = held ? openHeld(viewer, keep) : nil
                if !held {
                    viewer.open([keep])
                    usleep(150_000)  // read, and waiting for the main thread
                }
                viewer.perform(action)
                if held { XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what) }
                listed?.land()
                settles(viewer, after)
            }
            guard held else { viewer.window?.close(); continue }

            // Another open knows nothing of it: the photos do not wait.
            openAndWait(viewer, [other], file: "o00.jpg")
            land(openHeld(viewer, keep), viewer) { [self] in
                viewer.perform(.copy(folder.path))
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Cop"), true, toastText(viewer) ?? "")
            }
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            if !paired {
                // In a set, long enough before the listing shows that the folder's events do not tell.
                for name in ["X.JPG", "k00.jpg"] { try? FileManager.default.removeItem(at: keep.appendingPathComponent(name)) }
                writeImage(keep.appendingPathComponent("k00.jpg"), width: 300, height: 200, gray: 0.5)
                openAndWait(viewer, [jpeg])
                viewer.perform(.copy(keep.path))
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(keep).count == 2 }, what)
                openAndWait(viewer, [other], file: "o00.jpg")
                spin(0.5)
                viewer.open([keep, other])
                usleep(300_000)
                viewer.perform(.undo)
                usleep(700_000)
                settles(viewer, ["k00.jpg", "o00.jpg"])
            }
            viewer.window?.close()
        }
    }

    /// A copy says which folder it changed when it has ended, also that of one photo without companions, which has nothing else
    /// to say, and so does its undo; what takes a photo before its RAW, or one photo after another, says so from its beginning.
    func testEveryCopySaysWhichFolderItChanges() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        writeImage(folder.appendingPathComponent("A.jpg"), width: 300, height: 200, gray: 0.5)
        try writePair("B")
        let pick = try writePair("C")
        try requireTags(pick)
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: pick)
        let photos = try FolderScanner.scan(folder)
        let actions = FileActions { .default }
        var last: FileActionResult?
        actions.onLateResult = { if $0.progress == nil { last = $0 } }
        func ends(_ what: String, _ began: FileActionResult, named: Bool, line: UInt = #line) {
            XCTAssertEqual(actions.changing.map { $0.paths.contains(keep.path) }, named ? [true] : [], what, line: line)
            XCTAssertNil(began.changed, what, line: line)
            XCTAssertTrue(spin(20) { !actions.isBusy && last != nil }, what, line: line)
            XCTAssertEqual(last?.changed?.paths.contains(keep.path), true, what, line: line)
            XCTAssertEqual(last?.changed?.paths.contains(folder.path), false, what, line: line)
            XCTAssertEqual(actions.changing, [], what, line: line)
            last = nil
        }
        for photo in photos[..<2] {
            ends("the copy of \(photo.name)", actions.perform(.copy(keep.path), context: FileActionContext(file: photo, index: 0, count: 3)),
                 named: photo.name == "B.JPG")
        }
        ends("the copy of the pick", actions.copy(.picks, of: photos, count: 1, to: keep, known: PickSet()) { _ in }, named: true)
        ends("its undo", actions.undo(), named: true)
        ends("the undo of the copy of B.JPG", actions.undo(), named: true)
        XCTAssertEqual(actions.undo().changed?.paths.contains(keep.path), true)
        XCTAssertEqual(listing(keep), [])
        // A mark changes no folder.
        _ = actions.perform(.rate(3), context: FileActionContext(file: photos[0], index: 0, count: 3))
        let undone = actions.undo()
        XCTAssertEqual(undone.toast?.hasPrefix("Undo"), true)
        XCTAssertNil(undone.changed)
    }

    /// Another photo of the folder that an undo brings back, or a redo takes away, while the folder is listed: the listing
    /// was read before it.
    func testAnUndoAndARedoOfAnotherPhotoMeanwhileAreInTheSet() throws {
        for paired in [true, false] {
            for directory in [folder!, trash] { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let jpegs = try ["A", "B", "C"].map { try writePair($0) }
            if !paired { for ext in ["CR3", "xmp"] { try FileManager.default.removeItem(at: folder.appendingPathComponent("A." + ext)) } }
            let a = paired ? "A.JPG + A.CR3 + A.xmp" : "A.JPG", others = ["B", "C"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" }
            let viewer = try makeHoldingViewer()
            openAndWait(viewer, [jpegs[0]])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            openAndWait(viewer, [other], file: "o00.jpg")

            var held = openHeld(viewer, jpegs[1])
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG", "what an undo brings back shows")
            held.land()
            settles(viewer, [a] + others)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG", "and stays on screen")

            openAndWait(viewer, [other], file: "o00.jpg")
            held = openHeld(viewer, jpegs[1])
            viewer.perform(.redo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).contains("A.JPG") })
            held.land()
            settles(viewer, others)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "B.JPG")
            viewer.window?.close()
        }
    }

    /// The same when the folder itself was opened: the photo a redo took is not in it as its listing shows, the one an undo
    /// brought back stays on screen, and one that left as the listing began goes with its RAW, by which it was opened.
    func testAnUndoAndARedoMeanwhileInAnOpenedFolder() throws {
        let jpegs = try ["A", "B", "C"].map { try writePair($0) }
        let all = ["A", "B", "C"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" }
        let viewer = try makeHoldingViewer(toml: "[view]\nresume = false\n")
        for (gone, left, next) in [(0, [1, 2], "B.JPG"), (1, [0, 2], "A.JPG"), (2, [0, 1], "A.JPG")] {
            openAndWait(viewer, [jpegs[gone]])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            for round in 0..<2 {
                openAndWait(viewer, [other], file: "o00.jpg")
                var held = openHeld(viewer, folder)
                viewer.perform(.undo)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
                land(held, viewer) { [self] in
                    XCTAssertEqual(viewer.pipeline.currentFile?.name, jpegs[gone].lastPathComponent, "what an undo brings back shows")
                    XCTAssertEqual(viewer.pipeline.files.count, 3, "\(pairs(viewer))")
                }
                settles(viewer, all)
                XCTAssertEqual(viewer.pipeline.currentFile?.name, jpegs[gone].lastPathComponent)
                openAndWait(viewer, [other], file: "o00.jpg")
                held = openHeld(viewer, round == 0 ? folder : folder.appendingPathComponent("B.CR3"))
                viewer.perform(.redo)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
                land(held, viewer) { [self] in XCTAssertEqual(pairs(viewer), left.map { all[$0] }) }
                settles(viewer, left.map { all[$0] })
                if round == 0 { XCTAssertEqual(viewer.pipeline.currentFile?.name, next) }
            }
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
        }
        for held in [true, false] {
            openAndWait(viewer, [jpegs[1]])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
            openAndWait(viewer, [other], file: "o00.jpg")
            let raw = folder.appendingPathComponent("B.CR3"), listed = held ? openHeld(viewer, raw) : nil
            if !held { viewer.open([raw]) }
            viewer.perform(.redo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
            listed?.land()
            settles(viewer, [all[0], all[2]])
            viewer.perform(.undo)
            settles(viewer, all)
        }
    }

    /// A pair opened by its RAW that a redo takes before its folder is read: the listing has neither file, and the RAW is no
    /// hidden one, which would stay on screen. One that nobody took stays, with why it cannot be shown.
    func testAPairOpenedByItsRAWThatARedoTakesBeforeTheListingIsGone() throws {
        let jpegs = try ["A", "B", "C"].map { try writePair($0) }
        let others = ["A", "C"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" }, raw = folder.appendingPathComponent("B.CR3")
        let aside = root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        func move(from: URL, to: URL) {
            for ext in ["JPG", "CR3", "xmp"] { XCTAssertEqual(rename(from.path + "/B." + ext, to.path + "/B." + ext), 0) }
        }
        let viewer = try makeHoldingViewer()
        for byTheRedo in [true, false] {
            openAndWait(viewer, [jpegs[1]])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
            openAndWait(viewer, [other], file: "o00.jpg")
            move(from: folder, to: aside)  // read without them, as after the redo
            let held = openHeld(viewer, raw)
            if byTheRedo {
                move(from: aside, to: folder)
                viewer.perform(.redo)
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
            }
            held.land()
            settles(viewer, byTheRedo ? others : [others[0], "B.CR3", others[1]])
            XCTAssertEqual(viewer.pipeline.currentFile?.name, byTheRedo ? "C.JPG" : "B.CR3")
            if byTheRedo {
                viewer.perform(.undo)
                settles(viewer, [others[0], "B.JPG + B.CR3 + B.xmp", others[1]])
            }
        }
    }

    /// Without pairs the RAW is a photo of its own: it is there after a redo took the JPEG of its name.
    func testARAWOnItsOwnStaysWhenARedoTakesItsJPEGMeanwhile() throws {
        let jpeg = try writePair("B"), viewer = try makeHoldingViewer(toml: "[general]\npair_raw_jpeg = false\n")
        openAndWait(viewer, [jpeg])
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
        openAndWait(viewer, [other], file: "o00.jpg")
        let held = openHeld(viewer, folder.appendingPathComponent("B.CR3"))
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).contains("B.JPG") })
        land(held, viewer) { XCTAssertEqual(viewer.pipeline.files.map(\.name), ["B.CR3"]) }
        XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests })
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["B.CR3"])
    }

    /// What an undo brings back while its folder is listed stays on screen: at its place in a tree, beside a photo of its name
    /// in a subfolder; in a folder that has a position; and a hidden photo, which no listing has. The next open starts anew.
    func testAPhotoBroughtBackMeanwhileShowsAtItsPlace() throws {
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        for (gone, tree, resume) in [("B.jpg", true, false), ("B.jpg", false, true), (".b.jpg", false, false)] {
            let what = "\(gone) tree \(tree) resume \(resume)"
            try startOver()
            // (The tree's folder holds no other photo: its first listing reaches into the subfolder.)
            for name in tree ? [gone] : ["A.jpg", gone, "C.jpg"] {
                writeImage(folder.appendingPathComponent(name), width: 300, height: 200, gray: 0.3)
            }
            if tree { try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true) }
            if tree { for name in ["A.jpg", "B.jpg"] { writeImage(sub.appendingPathComponent(name), width: 300, height: 200, gray: 0.6) } }
            let viewer = try makeHoldingViewer(toml: "[general]\nrecursive = \(tree)\n[view]\nresume = \(resume)\n")
            openAndWait(viewer, [folder.appendingPathComponent(gone)])
            viewer.perform(.trash)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, tree ? nil : resume ? "C.jpg" : "A.jpg", what)
            openAndWait(viewer, [other], file: "o00.jpg")
            if resume {
                openAndWait(viewer, [folder], file: "A.jpg")
                viewer.perform(.next)
                openAndWait(viewer, [other], file: "o00.jpg")
                openAndWait(viewer, [folder], file: "C.jpg")
                XCTAssertTrue(spin(5) { self.toastText(viewer)?.hasPrefix("Resumed at 2/2") == true }, toastText(viewer) ?? "")
                openAndWait(viewer, [other], file: "o00.jpg")
            }
            let held = openHeld(viewer, folder)
            viewer.perform(.undo)
            XCTAssertEqual(listing(trash), [])
            let all = tree ? ["B.jpg", "A.jpg", "B.jpg"] : gone == ".b.jpg" ? [".b.jpg", "A.jpg", "C.jpg"] : ["A.jpg", "B.jpg", "C.jpg"]
            land(held, viewer) {
                XCTAssertEqual(viewer.pipeline.currentFile?.url.path, self.folder.appendingPathComponent(gone).path, what)
                XCTAssertEqual(viewer.pipeline.files.map(\.name), all, what)
            }
            settles(viewer, all)
            XCTAssertEqual(viewer.pipeline.currentFile?.url.path, folder.appendingPathComponent(gone).path, what)
            XCTAssertNotEqual(toastText(viewer)?.hasPrefix("Resumed"), true, toastText(viewer) ?? "")
            if tree {
                openAndWait(viewer, [other], file: "o00.jpg")
                let held = openHeld(viewer, folder)
                viewer.perform(.redo)
                XCTAssertEqual(listing(trash), ["B.jpg"])
                held.land()
                settles(viewer, ["A.jpg", "B.jpg"])
                XCTAssertNil(hudMessage(viewer))
                XCTAssertEqual(viewer.displayedFile?.name, "A.jpg")
                // The other photo of its name stays, also where one listing has them both.
                viewer.perform(.undo)
                settles(viewer, all)
                openAndWait(viewer, [other], file: "o00.jpg")
                viewer.open([folder, sub])
                usleep(150_000)
                viewer.perform(.redo)
                asSoonAs({ !viewer.isListingPendingForTests }) { [self] in XCTAssertEqual(pairs(viewer), ["A.jpg", "B.jpg"]) }
                settles(viewer, ["A.jpg", "B.jpg"])
            }
            if !resume, !tree {
                land(openHeld(viewer, folder), viewer) { XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.jpg", what) }
            }
            viewer.window?.close()
        }
    }

    /// The only photo of the folder comes back, and goes, while the folder is listed.
    func testTheOnlyPhotoComesAndGoesMeanwhile() throws {
        let photo = try writePair("A")
        let viewer = try makeHoldingViewer()
        openAndWait(viewer, [photo])
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        openAndWait(viewer, [other], file: "o00.jpg")
        var held = openHeld(viewer, folder)
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
        land(held, viewer) { XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG") }
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
        openAndWait(viewer, [other], file: "o00.jpg")
        held = openHeld(viewer, folder)
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
        land(held, viewer) { [self] in XCTAssertEqual(pairs(viewer), []) }
        settles(viewer, [])
        XCTAssertEqual(hudMessage(viewer), "No images in “images”\nDrop images here or press ⌘O")
        // Taken and brought back.
        openAndWait(viewer, [other], file: "o00.jpg")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
        held = openHeld(viewer, photo)
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
        land(held, viewer) { XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG") }
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
        // What a listing had to leave out is no business of the next open's.
        openAndWait(viewer, [other], file: "o00.jpg")
        held = openHeld(viewer, photo)
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
        for file in listing(trash) {
            try FileManager.default.moveItem(at: trash.appendingPathComponent(file), to: folder.appendingPathComponent(file))
        }
        let next = openHeld(viewer, folder)
        held.land()
        land(next, viewer) { XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG") }
        settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
    }

    /// An undo brings a photo back by the path it was trashed by, while its folder is opened by another: it is there once.
    func testAPhotoBroughtBackByAnotherPathIsThereOnce() throws {
        for stem in ["A", "B"] { try writePair(stem) }
        let real = URL(fileURLWithPath: "/private" + folder.path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: real.path) else { throw XCTSkip("the folder has no other path") }
        let viewer = try makeHoldingViewer()
        for listedHalfway in [false, true] {
            openAndWait(viewer, [real.appendingPathComponent("A.JPG")])
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            openAndWait(viewer, [other], file: "o00.jpg")
            var held: HeldListing?
            if listedHalfway {
                // The listing has it: read once the undo is done.
                viewer.open([folder.appendingPathComponent("B.JPG")])
                viewer.perform(.undo)
            } else {
                held = openHeld(viewer, folder.appendingPathComponent("B.JPG"))
                viewer.perform(.undo)
            }
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash) == [] })
            held?.land()
            XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
            XCTAssertEqual(viewer.pipeline.files.map(\.name), ["A.JPG", "B.JPG"])
            settles(viewer, ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" })
            XCTAssertEqual(viewer.pipeline.currentFile?.url.path, folder.appendingPathComponent("A.JPG").path)
            openAndWait(viewer, [other], file: "o00.jpg")
            held = openHeld(viewer, folder.appendingPathComponent("B.JPG"))
            viewer.perform(.redo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(self.trash).count == 3 })
            if let held { land(held, viewer) { XCTAssertEqual(viewer.pipeline.files.map(\.name), ["B.JPG"]) } }
            viewer.perform(.undo)
            settles(viewer, ["A", "B"].map { "\($0).JPG + \($0).CR3 + \($0).xmp" })
        }
    }

    /// What a redo takes away while files opened on their own are listed is not in the set afterwards: not the photo on
    /// screen, not another one, not the photos of a batch, though no folder listing says so. What a batch leaves is.
    func testWhatARedoTakesFromAListOfFilesStaysAway() throws {
        for k in [0, 2] {
            for readFirst in [true, false] {
                try startOver()
                let urls = writeSequence(5, width: 300, height: 200)
                let viewer = try makeViewer()
                openAndWait(viewer, [urls[k]] + urls.filter { $0 != urls[k] })
                viewer.perform(.trash)
                viewer.perform(.undo)
                settles(viewer, ([urls[k]] + urls.filter { $0 != urls[k] }).map(\.lastPathComponent))
                openAndWait(viewer, [other], file: "o00.jpg")
                viewer.open(urls)
                if readFirst { usleep(150_000) }  // its listing waits for the main thread, which is here
                viewer.perform(.redo)
                settles(viewer, urls.filter { $0 != urls[k] }.map(\.lastPathComponent))
                XCTAssertEqual(listing(trash), [urls[k].lastPathComponent])
                viewer.perform(.batch(.picks, .trash))  // the set's names are known
                XCTAssertEqual(toastText(viewer)?.hasPrefix("Still"), false, toastText(viewer) ?? "")
                viewer.perform(.undo)
                settles(viewer, urls.map(\.lastPathComponent))
                viewer.window?.close()
            }
        }

        for (edited, endsFirst) in [(false, false), (true, false), (true, true)] {
            try startOver()
            let urls = writeSequence(5, width: 300, height: 200)
            try requireTags(urls[0])
            for i in [1, 3] { try FileOperations.write(FileOperations.flag("reject", in: FileOperations.Tags()), to: urls[i]) }
            let viewer = try makeViewer()
            viewer.confirm = { _, _, _ in true }
            openAndWait(viewer, urls)
            waitForTheTags(viewer)
            viewer.perform(.trashRejects)
            settles(viewer, ["img00.jpg", "img02.jpg", "img04.jpg"])
            viewer.perform(.undo)
            settles(viewer, urls.map(\.lastPathComponent))
            openAndWait(viewer, [other], file: "o00.jpg")
            if edited { writeImage(urls[3], width: 200, height: 100, gray: 0.9) }  // the redo leaves it alone
            // The first is in the Trash and the other still there when the files are listed, or the batch has ended.
            let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
            FileOperations.afterTrashing = { _ in
                reached.signal()
                if !endsFirst { _ = go.wait(timeout: .now() + 30) }
            }
            viewer.perform(.redo)
            XCTAssertEqual(reached.wait(timeout: .now() + 20), .success)
            usleep(150_000)  // the main thread hears of it once it is back, with the files' listing under way
            viewer.open(urls)
            let left = ["img00.jpg", "img02.jpg", "img04.jpg"], stays = ["img00.jpg", "img02.jpg", "img03.jpg", "img04.jpg"]
            asSoonAs({ !viewer.isListingPendingForTests }) { [self] in XCTAssertEqual(pairs(viewer), endsFirst ? stays : left) }
            FileOperations.afterTrashing = nil
            go.signal()
            settles(viewer, edited ? stays : left)
            viewer.window?.close()
        }
    }

    /// The folder is listed once more only after what changed its files: not for a mark, nor for what hands the photo out or
    /// does nothing (an undo and a redo with nothing left).
    func testOnlyWhatChangesFilesListsTheFolderAgain() throws {
        let jpeg = try writePair("A")
        try requireTags(jpeg)
        let viewer = try makeHoldingViewer()
        viewer.showSharePicker = { _, _, _ in }
        for (action, again) in [(Action.rate(3), 0), (.share, 0), (.undo, 0), (.redo, 0), (.exec("true"), 0)] {
            openAndWait(viewer, [other], file: "o00.jpg")
            spin(0.3)
            let held = openHeld(viewer, jpeg)
            viewer.perform(action)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, action.id)
            let before = viewer.rescanStats.compared
            held.land()
            settles(viewer, ["A.JPG + A.CR3 + A.xmp"])
            XCTAssertEqual(viewer.rescanStats.compared - before, again, action.id)
        }
    }

    /// A launch does not make the file actions to ask whether any runs.
    func testAnOpenMakesNoFileActions() throws {
        try writePair("A")
        for (url, synchronous) in [(folder!, true), (folder!, false), (folder.appendingPathComponent("A.JPG"), true)] {
            let viewer = try makeViewer()
            viewer.presentsSynchronously = synchronous
            viewer.open([url])
            // (What the lazy `fileActions` holds: "nil" until it is asked for.)
            let made = { Mirror(reflecting: viewer).children.first { $0.label?.hasSuffix("_fileActions") == true }.map { "\($0.value)" } }
            XCTAssertEqual(made(), "nil", "\(url.lastPathComponent) \(synchronous)")
            asSoonAs({ !viewer.isListingPendingForTests }) { XCTAssertEqual(made(), "nil", url.lastPathComponent) }
            viewer.window?.close()
        }
    }

    /// A pair is on its way out as its folder is opened again, and the listing has its RAW alone: the folder is listed once
    /// more when the pair has gone, whether that is before the listing shows or right after.
    func testAPairOnItsWayOutWhenItsFolderIsOpenedLeavesNothingBehind() throws {
        for landsFirst in [true, false] {
            let what = "listing first: \(landsFirst)"
            let keep = root.appendingPathComponent("keep-\(landsFirst)", isDirectory: true)
            let jpegs = try ["A", "B"].map { try writePair($0) }
            let viewer = try makeHoldingViewer()
            openAndWait(viewer, [jpegs[0]])
            let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
            FileOperations.movesByCopying = true
            FileOperations.afterCopyingForMove = { source in
                guard source.lastPathComponent == "A.CR3" else { return }
                reached.signal()
                _ = go.wait(timeout: .now() + 30)
            }
            viewer.perform(.move(keep.path))
            XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success }, what)
            openAndWait(viewer, [other], file: "o00.jpg")
            let held = openHeld(viewer, jpegs[1])
            let isGone = { self.listing(keep).filter { !$0.hasPrefix(".") }.count == 3 && !self.listing().contains { $0.hasPrefix("A") } }
            // The main queue gets the two results in this order: it waits here, as on a busy Mac.
            func finishMove() {
                go.signal()
                for _ in 0..<2_000 where !isGone() { usleep(5_000) }
                usleep(100_000)
            }
            if landsFirst {
                held.land()
                usleep(200_000)
                finishMove()
            } else {
                finishMove()
                held.land()
            }
            XCTAssertTrue(isGone(), "\(what): \(listing())")
            settles(viewer, ["B.JPG + B.CR3 + B.xmp"])
            FileOperations.movesByCopying = false
            FileOperations.afterCopyingForMove = nil
            viewer.window?.close()
        }
    }

    /// The sidecar a rating makes while the folder is listed goes along to the Trash afterwards.
    func testASidecarMadeMeanwhileGoesAlong() throws {
        let raw = folder.appendingPathComponent("R.NEF")
        writeImage(raw, width: 600, height: 400, gray: 0.4)
        try requireTags(raw)
        let viewer = try makeHoldingViewer(toml: "[general]\npair_raw_jpeg = false\n[rating]\nxmp = true\n")
        let held = openHeld(viewer, raw)
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing() == ["R.NEF", "R.xmp"] }, "\(listing())")
        land(held, viewer) { [self] in  // read before it was made
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), Self.waits)
            XCTAssertEqual(listing(), ["R.NEF", "R.xmp"])
        }
        settles(viewer, ["R.NEF + R.xmp"])
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(listing(trash), ["R.NEF", "R.xmp"])
    }
}
