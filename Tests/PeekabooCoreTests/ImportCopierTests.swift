import os
import XCTest
@testable import PeekabooCore

/// What an import writes, and what it leaves when something goes wrong (#131): a file that has its name is whole, whatever happens.
final class ImportCopierTests: ImportTestCase {
    private let day = "2026-12-26"
    private let folder = "CARD/DCIM/100CANON"

    /// `count` photos on the card `CARD`, of 100 KB and more: several pieces each. Their contents by the path they are to get.
    @discardableResult
    private func shoot(_ count: Int, on card: String = "CARD", first: Int = 1) throws -> [String: Data] {
        var photos: [String: Data] = [:]
        for n in first..<(first + count) {
            let photo = Self.random(100_000 + n)
            try write("\(card)/DCIM/100CANON/IMG_000\(n).CR3", photo, at: noon + Double(n))
            photos["\(day)/IMG_000\(n).CR3"] = photo
        }
        return photos
    }

    /// What is in To, the working folder's files too. Half files, empty folders and leftovers would show.
    private func assertWhole(_ expected: [String: Data], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        assertFiles(to, expected, message, file: file, line: line)
        let folders = Set(contents(to).filter { $0.value == nil }.keys)
        XCTAssertEqual(folders, Set(expected.keys.map { ($0 as NSString).deletingLastPathComponent }).subtracting([""]), message,
                       file: file, line: line)
    }

    private func isThere(_ path: String) -> Bool { FileManager.default.fileExists(atPath: to.appendingPathComponent(path).path) }

    func testAFileHasItsNameOnlyOnceItIsChecked() throws {
        let photos = try shoot(3), checked = OSAllocatedUnfairLock(initialState: [Bool]())
        let report = copy(try plan(["CARD"])) { copier in
            copier.afterWriting = { [self] copy, source in
                let isWhole = FileManager.default.contentsEqual(atPath: copy.path, andPath: source.path)
                let isNamed = isThere("\(day)/\(source.lastPathComponent)")
                checked.withLock { $0.append(isWhole && !isNamed && copy.path.contains("/.peekaboo-import/")) }
            }
        }
        XCTAssertEqual(checked.withLock { $0 }, [true, true, true])
        XCTAssertTrue(report.isAllWell)
        XCTAssertEqual(report.copied, 3)
        XCTAssertEqual(report.bytes, 300_006)
        assertWhole(photos)
    }

    func testACopyThatDiffersIsRemovedAndNamed() throws {
        var photos = try shoot(3)
        let report = copy(try plan(["CARD"])) {
            $0.afterWriting = { copy, source in
                guard source.lastPathComponent == "IMG_0002.CR3", let file = try? FileHandle(forUpdating: copy) else { return }
                try? file.seek(toOffset: 70_000)
                file.write(Data([1, 2, 3, 4]))
                try? file.close()
            }
        }
        photos["\(day)/IMG_0002.CR3"] = nil
        assertWhole(photos)
        XCTAssertEqual(report.copied, 2)
        let volume = ImportPlan.volumeName(of: to)
        XCTAssertEqual(report.failures, ["\(folder)/IMG_0002.CR3: the copy on \(volume) was not the same"])
        XCTAssertTrue(copy(try plan(["CARD"])).isAllWell, "the next import brings it")
    }

    func testABadFileIsNamedAndTheRestGoesOn() throws {
        var photos = try shoot(4)
        // The second reads halfway, the third not at all; one whose folder has no place on the disk is named as well.
        let calls = OSAllocatedUnfairLock(initialState: 0)
        chmod(root.appendingPathComponent("\(folder)/IMG_0003.CR3").path, 0)
        let report = copy(try plan(["CARD"])) {
            $0.reads = { $0.lastPathComponent == "IMG_0002.CR3" && calls.withLock({ $0 += 1; return $0 }) > 1 ? EIO : 0 }
        }
        photos["\(day)/IMG_0002.CR3"] = nil
        if geteuid() != 0 { photos["\(day)/IMG_0003.CR3"] = nil }
        assertWhole(photos)
        XCTAssertEqual(report.failures, ["\(folder)/IMG_0002.CR3: Input/output error", "\(folder)/IMG_0003.CR3: Permission denied"])
        XCTAssertEqual(report.gone, [])
        XCTAssertFalse(report.isAllWell)
        XCTAssertEqual(report.missing, 2)
    }

    func testAFileThatChangesWhileItIsReadIsNamed() throws {
        var photos = try shoot(3)
        let plan = try plan(["CARD"]), calls = OSAllocatedUnfairLock(initialState: 0)
        try setTime(noon + 50, of: root.appendingPathComponent("\(folder)/IMG_0003.CR3"))
        let report = copy(plan) {
            $0.reads = { [self] source in
                if source.lastPathComponent == "IMG_0001.CR3", calls.withLock({ $0 += 1; return $0 }) == 2 {
                    try? setTime(noon + 99, of: source)
                }
                return 0
            }
        }
        photos["\(day)/IMG_0001.CR3"] = nil
        photos["\(day)/IMG_0003.CR3"] = nil
        assertWhole(photos)
        XCTAssertEqual(report.failures, ["\(folder)/IMG_0001.CR3: it changed while it was read",
                                         "\(folder)/IMG_0003.CR3: it changed since it was listed"])
    }

    func testACardTakenOutLeavesNoHalfFile() throws {
        let photos = try shoot(9), others = try shoot(2, on: "OTHER", first: 20).mapKeys { $0 }
        let away = root.appendingPathComponent("away"), card = root.appendingPathComponent("CARD")
        let report = copy(try plan(["CARD", "OTHER"])) {
            $0.lane = { $0.name == "CARD" ? 0 : 1 }
            // A card that is pulled fails like a bad file first, until macOS sees that it is gone.
            $0.reads = { source in
                guard source.path.contains("/CARD/"), source.lastPathComponent == "IMG_0006.CR3" else { return 0 }
                return EIO
            }
            $0.afterFile = { if $0.lastPathComponent == "IMG_0006.CR3" { try? FileManager.default.moveItem(at: card, to: away) } }
        }
        let there = contents(to).compactMapValues { $0 }
        assertWhole(photos.merging(others) { a, _ in a }.filter { there[$0.key] != nil }, "whole files only")
        XCTAssertTrue(others.keys.allSatisfy { there[$0] != nil }, "the other card goes on")
        XCTAssertGreaterThanOrEqual(there.count, 7)
        XCTAssertEqual(report.gone, [.init(source: "CARD", files: 11 - there.count)])
        XCTAssertEqual(report.missing, 11 - there.count)
        XCTAssertEqual(report.failures, [], "none of them is a bad file")
        try FileManager.default.moveItem(at: away, to: card)
        copy(try plan(["CARD", "OTHER"]))
        assertWhole(photos.merging(others) { a, _ in a }, "it goes on when the card is back")
    }

    func testAFullDiskEndsTheImport() throws {
        let photos = try shoot(9), read = OSAllocatedUnfairLock(initialState: Set<String>())
        let report = copy(try plan(["CARD"]), pieceSize: 256 << 10) {
            $0.writes = { _, source in source.lastPathComponent == "IMG_0003.CR3" ? ENOSPC : 0 }
            $0.reads = { source in _ = read.withLock { $0.insert(source.lastPathComponent) }; return 0 }
        }
        assertWhole(photos.filter { $0.key < "\(day)/IMG_0003.CR3" })
        XCTAssertEqual(report.ended, [.init(name: ImportPlan.volumeName(of: to), reason: "is full", files: 7)])
        XCTAssertEqual(report.failures, [])
        XCTAssertLessThan(read.withLock { $0.count }, 9, "nothing more is read than the pieces under way")
        // A file that is too large for the disk ends nothing.
        let other = copy(try plan(["CARD"])) { $0.writes = { _, source in source.lastPathComponent == "IMG_0004.CR3" ? EFBIG : 0 } }
        XCTAssertEqual(other.failures, ["\(folder)/IMG_0004.CR3: File too large"])
        XCTAssertEqual(other.copied, 6)
    }

    func testAFullSecondDiskDoesNotStopTheFirst() throws {
        let photos = try shoot(5), second = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let report = copy(try plan(["CARD"], onto: [to, second])) {
            $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "IMG_0004.CR3" ? ENOSPC : 0 }
        }
        assertWhole(photos)
        assertFiles(second, photos.filter { $0.key < "\(day)/IMG_0004.CR3" })
        XCTAssertEqual(report.copied, 5)
        XCTAssertEqual(report.ended.map(\.files), [2])
        XCTAssertEqual(report.missing, 2)
        XCTAssertEqual(try plan(["CARD"], onto: [to, second]).items.map(\.needs), [[false, true], [false, true]], "only what it lacks")
    }

    func testADiskTakenOutEndsTheImportAndIsNeverMadeAgain() throws {
        try shoot(9)
        let away = root.appendingPathComponent("away"), here = try XCTUnwrap(to)
        let report = copy(try plan(["CARD"])) {
            $0.afterFile = { if $0.lastPathComponent == "IMG_0003.CR3" { try? FileManager.default.moveItem(at: here, to: away) } }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: here.path), "a folder made there could fill the wrong disk")
        XCTAssertEqual(report.ended, [.init(name: "Pictures", reason: "was taken out", files: 6)])
        XCTAssertEqual(report.copied, 3)
        XCTAssertEqual(report.notes, [], "said once")
        // Its disk is back: what the import had to leave there goes with the next one.
        try FileManager.default.moveItem(at: away, to: here)
        XCTAssertTrue(isThere(".peekaboo-import"))
        XCTAssertTrue(copy(try plan(["CARD"])).isAllWell)
        XCTAssertFalse(isThere(".peekaboo-import"))
    }

    /// To goes with the last file, before its disk was told to keep what it got: that is said.
    func testADiskTakenOutAtTheEndIsSaid() throws {
        try shoot(2)
        let away = root.appendingPathComponent("away"), here = try XCTUnwrap(to)
        let report = copy(try plan(["CARD"])) {
            $0.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { try? FileManager.default.moveItem(at: here, to: away) } }
        }
        XCTAssertEqual(report.copied, 2)
        XCTAssertEqual(report.ended, [])
        XCTAssertEqual(report.notes, ["Pictures was taken out before everything was written to it. Import again to see what is missing."])
        XCTAssertFalse(report.isAllWell)
    }

    /// A folder that cannot be opened to have the disk keep it is said; one that has another name by the end can.
    func testAFolderThatIsNotKeptForCertainIsSaid() throws {
        try XCTSkipIf(geteuid() == 0, "root may open everything")
        let photos = try shoot(2), here = try XCTUnwrap(to), day = day
        let report = copy(try plan(["CARD"])) { $0.beforeNaming = { chmod($0.path, 0o300) } }
        chmod(here.appendingPathComponent(day).path, 0o755)
        XCTAssertEqual(report.copied, 2)
        XCTAssertEqual(report.notes, ["\(ImportPlan.volumeName(of: to)) may not have kept everything: Permission denied. "
            + "Import again to see what is missing."])
        assertWhole(photos)
        try FileManager.default.removeItem(at: here.appendingPathComponent(day))
        let renamed = copy(try plan(["CARD"])) {
            $0.afterFile = {
                guard $0.lastPathComponent == "IMG_0002.CR3" else { return }
                try? FileManager.default.moveItem(at: here.appendingPathComponent(day), to: here.appendingPathComponent("Wedding"))
            }
        }
        XCTAssertTrue(renamed.isAllWell, renamed.text)
    }

    /// A photo of each of many days: no more than some folders are open at a time.
    func testManyFolders() throws {
        var photos: [String: Data] = [:]
        for n in 1...40 {
            let photo = Self.random(n)
            try write("\(folder)/IMG_\(n).JPG", photo, at: noon - Double(n) * 86_400)
            photos["\(try ImportFolder("{date}").path(for: noon - Double(n) * 86_400, card: "c"))/IMG_\(n).JPG"] = photo
        }
        func openFiles() -> Int { (0..<Int32(getdtablesize())).count { fcntl($0, F_GETFD) != -1 } }
        let before = openFiles(), most = OSAllocatedUnfairLock(initialState: 0)
        let report = copy(try plan(["CARD"])) { $0.beforeNaming = { _ in let now = openFiles(); most.withLock { $0 = max($0, now) } } }
        XCTAssertTrue(report.isAllWell, report.text)
        assertWhole(photos)
        XCTAssertLessThan(most.withLock { $0 } - before, 30)
        XCTAssertEqual(openFiles(), before, "all are closed")
    }

    /// The report counts each file that is missing once, whatever kept it.
    func testAMissingFileIsCountedOnce() throws {
        try shoot(3)
        let full = copy(try plan(["CARD"])) {
            $0.reads = { $0.lastPathComponent == "IMG_0003.CR3" ? 0 : EIO }
            $0.writes = { _, _ in ENOSPC }
        }
        XCTAssertEqual(full.failures.count, 2)
        XCTAssertEqual(full.ended.map(\.files), [3], "all that are not on it")
        XCTAssertEqual(full.missing, 3)
        // What Stop left is not missing.
        let stopped = copy(try plan(["CARD"])) { copier in
            copier.reads = { $0.lastPathComponent == "IMG_0001.CR3" ? EIO : 0 }
            copier.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { copier.stop() } }
        }
        XCTAssertTrue(stopped.isStopped)
        XCTAssertEqual(stopped.missing, 1)
        // But where nothing took files any more when Stop came, all is.
        let late = copy(try plan(["CARD"])) { copier in
            copier.writes = { _, _ in
                copier.stop()
                return ENOSPC
            }
        }
        XCTAssertEqual(late.missing, 2, "both that the last one left")
        // One whose copies on two disks are both bad.
        let second = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let both = copy(try plan(["CARD"], onto: [to, second])) { $0.writes = { _, source in source.lastPathComponent == "IMG_0001.CR3" ? EFBIG : 0 } }
        XCTAssertEqual(both.missing, 1)
    }

    /// Making a copier asks no disk: that is done on the main thread, and a share may take long to answer.
    func testOnlyRunLooksAtTheDisks() throws {
        let photos = try shoot(1), plan = try plan(["CARD"]), away = root.appendingPathComponent("away")
        try FileManager.default.moveItem(at: to, to: away)
        let copier = ImportCopier(plan)
        try FileManager.default.moveItem(at: away, to: to)
        XCTAssertTrue(copier.run().isAllWell)
        assertWhole(photos)
    }

    func testStopLeavesWholeFilesAndNoEmptyFolder() throws {
        let photos = try shoot(9)
        let none = copy(try plan(["CARD"])) { copier in copier.afterWriting = { _, _ in copier.stop() } }
        XCTAssertTrue(none.isStopped)
        XCTAssertEqual(none.copied, 0)
        assertWhole([:], "no file, no folder")
        let some = copy(try plan(["CARD"])) { copier in
            copier.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { copier.stop() } }
        }
        XCTAssertTrue(some.isStopped)
        XCTAssertEqual(some.text, "Stopped: 2 of 9 files copied and checked. Import goes on where it stopped.")
        assertWhole(photos.filter { $0.key < "\(day)/IMG_0003.CR3" })
        let rest = copy(try plan(["CARD"])) { copier in
            copier.afterFile = { if $0.lastPathComponent == "IMG_0009.CR3" { copier.stop() } }
        }
        XCTAssertEqual(rest.copied, 7)
        XCTAssertFalse(rest.isStopped, "stopped with nothing left is finished")
        assertWhole(photos)
    }

    func testNoNameIsOverwritten() throws {
        var photos = try shoot(3)
        // On a disk with exclusive renames, and as on one without (exFAT).
        for isExclusive in [true, false] {
            FileOperations.renamesExclusively = isExclusive
            defer { FileOperations.renamesExclusively = true }
            let report = copy(try plan(["CARD"])) {
                $0.afterWriting = { [self] _, source in
                    guard source.lastPathComponent == "IMG_0002.CR3" else { return }
                    _ = try? write("Pictures/\(day)/IMG_0002.CR3", Data([1]))
                }
            }
            photos["\(day)/IMG_0002.CR3"] = Data([1])
            assertWhole(photos)
            XCTAssertEqual(report.failures, ["\(folder)/IMG_0002.CR3: its name was taken meanwhile"])
            XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0002 2.CR3"], "the next import gives it a number")
            for item in try FileManager.default.contentsOfDirectory(at: to, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: item)
            }
        }
    }

    func testAFolderRenamedMeanwhileIsMadeAgain() throws {
        let photos = try shoot(4), here = try XCTUnwrap(to), day = day
        let report = copy(try plan(["CARD"])) {
            $0.afterFile = {
                guard $0.lastPathComponent == "IMG_0002.CR3" else { return }
                try? FileManager.default.moveItem(at: here.appendingPathComponent(day), to: here.appendingPathComponent("Wedding"))
            }
        }
        XCTAssertTrue(report.isAllWell)
        assertWhole(photos.mapKeys { $0 < "\(day)/IMG_0003.CR3" ? $0.replacingOccurrences(of: day, with: "Wedding") : $0 })
        // Also when that happens just before a copy gets its name in it.
        for item in try FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: item)
        }
        let isMoved = OSAllocatedUnfairLock(initialState: false)
        let again = copy(try plan(["CARD"], folder: "Shoots/{date}")) {
            $0.beforeNaming = { folder in
                guard !isMoved.withLock({ let was = $0; $0 = true; return was }) else { return }
                try? FileManager.default.moveItem(at: folder.deletingLastPathComponent(), to: here.appendingPathComponent("Away"))
            }
        }
        XCTAssertTrue(again.isAllWell, again.text)
        assertFiles(here, photos.mapKeys { "Shoots/" + $0 })
    }

    func testTheCardIsNeverWrittenTo() throws {
        try shoot(3)
        let card = root.appendingPathComponent("CARD")
        setxattr(card.appendingPathComponent("DCIM/100CANON/IMG_0001.CR3").path, "com.example.tag", "red", 3, 0, 0)
        /// Everything `lstat` says of each file and folder of the card; their times of access set to long ago first, as reading sets
        /// them anew only then.
        func snapshot(settingAccess: Bool = false) throws -> [String: String] {
            var all: [String: String] = [:]
            for path in try [""] + FileManager.default.subpathsOfDirectory(atPath: card.path) {
                let path = card.path + "/" + path
                if settingAccess {
                    var times = [timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))]
                    utimensat(AT_FDCWD, path, &times, 0)
                }
                var st = stat()
                XCTAssertEqual(lstat(path, &st), 0)
                all[path] = "\(st)"
            }
            return all
        }
        // Known by its content, which is read for it: the time of the copy there differs.
        try write("Pictures/\(day)/IMG_0002.CR3", data("\(folder)/IMG_0002.CR3"), at: noon + 1_000)
        for path in ["DCIM/100CANON", "DCIM", ""] { chmod(card.appendingPathComponent(path).path, 0o555) }
        _ = try snapshot(settingAccess: true)
        // (Looking through the folders for the snapshot sets their times of access again: they are read once more, then stay.)
        let before = try snapshot()
        let plan = try plan(["CARD"])
        XCTAssertEqual(plan.items.count, 2)
        XCTAssertTrue(copy(plan).isAllWell)
        for (path, state) in try snapshot() { XCTAssertEqual(state, before[path], path) }
    }

    func testNothingOfACopyIsInThePageCache() throws {
        let photo = Self.random(5_000_001)
        try write("\(folder)/IMG_0001.CR3", photo)
        copy(try plan(["CARD"]), pieceSize: 8 << 20)
        let copied = to.appendingPathComponent("\(day)/IMG_0001.CR3").path
        let file = open(copied, O_RDONLY)
        defer { close(file) }
        let memory = try XCTUnwrap(mmap(nil, photo.count, PROT_READ, MAP_SHARED, file, 0))
        defer { munmap(memory, photo.count) }
        let page = Int(getpagesize())
        var pages = [CChar](repeating: 0, count: (photo.count + page - 1) / page)
        XCTAssertEqual(mincore(memory, photo.count, &pages), 0)
        XCTAssertEqual(pages.count { $0 & CChar(MINCORE_INCORE) != 0 }, 0, "or the check would have asked the memory, not the disk")
    }

    func testTimesAndTagsComeAlong() throws {
        try shoot(1)
        let source = root.appendingPathComponent("\(folder)/IMG_0001.CR3")
        let tag = "com.apple.metadata:_kMDItemUserTags"
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Red\n6", "Rating 3"], format: .binary, options: 0)
        _ = tags.withUnsafeBytes { setxattr(source.path, tag, $0.baseAddress, $0.count, 0, 0) }
        var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: Int(noon), tv_nsec: 123_456_789)]
        XCTAssertEqual(utimensat(AT_FDCWD, source.path, &times, 0), 0)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: noon - 7)], ofItemAtPath: source.path)
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)  // as a photo that is protected in the camera
        XCTAssertTrue(copy(try plan(["CARD"])).isAllWell)
        let copied = to.appendingPathComponent("\(day)/IMG_0001.CR3")
        var from = stat(), into = stat()
        XCTAssertEqual(stat(source.path, &from), 0)
        XCTAssertEqual(stat(copied.path, &into), 0)
        XCTAssertEqual(into.st_mtimespec.tv_sec, from.st_mtimespec.tv_sec)
        XCTAssertEqual(into.st_mtimespec.tv_nsec, 123_456_789)
        XCTAssertEqual(into.st_birthtimespec.tv_sec, Int(noon) - 7)
        XCTAssertEqual(into.st_flags & UInt32(UF_IMMUTABLE), 0, "it arrives unlocked")
        var found = Data(count: tags.count)
        XCTAssertEqual(found.withUnsafeMutableBytes { getxattr(copied.path, tag, $0.baseAddress, $0.count, 0, 0) }, tags.count)
        XCTAssertEqual(found, tags)
    }

    func testLeftoversOfACrashGo() throws {
        let photos = try shoot(1)
        for _ in 0..<2 { try write("Pictures/.peekaboo-import/\(UUID().uuidString)") }
        try write("Pictures/.peekaboo-import/lock", Data())
        XCTAssertTrue(copy(try plan(["CARD"])).isAllWell)
        assertWhole(photos)
        // Not through a link, whatever it leads to.
        let elsewhere = try write("Elsewhere/\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: to.appendingPathComponent(".peekaboo-import"),
                                                   withDestinationURL: elsewhere.deletingLastPathComponent())
        try shoot(1, first: 2)
        XCTAssertNotNil(copy(try plan(["CARD"])).refused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    func testASecondImportIntoTheFolderIsRefused() throws {
        let photos = try shoot(3), second = OSAllocatedUnfairLock(initialState: [String?]())
        let plan = try plan(["CARD"])
        let report = copy(plan) {
            $0.afterWriting = { copy, _ in
                let report = ImportCopier(plan).run()
                second.withLock { $0.append(report.refused) }
                XCTAssertEqual(report.text, "Another Peekaboo is importing into this folder.")
                XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "and it deletes nothing of the first")
            }
        }
        XCTAssertEqual(second.withLock { $0.count }, 3)
        XCTAssertTrue(report.isAllWell)
        assertWhole(photos)
    }

    func testTwoCardsAreReadAtOnce() throws {
        let photos = try shoot(2).merging(shoot(2, on: "OTHER", first: 5)) { a, _ in a }
        // Each card's first read waits for the other card's.
        let met = Rendezvous(count: 2)
        let report = copy(try plan(["CARD", "OTHER"])) {
            $0.lane = { $0.name == "CARD" ? 0 : 1 }
            $0.reads = { met.arrive(String($0.path.contains("/CARD/"))) ? 0 : ETIMEDOUT }
        }
        XCTAssertEqual(report.failures, [])
        assertWhole(photos)
        // Two folders of one disk are read one after another.
        let apart = Rendezvous(count: 2, seconds: 0)
        for item in try FileManager.default.contentsOfDirectory(at: to, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: item)
        }
        let one = copy(try plan(["CARD", "OTHER"])) { $0.reads = { apart.arrive(String($0.path.contains("/CARD/"))) ? 0 : EIO } }
        XCTAssertEqual(one.failures.count, 2, "the second folder's reads begin when the first is through: \(one.failures)")
    }

    /// Threads that wait for each other.
    private final class Rendezvous: @unchecked Sendable {
        private let condition = NSCondition()
        private var names: Set<String> = []
        private let count: Int, seconds: Double
        init(count: Int, seconds: Double = 30) { (self.count, self.seconds) = (count, seconds) }

        func arrive(_ name: String) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            names.insert(name)
            condition.broadcast()
            let end = Date(timeIntervalSinceNow: seconds)
            while names.count < count { if !condition.wait(until: end) { break } }
            return names.count >= count
        }
    }

    func testProgressEndsAtEverything() throws {
        try shoot(4)
        let plan = try plan(["CARD"]), copier = ImportCopier(plan, pieceSize: 64 << 10)
        let seen = OSAllocatedUnfairLock(initialState: [ImportCopier.Progress]())
        copier.afterFile = { [unowned copier] _ in let now = copier.progress; seen.withLock { $0.append(now) } }
        copier.reads = { $0.lastPathComponent == "IMG_0002.CR3" ? EIO : 0 }
        _ = copier.run()
        let all = seen.withLock { $0 }
        XCTAssertEqual(all.map(\.files), [1, 1, 2, 3])
        XCTAssertEqual(all.map(\.bytes), [100_001, 100_001, 300_006, 400_010], "a file that failed counts as passed")
        XCTAssertGreaterThan(all[0].bytesPerSecond, 0)
        XCTAssertGreaterThan(try XCTUnwrap(all[0].secondsLeft), 0)
        XCTAssertEqual(all[3].secondsLeft, 0)
    }

    func testAFileWithoutAByteAndOneWithoutAnExtensionAreCopied() throws {
        try write("\(folder)/EMPTY.JPG", Data())
        try write("\(folder)/README", Data([7]))
        try write("\(folder)/사진 1.JPG", Data([8]))
        XCTAssertTrue(copy(try plan(["CARD"])).isAllWell)
        assertWhole(["\(day)/EMPTY.JPG": Data(), "\(day)/README": Data([7]), "\(day)/사진 1.JPG": Data([8])])
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
    }

    func testTheReportSaysWhatHappened() {
        var report = ImportReport()
        (report.copied, report.total, report.seconds) = (2_226, 2_226, 660)
        XCTAssertEqual(report.text, "2,226 files copied and checked in 11 min.")
        XCTAssertTrue(report.isAllWell)
        report.copied = 2_224
        report.failures = ["EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3: Input/output error", "b"]
        report.missing = 2
        XCTAssertFalse(report.isAllWell)
        XCTAssertEqual(report.text, "2,224 files copied and checked in 11 min.\n2 files were not copied:\n"
            + "EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3: Input/output error\nb")
        report.failures = ["a"]
        report.gone = [.init(source: "EOS_DIGITAL", files: 812)]
        report.ended = [.init(name: "Macintosh HD", reason: "is full", files: 1)]
        report.notes = ["A note."]
        (report.isStopped, report.copied) = (true, 412)
        XCTAssertEqual(report.text, """
            Stopped: 412 of 2,226 files copied and checked. Import goes on where it stopped.
            Macintosh HD is full: 1 file is not on it.
            EOS_DIGITAL was taken out: 812 files not copied. Put it back and press Import: what is there already is skipped.
            1 file was not copied:
            a
            A note.
            """)
        XCTAssertEqual([0, 42.4, 59.6, 3_600, 3_900, 7_500].map(ImportReport.duration), ["1 s", "42 s", "1 min", "1 h", "1 h 5 min", "2 h 5 min"])
    }
}

private extension Dictionary {
    func mapKeys(_ change: (Key) -> Key) -> [Key: Value] { Dictionary(uniqueKeysWithValues: map { (change($0.key), $0.value) }) }
}
