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
        XCTAssertEqual(bursts.state(of: 4), .unread)
        XCTAssertTrue(bursts.isKnown(2), "read: it has no capture time")
        XCTAssertEqual(bursts.state(of: 2), .timeless)
        XCTAssertEqual(bursts.state(of: 3), .timed)
        XCTAssertFalse(bursts.isKnown(9), "out of the set")
        // Once read, it joins its neighbours.
        XCTAssertEqual(Bursts(files, index: index(files, times, cameras: cameras), gap: 2).starts, [0, 2, 3, 5])
    }

    /// Two cameras in one timeline (folders merged by capture time, #205): each burst is one camera's, whatever the other
    /// took meanwhile, in the order of their first photos. A photo without a time, or not read yet, is in no burst and
    /// ends none; the burst view's steps count the burst's own photos.
    func testInterleavedCamerasKeepTheirBursts() {
        let files = (0..<11).map(file)
        let times: [Double?] = [0, 0.2, 0.4, 0.6, 1, 1.2, 20, 20.5, 21, nil, 21.5]
        let cameras: [String?] = ["A", "B", "A", "B", "A", "B", "B", "A", "B", "A", "A"]
        let index = index(files, times, cameras: cameras, unknown: [10])
        XCTAssertEqual(Bursts(files, index: index, gap: 2).count, 11, "runs of neighbours: every photo on its own")
        let bursts = Bursts(files, index: index, gap: 2, interleaved: true)
        XCTAssertTrue(bursts.isInterleaved)
        // A: 0 2 4 | B: 1 3 5 | B: 6 8 | A: 7 | 9 no time | 10 not read
        XCTAssertEqual(bursts.count, 6)
        XCTAssertEqual((0..<11).map { bursts.burst(containing: $0) }, [0, 1, 0, 1, 0, 1, 2, 3, 2, 4, 5])
        XCTAssertEqual((0..<9).map { "\(bursts.number(of: $0))" },
                       ["(number: 1, count: 3)", "(number: 1, count: 3)", "(number: 2, count: 3)", "(number: 2, count: 3)",
                        "(number: 3, count: 3)", "(number: 3, count: 3)", "(number: 1, count: 2)", "(number: 1, count: 1)",
                        "(number: 2, count: 2)"])
        XCTAssertEqual((0..<11).map { bursts.start(after: $0) }, [1, 6, 1, 6, 1, 6, 7, 9, 7, 10, nil])
        XCTAssertEqual((0..<11).map { bursts.start(before: $0) }, [nil, 0, nil, 0, nil, 0, 1, 6, 1, 7, 9])
        // Among some of the photos: the first of these in the next burst that has one, burst after burst.
        for (bursts, some) in [(bursts, [1, 2, 4, 5, 8, 10]), (Bursts(starts: [0, 3, 5, 6, 9], fileCount: 11), [1, 2, 4, 7, 8, 10])] {
            var selection = PhotoSelection(size: 11)
            for photo in some { selection.toggle(photo) }
            let subset = PhotoSubset(selection)
            // The first of them in each burst that has one, by its number.
            let firsts = (0..<bursts.count).compactMap { b in
                bursts.range(of: b).map(bursts.photo).first(where: some.contains).map { (burst: b, photo: $0) }
            }
            for i in some {
                let b = bursts.burst(containing: i)
                XCTAssertEqual(bursts.start(after: i, among: subset), firsts.first { $0.burst > b }?.photo, "after \(i)")
                XCTAssertEqual(bursts.start(before: i, among: subset), firsts.last { $0.burst < b }?.photo, "before \(i)")
            }
        }
        XCTAssertEqual([1, -1, 2, -2].map { bursts.neighbour($0, of: 0) }, [2, nil, 4, nil])
        XCTAssertEqual([1, -1, 2, -2].map { bursts.neighbour($0, of: 2) }, [4, 0, nil, nil])
        XCTAssertEqual([1, -1, 2, -2].map { bursts.neighbour($0, of: 5) }, [6, 3, nil, 1], "past the end, the next burst")
        XCTAssertEqual([1, -1, 2, -2].map { bursts.neighbour($0, of: 7) }, [9, 6, nil, nil], "a burst of one")
        XCTAssertEqual([1, -1, 2, -2].map { bursts.neighbour($0, of: 10) }, [nil, 9, nil, 7],
                       "in no burst: what is next to it burst after burst")
        XCTAssertEqual(bursts.step(from: 0, to: 1, toEnd: false), .go(2))
        XCTAssertEqual(bursts.step(from: 4, to: 3, toEnd: false), .go(2))
        XCTAssertEqual(bursts.step(from: 4, to: 5, toEnd: false), .stay(backward: false, soFar: false))
        XCTAssertEqual(bursts.step(from: 1, to: 0, toEnd: false), .stay(backward: true, soFar: false))
        XCTAssertEqual(bursts.step(from: 0, to: -1, toEnd: false), .stay(backward: true, soFar: false))
        XCTAssertEqual(bursts.step(from: 3, to: 10, toEnd: true), .go(5), "End")
        XCTAssertEqual(bursts.step(from: 3, to: 0, toEnd: true), .go(1), "Home")
        XCTAssertEqual(bursts.step(from: 0, to: 10, toEnd: true), .go(4), "a jump")
        XCTAssertEqual(bursts.step(from: 5, to: 10, toEnd: true), .stay(backward: false, soFar: false))
        XCTAssertEqual(bursts.step(from: 10, to: 9, toEnd: false), .go(9), "in no burst: it goes")
        XCTAssertEqual(bursts.step(from: 9, to: 8, toEnd: false), .go(7), "to the photo before it burst after burst")
        XCTAssertEqual(bursts.step(from: 10, to: 11, toEnd: false), .go(11), "past the end")
        XCTAssertEqual(bursts.step(from: 9, to: 0, toEnd: true), .go(0), "Home from no burst")
        // A | B | not read yet: 0 4 | 1 3 | 2
        let partly = Bursts(Array(files.prefix(5)), index: self.index(files, [0, 0.4, 1, 1.4, 2] + Array(repeating: nil, count: 6),
                                                                      cameras: cameras, unknown: [2]), gap: 2, interleaved: true)
        XCTAssertEqual(partly.step(from: 3, to: 4, toEnd: false), .go(2), "it may join the burst")
        XCTAssertEqual(partly.step(from: 2, to: 1, toEnd: false), .go(3), "back to the photo it was gone to from")
        XCTAssertFalse(bursts.isSame(as: Bursts(files, index: index, gap: 2)))
        XCTAssertTrue(bursts.isSame(as: Bursts(files, index: index, gap: 2, interleaved: true)))
        // A photo that leaves gives way to its burst's next (previous) one that stays, past its end to the next burst.
        func next(_ i: Int, backward: Bool = false, with gone: Set<Int> = []) -> Int? {
            bursts.next(from: i, backward: backward) { gone.contains($0) }
        }
        XCTAssertEqual((0..<11).map { next($0) }, [2, 3, 4, 5, 1, 6, 8, 9, 7, nil, nil])
        XCTAssertEqual((0..<11).map { next($0, backward: true) }, [2, 0, 0, 1, 2, 3, 1, 6, 6, nil, nil])
        XCTAssertEqual(next(0, with: [0, 2, 3]), 4)
        XCTAssertEqual(next(4, with: [1, 4]), 3, "past the end, the next burst's first that stays")
        XCTAssertEqual(next(5, backward: true, with: [0, 1, 3]), 2, "the burst before, past its first")
        XCTAssertEqual(next(6, backward: true, with: [1, 3, 5, 6]), 0, "a burst that leaves whole")
        XCTAssertEqual(next(7, with: [7, 9, 10]), 6, "none after it: the other way")
        XCTAssertNil(next(0, with: Set(0..<11)))
        // One camera: the same bursts either way.
        let one = self.index(files, [0, 0.1, 9, 9.1, 9.2, 30, 40, 41, 42, 90, 91])
        let runs = Bursts(files, index: one, gap: 2), same = Bursts(files, index: one, gap: 2, interleaved: true)
        XCTAssertEqual(runs.starts, same.starts)
        XCTAssertEqual((0..<11).map { runs.step(from: $0, to: $0 + 1, toEnd: false) },
                       (0..<11).map { same.step(from: $0, to: $0 + 1, toEnd: false) })
        XCTAssertEqual(Bursts([], index: one, gap: 2, interleaved: true).count, 0)
    }

    /// The burst view's steps: within the burst they go, past its ends they stay, and Home, End and the jumps go as far as
    /// its ends. A photo in no burst (not read yet, or without a capture time) keeps nothing, and a neighbour not read
    /// yet lets a step through, since it may join: only with Home, End or a jump does it stop, at the end known so far.
    func testTheBurstViewsSteps() {
        // Bursts 0..<3 and 3..<5; 5 has no time; 6 is not read; 7..<9 a burst.
        let bursts = Bursts(starts: [0, 3, 5, 6, 7], fileCount: 9, states: [5: .timeless, 6: .unread])
        XCTAssertEqual(bursts.step(from: 1, to: 2, toEnd: false), .go(2))
        XCTAssertEqual(bursts.step(from: 2, to: 3, toEnd: false), .stay(backward: false, soFar: false))
        XCTAssertEqual(bursts.step(from: 3, to: 2, toEnd: false), .stay(backward: true, soFar: false))
        XCTAssertEqual(bursts.step(from: 0, to: -1, toEnd: false), .stay(backward: true, soFar: false), "the set's start")
        XCTAssertEqual(bursts.step(from: 0, to: 8, toEnd: true), .go(2), "End: the burst's last")
        XCTAssertEqual(bursts.step(from: 2, to: 8, toEnd: true), .stay(backward: false, soFar: false))
        XCTAssertEqual(bursts.step(from: 4, to: 0, toEnd: true), .go(3), "Home: the burst's first")
        // The timeless photo is in no burst: steps from it go anywhere; into it from its neighbour's burst, they stay.
        XCTAssertEqual(bursts.step(from: 4, to: 5, toEnd: false), .stay(backward: false, soFar: false))
        XCTAssertEqual(bursts.step(from: 5, to: 6, toEnd: false), .go(6))
        XCTAssertEqual(bursts.step(from: 5, to: 4, toEnd: false), .go(4))
        XCTAssertEqual(bursts.step(from: 5, to: 0, toEnd: true), .go(0))
        // The unread photo: steps from it go, and so does a step to it from the burst after it (it may join that).
        XCTAssertEqual(bursts.step(from: 6, to: 7, toEnd: false), .go(7))
        XCTAssertEqual(bursts.step(from: 7, to: 6, toEnd: false), .go(6))
        XCTAssertEqual(bursts.step(from: 8, to: 0, toEnd: true), .go(7))
        XCTAssertEqual(bursts.step(from: 7, to: 0, toEnd: true), .stay(backward: true, soFar: true))
        XCTAssertEqual(bursts.step(from: 7, to: -3, toEnd: true), .stay(backward: true, soFar: true))
        // Nothing read at all (screenshots without EXIF, or the sweep not there yet): every step goes.
        let none = Bursts(Array((0..<4).map(file)), index: CaptureIndex(), gap: 2)
        XCTAssertEqual(none.starts, [0, 1, 2, 3])
        XCTAssertEqual(none.step(from: 1, to: 2, toEnd: false), .go(2))
        XCTAssertEqual(none.step(from: 1, to: 0, toEnd: false), .go(0))
        let timeless = Bursts(Array((0..<4).map(file)), index: index((0..<4).map(file), [nil, nil, nil, nil]), gap: 2)
        XCTAssertEqual(timeless.state(of: 1), .timeless)
        XCTAssertEqual(timeless.step(from: 1, to: 2, toEnd: false), .go(2))
        XCTAssertEqual(timeless.step(from: 3, to: 0, toEnd: true), .go(0))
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

    /// A file written since its time was read stays in its burst by that time until it is read again; what its version says
    /// is not known.
    func testAChangedFileKeepsItsBurst() {
        var files = (0..<3).map(file)
        let known = index(files, [0, 0.5, 1])
        files[1] = ImageFile(url: files[1].url, name: files[1].name, byteSize: 999, modified: 1_700_000_100, fileID: 1)
        XCTAssertNil(known.metadata(of: files[1]))
        XCTAssertEqual(known.lastMetadata(of: files[1])?.time?.local, 0.5)
        for interleaved in [false, true] {
            let bursts = Bursts(files, index: known, gap: 2, interleaved: interleaved)
            XCTAssertEqual(bursts.starts, [0])
            XCTAssertTrue(bursts.isKnown(1))
            XCTAssertTrue(bursts.isSame(as: Bursts(files, index: index(files, [0, 0.5, 1]), gap: 2, interleaved: interleaved)))
        }
        XCTAssertFalse(Bursts(files, index: known, gap: 2).isSame(as: Bursts(files, index: index(files, [0, 9, 1]), gap: 2)))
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
