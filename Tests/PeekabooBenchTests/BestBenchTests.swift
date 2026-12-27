import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooBench
@testable import PeekabooCore

/// `peekaboo-bench best` (#132): what it says of a culled folder. The owner decides by its last lines whether the best frame
/// of a burst is built into the viewer, so they must hold for every row they speak of.
final class BestBenchTests: XCTestCase {
    // MARK: The verdict

    /// A group of four frames taken in turn, the one called best first; `pick` and `four` are the places in it of the one
    /// picked and of the one with four stars.
    private func group(pick: Int? = nil, four: Int? = nil, sharpest: Int = 0, faces: Bool = true) -> BestGroup {
        BestGroup(photos: (0..<4).map { BestPhoto(pick: $0 == pick, stars: $0 == four ? 4 : 0) },
                  looks: Array(repeating: FrameLook(faces: faces ? 1 : 0), count: 4), sharpest: sharpest, first: 1, last: 2, facesDecide: faces)
    }

    private func report(_ groups: [BestGroup], besides photos: [BestPhoto] = []) -> String {
        bestReport(groups.flatMap(\.photos) + photos, groups)
    }

    private func assert(_ text: String, says wanted: String..., never: String..., line: UInt = #line) {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for part in wanted { XCTAssertTrue(words.contains(part), "\"\(part)\" is missing in:\n\(text)", line: line) }
        for part in never { XCTAssertFalse(words.contains(part), "\"\(part)\" is in:\n\(text)", line: line) }
    }

    /// A folder of finished selects has marks, and nothing to compare them with.
    func testAFolderWhosePhotosAllCarryTheSameMarksIsNotOneWithoutMarks() {
        for all in [BestPhoto(pick: true), BestPhoto(stars: 3), BestPhoto(reject: true), BestPhoto(pick: true, stars: 5)] {
            assert(bestReport([all, all], []), says: "All photos of this folder carry the same marks", "NOT MET", never: "No picks")
        }
        assert(bestReport([BestPhoto(), BestPhoto()], []), says: "No picks, stars or rejects in this folder", "NOT MET", never: "same marks")
        // With some rejects there is a table, of a row that is not part of the rule.
        assert(bestReport([BestPhoto(stars: 3), BestPhoto(reject: true, stars: 3)], []), says: "not rejected 1", "not asked",
               "NOT MET by this folder. All its photos carry the same pick and stars", never: "It has no picks")
        assert(bestReport([BestPhoto(), BestPhoto(reject: true)], []), says: "NOT MET by this folder. It has no picks and no stars to judge by.")
    }

    /// Two kinds of rows meet the rule: the picks (the best frame in 41 of 100 groups, no less often than the sharpest) and the
    /// stars (60 of 100, the sharpest in 41). What follows from one of them is said of that one only.
    func testWhatFollowsNamesTheRowsItHoldsFor() {
        let groups = (0..<100).map { i in
            group(pick: i < 41 ? 0 : 1 + i % 3, four: i < 60 ? 0 : 1 + i % 3, sharpest: (41..<60).contains(i) ? 3 : 0)
        }
        let stars = "★1 or more, ★2 or more, ★3 or more, ★4 or more"
        assert(report(groups), says: "It is MET by this folder: picks, \(stars).",
               "is not worth building: it would hide every kept frame in over half of the groups of picks (59 of 100).",
               "The faces are worth their time: in the groups in which they decide the best frame was kept over 3 points more often than "
                   + "the sharpest: ★1 or more (60 and 41 of 100), ★2 or more (60 and 41 of 100), ★3 or more (60 and 41 of 100), "
                   + "★4 or more (60 and 41 of 100).", never: "is worth building")
        // Half of the groups or more in every row: exactly half is enough.
        assert(report((0..<100).map { group(pick: $0 < 50 ? 0 : 1 + $0 % 3) }), says: "is worth building: in each of these rows",
               "The faces can be left out", never: "is not worth building")
    }

    /// The faces are most of the cost of a look: they are judged by the groups in which they decide, among those a row counts.
    func testTheFacesAreJudgedWhereTheyDecide() {
        /// `faces` groups in which faces decide, the best frame picked, the sharpest in all but `missed`; `landscapes` without
        /// faces, `spare` with them but without a pick.
        func said(faces: Int, missed: Int, landscapes: Int, spare: Int = 0) -> String {
            report((0..<faces).map { group(pick: 0, sharpest: $0 < missed ? 1 : 0) }
                   + (0..<landscapes).map { _ in group(pick: 0, faces: false) } + (0..<spare).map { _ in group() })
        }
        // Three points are within three points, four are not; groups without faces do not thin them out.
        assert(said(faces: 100, missed: 3, landscapes: 0), says: "The faces can be left out", "at most 3 points", "picks (100 and 97 of 100).")
        assert(said(faces: 100, missed: 4, landscapes: 0), says: "The faces are worth their time", "picks (100 and 96 of 100).")
        assert(said(faces: 50, missed: 2, landscapes: 100), says: "The faces are worth their time", "picks (50 and 48 of 50).")
        // Fewer than 50 groups say as little of the faces as of the best frame: two of them, or none, are no verdict.
        let unknown = "Whether to look for faces this folder cannot tell: that takes 50 groups in which they decide, and these rows have fewer: "
        for (faces, missed, landscapes, spare) in [(49, 0, 51, 0), (2, 2, 70, 0), (0, 0, 60, 30), (0, 0, 100, 0)] {
            assert(said(faces: faces, missed: missed, landscapes: landscapes, spare: spare), says: "MET by this folder: picks.",
                   unknown + "picks (\(faces) of \(faces + landscapes)).", never: "can be left out", "worth their time")
        }
    }

    /// Six rows are looked at, so one of them passes by luck more often than the rule's 1 in 100.
    func testTheVerdictSaysHowOftenLuckMeetsIt() {
        let caution = "about 1 folder in 30"
        assert(report((0..<60).map { group(pick: $0 < 40 ? 0 : 3, four: $0 % 4) }), says: "It is MET by this folder: picks. - Every row", caution)
        assert(report((0..<60).map { group(pick: $0 < 40 ? 0 : 3) }), says: "It is MET by this folder: picks.", never: caution)
        assert(report((0..<60).map { group(pick: $0 % 4) }), says: "NOT MET", never: caution)
    }

    func testEveryColumnAndTheRuleAreExplained() {
        assert(report((0..<10).map { group(pick: $0 % 4) }), says: "goes on whether the row meets the rule below", "not asked: that a photo",
               "the frame Peekaboo calls best", "as many kept ones as the best did, or more",
               "The rule to go on, which means to build this into Peekaboo", "no: 10 of 50 groups needed", "too few groups to tell")
    }

    // MARK: What is counted

    func testWhatIsNotUnderstoodIsNotRun() throws {
        let plain = try XCTUnwrap(BestOptions(["/a"]))
        XCTAssertEqual([plain.gap, Double(plain.limit)], [AppConfig.default.burstGap, Double(Int.max)])
        let full = try XCTUnwrap(BestOptions(["--gap", "1.5", "/a", "--files", "20"]))
        XCTAssertEqual([full.folder, "\(full.gap)", "\(full.limit)"], ["/a", "1.5", "20"])
        XCTAssertEqual(BestOptions(["/a", "--gap", "0"])?.gap, 0)
        for args in [[], [""], ["--help"], ["/a", "/b"], ["/a", "--gap"], ["/a", "--gap", "1,5"], ["/a", "--gap", "nan"], ["/a", "--gap", "inf"],
                     ["/a", "--gap", "-1"], ["/a", "--files"], ["/a", "--files", "0"], ["/a", "--files", "many"], ["/a", "--file", "3"]] {
            XCTAssertNil(BestOptions(args[...]), "\(args)")
        }
        XCTAssertThrowsError(try bestBench(["/secret-a", "/secret-b"]) { _ in XCTFail("it ran") }) {
            XCTAssertTrue("\($0)".hasPrefix("usage:"))
            XCTAssertFalse("\($0)".contains("secret"))
        }
    }

    func testAPhotoInTwoFoldersOrFormatsCountsOnce() {
        /// What stays of the photos at `paths`, of one camera, with these marks and times.
        func left(_ paths: [String], _ marks: [BestPhoto], line: UInt = #line) -> [String: BestPhoto] {
            let files = paths.enumerated().map { i, path in
                let url = URL(fileURLWithPath: "/shoot/" + path)
                return ImageFile(url: url, name: url.lastPathComponent, byteSize: 1, modified: 1, fileID: UInt64(i + 1))
            }
            let known = zip(files, marks).map { file, photo in
                (file.url, CaptureIndex.Entry(stamp: FileStamp(file)!, metadata: CaptureMetadata(time: photo.taken.map { CaptureTime(local: $0) })))
            }
            let bursts = Bursts(files, index: CaptureIndex(entries: Dictionary(uniqueKeysWithValues: known), isComplete: true), gap: 2)
            let once = withoutCopies(files, marks, in: bursts)
            XCTAssertEqual(once.files.count, once.photos.count, line: line)
            return Dictionary(uniqueKeysWithValues: zip(once.files.map { String($0.url.path.dropFirst(7)) }, once.photos))
        }
        // The exports carry the marks and other fractions of the second; the shoot has the whole burst.
        let exported = left(["Exports/B.jpg", "RAW/A.CR3", "RAW/b.CR3", "RAW/C.CR3"],
                            [BestPhoto(stars: 4, taken: 2), BestPhoto(taken: 1.3), BestPhoto(taken: 2.7), BestPhoto(taken: 3)])
        XCTAssertEqual(exported.keys.sorted(), ["RAW/A.CR3", "RAW/C.CR3", "RAW/b.CR3"])
        XCTAssertEqual(exported.mapValues(\.stars), ["RAW/A.CR3": 0, "RAW/b.CR3": 4, "RAW/C.CR3": 0])
        // The selects of many shoots are the larger folder, and have one frame of the burst. It comes a second after the
        // burst's last in the listing, but is no part of it.
        let selected = left(["Day/A.jpg", "Day/B.jpg", "Day/C.jpg", "Selects/B.jpg", "Selects/X.jpg", "Selects/Y.jpg", "Selects/Z.jpg"],
                            [1, 2, 3, 2, 100, 200, 300].map { BestPhoto(pick: $0 == 2, taken: $0) })
        XCTAssertEqual(selected.keys.sorted(), ["Day/A.jpg", "Day/B.jpg", "Day/C.jpg", "Selects/X.jpg", "Selects/Y.jpg", "Selects/Z.jpg"])
        // Of two with as much of the burst, the one in the larger folder.
        XCTAssertEqual(left(["Few/A.jpg", "Few/B.jpg", "Many/A.jpg", "Many/B.jpg", "Many/C.jpg"], [1, 2, 1, 2, 50].map { BestPhoto(taken: $0) })
                       .keys.sorted(), ["Many/A.jpg", "Many/B.jpg", "Many/C.jpg"])
        // Two formats of a frame are no more of the burst, nor of the folder.
        for (third, second) in [("C", 3.0), ("X", 50)] {
            let day = ["Day/A.jpg", "Day/B.jpg", "Day/\(third).jpg"]
            XCTAssertEqual(left(day + ["Out/A.jpg", "Out/A.tif", "Out/B.jpg", "Out/B.tif"], [1, 2, second, 1, 1, 2, 2].map { BestPhoto(taken: $0) })
                           .keys.sorted(), day)
        }
        // In one folder they are one photo too: beside a kept JPEG its TIFF without marks is no frame left out.
        let formats = left(["A.jpg", "A.tif", "B.heic", "B.jpg"], [
            BestPhoto(pick: true, taken: 1), BestPhoto(taken: 1), BestPhoto(taken: 2), BestPhoto(stars: 3, taken: 2)])
        XCTAssertEqual(formats, ["A.jpg": BestPhoto(pick: true, taken: 1), "B.heic": BestPhoto(stars: 3, taken: 2)])
        // Marks of its own stay, whatever an older backup says. Of two folders as large, the first in the tree is taken.
        let backup = left(["Day/A.jpg", "Day/B.jpg", "Day/C.jpg", "Old/A.jpg", "Old/B.jpg", "Old/C.jpg"], [
            BestPhoto(reject: true, taken: 1), BestPhoto(taken: 2), BestPhoto(stars: 2, taken: 3),
            BestPhoto(pick: true, taken: 1), BestPhoto(pick: true, taken: 2), BestPhoto(stars: 5, taken: 3)])
        XCTAssertEqual(backup.keys.sorted(), ["Day/A.jpg", "Day/B.jpg", "Day/C.jpg"])
        XCTAssertEqual([backup["Day/A.jpg"]?.pick, backup["Day/A.jpg"]?.reject, backup["Day/B.jpg"]?.pick], [false, true, true])
        XCTAssertEqual(backup["Day/C.jpg"]?.stars, 2)
        // Not the same photo: another second, another name, no capture time to tell by.
        let others = ["A/1.jpg", "B/1.jpg", "B/2.jpg", "B/3.jpg", "A/3.jpg"]
        XCTAssertEqual(left(others, [1, 5, 1, nil, nil].map { BestPhoto(taken: $0) }).keys.sorted(), others.sorted())
    }

    /// The whole command on JPEGs made here: four shoots of one burst of three frames, of which the sharpest has four stars in
    /// the file. A folder with the kept frames of all of them, larger than any shoot, and a backup of all, each frame there under
    /// two extensions, change no count.
    func testCopiesInTheFolderChangeNoCount() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-bestbench-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        var shots: [URL] = []
        for shoot in 0..<4 {
            let day = try folder("Day\(shoot)")
            for frame in 0..<3 {
                shots.append(day.appendingPathComponent("IMG_\(shoot)\(frame).jpg"))
                try writeJPEG(contrast: [4, 12, 8][frame], stars: frame == 1 ? 4 : 0, time: "2024:05:0\(shoot + 1) 10:00:0\(frame)", to: shots.last!)
            }
        }
        func run() throws -> String {
            var lines: [String] = []
            try bestBench([root.path]) { lines.append($0) }
            return lines.joined(separator: "\n")
        }
        func counts(_ text: String) -> [Substring] {
            text.split(separator: "\n").filter { line in ["marks:", "bursts,", "groups of", "  ★"].contains(where: line.hasPrefix) }
        }
        let once = try run()
        assert(once, says: "The question: does Peekaboo find the best frame", "The best frame: of the frames of a burst",
               "photos: 12, 0 of them without", "marks: 0 picks, 4 with stars, 0 rejects", ": 4 with 12 photos, the longest 3",
               "★4 or more 4 4 100 % 100 % 0 % 0 % 33 % 1 in 81 no: 4 of 50 groups needed", never: "copies:")
        XCTAssertEqual(counts(once).count, 3 + 4)
        for (name, copied, formats) in [("Selects", shots.filter { $0.lastPathComponent.hasSuffix("1.jpg") }, ["jpg"]),
                                        ("Backup", shots, ["jpg", "jpeg"])] {
            let copies = try folder(name)
            for shot in copied {
                let copy = copies.appendingPathComponent(shot.deletingPathExtension().lastPathComponent)
                for format in formats { try FileManager.default.copyItem(at: shot, to: copy.appendingPathExtension(format)) }
            }
            let twice = try run(), count = copied.count * formats.count
            assert(twice, says: "photos: \(12 + count), 0 of them without", "copies: \(count) of them are in another folder or format too")
            XCTAssertEqual(counts(twice), counts(once), name)
            for word in ["Day", "IMG_", name, root.lastPathComponent] { XCTAssertFalse(twice.contains(word)) }
            try FileManager.default.removeItem(at: copies)
        }
    }

    /// A smooth scene with a pattern of `contrast` over it: the more, the sharper.
    private func writeJPEG(contrast: Int, stars: Int, time: String, to url: URL) throws {
        let width = 240, height = 160
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let scene = 110 + 50 * sin(Double(x) / 30) * cos(Double(y) / 20)
                pixels[y * width + x] = UInt8(scene + Double((x / 2 + y / 2) % 2 == 0 ? contrast : -contrast))
            }
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCStarRating: stars],
        ]
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
    }
}
