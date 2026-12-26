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
               "over 3 points more often than the sharpest for \(stars).", never: "is worth building")
        // Half of the groups or more in every row: exactly half is enough.
        assert(report((0..<100).map { group(pick: $0 < 50 ? 0 : 1 + $0 % 3) }), says: "is worth building: in each of these rows",
               "The faces can be left out", never: "is not worth building")
        // Three points are within three points, four are not.
        for (sharpest, needed) in [(47, false), (46, true)] {
            let text = report((0..<100).map { group(pick: $0 < 50 ? 0 : 3, sharpest: $0 < sharpest ? 0 : 1) })
            assert(text, says: needed ? "The faces are worth their time" : "The faces can be left out")
        }
        // Without faces, the best frame is the sharpest: that says nothing for leaving them out.
        assert(report((0..<100).map { group(pick: $0 < 50 ? 0 : 3, faces: false) }), says: "MET by this folder: picks.",
               "Whether to look for faces this folder cannot tell", never: "can be left out")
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

    /// Photos by their paths, with these marks and times.
    private func photos(_ paths: [String], _ photos: [BestPhoto]) -> (files: [ImageFile], photos: [BestPhoto]) {
        (paths.enumerated().map { i, path in
            let url = URL(fileURLWithPath: "/shoot/" + path)
            return ImageFile(url: url, name: url.lastPathComponent, byteSize: 1, modified: 1, fileID: UInt64(i + 1))
        }, photos)
    }

    func testAPhotoInTwoFoldersCountsOnce() {
        func left(_ paths: [String], _ marks: [BestPhoto], line: UInt = #line) -> [String: BestPhoto] {
            let all = photos(paths, marks), once = withoutCopies(all.files, all.photos)
            XCTAssertEqual(once.files.count, once.photos.count, line: line)
            return Dictionary(uniqueKeysWithValues: zip(once.files.map { String($0.url.path.dropFirst(7)) }, once.photos))
        }
        // The exports carry the marks and other fractions of the second; the shoot has the whole burst.
        let exported = left(["Exports/B.jpg", "RAW/A.CR3", "RAW/b.CR3", "RAW/C.CR3"],
                            [BestPhoto(stars: 4, taken: 2), BestPhoto(taken: 1.3), BestPhoto(taken: 2.7), BestPhoto(taken: 3)])
        XCTAssertEqual(exported.keys.sorted(), ["RAW/A.CR3", "RAW/C.CR3", "RAW/b.CR3"])
        XCTAssertEqual(exported.mapValues(\.stars), ["RAW/A.CR3": 0, "RAW/b.CR3": 4, "RAW/C.CR3": 0])
        // Marks of its own stay, whatever an older backup says. Of two folders as large, the first in the tree is taken.
        let backup = left(["Day/A.jpg", "Day/B.jpg", "Old/A.jpg", "Old/B.jpg"], [
            BestPhoto(reject: true, taken: 1), BestPhoto(taken: 2), BestPhoto(pick: true, taken: 1), BestPhoto(pick: true, taken: 2)])
        XCTAssertEqual(backup.keys.sorted(), ["Day/A.jpg", "Day/B.jpg"])
        XCTAssertEqual([backup["Day/A.jpg"]?.pick, backup["Day/A.jpg"]?.reject, backup["Day/B.jpg"]?.pick], [false, true, true])
        // Not the same photo: another second, another name, no capture time to tell by, a RAW beside its JPEG in one folder.
        let others = ["A/1.jpg", "B/1.jpg", "B/2.jpg", "B/3.jpg", "A/3.jpg", "A/4.CR3", "A/4.jpg"]
        XCTAssertEqual(left(others, [1, 5, 1, nil, nil, 9, 9].map { BestPhoto(taken: $0) }).keys.sorted(), others.sorted())
    }

    /// The whole command on JPEGs made here, bursts of three frames of which the sharpest has four stars in the file.
    func testABackupInTheFolderChangesNoCount() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-bestbench-\(UUID().uuidString)", isDirectory: true)
        let shoot = root.appendingPathComponent("Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: shoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for burst in 0..<2 {
            for frame in 0..<3 {
                try writeJPEG(contrast: [4, 12, 8][frame], stars: frame == 1 ? 4 : 0, time: String(format: "2024:05:0%d 10:00:0%d", burst + 1, frame),
                              to: shoot.appendingPathComponent("IMG_\(burst)\(frame).jpg"))
            }
        }
        func run() throws -> String {
            var lines: [String] = []
            try bestBench([root.path]) { lines.append($0) }
            return lines.joined(separator: "\n")
        }
        let once = try run()
        assert(once, says: "The question: does Peekaboo find the best frame", "The best frame: of the frames of a burst",
               "photos: 6, 0 of them without", "marks: 0 picks, 2 with stars, 0 rejects", ": 2 with 6 photos, the longest 3",
               "★4 or more 2 2 100 % 100 % 0 % 0 % 33 % 11 % no: 2 of 50 groups needed", never: "copies:")
        try FileManager.default.copyItem(at: shoot, to: root.appendingPathComponent("Backup", isDirectory: true))
        let twice = try run()
        assert(twice, says: "photos: 12, 0 of them without", "copies: 6 of them are in another folder too")
        func counts(_ text: String) -> [Substring] {
            text.split(separator: "\n").filter { line in ["marks:", "bursts,", "groups of", "  ★"].contains(where: line.hasPrefix) }
        }
        XCTAssertEqual(counts(once).count, 3 + 4)
        XCTAssertEqual(counts(twice), counts(once))
        for name in ["Shoot", "Backup", "IMG_", root.lastPathComponent] { XCTAssertFalse(twice.contains(name)) }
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
