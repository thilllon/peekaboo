import os
import XCTest
@testable import PeekabooCore

/// Where an import puts each file, under which name, and what it leaves because it is there already (#131).
final class ImportPlanTests: ImportTestCase {
    private let day = "2026-12-26"

    func testASecondImportCopiesNothingAndReadsNoPhoto() throws {
        for n in 1...4 { try write("CARD/DCIM/100CANON/IMG_000\(n).CR3", Self.random(1_000 + n), at: noon + Double(n)) }
        let first = try plan(["CARD"])
        XCTAssertEqual(names(first), (1...4).map { "\(day)/IMG_000\($0).CR3" })
        XCTAssertEqual(first.counts, [.init(files: 4, bytes: 4_010, new: 4)])
        XCTAssertEqual(first.example, "\(day)/IMG_0001.CR3")
        XCTAssertTrue(copy(first).isAllWell)
        var compared: [ImportPlan.Pair: Bool] = [:]
        let second = try plan(["CARD"], compared: &compared)
        XCTAssertEqual(second.items.count, 0)
        XCTAssertEqual(second.counts, [.init(files: 4, bytes: 4_010, new: 0)])
        XCTAssertEqual(second.example, "\(day)/IMG_0001.CR3", "the line under Folder stays")
        XCTAssertEqual(compared, [:], "the size and the time tell")
    }

    func testRAWsOfOneSizeFromTwoCamerasAreToldApart() throws {
        // Cameras that write every RAW in one size, set to one time.
        for camera in ["A", "B"] {
            for n in 1...2 { try write("\(camera)/DCIM/100NIKON/DSC_000\(n).NEF", at: noon) }
        }
        copy(try plan(["A"]))
        let second = try plan(["B"])
        XCTAssertEqual(names(second), ["\(day)/DSC_0001 2.NEF", "\(day)/DSC_0002 2.NEF"])
        copy(second)
        XCTAssertEqual(try plan(["A", "B"]).items.count, 0)
        // Both at once, into an empty folder: the second camera's is another photo there too.
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertEqual(names(try plan(["A", "B"], onto: [other])).sorted(),
                       ["DSC_0001 2.NEF", "DSC_0001.NEF", "DSC_0002 2.NEF", "DSC_0002.NEF"].map { "\(day)/\($0)" })
    }

    func testASizeProvesNothingWhenItIsTheOnlyOne() throws {
        // One photo of each of two cameras, taken at one time: nothing says whether those cameras write every RAW in one size.
        for camera in ["A", "B"] { try write("\(camera)/DCIM/100NIKON/DSC_0001.NEF") }
        copy(try plan(["A"]))
        XCTAssertEqual(names(try plan(["B"])), ["\(day)/DSC_0001 2.NEF"])
        XCTAssertEqual(try plan(["A"]).items.count, 0)
    }

    func testAPhotoWhoseTimeDiffersIsKnownByItsContent() throws {
        let photo = Self.random(200_000)
        try write("CARD/DCIM/100CANON/IMG_0001.CR3", photo)
        // What a disk that keeps times to two seconds made of it, or a tool that sets its own.
        try write("Pictures/\(day)/IMG_0001.CR3", photo, at: noon + 1)
        var compared: [ImportPlan.Pair: Bool] = [:]
        XCTAssertEqual(try plan(["CARD"], compared: &compared).items.count, 0)
        XCTAssertEqual(compared.map(\.value), [true])
        // The answer is kept: nothing is read again when the window's plan is made anew.
        for key in compared.keys { compared[key] = false }
        XCTAssertEqual(names(try plan(["CARD"], compared: &compared)), ["\(day)/IMG_0001 2.CR3"])
        // Another photo of that name and size.
        try write("Pictures/\(day)/IMG_0001.CR3", Self.random(200_000), at: noon + 1)
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0001 2.CR3"])
    }

    func testTheSameNameFromTwoCamerasGetsANumber() throws {
        for (camera, count) in [("A", 1_000), ("B", 2_000), ("C", 3_000)] {
            try write("\(camera)/DCIM/100CANON/IMG_0042.CR3", Self.random(count), at: noon + Double(count))
        }
        let plan = try plan(["A", "B", "C"])
        XCTAssertEqual(names(plan), ["\(day)/IMG_0042.CR3", "\(day)/IMG_0042 2.CR3", "\(day)/IMG_0042 3.CR3"])
        XCTAssertEqual(plan.counts.map(\.new), [1, 1, 1])
        copy(plan)
        XCTAssertEqual(try self.plan(["C", "B", "A"]).items.count, 0, "in whatever order they are put in")
    }

    func testAPairAndItsSidecarsShareOneStem() throws {
        try write("Pictures/\(day)/IMG_0042.JPG", at: noon - 3_600)
        for name in ["IMG_0042.CR3", "IMG_0042.JPG", "IMG_0042.CR3.xmp", "IMG_0042.xmp", "IMG_0042.WAV"] {
            try write("CARD/DCIM/100CANON/" + name)
        }
        XCTAssertEqual(names(try plan(["CARD"])).sorted(), ["\(day)/IMG_0042 2.CR3", "\(day)/IMG_0042 2.CR3.xmp", "\(day)/IMG_0042 2.JPG",
                                                            "\(day)/IMG_0042 2.WAV", "\(day)/IMG_0042 2.xmp"])
    }

    func testRAWAndJPEGFromTwoCardsBecomeAPair() throws {
        try write("A/DCIM/100CANON/IMG_0042.CR3", at: noon)
        try write("B/DCIM/100CANON/IMG_0042.JPG", at: noon + 2)
        XCTAssertEqual(names(try plan(["A", "B"])), ["\(day)/IMG_0042.CR3", "\(day)/IMG_0042.JPG"])
        copy(try plan(["A"]))
        XCTAssertEqual(names(try plan(["B"])), ["\(day)/IMG_0042.JPG"], "also when it comes later")
        // The JPEG of another camera, a minute later, is no partner.
        try setTime(noon + 60, of: root.appendingPathComponent("B/DCIM/100CANON/IMG_0042.JPG"))
        XCTAssertEqual(names(try plan(["B"])), ["\(day)/IMG_0042 2.JPG"])
    }

    func testMirroredCardsAreCopiedOnce() throws {
        for n in 1...3 {
            let photo = Self.random(1_000 * n)
            for card in ["A", "B"] { try write("\(card)/DCIM/100CANON/IMG_000\(n).CR3", photo, at: noon + Double(n)) }
        }
        try write("B/DCIM/100CANON/IMG_0004.CR3")
        let plan = try plan(["A", "B"])
        XCTAssertEqual(plan.items.map(\.source), [0, 0, 0, 1])
        XCTAssertEqual(plan.counts.map(\.new), [3, 1])
    }

    /// A file that another card brings is not there yet: the plan says how many a card has of those, and of which cards.
    func testAPlanTellsWhatComesFromAnotherCard() throws {
        for n in 1...4 {
            let photo = Self.random(1_000 * n)
            for card in ["A", "B", "C"] where card != "B" || n < 3 {
                try write("\(card)/DCIM/100CANON/IMG_000\(n).CR3", photo, at: noon + Double(n))
            }
        }
        try write("B/DCIM/100CANON/IMG_0009.CR3")
        try write("C/DCIM/100CANON/IMG_0008.CR3")
        try FileManager.default.copyItem(at: root.appendingPathComponent("B/DCIM/100CANON/IMG_0009.CR3"),
                                         to: root.appendingPathComponent("C/DCIM/100CANON/IMG_0009.CR3"))
        func counts(_ names: [String], anyway: [String] = [], onto destinations: [URL]? = nil) throws -> [String] {
            try plan(names, onto: destinations, anyway: anyway).counts.map { "\($0.new) \($0.shared) \($0.others)" }
        }
        XCTAssertEqual(try counts(["A"]), ["4 0 []"])
        XCTAssertEqual(try counts(["A", "B", "C"]), ["4 0 []", "1 2 [0]", "1 5 [0, 1]"])
        // Those of Import Anyway are planned first, wherever they stand.
        XCTAssertEqual(try counts(["A", "B"], anyway: ["B"]), ["2 2 [1]", "3 0 []"])
        // One that a place lacks and another card brings to the other place is counted once, as new.
        let backup = try addBackup()
        copy(try plan(["B"]))
        XCTAssertEqual(try counts(["A", "B"], onto: [to, backup]), ["4 0 []", "1 2 [0]"])
        copy(try plan(["A"]))
        XCTAssertEqual(try counts(["A", "B"]), ["0 0 []", "0 0 []"], "there is there")
        // The same name twice on one card is nobody else's.
        try write("D/DCIM/100CANON/IMG_0007.CR3", Data(count: 500))
        try write("D/DCIM/101CANON/IMG_0007.CR3", Data(count: 500))
        XCTAssertEqual(try counts(["D"]), ["1 0 []"])
    }

    func testAnEditedJPEGDoesNotBringItsRAWAgain() throws {
        try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("CARD/DCIM/100CANON/IMG_0042.JPG")
        copy(try plan(["CARD"]))
        try write("Pictures/\(day)/IMG_0042.JPG", at: noon + 100)
        let second = try plan(["CARD"])
        XCTAssertEqual(names(second), ["\(day)/IMG_0042 2.JPG"])
        copy(second)
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
    }

    func testAChangedSidecarStaysAsItIs() throws {
        try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("CARD/DCIM/100CANON/IMG_0042.xmp")
        copy(try plan(["CARD"]))
        try write("Pictures/\(day)/IMG_0042.xmp", at: noon + 100)
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
        try FileManager.default.removeItem(at: to.appendingPathComponent("\(day)/IMG_0042.xmp"))
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0042.xmp"], "one that is missing comes again")
    }

    func testAPhotoThereUnderANumberIsFound() throws {
        let photo = try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("Pictures/\(day)/IMG_0042.CR3")
        try write("Pictures/\(day)/IMG_0042 7.CR3", Data(contentsOf: photo))
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
        try write("CARD/DCIM/100CANON/IMG_0042.JPG")
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0042 7.JPG"], "and its JPEG goes beside it")
    }

    /// A folder, a link and a hidden file keep their names from the photos too: the shot gets the next number, and is there then.
    func testANameThatIsNoPhotosIsTaken() throws {
        let fm = FileManager.default
        for kind in ["folder", "link", "hidden", "dead link"] {
            let to = root.appendingPathComponent(kind, isDirectory: true), taken = to.appendingPathComponent("\(day)/img_0042.JPG")
            try write("CARD/DCIM/100CANON/IMG_0042.CR3", Data(kind.utf8))
            try write("CARD/DCIM/100CANON/IMG_0042.JPG", Data(kind.utf8))
            try fm.createDirectory(at: taken.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch kind {
            case "folder": try fm.createDirectory(at: taken, withIntermediateDirectories: true)
            case "link": try fm.createSymbolicLink(at: taken, withDestinationURL: write("Elsewhere/other.JPG"))
            case "hidden":
                try Data([1]).write(to: taken)
                XCTAssertEqual(chflags(taken.path, UInt32(UF_HIDDEN)), 0)
            default: try fm.createSymbolicLink(at: taken, withDestinationURL: root.appendingPathComponent("nowhere"))
            }
            let first = try plan(["CARD"], onto: [to])
            XCTAssertEqual(names(first).sorted(), ["\(day)/IMG_0042 2.CR3", "\(day)/IMG_0042 2.JPG"], kind)
            XCTAssertTrue(copy(first).isAllWell, kind)
            XCTAssertEqual(try plan(["CARD"], onto: [to]).items.count, 0, kind)
        }
        // One that has no extension, and what is in the way of nothing.
        try write("CARD/DCIM/100CANON/README", Data([1]))
        try fm.createDirectory(at: to.appendingPathComponent("\(day)/readme"), withIntermediateDirectories: true)
        try fm.createDirectory(at: to.appendingPathComponent("\(day)/IMG_0042"), withIntermediateDirectories: true)
        XCTAssertEqual(names(try plan(["CARD"])).sorted(), ["\(day)/IMG_0042.CR3", "\(day)/IMG_0042.JPG", "\(day)/README 2"])
    }

    func testNamesThatDifferInLetterCaseAreOneName() throws {
        try write("Pictures/\(day)/img_0042.cr3")
        try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0042 2.CR3"])
    }

    func testThePairStaysTogetherAtMidnight() throws {
        let midnight = noon + 43_200
        try write("CARD/DCIM/100CANON/IMG_0042.CR3", at: midnight - 1)
        try write("CARD/DCIM/100CANON/IMG_0042.JPG", at: midnight + 1)
        try write("CARD/DCIM/100CANON/IMG_0043.CR3", at: midnight + 5)
        XCTAssertEqual(names(try plan(["CARD"])), ["\(day)/IMG_0042.CR3", "\(day)/IMG_0042.JPG", "2026-12-27/IMG_0043.CR3"])
    }

    func testAFolderIsMadeOfTheDayAndTheCard() throws {
        func path(_ text: String, card: String = "EOS_DIGITAL") throws -> String { try ImportFolder(text).path(for: noon, card: card) }
        XCTAssertEqual(try path("{date}"), day)
        XCTAssertEqual(try path("{year}/{month}-{day} {card}"), "2026/12-26 EOS_DIGITAL")
        XCTAssertEqual(try path("Kim and Lee"), "Kim and Lee")
        XCTAssertEqual(try path(" {{x}}/ {year} / "), "{x}/2026", "a / at the end is one still being typed")
        XCTAssertEqual(try path(""), "")
        XCTAssertEqual(try path("{card}", card: "{date}/7"), "{date}-7", "a card's name is no template, and no path")
        func refusal(_ text: String) -> String? {
            do { _ = try ImportFolder(text) } catch { return "\(error)" }
            return nil
        }
        XCTAssertEqual(refusal("{camera}"), "{camera} cannot be used here")
        XCTAssertEqual(refusal("{index:3}"), "{index:3} cannot be used here")
        XCTAssertEqual(refusal("{foo}"), "unknown placeholder {foo} ({card} {date} {day} {month} {year}; {{ and }} for braces)")
        XCTAssertEqual(refusal("{date"), "a { without its } in {date")
    }

    func testAFolderNeverLeavesTo() throws {
        for text in ["..", "../elsewhere", "{year}/../..", ".hidden", "a/ /b"] {
            XCTAssertThrowsError(try ImportFolder(text), text) { XCTAssertTrue($0 is RenameTemplate.Invalid) }
        }
        XCTAssertEqual(try ImportFolder("/etc/{year}").path(for: noon, card: ""), "etc/2026")
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        XCTAssertThrowsError(try ImportFolder("{card}").path(for: noon, card: ".."))
        XCTAssertThrowsError(try ImportFolder("{card}").path(for: noon, card: ""))
    }

    func testWhatCannotBeWrittenToIsRefused() throws {
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        func refusal(_ to: URL, folder: String = "{date}", of names: [String] = ["CARD"]) -> String? {
            do { _ = try plan(names, folder: folder, onto: [to]) } catch { return "\(error)" }
            return nil
        }
        XCTAssertEqual(refusal(root.appendingPathComponent("Shoots")), "Shoots is not there. Its disk may not be connected.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Shoots").path), "it is never made")
        let outside = "Choose a folder outside the ones the photos come from."
        XCTAssertEqual(refusal(root.appendingPathComponent("CARD/DCIM")), outside)
        // The folder made there is a source itself, or leads into one.
        try write("Pictures/Old/IMG_0002.JPG")
        XCTAssertEqual(refusal(to, folder: "Old", of: ["Pictures/Old"]), outside)
        try FileManager.default.createSymbolicLink(at: to.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("CARD"))
        XCTAssertEqual(refusal(to, folder: "link/{year}"), outside)
        try write("Pictures/file", Data())
        XCTAssertEqual(refusal(to, folder: "file"), "Cannot look into file: Not a directory")
        try XCTSkipIf(geteuid() == 0, "root may write everywhere")
        chmod(to.path, 0o555)
        XCTAssertEqual(refusal(to), "Peekaboo may not write into Pictures.")
    }

    func testThePlanSaysWhatEachDiskNeeds() throws {
        for n in 1...3 { try write("CARD/DCIM/100CANON/IMG_000\(n).CR3", Self.random(n)) }
        var volume = statfs()
        XCTAssertEqual(statfs(to.path, &volume), 0)
        let other = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let one = try plan(["CARD"]), two = try plan(["CARD"], onto: [to, other])
        XCTAssertEqual(one.spaces.map(\.needed), [3 * Int64(volume.f_bsize)], "a file takes whole blocks")
        XCTAssertEqual(two.spaces.map(\.needed), [6 * Int64(volume.f_bsize)], "two folders of one disk share its space")
        XCTAssertGreaterThan(one.spaces[0].free, 0)
        XCTAssertFalse(one.spaces[0].volume.isEmpty)
        XCTAssertEqual(two.places.map(\.name), ["Pictures", "Backup"], "one disk has both: the folders tell them apart")
        XCTAssertEqual([one.isOneDisk, two.isOneDisk], [nil, true])
        XCTAssertTrue(ImportPlan.Space(volume: "", needed: 5, free: 5).isEnough)
        XCTAssertFalse(ImportPlan.Space(volume: "", needed: 6, free: 5).isEnough)
        // Two disks, then what the second one may be instead.
        let backup = try addBackup(), made = disk
        let apart = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(apart.spaces, [.init(volume: "Macintosh HD", needed: 3 * 4_096, free: 1_000_000),
                                      .init(volume: "Backup", needed: 3 * 512, free: 2_000_000)])
        XCTAssertEqual(apart.places.map(\.name), ["Macintosh HD", "Backup"])
        XCTAssertEqual(apart.isOneDisk, false)
        func second(_ change: @escaping (inout ImportDisk) -> Void) throws -> ImportPlan {
            disk = { folder in
                guard var found = made(folder), found.name == "Backup" else { return made(folder) }
                change(&found)
                return found
            }
            return try plan(["CARD"], onto: [to, backup])
        }
        let container = try second { ($0.pool, $0.free) = ("disk3", 1_000_000) }
        XCTAssertEqual(container.spaces, [.init(volume: "Macintosh HD and Backup", needed: 3 * 4_096 + 3 * 512, free: 1_000_000)],
                       "two volumes of one APFS container share its space")
        XCTAssertEqual(container.isOneDisk, true)
        let partition = try second { $0.drives = [1] }
        XCTAssertEqual(partition.isOneDisk, true, "two partitions of one drive")
        XCTAssertEqual(partition.spaces.count, 2)
        XCTAssertNil(try second { $0.drives = [] }.isOneDisk, "a server, a disk image: nothing says where it is")
        XCTAssertEqual(try second { ($0.name, $0.pool) = ("Macintosh HD", "disk3") }.spaces.map(\.volume), ["Macintosh HD"], "one disk")
    }

    /// Two disks of one name, as a pair of one model has when it is new, are told apart by their folders, whatever is said of one.
    func testTwoDisksOfOneNameAreToldApart() throws {
        for n in 1...2 { try write("CARD/DCIM/100CANON/IMG_000\(n).CR3") }
        let backup = try addBackup(), made = disk
        var isReadOnly = false
        disk = { folder in
            made(folder).map { .init(name: "Untitled", pool: $0.pool, free: $0.free, block: $0.block, isReadOnly: isReadOnly, drives: $0.drives) }
        }
        let plan = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(plan.places.map(\.name), ["Pictures", "Backup"])
        XCTAssertEqual(plan.spaces.map(\.volume), ["Pictures", "Backup"])
        XCTAssertEqual(plan.isOneDisk, false)
        let report = copy(plan) { copier in
            copier.writes = { copy, _ in copy.path.contains("/Backup/") ? ENOSPC : 0 }
            copier.afterFile = { [unowned copier] _ in XCTAssertEqual(copier.progress.ended, ["Backup is full"]) }
        }
        XCTAssertEqual(report.text, "2 files copied to Pictures and checked in 1 s.\nBackup is full: 2 files are not on it.")
        let unkept = copy(try self.plan(["CARD"], onto: [to, backup])) { $0.flushes = { $0.lastPathComponent == "lock" ? EIO : 0 } }
        XCTAssertEqual(unkept.notes, ["Backup may not have kept everything: Input/output error. Import again to see what is missing."])
        isReadOnly = true
        XCTAssertThrowsError(try self.plan(["CARD"], onto: [to, backup])) {
            XCTAssertEqual("\($0)", "Backup can only be read. Choose another folder, or untick it.")
        }
    }

    /// One name is one photo's in both places, whatever each has already.
    func testTheBackupHasTheSameNames() throws {
        let backup = try addBackup()
        for (camera, count) in [("A", 1_000), ("B", 2_000)] {
            try write("\(camera)/DCIM/100CANON/IMG_0042.CR3", Self.random(count), at: noon + Double(count))
        }
        let first = try plan(["A", "B"], onto: [to, backup])
        XCTAssertEqual(names(first), ["\(day)/IMG_0042.CR3", "\(day)/IMG_0042 2.CR3"])
        XCTAssertEqual(first.items.map(\.needs), [[true, true], [true, true]])
        XCTAssertEqual(first.places.map(\.needs), [2, 2])
        // Another photo has the name in the backup only.
        try write("Backup/\(day)/IMG_0042.CR3")
        XCTAssertEqual(names(try plan(["A"], onto: [to, backup])), ["\(day)/IMG_0042 2.CR3"])
    }

    /// The backup was added later, or was full: it gets what it lacks, under the names that To has.
    func testAFileMissingOnlyFromTheBackupIsCopiedThere() throws {
        let backup = try addBackup()
        try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("CARD/DCIM/100CANON/IMG_0042.JPG")
        try write("Pictures/\(day)/IMG_0042.CR3", at: noon + 500)
        copy(try plan(["CARD"]))
        XCTAssertEqual(try plan(["CARD"]).items.count, 0)
        let late = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(names(late).sorted(), ["\(day)/IMG_0042 2.CR3", "\(day)/IMG_0042 2.JPG"])
        XCTAssertEqual(late.items.map(\.needs), [[false, true], [false, true]])
        XCTAssertEqual(late.counts.map(\.new), [2], "what one place lacks is new")
        XCTAssertEqual(late.places.map(\.needs), [0, 2])
        XCTAssertEqual(late.spaces.map(\.needed), [0, 12 * 512])
        XCTAssertTrue(copy(late).isAllWell)
        XCTAssertEqual(try plan(["CARD"], onto: [to, backup]).items.count, 0)
        // A photo that somebody deleted from To comes from the card again, under the name that the backup has.
        try FileManager.default.removeItem(at: to.appendingPathComponent("\(day)/IMG_0042 2.CR3"))
        try FileManager.default.removeItem(at: to.appendingPathComponent("\(day)/IMG_0042.CR3"))
        let culled = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(names(culled), ["\(day)/IMG_0042 2.CR3"])
        XCTAssertEqual(culled.items.map(\.needs), [[true, false]])
        // Where the number that To has is another photo's in the backup, neither that one nor any other of To's is taken.
        try FileManager.default.removeItem(at: backup)
        copy(culled)
        try write("Pictures/\(day)/IMG_0042.CR3", at: noon + 500)
        try write("Backup/\(day)/IMG_0042 2.CR3", at: noon + 900)
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, backup])).sorted(), ["\(day)/IMG_0042 3.CR3", "\(day)/IMG_0042 3.JPG"])
    }

    /// RAW and sidecar keep the names that To has in a backup that is added later, also when the JPEG was edited in To since (a
    /// rotation saved, a crop) and comes from the card again with a number.
    func testAnEditedJPEGDoesNotRenameItsRAWInTheBackup() throws {
        let backup = try addBackup(), raw = try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("CARD/DCIM/100CANON/IMG_0042.JPG")
        try write("CARD/DCIM/100CANON/IMG_0042.xmp")
        copy(try plan(["CARD"]))
        try write("Pictures/\(day)/IMG_0042.JPG", at: noon + 5_000)
        let late = try plan(["CARD"], onto: [to, backup]), expected = ["IMG_0042.CR3", "IMG_0042 2.JPG", "IMG_0042.xmp"].map { "\(day)/\($0)" }
        XCTAssertEqual(names(late), expected)
        XCTAssertEqual(late.items.map(\.needs), [[false, true], [true, true], [false, true]])
        XCTAssertTrue(copy(late).isAllWell)
        XCTAssertEqual(try data("Backup/\(day)/IMG_0042.CR3"), try Data(contentsOf: raw))
        XCTAssertEqual(try plan(["CARD"], onto: [to, backup]).items.count, 0)
        // Another backup, now that To has the JPEG under a number.
        let again = root.appendingPathComponent("Backup 2", isDirectory: true)
        try FileManager.default.createDirectory(at: again, withIntermediateDirectories: true)
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, again])), expected)
        // The RAW does not go beside another photo's JPEG, though its own name is free there.
        try write("Backup 2/\(day)/IMG_0042.JPG", at: noon + 1)
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, again])),
                       ["IMG_0042 2.CR3", "IMG_0042 2.JPG", "IMG_0042 2.xmp"].map { "\(day)/\($0)" })
        // Nor the sidecar beside another RAW, when its own is there under a number.
        for name in ["Backup 2/\(day)", "Pictures/\(day)/IMG_0042.JPG", "Pictures/\(day)/IMG_0042 2.JPG", "CARD/DCIM/100CANON/IMG_0042.JPG"] {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try write("Backup 2/\(day)/IMG_0042.CR3", at: noon + 1)
        try write("Backup 2/\(day)/IMG_0042 2.CR3", Data(contentsOf: raw))
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, again])), ["\(day)/IMG_0042 2.xmp"])
    }

    /// No name is given in one place that is another photo's in the other, whichever of them lacks the file.
    func testANameIsOnePhotosInBothPlaces() throws {
        let backup = try addBackup(), jpeg = try write("CARD/DCIM/100CANON/IMG_0042.JPG")
        // To has the photo as 2, which is another one in the backup, and a RAW that is not its own as IMG_0042.
        try write("Pictures/\(day)/IMG_0042 2.JPG", Data(contentsOf: jpeg))
        try write("Pictures/\(day)/IMG_0042.CR3", at: noon + 500)
        try write("Backup/\(day)/IMG_0042 2.JPG", at: noon + 900)
        XCTAssertEqual(names(try plan(["CARD"], onto: [to, backup])), ["\(day)/IMG_0042 3.JPG"])
        // It lacks the RAW, whose number is taken there; as IMG_0042 it has a JPEG of the same second.
        for name in ["Pictures/\(day)/IMG_0042.CR3", "Backup/\(day)/IMG_0042 2.JPG"] {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try write("CARD/DCIM/100CANON/IMG_0042.CR3")
        try write("Pictures/\(day)/IMG_0042 2.CR3", at: noon + 500)
        try write("Pictures/\(day)/IMG_0042.JPG", at: noon + 1)
        let plan = try plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(names(plan), ["\(day)/IMG_0042 3.CR3", "\(day)/IMG_0042 2.JPG"])
        XCTAssertEqual(plan.items.map(\.needs), [[true, true], [false, true]])
        // It has the RAW as 3, which is another one in the backup: 2 is the JPEG's there, and another RAW's.
        try write("Pictures/\(day)/IMG_0042 3.CR3", data("CARD/DCIM/100CANON/IMG_0042.CR3"))
        try write("Backup/\(day)/IMG_0042 3.CR3", at: noon + 900)
        let late = try self.plan(["CARD"], onto: [to, backup])
        XCTAssertEqual(names(late), ["\(day)/IMG_0042 4.CR3", "\(day)/IMG_0042 2.JPG"])
        XCTAssertEqual(late.items.map(\.needs), [[false, true], [false, true]])
    }

    /// What a second place cannot be, and what to do then. Nothing is made anywhere.
    func testASecondPlaceThatIsNoneIsRefused() throws {
        let backup = try addBackup(), made = disk, fm = FileManager.default
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        func refusal(_ second: URL, to first: URL? = nil, folder: String = "{date}", of names: [String] = ["CARD"]) -> String? {
            do { _ = try plan(names, folder: folder, onto: [first ?? to, second]) } catch { return "\(error)" }
            return nil
        }
        func at(_ path: String) -> URL { root.appendingPathComponent(path, isDirectory: true) }
        let other = " Choose another folder, or untick it."
        XCTAssertNil(refusal(backup))
        // Its disk is not connected, also when the folder it was mounted on stayed.
        XCTAssertEqual(refusal(at("Archive/Shoots")), "Archive is not connected. Connect it, choose another folder, or untick it.")
        disk = { $0.path.contains("/Backup") ? nil : made($0) }
        XCTAssertEqual(refusal(backup), "Backup is not connected. Connect it, choose another folder, or untick it.")
        XCTAssertEqual(refusal(to, to: backup), "Backup is not there. Its disk may not be connected.")
        disk = made
        XCTAssertEqual(refusal(at("Backup/Shoots")), "Shoots is not there." + other)
        XCTAssertEqual(refusal(URL(fileURLWithPath: "/no/such/Shoots")), "Shoots is not there." + other)
        // What is there and no folder: a file, and a link to a folder on a disk, which says so.
        let file = try write("file.txt"), link = at("Dangling"), elsewhere = FileManager.default.temporaryDirectory
        XCTAssertEqual(refusal(file), "file.txt is no folder." + other)
        XCTAssertEqual(refusal(backup, to: file), "file.txt is no folder.")
        try fm.createSymbolicLink(at: link, withDestinationURL: at("Archive/Shoots"))
        XCTAssertEqual(refusal(link), "Dangling is not connected. Connect it, choose another folder, or untick it.")
        let outside = elsewhere.appendingPathComponent("peekaboo-link-\(UUID().uuidString)", isDirectory: false)
        try fm.createSymbolicLink(at: outside, withDestinationURL: at("Archive/Shoots"))
        defer { unlink(outside.path) }
        XCTAssertEqual(refusal(outside), "\(outside.lastPathComponent) is not there. Its disk may not be connected." + other)
        XCTAssertFalse(fm.fileExists(atPath: at("Archive").path))
        XCTAssertFalse(fm.fileExists(atPath: at("Backup/Shoots").path))
        // To itself, in it or around it, by whatever path.
        try fm.createDirectory(at: at("Pictures/Caf\u{e9}"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: at("link"), withDestinationURL: to)
        let same = "The second place is the same folder as To." + other
        XCTAssertEqual(refusal(to), same)
        XCTAssertEqual(refusal(at("link")), same)
        XCTAssertEqual(refusal(at("Pictures/Cafe\u{301}"), to: at("Pictures/Caf\u{e9}")), same)
        for path in ["Pictures/Caf\u{e9}", "link/Cafe\u{301}"] {
            XCTAssertEqual(refusal(at(path)), "The second place is inside To." + other, path)
            XCTAssertEqual(refusal(to, to: at(path)), "To is inside the second place." + other, path)
        }
        if fm.fileExists(atPath: at("PICTURES").path) {  // (Not on a disk that minds letter case.)
            XCTAssertEqual(refusal(at("PICTURES")), same)
            XCTAssertEqual(refusal(at("PICTURES/caf\u{e9}")), "The second place is inside To." + other)
        }
        // Where the photos come from; a folder of the second place may be one of them.
        XCTAssertEqual(refusal(at("CARD/DCIM")), "The second place is inside a folder the photos come from." + other)
        try write("Backup/Old/IMG_0002.JPG")
        XCTAssertNil(refusal(backup, of: ["Backup/Old"]))
        XCTAssertEqual(refusal(backup, folder: "Old", of: ["Backup/Old"]), "The second place is inside a folder the photos come from." + other)
        // One folder of a day in both, through a link.
        try fm.createDirectory(at: at("Pictures/\(day)"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: at("Backup/\(day)"), withDestinationURL: at("Pictures/\(day)"))
        XCTAssertEqual(refusal(backup), "\(day) is one folder in both places." + other)
        try fm.removeItem(at: at("Backup/\(day)"))
        try write("Backup/file", Data())
        XCTAssertEqual(refusal(backup, folder: "file"), "Cannot look into file on Backup: Not a directory")
        disk = { folder in
            guard var found = made(folder) else { return nil }
            found.isReadOnly = found.name == "Backup"
            return found
        }
        XCTAssertEqual(refusal(backup), "Backup can only be read." + other)
        disk = made
        try XCTSkipIf(geteuid() == 0, "root may write everywhere")
        chmod(backup.path, 0o555)
        XCTAssertEqual(refusal(backup), "Peekaboo may not write into Backup." + other)
    }

    /// The folder where a disk is mounted can stay when the disk is gone: photos copied into it would fill the startup disk.
    func testTheFolderOfADiskThatIsAwayIsNoDisk() throws {
        let folder = try addBackup(), mounts = try XCTUnwrap(realpath(root.path, nil))
        defer { free(mounts) }
        let there = try XCTUnwrap(ImportDisk(folder: folder))
        XCTAssertFalse(there.name.isEmpty)
        XCTAssertGreaterThan(there.free, 0)
        XCTAssertGreaterThan(there.block, 0)
        XCTAssertFalse(there.isReadOnly)
        XCTAssertEqual(ImportDisk(folder: to)?.pool, there.pool)
        XCTAssertEqual(ImportDisk(folder: to)?.drives, there.drives)
        XCTAssertNil(ImportDisk(folder: folder, mounts: String(cString: mounts) + "/"))
        XCTAssertNil(ImportDisk(folder: folder.appendingPathComponent("none")))
        XCTAssertNil(ImportDisk(folder: try write("file")))
    }

    func testAPlanStopsWhenItIsAsked() throws {
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        var compared: [ImportPlan.Pair: Bool] = [:]
        let card = try source("CARD")
        XCTAssertNil(try ImportPlan.make(.init(sources: [card], destinations: [to], folder: ImportFolder("")), files: [card.list()!.files],
                                         compared: &compared, isStopped: { true }))
    }

    /// Random shoots of up to three cameras: RAW, JPEG or both, on one card, split over two or mirrored, sidecars with some, many of
    /// one size and within seconds; imported in part, stopped, edited and imported again. No photo is ever lost, copied twice or
    /// overwritten.
    func testNoPhotoIsLostWhateverIsImportedInWhichOrder() throws {
        var generator = SplitMix(seed: UInt64(ProcessInfo.processInfo.environment["PEEKABOO_IMPORT_SEED"] ?? "") ?? 131)
        for round in 0..<(Int(ProcessInfo.processInfo.environment["PEEKABOO_IMPORT_SHOOTS"] ?? "") ?? 25) {
            var cards: [String] = [], photos: [(ext: String, content: Data)] = []
            for camera in 0..<Int.random(in: 1...3, using: &generator) {
                let mode = Int.random(in: 0..<5, using: &generator), first = Int.random(in: 1...3, using: &generator)
                let names = ["\(round)/\(camera)A", "\(round)/\(camera)B"]
                for n in first..<(first + Int.random(in: 1...4, using: &generator)) {
                    let time = noon + Double(Int.random(in: 0..<2_000, using: &generator))
                    func shoot(_ ext: String, on cards: [String]) throws {
                        let size = Bool.random(using: &generator) ? 500 : Int.random(in: 100..<900, using: &generator)
                        let content = Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) })
                        photos.append((ext, content))
                        for card in cards { try write("\(card)/DCIM/100CANON/IMG_\(n).\(ext)", content, at: time + Double(ext == "JPG" ? 1 : 0)) }
                    }
                    switch mode {
                    case 0: try shoot("CR3", on: [names[0]])
                    case 1: try shoot("JPG", on: [names[0]])
                    case 2: try shoot("CR3", on: [names[0]]); try shoot("JPG", on: [names[0]])
                    case 3: try shoot("CR3", on: [names[0]]); try shoot("JPG", on: [names[1]])
                    default: try shoot("CR3", on: names); try shoot("JPG", on: names)
                    }
                }
                cards += names.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
            }
            let to = root.appendingPathComponent("\(round)/to", isDirectory: true)
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            var edited: [Data] = []
            for _ in 0..<Int.random(in: 0...3, using: &generator) {
                let some = cards.filter { _ in Bool.random(using: &generator) }
                guard !some.isEmpty else { continue }
                let plan = try plan(some, onto: [to]), stop = Int.random(in: 0...plan.items.count, using: &generator)
                let done = OSAllocatedUnfairLock(initialState: 0)
                // What a card may be taken out for: a photo that nowhere else has would be gone with it.
                let shots = Set(some.flatMap { card in contents(root.appendingPathComponent(card)).compactMap { $1 } })
                let onCards = some.map { card in Set(contents(root.appendingPathComponent(card)).compactMap { $1 }) }
                let report = copy(plan) { copier in
                    copier.afterFile = { [unowned self, unowned copier] _ in
                        let sources = copier.done.keys
                        let there = Set(contents(to).compactMap { path, data in path.hasPrefix(".") ? nil : data }).intersection(shots)
                        for n in sources { XCTAssertTrue(onCards[n].isSubset(of: there), "shoot \(round): \(some[n]) is not all there") }
                        if done.withLock({ $0 += 1; return $0 }) == stop { copier.stop() }
                    }
                }
                XCTAssertEqual(report.failures, [], "shoot \(round)")
                // Somebody edits a JPEG there.
                let there = try FileManager.default.subpathsOfDirectory(atPath: to.path).filter { $0.hasSuffix(".JPG") }.sorted()
                if Bool.random(using: &generator), let name = there.randomElement(using: &generator) {
                    let url = to.appendingPathComponent(name)
                    edited.append(try Data(contentsOf: url))
                    try (Data(contentsOf: url) + [1]).write(to: url)
                }
            }
            XCTAssertEqual(copy(try plan(cards, onto: [to])).failures, [], "shoot \(round)")
            XCTAssertEqual(try plan(cards, onto: [to]).items.count, 0, "shoot \(round): one more import finds nothing")
            let there = contents(to).compactMap { path, data in data.map { (ext: String(path.suffix(3)), content: $0) } }
            for photo in photos {
                let copies = there.filter { $0.ext == photo.ext && $0.content == photo.content }.count
                XCTAssertEqual(copies, 1, "shoot \(round)\(edited.contains(photo.content) ? ", edited" : "")")
            }
            try FileManager.default.removeItem(at: root.appendingPathComponent("\(round)"))
        }
    }

    /// Imports into two places, whatever happens: the second one is added later, a disk is full or can only be read from some file on,
    /// or fails at the last flush, files cannot be read, somebody stops it, deletes photos or edits them. When the window says that
    /// both have everything, both do, and one name is one photo's in both.
    func testBothPlacesAreNamedOnlyWhenBothHaveEverything() throws {
        var generator = SplitMix(seed: UInt64(ProcessInfo.processInfo.environment["PEEKABOO_IMPORT_SEED"] ?? "") ?? 131)
        var said = 0, unsaid = 0
        for round in 0..<(Int(ProcessInfo.processInfo.environment["PEEKABOO_IMPORT_SHOOTS"] ?? "") ?? 40) {
            let backup = try addBackup(), here = try XCTUnwrap(to), cards = ["\(round)/A", "\(round)/B"]
            var photos: [String: [Data]] = [:]
            for card in cards {
                for n in 1...Int.random(in: 2...5, using: &generator) {
                    let time = noon + Double(Int.random(in: 0..<20, using: &generator))
                    for ext in [["CR3"], ["JPG"], ["CR3", "JPG"]].randomElement(using: &generator)! {
                        let size = Bool.random(using: &generator) ? 500 : Int.random(in: 100..<900, using: &generator)
                        let content = Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) })
                        try write("\(card)/DCIM/100CANON/IMG_\(n).\(ext)", content, at: time)
                        photos[card, default: []].append(content)
                    }
                }
            }
            func whole(_ folder: URL) -> [String: Data] { contents(folder).compactMapValues { $0 } }
            func assertBoth(_ cards: [String], _ what: String) {
                let places = [whole(here), whole(backup)].map { Set($0.values) }
                for photo in cards.flatMap({ photos[$0]! }) {
                    XCTAssertTrue(places.allSatisfy { $0.contains(photo) }, "shoot \(round): \(what)")
                }
            }
            var isAlone = true, edited: Set<String> = []
            for _ in 0..<6 {
                let some = cards.filter { _ in Int.random(in: 0..<4, using: &generator) > 0 }
                guard !some.isEmpty else { continue }
                // (Later, To alone would give its names without a look at the backup's.)
                isAlone = isAlone && Bool.random(using: &generator)
                let plan = try plan(some, onto: isAlone ? [here] : [here, backup]), count = plan.items.count
                if count == 0, !isAlone { assertBoth(some, "everything is there already") }
                let trouble = Int.random(in: 0..<8, using: &generator), at = Int.random(in: 0...count, using: &generator)
                let begun = OSAllocatedUnfairLock(initialState: Set<String>()), bad = Bool.random(using: &generator) ? "/Backup/" : "/Pictures/"
                func isAfter(_ source: URL) -> Bool { begun.withLock { $0.insert(source.path); return $0.count > at } }
                let report = copy(plan) { copier in
                    copier.writes = { copy, source in
                        guard isAfter(source), copy.path.contains(bad) else { return 0 }
                        return [0: ENOSPC, 1: EROFS, 2: EFBIG][trouble] ?? 0
                    }
                    copier.flushes = { trouble == 5 && $0.lastPathComponent == "lock" && $0.path.contains(bad) ? EIO : 0 }
                    copier.reads = { trouble == 3 && isAfter($0) ? EIO : 0 }
                    copier.afterFile = { if trouble == 4, isAfter($0) { copier.stop() } }
                }
                let places = [whole(here), whole(backup)]
                if Int.random(in: 0..<4, using: &generator) == 0,
                   let name = places[0].keys.filter({ $0.hasSuffix("JPG") }).sorted().randomElement(using: &generator) {
                    try write("Pictures/\(name)", Data("edited in \(round)".utf8), at: noon + 5_000)
                    edited.insert(name)
                }
                guard !isAlone else { continue }
                let text = report.text
                if text.contains(" to 2 ") || text.contains(" to Macintosh HD, ") || report.isAllWell {
                    said += 1
                    XCTAssertFalse(trouble == 5 && plan.places[bad == "/Backup/" ? 1 : 0].needs > 0, "shoot \(round): \(text)")
                    for photo in some.flatMap({ photos[$0]! }) {
                        XCTAssertTrue(places.allSatisfy { $0.values.contains(photo) }, "shoot \(round): \(text)")
                    }
                } else { unsaid += 1 }
                for (name, content) in places[0] where places[1][name] != nil && !edited.contains(name) {
                    XCTAssertTrue(places[1][name] == content, "shoot \(round): \(name) is two photos")
                }
                if Bool.random(using: &generator), let culled = places[0].keys.sorted().randomElement(using: &generator) {
                    try FileManager.default.removeItem(at: here.appendingPathComponent(culled))
                }
            }
            for folder in [here, backup, root.appendingPathComponent("\(round)")] {
                for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: item)
                }
            }
        }
        XCTAssertGreaterThan(said, 5)
        XCTAssertGreaterThan(unsaid, 5)
    }

    private struct SplitMix: RandomNumberGenerator {
        var seed: UInt64
        mutating func next() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
