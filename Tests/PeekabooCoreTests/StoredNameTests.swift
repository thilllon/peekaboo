import XCTest
@testable import PeekabooCore

/// Names reach the disk letter for letter (#216): a file that keeps its name keeps its bytes, a new name is stored as given,
/// and an undo gives back the bytes the file had. So do the names of the folders that are made (#228). Swift takes `é` and
/// `e` + accent for equal, and every file URL holds the latter, so these compare what `readdir` says, spelled out in ASCII.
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
        FileOperations.afterCopyingForMove = nil
        try? fm.removeItem(at: root)
    }

    /// `name` in ASCII, so that its two forms differ: `cafe\u{301}`.
    private func spelled(_ name: String) -> String { name.unicodeScalars.map { $0.escaped(asASCII: true) }.joined() }

    /// The names in `folder` as `readdir` has them, without the files Peekaboo hides.
    private func stored(_ folder: URL) -> [String] { names(folder.path).map(spelled).sorted() }

    /// The files below `path`, each by its path from there as `readdir` has it, and the folders that are empty.
    private func tree(_ path: String) -> [String] {
        names(path).flatMap { name -> [String] in
            let inside = tree(path + "/" + name)
            return inside.isEmpty ? [spelled(name)] : inside.map { spelled(name) + "/" + $0 }
        }.sorted()
    }

    private func names(_ path: String) -> [String] {
        guard let stream = opendir(path) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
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
            for (round, names) in [[pair[0]], pair, pair].enumerated() {
                for _ in 1...2 {
                    XCTAssertEqual(stored(keep), spelled(names))
                    XCTAssertNotNil(try ops.undo())
                    XCTAssertEqual(stored(keep), [])
                    XCTAssertNotNil(try ops.redo())
                }
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual(stored(shoot), spelled(pair))
                if round == 0 {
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

    // MARK: Folders (#228)

    /// The ways that photos go to a folder: `urls`, a photo and its companions.
    private static let ways: [(String, (FileOperations, [URL], URL) throws -> Void)] = [
        ("move", { try $0.move($1[0], toFolder: $2) }),
        ("copy", { try $0.copy($1[0], toFolder: $2) }),
        ("move of a pair", {
            $0.record(try FileOperations.transfer($1[0], companions: Array($1[1...]), toFolder: $2, copy: false))
        }),
        ("copy of a pair", {
            $0.record(try FileOperations.transfer($1[0], companions: Array($1[1...]), toFolder: $2, copy: true))
        }),
        ("move of a batch", { ops, urls, folder in ops.record(FileOperations.moveAll(urls, toFolder: { _ in folder })) }),
        ("copy of a batch", { $0.record(FileOperations.copyAll($1, toFolder: $2).batch) }),
    ]

    /// A folder that a move or a copy makes has the letters it was typed with in config.toml, and so have the parents it
    /// misses: a slot next to the photo, one anywhere, and the path of a binding. The change names it as the listing does.
    func testAFolderIsMadeWithTheLettersTyped() throws {
        for stem in Self.stems {
            let typed = "\(stem)/\(other(stem)) 2", pair = [stem + ".JPG", stem + ".CR3"]
            let (config, warnings) = try AppConfig.parse(toml: """
                [slots]
                next = "./\(typed)"
                there = " \(root.path)/\(other(stem))/../\(typed)/ "
                [keys]
                "k" = "file.move:../\(typed)"
                """)
            XCTAssertEqual(warnings, [])
            let bound = config.keymap.bindings.values.flatMap(\.values).joined().compactMap(\.target).filter { $0.hasPrefix("../") }
            XCTAssertEqual(bound.count, 1)
            for (target, base) in [("next", shoot!), ("there", root!), (bound[0], root!)] {
                for (way, transfer) in Self.ways {
                    let urls = try make(pair), ops = FileOperations(), why = "\(way) to \(target) \(spelled(stem))"
                    let folder = try XCTUnwrap(FileOperations.destination(for: target, slots: config.slots, imageURL: urls[0]))
                    try transfer(ops, urls, folder)
                    let made = base.path + "/" + stem
                    XCTAssertTrue(stored(base).contains(spelled(stem)), "\(why): \(stored(base))")
                    XCTAssertEqual(tree(made), (way == "move" || way == "copy" ? [pair[0]] : pair).map {
                        spelled("\(other(stem)) 2/\($0)")
                    }.sorted(), why)
                    let listed = try FolderScanner.scan(URL(fileURLWithPath: made + "/\(stem) 2", isDirectory: true)).map(\.url)
                    switch ops.undoStack[0] {
                    case .moved(_, let to), .copied(_, let to): XCTAssertEqual([to], listed, why)
                    default: XCTAssertEqual(listed.count, FolderScanner.pairsRawJPEG ? 1 : 2, why)
                    }
                    try fm.removeItem(atPath: made)
                    for name in pair { unlink(shoot.path + "/" + name) }
                }
            }
        }
    }

    /// A folder that is there is found by either form, as a parent too: it is never made twice, and keeps its letters.
    func testAFolderIsFoundByEitherForm() throws {
        for stem in Self.stems {
            XCTAssertEqual(mkdir(keep.path + "/" + stem, 0o755), 0)
            for (way, transfer) in Self.ways {
                let slots = ["1": "\(other(stem))/\(stem)", "2": "\(stem)/\(other(stem))", "3": other(stem)]
                    .mapValues { keep.path + "/" + $0 }
                for slot in slots.keys.sorted() {
                    let urls = try make([slot + ".JPG"])
                    let folder = try XCTUnwrap(FileOperations.destination(for: slot, slots: slots, imageURL: urls[0]))
                    try transfer(FileOperations(), urls, folder)
                    unlink(urls[0].path)
                }
                XCTAssertEqual(tree(keep.path), spelled(["\(stem)/\(stem)/1.JPG", "\(stem)/\(stem)/2.JPG", "\(stem)/3.JPG"]),
                               "\(way) to \(spelled(stem))")
                for name in names(keep.path + "/" + stem) { try fm.removeItem(atPath: keep.path + "/\(stem)/" + name) }
            }
            rmdir(keep.path + "/" + stem)
        }
    }

    /// A folder that was deleted since is made anew with the letters it had, and so are its parents: by the undo the one that the
    /// photo left, by the redo the one it went to, however often.
    func testAFolderMadeAnewHasTheLettersItHad() throws {
        let trashes: [(String, (FileOperations, [URL], URL) throws -> Void)] = [
            ("trash", { ops, urls, _ in try ops.trash(urls[0]) }),
            ("trash of a pair", { ops, urls, _ in ops.record(try FileOperations.trash(urls[0], companions: Array(urls[1...]))) }),
            ("trash of a batch", { ops, urls, _ in ops.record(FileOperations.trashAll(urls)) }),
        ]
        for stem in Self.stems {
            for (way, transfer) in Self.ways + trashes {
                let from = shoot.path + "/" + stem, inside = from + "/\(other(stem)) 2", ops = FileOperations()
                XCTAssertEqual(mkdir(from, 0o755), 0)
                XCTAssertEqual(mkdir(inside, 0o755), 0)
                let photos = way.contains(" of a ") ? [stem + ".JPG", stem + ".CR3"] : [stem + ".JPG"]
                let urls = try make(photos, in: URL(fileURLWithPath: inside, isDirectory: true))
                let before = tree(shoot.path), why = "\(way) of \(spelled(stem))"
                let target = "../../../keep/\(stem)/\(other(stem))"
                try transfer(ops, urls, try XCTUnwrap(FileOperations.destination(for: target, slots: [:], imageURL: urls[0])))
                let after = tree(keep.path)
                XCTAssertEqual(after.isEmpty, way.hasPrefix("trash"), why)
                // The letters have been read by the time the first undo is done.
                XCTAssertNotNil(try ops.undo())
                XCTAssertNotNil(try ops.redo())
                for round in 1...2 {
                    if !way.hasPrefix("copy") { try fm.removeItem(atPath: from) }
                    XCTAssertNotNil(try ops.undo())
                    XCTAssertEqual(tree(shoot.path), before, "\(why) undone, \(round)")
                    if !way.hasPrefix("trash") { try fm.removeItem(atPath: keep.path + "/" + stem) }
                    XCTAssertNotNil(try ops.redo())
                    XCTAssertEqual(tree(keep.path), after, "\(why) redone, \(round)")
                }
                for folder in [shoot!, keep!, trash!] {
                    for name in names(folder.path) { try fm.removeItem(atPath: folder.path + "/" + name) }
                }
            }
        }
    }

    /// The letters of a folder are noted soon after a photo left it, with nothing asking for them.
    func testTheLettersAreNotedOnTheirOwn() throws {
        let stem = Self.stems[0], from = shoot.path + "/" + stem
        for pause: UInt32 in [20_000, 200_000, 2_000_000, 10_000_000] {
            XCTAssertEqual(mkdir(from, 0o755), 0)
            let ops = FileOperations()
            try ops.move(try make(["a.JPG"], in: URL(fileURLWithPath: from, isDirectory: true))[0], toFolder: keep)
            usleep(pause)
            try fm.removeItem(atPath: from)
            _ = try ops.undo()
            let made = stored(shoot)
            try fm.removeItem(atPath: from)
            if made == [spelled(stem)] { return }
        }
        XCTFail("not noted")
    }

    /// A folder found by another letter case than its own is made anew as it was stored, and not as it was asked for: by the undo
    /// the one that a photo opened so left, by the redo the parent that a slot names so.
    func testAFolderReachedInAnotherCaseIsMadeAnewAsItWas() throws {
        let isCaseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        try XCTSkipIf(isCaseSensitive == true, "the temporary folder tells letter cases apart")
        for (name, asked) in [("\u{C9}t\u{E9}", "\u{E9}t\u{E9}"), ("E\u{301}te\u{301}", "\u{E9}T\u{C9}")] {
            let from = shoot.path + "/" + name, to = keep.path + "/" + name, ops = FileOperations()
            XCTAssertEqual(mkdir(from, 0o755), 0)
            XCTAssertEqual(mkdir(to, 0o755), 0)
            let photo = try make(["a.JPG"], in: URL(fileURLWithPath: shoot.path + "/" + asked, isDirectory: true))[0]
            try ops.move(photo, toFolder: try XCTUnwrap(FileOperations.destination(for: "../../keep/\(asked)/\u{C120}\u{D0DD}",
                                                                                   slots: [:], imageURL: photo)))
            XCTAssertEqual(tree(keep.path), [spelled("\(name)/\u{C120}\u{D0DD}/a.JPG")])
            // The letters have been read by the time the first undo is done.
            XCTAssertNotNil(try ops.undo())
            try fm.removeItem(atPath: to)
            XCTAssertNotNil(try ops.redo())
            XCTAssertEqual(tree(keep.path), [spelled("\(name)/\u{C120}\u{D0DD}/a.JPG")], "redone")
            try fm.removeItem(atPath: from)
            XCTAssertNotNil(try ops.undo())
            XCTAssertEqual(tree(shoot.path), [spelled("\(name)/a.JPG")], "undone")
            for folder in [from, to] { try fm.removeItem(atPath: folder) }
        }
    }

    /// A folder that no URL could reach is not made, and none of the parents it misses is left in its place: one whose name is
    /// too long in the form of a URL, and one whose names fit while its whole path does not.
    func testAFolderThatNoURLReachesIsNotMade() throws {
        let photo = try make(["a.JPG"])[0], long = String(repeating: "\u{D55C}", count: 90)
        let nested = (0..<6).map { "\($0)" + String(repeating: "\u{D55C}", count: 30) }
        XCTAssertLessThan((shoot.path + "/" + nested.joined(separator: "/")).utf8.count, Int(PATH_MAX))
        for (typed, name) in [("./\(long)", long), ("./\u{E9}/\(long)", long), ("./" + nested.joined(separator: "/"), nested[5])] {
            let folder = try XCTUnwrap(FileOperations.destination(for: typed, slots: [:], imageURL: photo))
            XCTAssertThrowsError(try FileOperations().move(photo, toFolder: folder)) {
                XCTAssertEqual("\($0)", "Cannot move a.JPG: cannot create the folder \(name) (File name too long)")
            }
            XCTAssertEqual(tree(shoot.path), ["a.JPG"], typed)
            for name in names(shoot.path) where name != "a.JPG" { try fm.removeItem(atPath: shoot.path + "/" + name) }
        }
    }

    // MARK: Volumes

    /// The letters `folder` has stored, as the volume says of each item: exFAT gives a list in a form of its own.
    private func letters(_ folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix("._") }.map {
            spelled(FileOperations.storedName(of: folder.appendingPathComponent($0, isDirectory: false)) ?? "\($0) not found")
        }.sorted()
    }

    /// `names` as macOS lists them on a card, which is how a file URL holds them.
    private func listed(_ names: [String]) -> [String] { names.map { spelled(URL(fileURLWithPath: "/" + $0).lastPathComponent) }.sorted() }

    /// Volumes that store one form (HFS+), tell letter cases apart, have no exclusive renames (exFAT) or find an item by one
    /// form alone to rename or delete it (exFAT, FAT32): every change works on them and to and from them, whichever form another
    /// app gave the files there, and its undo gives back what was there, letters, tags and all; but on a card the form that every
    /// app finds them by (#236). In their own Trash too, where they have one.
    func testEveryKindOfVolumeTakesEitherForm() throws {
        for format in ["HFS+", "Case-sensitive APFS", "ExFAT", "MS-DOS FAT32"] {
            let volume = try TestVolume(format, in: root, name: format, for: self)
            let card = volume.mountPoint.appendingPathComponent("shoot", isDirectory: true)
            let selects = volume.mountPoint.appendingPathComponent("선택", isDirectory: true)
            try fm.createDirectory(at: card, withIntermediateDirectories: true)
            for stem in Self.stems {
                let names = [stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"], why = "\(spelled(stem)) on \(format)"
                /// `names` made anew, and as they are there.
                func remake() throws -> (urls: [URL], before: [String]) {
                    for url in names.compactMap({ FileOperations.Item(card.appendingPathComponent($0, isDirectory: false)) }) {
                        XCTAssertEqual(unlink(url.path), 0, why)
                    }
                    let urls = try make(names, in: card), before = letters(card)
                    XCTAssertEqual(before, format == "HFS+" ? listed(names) : spelled(names), why)
                    try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[1])
                    return (urls, before)
                }
                let named = format.contains("FAT") ? listed(names) : try remake().before
                let ops = FileOperations()
                let changes: [(String, ([URL]) throws -> FileOperations.Grouped)] = [
                    ("rename", { try FileOperations.rename(FileOperations.Rename(url: $0[0], name: "é " + stem + ".JPG",
                                                                                companions: Array($0[1...]))) }),
                    ("move", { try FileOperations.transfer($0[0], companions: Array($0[1...]), toFolder: selects, copy: false) }),
                    ("move to the Mac", { try FileOperations.transfer($0[0], companions: Array($0[1...]), toFolder: self.keep,
                                                                      copy: false) }),
                    ("trash", { try FileOperations.trash($0[0], companions: Array($0[1...])) }),
                    ("trash that macOS refuses", {  // #259
                        FileOperations.trashRefusal = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
                            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: ioErr),
                        ])
                        defer { FileOperations.trashRefusal = nil }
                        return try FileOperations.trash($0[0], companions: Array($0[1...]))
                    }),
                ]
                for (what, change) in changes {
                    FileOperations.trashFolder = nil  // the volume's own
                    let (urls, before) = try remake(), done = try change(urls)
                    XCTAssertEqual(done.failures, [], "\(what) of \(why)")
                    XCTAssertEqual(letters(card).filter((before + named).contains), [], "\(what) of \(why)")
                    if what == "move to the Mac" { XCTAssertEqual(stored(keep), before, why) }
                    ops.record(done)
                    XCTAssertNotNil(try ops.undo(), "\(what) of \(why)")
                    for _ in 1...2 where what == "move to the Mac" {
                        XCTAssertNotNil(try ops.redo(), why)
                        XCTAssertEqual(stored(keep), before, "\(what) of \(why) redone")
                        XCTAssertNotNil(try ops.undo(), why)
                    }
                    XCTAssertEqual(letters(card), named, "\(what) of \(why) undone")
                    XCTAssertEqual(FileOperations.tags(of: urls[1]).names, ["Pick"], "\(what) of \(why) undone")
                }
                ops.trashesUndoneCopies = false
                let (urls, before) = try remake()
                for (folder, copies) in [(keep!, before), (selects, named)] {
                    let copied = try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: folder, copy: true)
                    XCTAssertEqual(letters(folder), copies, why)
                    ops.record(copied)
                    // Also once the photo was elsewhere since, and has the letters of the card.
                    ops.record(try changes[1].1(urls))
                    for _ in 1...2 { XCTAssertNotNil(try ops.undo(), "copy of \(why)") }
                    XCTAssertEqual(letters(folder), [], "copy of \(why) undone")
                    XCTAssertNotNil(try ops.redo(), "copy of \(why)")
                    XCTAssertEqual(letters(folder), copies, "copy of \(why) redone")
                    XCTAssertNotNil(try ops.undo(), "copy of \(why)")
                }
                XCTAssertEqual(try FolderScanner.scan(card).map(\.companions.count), [2], why)
                for url in urls { XCTAssertEqual(unlink(try XCTUnwrap(FileOperations.Item(url)).path), 0, why) }
                // Back beside another photo that has its name by now, it gets a number, and goes to the Mac again with that.
                for files in [[names[0]], names] {
                    let urls = try make(files, in: card), numbered = files.map { stem + " 2." + ($0 as NSString).pathExtension }
                    ops.record(try FileOperations.transfer(urls[0], companions: Array(urls[1...]), toFolder: keep, copy: false))
                    try make([other(stem) + ".JPG"], in: card)
                    XCTAssertNotNil(try ops.undo(), why)
                    XCTAssertNotNil(try ops.redo(), why)
                    XCTAssertEqual(stored(keep), format == "HFS+" ? listed(numbered) : spelled(numbered),
                                   "\(files.count) of \(why), numbered and redone")
                    for name in self.names(keep.path) { unlink(keep.path + "/" + name) }
                    XCTAssertEqual(unlink(card.path + "/" + other(stem) + ".JPG"), 0, why)
                }
            }
            // Each photo of a batch has its own letters again when that is redone.
            let batch = ["\u{E9} 1.JPG", "\u{E9} 2.JPG", "\u{D55C} 3.JPG"], ops = FileOperations()
            let moved = FileOperations.moveAll(try make(batch, in: card), toFolder: { _ in self.keep })
            let first = format == "HFS+" ? listed(batch) : spelled(batch)
            XCTAssertEqual(stored(keep), first, format)
            ops.record(moved)
            for _ in 1...2 {
                XCTAssertNotNil(try ops.undo(), format)
                XCTAssertEqual(stored(keep), [], format)
                XCTAssertNotNil(try ops.redo(), format)
                XCTAssertEqual(stored(keep), first, "a batch on \(format) redone")
            }
            for name in names(keep.path) { unlink(keep.path + "/" + name) }
        }
    }

    /// Other apps rename and delete what is in `folder` on a card (#236), all of it: by the names that macOS lists, and by URLs.
    private func othersTake(_ folder: URL, _ names: [String], deleting: Bool, _ why: String, line: UInt = #line) throws {
        let there = try fm.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix("._") }.sorted()
        XCTAssertEqual(there.map(spelled), listed(names), why, line: line)
        for (i, name) in there.enumerated() {
            let path = folder.path + "/" + name, url = folder.appendingPathComponent(name, isDirectory: false)
            let x = folder.appendingPathComponent("x", isDirectory: false), byURL = (i + why.count) % 2 == 0
            switch (deleting, byURL) {
            case (true, false): XCTAssertNoThrow(try fm.removeItem(atPath: path), why, line: line)
            case (true, true): XCTAssertNoThrow(try fm.removeItem(at: url), why, line: line)
            case (false, false): XCTAssertNoThrow(try fm.moveItem(atPath: path, toPath: x.path), why, line: line)
            case (false, true): XCTAssertNoThrow(try fm.moveItem(at: url, to: x), why, line: line)
            }
            try? fm.removeItem(at: x)
        }
        XCTAssertEqual(self.names(folder.path), [], why, line: line)  // no `._` file of its tags is left
        for name in self.names(folder.path) { unlink(folder.path + "/" + name) }
    }

    /// Whatever gives a photo a name on a card, and its undo and its redo: other apps can rename and delete it there right away,
    /// by the name that macOS lists. (By a composed one, exFAT would not delete it, nor FAT rename it.) A photo that comes back
    /// to the Mac has the letters it had.
    private func giveNames(on card: URL, _ format: String) throws {
        typealias Rename = FileOperations.Rename
        let renames: [(String, (FileOperations, [URL], URL) throws -> Void)] = [
            ("rename", { ops, urls, _ in ops.record(try FileOperations.rename(Rename(url: urls[0], name: "한 é.JPG"))) }),
            ("rename to its own name", { ops, urls, _ in
                ops.record(try FileOperations.rename(Rename(url: urls[0], name: urls[0].lastPathComponent)))
            }),
            ("rename to its own name composed", { ops, urls, _ in
                let name = urls[0].lastPathComponent.precomposedStringWithCanonicalMapping
                ops.record(try FileOperations.rename(Rename(url: urls[0], name: name)))
            }),
            ("rename of a pair", { ops, urls, _ in
                ops.record(try FileOperations.rename(Rename(url: urls[0], name: "한 é.JPG", companions: Array(urls[1...]))))
            }),
            ("rename of a batch by a template", { ops, urls, _ in
                let files = try FolderScanner.scan(urls[0].deletingLastPathComponent())
                let renames = try RenameTemplate("{stem}-é-{index}").renames(of: files, captures: CaptureIndex())
                ops.record(FileOperations.renameAll(try XCTUnwrap(renames)))
            }),
        ]
        let there = card.appendingPathComponent("shoot", isDirectory: true)
        let selects = card.appendingPathComponent("선택", isDirectory: true)
        for folder in [there, selects] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (n, (source, (way, change))) in (Self.ways.map { (shoot!, $0) } + (Self.ways + renames).map { (there, $0) }).enumerated() {
            let stem = Self.stems[n % 2 * 2]  // composed
            let names = way.contains(" of a ") ? [stem + ".JPG", stem + ".CR3", other(stem) + ".xmp"] : [stem + ".JPG"]
            let renamed = switch way {
            case "rename": ["한 é.JPG"]
            case "rename of a pair": ["한 é.JPG", "한 é.CR3", "한 é.xmp"]
            case "rename of a batch by a template": ["JPG", "CR3", "xmp"].map { "\(stem)-é-1.\($0)" }
            default: names
            }
            for (state, deleting) in [("done", true), ("done", false), ("undone", format == "ExFAT"), ("redone", format == "ExFAT")] {
                let why = "\(way) of \(spelled(stem)) \(source == shoot ? "from the Mac" : "there"), \(state), on \(format)"
                let urls = try make(names, in: source), ops = FileOperations()
                try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: urls[0])
                ops.trashesUndoneCopies = false
                try change(ops, urls, selects)
                if state != "done" { XCTAssertNotNil(try ops.undo(), why) }
                if state == "redone" { XCTAssertNotNil(try ops.redo(), why) }
                let target = way.hasPrefix("rename") ? there : selects
                let photo = (state == "undone" ? source : target)
                    .appendingPathComponent(state == "undone" ? names[0] : renamed[0], isDirectory: false)
                XCTAssertEqual(try String(contentsOf: photo, encoding: .utf8), "bytes of \(spelled(names[0]))", why)
                if state != "undone" {
                    try othersTake(target, renamed, deleting: deleting, why)
                } else if source == there, !way.hasPrefix("copy") {
                    try othersTake(there, names, deleting: deleting, why)
                }
                if source == shoot, state == "undone" || way.hasPrefix("copy") {
                    XCTAssertEqual(stored(shoot), spelled(names), why)
                }
                for url in urls { if let left = FileOperations.Item(url) { XCTAssertEqual(unlink(left.path), 0, why) } }
                for folder in [shoot!, there, selects] { XCTAssertEqual(stored(folder), [], why) }
            }
        }
    }

    /// A card that was just put in knows a file by the form it is looked for by first (exFAT deletes it by no other, and FAT renames
    /// it by no other). So what Peekaboo looks for there does not keep other apps from it either: a copy that is there already, a
    /// name that is taken, a sidecar beside. (What was there before is made by the listed names: whoever follows the events of
    /// files, Spotlight say, looks each up as it was made, also seconds later, on the card that is in again.) Before that, what
    /// gets a name there (`giveNames`).
    func testCardsStayOpenToOtherApps() throws {
        typealias Rename = FileOperations.Rename
        for (format, stem) in [("ExFAT", Self.stems[2]), ("MS-DOS FAT32", Self.stems[0])] {
            let volume = try TestVolume(format, in: root, name: format, for: self), card = volume.mountPoint
            try giveNames(on: card, format)
            let deleting = format == "ExFAT", names = [stem + ".JPG", stem + ".CR3"], ops = FileOperations()
            /// Another shot's RAW, whose name is not of the photo's stem.
            let apart = [stem.uppercased() + ".ARW"]
            let urls = try make(names + apart), photo = urls[0], raw = urls[1]
            let before = names.map(\.decomposedStringWithCanonicalMapping)
            func folder(_ name: String) -> URL { card.appendingPathComponent(name, isDirectory: true) }
            for name in ["copied", "held", "taken", "pair", "beside", "renamed", "undone", "rated", "left"] {
                try fm.createDirectory(at: folder(name), withIntermediateDirectories: true)
            }
            XCTAssertEqual(FileOperations.copyAll([photo, raw], toFolder: folder("copied")).copied, 2)
            XCTAssertEqual(FileOperations.copyAll([raw, urls[2]], toFolder: folder("held")).copied, 2)
            for name in ["taken", "pair", "undone"] { try make(before, in: folder(name)) }
            try make([before[1] + ".xmp"], in: folder("beside"))
            try make(before + ["W.JPG"], in: folder("renamed"))
            try make([before[1]], in: folder("rated"))
            let undone = names.map { folder("undone").appendingPathComponent($0, isDirectory: false) }
            ops.record(try FileOperations.rename(Rename(url: undone[0], name: "é.JPG", companions: [undone[1]])))
            // Moved away as another app named them; a sidecar of the other shot's stays.
            let left = try make(names + apart, in: folder("left")), stays = apart[0] + ".xmp"
            try make([stays.decomposedStringWithCanonicalMapping], in: folder("left"))
            ops.record(try FileOperations.transfer(left[0], companions: Array(left[1...]), toFolder: folder("gone"), copy: false))
            // Its tags are in a file whose name is over 255 bytes.
            let long = String(repeating: "한", count: 40) + ".JPG", tagged = FileOperations()
            let marked = try make([long])[0]
            try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: marked)
            try tagged.move(marked, toFolder: folder("long"))
            volume.detach()
            try volume.attach()

            let why = "\(spelled(stem)) on \(format)"
            // Another app looks for that file by the composed name first.
            var st = stat()
            XCTAssertEqual(lstat(folder("long").path + "/._" + long, &st), 0, why)
            XCTAssertNotNil(try tagged.undo(), why)
            XCTAssertEqual(self.names(folder("long").path), [], why)
            unlink(shoot.path + "/" + long)
            // Copies that are there: of the photos, and of a photo's companions alone.
            XCTAssertEqual(FileOperations.copyAll([photo, raw], toFolder: folder("copied")).alreadyThere, 2, why)
            try othersTake(folder("copied"), names, deleting: deleting, "copied again, \(why)")
            XCTAssertEqual(try FileOperations.transfer(photo, companions: [raw, urls[2]], toFolder: folder("held"), copy: true).failures, [])
            try othersTake(folder("held"), names + apart, deleting: deleting, "copied beside its RAW, \(why)")
            // Names that are taken: a number for one photo, and for a pair.
            try FileOperations().copy(photo, toFolder: folder("taken"))
            try othersTake(folder("taken"), names + [stem + " 2.JPG"], deleting: deleting, "copied beside another, \(why)")
            _ = try FileOperations.transfer(photo, companions: [raw], toFolder: folder("pair"), copy: false)
            try othersTake(folder("pair"), names + [stem + " 2.JPG", stem + " 2.CR3"], deleting: deleting,
                           "a pair moved beside another, \(why)")
            // A sidecar that the photo finds beside it, and a name that a rename wants.
            try make(names)
            _ = try FileOperations.transfer(photo, companions: [raw], toFolder: folder("beside"), copy: false)
            try othersTake(folder("beside"), names + [stem + ".CR3.xmp"], deleting: deleting, "moved to a sidecar, \(why)")
            let other = Rename(url: folder("renamed").appendingPathComponent("W.JPG", isDirectory: false), name: names[0])
            XCTAssertNotNil(try FileOperations.renameConflict([other]), why)
            XCTAssertThrowsError(try FileOperations.renameItem(other.url, as: names[0]), why)
            try othersTake(folder("renamed"), names + ["W.JPG"], deleting: deleting, "a name that is taken, \(why)")
            // The undo of a move and of a rename from before.
            XCTAssertNotNil(try ops.undo(), why)
            try othersTake(folder("left"), names + apart + [stays], deleting: deleting, "moved, put in again and undone, \(why)")
            XCTAssertNotNil(try ops.undo(), why)
            try othersTake(folder("undone"), names, deleting: deleting, "renamed, put in again and undone, \(why)")
            // The sidecar that a rating makes, and one that it writes over: here another app's, by the composed name.
            let rated = folder("rated").appendingPathComponent(names[1], isDirectory: false)
            for stars in [3, 4] {
                try XMPSidecar.write(XMPSidecar.Edit(rating: stars), for: rated)
                XCTAssertEqual(letters(folder("rated")), listed([stem + ".CR3", stem + ".xmp"]), why)
                let sidecar = folder("rated").path + "/" + stem + ".xmp"
                if stars == 3 { XCTAssertEqual(rename(sidecar.decomposedStringWithCanonicalMapping, sidecar), 0, why) }
            }
            XCTAssertEqual(XMPSidecar.rating(for: rated), 4, why)
            try othersTake(folder("rated"), [stem + ".CR3", stem + ".xmp"], deleting: deleting, "rated, \(why)")
            // A folder that is not there yet, and one that an undo makes anew.
            let new = folder("new").appendingPathComponent("선택", isDirectory: true), pair = try make(names)
            ops.record(try FileOperations.transfer(pair[0], companions: [pair[1]], toFolder: new, copy: false))
            try fm.moveItem(at: new, to: folder("moved"))
            let there = names.map { folder("moved").appendingPathComponent($0, isDirectory: false) }
            ops.record(try FileOperations.transfer(there[0], companions: [there[1]], toFolder: keep, copy: false))
            try fm.removeItem(at: folder("moved"))
            XCTAssertNotNil(try ops.undo(), why)
            try othersTake(folder("moved"), names, deleting: deleting, "back in a folder made anew, \(why)")
            // A batch to the Mac and to the card in turn: each volume has its own form. (A URL leaves some letters whole that Unicode
            // takes apart, like this one from a Korean keyboard, and to a card that is another name.)
            let four = (1...4).map { "\u{F914}\u{E9} \($0).JPG" }, batch = try make(four)
            let moved = FileOperations.moveAll(batch, toFolder: { batch.firstIndex(of: $0)! % 2 == 0 ? self.keep : folder("batch") })
            XCTAssertEqual(moved.failures, [], why)
            XCTAssertEqual(stored(keep), spelled([four[0], four[2]]), why)
            try othersTake(folder("batch"), [four[1], four[3]], deleting: deleting, "a batch to two volumes, \(why)")
            for url in try fm.contentsOfDirectory(at: keep, includingPropertiesForKeys: nil) { unlink(url.path) }
            for url in try fm.contentsOfDirectory(at: shoot, includingPropertiesForKeys: nil) { unlink(url.path) }
        }
    }

    /// The folders that are made there: APFS keeps the letters that were typed, also when one is made anew. The others have one
    /// form for all names, and get the one that macOS lists: by the other, `removeItem` cannot delete a folder on an exFAT card.
    /// One that is there is found by either form, on a card that was put in again too, and gets no other beside it.
    func testAFolderOnEveryKindOfVolume() throws {
        /// The files below `folder` by their paths, as the volume says of each item.
        func tree(_ folder: URL) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.flatMap { name -> [String] in
                let item = folder.appendingPathComponent(name), inside = tree(item)
                let stored = spelled(FileOperations.storedName(of: item) ?? "\(name) not found")
                return inside.isEmpty ? [stored] : inside.map { stored + "/" + $0 }
            }.sorted()
        }
        for format in ["HFS+", "APFS", "ExFAT", "MS-DOS FAT32"] {
            let volume = try TestVolume(format, in: root, name: format, for: self), card = volume.mountPoint
            for stem in [Self.stems[0], Self.stems[3]] {
                func kept(_ path: String) -> [String] {
                    [spelled(format == "APFS" ? path : path.decomposedStringWithCanonicalMapping)]
                }
                let slots = ["1": "\(card.path)/\(stem)/\(other(stem)) 2", "2": "\(card.path)/\(other(stem))/\(stem) 2"]
                for (way, transfer) in Self.ways.prefix(2) {
                    let why = "\(way) to \(spelled(stem)) on \(format)", ops = FileOperations()
                    ops.trashesUndoneCopies = false
                    // To the card, and to a folder there that is gone when the redo comes.
                    let photo = try make(["a.JPG"])[0]
                    let folder = try XCTUnwrap(FileOperations.destination(for: "1", slots: slots, imageURL: photo))
                    try transfer(ops, [photo], folder)
                    XCTAssertEqual(tree(card), kept("\(stem)/\(other(stem)) 2/a.JPG"), why)
                    XCTAssertNotNil(try ops.undo(), why)
                    XCTAssertEqual(stored(shoot), ["a.JPG"], why)
                    try fm.removeItem(at: card.appendingPathComponent(stem))
                    XCTAssertNotNil(try ops.redo(), why)
                    XCTAssertEqual(tree(card), kept("\(stem)/\(other(stem)) 2/a.JPG"), "\(why) redone")
                    // From there, and back to the folder that is gone.
                    let there = folder.appendingPathComponent("a.JPG", isDirectory: false)
                    try ops.move(there, toFolder: keep)
                    XCTAssertNotNil(try ops.undo(), why)
                    XCTAssertNotNil(try ops.redo(), why)
                    try fm.removeItem(at: card.appendingPathComponent(stem))
                    XCTAssertNotNil(try ops.undo(), why)
                    XCTAssertEqual(tree(card), kept("\(stem)/\(other(stem)) 2/a.JPG"), "\(why) undone")
                    unlink(photo.path)
                    try fm.removeItem(at: card.appendingPathComponent(stem))
                }
                // A card that is put in again: the folder is there, whoever looks for it by either form, and others can rename
                // it, which on FAT32 they can by the form alone that it was first looked up by.
                for (n, slot) in [(0, "1"), (1, "1"), (3, "2"), (5, "2")] {
                    let (way, transfer) = Self.ways[n], urls = try make(["\(n).JPG", "\(n).CR3"])
                    if n > 0, format.contains("FAT") {
                        volume.detach()
                        try volume.attach()
                    }
                    let folder = try XCTUnwrap(FileOperations.destination(for: slot, slots: slots, imageURL: urls[0]))
                    try transfer(FileOperations(), urls, folder)
                    let moved = card.appendingPathComponent("moved"), made = card.appendingPathComponent(stem), found = tree(card)
                    XCTAssertEqual(Set(found.map { $0.dropLast(5) }).count, 1, "\(way) to \(spelled(stem)) on \(format): \(found)")
                    XCTAssertNoThrow(try fm.moveItem(at: made, to: moved), "\(way) to \(spelled(stem)) on \(format)")
                    XCTAssertNoThrow(try fm.moveItem(at: moved, to: made))
                }
                XCTAssertEqual(tree(card).map { $0.suffix(5) }, ["0.JPG", "1.JPG", "3.CR3", "3.JPG", "5.CR3", "5.JPG"],
                               "\(spelled(stem)) on \(format)")
                for name in names(shoot.path) { unlink(shoot.path + "/" + name) }
                try fm.removeItem(at: card.appendingPathComponent(stem))
            }
        }
    }

    /// 90 Hangul letters are 274 bytes composed, which APFS takes, and more than 255 units in the form of a URL, by which nothing
    /// opens the photo. One that another app stored so can be renamed and moved, and goes back; none becomes one, and none goes to
    /// a card.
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
        // Another file with `._` before its name is just that where the tags are with the photo itself.
        let near = String(repeating: "한", count: 83).decomposedStringWithCanonicalMapping + ".JPG"
        try ops.move(try make([near, "._" + near])[0], toFolder: keep)
        XCTAssertEqual(stored(shoot), spelled(["._" + near, long]))
        XCTAssertEqual(unlink(shoot.path + "/._" + near), 0)
        XCTAssertEqual(unlink(keep.path + "/" + near), 0)
        FileOperations.movesByCopying = false

        // On a card every name of 255 letters is reached: it does not go where it would not be.
        for format in ["ExFAT", "MS-DOS FAT32"] {
            let card = try TestVolume(format, in: root, name: format, for: self).mountPoint
            try make([long], in: card)
            let onCard = card.appendingPathComponent(long, isDirectory: false)
            XCTAssertTrue(FileOperations.itemExists(onCard))
            // Nor does it go to a card from the Mac, or to another folder there: no list that macOS makes would show it.
            let selects = card.appendingPathComponent("Selects", isDirectory: true)
            for (source, folder) in [(onCard, keep!), (onCard, selects), (photo, selects)] {
                for copy in [false, true] {
                    XCTAssertThrowsError(try FileOperations.transfer(source, toFolder: folder, copy: copy)) {
                        XCTAssertEqual("\($0)", "Cannot \(copy ? "copy" : "move") \(long): File name too long")
                    }
                }
                XCTAssertEqual(names(folder.path), [], format)
            }
            XCTAssertEqual(stored(shoot), [spelled(long)])
            ops.record(try FileOperations.rename(FileOperations.Rename(url: onCard, name: "W.JPG")))
            XCTAssertNotNil(try ops.undo())
            XCTAssertEqual(FileOperations.storedName(of: onCard).map(spelled), listed([long])[0])  // no list of a card has it
            // One of more than 255 units that both list goes there and back.
            let accents = String(repeating: "\u{E9}", count: 130) + ".JPG", short = try make([accents])[0]
            try ops.move(short, toFolder: selects)
            XCTAssertEqual(letters(selects), listed([accents]), format)
            XCTAssertNotNil(try ops.undo())
            XCTAssertEqual(stored(shoot), spelled([accents, long]))
            XCTAssertEqual(names(selects.path), [], format)
            XCTAssertNotNil(try ops.redo())
            XCTAssertNoThrow(try fm.removeItem(at: selects.appendingPathComponent(accents, isDirectory: false)), format)
            try takeAwayWithTags(from: card, format)
        }
    }

    /// A card has the tags of a photo in `._<name>` beside it, which macOS removes with the photo only while that name fits 255
    /// bytes: 27 Hangul syllables of three letters in the form of a URL. What Peekaboo takes away from there leaves none of a longer
    /// name either.
    private func takeAwayWithTags(from card: URL, _ format: String) throws {
        let folder = card.appendingPathComponent("Tagged", isDirectory: true)
        for (letter, count, end) in [("한", 27, ".JPG"), ("한", 28, ".JPG"), ("한", 83, ".JPG"), ("\u{E9}", 82, "-001.JPG")] {
            let name = String(repeating: letter, count: count) + end, why = "\(count) x \(spelled(letter)) on \(format)"
            let photo = try make([name])[0], ops = FileOperations()
            try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: photo)
            ops.trashesUndoneCopies = false
            try ops.move(photo, toFolder: folder)
            XCTAssertEqual(names(folder.path).count, 2, why)
            XCTAssertNotNil(try ops.undo(), why)
            XCTAssertEqual(names(folder.path), [], "\(why), moved and undone")
            try ops.copy(photo, toFolder: folder)
            XCTAssertNotNil(try ops.undo(), why)
            XCTAssertEqual(names(folder.path), [], "\(why), copied and undone")
            // A copy that is dropped again, as the photo was written to meanwhile.
            FileOperations.afterCopyingForMove = { utimes($0.path, nil) }
            XCTAssertThrowsError(try ops.move(photo, toFolder: folder), why)
            FileOperations.afterCopyingForMove = nil
            XCTAssertEqual(names(folder.path), [], "\(why), not moved")
            try ops.move(photo, toFolder: folder)
            try ops.move(folder.appendingPathComponent(name, isDirectory: false), toFolder: keep)
            XCTAssertEqual(names(folder.path), [], "\(why), moved to the Mac")
            let kept = keep.appendingPathComponent(name, isDirectory: false)
            XCTAssertEqual(FileOperations.tags(of: kept).names, ["Pick"], why)
            XCTAssertEqual(unlink(kept.path), 0, why)
        }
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
