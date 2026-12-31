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
        let volume = disk(of: to)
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
        XCTAssertEqual(report.ended, [.init(name: disk(of: to), reason: "is full", files: 7)])
        XCTAssertEqual(report.failures, [])
        XCTAssertLessThan(read.withLock { $0.count }, 9, "nothing more is read than the pieces under way")
        // A file that is too large for the disk ends nothing.
        let other = copy(try plan(["CARD"])) { $0.writes = { _, source in source.lastPathComponent == "IMG_0004.CR3" ? EFBIG : 0 } }
        XCTAssertEqual(other.failures, ["\(folder)/IMG_0004.CR3: File too large"])
        XCTAssertEqual(other.copied, 6)
    }

    /// Both disks get every file from one read of it.
    func testOneReadFeedsBothDisks() throws {
        let photos = try shoot(5), backup = try addBackup(), reads = OSAllocatedUnfairLock(initialState: [String: Int]())
        func count(_ source: URL) -> Int32 {
            reads.withLock { $0[source.lastPathComponent, default: 0] += 1 }
            return 0
        }
        XCTAssertTrue(copy(try plan(["CARD"], folder: "one")) { $0.reads = count }.isAllWell)
        let alone = reads.withLock { reads in
            defer { reads = [:] }
            return reads
        }
        let report = copy(try plan(["CARD"], onto: [to, backup])) { $0.reads = count }
        XCTAssertEqual(reads.withLock { $0 }, alone)
        assertFiles(to, photos.merging(photos.mapKeys { $0.replacingOccurrences(of: day, with: "one") }) { a, _ in a })
        assertFiles(backup, photos)
        XCTAssertTrue(report.isAllWell)
        XCTAssertEqual(report.copied, 5)
        XCTAssertEqual(report.bytes, 500_015, "each file counts once")
        XCTAssertEqual(report.text, "5 files copied to 2 disks and checked in 1 s.")
        // Not known to be two disks: not said.
        let made = disk
        disk = { made($0).map { .init(name: $0.name, pool: $0.pool, free: $0.free) } }
        XCTAssertEqual(copy(try plan(["CARD"], folder: "two", onto: [to, backup])).text, "5 files copied to 2 places and checked in 1 s.")
    }

    /// One disk is full, can only be read or is taken out: the other one gets everything, and which has what is said.
    func testOneDiskThatEndsDoesNotStopTheOther() throws {
        let photos = try shoot(5), backup = try addBackup(), here = try XCTUnwrap(to), away = root.appendingPathComponent("away")
        for (bad, good, names) in [(backup, here, ["Backup", "Macintosh HD"]), (here, backup, ["Macintosh HD", "Backup"])] {
            for (code, reason) in [(ENOSPC, "is full"), (EROFS, "can only be read"), (ENXIO, "was taken out")] {
                let read = OSAllocatedUnfairLock(initialState: Set<String>()), ended = OSAllocatedUnfairLock(initialState: [[String]]())
                let report = copy(try plan(["CARD"], onto: [here, backup])) { copier in
                    copier.reads = { source in _ = read.withLock { $0.insert(source.lastPathComponent) }; return 0 }
                    copier.writes = { copy, source in
                        guard copy.path.contains("/\(bad.lastPathComponent)/"), source.lastPathComponent == "IMG_0004.CR3" else { return 0 }
                        if code == ENXIO { try? FileManager.default.moveItem(at: bad, to: away) }
                        return code
                    }
                    copier.afterFile = { [unowned copier] _ in let now = copier.progress.ended; ended.withLock { $0.append(now) } }
                }
                if code == ENXIO { try FileManager.default.moveItem(at: away, to: bad) }
                assertFiles(good, photos, "\(bad.lastPathComponent) \(reason)")
                XCTAssertEqual(contents(bad).compactMapValues { $0 }.keys.filter { !$0.hasPrefix(".") }.sorted(),
                               photos.keys.sorted().filter { $0 < "\(day)/IMG_0004.CR3" })
                XCTAssertEqual(report.text, "5 files copied to \(names[1]) and checked in 1 s.\n\(names[0]) \(reason): 2 files are not on it.")
                XCTAssertEqual(report.missing, 2)
                XCTAssertFalse(report.isAllWell)
                XCTAssertEqual(ended.withLock { $0 }, [[], [], [], ["\(names[0]) \(reason)"], ["\(names[0]) \(reason)"]], "said at once")
                XCTAssertEqual(read.withLock { $0.count }, 5)
                // The next import brings only what it lacks, and reads nothing for a disk that takes nothing.
                let rest = try plan(["CARD"], onto: [here, backup])
                XCTAssertEqual(rest.items.map(\.needs), Array(repeating: [bad == here, bad == backup], count: 2))
                read.withLock { $0 = [] }
                let again = copy(rest, pieceSize: 256 << 10) {
                    $0.reads = { source in _ = read.withLock { $0.insert(source.lastPathComponent) }; return 0 }
                    $0.writes = { _, _ in ENOSPC }
                }
                XCTAssertEqual(again.text, "0 files copied and checked in 1 s.\n\(names[0]) is full: 2 files are not on it.")
                let last = copy(rest)
                XCTAssertEqual(last.text, "2 files copied to \(names[0]) and checked in 1 s.")
                XCTAssertTrue(last.isAllWell)
                assertFiles(bad, photos)
                for folder in [here, backup] {
                    for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                        try FileManager.default.removeItem(at: item)
                    }
                }
            }
        }
    }

    /// A file that only a disk which takes nothing more lacks is not read; it counts as passed.
    func testNothingIsReadForADiskThatIsFull() throws {
        try shoot(9)
        let backup = try addBackup(), read = OSAllocatedUnfairLock(initialState: Set<String>())
        copy(try plan(["CARD"]))
        try FileManager.default.removeItem(at: to.appendingPathComponent("\(day)/IMG_0009.CR3"))
        let copier = ImportCopier(try plan(["CARD"], onto: [to, backup]), pieceSize: 256 << 10)
        copier.reads = { source in _ = read.withLock { $0.insert(source.lastPathComponent) }; return 0 }
        copier.writes = { copy, _ in copy.path.contains("/Backup/") ? ENOSPC : 0 }
        var report = copier.run()
        report.seconds = 1  // for the text
        let files = read.withLock { $0 }
        XCTAssertTrue(files.contains("IMG_0009.CR3"), "To lacks it")
        XCTAssertLessThan(files.count, 9)
        XCTAssertEqual(report.text, "1 file copied to Macintosh HD and checked in 1 s.\nBackup is full: 9 files are not on it.")
        XCTAssertEqual(copier.progress.bytes, copier.plan.bytes)
    }

    /// What one place alone did not get is said with that place.
    func testAFileThatOnePlaceDidNotGetIsNamedWithIt() throws {
        try shoot(3)
        let backup = try addBackup()
        let report = copy(try plan(["CARD"], onto: [to, backup])) {
            $0.reads = { $0.lastPathComponent == "IMG_0001.CR3" ? EIO : 0 }
            $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "IMG_0002.CR3" ? EFBIG : 0 }
        }
        XCTAssertEqual(report.text, """
            1 file copied and checked in 1 s.
            1 file was not copied:
            \(folder)/IMG_0001.CR3: Input/output error
            1 file was not copied to Backup:
            \(folder)/IMG_0002.CR3: File too large
            """)
        XCTAssertEqual(report.missing, 2)
        // To has all of them then.
        let next = copy(try plan(["CARD"], onto: [to, backup])) {
            $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "IMG_0002.CR3" ? EFBIG : 0 }
        }
        XCTAssertEqual(next.text, """
            1 file copied to Macintosh HD and checked in 1 s.
            1 file was not copied to Backup:
            \(folder)/IMG_0002.CR3: File too large
            """)
    }

    /// Both places have everything, but not all of it came now; and what could not be looked at is on neither.
    func testWhatEachPlaceGotIsSaid() throws {
        try shoot(3)
        let backup = try addBackup()
        copy(try plan(["CARD"]))
        try shoot(1, first: 7)
        let mixed = copy(try plan(["CARD"], onto: [to, backup]))
        XCTAssertEqual(mixed.text, "4 files copied and checked in 1 s: 1 to Macintosh HD, 4 to Backup.")
        XCTAssertTrue(mixed.isAllWell)
        try shoot(1, first: 8)
        var both = copy(try plan(["CARD"], onto: [to, backup]))
        XCTAssertEqual(both.destination, " to 2 disks")
        both.unread = ["CARD/DCIM/101CANON: Input/output error"]
        XCTAssertFalse(both.isAllWell)
        XCTAssertEqual(both.text, """
            1 file copied and checked in 1 s.
            This could not be read, and nothing of it was copied:
            CARD/DCIM/101CANON: Input/output error
            """)
        // Stop: nothing is said of either.
        try shoot(1, first: 9)
        try shoot(1, on: "OTHER", first: 1)
        let stopped = copy(try plan(["CARD", "OTHER"], onto: [to, backup])) { copier in copier.afterFile = { _ in copier.stop() } }
        XCTAssertEqual(stopped.text, "Stopped: 1 of 2 files copied and checked. Import goes on where it stopped.")
        XCTAssertEqual(stopped.destination, "")
    }

    /// One disk has both places: the folder says which one lacks files.
    func testAFullDiskWithBothPlacesNamesTheFolder() throws {
        try shoot(3)
        let backup = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let plan = try plan(["CARD"], onto: [to, backup])
        let report = copy(plan) {
            $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent > "IMG_0002" ? ENOSPC : 0 }
        }
        XCTAssertEqual(report.text, "3 files copied to Pictures and checked in 1 s.\n\(disk(of: to)) is full: 2 files are not in Backup.")
        XCTAssertEqual(copy(try self.plan(["CARD"], onto: [to, backup])).text, "2 files copied to Backup and checked in 1 s.")
        XCTAssertEqual(copy(try self.plan(["CARD"], folder: "x", onto: [to, backup])).text, "3 files copied to 2 places and checked in 1 s.")
    }

    /// A disk that may not have kept what it got does not have everything.
    func testADiskThatMayNotHaveKeptEverythingIsNotNamed() throws {
        try XCTSkipIf(geteuid() == 0, "root may open everything")
        let photos = try shoot(2), backup = try addBackup(), day = day
        let report = copy(try plan(["CARD"], onto: [to, backup])) {
            $0.beforeNaming = { if $0.path.contains("/Backup/") { chmod($0.path, 0o300) } }
        }
        chmod(backup.appendingPathComponent(day).path, 0o755)
        XCTAssertEqual(report.text, "2 files copied to Macintosh HD and checked in 1 s.\n"
            + "Backup may not have kept everything: Permission denied. Import again to see what is missing.")
        assertFiles(to, photos)
        assertFiles(backup, photos)
        // The same when it is taken out with the last file.
        let away = root.appendingPathComponent("away")
        let gone = copy(try plan(["CARD"], folder: "x", onto: [to, backup])) {
            $0.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { try? FileManager.default.moveItem(at: backup, to: away) } }
        }
        XCTAssertEqual(gone.text, "2 files copied to Macintosh HD and checked in 1 s.\n"
            + "Backup was taken out before everything was written to it. Import again to see what is missing.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    /// The disk of the backup answers the last flush with an error, or goes while it flushes, when the bar is full already: then it
    /// is not said to have everything. Only where there is no such flush does a lesser one do.
    func testALastFlushThatFailsIsSaid() throws {
        let photos = try shoot(2), backup = try addBackup(), away = root.appendingPathComponent("away")
        var folder = 0
        func text(_ flushes: @escaping (URL) -> Int32) throws -> String {
            folder += 1
            return copy(try plan(["CARD"], folder: "\(folder)", onto: [to, backup])) {
                $0.flushes = { $0.path.hasPrefix(backup.path + "/") && $0.lastPathComponent == "lock" ? flushes($0) : 0 }
            }.text
        }
        let both = "2 files copied to 2 disks and checked in 1 s.", one = "2 files copied to Macintosh HD and checked in 1 s.\n"
        XCTAssertEqual(try text { _ in 0 }, both)
        for code in [ENOTSUP, EINVAL, ENOTTY] { XCTAssertEqual(try text { _ in code }, both, "a server") }
        XCTAssertEqual(try text { _ in EIO },
                       one + "Backup may not have kept everything: Input/output error. Import again to see what is missing.")
        for code in [ENXIO, 0] {
            XCTAssertEqual(try text { _ in
                try? FileManager.default.moveItem(at: backup, to: away)
                return code
            }, one + "Backup was taken out before everything was written to it. Import again to see what is missing.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            try FileManager.default.moveItem(at: away, to: backup)
        }
        assertFiles(to, Dictionary(uniqueKeysWithValues: (1...folder).flatMap { n in
            photos.map { ($0.key.replacingOccurrences(of: day, with: "\(n)"), $0.value) }
        }))
    }

    /// A copy that its disk did not keep gets no name.
    func testACopyThatIsNotFlushedIsNamed() throws {
        let photos = try shoot(2), backup = try addBackup()
        for (code, isKept) in [(EIO, false), (ENOTSUP, true)] {
            let report = copy(try plan(["CARD"], folder: "\(code)", onto: [to, backup])) {
                $0.flushes = { $0.path.hasPrefix(backup.path + "/") && $0.lastPathComponent != "lock" ? code : 0 }
            }
            XCTAssertEqual(report.text, isKept ? "2 files copied to 2 disks and checked in 1 s." : """
                2 files copied to Macintosh HD and checked in 1 s.
                2 files were not copied to Backup:
                \(folder)/IMG_0001.CR3: Input/output error
                \(folder)/IMG_0002.CR3: Input/output error
                """)
        }
        assertFiles(backup, photos.mapKeys { $0.replacingOccurrences(of: day, with: "\(ENOTSUP)") })
    }

    /// Two cards are copied as the disk goes, and the folder where it was mounted stays: nothing is left in it, also when one card's
    /// folder is still in the other's as that one takes its own away.
    func testNoFolderIsMadeWhereADiskWas() throws {
        try shoot(1, on: "A")
        try shoot(1, on: "B")
        let here = try XCTUnwrap(to), away = root.appendingPathComponent("away")
        let begun = DispatchSemaphore(value: 0), first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
        let end = DispatchSemaphore(value: 0)
        let report = copy(try plan(["A", "B"], folder: "{year}/{card}")) {
            $0.lane = { $0.name == "A" ? 0 : 1 }
            $0.afterWriting = { _, source in
                guard source.path.contains("/A/") else {
                    begun.signal()
                    return first.wait()
                }
                begun.wait()  // a card that begins without the folder ends at once
                try? FileManager.default.moveItem(at: here, to: away)
                try? FileManager.default.createDirectory(at: here, withIntermediateDirectories: false)
            }
            $0.beforeNaming = { folder in
                if folder.lastPathComponent == "A" { first.signal(); second.wait() } else { second.signal(); end.wait() }
            }
            $0.afterFile = { if $0.path.contains("/A/") { first.signal(); end.signal() } else { second.signal() } }
        }
        XCTAssertEqual(contents(here).keys.sorted(), [])
        XCTAssertEqual(contents(away).keys.filter { ["A", "B"].contains(($0 as NSString).lastPathComponent) }, [], "nor in the folder itself")
        XCTAssertEqual(report.text, "0 files copied and checked in 1 s.\nPictures was taken out: 2 files are not on it.")
    }

    /// A folder that somebody moves or renames meanwhile is called by its name: the startup disk is not taken out.
    func testAFolderThatIsMovedIsNoDiskThatIsTakenOut() throws {
        try shoot(3)
        let backup = try addBackup(), here = try XCTUnwrap(to), away = root.appendingPathComponent("away")
        for (name, text) in [("IMG_0001.CR3", "3 files copied to Backup and checked in 1 s.\nPictures was moved or renamed: 2 files are not in it."),
                             ("IMG_0003.CR3", "3 files copied to Backup and checked in 1 s.\nPictures was moved or renamed before everything "
                                 + "was written to it. Import again to see what is missing.")] {
            let report = copy(try plan(["CARD"], onto: [here, backup])) {
                $0.wentWithItsDisk = nil
                $0.afterFile = { if $0.lastPathComponent == name { try? FileManager.default.moveItem(at: here, to: away) } }
            }
            XCTAssertEqual(report.text, text)
            XCTAssertFalse(FileManager.default.fileExists(atPath: away.path + "/.peekaboo-import"), "nothing half done stays in it")
            try FileManager.default.moveItem(at: away, to: here)
            for place in [here, backup] { try FileManager.default.removeItem(at: place.appendingPathComponent(day)) }
        }
        // In the middle of a file.
        let half = copy(try plan(["CARD"], onto: [here, backup])) {
            $0.wentWithItsDisk = nil
            $0.afterWriting = { if $1.lastPathComponent == "IMG_0002.CR3" { try? FileManager.default.moveItem(at: here, to: away) } }
        }
        XCTAssertEqual(half.text, "3 files copied to Backup and checked in 1 s.\nPictures was moved or renamed: 2 files are not in it.")
        XCTAssertEqual(contents(away).keys.sorted(), [day, day + "/IMG_0001.CR3"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: away.path + "/.peekaboo-import"))
        try FileManager.default.moveItem(at: away, to: here)
        for place in [here, backup] { try FileManager.default.removeItem(at: place.appendingPathComponent(day)) }
        let plan = try plan(["CARD"], onto: [here, backup])
        try FileManager.default.moveItem(at: here, to: away)
        XCTAssertEqual(copy(plan).text, "Pictures is not there. Its disk may not be connected.")
        assertFiles(backup, [:])
    }

    /// Nothing is copied to one disk while the other one is not there.
    func testNothingBeginsWithoutBothDisks() throws {
        try shoot(2)
        let backup = try addBackup(), away = root.appendingPathComponent("away"), plan = try plan(["CARD"], onto: [to, backup])
        try FileManager.default.moveItem(at: backup, to: away)
        XCTAssertEqual(copy(plan).text, "Backup is not there. Its disk may not be connected.")
        // Another folder at its path, as one that stayed on the startup disk.
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        XCTAssertEqual(copy(plan).text, "Backup is not there. Its disk may not be connected.")
        XCTAssertEqual(contents(backup).count, 0)
        assertWhole([:], "nor is anything made in To")
        // Somebody else's import runs there.
        try FileManager.default.removeItem(at: backup)
        try FileManager.default.moveItem(at: away, to: backup)
        let others = try self.plan(["CARD"], onto: [backup])
        copy(others) {
            $0.afterWriting = { [self] _, _ in XCTAssertEqual(copy(plan).text, "Another Peekaboo is importing into Backup.") }
        }
        assertWhole([:])
    }

    /// When a disk ends, how long the rest takes is counted anew: that disk may have been the slow one.
    func testTheSpeedIsCountedAnewWhenADiskEnds() throws {
        try shoot(4)
        let backup = try addBackup(), copier = ImportCopier(try plan(["CARD"], onto: [backup, to]), pieceSize: 64 << 10)
        let seen = OSAllocatedUnfairLock(initialState: [Bool]())
        copier.writes = { [unowned copier] copy, source in
            guard source.lastPathComponent == "IMG_0003.CR3" else { return 0 }
            // (The second disk is written to after the first.)
            seen.withLock { $0.append(copier.progress.secondsLeft != nil) }
            return copy.path.contains("/Backup/") ? ENOSPC : 0
        }
        _ = copier.run()
        XCTAssertEqual(Array(seen.withLock { $0 }.prefix(2)), [true, false])
        XCTAssertEqual(copier.progress.bytes, copier.plan.bytes)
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
        try write("Pictures/.peekaboo-import/\(UUID().uuidString)")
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
        XCTAssertEqual(report.notes, ["\(disk(of: to)) may not have kept everything: Permission denied. "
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

    /// A card may be taken out while another one is still read once every file of the plan is copied from it wherever it was missing,
    /// is closed, and every disk has been told to keep what it got. Not before, and not when one file is missing somewhere.
    func testACardIsDoneOnceAllOfItIsKept() throws {
        try shoot(2)
        try shoot(1, on: "OTHER", first: 5)
        let backup = try addBackup()
        /// What of `CARD` was done when its last file was through, when the disks were told to keep what they have, and before `OTHER`
        /// was read; and how it ended.
        func done(folder: String, _ prepare: (ImportCopier) -> Void = { _ in }) throws -> (seen: [String], end: Int?, report: ImportReport) {
            let seen = OSAllocatedUnfairLock(initialState: [String]()), through = DispatchSemaphore(value: 0)
            var made: ImportCopier?
            let report = copy(try plan(["CARD", "OTHER"], folder: folder, onto: [to, backup])) { copier in
                made = copier
                XCTAssertEqual(copier.done, [:])
                @Sendable func note(_ what: String, _ copier: ImportCopier) {
                    let isDone = copier.done[0] != nil
                    seen.withLock { $0.append(what + (isDone ? " done" : "")) }
                }
                copier.lane = { $0.name == "CARD" ? 0 : 1 }
                prepare(copier)
                let flushes = copier.flushes, reads = copier.reads
                copier.flushes = { [unowned copier] file in
                    if file.lastPathComponent == "lock" { note(file.path.contains("/Backup/") ? "Backup" : "To", copier) }
                    return flushes?(file) ?? 0
                }
                // (The other card's lane begins once this one's worker is over: it is told by the last thing that it does.)
                copier.reads = { source in
                    guard source.path.contains("/OTHER/") else { return reads?(source) ?? 0 }
                    through.wait()
                    through.signal()
                    return 0
                }
                copier.afterFile = { [unowned copier] source in
                    guard source.lastPathComponent == "IMG_0002.CR3" else { return }
                    note("last file", copier)
                    // `CARD` is done, or is known not to be, once its worker is over.
                    DispatchQueue.global().async {
                        while copier.progress.bytesPerSecond > 0 { usleep(1_000) }  // (only of lanes that work)
                        note("then", copier)
                        through.signal()
                    }
                }
            }
            return (seen.withLock { $0 }, made?.done[0], report)
        }
        let whole = try done(folder: "a")
        XCTAssertEqual(whole.seen.prefix(4), ["last file", "To", "Backup", "then done"])
        XCTAssertEqual(whole.end, 2)
        XCTAssertEqual(whole.report.text, "3 files copied to 2 disks and checked in 1 s.")
        // One place did not get one of them, one file could not be read, or a disk may not have kept them.
        let lacking = try done(folder: "b") {
            $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "IMG_0001.CR3" ? EIO : 0 }
        }
        let unread = try done(folder: "c") { $0.reads = { $0.lastPathComponent == "IMG_0001.CR3" ? EIO : 0 } }
        for (n, one) in [lacking, unread].enumerated() {
            XCTAssertEqual(one.seen.prefix(2), ["last file", "then"], "\(n)")
            XCTAssertNil(one.end, "\(n)")
            XCTAssertEqual(one.report.missing, 1, "\(n)")
        }
        let unkept = try done(folder: "d") { $0.flushes = { $0.lastPathComponent == "lock" && $0.path.contains("/Backup/") ? EIO : 0 } }
        XCTAssertEqual(unkept.seen.prefix(4), ["last file", "To", "Backup", "then"])
        XCTAssertNil(unkept.end)
    }

    /// The import ends while the last file of a card is read, and the file before it was copied: that card is not done.
    func testACardWhoseLastFileIsLeftOutIsNotDone() throws {
        try shoot(3)
        try shoot(1, on: "OTHER", first: 5)
        /// What is done after an import that `end` ends while the last file of `CARD` is read, and `OTHER` waits or is written.
        func done(folder: String, writesOther: Bool, _ end: @escaping (ImportCopier) -> Void) throws -> ([Int: Int]?, ImportReport) {
            let before = DispatchSemaphore(value: 0), last = DispatchSemaphore(value: 0)
            var made: ImportCopier?
            // (Each file in one piece, its last one.)
            let report = copy(try plan(["CARD", "OTHER"], folder: folder), pieceSize: 1 << 20) { copier in
                made = copier
                copier.lane = { $0.name == "CARD" ? 0 : 1 }
                copier.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { before.signal() } }
                copier.writes = { _, source in source.path.contains("/OTHER/") ? ENOSPC : 0 }
                copier.reads = { [unowned copier] source in
                    if source.path.contains("/OTHER/") {
                        last.wait()
                        last.signal()
                    } else if source.lastPathComponent == "IMG_0003.CR3" {
                        before.wait()
                        if writesOther { last.signal() }
                        end(copier)
                        if !writesOther { last.signal() }
                    }
                    return 0
                }
            }
            return (made?.done, report)
        }
        let stopped = try done(folder: "a", writesOther: false) { $0.stop() }
        XCTAssertEqual(stopped.0, [:])
        XCTAssertTrue(stopped.1.isStopped)
        XCTAssertEqual(stopped.1.copied, 2)
        // The other card's worker finds To full.
        let full = try done(folder: "b", writesOther: true) { copier in
            while copier.progress.ended.isEmpty { usleep(1_000) }
        }
        XCTAssertEqual(full.0, [:])
        XCTAssertEqual(full.1.copied, 2)
    }

    /// Of a card that has nothing to copy nothing is read, so it is done from the start; the last one is not said to be done, as the
    /// end of the import is what has the disks keep it.
    func testACardWithNothingToCopyIsDone() throws {
        try shoot(1)
        try copy(plan(["CARD"]))
        try shoot(1, on: "OTHER", first: 5)
        let made = OSAllocatedUnfairLock<ImportCopier?>(initialState: nil), seen = OSAllocatedUnfairLock(initialState: [[Int: Int]]())
        copy(try plan(["CARD", "OTHER"])) { copier in
            made.withLock { $0 = copier }
            copier.reads = { [unowned copier] _ in
                let done = copier.done
                seen.withLock { $0.append(done) }
                return 0
            }
        }
        XCTAssertEqual(seen.withLock { $0.first }, [0: 0])
        XCTAssertEqual(made.withLock { $0?.done }, [0: 0])
    }

    /// The second slot of a camera has the photos of the first: they are planned for one of the cards. The other one may be taken out
    /// once these are kept, and not before: until then it is the only other place that has them.
    func testACardWaitsForTheFilesThatAnotherOneBrings() throws {
        try shoot(2)
        try FileManager.default.copyItem(at: root.appendingPathComponent("CARD"), to: root.appendingPathComponent("SAME"))
        try shoot(1, on: "OTHER", first: 5)
        /// What was done when the first file was read, and once `CARD` and `SAME` were through while `OTHER` was not yet read.
        func done(folder: String, _ prepare: (ImportCopier) -> Void = { _ in }) throws -> (first: [Int: Int]?, then: [Int: Int]?) {
            let seen = OSAllocatedUnfairLock(initialState: (first: [Int: Int]?.none, then: [Int: Int]?.none, files: 0))
            let through = DispatchSemaphore(value: 0), plan = try plan(["CARD", "SAME", "OTHER"], folder: folder)
            let count = plan.items.count { $0.source < 2 }
            copy(plan) { copier in
                copier.lane = { $0.name == "OTHER" ? 1 : 0 }
                prepare(copier)
                let reads = copier.reads
                copier.reads = { [unowned copier] source in
                    guard source.path.contains("/OTHER/") else {
                        seen.withLock { [done = copier.done] in $0.first = $0.first ?? done }
                        return reads?(source) ?? 0
                    }
                    through.wait()
                    through.signal()
                    return 0
                }
                copier.afterFile = { [unowned copier] source in
                    guard !source.path.contains("/OTHER/"), seen.withLock({ $0.files += 1; return $0.files }) == count else { return }
                    DispatchQueue.global().async {
                        while copier.progress.bytesPerSecond > 0 { usleep(1_000) }  // (only of lanes that work)
                        seen.withLock { [done = copier.done] in $0.then = done }
                        through.signal()
                    }
                }
            }
            return seen.withLock { ($0.first, $0.then) }
        }
        let whole = try done(folder: "a")
        XCTAssertEqual(whole.first, [:], "nothing is copied yet")
        XCTAssertEqual(whole.then, [0: 2, 1: 0])
        let unread = try done(folder: "b") { $0.reads = { $0.path.hasSuffix("/CARD/DCIM/100CANON/IMG_0001.CR3") ? EIO : 0 } }
        XCTAssertEqual(unread.first, [:])
        XCTAssertEqual(unread.then, [:], "the other card has the only one that can be read")
        // One that has photos of its own as well waits for both.
        try shoot(1, on: "SAME", first: 3)
        XCTAssertEqual(try done(folder: "c").then, [0: 2, 1: 1])
        let unwritten = try done(folder: "d") { $0.writes = { $1.path.contains("/CARD/") ? EIO : 0 } }
        XCTAssertEqual(unwritten.then, [:])
        let own = try done(folder: "e") { $0.writes = { $1.path.contains("/SAME/") ? EIO : 0 } }
        XCTAssertEqual(own.then, [0: 2])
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

    /// What can be looked at while the rest arrives: the folders that have a photo, not those with a clip or a sidecar alone, in
    /// the order of the plan, though the second day's photos come first here.
    func testTheFoldersWithPhotosSoFar() throws {
        try write("CARD/DCIM/100CANON/C0001.MP4", at: noon)
        try write("CARD/DCIM/100CANON/IMG_0002.CR3", at: noon + 5)
        try write("CARD/DCIM/100CANON/IMG_0003.CR3", at: noon + 9)
        try write("SECOND/DCIM/100CANON/IMG_0004.XMP", at: noon + 86_400)
        try write("SECOND/DCIM/100CANON/IMG_0005.JPG", at: noon + 86_405)
        let seen = OSAllocatedUnfairLock(initialState: [[String]]()), days = [day, "2026-12-27"]
        let second = DispatchSemaphore(value: 0)
        @Sendable func names(_ copier: ImportCopier, in place: Int? = nil) -> [String] { copier.folders(in: place).map(\.lastPathComponent) }
        var copier: ImportCopier?
        copy(try plan(["CARD", "SECOND"])) { made in
            copier = made
            XCTAssertEqual(made.folders(), [])
            made.lane = { $0.name == "CARD" ? 0 : 1 }
            made.reads = { source in
                if source.path.contains("/CARD/") { second.wait(); second.signal() }
                return 0
            }
            made.afterFile = { [unowned made] source in
                seen.withLock { $0.append([source.lastPathComponent] + names(made)) }
                if source.lastPathComponent == "IMG_0005.JPG" { second.signal() }
            }
        }
        XCTAssertEqual(seen.withLock { $0 }, [["IMG_0004.XMP"], ["IMG_0005.JPG", days[1]], ["C0001.MP4", days[1]], ["IMG_0002.CR3"] + days,
                                              ["IMG_0003.CR3"] + days])
        XCTAssertEqual(copier?.folders(), days.map { to.appendingPathComponent($0, isDirectory: true) })
        // Without a folder of their own they go to To itself.
        copy(try plan(["CARD"], folder: "")) { copier = $0 }
        XCTAssertEqual(copier?.folders(), [to])
    }

    /// With two places To shows them, the second one once To takes nothing more; what a place had before counts as well.
    func testTheFoldersOfThePlaceThatHasThePhotos() throws {
        try shoot(3)
        let backup = try addBackup(), here = to.appendingPathComponent(day, isDirectory: true)
        let there = backup.appendingPathComponent(day, isDirectory: true), seen = OSAllocatedUnfairLock(initialState: [[URL]]())
        func look(_ copier: ImportCopier) {
            copier.afterFile = { [unowned copier] _ in let now = copier.folders(); seen.withLock { $0.append(now) } }
        }
        var copier: ImportCopier?
        copy(try plan(["CARD"], onto: [to, backup])) {
            look($0)
            $0.writes = { copy, source in copy.path.contains("/Pictures/") && source.lastPathComponent == "IMG_0002.CR3" ? ENOSPC : 0 }
            copier = $0
        }
        XCTAssertEqual(seen.withLock { $0 }, [[here], [there], [there]])
        XCTAssertEqual([copier?.folders(in: 0), copier?.folders(in: 1)], [[here], [there]])
        // Both take nothing more in the end: the one with the most photos, unless it is gone.
        for (ends, expected) in [((2, 3), there), ((3, 2), here), ((3, 0), there)] {
            for folder in [here, there] { try? FileManager.default.removeItem(at: folder) }
            let away = root.appendingPathComponent("Away"), to = to!
            copy(try plan(["CARD"], onto: [to, backup])) {
                $0.writes = { copy, source in
                    let isTo = copy.path.contains("/Pictures/"), end = isTo ? ends.0 : ends.1
                    guard source.lastPathComponent == "IMG_000\(end > 0 ? end : 2).CR3" else { return 0 }
                    if isTo, ends.1 == 0 { try? FileManager.default.moveItem(at: to, to: away) }
                    return ENOSPC
                }
                copier = $0
            }
            XCTAssertEqual(copier?.folders(), [expected], "\(ends)")
            if ends.1 == 0 { try FileManager.default.moveItem(at: away, to: to) }
        }
        for folder in [here, there] { try? FileManager.default.removeItem(at: folder) }
        // The photos are in To, and only the second place lacks them.
        try copy(plan(["CARD"], onto: [to, backup]))
        try FileManager.default.removeItem(at: there)
        seen.withLock { $0 = [] }
        copy(try plan(["CARD"], onto: [to, backup])) { look($0) }
        XCTAssertEqual(seen.withLock { $0 }, [[here], [here], [here]])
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
