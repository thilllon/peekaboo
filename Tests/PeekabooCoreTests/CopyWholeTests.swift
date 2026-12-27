import XCTest
@testable import PeekabooCore

/// A copy holds the whole photo (#218): its files are opened before the first is copied, so nothing that happens to the
/// photo meanwhile takes its RAW or a sidecar away, and each copy keeps what `copyfile` keeps.
final class CopyWholeTests: XCTestCase {
    private var root: URL!
    private var shoot: URL!
    private var elsewhere: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-copies-\(UUID().uuidString)").resolvingSymlinksInPath()
        shoot = root.appendingPathComponent("shoot", isDirectory: true)
        elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        for folder in [shoot!, elsewhere!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        FileOperations.trashFolder = root.appendingPathComponent("trash", isDirectory: true)
    }

    override func tearDownWithError() throws {
        FileOperations.trashFolder = nil
        FileOperations.whileCopying = nil
        for name in listing(shoot) { lchflags(shoot.appendingPathComponent(name).path, 0) }
        try? fm.removeItem(at: root)
    }

    private func listing(_ folder: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix("._") && $0 != "volumes" }.sorted()
    }

    /// A pair with a tagged RAW taken in 2024 and a sidecar; the photo as the listing has it.
    @discardableResult
    private func makePair(_ stem: String) throws -> ImageFile {
        for ext in ["JPG", "CR3", "xmp"] {
            try Data("\(ext) of \(stem)".utf8).write(to: shoot.appendingPathComponent("\(stem).\(ext)"))
        }
        let raw = shoot.appendingPathComponent("\(stem).CR3")
        try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: raw)
        try fm.setAttributes([.modificationDate: Self.taken], ofItemAtPath: raw.path)
        return try XCTUnwrap(try FolderScanner.scan(shoot).first { $0.name == "\(stem).JPG" })
    }

    private static let taken = Date(timeIntervalSince1970: 1_724_155_000)

    /// The three files of the pair in `folder`, as they were: contents, date and tags.
    private func assertWhole(_ stem: String, in folder: URL, _ why: String, line: UInt = #line) throws {
        for ext in ["JPG", "CR3", "xmp"] {
            XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent("\(stem).\(ext)"), encoding: .utf8),
                           "\(ext) of \(stem)", why, line: line)
        }
        let raw = folder.appendingPathComponent("\(stem).CR3")
        guard FileOperations.itemExists(raw) else { return }
        XCTAssertEqual(FileOperations.tags(of: raw).names, ["Pick"], why, line: line)
        XCTAssertEqual(try fm.attributesOfItem(atPath: raw.path)[.modificationDate] as? Date, Self.taken, why, line: line)
    }

    /// What may happen to a photo while its JPEG is being copied: each takes the pair out of its folder.
    private enum Leaving: CaseIterable { case trash, move, rename, delete }

    private func leave(_ how: Leaving, _ file: ImageFile) {
        let (url, companions) = (file.url, file.companionURLs)
        do {
            switch how {
            case .trash: _ = try FileOperations.trash(url, companions: companions)
            case .move: _ = try FileOperations.transfer(url, companions: companions, toFolder: elsewhere, copy: false)
            case .rename: _ = try FileOperations.rename(FileOperations.Rename(url: url, name: "W-" + file.name, companions: companions))
            case .delete: for url in [url] + companions { try fm.removeItem(at: url) }
            }
        } catch {
            XCTFail("\(how): \(error)")
        }
    }

    /// To a card and on one volume, the photo goes to the Trash, to another folder, gets another name or is deleted by
    /// another app as soon as its JPEG is copied: the copy has its RAW and its sidecar all the same.
    func testACopyHasTheWholePhotoWhateverHappensToItMeanwhile() throws {
        let card = try TestVolume("APFS", in: root, for: self).mountPoint
        for (n, (how, folder)) in Leaving.allCases.flatMap({ [($0, card), ($0, root.appendingPathComponent("keep"))] }).enumerated() {
            let file = try makePair("IMG_\(n)"), folder = folder.appendingPathComponent("\(n)", isDirectory: true)
            FileOperations.whileCopying = { source in
                guard source.pathExtension == "JPG" else { return }
                FileOperations.whileCopying = nil
                self.leave(how, file)
            }
            let copied = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: folder, copy: true)
            let why = "\(how), \(folder.path.hasPrefix(card.path) ? "to a card" : "on one volume")"
            XCTAssertEqual(copied.failures, [], why)
            XCTAssertEqual(listing(shoot).filter { $0.hasPrefix("IMG") }, [], "\(why): it did leave")
            try assertWhole("IMG_\(n)", in: folder, why)
            XCTAssertEqual(listing(folder).count, 3, "\(why): nothing else")
        }
    }

    /// The picks are copied photo by photo: the one that leaves while it is being copied is whole, and one that left before its
    /// turn is told, as before.
    func testABatchCopiesEachPhotoWhole() throws {
        let card = try TestVolume("APFS", in: root, for: self).mountPoint
        let files = try (1...3).map { try makePair("IMG_\($0)") }
        FileOperations.whileCopying = { source in
            guard source.lastPathComponent == "IMG_1.JPG" else { return }
            for file in files[...1] { self.leave(.trash, file) }
        }
        let copied = FileOperations.copyAll(files.map(\.url), companions: files.map(\.companionURLs), toFolder: card)
        XCTAssertEqual(copied.failures, ["IMG_2.JPG is no longer there"])
        XCTAssertEqual(copied.copied, 2)
        try assertWhole("IMG_1", in: card, "trashed while it was copied")
        try assertWhole("IMG_3", in: card, "after it")
        XCTAssertEqual(listing(card).count, 6)
        // One undo puts both copies away.
        let ops = FileOperations()
        ops.trashesUndoneCopies = false
        ops.record(copied.batch)
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual(listing(card), [])
    }

    /// A file that another app writes to while it is copied leaves no half behind, and is told; one saved anew over the old one
    /// is copied as it was.
    func testACopyIsNeverHalfOfTwoVersions() throws {
        let card = try TestVolume("APFS", in: root, for: self).mountPoint
        for inPlace in [true, false] {
            let file = try makePair("IMG_\(inPlace)"), folder = card.appendingPathComponent("\(inPlace)", isDirectory: true)
            FileOperations.whileCopying = { source in
                guard source.pathExtension == "CR3" else { return }
                do {
                    try Data("half of another".utf8).write(to: source, options: inPlace ? [] : .atomic)
                } catch {
                    XCTFail("\(error)")
                }
            }
            let copied = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: folder, copy: true)
            guard inPlace else {
                XCTAssertEqual(copied.failures, [])
                try assertWhole(file.name.replacingOccurrences(of: ".JPG", with: ""), in: folder, "saved anew")
                continue
            }
            XCTAssertEqual(copied.failures, ["Cannot copy IMG_true.CR3: it changed while it was being copied"])
            XCTAssertEqual(listing(folder), ["IMG_true.JPG", "IMG_true.xmp"])
        }
    }

    /// The copy of a pair whose RAW the folder holds already (its JPEG was deleted there) pairs with that RAW's copy, also when
    /// the photo leaves while its JPEG is copied. The RAW that another app takes away there meanwhile is copied.
    func testACopyGoesBesideTheRAWThatIsThereAlready() throws {
        let keep = root.appendingPathComponent("keep", isDirectory: true)
        for (batch, meanwhile) in [(false, 0), (true, 0), (false, 1), (true, 1), (false, 2)] {
            let file = try makePair("IMG_1")
            _ = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: keep, copy: true)
            try fm.removeItem(at: keep.appendingPathComponent("IMG_1.JPG"))
            if meanwhile > 0 {
                FileOperations.whileCopying = { _ in
                    FileOperations.whileCopying = nil
                    if meanwhile == 1 { self.leave(.trash, file) } else { unlink(keep.appendingPathComponent("IMG_1.CR3").path) }
                }
            }
            if batch {
                XCTAssertEqual(FileOperations.copyAll([file.url], companions: [file.companionURLs], toFolder: keep).failures, [])
            } else {
                _ = try FileOperations.transfer(file.url, companions: file.companionURLs, toFolder: keep, copy: true)
            }
            XCTAssertEqual(listing(keep), ["IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp"], "\(batch ? "batch" : "one photo"), \(meanwhile)")
            try assertWhole("IMG_1", in: keep, "\(batch ? "batch" : "one photo"), \(meanwhile)")
            try fm.removeItem(at: keep)
        }
    }

    /// exFAT and FAT keep a file's tags in another one (`._IMG_1.CR3`), which goes with its name: the copy of a RAW that is
    /// deleted, moved to another disk or replaced before its turn has its own tags all the same, and those alone.
    func testACopyFromACardHasTheTagsOfItsPhoto() throws {
        for format in ["ExFAT", "MS-DOS FAT32"] {
            let card = try TestVolume(format, in: root, name: format, for: self).mountPoint
            for (n, tagged) in [(0, true), (1, true), (2, true), (3, true), (4, false)] {
                let folder = root.appendingPathComponent("keep-\(format)-\(n)", isDirectory: true)
                let what = ["nothing", "deleted", "moved", "replaced", "replaced"][n]
                let why = "\(what) on \(format)\(tagged ? "" : ", without tags")"
                for name in listing(card) { try fm.removeItem(at: card.appendingPathComponent(name)) }
                let jpeg = card.appendingPathComponent("IMG_1.JPG"), raw = card.appendingPathComponent("IMG_1.CR3")
                for url in [jpeg, raw] { try Data("bytes of \(url.lastPathComponent)".utf8).write(to: url) }
                let tags = FileOperations.Tags(names: ["Pick", "Red"], label: 6, colors: ["Red": 6])
                if tagged {
                    try FileOperations.write(tags, to: raw)
                    XCTAssertEqual(setxattr(raw.path, "org.example.note", "note", 4, 0, 0), 0)
                } else {
                    // As a camera writes it: the system may give a file made here an attribute of its own.
                    unlink(card.appendingPathComponent("._IMG_1.CR3").path)
                }
                FileOperations.whileCopying = { source in
                    FileOperations.whileCopying = nil
                    XCTAssertEqual(source, jpeg, why)
                    do {
                        switch n {
                        case 1: try self.fm.removeItem(at: raw)
                        case 2: _ = try FileOperations.transfer(jpeg, companions: [raw], toFolder: self.elsewhere, copy: false)
                        case 3, 4:
                            try Data("another file".utf8).write(to: raw, options: .atomic)
                            try FileOperations.write(FileOperations.Tags(names: ["Reject"]), to: raw)
                        default: break
                        }
                    } catch {
                        XCTFail("\(why): \(error)")
                    }
                }
                let copied = try FileOperations.transfer(jpeg, companions: [raw], toFolder: folder, copy: true)
                XCTAssertEqual(copied.failures, [], why)
                let copy = folder.appendingPathComponent("IMG_1.CR3")
                XCTAssertEqual(try? String(contentsOf: copy, encoding: .utf8), "bytes of IMG_1.CR3", why)
                XCTAssertEqual(FileOperations.tags(of: copy), tagged ? tags : FileOperations.Tags(), why)
                XCTAssertEqual(getxattr(copy.path, "org.example.note", nil, 0, 0, 0), tagged ? 4 : -1, why)
            }
        }
    }

    /// A file that cannot be read is told with the reason, and the rest of its photo is copied. None of the files opened stays
    /// open, whatever becomes of its copy: a few thousand picks would end at the limit of a process.
    func testEveryFileOpenedForACopyIsClosed() throws {
        func openFiles() -> Int { (0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count }
        let card = try TestVolume("ExFAT", in: root, for: self).mountPoint
        var files: [ImageFile] = []
        for n in 1...100 {
            let file = try makePair("IMG_\(n)")
            if n % 2 == 0 { XCTAssertEqual(chmod(file.companionURLs[0].path, 0), 0) }
            files.append(file)
        }
        let onCard = card.appendingPathComponent("shoot", isDirectory: true)
        let before = openFiles()
        let copied = FileOperations.copyAll(files.map(\.url), companions: files.map(\.companionURLs), toFolder: onCard)
        XCTAssertEqual(copied.copied, 100)
        XCTAssertEqual(copied.failures, (1...50).map { "Cannot copy IMG_\($0 * 2).CR3: Permission denied" })
        XCTAssertEqual(listing(onCard).count, 250)
        // From the card, where the tags are taken along in a file of their own.
        let back = root.appendingPathComponent("back", isDirectory: true), there = try FolderScanner.scan(onCard)
        XCTAssertEqual(FileOperations.copyAll(there.map(\.url), companions: there.map(\.companionURLs), toFolder: back).failures, [])
        XCTAssertEqual(listing(back).count, 250)
        XCTAssertEqual(FileOperations.tags(of: back.appendingPathComponent("IMG_1.CR3")).names, ["Pick"])
        XCTAssertLessThan(openFiles(), before + 10, "of 500 files opened")
    }

    // MARK: What a copy keeps

    /// What an item is, but for its name and its place.
    private func properties(_ url: URL) -> [String: String] {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return ["there": "no"] }
        var found = ["mode": String(st.st_mode, radix: 8), "flags": String(st.st_flags, radix: 16),
                     "modified": "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)",
                     "made": st.st_birthtimespec.tv_sec > time(nil) - 100 ? "now" : "\(st.st_birthtimespec.tv_sec)",
                     "size": "\(st.st_size)", "links": "\(st.st_nlink)"]
        if st.st_mode & S_IFMT == S_IFLNK {
            found["target"] = try? fm.destinationOfSymbolicLink(atPath: url.path)
        } else {
            found["data"] = (try? Data(contentsOf: url))?.base64EncodedString()
        }
        var names = [CChar](repeating: 0, count: 4096)
        let size = max(0, listxattr(url.path, &names, names.count, XATTR_NOFOLLOW | XATTR_SHOWCOMPRESSION))
        for name in names[..<size].split(separator: 0).map({ String(cString: Array($0) + [0]) }) {
            var value = [UInt8](repeating: 0, count: 65536)
            let size = max(0, getxattr(url.path, name, &value, value.count, 0, XATTR_NOFOLLOW | XATTR_SHOWCOMPRESSION))
            found["xattr \(name)"] = Data(value[..<size]).base64EncodedString()
        }
        // The system dates this one anew when it is written, to the second: two copies may be on either side of one.
        if found["xattr com.apple.quarantine"] != nil {
            var value = [CChar](repeating: 0, count: 256)
            getxattr(url.path, "com.apple.quarantine", &value, value.count - 1, 0, XATTR_NOFOLLOW)
            var fields = String(cString: value).components(separatedBy: ";")
            if fields.count > 1, let date = Int(fields[1], radix: 16), date > time(nil) - 100 { fields[1] = "now" }
            found["xattr com.apple.quarantine"] = fields.joined(separator: ";")
        }
        if let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            if let text = acl_to_text(acl, nil) {
                found["acl"] = String(cString: text)
                acl_free(text)
            }
        }
        return found
    }

    /// Files with tags, a resource fork, other attributes, dates, permissions, flags, a lock, an ACL, no bytes, and links: on one
    /// volume, to others and from a card, the copy is what `copyfile(COPYFILE_CLONE)`, which made it before, makes of each.
    func testACopyKeepsWhatCopyfileKeeps() throws {
        func make(_ name: String, _ bytes: String = "bytes") throws -> URL {
            let url = shoot.appendingPathComponent(name, isDirectory: false)
            try Data(bytes.utf8).write(to: url)
            return url
        }
        func set(_ attribute: String, _ value: String, of url: URL) {
            XCTAssertEqual(setxattr(url.path, attribute, value, value.utf8.count, 0, XATTR_NOFOLLOW), 0, attribute)
        }
        let tagged = try make("tagged.jpg")
        try FileOperations.write(FileOperations.Tags(names: ["Pick", "★★★"], label: 6, colors: ["Red": 6]), to: tagged)
        set("com.apple.quarantine", "0081;66c4c1f8;Safari;", of: tagged)
        set("org.example.note", "note", of: tagged)
        try fm.setAttributes([.modificationDate: Self.taken, .creationDate: Self.taken.addingTimeInterval(-9),
                              .posixPermissions: 0o640], ofItemAtPath: tagged.path)
        let forked = try make("forked.jpg")
        set("com.apple.ResourceFork", String(repeating: "fork", count: 9), of: forked)
        let locked = try make("locked.jpg"), hidden = try make("hidden.jpg"), readOnly = try make("read-only.jpg")
        XCTAssertEqual(lchflags(hidden.path, UInt32(UF_HIDDEN)), 0)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnly.path)
        let restricted = try make("acl.jpg")
        let acl = try XCTUnwrap(acl_from_text("!#acl 1\nuser:FFFFEEEE-DDDD-CCCC-BBBB-AAAA000000F5:_www:245:allow:read\n"))
        XCTAssertEqual(acl_set_file(restricted.path, ACL_TYPE_EXTENDED, acl), 0)
        acl_free(UnsafeMutableRawPointer(acl))
        let empty = try make("empty.jpg", ""), large = try make("large.jpg", String(repeating: "0123456789", count: 300_000))
        let link = shoot.appendingPathComponent("link.jpg"), dangling = shoot.appendingPathComponent("dangling.jpg")
        XCTAssertEqual(symlink("tagged.jpg", link.path), 0)
        XCTAssertEqual(symlink("nowhere/세상.jpg", dangling.path), 0)
        set("org.example.note", "of the link", of: link)
        XCTAssertEqual(lchflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
        let files = [tagged, forked, locked, hidden, readOnly, restricted, empty, large, link, dangling]
        // On a card: what it can hold of them, a fork that is written there included.
        let card = try TestVolume("ExFAT", in: root, name: "Card", for: self).mountPoint
        let onCard = try [tagged, forked, locked, hidden, readOnly, empty, large, link].map { file in
            let url = card.appendingPathComponent(file.lastPathComponent, isDirectory: false)
            let plain = copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT | COPYFILE_NOFOLLOW)
            XCTAssertEqual(copyfile(file.path, url.path, nil, plain), 0, url.path)
            guard ![empty, link].contains(file) else { return url }
            lchflags(url.path, 0)
            set("org.example.note", "of the card", of: url)
            if file == forked { set("com.apple.ResourceFork", String(repeating: "fork", count: 50_000), of: url) }
            if file == tagged { try FileOperations.write(FileOperations.Tags(names: ["★★"], label: 2), to: url) }
            if file == locked { lchflags(url.path, UInt32(UF_IMMUTABLE)) }
            return url
        }
        defer { for url in onCard { lchflags(url.path, 0) } }

        // What `copyfile` cannot do itself there, a resource fork on exFAT, is not asked.
        let places = [(root.appendingPathComponent("keep", isDirectory: true), files),
                      (root.appendingPathComponent("from the card", isDirectory: true), onCard)]
            + (try ["APFS", "HFS+", "ExFAT"].map { format in
                (try TestVolume(format, in: root, name: format, for: self).mountPoint,
                 files.filter { format != "ExFAT" || $0 != forked })
            })
        for (place, files) in places {
            let mine = place.appendingPathComponent("mine", isDirectory: true)
            let before = place.appendingPathComponent("before", isDirectory: true)
            for folder in [mine, before] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            for file in files {
                let name = file.lastPathComponent, old = before.appendingPathComponent(name, isDirectory: false)
                // By way of a hidden name, as ever: exFAT forgets the hidden flag of a file that leaves one.
                let temporary = before.appendingPathComponent(".temporary").path
                XCTAssertEqual(copyfile(file.path, temporary, nil, copyfile_flags_t(COPYFILE_CLONE)), 0, name)
                if name == "locked.jpg" { lchflags(temporary, 0) }
                XCTAssertEqual(rename(temporary, old.path), 0, name)
                if name == "locked.jpg" { lchflags(old.path, UInt32(UF_IMMUTABLE)) }
                XCTAssertNoThrow(try FileOperations.transfer(file, toFolder: mine, copy: true))
                let copy = mine.appendingPathComponent(name, isDirectory: false)
                XCTAssertEqual(properties(copy), properties(old), "\(name) to \(place.lastPathComponent)")
                lchflags(old.path, 0)
                lchflags(copy.path, 0)
            }
        }
    }
}
