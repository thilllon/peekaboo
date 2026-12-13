import XCTest
@testable import PeekabooCore

/// Bursts by gaps in capture time (#106): runs of neighbours in the browsing set one camera took at most `gap` apart.
final class BurstsTests: XCTestCase {
    private func file(_ i: Int) -> ImageFile {
        ImageFile(url: URL(fileURLWithPath: "/photos/IMG_\(1000 + i).CR3"), name: "IMG_\(1000 + i).CR3", byteSize: 100 + Int64(i),
                  modified: 1_700_000_000, fileID: UInt64(i))
    }

    /// An index that knows `times[i]` (nil: no capture time) of photo `i`, every one by `camera` unless `cameras` says
    /// otherwise; `unknown` photos are not in it (not read yet).
    private func index(_ files: [ImageFile], _ times: [Double?], cameras: [String?]? = nil, offsets: [Int?]? = nil,
                       unknown: Set<Int> = []) -> CaptureIndex {
        var entries: [URL: CaptureIndex.Entry] = [:]
        for (i, file) in files.enumerated() where !unknown.contains(i) {
            let time = times[i].map { CaptureTime(local: $0, offsetMinutes: offsets?[i] ?? nil) }
            entries[file.url] = CaptureIndex.Entry(stamp: FileStamp(file)!,
                                                   metadata: CaptureMetadata(time: time, camera: cameras?[i] ?? "Canon EOS R5"))
        }
        return CaptureIndex(entries: entries, isComplete: unknown.isEmpty)
    }

    /// A gap longer than `gap` ends a burst; one of exactly `gap` does not.
    func testAGapLongerThanTheSettingEndsABurst() {
        let files = (0..<9).map(file)
        let times: [Double] = [0, 0.1, 0.2, 0.3, 5, 5.1, 30, 32, 34.5]
        let bursts = Bursts(files, index: index(files, times), gap: 2)
        XCTAssertEqual(bursts.starts, [0, 4, 6, 8])
        XCTAssertEqual(bursts.count, 4)
        XCTAssertEqual(bursts.range(containing: 2), 0..<4)
        XCTAssertEqual(bursts.range(containing: 4), 4..<6)
        XCTAssertEqual(bursts.range(containing: 7), 6..<8, "2 s apart: one burst")
        XCTAssertEqual(bursts.range(containing: 8), 8..<9)
        XCTAssertEqual(bursts.burst(containing: 5), 1)
        XCTAssertTrue((0..<9).allSatisfy(bursts.isKnown))
        // A wider gap joins them all, none splits them all.
        XCTAssertEqual(Bursts(files, index: index(files, times), gap: 60).starts, [0])
        XCTAssertEqual(Bursts(files, index: index(files, times), gap: 0).starts, Array(0..<9))
    }

    /// The next and previous burst from anywhere in one: its first photo; nil past the ends.
    func testTheNextAndPreviousBurst() {
        let bursts = Bursts(starts: [0, 4, 6, 8], fileCount: 9)
        XCTAssertEqual(bursts.start(after: 0), 4)
        XCTAssertEqual(bursts.start(after: 3), 4)
        XCTAssertEqual(bursts.start(after: 5), 6)
        XCTAssertEqual(bursts.start(after: 7), 8)
        XCTAssertNil(bursts.start(after: 8))
        XCTAssertNil(bursts.start(before: 2))
        XCTAssertEqual(bursts.start(before: 5), 0, "from the middle of a burst, the one before it")
        XCTAssertEqual(bursts.start(before: 6), 4)
        XCTAssertEqual(bursts.start(before: 8), 6)
        let empty = Bursts([], index: CaptureIndex(), gap: 2)
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(empty.fileCount, 0)
    }

    /// A photo without a capture time, or whose time is not read yet, is a burst of its own; so is a photo of another
    /// camera taken in the same second.
    func testUnknownTimesAndOtherCamerasSplit() {
        let files = (0..<8).map(file)
        let times: [Double?] = [0, 0.5, nil, 1, 1.5, 2, 2.5, 3]
        let cameras: [String?] = ["A", "A", "A", "A", "A", "B", "B", "B"]
        let bursts = Bursts(files, index: index(files, times, cameras: cameras, unknown: [4]), gap: 2)
        XCTAssertEqual(bursts.starts, [0, 2, 3, 4, 5])
        XCTAssertFalse(bursts.isKnown(4), "not read yet")
        XCTAssertTrue(bursts.isKnown(2), "read: it has no capture time")
        XCTAssertFalse(bursts.isKnown(9), "out of the set")
        // Once read, it joins its neighbours.
        XCTAssertEqual(Bursts(files, index: index(files, times, cameras: cameras), gap: 2).starts, [0, 2, 3, 5])
    }

    /// With both offsets, the UTC moments count: an hour apart on the camera's clock but a second apart in UTC (the
    /// offset changed with it) is one burst, a second apart on the clock but hours in UTC is not. Without both offsets,
    /// the camera's clock decides.
    func testOffsetsCompareTheMoment() {
        let files = (0..<4).map(file)
        let times: [Double?] = [3600, 1, 2, 3]
        let bursts = Bursts(files, index: index(files, times, offsets: [60, 0, nil, -600]), gap: 2)
        XCTAssertEqual(bursts.starts, [0], "0 and 1 s UTC; then 1 and 2 s, 2 and 3 s on the clock")
        let apart = Bursts(files, index: index(files, [0, 1, 2, 3], offsets: [0, -600, -600, 0]), gap: 2)
        XCTAssertEqual(apart.starts, [0, 1, 3], "10 hours apart in UTC")
        XCTAssertTrue(Bursts.joins(CaptureMetadata(time: CaptureTime(local: 10)), CaptureMetadata(time: CaptureTime(local: 9)),
                                   gap: 2), "a set out of capture order still joins")
    }

    /// A file written since its time was read is not known as listed: alone until read again.
    func testAChangedFileIsNotKnown() {
        var files = (0..<3).map(file)
        let known = index(files, [0, 0.5, 1])
        files[1] = ImageFile(url: files[1].url, name: files[1].name, byteSize: 999, modified: 1_700_000_100, fileID: 1)
        let bursts = Bursts(files, index: known, gap: 2)
        XCTAssertEqual(bursts.starts, [0, 1, 2])
        XCTAssertFalse(bursts.isKnown(1))
        XCTAssertFalse(bursts.isSame(as: Bursts(files, index: index(files, [0, 0.5, 1]), gap: 2)))
        XCTAssertTrue(bursts.isSame(as: Bursts(files, index: known, gap: 2)))
    }

    /// 5,000 photos in bursts of ten take a few milliseconds off the main thread (the bound is loose: a loaded Mac).
    func testFiveThousandPhotosAreQuick() {
        let files = (0..<5000).map(file)
        let times: [Double?] = (0..<5000).map { (i: Int) -> Double? in Double(i / 10) * 60 + Double(i % 10) * 0.1 }
        let known = index(files, times)
        let started = Trace.now()
        let bursts = Bursts(files, index: known, gap: 2)
        let ms = Trace.ms(since: started)
        XCTAssertEqual(bursts.count, 500)
        XCTAssertEqual(bursts.range(containing: 4321), 4320..<4330)
        XCTAssertLessThan(ms, 250)
    }
}
