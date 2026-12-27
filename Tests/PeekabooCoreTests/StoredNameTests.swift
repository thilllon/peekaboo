import XCTest
@testable import PeekabooCore

/// Names reach the disk letter for letter (#216): a file that keeps its name keeps its bytes, a new name is stored as given,
/// and an undo gives back the bytes the file had. Swift takes `é` and `e` + accent for equal, and every file URL holds the
/// latter, so these compare what `readdir` says, spelled out in ASCII.
final class StoredNameTests: XCTestCase {
    private var root: URL!
    private var shoot: URL!
    private var keep: URL!
    private var trash: URL!
    private let fm = FileManager.default

    /// Hangul and an accent, composed and decomposed: how Windows and the web write them, and how a file URL does.
    private static let stems = ["결혼식-001", "café"].flatMap {
        [$0.precomposedStringWithCanonicalMapping, $0.decomposedStringWithCanonicalMapping]
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-names-\(UUID().uuidString)").resolvingSymlinksInPath()
        (shoot, keep, trash) = (root.appendingPathComponent("shoot", isDirectory: true),
                                root.appendingPathComponent("keep", isDirectory: true),
                                root.appendingPathComponent("trash", isDirectory: true))
        for folder in [shoot!, keep!, trash!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        FileOperations.trashFolder = trash
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FileOperations.movesByCopying = false
        FileOperations.beforeRenaming = nil
        try? fm.removeItem(at: root)
    }

    /// `name` in ASCII, so that its two forms differ: `cafe\u{301}`.
    private func spelled(_ name: String) -> String { name.unicodeScalars.map { $0.escaped(asASCII: true) }.joined() }

    /// The names in `folder` as `readdir` has them, without the files Peekaboo hides.
    private func stored(_ folder: URL) -> [String] {
        guard let stream = opendir(folder.path) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(spelled(name)) }
        }
        return names.sorted()
    }

    /// Make files of these very names, `open(2)` being given them as they are.
    @discardableResult
    private func make(_ names: [String], in folder: URL? = nil) throws -> [URL] {
        let folder = folder ?? shoot!
        for name in names {
            let fd = open(folder.path + "/" + name, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            XCTAssertGreaterThanOrEqual(fd, 0, "\(name): \(String(cString: strerror(errno)))")
            let bytes = Array("bytes of \(spelled(name))".utf8)
            XCTAssertEqual(write(fd, bytes, bytes.count), bytes.count)
            close(fd)
        }
        return names.map { folder.appendingPathComponent($0, isDirectory: false) }
    }

    private func spelled(_ names: [String]) -> [String] { names.map(spelled).sorted() }

    /// The change on top of the stack undone, redone and undone again: `after` it, and `before` it (names by folder, none
    /// elsewhere). Then the files of the shoot go.
    private func backAndForth(_ ops: FileOperations, before: [String], after: [URL: [String]], _ what: String,
                              line: UInt = #line) throws {
        for round in 1...2 {
            for folder in [shoot!, keep!, trash!] {
                XCTAssertEqual(stored(folder), spelled(after[folder] ?? []), "\(what), \(round)", line: line)
            }
            XCTAssertNotNil(try ops.undo(), line: line)
            for folder in [shoot!, keep!, trash!] {
                XCTAssertEqual(stored(folder), folder == shoot ? spelled(before) : [], "\(what) undone, \(round)", line: line)
            }
            if round == 1 { XCTAssertNotNil(try ops.redo(), line: line) }
        }
        for name in before { unlink(shoot.path + "/" + name) }
    }

    /// `stem` in its other form.
    private func other(_ stem: String) -> String {
        let composed = stem.precomposedStringWithCanonicalMapping
        return spelled(composed) == spelled(stem) ? stem.decomposedStringWithCanonicalMapping : composed
    }

    // MARK: A file that keeps its name

    /// A move, on one volume and to another, and the Trash: the name goes there and comes back as it is, that of the RAW and
    /// of a sidecar in the other form too.
    func testAMoveAndTheTrashKeepTheLetters() throws {
        for (copying, stem) in [false, true].flatMap({ copying in Self.stems.map { (copying, $0) } }) {
            FileOperations.movesByCopying = copying
            let ops = FileOperations()
            let one = [stem + ".JPG"], pair = [stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"]
            let why = "\(spelled(stem))\(copying ? " by copying" : "")"

            try ops.move(try make(one)[0], toFolder: keep)
            try backAndForth(ops, before: one, after: [keep: one], "move of \(why)")
            try ops.trash(try make(one)[0])
            try backAndForth(ops, before: one, after: [trash: one], "trash of \(why)")

            var urls = try make(pair)
            ops.record(try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: keep, copy: false))
            try backAndForth(ops, before: pair, after: [keep: pair], "move of a pair of \(why)")
            urls = try make(pair)
            ops.record(try FileOperations.trash(urls[0], companions: Array(urls[1...])))
            try backAndForth(ops, before: pair, after: [trash: pair], "trash of a pair of \(why)")

            urls = try make(pair)
            ops.record(FileOperations.moveAll([urls[0]], companions: [Array(urls[1...])], toFolder: { _ in self.keep }))
            try backAndForth(ops, before: pair, after: [keep: pair], "move of a batch of \(why)")
            urls = try make(pair)
            ops.record(FileOperations.trashAll([urls[0]], companions: [Array(urls[1...])]))
            try backAndForth(ops, before: pair, after: [trash: pair], "trash of a batch of \(why)")
        }
    }

    /// A copy has the letters of the photo, and so has the one its redo makes.
    func testACopyKeepsTheLetters() throws {
        for stem in Self.stems {
            let pair = [stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"]
            let urls = try make(pair), companions = Array(urls[1...])
            let ops = FileOperations()
            ops.trashesUndoneCopies = false
            try ops.copy(urls[0], toFolder: keep)
            for names in [[pair[0]], pair, pair] {
                for _ in 1...2 {
                    XCTAssertEqual(stored(keep), spelled(names))
                    XCTAssertNotNil(try ops.undo())
                    XCTAssertEqual(stored(keep), [])
                    XCTAssertNotNil(try ops.redo())
                }
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual(stored(shoot), spelled(pair))
                if ops.recordedChanges == 1 {
                    ops.record(try FileOperations.transfer(urls[0], companions: companions, toFolder: keep, copy: true))
                } else {
                    ops.record(FileOperations.copyAll([urls[0]], companions: [companions], toFolder: keep).batch)
                }
            }
            for name in pair { unlink(shoot.path + "/" + name); unlink(keep.path + "/" + name) }
        }
    }

    /// A taken name gets a number: the rest of it stays as it was, a RAW's too. A name is taken in either form.
    func testANumberedNameKeepsItsLetters() throws {
        for stem in Self.stems {
            let there = [other(stem) + ".JPG", other(stem) + ".CR3"], pair = [stem + ".JPG", stem + ".CR3"]
            try make(there, in: keep)
            let urls = try make(pair)
            let ops = FileOperations()
            try ops.move(urls[0], toFolder: keep)
            XCTAssertEqual(stored(keep), spelled(there + [stem + " 2.JPG"]))
            _ = try ops.undo()
            ops.record(try FileOperations.transfer(urls[0], companions: [urls[1]], toFolder: keep, copy: false))
            XCTAssertEqual(stored(keep), spelled(there + [stem + " 2.JPG", stem + " 2.CR3"]))
            _ = try ops.undo()
            XCTAssertEqual(stored(shoot), spelled(pair))
            for name in pair { unlink(shoot.path + "/" + name) }
            for name in there { unlink(keep.path + "/" + name) }
        }
    }

    /// What a change names is what the listing, a set of photos and a dictionary find: a URL, whose letters are those of
    /// every other URL whatever the disk stores.
    func testAFileIsFoundByEitherForm() throws {
        for stem in Self.stems {
            let photo = try make([stem + ".JPG"])[0]
            XCTAssertEqual(try FolderScanner.scan(shoot).map(\.url), [photo])
            let ops = FileOperations()
            guard case .moved(let from, let to) = try ops.move(photo, toFolder: keep) else { return XCTFail("not moved") }
            XCTAssertEqual(from, photo)
            XCTAssertEqual(Set(try FolderScanner.scan(keep).map(\.url)), [to])
            XCTAssertEqual(try FolderScanner.scan(keep).map { spelled($0.name) }, [spelled(stem + ".JPG")])
            XCTAssertEqual(to, keep.appendingPathComponent(other(stem) + ".JPG", isDirectory: false))
            guard case .renamed(_, let named)? = try? FileOperations.rename(FileOperations.Rename(url: to, name: stem + "-1.JPG")).change
            else { return XCTFail("not renamed") }
            XCTAssertEqual(try FolderScanner.scan(keep).map(\.url), [named])
            XCTAssertEqual(FileOperations.imageFile(at: named).url, named)
            try fm.removeItem(at: named)
        }
    }

    // MARK: A new name

    /// A typed name is stored as typed, the RAW and the sidecar get its letters, and the undo gives each file those it had,
    /// though the sidecar's were in the other form.
    func testARenameStoresTheNameAsGiven() throws {
        for (stem, new) in zip(Self.stems, Self.stems.reversed()) {
            let pair = [stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"], named = [new + ".JPG", new + ".CR3", new + ".xmp"]
            let ops = FileOperations()
            for batch in [false, true] {
                let urls = try make(pair)
                let rename = FileOperations.Rename(url: urls[0], name: new + ".JPG", companions: Array(urls[1...]))
                if batch { ops.record(FileOperations.renameAll([rename])) } else { ops.record(try FileOperations.rename(rename)) }
                try backAndForth(ops, before: pair, after: [shoot: named], "\(spelled(stem)) to \(spelled(new))")
            }
        }
    }

    /// The parts of a template that come from the old name keep its letters, and a rename that fails halfway puts back those
    /// the files had.
    func testATemplateAndARollBackKeepTheOldLetters() throws {
        for stem in Self.stems {
            let pair = [stem + ".JPG", other(stem) + ".CR3"]
            let urls = try make(pair)
            let files = try FolderScanner.scan(shoot)
            let renames = try XCTUnwrap(try RenameTemplate("{stem}-é-{index}").renames(of: files, captures: CaptureIndex()))
            XCTAssertEqual(renames.map { spelled($0.name) }, [spelled(stem + "-é-1.JPG")])
            // The JPEG has its new name when the RAW turns out to be locked.
            FileOperations.beforeRenaming = { url, _ in if url == urls[1] { lchflags(url.path, UInt32(UF_IMMUTABLE)) } }
            XCTAssertThrowsError(try FileOperations.rename(renames[0]))
            FileOperations.beforeRenaming = nil
            lchflags(urls[1].path, 0)
            XCTAssertEqual(stored(shoot), spelled(pair))
            _ = try FileOperations.rename(renames[0])
            XCTAssertEqual(stored(shoot), spelled([stem + "-é-1.JPG", stem + "-é-1.CR3"]))
            for name in [stem + "-é-1.JPG", stem + "-é-1.CR3"] { unlink(shoot.path + "/" + name) }
        }
    }

    /// The undo of a rename still gives back the letters after an undo across volumes made the photo a new file.
    func testTheLettersStayWithAFileThatComesBackFromAnotherVolume() throws {
        for stem in Self.stems {
            FileOperations.movesByCopying = false
            let pair = [stem + ".JPG", other(stem) + ".CR3"]
            let urls = try make(pair)
            let ops = FileOperations()
            ops.record(try FileOperations.rename(FileOperations.Rename(url: urls[0], name: "é-1.JPG", companions: [urls[1]])))
            FileOperations.movesByCopying = true
            let named = ["é-1.JPG", "é-1.CR3"].map { shoot.appendingPathComponent($0, isDirectory: false) }
            ops.record(try FileOperations.transfer(named[0], companions: [named[1]], toFolder: keep, copy: false))
            _ = try ops.undo()
            XCTAssertEqual(stored(shoot), spelled(["é-1.JPG", "é-1.CR3"]))
            _ = try ops.undo()
            XCTAssertEqual(stored(shoot), spelled(pair))
            _ = try ops.redo()
            XCTAssertEqual(stored(shoot), spelled(["é-1.JPG", "é-1.CR3"]))
            for name in ["é-1.JPG", "é-1.CR3"] { unlink(shoot.path + "/" + name) }
        }
    }

    /// The sidecar a rating makes has the letters of the photo's name, and one that is there keeps its own.
    func testASidecarHasTheLettersOfItsPhoto() throws {
        for stem in Self.stems {
            let raw = try make([stem + ".CR3"])[0]
            try XMPSidecar.write(XMPSidecar.Edit(rating: 3), for: raw)
            XCTAssertEqual(stored(shoot), spelled([stem + ".CR3", stem + ".xmp"]))
            XCTAssertEqual(rename(shoot.path + "/" + stem + ".xmp", shoot.path + "/" + other(stem) + ".xmp"), 0)
            try XMPSidecar.write(XMPSidecar.Edit(rating: 4), for: raw)
            XCTAssertEqual(stored(shoot), spelled([stem + ".CR3", other(stem) + ".xmp"]))
            XCTAssertEqual(XMPSidecar.rating(for: raw), 4)
            for name in [stem + ".CR3", other(stem) + ".xmp"] { unlink(shoot.path + "/" + name) }
        }
    }

    /// `exec:` gives a command the name as it is stored, and the command's own text as it is typed.
    func testACommandGetsTheLetters() throws {
        for stem in Self.stems + ["100%d é\\n's $HOME"] {
            let photo = try make([stem + ".JPG"])[0]
            let typed = other(stem).replacingOccurrences(of: "'", with: "")
            let done = expectation(description: "ran")
            _ = FileOperations.runExec("cd {dir} && touch {stem}-1 {name}.txt '\(typed)-2' && cp {path} {stem}.{ext}.bak", file: photo,
                                       index: 0, count: 1) { status, stderr in
                XCTAssertEqual(status, 0, stderr)
                done.fulfill()
            }
            wait(for: [done], timeout: 20)
            let names = [stem + ".JPG", stem + "-1", stem + ".JPG.txt", typed + "-2", stem + ".JPG.bak"]
            XCTAssertEqual(stored(shoot), spelled(names))
            for name in names { unlink(shoot.path + "/" + name) }
        }
    }

    // MARK: Volumes

    /// The letters `folder` has stored, as the volume says of each item: exFAT gives a list in a form of its own.
    private func letters(_ folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix("._") }.map {
            spelled(FileOperations.storedName(of: folder.appendingPathComponent($0, isDirectory: false)) ?? "\($0) not found")
        }.sorted()
    }

    /// Volumes that store one form (HFS+), tell letter cases apart, have no exclusive renames (exFAT) or find an item by one
    /// form alone to rename or delete it (exFAT, FAT32): every change works on them and to and from them, and its undo gives
    /// back what was there, letters, tags and all. In their own Trash too, where they have one.
    func testEveryKindOfVolumeTakesEitherForm() throws {
        for format in ["HFS+", "Case-sensitive APFS", "ExFAT", "MS-DOS FAT32"] {
            let volume = try TestVolume(format, in: root, name: format, for: self)
            let card = volume.mountPoint.appendingPathComponent("shoot", isDirectory: true)
            let selects = volume.mountPoint.appendingPathComponent("선택", isDirectory: true)
            try fm.createDirectory(at: card, withIntermediateDirectories: true)
            for stem in Self.stems {
                let why = "\(spelled(stem)) on \(format)"
                let urls = try make([stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"], in: card)
                let before = letters(card)
                XCTAssertEqual(before.count, 3, why)
                if format != "HFS+" { XCTAssertEqual(before, spelled([stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"]), why) }
                let tags = FileOperations.Tags(names: ["Pick"])
                try FileOperations.write(tags, to: urls[1])
                let ops = FileOperations()
                let changes: [(String, () throws -> FileOperations.Grouped)] = [
                    ("rename", { try FileOperations.rename(FileOperations.Rename(url: urls[0], name: "é " + stem + ".JPG",
                                                                                companions: Array(urls[1...]))) }),
                    ("move", { try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: selects, copy: false) }),
                    ("move to the Mac", { try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: self.keep,
                                                                      copy: false) }),
                    ("trash", { try FileOperations.trash(urls[0], companions: Array(urls[1...])) }),
                ]
                for (what, change) in changes {
                    FileOperations.trashFolder = nil  // the volume's own
                    let done = try change()
                    XCTAssertEqual(done.failures, [], "\(what) of \(why)")
                    XCTAssertEqual(letters(card).filter(before.contains), [], "\(what) of \(why)")
                    if what == "move to the Mac" { XCTAssertEqual(stored(keep), before, why) }
                    ops.record(done)
                    XCTAssertNotNil(try ops.undo(), "\(what) of \(why)")
                    XCTAssertEqual(letters(card), before, "\(what) of \(why) undone")
                    XCTAssertEqual(FileOperations.tags(of: urls[1]).names, ["Pick"], "\(what) of \(why) undone")
                }
                ops.trashesUndoneCopies = false
                for folder in [selects, keep!] {
                    let copied = try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: folder, copy: true)
                    XCTAssertEqual(letters(folder), before, why)
                    ops.record(copied)
                    _ = try ops.undo()
                    XCTAssertEqual(letters(folder), [], "copy of \(why) undone")
                }
                XCTAssertEqual(try FolderScanner.scan(card).map(\.companions.count), [2], why)
                for url in urls { XCTAssertEqual(unlink(try XCTUnwrap(FileOperations.Item(url)).path), 0, why) }
            }
        }
    }

    /// 90 Hangul letters are 274 bytes composed, which APFS takes, and more than 255 units in the form of a URL, by which nothing
    /// opens the photo. One that another app stored so can be renamed and moved, and goes back; none becomes one.
    func testANameTooLongForAURL() throws {
        let long = String(repeating: "한", count: 90) + ".JPG"
        try make([long])
        let photo = shoot.appendingPathComponent(long, isDirectory: false)
        XCTAssertFalse(FileOperations.itemExists(photo), "no URL reaches it")
        let ops = FileOperations()
        ops.record(try FileOperations.rename(FileOperations.Rename(url: photo, name: "W.JPG")))
        try backAndForthLong(ops, long, done: { XCTAssertEqual(self.stored(self.shoot), ["W.JPG"]) })
        try ops.move(photo, toFolder: keep)
        try backAndForthLong(ops, long, done: { XCTAssertEqual(self.stored(self.keep), [self.spelled(long)]) })
        FileOperations.movesByCopying = true
        try ops.move(photo, toFolder: keep)
        try backAndForthLong(ops, long, done: { XCTAssertEqual(self.stored(self.keep), [self.spelled(long)]) })
        FileOperations.movesByCopying = false

        // On a card every name of 255 letters is reached: it does not go where it would not be.
        let card = try TestVolume("ExFAT", in: root, for: self).mountPoint
        try make([long], in: card)
        let onCard = card.appendingPathComponent(long, isDirectory: false)
        XCTAssertTrue(FileOperations.itemExists(onCard))
        for copy in [false, true] {
            XCTAssertThrowsError(try FileOperations.transfer(onCard, toFolder: keep, copy: copy)) {
                XCTAssertEqual("\($0)", "Cannot \(copy ? "copy" : "move") \(long): File name too long")
            }
        }
        XCTAssertEqual(stored(keep), [])
        ops.record(try FileOperations.rename(FileOperations.Rename(url: onCard, name: "W.JPG")))
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(FileOperations.storedName(of: onCard).map(spelled), spelled(long))  // no list of a card has it
    }

    private func backAndForthLong(_ ops: FileOperations, _ long: String, done: () -> Void) throws {
        done()
        _ = try ops.undo()
        XCTAssertEqual(stored(shoot), [spelled(long)])
        _ = try ops.redo()
        done()
        _ = try ops.undo()
        XCTAssertEqual(stored(shoot), [spelled(long)])
    }
}
