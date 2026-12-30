import XCTest
@testable import PeekabooCore

/// An undo or a redo whose card is out fails and says so, and keeps its change for when that is back (#216): one rule for
/// moves, copies, the Trash, renames and tags. Another card in its place is not taken for it. A folder or a file that is gone
/// from a disk that is there keeps nothing.
final class UndoAwayTests: XCTestCase {
    private var root: URL!
    private var shoot: URL!
    private var keep: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-away-\(UUID().uuidString)").resolvingSymlinksInPath()
        shoot = root.appendingPathComponent("shoot", isDirectory: true)
        keep = root.appendingPathComponent("keep", isDirectory: true)
        for folder in [shoot!, keep!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        FileOperations.mounts = root.path + "/volumes/"
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FileOperations.mounts = "/Volumes/"
        FileOperations.disksAreNoted = .soon
        try? fm.removeItem(at: root)
    }

    private func listing(_ folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func write(_ names: [String], in folder: URL) throws -> [URL] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.map { name in
            let url = folder.appendingPathComponent(name, isDirectory: false)
            try Data("bytes of \(name)".utf8).write(to: url)
            try fm.setAttributes([.creationDate: Self.taken, .modificationDate: Self.taken], ofItemAtPath: url.path)
            return url
        }
    }

    private static let taken = Date(timeIntervalSince1970: 1_724_155_000)

    private enum Kind: CaseIterable { case trash, move, copy, rename, tag }

    /// `kind` done to one photo or to a batch of two in `from`, on a stack of its own; `to`: where a move or a copy goes.
    private struct Work {
        let kind: Kind, count: Int, from: URL, to: URL
        let ops = FileOperations()
        var name: String { "\(kind) of \(count) from \(from.lastPathComponent) to \(to.lastPathComponent)" }
        var files: [String] { count == 1 ? ["a.JPG"] : ["a.JPG", "b.JPG"] }
        /// The name that its first file has while it is done.
        var changed: String { kind == .rename ? count == 1 ? "W.JPG" : "W-0.JPG" : "a.JPG" }
    }

    private static func works(_ from: URL, _ to: URL, _ kinds: [Kind] = Kind.allCases) -> [Work] {
        kinds.flatMap { kind in (kind == .tag ? [1] : [1, 2]).map { count in
            // A folder for each, so that they stay out of each other's way.
            Work(kind: kind, count: count, from: from.appendingPathComponent("\(kind)-\(count)-\(to.lastPathComponent)", isDirectory: true),
                 to: to.appendingPathComponent("\(kind)-\(count)-\(from.lastPathComponent)", isDirectory: true))
        } }
    }

    private func change(_ work: Work) throws {
        let ops = work.ops, urls = work.files.map { work.from.appendingPathComponent($0, isDirectory: false) }
        ops.trashesUndoneCopies = false
        guard work.count > 1 else {
            switch work.kind {
            case .trash: try ops.trash(urls[0])
            case .move: try ops.move(urls[0], toFolder: work.to)
            case .copy: try ops.copy(urls[0], toFolder: work.to)
            case .rename: ops.record(try FileOperations.rename(.init(url: urls[0], name: "W.JPG")))
            case .tag: try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: urls[0])
            }
            return
        }
        let batch: FileOperations.Batch
        switch work.kind {
        case .trash: batch = FileOperations.trashAll(urls)
        case .move: batch = FileOperations.moveAll(urls, toFolder: { _ in work.to })
        case .copy: batch = FileOperations.copyAll(urls, toFolder: work.to).batch
        case .rename: batch = FileOperations.renameAll(urls.enumerated().map { .init(url: $1, name: "W-\($0).JPG") })
        case .tag: return XCTFail("no batch of tags")
        }
        XCTAssertEqual(batch.failures, [], work.name)
        ops.record(batch)
    }

    /// Everything there is to see where `work` was done: names, tags and bytes.
    private func state(_ work: Work) -> [String] { state(of: [work.from, work.to]) }

    private func state(of folders: [URL]) -> [String] {
        folders.flatMap { folder in
            listing(folder).map { name in
                let url = folder.appendingPathComponent(name)
                return "\(folder.lastPathComponent)/\(name) \(FileOperations.tags(of: url).names) "
                    + ((try? String(contentsOf: url, encoding: .utf8)) ?? "-")
            }
        }
    }

    /// Its undo, or its redo, fails with `text`, and the change stays where it was.
    private func assertKept(_ work: Work, undo: Bool, _ text: String, line: UInt = #line) {
        let ops = work.ops, undoStack = ops.undoStack, redoStack = ops.redoStack
        XCTAssertThrowsError(try undo ? ops.undo() : ops.redo(), work.name, line: line) {
            XCTAssertEqual("\($0)", text, work.name, line: line)
        }
        XCTAssertEqual(ops.undoStack, undoStack, work.name, line: line)
        XCTAssertEqual(ops.redoStack, redoStack, work.name, line: line)
    }

    /// The card is taken out and put in again before the undo and before the redo: meanwhile each is refused, however often it
    /// is tried, and then it is made, though the card has another device number by then (another disk came first and took
    /// its). On the card, to it and from it. Also when the card is out before its disk was noted (#281).
    func testAnUndoWaitsForTheCard() throws {
        let first = try TestVolume("ExFAT", in: root, name: "first", for: self)
        first.detach()
        for (format, noted) in [("APFS", FileOperations.DiskNotes.atOnce), ("ExFAT", .late)] {
            FileOperations.disksAreNoted = noted
            let card = try TestVolume(format, in: root, name: format, for: self)
            let dcim = card.mountPoint.appendingPathComponent("DCIM", isDirectory: true)
            let selects = card.mountPoint.appendingPathComponent("selects", isDirectory: true)
            let works = Self.works(dcim, selects) + Self.works(dcim, keep, [.move, .copy])
                + Self.works(shoot, selects, [.move, .copy])
            for work in works { _ = try write(work.files, in: work.from) }
            let before = works.map(state)
            for work in works { try change(work) }
            let after = works.map(state)
            for (i, work) in works.enumerated() { XCTAssertNotEqual(after[i], before[i], work.name) }
            /// Undoing a copy made from the card needs only the copy.
            func needsCard(_ work: Work) -> Bool { work.kind != .copy || !work.to.path.hasPrefix(keep.path) }

            card.detach()
            for work in works where needsCard(work) {
                for _ in 1...2 { assertKept(work, undo: true, "\(work.changed): the disk \(format) is not connected") }
            }
            for work in works where !needsCard(work) { XCTAssertNotNil(try work.ops.undo(), work.name) }
            XCTAssertEqual(listing(card.mountPoint), [], "nothing was made where the card was")
            try first.attach()
            try card.attach()
            for (i, work) in works.enumerated() where needsCard(work) {
                XCTAssertEqual(state(work), after[i], work.name)
                XCTAssertNotNil(try work.ops.undo(), work.name)
            }
            XCTAssertEqual(works.map(state), before)

            card.detach()
            for work in works { assertKept(work, undo: false, "a.JPG: the disk \(format) is not connected") }
            XCTAssertEqual(listing(card.mountPoint), [])
            try card.attach()
            for work in works { XCTAssertNotNil(try work.ops.redo(), work.name) }
            XCTAssertEqual(works.map(state), after)
            for work in works { XCTAssertNotNil(try work.ops.undo(), work.name) }
            XCTAssertEqual(works.map(state), before)
            first.detach()
        }
    }

    /// A card that is out right after a change, before its disk was noted (#281): every undo and redo waits for it as well, and no
    /// folder is made where it was. (The card is a folder here, which is taken away with all that is in it. A batch and a rename
    /// note their disk themselves, while it is there: `testACardPulledHalfwayIsKnown`.)
    func testACardPulledRightAfterAChange() throws {
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        FileOperations.disksAreNoted = .late
        let card = root.appendingPathComponent("volumes/EOS", isDirectory: true), pocket = root.appendingPathComponent("pocket", isDirectory: true)
        let dcim = card.appendingPathComponent("DCIM", isDirectory: true), selects = card.appendingPathComponent("selects", isDirectory: true)
        let works = Self.works(dcim, selects) + Self.works(dcim, keep, [.move]) + Self.works(shoot, selects, [.move, .copy])
        for work in works where work.count == 1 && work.kind != .rename {
            func withoutTheCard(_ undo: Bool, _ file: String, line: UInt = #line) throws {
                try fm.moveItem(at: card, to: pocket)
                for _ in 1...2 { assertKept(work, undo: undo, "\(file): the disk EOS is not connected", line: line) }
                XCTAssertFalse(fm.fileExists(atPath: card.path), "\(work.name): nothing is made where the card was", line: line)
                try fm.moveItem(at: pocket, to: card)
            }
            _ = try write(work.files, in: work.from)
            try fm.createDirectory(at: card, withIntermediateDirectories: true)
            let before = state(work)
            try change(work)
            let after = state(work)
            try withoutTheCard(true, work.changed)
            XCTAssertNotNil(try work.ops.undo(), work.name)
            XCTAssertEqual(state(work), before, work.name)
            try withoutTheCard(false, "a.JPG")
            XCTAssertNotNil(try work.ops.redo(), work.name)
            XCTAssertEqual(state(work), after, work.name)
        }
    }

    /// What is below `/Volumes` need be no disk: a plain folder and a link to one there are folders as any other, and a share can
    /// be mounted some folders below. There every undo and redo is made, one that finds no file is dropped, and a
    /// disk is missed, and told from another one, where it was mounted.
    func testOnlyWhatWasMountedIsADisk() throws {
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        let volumes = root.appendingPathComponent("volumes", isDirectory: true)
        try fm.createDirectory(at: volumes, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: volumes.appendingPathComponent("Photos"), withDestinationURL: shoot)
        for place in ["Group", "Group/share", "Photos"] {
            let folder = volumes.appendingPathComponent(place, isDirectory: true)
            for work in Self.works(folder.appendingPathComponent("shoot", isDirectory: true),
                                   folder.appendingPathComponent("keep", isDirectory: true)) {
                _ = try write(work.files, in: work.from)
                let before = state(work)
                try change(work)
                let after = state(work)
                XCTAssertNotNil(try work.ops.undo(), "\(place): \(work.name)")
                XCTAssertEqual(state(work), before, "\(place): \(work.name)")
                XCTAssertNotNil(try work.ops.redo(), "\(place): \(work.name)")
                XCTAssertEqual(state(work), after, "\(place): \(work.name)")
            }
            let ops = FileOperations(), photo = try write(["a.JPG"], in: folder)[0]
            try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: photo)
            try fm.removeItem(at: photo)
            XCTAssertThrowsError(try ops.undo(), place) { XCTAssertEqual("\($0)", "a.JPG is no longer there") }
            XCTAssertEqual(ops.undoStack.count, 0, place)
        }

        var cards: [TestVolume] = [], works: [[Work]] = []
        for _ in 1...2 {
            let card = try TestVolume("ExFAT", in: root, name: "nas/photos", for: self)
            let own = Self.works(card.mountPoint.appendingPathComponent("shoot", isDirectory: true),
                                 card.mountPoint.appendingPathComponent("keep", isDirectory: true))
            for work in own { _ = try write(work.files, in: work.from) }
            card.detach()
            cards.append(card)
            works.append(own)
        }
        try cards[0].attach()
        for work in works[0] { try change(work) }
        for work in works[0] { XCTAssertNotNil(try work.ops.undo(), work.name) }
        for work in works[0] { XCTAssertNotNil(try work.ops.redo(), work.name) }
        cards[0].detach()
        for work in works[0] { assertKept(work, undo: true, "\(work.changed): the disk photos is not connected") }
        try cards[1].attach()
        for work in works[1] { try change(work) }
        for work in works[0] { assertKept(work, undo: true, "\(work.changed): the disk photos that is connected is another one") }
        cards[1].detach()
        try cards[0].attach()
        for work in works[0] { XCTAssertNotNil(try work.ops.undo(), work.name) }
    }

    /// A card that is pulled while a batch of its photos is undone, or a photo: what was not done yet stays for when it is back,
    /// though the folder it was mounted at is there without them.
    func testACardPulledDuringAnUndoKeepsTheRest() throws {
        defer { FileOperations.beforeTagging = nil; FileOperations.beforeRenaming = nil }
        let card = try TestVolume("APFS", in: root, name: "EOS", for: self), folder = card.mountPoint
        let ops = FileOperations(), names = (1...4).map { "\($0).JPG" }
        ops.record(FileOperations.renameAll(try write(names, in: folder).map { .init(url: $0, name: "W-\($0.lastPathComponent)") }))
        try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: folder.appendingPathComponent("W-1.JPG"))

        FileOperations.beforeTagging = { _ in card.detach() }
        XCTAssertThrowsError(try ops.undo()) { XCTAssertEqual("\($0)", "W-1.JPG: the disk EOS is not connected") }
        XCTAssertEqual(ops.undoStack.count, 2)
        FileOperations.beforeTagging = nil
        try card.attach()
        XCTAssertNotNil(try ops.undo())

        FileOperations.beforeRenaming = { url, _ in if url.lastPathComponent == "W-3.JPG" { card.detach() } }
        let slow = try XCTUnwrap(ops.takeSlowUndo()), done = FileOperations.perform(slow)
        XCTAssertEqual(done.failures, [1, 2, 3].map { "W-\($0).JPG: the disk EOS is not connected" })
        try ops.finish(slow, with: done)
        XCTAssertEqual(ops.undoStack.count, 1, "the three left")
        FileOperations.beforeRenaming = nil
        XCTAssertEqual(listing(folder), [])
        try card.attach()
        XCTAssertEqual(listing(folder), ["4.JPG", "W-1.JPG", "W-2.JPG", "W-3.JPG"])
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(folder), names)
    }

    /// A file is the one it was under another device number, not with another ID, size or date.
    func testAStampHasNoDeviceNumber() throws {
        let url = try write(["a.JPG"], in: shoot)[0]
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        func stamp(_ change: (inout stat) -> Void) -> FileOperations.Stamp {
            var other = st
            change(&other)
            return FileOperations.Stamp(other)
        }
        let own = FileOperations.Stamp(st)
        XCTAssertEqual(own, stamp { $0.st_dev += 1 })
        XCTAssertFalse(own.isSameItem(as: stamp { $0.st_dev += 1 }), "two files on two disks, for a move that is under way")
        for other in [stamp { $0.st_ino += 1 }, stamp { $0.st_size += 1 }, stamp { $0.st_mtimespec.tv_nsec += 1 }] {
            XCTAssertNotEqual(own, other)
        }
    }

    /// Two cards of the same photos: the same names, sizes, dates and file IDs at the same place. The undo of what was done on
    /// one leaves the other alone, and is made when the right one is back.
    func testAnUndoLeavesAnotherCardAlone() throws {
        FileOperations.disksAreNoted = .atOnce  // (before the card is taken out, however busy the Mac)
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        var cards: [TestVolume] = [], ids: [[UInt64]] = [], works: [[Work]] = []
        for _ in 1...2 {
            let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self)
            let dcim = card.mountPoint.appendingPathComponent("DCIM", isDirectory: true)
            let own = Self.works(dcim, card.mountPoint.appendingPathComponent("selects", isDirectory: true))
                + Self.works(dcim, keep, [.move])
            ids.append(try own.flatMap { try write($0.files, in: $0.from) }.map { FileOperations.imageFile(at: $0).fileID })
            card.detach()
            cards.append(card)
            works.append(own)
        }
        XCTAssertEqual(ids[0], ids[1], "the same file IDs")

        try cards[0].attach()
        let before = works[0].map(state)
        for work in works[0] { try change(work) }
        // A batch of copies that was recorded while another batch renamed the photos it copied.
        let late = FileOperations(), folder = cards[0].mountPoint.appendingPathComponent("late", isDirectory: true)
        let photos = try write(["a.JPG", "b.JPG"], in: folder)
        let renaming = late.begin()
        late.record(FileOperations.copyAll(photos, toFolder: folder.appendingPathComponent("copies", isDirectory: true)).batch)
        late.record(FileOperations.renameAll(photos.map { .init(url: $0, name: "L-\($0.lastPathComponent)") }), at: renaming)
        let after = works[0].map(state)
        cards[0].detach()
        // The other card as the change left the first: what an undo looks for is there.
        try cards[1].attach()
        for work in works[1] where !work.to.path.hasPrefix(keep.path) { try change(work) }
        let onCard = works[1].flatMap { [$0.from, $0.to] }.filter { $0.path.hasPrefix(cards[1].mountPoint.path) }
        let other = state(of: onCard)
        for work in works[0] { assertKept(work, undo: true, "\(work.changed): the disk EOS that is connected is another one") }
        XCTAssertThrowsError(try late.undo()) { XCTAssertEqual("\($0)", "a.JPG: the disk EOS that is connected is another one") }
        XCTAssertEqual(state(of: onCard), other, "the other card is as it was")
        cards[1].detach()
        try cards[0].attach()
        XCTAssertEqual(works[0].map(state), after)
        for work in works[0] { XCTAssertNotNil(try work.ops.undo(), work.name) }
        XCTAssertEqual(works[0].map(state), before)
        cards[0].detach()
        // And its redo.
        try cards[1].attach()
        for work in works[0] { assertKept(work, undo: false, "a.JPG: the disk EOS that is connected is another one") }
        XCTAssertEqual(state(of: onCard), other)
    }

    /// A card that is pulled in the middle of a change (#283), between two photos of a batch or two files of a pair: the undo of
    /// what was done waits for that card, and leaves another one alone that has the same photos.
    func testACardPulledHalfwayIsKnown() throws {
        FileOperations.disksAreNoted = .late  // (only what the change notes itself is in time)
        defer { (FileOperations.whileCopying, FileOperations.afterRenaming) = (nil, nil) }
        let ops = FileOperations(), photos = ["a.JPG", "b.JPG", "c.JPG"], pair = ["a.JPG", "a.CR3"]
        /// `work(files, pull)` is done to `files` and pulls the card halfway; `first`: the file that its undo is refused for.
        struct Case { let name: String, files: [String], first: String, work: (_ files: [URL], _ pull: @escaping () -> Void) throws -> Void }
        func pullsOnceRenamed(_ pull: @escaping () -> Void) {
            FileOperations.afterRenaming = { _, name in if name == "W.JPG" { pull() } }
        }
        let cases = [
            Case(name: "photos moved", files: photos, first: "a.JPG") { files, pull in
                ops.record(FileOperations.moveAll(files, toFolder: { _ in self.keep }, progress: { if $0 == 2 { pull() } }))
            },
            Case(name: "photos marked", files: photos, first: "a.JPG") { files, pull in
                ops.record(FileOperations.tagAll(files.map(FileOperations.imageFile), progress: { if $0 == 2 { pull() } }) { _ in
                    FileOperations.Tags(names: ["Pick"])
                })
            },
            Case(name: "pairs renamed", files: pair, first: "W.JPG") { files, pull in
                pullsOnceRenamed(pull)
                ops.record(FileOperations.renameAll([.init(url: files[0], name: "W.JPG", companions: [files[1]])]))
            },
            Case(name: "a pair renamed", files: pair, first: "W.JPG") { files, pull in
                pullsOnceRenamed(pull)
                ops.record(try FileOperations.rename(.init(url: files[0], name: "W.JPG", companions: [files[1]])))
            },
            Case(name: "a pair moved", files: pair, first: "a.JPG") { files, pull in
                FileOperations.whileCopying = { if $0.lastPathComponent == "a.CR3" { pull() } }
                ops.record(try FileOperations.transfer(files[0], companions: [files[1]], toFolder: self.keep, copy: false))
            },
        ]
        var cards: [TestVolume] = []
        for _ in 1...2 {
            let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self)
            for one in cases { _ = try write(one.files, in: card.mountPoint.appendingPathComponent("DCIM/\(one.name)", isDirectory: true)) }
            card.detach()
            cards.append(card)
        }
        for one in cases {
            func assertWaits(_ why: String, line: UInt = #line) {
                XCTAssertThrowsError(try ops.undo(), one.name, line: line) {
                    XCTAssertEqual("\($0)", "\(one.first): the disk EOS \(why)", one.name, line: line)
                }
                XCTAssertEqual(ops.undoStack.count, 1, one.name, line: line)
            }
            let folder = cards[0].mountPoint.appendingPathComponent("DCIM/\(one.name)", isDirectory: true)
            try cards[0].attach()
            let before = state(of: [folder])
            try one.work(one.files.map { folder.appendingPathComponent($0, isDirectory: false) }) { cards[0].detach() }
            (FileOperations.whileCopying, FileOperations.afterRenaming) = (nil, nil)
            XCTAssertFalse(fm.fileExists(atPath: folder.path), "\(one.name): the card is out")
            assertWaits("is not connected")
            try cards[1].attach()
            assertWaits("that is connected is another one")
            XCTAssertEqual(state(of: [folder]), before, "\(one.name): the other card is as it was")
            cards[1].detach()
            try cards[0].attach()
            XCTAssertNotNil(try ops.undo(), one.name)
            XCTAssertEqual(state(of: [folder]), before, one.name)
            XCTAssertEqual(ops.undoStack.count, 0, one.name)
            cards[0].detach()
        }
    }

    /// The change on top of a stack undone or redone, as the app does it, and what it told.
    private func again(_ ops: FileOperations, undo: Bool) -> [String] {
        guard let slow = undo ? ops.takeSlowUndo() : ops.takeSlowRedo() else {
            XCTAssertNotNil(try undo ? ops.undo() : ops.redo())
            return []
        }
        let done = FileOperations.perform(slow)
        do {
            try ops.finish(slow, with: done)
            return done.failures
        } catch {
            return done.failures + ["\(error)"]
        }
    }

    /// Pairs in `from`: a JPEG, its RAW and its sidecar for each stem, all of different sizes, as exFAT gives a new file the ID
    /// of one that is gone.
    private func writePairs(_ stems: [String], in from: URL) throws -> [ImageFile] {
        for (i, url) in try write(stems.flatMap { ["\($0).JPG", "\($0).CR3", "\($0).xmp"] }, in: from).enumerated() {
            try Data("\(url.lastPathComponent) \(String(repeating: "x", count: i))".utf8).write(to: url)
            try fm.setAttributes([.creationDate: Self.taken, .modificationDate: Self.taken], ofItemAtPath: url.path)
        }
        return try FolderScanner.scan(from)
    }

    /// A card that is pulled while the RAW of a pair is copied back from it: the JPEG is back, and the next undo, once the card
    /// is there again, brings the RAW and the sidecar to it, under the stem it got. Not the sidecar that lay beside them.
    func testACardPulledHalfwayThroughAPairKeepsItsRAW() throws {
        defer { FileOperations.whileCopying = nil }
        for (batch, other) in [(false, false), (true, false), (false, true), (true, true)] {
            let why = "\(batch ? "batch" : "one photo")\(other ? " beside another shot" : "")"
            let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self), ops = FileOperations()
            let from = root.appendingPathComponent("from \(why)", isDirectory: true)
            let selects = card.mountPoint.appendingPathComponent("selects", isDirectory: true)
            let photos = try writePairs(batch ? ["1", "2", "3"] : ["3"], in: from)
            _ = try write(["3.CR3.xmp"], in: selects)
            if batch {
                let moved = FileOperations.moveAll(photos.map(\.url), companions: photos.map(\.companionURLs), toFolder: { _ in selects })
                XCTAssertEqual(moved.failures, [], why)
                ops.record(moved)
            } else {
                ops.record(try FileOperations.transfer(photos[0].url, companions: photos[0].companionURLs, toFolder: selects, copy: false))
            }
            func files(_ stems: [String]) -> [String] { stems.flatMap { ["\($0).CR3", "\($0).JPG", "\($0).xmp"] } }
            let rest = batch ? ["1", "2"] : [], stem = other ? "3 2" : "3"
            XCTAssertEqual(listing(selects), (files(rest + ["3"]) + ["3.CR3.xmp"]).sorted(), why)
            if other { _ = try write(["3.JPG"], in: from) }

            FileOperations.whileCopying = { if $0.lastPathComponent == "3.CR3" { card.detach() } }
            XCTAssertEqual(again(ops, undo: true).sorted(), (rest.map { "\($0).JPG" } + ["3.CR3", "3.xmp"])
                .map { "\($0): the disk EOS is not connected" }, why)
            FileOperations.whileCopying = nil
            XCTAssertEqual(listing(from), other ? ["3 2.JPG", "3.JPG"] : ["3.JPG"], why)
            XCTAssertEqual(ops.undoStack.count, 1, why)
            XCTAssertEqual(again(ops, undo: true).first, "\(batch ? "1.JPG" : "3.CR3"): the disk EOS is not connected", why)
            XCTAssertEqual(ops.undoStack.count, 1, why)

            try card.attach()
            XCTAssertEqual(again(ops, undo: true), [], why)
            XCTAssertEqual(ops.undoStack.count, 0, why)
            XCTAssertEqual(listing(selects), ["3.CR3.xmp"], why)
            let back = (files(rest + [stem]) + (other ? ["3.JPG"] : [])).sorted()
            XCTAssertEqual(listing(from), back, why)
            XCTAssertEqual((try? String(contentsOf: from.appendingPathComponent("\(stem).CR3"), encoding: .utf8))?.prefix(6), "3.CR3 ", why)
            // The photo goes there whole again, and the others of its batch after it.
            XCTAssertEqual(ops.redoStack.count, batch ? 2 : 1, why)
            for _ in ops.redoStack { XCTAssertEqual(again(ops, undo: false), [], why) }
            XCTAssertEqual(listing(selects), (files(rest + [stem]) + ["3.CR3.xmp"]).sorted(), why)
            for _ in ops.undoStack { XCTAssertEqual(again(ops, undo: true), [], why) }
            XCTAssertEqual(listing(from), back, why)
            card.detach()
        }
    }

    /// What came back in two undos, or in three, as the card was pulled is one photo again (#215): one redo takes it whole, under
    /// the stem that is free for all of it beside another shot's JPEG, with a sidecar that was edited since, and one undo
    /// brings it back. In a batch too, whether others of it came back before or wait with the rest.
    func testAPhotoThatCameBackInPartsIsRedoneWhole() throws {
        defer { FileOperations.whileCopying = nil }
        let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self)
        // Undone from the last to the first: 1 waits with the rest of 2, 3 is back before it.
        for (copy, stems, cuts) in [(false, ["2"], ["CR3", "xmp"]), (false, ["1", "2"], ["CR3"]), (false, ["2", "3"], ["xmp"]),
                                    (true, ["2"], ["CR3", "xmp"]), (true, ["2", "3"], ["CR3"])] {
            let why = "\(copy ? "copy" : "move") of \(stems) cut at \(cuts)", ops = FileOperations()
            let from = root.appendingPathComponent("from \(why)", isDirectory: true)
            let photos = try writePairs(stems, in: from), home = listing(from)
            _ = try write(["2.JPG"], in: card.mountPoint)
            if stems.count > 1 {
                let urls = photos.map(\.url), companions = photos.map(\.companionURLs), to = card.mountPoint
                ops.record(copy ? FileOperations.copyAll(urls, companions: companions, toFolder: to).batch
                           : FileOperations.moveAll(urls, companions: companions, toFolder: { _ in to }))
            } else {
                ops.record(try FileOperations.transfer(photos[0].url, companions: photos[0].companionURLs, toFolder: card.mountPoint, copy: copy))
            }
            let there = (["2.JPG"] + stems.flatMap { stem in ["CR3", "JPG", "xmp"].map { "\(stem == "2" ? "2 2" : stem).\($0)" } }).sorted()
            XCTAssertEqual(listing(card.mountPoint), there, why)

            for cut in cuts {
                FileOperations.whileCopying = { if $0.lastPathComponent == "2 2.\(cut)" { card.detach() } }
                ops.trashCopy = { url in
                    try self.fm.removeItem(at: url)
                    if url.lastPathComponent == (cut == "CR3" ? "2 2.JPG" : "2 2.CR3") { card.detach() }
                }
                XCTAssertFalse(again(ops, undo: true).isEmpty, why)
                try card.attach()
            }
            FileOperations.whileCopying = nil
            ops.trashCopy = { try self.fm.removeItem(at: $0) }
            XCTAssertEqual(again(ops, undo: true), [], why)
            XCTAssertEqual(listing(from), home, why)
            XCTAssertEqual(listing(card.mountPoint), ["2.JPG"], why)

            try Data("a rating".utf8).write(to: from.appendingPathComponent("2.xmp"))
            XCTAssertEqual(ops.redoStack.count, stems[0] == "1" ? 2 : 1, why)
            for _ in ops.redoStack { XCTAssertEqual(again(ops, undo: false), [], why) }
            XCTAssertEqual(listing(card.mountPoint), there, why)
            XCTAssertEqual(try? String(contentsOf: card.mountPoint.appendingPathComponent("2 2.xmp"), encoding: .utf8), "a rating", why)
            for _ in ops.undoStack { XCTAssertEqual(again(ops, undo: true), [], why) }
            XCTAssertEqual(listing(from), home, why)
            XCTAssertEqual(listing(card.mountPoint), ["2.JPG"], why)
        }
    }

    /// The change that the undo of a rest gives back is the photo's, for the viewer to show. When the photo's can no longer be redone,
    /// though one like it may be, or when the RAW comes back under another name than its photo's, it is a change of its own. To the
    /// copy that made them they stay its files, redone and undone whole too.
    func testTheUndoOfARestIsThePhotos() throws {
        defer { FileOperations.whileCopying = nil }
        let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self)
        for since in ["", "moved elsewhere and back", "another RAW"] {
            let ops = FileOperations()
            ops.trashesUndoneCopies = false
            let from = root.appendingPathComponent("from \(since)", isDirectory: true), first = try writePairs(["1"], in: shoot)[0]
            ops.record(try FileOperations.transfer(first.url, companions: first.companionURLs, toFolder: from, copy: true))
            let photo = try FolderScanner.scan(from)[0]
            ops.record(try FileOperations.transfer(photo.url, companions: photo.companionURLs, toFolder: card.mountPoint, copy: false))
            FileOperations.whileCopying = { if $0.lastPathComponent == "1.CR3" { card.detach() } }
            XCTAssertEqual(again(ops, undo: true).count, 2, since)
            FileOperations.whileCopying = nil
            try card.attach()
            switch since {
            case "": break
            case "another RAW": _ = try write(["1.CR3"], in: from)
            default:
                try ops.move(photo.url, toFolder: keep)
                XCTAssertNotNil(try ops.undo(), since)
            }
            guard case .moved(let url, _)? = try ops.undo() else { return XCTFail("no move: \(since)") }
            XCTAssertEqual(url.lastPathComponent, ["": "1.JPG", "another RAW": "1 2.CR3"][since] ?? "1.CR3", since)
            XCTAssertEqual(ops.redoStack.count, since.isEmpty ? 1 : 2, since)
            XCTAssertEqual(listing(from), since == "another RAW" ? ["1 2.CR3", "1 2.xmp", "1.CR3", "1.JPG"] : ["1.CR3", "1.JPG", "1.xmp"], since)
            guard since.isEmpty else { continue }
            for undo in [false, true, true] { XCTAssertEqual(again(ops, undo: undo), []) }
            XCTAssertEqual(listing(from), [])
        }
    }

    /// A card that is pulled while the sidecar of a photo is copied back from it, and that is edited there before the next undo: it
    /// comes back to the photo, but to the copy before the move it is no longer the file that copy made, and that undo
    /// leaves it.
    func testAnEditedSidecarThatComesBackLastStays() throws {
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        defer { FileOperations.whileCopying = nil }
        let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self)
        for raw in [false, true] {
            let ops = FileOperations()
            let photo = try writePairs(["1"], in: root.appendingPathComponent("from \(raw)", isDirectory: true))[0]
            let own = photo.companionURLs.filter { raw || $0.pathExtension == "xmp" }
            ops.record(try FileOperations.transfer(photo.url, companions: own, toFolder: keep, copy: true))
            let copies = ([photo.url] + own).map { keep.appendingPathComponent($0.lastPathComponent, isDirectory: false) }
            ops.record(try FileOperations.transfer(copies[0], companions: Array(copies.dropFirst()), toFolder: card.mountPoint, copy: false))
            FileOperations.whileCopying = { if $0.lastPathComponent == "1.xmp" { card.detach() } }
            XCTAssertEqual(again(ops, undo: true), ["1.xmp: the disk EOS is not connected"])
            FileOperations.whileCopying = nil
            try card.attach()
            try Data("hours of work".utf8).write(to: card.mountPoint.appendingPathComponent("1.xmp"))
            XCTAssertEqual(again(ops, undo: true), [])
            XCTAssertEqual(listing(keep), raw ? ["1.CR3", "1.JPG", "1.xmp"] : ["1.JPG", "1.xmp"])
            XCTAssertEqual(again(ops, undo: true), ["1.xmp was replaced or edited since it was copied: left as it is"])
            XCTAssertEqual(listing(keep), ["1.xmp"])
            XCTAssertEqual(try? String(contentsOf: keep.appendingPathComponent("1.xmp"), encoding: .utf8), "hours of work")
            try fm.removeItem(at: keep)
        }
    }

    /// A card that is pulled while the RAW of a pair goes there again: what is not there yet stays where it is, as the first time,
    /// and the undo brings the JPEG back beside it.
    func testARedoCutShortIsUndoneWhole() throws {
        defer { FileOperations.whileCopying = nil }
        for copy in [false, true] {
            let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self), ops = FileOperations()
            ops.trashesUndoneCopies = false
            let from = root.appendingPathComponent("from \(copy)", isDirectory: true), photo = try writePairs(["3"], in: from)[0]
            let pair = listing(from)
            ops.record(try FileOperations.transfer(photo.url, companions: photo.companionURLs, toFolder: card.mountPoint, copy: copy))
            XCTAssertEqual(again(ops, undo: true), [])
            // As /Volumes, where only the system makes folders.
            let volumes = card.mountPoint.deletingLastPathComponent().path
            FileOperations.whileCopying = {
                guard $0.lastPathComponent == "3.CR3" else { return }
                card.detach()
                rmdir(card.mountPoint.path)
                chmod(volumes, 0o555)
            }
            let told = again(ops, undo: false)
            FileOperations.whileCopying = nil
            chmod(volumes, 0o755)
            XCTAssertEqual(told.count, 2, "the RAW and the sidecar: \(told)")
            XCTAssertEqual(listing(from), copy ? pair : ["3.CR3", "3.xmp"])
            try fm.createDirectory(at: card.mountPoint, withIntermediateDirectories: true)
            try card.attach()
            XCTAssertEqual(listing(card.mountPoint), ["3.JPG"])
            XCTAssertEqual(again(ops, undo: true), [])
            XCTAssertEqual(listing(from), pair)
            XCTAssertEqual(listing(card.mountPoint), [])
            card.detach()
        }
    }

    /// A card that is pulled while the copies of a pair are put away: the RAW's, which cannot be found then, is not taken for
    /// one that is gone.
    func testACardPulledHalfwayThroughTheUndoOfACopyKeepsTheRest() throws {
        for batch in [false, true] {
            let card = try TestVolume("APFS", in: root, name: "EOS", for: self), ops = FileOperations()
            let from = root.appendingPathComponent("from \(batch)", isDirectory: true)
            let selects = card.mountPoint.appendingPathComponent("selects", isDirectory: true)
            let photos = try writePairs(batch ? ["1", "2"] : ["2"], in: from)
            if batch {
                ops.record(FileOperations.copyAll(photos.map(\.url), companions: photos.map(\.companionURLs), toFolder: selects).batch)
            } else {
                ops.record(try FileOperations.transfer(photos[0].url, companions: photos[0].companionURLs, toFolder: selects, copy: true))
            }
            ops.trashCopy = { url in
                try self.fm.removeItem(at: url)
                if url.lastPathComponent == "2.JPG" { card.detach() }
            }
            XCTAssertEqual(again(ops, undo: true).sorted(), ((batch ? ["1.JPG"] : []) + ["2.CR3", "2.xmp"])
                .map { "\($0): the disk EOS is not connected" })
            try card.attach()
            XCTAssertEqual(listing(selects), (batch ? ["1.CR3", "1.JPG", "1.xmp"] : []) + ["2.CR3", "2.xmp"])
            XCTAssertEqual(again(ops, undo: true), [])
            XCTAssertEqual(listing(selects), [])
            XCTAssertEqual(ops.undoStack.count, 0)
            card.detach()
        }
    }

    /// A card that is pulled while photos go back to it: no folder is made where it was, and those not back yet stay.
    func testNoFolderIsMadeWhereACardWas() throws {
        defer { FileOperations.whileCopying = nil }
        let card = try TestVolume("APFS", in: root, name: "EOS", for: self), ops = FileOperations()
        let dcim = card.mountPoint.appendingPathComponent("DCIM", isDirectory: true), names = ["1.JPG", "2.JPG", "3.JPG"]
        ops.record(FileOperations.moveAll(try write(names, in: dcim), toFolder: { _ in self.keep }))
        FileOperations.whileCopying = { if $0.lastPathComponent == "2.JPG" { card.detach() } }
        XCTAssertEqual(again(ops, undo: true), ["1.JPG", "2.JPG"].map { "\($0): the disk EOS is not connected" })
        FileOperations.whileCopying = nil
        XCTAssertEqual(listing(card.mountPoint), [])
        XCTAssertEqual(listing(keep), ["1.JPG", "2.JPG"])
        try card.attach()
        XCTAssertEqual(again(ops, undo: true), [])
        XCTAssertEqual(listing(dcim), names)
    }

    /// A card that is pulled once a file has been copied back whole, before the original is removed: the file is in both places,
    /// and no undo makes a second copy of it.
    func testACardPulledOnceAFileIsBackEndsItsUndo() throws {
        defer { FileOperations.afterCopyingForMove = nil }
        for pair in [false, true] {
            let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self), ops = FileOperations()
            let from = root.appendingPathComponent("from \(pair)", isDirectory: true), last = pair ? "1.CR3" : "1.JPG"
            let photo = try writePairs(["1"], in: from)[0]
            try fm.removeItem(at: from.appendingPathComponent("1.xmp"))
            ops.record(try FileOperations.transfer(photo.url, companions: pair ? [from.appendingPathComponent("1.CR3")] : [],
                                                   toFolder: card.mountPoint, copy: false))
            FileOperations.afterCopyingForMove = { if $0.lastPathComponent == last { card.detach() } }
            XCTAssertEqual(again(ops, undo: true), ["\(last) changed while it was being moved back: both versions kept"])
            FileOperations.afterCopyingForMove = nil
            XCTAssertEqual(listing(from), ["1.CR3", "1.JPG"])
            XCTAssertEqual(ops.undoStack.count, 0)
            try card.attach()
            XCTAssertEqual(listing(card.mountPoint), [last])
            card.detach()
        }
    }

    /// A folder that is gone while its disk is there keeps nothing: what was in it is gone, and the next undo reaches the change
    /// before. A folder closed to this user is as good as gone.
    func testAFolderThatIsGoneHoldsNoUndoUp() throws {
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        for (work, closed) in Self.works(shoot, keep).flatMap({ [($0, false), ($0, true)] }) {
            let why = "\(work.name)\(closed ? ", closed" : "")", ops = work.ops
            _ = try write(work.files, in: work.from)
            let first = try write(["first.JPG"], in: root.appendingPathComponent("first", isDirectory: true))[0]
            try ops.setTags(FileOperations.Tags(names: ["Pick"]), of: first)
            try change(work)
            let folder = work.kind == .move || work.kind == .copy ? work.to : work.from
            if closed { XCTAssertEqual(chmod(folder.path, 0), 0) } else { try fm.removeItem(at: folder) }
            switch work.kind {
            case .copy: XCTAssertNotNil(try ops.undo(), "\(why): no copy is left to put away")
            case .trash where !closed: XCTAssertNotNil(try ops.undo(), "\(why): back in a folder made anew")
            case .trash:
                XCTAssertThrowsError(try ops.undo(), why) { XCTAssertEqual("\($0)", "Cannot restore a.JPG: Permission denied", why) }
                XCTAssertEqual(ops.undoStack.count, 2, "\(why): it may be opened")
                XCTAssertEqual(chmod(folder.path, 0o755), 0)
                XCTAssertNotNil(try ops.undo(), why)
            case .move, .rename, .tag:
                XCTAssertThrowsError(try ops.undo(), why) {
                    XCTAssertTrue("\($0)".hasPrefix("\(work.changed) is no longer "), "\(why): \($0)")
                }
            }
            if closed { XCTAssertEqual(chmod(folder.path, 0o755), 0) }
            XCTAssertEqual(ops.undoStack.count, 1, why)
            XCTAssertNotNil(try ops.undo(), why)
            XCTAssertEqual(FileOperations.tags(of: first).names, [], "\(why): the change before it")
            try? fm.removeItem(at: folder)
        }
    }

    /// The folder that a photo was moved or trashed from is made anew when it is gone, on another disk too, and so is, by the
    /// redo, the one it went to. Also when it was gone before its disk was noted (#281), and by way of a link in `/Volumes`, as
    /// the startup disk has one.
    func testAnUndoMakesTheFolderAnew() throws {
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
        let card = try TestVolume("ExFAT", in: root, name: "EOS", for: self).mountPoint
        let inside = shoot.appendingPathComponent("a/b", isDirectory: true)
        let drive = root.appendingPathComponent("volumes/Macintosh HD", isDirectory: true)
        try fm.createSymbolicLink(at: drive, withDestinationURL: shoot)
        func works() -> [Work] {
            Self.works(inside, keep, [.trash, .move]) + Self.works(drive.appendingPathComponent("c/d", isDirectory: true), keep, [.trash, .move])
                + Self.works(card.appendingPathComponent("DCIM", isDirectory: true), keep, [.move])
        }
        for (work, noted) in works().map({ ($0, FileOperations.DiskNotes.soon) }) + works().map({ ($0, .late) }) {
            FileOperations.disksAreNoted = noted
            try? fm.removeItem(at: work.to)
            _ = try write(work.files, in: work.from)
            let before = state(work)
            try change(work)
            let after = state(work)
            try fm.removeItem(at: work.from.deletingLastPathComponent())
            XCTAssertNotNil(try work.ops.undo(), work.name)
            XCTAssertEqual(state(work), before, work.name)
            if work.kind == .move { try fm.removeItem(at: work.to) }
            XCTAssertNotNil(try work.ops.redo(), work.name)
            XCTAssertEqual(state(work), after, work.name)
        }
    }

    /// A file that is gone from a folder that is there does not come back: its change is dropped, as ever, and the next undo
    /// reaches the one before it.
    func testAnUndoOfAFileThatIsGoneIsDropped() throws {
        let trash = root.appendingPathComponent("trash", isDirectory: true)
        FileOperations.trashFolder = trash
        for work in Self.works(shoot, keep, [.trash, .move, .rename, .tag]) {
            let folder = work.kind == .trash ? trash : work.kind == .move ? work.to : work.from
            _ = try write(work.files, in: work.from)
            try change(work)
            for name in listing(folder) { try fm.removeItem(at: folder.appendingPathComponent(name)) }
            XCTAssertThrowsError(try work.ops.undo(), work.name) {
                XCTAssertTrue("\($0)".hasPrefix("\(work.changed) is no longer "), "\(work.name): \($0)")
            }
            XCTAssertEqual(work.ops.undoStack.count, 0, "\(work.name): dropped")
        }
    }
}
