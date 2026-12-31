import os
import XCTest
@testable import PeekabooCore

/// What was imported before (#131): a photo that To had and lacks now does not come back, every other one is copied, and nothing
/// says of the first that it is there. The record is a file of the test.
final class ImportRecordTests: ImportTestCase {
    private var url: URL!
    /// The number of a disk by the name of its folder in the test's; another one is another disk.
    private var volumes: [String: String?] = [:]
    private let day = "2026-12-26"
    private var card: URL { root.appendingPathComponent("CARD/DCIM/100CANON", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        url = root.appendingPathComponent("Support/imported", isDirectory: false)
        record = ImportRecord(url)
        disk = { [unowned self] folder in
            guard ImportDisk(folder: folder) != nil else { return nil }
            let name = String(folder.path.dropFirst(root.path.count + 1).prefix { $0 != "/" })
            return ImportDisk(name: name, pool: name, free: 1_000_000_000, volume: volumes[name] ?? "disk of \(name)")
        }
    }

    /// `count` photos on the card, of 100 KB each: larger than what is compared of them.
    @discardableResult
    private func shoot(_ count: Int, _ ext: String = "CR3", size: Int = 100_000) throws -> [String: Data] {
        var photos: [String: Data] = [:]
        for n in 1...count {
            let name = String(format: "IMG_%04d.", n) + ext, data = Self.random(size)
            try write("CARD/DCIM/100CANON/" + name, data, at: noon + Double(n))
            photos["\(day)/\(name)"] = data
        }
        return photos
    }

    private func folder(named name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func trash(_ path: String, in folder: URL? = nil) throws {
        try FileManager.default.removeItem(at: (folder ?? to).appendingPathComponent(path))
    }

    private var entries: Int { ((try? Data(contentsOf: url))?.count ?? 16) / 16 - 1 }

    // MARK: What stays away

    func testAPhotoTrashedSinceIsNotCopiedAgain() throws {
        let photos = try shoot(6), fm = FileManager.default
        XCTAssertEqual(copy(try plan(["CARD"])).before, 0)
        assertFiles(to, photos)
        // Trashed, renamed, moved to another folder, edited; the others stay.
        let folder = to.appendingPathComponent(day)
        try trash("\(day)/IMG_0001.CR3")
        try fm.moveItem(at: folder.appendingPathComponent("IMG_0002.CR3"), to: folder.appendingPathComponent("Kiss.CR3"))
        try fm.moveItem(at: folder.appendingPathComponent("IMG_0003.CR3"), to: to.appendingPathComponent("IMG_0003.CR3"))
        try Self.random(90_000).write(to: folder.appendingPathComponent("IMG_0004.CR3"))
        let before = contents(to), again = try plan(["CARD"])
        XCTAssertEqual(names(again), [])
        XCTAssertEqual(again.counts, [.init(files: 6, bytes: 600_000, new: 0, before: 4)])
        XCTAssertEqual(again.before, 4)
        XCTAssertEqual(again.example, "\(day)/IMG_0001.CR3")
        // A new photo comes, alone.
        let new = try write("CARD/DCIM/100CANON/IMG_0007.CR3", Self.random(100_000))
        let next = try plan(["CARD"])
        XCTAssertEqual(names(next), ["\(day)/IMG_0007.CR3"])
        XCTAssertEqual(next.counts, [.init(files: 7, bytes: 700_000, new: 1, before: 4)])
        let report = copy(next)
        XCTAssertEqual(report.text, "1 file copied and checked in 1 s. 4 files were imported into Pictures before, but were not found in "
            + "Pictures/2026-12-26, the only folder looked into, and were not copied again.")
        XCTAssertEqual([report.before, report.missing, report.left], [4, 0, 0])
        XCTAssertTrue(contents(to).filter { $0.key != "\(day)/IMG_0007.CR3" } == before)
        XCTAssertEqual(try data("Pictures/\(day)/IMG_0007.CR3"), try Data(contentsOf: new))
    }

    func testImportAnywayCopiesThemOnce() throws {
        var photos = try shoot(3)
        copy(try plan(["CARD"]))
        try trash("\(day)/IMG_0001.CR3")
        try trash("\(day)/IMG_0002.CR3")
        photos["\(day)/IMG_0004.CR3"] = try Data(contentsOf: write("CARD/DCIM/100CANON/IMG_0004.CR3", Self.random(100_000)))
        let anyway = try plan(["CARD"], anyway: ["CARD"])
        XCTAssertEqual(names(anyway), [1, 2, 4].map { "\(day)/IMG_000\($0).CR3" })
        XCTAssertEqual(anyway.before, 0)
        XCTAssertEqual(anyway.counts, [.init(files: 4, bytes: 400_000, new: 1, before: 2)], "what they are stays")
        // It says how to go on, as Import would leave them out.
        let stopped = copy(anyway) { copier in copier.afterFile = { [unowned copier] _ in copier.stop() } }
        XCTAssertEqual(stopped.text, "Stopped: 1 of 3 files copied and checked. Import Anyway goes on where it stopped.")
        XCTAssertEqual(copy(try plan(["CARD"], anyway: ["CARD"])).text, "2 files copied and checked in 1 s.")
        assertFiles(to, photos)
        try trash("\(day)/IMG_0001.CR3")
        XCTAssertEqual(names(try plan(["CARD"])), [], "the next import is one like any other")
    }

    /// After Import Anyway was cut short, by Stop or by a card that was taken out, the report names the button that goes on: Import, once
    /// To has again all that it had before, also when the second place has not.
    func testTheButtonThatGoesOnIsNamed() throws {
        let away = root.appendingPathComponent("away"), whole = root!.appendingPathComponent("CARD")
        for (through, button) in [(1, "Import Anyway"), (2, "Import")] {
            let folder = "\(through)"
            try shoot(2)
            copy(try plan(["CARD"], folder: folder))
            try trash(folder)
            for n in 3...4 { try write("CARD/DCIM/100CANON/IMG_000\(n).CR3", at: noon + Double(n)) }
            var copier: ImportCopier!, done = 0
            let stopped = copy(try plan(["CARD"], folder: folder, anyway: ["CARD"])) { made in
                copier = made
                made.afterFile = { [unowned made] _ in
                    done += 1
                    if done == through { made.stop() }
                }
            }
            XCTAssertEqual(stopped.text, "Stopped: \(through) of 4 files copied and checked. \(button) goes on where it stopped.")
            XCTAssertEqual(copier.needsAnyway, through == 1, "for the question of a quit")
            try trash(folder)
            let gone = copy(try plan(["CARD"], folder: folder, anyway: ["CARD"])) {
                $0.reads = { file in
                    guard file.lastPathComponent == "IMG_000\(through + 1).CR3" else { return 0 }
                    try? FileManager.default.moveItem(at: whole, to: away)
                    return ENXIO
                }
            }
            XCTAssertEqual(gone.text, "\(ImportReport.files(through)) copied and checked in 1 s.\nCARD was taken out: "
                + "\(ImportReport.files(4 - through)) not copied. Put it back and press \(button): what is there already is skipped.")
            try FileManager.default.removeItem(at: away)
        }
        try shoot(2)
        copy(try plan(["CARD"], folder: "Two"))
        try trash("Two")
        var copier: ImportCopier!
        let report = copy(try plan(["CARD"], folder: "Two", onto: [to, folder(named: "Backup")], anyway: ["CARD"])) {
            copier = $0
            $0.writes = { copy, _ in copy.path.contains("/Backup/") ? ENOSPC : 0 }
        }
        XCTAssertEqual(report.left, 2)
        XCTAssertFalse(copier.needsAnyway, "Import brings the second place what To has")
    }

    /// Where the folder of To that a photo goes to is another one now, it stays away all the same: it was in To. It may still be there,
    /// as nobody looks into the folders of To that nothing goes to: that is said, and not that it is gone.
    func testAnotherFolderInToBringsNothingBack() throws {
        try shoot(2)
        copy(try plan(["CARD"], folder: "Kim and Lee"))
        let plan = try plan(["CARD"], folder: "Park and Choi")
        XCTAssertEqual(names(plan), [])
        XCTAssertEqual(plan.before, 2)
        XCTAssertEqual(names(try self.plan(["CARD"], folder: "Park and Choi", anyway: ["CARD"])),
                       ["Park and Choi/IMG_0001.CR3", "Park and Choi/IMG_0002.CR3"])
        // A third photo, of the next day.
        try write("CARD/DCIM/100CANON/IMG_0003.CR3", at: noon + 86_400)
        copy(try self.plan(["CARD"], folder: "Kim and Lee"))
        for (folder, count, looked) in [("Park and Choi", 3, "Pictures/Park and Choi, the only folder looked into"),
                                        ("", 3, "Pictures, the only folder looked into"),
                                        ("{date}", 3, "the folders they would go to, the only ones looked into")] {
            let plan = try self.plan(["CARD"], folder: folder)
            XCTAssertEqual(plan.before, count)
            XCTAssertEqual(ImportReport.before(count, "Pictures", plan.beforeFolder),
                           "\(count) files were imported into Pictures before, but are not found in \(looked)")
        }
        XCTAssertNil(try self.plan(["CARD"], folder: "Kim and Lee").beforeFolder)
    }

    func testAPairIsKnownByFile() throws {
        try write("CARD/DCIM/100CANON/IMG_0001.CR3")
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        copy(try plan(["CARD"]))
        try trash("\(day)/IMG_0001.CR3")
        try write("CARD/DCIM/100CANON/IMG_0001.CR3.xmp", Data("<x/>".utf8))
        let plan = try plan(["CARD"])
        XCTAssertEqual(names(plan), ["\(day)/IMG_0001.CR3.xmp"])
        XCTAssertEqual(plan.counts, [.init(files: 3, bytes: 6_004, new: 1, before: 1)])
    }

    /// The camera wrote every photo to two cards.
    func testAPhotoOnTwoCardsIsCountedOnce() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        try trash("\(day)/IMG_0002.CR3")
        try FileManager.default.copyItem(at: root.appendingPathComponent("CARD"), to: root.appendingPathComponent("SECOND"))
        disk = { _ in ImportDisk(name: "Disk", pool: "disk", free: 150_000, volume: "disk of Pictures") }
        let plan = try plan(["CARD", "SECOND"])
        XCTAssertTrue(plan.hasSpaceForBefore, "it is copied once")
        XCTAssertEqual(plan.counts.map(\.before), [1, 1])
        XCTAssertEqual(plan.before, 1)
        XCTAssertEqual(names(plan), [])
        // Also while one of the cards is read and the other is not yet, whichever comes first.
        for card in ["CARD", "SECOND"] {
            record?.forget { $0.path.contains("/\(card)/") }
            let plan = try self.plan(["CARD", "SECOND"], reads: false)
            XCTAssertTrue(plan.isUnread, card)
            XCTAssertEqual(plan.before, 1, card)
            XCTAssertTrue(plan.hasSpaceForBefore, card)
            XCTAssertEqual(try self.plan(["CARD", "SECOND"]).before, 1, card)
        }
    }

    /// With the card's name in Folder such a photo goes to two folders, and Import Anyway copies it to both.
    func testAPhotoForTwoFoldersIsCountedForEach() throws {
        try shoot(1)
        try FileManager.default.copyItem(at: root.appendingPathComponent("CARD"), to: root.appendingPathComponent("SECOND"))
        let cards = ["CARD", "SECOND"]
        XCTAssertEqual(copy(try plan(cards, folder: "{card}")).copied, 2)
        for card in cards { try trash(card) }
        for (free, isEnough) in [(150_000, false), (1_000_000, true)] {
            disk = { _ in ImportDisk(name: "Disk", pool: "disk", free: Int64(free), volume: "disk of Pictures") }
            let plan = try plan(cards, folder: "{card}")
            XCTAssertEqual(plan.before, 2)
            XCTAssertNil(plan.beforeFolder, "two folders were looked into")
            XCTAssertEqual(plan.hasSpaceForBefore, isEnough)
        }
        XCTAssertEqual(names(try plan(cards, folder: "{card}", anyway: cards)), cards.map { $0 + "/IMG_0001.CR3" })
    }

    /// The times of a FAT card move with the Mac's time zone, by whole quarters of an hour.
    func testATimeZoneMakesNoPhotoNew() throws {
        try shoot(2)
        copy(try plan(["CARD"], folder: "Shoot"))
        try trash("Shoot/IMG_0001.CR3")
        for hours in [-13, 5.75, 9] {
            for n in 1...2 { try setTime(noon + Double(n) + hours * 3600, of: card.appendingPathComponent("IMG_000\(n).CR3")) }
            XCTAssertEqual(names(try plan(["CARD"], folder: "Shoot")), [], "\(hours)")
        }
        try setTime(noon + 61, of: card.appendingPathComponent("IMG_0001.CR3"))
        XCTAssertEqual(names(try plan(["CARD"], folder: "Shoot")), ["Shoot/IMG_0001.CR3"])
    }

    /// Import Anyway was pressed for one card, and another one came in: what To had before of that one stays away, but for a photo that is
    /// on both.
    func testImportAnywayIsForSomeCards() throws {
        let photos = try shoot(3)
        copy(try plan(["CARD"]))
        try trash(day)
        let fm = FileManager.default, other = root.appendingPathComponent("AFTER")
        try fm.copyItem(at: root.appendingPathComponent("CARD"), to: other)
        try fm.removeItem(at: card.appendingPathComponent("IMG_0003.CR3"))
        for order in [["CARD", "AFTER"], ["AFTER", "CARD"]] {
            let plan = try plan(order, anyway: ["CARD"])
            XCTAssertEqual(names(plan), ["\(day)/IMG_0001.CR3", "\(day)/IMG_0002.CR3"], "\(order)")
            XCTAssertEqual(plan.before, 1, "\(order)")
        }
        XCTAssertEqual(copy(try plan(["AFTER", "CARD"], anyway: ["CARD"])).before, 1)
        assertFiles(to, photos.filter { !$0.key.hasSuffix("3.CR3") })
    }

    // MARK: What is copied all the same

    /// Formatted, a card begins with the same names again, and some cameras write every photo in one size.
    func testAnotherPhotoOfThatNameAndSizeIsCopied() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        try trash(day)
        let photos = try shoot(3)
        let plan = try plan(["CARD"])
        XCTAssertEqual(plan.before, 0)
        copy(plan)
        assertFiles(to, photos)
    }

    /// Of a RAW, a JPEG and a HEIF the beginning is compared, of other files the middle and the end as well: they can begin alike.
    func testWhatIsComparedOfAFile() throws {
        for (ext, isNoticed) in [("CR3", [true, false, false]), ("JPG", [true, false, false]), ("HIF", [true, false, false]),
                                 ("TIF", [true, true, true]), ("PNG", [true, true, true]), ("XMP", [true, true, true])] {
            let place = "Of \(ext)"
            for (offset, isNoticed) in zip([60_000, 250_000, 499_999], isNoticed) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("CARD"))
                var data = Self.random(500_000)
                try write("CARD/DCIM/100CANON/IMG_0001.\(ext)", data)
                XCTAssertEqual(copy(try plan(["CARD"], folder: place)).copied, 1)
                try trash(place)
                XCTAssertEqual(try plan(["CARD"], folder: place).before, 1, ext)
                data[offset] ^= 1
                record?.forget()
                try write("CARD/DCIM/100CANON/IMG_0001.\(ext)", data)
                XCTAssertEqual(try plan(["CARD"], folder: place).items.count, isNoticed ? 1 : 0, "\(ext) \(offset)")
            }
        }
    }

    /// Other programs change the sidecar, and a camera a JPEG that it develops again: each by whatever number of bytes, also while the
    /// window is open and what was read of the file is known.
    func testAFileThatChangedOnTheCardIsCopied() throws {
        let photo = try write("CARD/DCIM/100CANON/IMG_0001.JPG"), sidecar = try write("CARD/DCIM/100CANON/IMG_0001.XMP", Data("<x a='1'/>".utf8))
        copy(try plan(["CARD"]))
        try trash(day)
        XCTAssertEqual(names(try plan(["CARD"])), [])
        try write("CARD/DCIM/100CANON/IMG_0001.XMP", Data("<x a='2'/>".utf8), at: noon + 900)
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0001.XMP"])
        try FileManager.default.removeItem(at: sidecar)
        try setTime(noon + 1, of: photo)
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0001.JPG"])
    }

    /// The record is of a folder, by its disk and not by its path. Everything else is a place that nothing was imported to: what is
    /// known from the first says nothing of it.
    func testAnotherPlaceGetsEverything() throws {
        let fm = FileManager.default
        try shoot(2)
        copy(try plan(["CARD"]))
        try trash(day)
        XCTAssertEqual(try plan(["CARD"]).before, 2)
        let inside = try folder(named: "Pictures/Shoots"), beside = try folder(named: "Desk/Pictures")
        for place in [inside, beside, root!.appendingPathComponent("Desk")] {
            XCTAssertEqual(try plan(["CARD"], onto: [place]).items.count, 2, place.path)
        }
        // The same folder by another name, and in another folder.
        let moved = root.appendingPathComponent("Desk/Photos")
        try fm.moveItem(at: to, to: moved)
        volumes["Desk"] = "disk of Pictures"
        XCTAssertEqual(try plan(["CARD"], onto: [moved]).before, 2)
        // A new disk in its place, and a new folder on the old one.
        volumes["Desk"] = "new disk"
        XCTAssertEqual(try plan(["CARD"], onto: [moved]).items.count, 2)
        volumes["Desk"] = "disk of Pictures"
        try fm.moveItem(at: moved, to: root.appendingPathComponent("Desk/Old"))
        XCTAssertEqual(try plan(["CARD"], onto: [folder(named: "Desk/Photos")]).items.count, 2)
    }

    /// A FAT disk keeps local times: all of its folders were made at another time once the clocks change, or on a trip.
    func testAPlaceIsKnownInAnotherTimeZone() throws {
        var st = stat()
        XCTAssertEqual(stat(to.path, &st), 0)
        let place = try XCTUnwrap(ImportRecord.place(volume: "disk", st)), made = st.st_birthtimespec.tv_sec
        for (seconds, isSame) in [(3600, true), (-7 * 3600, true), (5 * 3600 + 2700, true), (61, false), (-1, false)] {
            st.st_birthtimespec.tv_sec = made + seconds
            XCTAssertEqual(ImportRecord.place(volume: "disk", st) == place, isSame, "\(seconds)")
        }
    }

    /// A server that does not say which one it is.
    func testADiskWithoutANumberIsNeverKnown() throws {
        volumes["Pictures"] = .some(nil)
        try shoot(2)
        copy(try plan(["CARD"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try trash(day)
        XCTAssertEqual(try plan(["CARD"]).items.count, 2)
    }

    func testAFileThatCannotBeReadIsLeftToTheCopier() throws {
        try shoot(2)
        copy(try plan(["CARD"]))
        try trash(day)
        chmod(card.appendingPathComponent("IMG_0001.CR3").path, 0)
        var read: [String] = []
        record?.willRead = { read.append($0.lastPathComponent) }
        let plan = try plan(["CARD"])
        XCTAssertEqual(names(plan), ["\(day)/IMG_0001.CR3"])
        // It is tried once: a bad file can take seconds, and the window would say another thing each time it comes to the front.
        let next = try self.plan(["CARD"], reads: false)
        XCTAssertEqual(names(next), names(plan))
        XCTAssertFalse(next.isUnread)
        XCTAssertEqual(read, ["IMG_0001.CR3", "IMG_0002.CR3"])
        let report = copy(plan)
        XCTAssertEqual(report.failures, ["CARD/DCIM/100CANON/IMG_0001.CR3: Permission denied"])
        XCTAssertEqual(report.before, 1)
    }

    /// Not when it is not there at all: its card or its drive went meanwhile, and what is on it is known once that is back.
    func testACardThatGoesWhileItIsReadIsReadAgain() throws {
        try shoot(2)
        copy(try plan(["CARD"]))
        try trash(day)
        let whole = root.appendingPathComponent("CARD"), away = root.appendingPathComponent("away")
        record?.willRead = { _ in try? FileManager.default.moveItem(at: whole, to: away) }
        XCTAssertEqual(try plan(["CARD"]).before, 0)
        record?.willRead = nil
        try FileManager.default.moveItem(at: away, to: whole)
        XCTAssertEqual(try plan(["CARD"]).before, 2)
    }

    // MARK: The second place

    /// A new second place gets what To holds, and what was culled from To: as if it had been there from the start.
    func testANewBackupGetsWhatTheCardHas() throws {
        let photos = try shoot(3)
        copy(try plan(["CARD"]))
        try trash("\(day)/IMG_0001.CR3")
        let backup = try folder(named: "Backup"), plan = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(plan.items.map(\.needs), Array(repeating: [false, true], count: 3))
        XCTAssertEqual(plan.places.map(\.needs), [0, 3])
        XCTAssertEqual(plan.counts, [.init(files: 3, bytes: 300_000, new: 2, before: 1)])
        // On a second card with the same photos the culled one is of before too, and not one more that the first card brings.
        try FileManager.default.copyItem(at: root.appendingPathComponent("CARD"), to: root.appendingPathComponent("SECOND"))
        XCTAssertEqual(try self.plan(["CARD", "SECOND"], onto: [to, backup]).counts.last,
                       .init(files: 3, bytes: 300_000, new: 0, shared: 2, others: [0], before: 1))
        XCTAssertEqual(copy(plan).text, "3 files copied to Backup and checked in 1 s. 1 file was imported into Pictures before, but was not found "
            + "in Pictures/2026-12-26, the only folder looked into, and was not copied again.")
        assertFiles(backup, photos)
        assertFiles(to, photos.filter { !$0.key.hasSuffix("1.CR3") })
    }

    /// A culled photo that Stop kept from a new second place is one of before, not one more that is left: by both, the window tells whether
    /// anything came since.
    func testWhatIsLeftForANewBackup() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        for (culled, left) in [(1, 2), (3, 1)] {
            let photo = to.appendingPathComponent("\(day)/IMG_000\(culled).CR3"), away = root.appendingPathComponent("away.CR3")
            try FileManager.default.moveItem(at: photo, to: away)
            let onto = [to!, try folder(named: "Backup \(culled)")]
            let report = copy(try plan(["CARD"], onto: onto)) { made in made.afterFile = { [unowned made] _ in made.stop() } }
            XCTAssertEqual([report.copied, report.left, report.before], [1, left, 1], "without \(culled)")
            XCTAssertEqual(try plan(["CARD"], onto: onto).lacking, left + 1, "without \(culled)")
            try FileManager.default.moveItem(at: away, to: photo)
        }
    }

    func testACulledPhotoThatTheBackupHasStaysAway() throws {
        try shoot(3)
        let backup = try folder(named: "Backup")
        copy(try plan(["CARD"], onto: [to, backup]))
        XCTAssertEqual(entries, 6)
        try trash("\(day)/IMG_0001.CR3")
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, backup])), [])
        // Trashed in both.
        try trash("\(day)/IMG_0001.CR3", in: backup)
        let both = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(names(both), [])
        XCTAssertEqual(both.before, 1)
        // What To has the second place gets again, whatever was done there.
        try trash("\(day)/IMG_0002.CR3", in: backup)
        XCTAssertEqual(try plan(["CARD"], onto: [to, backup]).items.map(\.needs), [[false, true]])
        // The second place knows what it had also as To.
        try trash(day, in: backup)
        XCTAssertEqual(try plan(["CARD"], onto: [backup]).before, 3)
        // A new To gets everything, though the second place had it.
        XCTAssertEqual(try plan(["CARD"], onto: [folder(named: "New"), backup]).items.map(\.needs), Array(repeating: [true, true], count: 3))
        XCTAssertEqual(try plan(["CARD"], onto: [to, backup], anyway: ["CARD"]).items.map(\.needs),
                       [[true, true], [false, true], [false, true]])
    }

    /// Show Photos of an import that brings To nothing, as To had it all before.
    func testTheFoldersOfWhatOnlyTheBackupGets() throws {
        try shoot(2)
        copy(try plan(["CARD"]))
        try trash(day)
        let backup = try folder(named: "Backup"), copier = ImportCopier(try plan(["CARD"], onto: [to, backup]), record: record)
        XCTAssertEqual(copier.folders(), [])
        XCTAssertEqual(copier.run().copied, 2)
        XCTAssertEqual(copier.folders(), [backup.appendingPathComponent(day, isDirectory: true)])
        XCTAssertEqual(copier.folders(in: 0), [backup.appendingPathComponent(day, isDirectory: true)])
        // Nothing of the plan is said to be in To.
        try write("CARD/DCIM/100CANON/IMG_0003.CR3", at: noon + 86_400)
        try trash(day, in: backup)
        let next = ImportCopier(try plan(["CARD"], onto: [to, folder(named: "Third")]), record: record)
        next.run()
        XCTAssertEqual(next.folders(in: 0), [to.appendingPathComponent("2026-12-27", isDirectory: true)])
        XCTAssertEqual(next.folders(in: 1).count, 2)
    }

    func testTheSpaceForWhatWasThereBefore() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        try trash("\(day)/IMG_0001.CR3")
        try trash("\(day)/IMG_0002.CR3")
        try write("CARD/DCIM/100CANON/IMG_0009.CR3", Self.random(100_000))
        for (free, isEnough, hasSpace) in [(400_000, true, true), (150_000, true, false), (50_000, false, false)] as [(Int64, Bool, Bool)] {
            disk = { _ in ImportDisk(name: "Disk", pool: "disk", free: free, volume: "disk of Pictures") }
            let plan = try plan(["CARD"])
            XCTAssertEqual(plan.spaces.map(\.isEnough), [isEnough])
            XCTAssertEqual(plan.hasSpaceForBefore, hasSpace, "\(free)")
        }
    }

    // MARK: When it is written

    /// A photo is in the record only once its disk was told to keep it: a power cut can take a name from the record, never a photo
    /// that the record has.
    func testAPhotoIsKeptBeforeItIsRemembered() throws {
        try shoot(3)
        for (keepsAfter, folder, expected) in [(60_000.0, "Late", [0, 0, 0, 0]), (0, "At once", [0, 0, 1, 1, 2, 2, 3])] {
            try? FileManager.default.removeItem(at: url)
            let seen = OSAllocatedUnfairLock(initialState: [Int]())
            copy(try plan(["CARD"], folder: folder)) { copier in
                copier.keepsAfter = keepsAfter
                copier.flushes = { [self] _ in
                    let entries = entries
                    seen.withLock { $0.append(entries) }
                    return 0
                }
            }
            XCTAssertEqual(seen.withLock { $0 }, expected, folder)
            XCTAssertEqual(entries, 3)
        }
    }

    func testWhatADiskMayNotHaveKeptIsNotRemembered() throws {
        try shoot(2)
        let report = copy(try plan(["CARD"])) { $0.flushes = { $0.lastPathComponent == "lock" ? EIO : 0 } }
        XCTAssertEqual(report.notes.count, 1)
        XCTAssertEqual(entries, 0)
        // One of two disks.
        let backup = try folder(named: "Backup")
        try trash(day)
        copy(try plan(["CARD"], onto: [to, backup])) { $0.flushes = { $0.path.contains("/Backup/") && $0.lastPathComponent == "lock" ? EIO : 0 } }
        XCTAssertEqual(entries, 2)
        try trash(day)
        XCTAssertEqual(try plan(["CARD"]).before, 2)
        try trash(day, in: backup)
        XCTAssertEqual(try plan(["CARD"], onto: [backup]).before, 0)
    }

    /// The copier ends at any point: the record has the files that got their names, and no other.
    func testOnlyWhatGotItsNameIsRemembered() throws {
        try shoot(5)
        let ends: [(String, (ImportCopier) -> Void)] = [
            ("stopped", { copier in
                copier.afterWriting = { [unowned copier] copy, source in if source.lastPathComponent == "IMG_0003.CR3" { copier.stop() } }
            }),
            ("full", { $0.writes = { $1.lastPathComponent == "IMG_0003.CR3" ? ENOSPC : 0 } }),
            ("changed on the way", {
                $0.afterWriting = { copy, source in
                    guard source.lastPathComponent == "IMG_0003.CR3", let file = try? FileHandle(forUpdating: copy) else { return }
                    file.write(Data([1, 2, 3, 4]))
                    try? file.close()
                }
            }),
            ("unreadable", { $0.reads = { $0.lastPathComponent == "IMG_0003.CR3" ? EIO : 0 } }),
        ]
        for (name, prepare) in ends {
            let report = copy(try plan(["CARD"], folder: name), prepare)
            let there = Set(contents(to.appendingPathComponent(name)).keys)
            XCTAssertEqual(there.count, report.copied, name)
            XCTAssertLessThan(there.count, 5, name)
            try trash(name)
            let next = try plan(["CARD"], folder: name)
            XCTAssertEqual(next.before, there.count, name)
            XCTAssertEqual(Set(next.items.map(\.name)), Set((1...5).map { "IMG_000\($0).CR3" }).subtracting(there), name)
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A disk that is taken out while photos go to it: nobody knows what of them it kept.
    func testADiskThatWasTakenOutIsNotRemembered() throws {
        try shoot(3)
        let away = root.appendingPathComponent("away")
        copy(try plan(["CARD"])) { copier in
            copier.afterFile = { [to] source in
                if source.lastPathComponent == "IMG_0002.CR3" { try? FileManager.default.moveItem(at: to!, to: away) }
            }
        }
        XCTAssertEqual(entries, 0)
    }

    // MARK: What it reads

    /// The copier has what the record keeps in hand, and a plan reads only of what To had before, once.
    func testNothingMoreIsReadFromTheCard() throws {
        try shoot(3, size: 300_000)
        func reads(_ folder: String) throws -> [String] {
            let reads = OSAllocatedUnfairLock(initialState: [String]())
            copy(try plan(["CARD"], folder: folder)) {
                $0.reads = { url in
                    reads.withLock { $0.append(url.lastPathComponent) }
                    return 0
                }
            }
            return reads.withLock { $0 }
        }
        let kept = record
        record = nil
        let without = try reads("Without")
        record = kept
        XCTAssertEqual(try reads("With"), without)

        var read: [String] = [], compared: [ImportPlan.Pair: Bool] = [:]
        record?.willRead = { read.append($0.lastPathComponent) }
        XCTAssertEqual(try plan(["CARD"], folder: "With").items.count, 0)
        XCTAssertEqual(read, [], "all is there")
        try trash("With/IMG_0002.CR3")
        try write("CARD/DCIM/100CANON/IMG_0009.CR3", at: noon + 9)
        // The first answer does not wait for the card.
        let first = try plan(["CARD"], folder: "With", reads: false, compared: &compared)
        XCTAssertEqual(first.before, 1)
        XCTAssertTrue(first.isUnread)
        XCTAssertEqual(names(first), ["With/IMG_0009.CR3"])
        XCTAssertEqual(read, [])
        for _ in 0..<2 {
            let plan = try plan(["CARD"], folder: "With", compared: &compared)
            XCTAssertEqual(plan.before, 1)
            XCTAssertFalse(plan.isUnread)
            XCTAssertEqual(names(plan), ["With/IMG_0009.CR3"])
            XCTAssertEqual(read, ["IMG_0002.CR3"], "once")
        }
        XCTAssertFalse(try plan(["CARD"], folder: "With", reads: false).isUnread)
        // Another card may be at that place; what was read of others stays.
        record?.forget { $0.path.hasPrefix(self.root.path + "/OTHER/") }
        XCTAssertFalse(try plan(["CARD"], folder: "With", reads: false).isUnread)
        record?.forget { $0.path.hasPrefix(self.root.path + "/CARD/") }
        XCTAssertTrue(try plan(["CARD"], folder: "With", reads: false).isUnread)
        // Import Anyway reads nothing for it.
        XCTAssertFalse(try plan(["CARD"], folder: "With", anyway: ["CARD"]).isUnread)
        XCTAssertEqual(read, ["IMG_0002.CR3"])
    }

    /// Until it is read, another photo of that name, size and time counts as known, and never as there.
    func testTheFirstAnswerIsPutRight() throws {
        try shoot(2)
        copy(try plan(["CARD"]))
        try trash(day)
        try write("CARD/DCIM/100CANON/IMG_0001.CR3", Self.random(100_000), at: noon + 1)
        XCTAssertEqual(try plan(["CARD"], reads: false).before, 2)
        let plan = try plan(["CARD"])
        XCTAssertEqual(plan.before, 1)
        XCTAssertEqual(names(plan), ["\(day)/IMG_0001.CR3"])
    }

    // MARK: The file

    func testWhatIsInTheFile() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 4 * 16)
        XCTAssertEqual(data.prefix(16), Data("PeekabooImport 1".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)
        // It is only ever appended to, by however many at once.
        let numbers = (1...400).map { ImportRecord.Entry(file: $0, content: $0 * 3) }
        DispatchQueue.concurrentPerform(iterations: 40) { n in ImportRecord(url).add(Array(numbers[n * 10..<n * 10 + 10])) }
        XCTAssertEqual(try Data(contentsOf: url).prefix(data.count), data)
        XCTAssertEqual(entries, 403)
        let known = record!.read()
        XCTAssertTrue(numbers.allSatisfy { known.entry($0.file, $0.content) == $0 && known.entry($0.file) == $0 })
        XCTAssertFalse(numbers.contains { known.entry($0.file, $0.content + 1) != nil })
        XCTAssertNil(known.entry(401))
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
        // Deleted, it knows nothing, and begins again.
        try trash(day)
        XCTAssertEqual(try plan(["CARD"]).before, 3)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(try plan(["CARD"]).items.count, 3)
    }

    /// Whatever is wrong with the file, photos are copied, and what can be mended is.
    func testADamagedRecordIsStartedAfresh() throws {
        try shoot(3)
        copy(try plan(["CARD"]))
        try trash(day)
        let whole = try Data(contentsOf: url)
        func changed(_ byte: Int, _ value: UInt8) -> Data {
            var data = whole
            data[byte] = value
            return data
        }
        // What is in the file, how many photos it knows, and how many entries it has after two more files.
        let cases: [(name: String, data: Data, before: Int, entries: Int?)] = [
            ("cut in the middle of an entry", whole.dropLast(7), 2, 2 + 1), ("cut after an entry", whole.dropLast(16), 2, 2 + 1),
            ("empty", Data(), 0, 3), ("half a beginning", whole.prefix(9), 0, 3), ("only the beginning", whole.prefix(16), 0, 3),
            ("no record", Self.random(1_000), 0, 3), ("zeros", Data(count: 4_096), 0, 3), ("a damaged beginning", changed(0, 0), 0, 3),
            ("a damaged version", changed(14, 0), 0, 3), ("another one", changed(15, 0xFF), 0, 3), ("version 0", changed(15, 0x30), 0, 3),
            ("a later version's", changed(15, UInt8(ascii: "2")), 0, nil), ("the last one's", changed(15, UInt8(ascii: "9")), 0, nil),
        ]
        for (name, data, before, count) in cases {
            try data.write(to: url)
            XCTAssertEqual(try plan(["CARD"]).before, before, name)
            XCTAssertEqual(copy(try plan(["CARD"])).copied, 3 - before, name)
            if let count { XCTAssertEqual(entries, count, name) } else { XCTAssertEqual(try Data(contentsOf: url), data, name) }
            try? trash(day)
            XCTAssertEqual(try plan(["CARD"]).before, count == nil ? 0 : 3, name)
        }
        // A crash left zeros at its end: they are read as quickly as anything else (a minute, if each looked past all the others).
        try (whole + Data(count: 200_000 * 16)).write(to: url)
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        XCTAssertEqual(try plan(["CARD"]).before, 3)
        XCTAssertLessThan(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started, 10_000_000_000)
    }

    /// The startup disk is full: what was not written whole is taken back. (A limit on the size of files stands for it.)
    func testAFullStartupDiskLeavesTheRecordWhole() throws {
        record?.add([.init(file: 1, content: 1)])
        let whole = try Data(contentsOf: url)
        var limit = rlimit()
        getrlimit(RLIMIT_FSIZE, &limit)
        let previous = signal(SIGXFSZ, SIG_IGN)
        var small = limit
        small.rlim_cur = rlim_t(whole.count + 24)
        setrlimit(RLIMIT_FSIZE, &small)
        record?.add([.init(file: 2, content: 2), .init(file: 3, content: 3)])
        setrlimit(RLIMIT_FSIZE, &limit)
        signal(SIGXFSZ, previous)
        XCTAssertEqual(try Data(contentsOf: url), whole)
        record?.add([.init(file: 4, content: 4)])
        XCTAssertNotNil(record?.read().entry(4, 4))
    }

    func testARecordThatCannotBeUsedStopsNoImport() throws {
        let photos = try shoot(2), fm = FileManager.default, support = url.deletingLastPathComponent()
        func assertImports(_ message: String) throws {
            XCTAssertTrue(copy(try plan(["CARD"])).isAllWell, message)
            assertFiles(to, photos, message)
            try trash(day)
            XCTAssertEqual(try plan(["CARD"]).before, 0, message)
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try assertImports("a folder is in its place")
        try fm.removeItem(at: url)
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        XCTAssertEqual(try plan(["CARD"]).before, 0, "nobody waits for a pipe")
        try fm.removeItem(at: url)
        chmod(support.path, 0o500)
        try assertImports("nothing can be made there")
        try fm.removeItem(at: support)
        try write("Support")
        try assertImports("a file is in the place of its folder")
        try fm.removeItem(at: support)
        // Read-only: what it knows counts, and nothing is added.
        copy(try plan(["CARD"]))
        chmod(url.path, 0o400)
        try trash(day)
        try write("CARD/DCIM/100CANON/IMG_0003.CR3")
        XCTAssertEqual(copy(try plan(["CARD"])).copied, 1)
        XCTAssertEqual(entries, 2)
        chmod(url.path, 0)
        try trash(day)
        XCTAssertEqual(try plan(["CARD"]).items.count, 3, "it cannot be read")
    }

    // MARK: Any order of things

    /// The same numbers for the same seed.
    private struct Chance: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {  // SplitMix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A photographer's weeks, at random, against a list of what each place got: cards of cameras that count alike, filled, formatted
    /// and imported into changing places, with stops and full disks, while photos are culled, renamed, edited and put back, and the
    /// record is cut or lost. Never is a file left out that was not in this To, or that is another one than was; never does a count say
    /// that such a file is there; and what was culled stays away while the record is whole.
    func testAnyOrderOfThings() throws {
        for _ in 0..<12 {
            let seed = UInt64.random(in: 0...UInt64.max)
            try XCTContext.runActivity(named: "seed \(seed)") { _ in try live(through: 40, from: seed) }
            try tearDownWithError()
            try setUpWithError()
        }
    }

    private func live(through steps: Int, from seed: UInt64) throws {
        /// A file as a card has it.
        struct Shot: Hashable { let name: String, content: Data, time: Double }
        /// A shot for the folder of an import that it goes to: with the card's name in it, one shot of two cards goes to two.
        struct Copy: Hashable { let shot: Shot, folder: String }
        var chance = Chance(state: seed), cards: [String: [String: Shot]] = ["A": [:], "B": [:]]
        let places = try ["One", "Two", "Three"].map(folder(named:)), fm = FileManager.default
        /// What each place got since the record was last damaged, and what it ever got.
        var known: [URL: Set<Shot>] = [:], had: [URL: Set<Shot>] = [:]
        var clock = noon, trashed: [(URL, Data)] = [], log: [String] = []
        func files(in place: URL) -> [URL] {
            contents(place).filter { $0.value != nil }.keys.sorted().map { place.appendingPathComponent($0) }
        }
        func put(_ shot: Shot, _ card: String) throws {
            cards[card]![shot.name] = shot
            try write("\(card)/DCIM/100CANON/\(shot.name)", shot.content, at: shot.time)
        }
        /// `place` has `shot` by its name, or that with a number, in the folder `folder`.
        func has(_ place: URL, _ shot: Shot, _ folder: String) -> Bool {
            let split = shot.name.split(separator: "."), stem = String(split[0]), ext = String(split[1])
            return files(in: place).contains { url in
                let name = url.lastPathComponent
                return url.deletingLastPathComponent().lastPathComponent == folder && name.hasSuffix("." + ext)
                    && (name == shot.name || name.hasPrefix(stem + " ")) && (try? Data(contentsOf: url)) == shot.content
            }
        }
        for _ in 0..<steps {
            let card = ["A", "B"].randomElement(using: &chance)!, place = places.randomElement(using: &chance)!
            switch Int.random(in: 0..<20, using: &chance) {
            case 0..<5:  // Names and sizes come round, and the seconds of an hour with them.
                for _ in 0..<Int.random(in: 1...3, using: &chance) {
                    clock += [1, 900, 3600, 7].randomElement(using: &chance)!
                    let name = "IMG_\(Int.random(in: 1...4, using: &chance))." + ["CR3", "JPG", "TIF"].randomElement(using: &chance)!
                    let shot = Shot(name: name, content: Self.random(400), time: clock), isDouble = Int.random(in: 0..<4, using: &chance) == 0
                    // (Some cameras write each photo to two cards.)
                    for card in isDouble ? ["A", "B"] : [card] where cards[card]![name] == nil { try put(shot, card) }
                }
                log.append("shoot \(card)")
            case 5:
                try? fm.removeItem(at: root.appendingPathComponent(card))
                cards[card] = [:]
                log.append("format \(card)")
            case 6:  // a file changes on the card, and may keep its size and its time
                guard let old = cards[card]!.values.sorted(by: { $0.name < $1.name }).randomElement(using: &chance) else { continue }
                try put(Shot(name: old.name, content: Self.random(400), time: old.time + (Bool.random(using: &chance) ? 0 : 900)), card)
                log.append("change \(old.name) of \(card)")
            case 7..<10:  // culled, or moved out of the folder
                guard let file = files(in: place).randomElement(using: &chance) else { continue }
                trashed.append((file, try Data(contentsOf: file)))
                try fm.removeItem(at: file)
                log.append("trash \(file.lastPathComponent) of \(place.lastPathComponent)")
            case 10:
                guard let file = files(in: place).randomElement(using: &chance) else { continue }
                try? fm.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("Kiss \(log.count)." + file.pathExtension))
                log.append("rename \(file.lastPathComponent) of \(place.lastPathComponent)")
            case 11:
                guard let file = files(in: place).randomElement(using: &chance) else { continue }
                try Self.random(400).write(to: file)
                log.append("edit \(file.lastPathComponent) of \(place.lastPathComponent)")
            case 12:
                guard let (file, content) = trashed.randomElement(using: &chance), !fm.fileExists(atPath: file.path) else { continue }
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: file)
                log.append("put back \(file.lastPathComponent) of \(file.pathComponents.suffix(3).first!)")
            case 13:
                guard Int.random(in: 0..<3, using: &chance) == 0, let data = try? Data(contentsOf: url) else { continue }
                try data.prefix(Int.random(in: 0...data.count, using: &chance)).write(to: url)
                known = [:]
                log.append("cut the record")
            case 14:  // a new disk of that name
                guard Int.random(in: 0..<3, using: &chance) == 0 else { continue }
                try fm.removeItem(at: place)
                try fm.createDirectory(at: place, withIntermediateDirectories: true)
                volumes[place.lastPathComponent] = "disk \(log.count)"
                (known[place], had[place]) = (nil, nil)
                log.append("another disk \(place.lastPathComponent)")
            default:
                let from = [["A"], ["B"], ["A", "B"]].randomElement(using: &chance)!.filter { !cards[$0]!.isEmpty }
                guard !from.isEmpty else { continue }
                let onto = Array(places.shuffled(using: &chance).prefix(Bool.random(using: &chance) ? 1 : 2)), to = onto[0]
                // (Import Anyway is of one card when the other came in after the press.)
                let count = Int.random(in: 0..<6, using: &chance) == 0 ? Int.random(in: 1...2, using: &chance) : 0
                let anyway = Array(from.shuffled(using: &chance).prefix(count))
                let end = Int.random(in: 0..<12, using: &chance)
                let template = Int.random(in: 0..<4, using: &chance) == 0 ? "{card}" : "Shoot"
                func folder(of card: String) -> String { template == "Shoot" ? template : card }
                log.append("import \(from) into \(template) onto \(onto.map(\.lastPathComponent))" + (anyway.isEmpty ? "" : " anyway \(anyway)"))
                record?.forget()
                // (The window has read the cards for its offer, as a rule, before Import Anyway is pressed.)
                if !anyway.isEmpty { _ = try self.plan(from, folder: template, onto: onto) }
                let plan = try plan(from, folder: template, onto: onto, anyway: anyway), story = "seed \(seed): \(log)"
                func shot(_ item: ImportPlan.Item) -> Shot {
                    cards[from[item.source]]![item.file.name]!
                }
                var left: Set<Copy> = [], lacking: Set<Copy> = []
                for (n, name) in from.enumerated() {
                    let folder = folder(of: name)
                    for shot in cards[name]!.values where onto.contains(where: { !has($0, shot, folder) }) {
                        lacking.insert(Copy(shot: shot, folder: folder))
                    }
                    for shot in cards[name]!.values where !has(to, shot, folder) {
                        let isAnyway = anyway.contains { cards[$0]![shot.name] == shot && (template == "Shoot" || $0 == name) }
                        let items = plan.items.filter { $0.folder == folder && $0.file.name == shot.name
                            && cards[from[$0.source]]![$0.file.name] == shot }
                        if items.contains(where: { $0.needs[0] }) {
                            XCTAssertTrue(isAnyway || known[to]?.contains(shot) != true, "\(shot.name) of \(name) comes back. \(story)")
                            continue
                        }
                        left.insert(Copy(shot: shot, folder: folder))
                        XCTAssertTrue(!isAnyway && had[to]?.contains(shot) == true, "\(shot.name) of \(name) is left out. \(story)")
                        XCTAssertGreaterThan(plan.counts[n].before, 0, "\(shot.name) of \(name) is said to be there. \(story)")
                        for (d, second) in onto.enumerated().dropFirst() where !has(second, shot, folder) && !items.contains(where: { $0.needs[d] }) {
                            XCTAssertTrue(had[second]?.contains(shot) == true, "\(shot.name) of \(name) is kept from the second place. \(story)")
                        }
                    }
                }
                XCTAssertEqual(plan.before, left.count, story)
                XCTAssertEqual(plan.lacking, lacking.count, story)
                for item in plan.items {
                    for (d, place) in onto.enumerated() where item.needs[d] { XCTAssertFalse(has(place, shot(item), item.folder), story) }
                }
                let copied = OSAllocatedUnfairLock(initialState: 0)
                var made: ImportCopier!
                let report = copy(plan) { copier in
                    made = copier
                    copier.keepsAfter = end % 2 == 0 ? 0 : 60_000
                    copier.afterFile = { [unowned copier] _ in
                        if copied.withLock({ $0 += 1; return $0 }) == end { copier.stop() }
                    }
                    if end == 11 { copier.writes = { copy, _ in copy.path.hasPrefix(to.path + "/") ? ENOSPC : 0 } }
                }
                var got: Set<Shot> = []
                for item in plan.items {
                    if item.needs[0], has(to, shot(item), item.folder) { got.insert(shot(item)) }
                    for (d, place) in onto.enumerated() where item.needs[d] && has(place, shot(item), item.folder) {
                        known[place, default: []].insert(shot(item))
                        had[place, default: []].insert(shot(item))
                    }
                }
                XCTAssertEqual(report.before, left.count, story)
                let folders = Set(left.map(\.folder)), one = folders.first.map { "\(to.lastPathComponent)/\($0), the only folder" }
                if left.isEmpty == report.text.contains("not found")
                    || !report.text.contains(folders.count > 1 ? "the folders they would go to, the only ones" : one ?? "") && !left.isEmpty {
                    XCTFail(report.text + story)
                }
                // What is left, as the plan of the next import counts it, and whether Import brings all of that.
                record?.forget()
                let next = try self.plan(from, folder: template, onto: onto)
                XCTAssertEqual(report.left + report.before, next.lacking, story)
                // (But for a shot that To got for the folder of one card and not for that of the other: it had it before, then.)
                let isHalf = plan.items.contains { $0.needs[0] && got.contains(shot($0)) && !has(to, shot($0), $0.folder) }
                if !isHalf { XCTAssertEqual(made.needsAnyway, next.before > left.count, story) }
            }
        }
    }
}
