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
        XCTAssertTrue(ImportPlan.Space(volume: "", needed: 5, free: 5).isEnough)
        XCTAssertFalse(ImportPlan.Space(volume: "", needed: 6, free: 5).isEnough)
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
                let report = copy(plan) { copier in
                    copier.afterFile = { _ in if done.withLock({ $0 += 1; return $0 }) == stop { copier.stop() } }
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
