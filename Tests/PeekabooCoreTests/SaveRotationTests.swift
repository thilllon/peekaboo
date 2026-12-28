import ImageIO
import XCTest
@testable import PeekabooCore

/// Turning a photo's file (#126): what of it changes, what never does, and what a failure leaves.
final class SaveRotationTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    /// A camera's photo, whose EXIF has an orientation, and one without.
    private let plain = JPEGBytes.file(JPEGBytes.exif(1), JPEGBytes.xmp(" tiff:Orientation=\"1\"/>")), bare = JPEGBytes.file(JPEGBytes.jfif)
    private let taken = Date(timeIntervalSince1970: 1_700_000_000), born = Date(timeIntervalSince1970: 1_600_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-rotation-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        FileOperations.beforeRewriting = nil
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] { chflags(root.appendingPathComponent(name).path, 0) }
        chmod(root.path, 0o755)
        try? fm.removeItem(at: root)
    }

    private func make(_ name: String, _ bytes: [UInt8], in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try Data(bytes).write(to: url)
        try fm.setAttributes([.creationDate: born, .modificationDate: taken], ofItemAtPath: url.path)
        return url
    }

    private func bytes(_ url: URL) -> [UInt8] { fm.contents(atPath: url.path).map { [UInt8]($0) } ?? [] }
    private func listing(_ folder: URL? = nil) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: (folder ?? root).path)) ?? []).filter { $0 != ".fseventsd" }.sorted()
    }
    private func status(_ url: URL) -> stat {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        return st
    }

    private func turned(_ bytes: [UInt8], by turn: CGImagePropertyOrientation = .right) throws -> [UInt8] {
        try XCTUnwrap(JPEGOrientation.edits(turning: JPEGOrientation.header { Array(bytes.prefix($0)) }, by: turn).applied(to: bytes))
    }

    @discardableResult
    private func turn(_ url: URL, by turn: CGImagePropertyOrientation = .right) throws -> FileOperations.Grouped {
        try FileOperations.turn(url, by: turn, shown: FileStamp.read(url))
    }

    /// Why it cannot be turned, as the toast says it.
    private func refusal(_ url: URL, shown: FileStamp? = nil, file: StaticString = #filePath, line: UInt = #line) -> String? {
        var reason: String?
        XCTAssertThrowsError(try FileOperations.turn(url, by: .right, shown: shown), file: file, line: line) {
            reason = ($0 as? FileOperations.Failure)?.message
        }
        return reason
    }

    /// What Finder and other apps have put on a photo, and an access rule.
    private func dress(_ url: URL, rule: String = "allow:read") throws {
        try FileOperations().setTags(FileOperations.Tags(names: ["Red", "★★★"], label: 6), of: url)
        XCTAssertEqual(setxattr(url.path, "com.example.note", "kept", 4, 0, 0), 0)
        chmod(url.path, 0o640)
        try setRules(["everyone:12:\(rule)"], of: url)
    }

    private func setRules(_ rules: [String], of url: URL) throws {
        let acl = try XCTUnwrap(acl_from_text(rules.reduce("!#acl 1\n") { $0 + "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:\($1)\n" }))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        XCTAssertEqual(acl_set_file(url.path, ACL_TYPE_EXTENDED, acl), 0)
    }

    private func attributes(_ url: URL) -> [String: String] {
        var names = [CChar](repeating: 0, count: 4096)
        let count = listxattr(url.path, &names, names.count, 0)
        var found: [String: String] = [:]
        for name in names.prefix(max(count, 0)).split(separator: 0).map({ String(cString: Array($0) + [0]) }) {
            var value = [UInt8](repeating: 0, count: 4096)
            let length = getxattr(url.path, name, &value, value.count, 0, 0)
            found[name] = value.prefix(max(length, 0)).map { String(format: "%02x", $0) }.joined()
        }
        if let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) {
            found["acl"] = acl_to_text(acl, nil).map { String(cString: $0) }
            acl_free(UnsafeMutableRawPointer(acl))
        }
        let st = status(url)
        found["mode"] = String(st.st_mode, radix: 8)
        found["owner"] = "\(st.st_uid) \(st.st_gid)"
        found["made"] = "\(st.st_birthtimespec.tv_sec) \(st.st_birthtimespec.tv_nsec)"
        return found
    }

    // MARK: What changes

    /// A camera's photo: two bytes and a digit are written where they are. All else is the same file.
    func testAPhotoWithAnOrientationIsTurnedInPlace() throws {
        let url = try make("a.jpg", plain), link = root.appendingPathComponent("b.jpg")
        try dress(url)
        XCTAssertEqual(Darwin.link(url.path, link.path), 0)
        let before = status(url), kept = attributes(url)
        let done = try XCTUnwrap(turn(url).turned)

        XCTAssertEqual(bytes(url), try turned(plain))
        XCTAssertEqual(bytes(url).count, plain.count)
        XCTAssertEqual(zip(bytes(url), plain).filter { $0 != $1 }.count, 2, "one byte of the EXIF, one of the XMP")
        let after = status(url)
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(status(link).st_ino, before.st_ino, "its other name shows the same photo")
        XCTAssertEqual(attributes(url), kept)
        XCTAssertGreaterThan(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec, "a backup sees that it changed")
        XCTAssertEqual(done.was, FileStamp(size: Int64(plain.count), modified: 1_700_000_000, fileID: UInt64(before.st_ino)))
        XCTAssertEqual(done.now, FileStamp.read(url))
        XCTAssertEqual(done.by, .right)
        XCTAssertEqual(listing(), ["a.jpg", "b.jpg"])
    }

    /// One without an orientation gets one, and grows: a new file with all that was on the old one takes its place.
    func testAPhotoWithoutAnOrientationKeepsWhatIsOnTheFile() throws {
        let url = try make("a.jpg", bare)
        try dress(url)
        let before = status(url), kept = attributes(url)
        XCTAssertTrue(["acl", "com.example.note", "com.apple.metadata:_kMDItemUserTags"].allSatisfy { kept[$0] != nil }, "\(kept.keys)")
        let done = try XCTUnwrap(turn(url).turned)

        XCTAssertEqual(bytes(url), try turned(bare))
        XCTAssertNotEqual(status(url).st_ino, before.st_ino)
        XCTAssertEqual(attributes(url), kept)
        XCTAssertEqual(FileOperations.tags(of: url).names, ["Red", "★★★"])
        XCTAssertGreaterThan(status(url).st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
        XCTAssertEqual(done.now, FileStamp.read(url))
        XCTAssertEqual(listing(), ["a.jpg"])
    }

    /// The rules that say who may read a photo are the ones it had, whatever its folder gives a new file: a photo moved into a
    /// folder others may read stays its owner's, and one moved out of such a folder is still theirs to read. An undo leaves
    /// them too, and while the new file is made it is nobody else's to read.
    func testTheAccessRulesAreThePhotosOwn() throws {
        let shared = root.appendingPathComponent("shared"), own = root.appendingPathComponent("own")
        for folder in [shared, own] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try setRules(["everyone:12:allow,file_inherit:read"], of: shared)
        let given = try make("given.jpg", bare, in: shared), moved = own.appendingPathComponent("given.jpg")
        XCTAssertTrue(attributes(given)["acl"]?.contains("inherited") == true, "the folder's rule")
        try fm.moveItem(at: given, to: moved)
        let mine = try make("mine.jpg", bare, in: own), alone = shared.appendingPathComponent("mine.jpg")
        chmod(mine.path, 0o600)
        try fm.moveItem(at: mine, to: alone)
        // A rule of its own beside the one from the folder.
        let both = try make("both.jpg", bare, in: shared), folders = try XCTUnwrap(attributes(both)["acl"])
        XCTAssertEqual(chmodRule("everyone allow readattr", both), 0)
        XCTAssertNotEqual(attributes(both)["acl"], folders)

        for url in [moved, alone, both] {
            let kept = attributes(url), ops = FileOperations()
            XCTAssertEqual(kept["acl"] == nil, url == alone)
            FileOperations.beforeRewriting = { step in
                guard step == "write", let new = self.listing(url.deletingLastPathComponent()).first(where: { $0.hasSuffix(".tmp") }) else { return nil }
                XCTAssertNil(self.attributes(url.deletingLastPathComponent().appendingPathComponent(new))["acl"], "\(new) is open to others")
                return nil
            }
            ops.record(try turn(url))
            FileOperations.beforeRewriting = nil
            XCTAssertEqual(bytes(url), try turned(bare))
            XCTAssertEqual(attributes(url), kept, "\(url.lastPathComponent)")
            let undo = try XCTUnwrap(ops.takeSlowUndo())
            _ = try ops.finish(undo, with: FileOperations.perform(undo))
            XCTAssertEqual(bytes(url), bare)
            XCTAssertEqual(attributes(url), kept, "\(url.lastPathComponent)")
        }
    }

    /// Add a rule as `chmod +a` does, before those a folder gave.
    private func chmodRule(_ rule: String, _ url: URL) -> Int32 {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", rule, url.path]
        do { try chmod.run() } catch { return -1 }
        chmod.waitUntilExit()
        return chmod.terminationStatus
    }

    /// The note that a photo was downloaded, by which app and when, is of the old file: a copy would get one of its own.
    func testADownloadIsStillThatDownload() throws {
        let url = try make("a.jpg", bare), note = "0083;5f000000;Safari;11111111-2222-3333-4444-555555555555"
        XCTAssertEqual(setxattr(url.path, "com.apple.quarantine", note, note.utf8.count, 0, 0), 0)
        let kept = attributes(url)
        XCTAssertNotNil(kept["com.apple.quarantine"])
        try turn(url)
        XCTAssertEqual(attributes(url), kept)
    }

    /// A photo larger than one read is copied whole, whatever follows its picture (the other pictures of a multi-picture file).
    func testWhatFollowsThePictureIsKept() throws {
        let tail = (0..<3_000_001).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let url = try make("a.jpg", bare + tail)
        try turn(url)
        XCTAssertEqual(bytes(url), try turned(bare) + tail)
    }

    func testALinkTurnsTheFileItNames() throws {
        for (name, photo) in [("a.jpg", plain), ("b.jpg", bare)] {
            let url = try make(name, photo), link = root.appendingPathComponent("link-" + name)
            XCTAssertEqual(symlink(name, link.path), 0)
            try turn(link)
            XCTAssertEqual(bytes(url), try turned(photo))
            XCTAssertEqual(status(link).st_mode & S_IFMT, S_IFLNK)
        }
    }

    // MARK: Undo

    /// Undo has the old bytes and the old date again, redo the new ones, as often as asked; and what was recorded before (a
    /// tag, a move) can still be undone, though the photo is another file since.
    func testUndoAndRedoAreExact() throws {
        for (name, photo) in [("a.jpg", plain), ("b.jpg", bare)] {
            try fm.createDirectory(at: root.appendingPathComponent(name + "-from"), withIntermediateDirectories: true)
            let from = try make(name, photo, in: root.appendingPathComponent(name + "-from"))
            let url = root.appendingPathComponent(name)
            let ops = FileOperations()
            _ = try ops.move(from, toFolder: root)
            let grouped = try turn(url, by: .left)
            XCTAssertFalse(ops.changesPhotosNext(undo: true))
            ops.record(grouped)
            XCTAssertTrue(ops.changesPhotosNext(undo: true), "a print (#133) would find the photo turned")
            let new = bytes(url), saved = status(url)
            XCTAssertEqual(new, try turned(photo, by: .left))

            var stamp = try XCTUnwrap(grouped.turned).now
            for _ in 0..<2 {
                let undo = try XCTUnwrap(ops.takeSlowUndo())
                XCTAssertFalse(undo.changesFolder)
                let undone = FileOperations.perform(undo), back = try XCTUnwrap(undone.turned)
                _ = try ops.finish(undo, with: undone)
                XCTAssertEqual(bytes(url), photo)
                XCTAssertEqual(status(url).st_mtimespec.tv_sec, 1_700_000_000)
                XCTAssertEqual(back.by, .right)
                XCTAssertEqual(back.was, stamp)
                XCTAssertEqual(back.now, FileStamp.read(url))

                XCTAssertTrue(ops.changesPhotosNext(undo: false))
                let redo = try XCTUnwrap(ops.takeSlowRedo()), redone = FileOperations.perform(redo)
                _ = try ops.finish(redo, with: redone)
                XCTAssertEqual(bytes(url), new)
                XCTAssertEqual(status(url).st_mtimespec.tv_sec, saved.st_mtimespec.tv_sec)
                XCTAssertEqual(status(url).st_mtimespec.tv_nsec, saved.st_mtimespec.tv_nsec)
                XCTAssertEqual(redone.turned?.by, .left)
                stamp = try XCTUnwrap(redone.turned).now
                XCTAssertEqual(stamp, FileStamp.read(url))
            }
            let undo = try XCTUnwrap(ops.takeSlowUndo())
            _ = try ops.finish(undo, with: FileOperations.perform(undo))
            XCTAssertNil(ops.takeSlowUndo(), "the move is quick")
            XCTAssertNotNil(try ops.undo())
            XCTAssertEqual(bytes(from), photo)
            XCTAssertFalse(fm.fileExists(atPath: url.path))
        }
    }

    /// What another app made of the photo since is not undone.
    func testUndoLeavesAnEditedPhotoAlone() throws {
        let url = try make("a.jpg", plain), ops = FileOperations()
        ops.record(try turn(url))
        let edited = try turned(plain, by: .down)
        try Data(edited).write(to: url)
        let undo = try XCTUnwrap(ops.takeSlowUndo()), result = FileOperations.perform(undo)
        XCTAssertNil(result.turned)
        XCTAssertThrowsError(try ops.finish(undo, with: result)) {
            XCTAssertEqual(($0 as? FileOperations.Failure)?.message,
                           "a.jpg was replaced or edited since its rotation was saved: left as it is")
        }
        XCTAssertEqual(bytes(url), edited)
        XCTAssertNil(ops.takeSlowUndo(), "nor asked for again")
    }

    /// An undo that fails says that it is one; a redo saves the rotation again.
    func testAFailedUndoSaysWhatItCouldNotDo() throws {
        for photo in [plain, bare] {
            let url = try make("a.jpg", photo), ops = FileOperations()
            ops.record(try turn(url))
            func failure(_ change: FileOperations.SlowChange?) throws -> String? {
                let change = try XCTUnwrap(change)
                chflags(url.path, UInt32(UF_IMMUTABLE))
                let result = FileOperations.perform(change)
                chflags(url.path, 0)
                var message: String?
                XCTAssertThrowsError(try ops.finish(change, with: result)) { message = ($0 as? FileOperations.Failure)?.message }
                return message
            }
            XCTAssertEqual(try failure(ops.takeSlowUndo()), "Cannot take back the rotation of a.jpg: it is locked")
            let undo = try XCTUnwrap(ops.takeSlowUndo(), "it can be tried again")
            _ = try ops.finish(undo, with: FileOperations.perform(undo))
            XCTAssertEqual(bytes(url), photo)
            XCTAssertEqual(try failure(ops.takeSlowRedo()), "Cannot save the rotation of a.jpg: it is locked")
        }
    }

    // MARK: Failures

    /// At each step on the way the photo's name has a whole photo, the old one or the new one: a crash there leaves no other.
    func testAWholePhotoIsThereAtEveryStep() throws {
        for (name, photo, steps) in [("a.jpg", JPEGBytes.file(JPEGBytes.exif(1)), ["write", "sync"]),
                                     ("b.jpg", bare, ["write", "write", "metadata", "sync", "check", "rename"])] {
            let url = try make(name, photo), new = try turned(photo)
            var seen: [String] = []
            FileOperations.beforeRewriting = { step in
                seen.append(step)
                let now = self.bytes(url)
                XCTAssertTrue(now == photo || now == new, "\(name) \(step)")
                return nil
            }
            try turn(url)
            FileOperations.beforeRewriting = nil
            XCTAssertEqual(seen, steps)
            XCTAssertEqual(bytes(url), new)
        }
    }

    /// Whatever step fails, the photo is as it was, its date and its tags too, and nothing else is left.
    func testAFailureAtAnyStepLeavesThePhotoAsItWas() throws {
        for (name, photo) in [("a.jpg", plain), ("b.jpg", bare)] {
            let url = try make(name, photo)
            try dress(url)
            let kept = attributes(url)
            var steps = 0
            FileOperations.beforeRewriting = { _ in steps += 1; return nil }
            try turn(url)
            FileOperations.beforeRewriting = nil
            XCTAssertGreaterThanOrEqual(steps, 3)

            for failing in 1...steps {
                let url = try make("\(failing)-\(name)", photo)
                try dress(url)
                let before = status(url)
                var step = 0
                FileOperations.beforeRewriting = { _ in step += 1; return step == failing ? ENOSPC : nil }
                XCTAssertEqual(refusal(url), "Cannot save the rotation of \(url.lastPathComponent): No space left on device")
                FileOperations.beforeRewriting = nil
                XCTAssertEqual(bytes(url), photo, "\(name) \(failing)")
                XCTAssertEqual(attributes(url), kept, "\(name) \(failing)")
                XCTAssertEqual(FileOperations.Stamp(status(url)), FileOperations.Stamp(before), "\(name) \(failing)")
            }
        }
        XCTAssertEqual(listing().filter { $0.hasPrefix(".") }, [])
    }

    /// A disk that is really full.
    func testAFullDiskLeavesThePhotoAsItWas() throws {
        let volume = try TestVolume("APFS", in: root, for: self).mountPoint
        let url = try make("a.jpg", bare + [UInt8](repeating: 9, count: 3_000_000), in: volume)
        let inPlace = try make("b.jpg", plain, in: volume)
        let photo = bytes(url)
        let filler = open(volume.appendingPathComponent("filler").path, O_WRONLY | O_CREAT, 0o600)
        for size in [1 << 20, 1 << 14, 1 << 12] {
            let block = [UInt8](repeating: 1, count: size)
            while Darwin.write(filler, block, size) == size {}
        }
        fsync(filler)
        close(filler)
        XCTAssertEqual(refusal(url), "Cannot save the rotation of a.jpg: No space left on device")
        XCTAssertEqual(bytes(url), photo)
        XCTAssertEqual(status(url).st_mtimespec.tv_sec, 1_700_000_000)
        XCTAssertEqual(listing(volume), ["a.jpg", "b.jpg", "filler"])
        // Two bytes may still go into a photo: it is the one or the other.
        let done = (try? turn(inPlace)) != nil
        XCTAssertEqual(bytes(inPlace), done ? try turned(plain) : plain)
    }

    /// Another app saved it while it was written anew, or before: that is what stays.
    func testAPhotoChangedMeanwhileIsLeftAlone() throws {
        let url = try make("a.jpg", bare), other = try turned(bare, by: .down)
        for replaces in [true, false] {
            try Data(bare).write(to: url)
            FileOperations.beforeRewriting = { step in
                if step == "check" { try? Data(other).write(to: url, options: replaces ? .atomic : []) }
                return nil
            }
            XCTAssertEqual(refusal(url), "Cannot save the rotation of a.jpg: it changed meanwhile: try again")
            FileOperations.beforeRewriting = nil
            XCTAssertEqual(bytes(url), other)
            XCTAssertEqual(listing(), ["a.jpg"])
        }
        // In place, too: an app that saves by putting a new file under the name takes the name away from the one written to,
        // which has its old bytes again. Nothing was saved, and nothing says so.
        for step in ["write", "sync"] {
            for isGone in [false, true] {
                try? fm.removeItem(at: url)
                try Data(plain).write(to: url)
                let kept = root.appendingPathComponent("kept.jpg")
                FileOperations.beforeRewriting = {
                    guard $0 == step, !self.fm.fileExists(atPath: kept.path) else { return nil }
                    XCTAssertEqual(rename(url.path, kept.path), 0)
                    if !isGone { try? Data(other).write(to: url) }
                    return nil
                }
                XCTAssertEqual(refusal(url), "Cannot save the rotation of a.jpg: it changed meanwhile: try again", "\(step) \(isGone)")
                FileOperations.beforeRewriting = nil
                XCTAssertEqual(bytes(url), isGone ? [] : other)
                XCTAssertEqual(bytes(kept), plain, "\(step) \(isGone)")
                try fm.removeItem(at: kept)
            }
        }
        // A tag set meanwhile would be lost with the old file.
        try Data(bare).write(to: url)
        FileOperations.beforeRewriting = { step in
            if step == "check" { _ = try? FileOperations().setTags(FileOperations.Tags(names: ["Red"], label: 6), of: url) }
            return nil
        }
        XCTAssertNotNil(refusal(url))
        FileOperations.beforeRewriting = nil
        XCTAssertEqual(FileOperations.tags(of: url).names, ["Red"])
        XCTAssertEqual(bytes(url), bare)

        let shown = FileStamp.read(url)
        try Data(plain).write(to: url)
        XCTAssertEqual(refusal(url, shown: shown), "Cannot save the rotation of a.jpg: it changed meanwhile: try again")
        XCTAssertEqual(bytes(url), plain)
    }

    func testWhatCannotBeWrittenSaysWhy() throws {
        func check(_ url: URL, _ reason: String, line: UInt = #line) {
            let before = bytes(url), stamp = FileOperations.Stamp(status(url))
            XCTAssertEqual(refusal(url, line: line), "Cannot save the rotation of \(url.lastPathComponent): \(reason)", line: line)
            XCTAssertEqual(bytes(url), before, line: line)
            XCTAssertEqual(FileOperations.Stamp(status(url)), stamp, line: line)
        }
        for photo in [plain, bare] {
            let locked = try make("locked.jpg", photo)
            chflags(locked.path, UInt32(UF_IMMUTABLE))
            check(locked, "it is locked")
            let linked = root.appendingPathComponent("link.jpg")
            try fm.createSymbolicLink(at: linked, withDestinationURL: locked)
            check(linked, "it is locked")
            try fm.removeItem(at: linked)
            chflags(locked.path, 0)
            let readOnly = try make("read-only.jpg", photo)
            chmod(readOnly.path, 0o444)
            check(readOnly, "Permission denied")
            try fm.removeItem(at: readOnly)
        }
        check(try make("a.png", Array("\u{89}PNG\r\n\u{1A}\n".utf8)), "only a JPEG can keep one without being recompressed")
        check(try make("empty.jpg", []), "only a JPEG can keep one without being recompressed")
        check(try make("cut.jpg", Array(plain.prefix(40))), "its header is damaged")

        let one = try make("one.jpg", bare), two = root.appendingPathComponent("two.jpg")
        XCTAssertEqual(link(one.path, two.path), 0)
        check(one, "the file has another name too (a hard link), which would keep the old one")

        // A rule against deleting it: it cannot be replaced, but written to.
        for (name, photo) in [("kept.jpg", bare), ("kept too.jpg", plain)] {
            let url = try make(name, photo)
            try dress(url, rule: "deny:delete")
            if photo == bare { check(url, "Permission denied") } else { try turn(url) }
        }
        XCTAssertEqual(listing().filter { $0.hasPrefix(".") }, [])

        let gone = root.appendingPathComponent("gone.jpg")
        XCTAssertEqual(refusal(gone), "gone.jpg is no longer there")

        // A folder nothing can be put into: a photo that has an orientation needs no place there.
        let folder = root.appendingPathComponent("folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let inPlace = try make("plain.jpg", plain, in: folder), grows = try make("bare.jpg", bare, in: folder)
        chmod(folder.path, 0o555)
        defer { chmod(folder.path, 0o755) }
        check(grows, "Permission denied")
        try turn(inPlace)
        XCTAssertEqual(bytes(inPlace), try turned(plain))
    }

    // MARK: Cards

    /// A camera's card keeps no permissions, its dates only to 10 ms or 2 s, and its tags in a file of their own. Each save has a
    /// date of its own, however soon it follows: a cache that knew the photo by the one before would show it wrongly.
    func testOnACard() throws {
        for format in ["ExFAT", "MS-DOS FAT32"] {
            let volume = try TestVolume(format, in: root, name: format, for: self).mountPoint
            for (name, photo) in [("a.jpg", plain), ("b.jpg", bare)] {
                let url = try make(name, photo, in: volume)
                try FileOperations().setTags(FileOperations.Tags(names: ["Red", "★★★"], label: 6), of: url)
                let ops = FileOperations()
                var seen = [try XCTUnwrap(FileStamp.read(url))], expected = photo
                for _ in 0..<3 {
                    let grouped = try turn(url)
                    ops.record(grouped)
                    let done = try XCTUnwrap(grouped.turned)
                    expected = try turned(expected)
                    XCTAssertEqual(bytes(url), expected, "\(format) \(name)")
                    XCTAssertEqual(done.was, seen.last, "\(format) \(name)")
                    XCTAssertEqual(done.now, FileStamp.read(url), "\(format) \(name)")
                    XCTAssertFalse(seen.contains { $0.modified == done.now.modified }, "\(format) \(name)")
                    seen.append(done.now)
                }
                for _ in 0..<3 {
                    let undo = try XCTUnwrap(ops.takeSlowUndo())
                    _ = try ops.finish(undo, with: FileOperations.perform(undo))
                }
                XCTAssertEqual(bytes(url), photo, "\(format) \(name)")
                XCTAssertEqual(FileOperations.tags(of: url).names, ["Red", "★★★"], "\(format) \(name)")
            }
            XCTAssertEqual(listing(volume).filter { !$0.hasPrefix("._") }, ["a.jpg", "b.jpg"])
        }
    }
}
