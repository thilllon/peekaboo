import XCTest
@testable import PeekabooCore

/// `[general] sort` and `wrap` (#118): a folder's images by name, modification date or size, either way, with RAW+JPEG
/// pairs found as in Finder order; and a set whose ends join, which the navigation model and the planner go round.
final class FileOrderTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let ms: UInt64 = 1_000_000

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-order-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        FolderScanner.order = .name
        try? fm.removeItem(at: root)
    }

    private func file(_ name: String, size: Int64, modified: Double) -> ImageFile {
        ImageFile(url: root.appendingPathComponent(name), name: name, byteSize: size, modified: modified, fileID: 0)
    }

    /// `name`, bytes, modification time (seconds after a fixed date).
    private func write(_ entries: [(String, Int, Double)]) throws {
        for (name, bytes, age) in entries {
            let url = root.appendingPathComponent(name)
            try Data(repeating: 7, count: bytes).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + age)], ofItemAtPath: url.path)
        }
    }

    private func names(_ files: [ImageFile]) -> [String] { files.map(\.name) }

    /// Each order of a folder's listing: equal dates and sizes keep Finder order, a descending order is the ascending
    /// one reversed, and a RAW+JPEG pair is one entry (found in Finder order) at the place of its JPEG.
    func testEachOrderOfAFolder() throws {
        try write([("IMG_10.jpg", 300, 30), ("IMG_2.jpg", 100, 10), ("IMG_9.jpg", 200, 10), ("a.png", 50, 40),
                   ("IMG_5.JPG", 400, 20), ("IMG_5.CR3", 900, 50)])
        func scan(_ order: FileOrder) throws -> [String] { names(try FolderScanner.scan(root, order: order)) }
        XCTAssertEqual(try scan(.name), ["a.png", "IMG_2.jpg", "IMG_5.JPG", "IMG_9.jpg", "IMG_10.jpg"])
        XCTAssertEqual(try scan(.nameDescending), ["IMG_10.jpg", "IMG_9.jpg", "IMG_5.JPG", "IMG_2.jpg", "a.png"])
        XCTAssertEqual(try scan(.modified), ["IMG_2.jpg", "IMG_9.jpg", "IMG_5.JPG", "IMG_10.jpg", "a.png"],
                       "oldest first, ties in Finder order; the pair by its JPEG's date")
        XCTAssertEqual(try scan(.modifiedDescending), ["a.png", "IMG_10.jpg", "IMG_5.JPG", "IMG_9.jpg", "IMG_2.jpg"])
        XCTAssertEqual(try scan(.size), ["a.png", "IMG_2.jpg", "IMG_9.jpg", "IMG_10.jpg", "IMG_5.JPG"])
        XCTAssertEqual(try scan(.sizeDescending), ["IMG_5.JPG", "IMG_10.jpg", "IMG_9.jpg", "IMG_2.jpg", "a.png"])
        XCTAssertEqual(try FolderScanner.scan(root, order: .size).last?.companions, ["IMG_5.CR3"])
        // The listing reads the order set for every listing (`[general] sort`).
        FolderScanner.order = .sizeDescending
        XCTAssertEqual(names(try FolderScanner.scan(root)), try scan(.sizeDescending))
    }

    /// `precedes` agrees with the sort, so a file put back by a binary search (`BrowseSet.insertionIndex`, an unlisted
    /// file) lands where the next listing has it.
    func testPrecedesAgreesWithTheSort() {
        let files = [file("b10.jpg", size: 5, modified: 3), file("b2.jpg", size: 5, modified: 1), file("A.jpg", size: 9, modified: 1),
                     file("c.jpg", size: 1, modified: 7), file("b1.jpg", size: 2, modified: 3)]
        for order in FileOrder.allCases {
            let sorted = order.sort(files)
            for (a, b) in zip(sorted, sorted.dropFirst()) {
                XCTAssertTrue(order.precedes(a, b), "\(order): \(a.name) before \(b.name)")
                XCTAssertFalse(order.precedes(b, a), "\(order): \(b.name) not before \(a.name)")
            }
            for i in sorted.indices {
                var rest = sorted
                let taken = rest.remove(at: i)
                XCTAssertEqual(rest.firstIndex { order.precedes(taken, $0) } ?? rest.count, i, "\(order): \(taken.name)")
            }
        }
    }

    /// A hidden file opened on its own is browsed at its place in the order.
    func testAnUnlistedFileIsBrowsedAtItsPlaceInTheOrder() throws {
        try write([("a.jpg", 300, 10), ("b.jpg", 100, 20), (".hidden.jpg", 200, 30)])
        let listing = try FolderScanner.scan(root, order: .size)
        let opened = FolderScanner.opened(root.appendingPathComponent(".hidden.jpg"), in: listing, order: .size)
        XCTAssertTrue(opened.unlisted)
        XCTAssertEqual(names(opened.files), ["b.jpg", ".hidden.jpg", "a.jpg"])
        XCTAssertEqual(opened.index, 1)
    }

    func testTheSettingsParse() throws {
        let config = try AppConfig(toml: "[general]\nsort = \"modified-desc\"\nwrap = true\n")
        XCTAssertEqual(config.sort, .modifiedDescending)
        XCTAssertTrue(config.wrap)
        XCTAssertEqual(try AppConfig(toml: "[general]\nsort = \"captured-desc\"\n").sort, .capturedDescending)
        XCTAssertEqual(AppConfig.default.sort, .name)
        XCTAssertFalse(AppConfig.default.wrap)
        XCTAssertThrowsError(try AppConfig(toml: "[general]\nsort = \"date\"\n")) { error in
            XCTAssertTrue("\(error)".contains("general.sort must be one of \"name\", \"name-desc\", \"modified\""), "\(error)")
        }
    }

    // MARK: Capture time (#119)

    /// Capture times of `files` as the metadata sweep would index them: `(file, local seconds, offset minutes, camera)`.
    private func captures(_ entries: [(ImageFile, Double?, Int?, String?)], offsets: [String: Double] = [:],
                          utcOffsets: [String: Double]? = nil) -> CaptureTimes {
        var index: [URL: CaptureIndex.Entry] = [:]
        for (file, local, offset, camera) in entries {
            let time = local.map { CaptureTime(local: $0, offsetMinutes: offset) }
            index[file.url] = CaptureIndex.Entry(stamp: FileStamp(file)!, metadata: CaptureMetadata(time: time, camera: camera))
        }
        return CaptureTimes(index: CaptureIndex(entries: index, isComplete: true), offsets: offsets, utcOffsets: utcOffsets)
    }

    /// Two cameras' photos in one capture order: the photos with a capture time by it (ties in Finder order), those
    /// without one (or not read) after them in name order, either way; a camera's clock offset moves its photos; without
    /// capture times, name order.
    func testTheCaptureTimeOrder() {
        let a1 = file("A_001.jpg", size: 1, modified: 1), a2 = file("A_002.jpg", size: 1, modified: 1),
            a3 = file("A_003.jpg", size: 1, modified: 1), b1 = file("B_001.jpg", size: 1, modified: 1),
            b2 = file("B_002.jpg", size: 1, modified: 1), shot = file("Screenshot.png", size: 1, modified: 1),
            unread = file("C_unread.jpg", size: 1, modified: 1), tie = file("B_000.jpg", size: 1, modified: 1)
        let listing = [a1, a2, a3, tie, b1, b2, unread, shot]  // Finder order
        // A's clock is 60 s behind B's: B_001 was taken between A_001 and A_002 by the true time.
        let times = captures([(a1, 100, nil, "Canon"), (a2, 200, nil, "Canon"), (a3, 300, nil, "Canon"),
                              (b1, 210, nil, "Sony #1"), (b2, 330, nil, "Sony #1"), (tie, 100, nil, "Sony #1"),
                              (shot, nil, nil, nil)])
        XCTAssertEqual(names(FileOrder.captured.arrange(listing, captures: times)),
                       ["A_001.jpg", "B_000.jpg", "A_002.jpg", "B_001.jpg", "A_003.jpg", "B_002.jpg", "C_unread.jpg",
                        "Screenshot.png"], "by the cameras' clocks, a tie in Finder order, the rest by name")
        XCTAssertEqual(names(FileOrder.capturedDescending.arrange(listing, captures: times)),
                       ["B_002.jpg", "A_003.jpg", "B_001.jpg", "A_002.jpg", "B_000.jpg", "A_001.jpg", "C_unread.jpg",
                        "Screenshot.png"], "newest first; the photos without a time still last, by name")
        let synced = captures([(a1, 100, nil, "Canon"), (a2, 200, nil, "Canon"), (a3, 300, nil, "Canon"),
                               (b1, 210, nil, "Sony #1"), (b2, 330, nil, "Sony #1"), (tie, 100, nil, "Sony #1"),
                               (shot, nil, nil, nil)], offsets: ["Canon": 60])
        XCTAssertEqual(names(FileOrder.captured.arrange(listing, captures: synced)),
                       ["B_000.jpg", "A_001.jpg", "B_001.jpg", "A_002.jpg", "B_002.jpg", "A_003.jpg", "C_unread.jpg",
                        "Screenshot.png"], "Canon's clock 60 s on")
        XCTAssertEqual(FileOrder.captured.arrange(listing, captures: nil), listing, "name order until the times are read")
        XCTAssertEqual(FileOrder.capturedDescending.arrange(listing, captures: nil), listing)
        XCTAssertEqual(FileOrder.captured.arrange(listing, captures: captures([])), listing)
        // A file written since it was read keeps its place until it is read again, and its time still says whether every
        // photo gives its offset from UTC.
        let rewritten = ImageFile(url: a2.url, name: a2.name, byteSize: 2, modified: 1, fileID: 0)
        XCTAssertEqual(names(FileOrder.captured.arrange([a1, rewritten, b1, shot], captures: times)),
                       ["A_001.jpg", "A_002.jpg", "B_001.jpg", "Screenshot.png"])
        let zoned = captures([(a1, 100, 60, "Canon")]).index.entries
        for (known, utc) in [(CaptureTime(local: 200), false), (CaptureTime(local: 200, offsetMinutes: 60), true)] {
            let index = CaptureIndex(entries: zoned, outdated: [a2.url: CaptureMetadata(time: known)], isComplete: false)
            XCTAssertEqual(CaptureTimes(index: index).usesUTC, utc)
        }
        // The listing arranges by the times the viewer set (`FolderScanner.captures`) when the order is by capture.
        FolderScanner.captures = synced
        defer { FolderScanner.captures = nil }
        XCTAssertEqual(FileOrder.captured.sort(listing.reversed()), FileOrder.captured.arrange(listing, captures: synced))
        XCTAssertEqual(FileOrder.name.arrange(listing), listing)
    }

    /// The UTC moment when every photo with a capture time gives its offset from UTC (cameras in other time zones), else
    /// every photo's clock time (a camera without an offset beside one with it, both on local time).
    func testTheCaptureTimeOrderTakesTheOffsetFromUTCWhenEveryPhotoHasOne() {
        let seoul = file("seoul.jpg", size: 1, modified: 1), paris = file("paris.jpg", size: 1, modified: 1),
            local = file("local.jpg", size: 1, modified: 1)
        // 12:00 in Seoul (03:00 UTC) and 05:00 in Paris (04:00 UTC).
        let zones = captures([(seoul, 12 * 3600, 540, "A"), (paris, 5 * 3600, 60, "B")])
        XCTAssertTrue(zones.usesUTC)
        XCTAssertEqual(names(FileOrder.captured.arrange([paris, seoul], captures: zones)), ["seoul.jpg", "paris.jpg"])
        // With a photo that gives no offset, every photo goes by its clock: 05:00, 11:00, 12:00.
        let mixed = captures([(seoul, 12 * 3600, 540, "A"), (paris, 5 * 3600, 60, "B"), (local, 11 * 3600, nil, "C")])
        XCTAssertFalse(mixed.usesUTC)
        XCTAssertEqual(names(FileOrder.captured.arrange([local, paris, seoul], captures: mixed)),
                       ["paris.jpg", "local.jpg", "seoul.jpg"])
        // B synced to A at one moment is -1 h in UTC but +7 h on the clocks: each index takes the offset of its basis, so
        // a photo without an offset read later keeps B lined up.
        let early = file("early.jpg", size: 1, modified: 1)
        let syncedZones = captures([(seoul, 12 * 3600, 540, "A"), (paris, 5 * 3600, 60, "B"), (early, 11 * 3600 + 1800, 540, "A")],
                                   offsets: ["B": 7 * 3600], utcOffsets: ["B": -3600])
        XCTAssertEqual(syncedZones.offsets, ["B": -3600])
        XCTAssertEqual(names(FileOrder.captured.arrange([early, paris, seoul], captures: syncedZones)),
                       ["early.jpg", "paris.jpg", "seoul.jpg"], "Paris's 05:00 is Seoul's 12:00 in UTC with B's offset")
        let syncedMixed = captures([(seoul, 12 * 3600, 540, "A"), (paris, 5 * 3600, 60, "B"), (early, 11 * 3600 + 1800, 540, "A"),
                                    (local, 11 * 3600, nil, "C")], offsets: ["B": 7 * 3600], utcOffsets: ["B": -3600])
        XCTAssertEqual(syncedMixed.offsets, ["B": 7 * 3600])
        XCTAssertEqual(names(FileOrder.captured.arrange([local, early, paris, seoul], captures: syncedMixed)),
                       ["local.jpg", "early.jpg", "paris.jpg", "seoul.jpg"], "and the same moment on the clocks")
        XCTAssertEqual(captures([(paris, 5 * 3600, 60, "B")], offsets: ["B": 5]).offsets, ["B": 5], "one set for both")
    }

    /// `precedes` agrees with the capture-time order too (a file put back among a listing in it).
    func testPrecedesAgreesWithTheCaptureTimeOrder() {
        let files = [file("b10.jpg", size: 5, modified: 3), file("b2.jpg", size: 5, modified: 1), file("A.jpg", size: 9, modified: 1),
                     file("c.jpg", size: 1, modified: 7), file("b1.jpg", size: 2, modified: 3), file("d.jpg", size: 2, modified: 3)]
        let times = captures([(files[0], 50, nil, "X"), (files[1], 50, nil, "Y"), (files[2], 10, nil, "X"),
                              (files[3], nil, nil, "X")], offsets: ["Y": 5])
        FolderScanner.captures = times
        defer { FolderScanner.captures = nil }
        for order in [FileOrder.captured, .capturedDescending] {
            let sorted = order.sort(files)
            XCTAssertEqual(Set(sorted.suffix(3).map(\.name)), ["b1.jpg", "c.jpg", "d.jpg"], "\(order): the photos without a time last")
            for (a, b) in zip(sorted, sorted.dropFirst()) {
                XCTAssertTrue(order.precedes(a, b), "\(order): \(a.name) before \(b.name)")
                XCTAssertFalse(order.precedes(b, a), "\(order): \(b.name) not before \(a.name)")
            }
            for i in sorted.indices {
                var rest = sorted
                let taken = rest.remove(at: i)
                XCTAssertEqual(rest.firstIndex { order.precedes(taken, $0) } ?? rest.count, i, "\(order): \(taken.name)")
            }
        }
    }

    // MARK: Wrap

    /// Around a ring of 10: the step from the last file to the first is a step forwards (direction and rhythm kept),
    /// distances and ETAs go the shorter way round, the A/B partner across the end is a file of the set.
    func testTheNavigationModelGoesRoundARing() {
        var nav = NavModel()
        nav.wrap(around: 10)
        var now: UInt64 = 10_000 * ms
        nav.navigate(to: 6, now: now, count: 10, isRepeat: false)
        for j in [7, 8, 9, 0, 1] {
            now += 300 * ms
            nav.navigate(to: j, now: now, count: 10, isRepeat: false, acrossEnd: j == 0)
            XCTAssertEqual(nav.direction, 1, "\(j)")
        }
        XCTAssertEqual(nav.history.count, 5, "every step a step, across the end too")
        XCTAssertEqual(nav.emaIntervalMs, 300, accuracy: 30)
        XCTAssertEqual(nav.offset(9), -2)
        XCTAssertEqual(nav.offset(3), 2)
        XCTAssertEqual(nav.index(at: -2, count: 10), 9)
        XCTAssertEqual(nav.index(at: 10, count: 10), nil, "no file is its own neighbour")
        let tuning = PrefetchTuning()
        XCTAssertEqual(nav.eta(3, now: now, tuning: tuning), 2 * nav.eta(2, now: now, tuning: tuning), accuracy: 1)
        XCTAssertLessThan(nav.eta(9, now: now, tuning: tuning), nav.eta(6, now: now, tuning: tuning),
                          "9 is two behind, across the end: nearer than 5 ahead")
        // A/B across the end: 0, 9, 0, 9.
        for j in [0, 9, 0, 9] {
            now += 300 * ms
            nav.navigate(to: j, now: now, count: 10, isRepeat: false, acrossEnd: true)
        }
        XCTAssertTrue(nav.isAB)
        XCTAssertEqual(nav.abPartner, 0)
        // End from the first file and Home from the last are jumps that way, not steps across the end, and so is a
        // click on the file across it.
        nav.navigate(to: 0, now: now + 300 * ms, count: 10, isRepeat: false, acrossEnd: true)
        nav.navigate(to: 9, now: now + 600 * ms, count: 10, isRepeat: false, heading: 1)
        XCTAssertTrue(nav.history.isEmpty, "End from the first file is a jump")
        XCTAssertEqual(nav.direction, 1)
        nav.navigate(to: 0, now: now + 900 * ms, count: 10, isRepeat: false)
        XCTAssertTrue(nav.history.isEmpty, "a click on the file across the end is a jump")
        // A ring of two: next from the second file to the first is a step forwards.
        var two = NavModel()
        two.wrap(around: 2)
        two.navigate(to: 0, now: now, count: 2, isRepeat: false)
        two.navigate(to: 1, now: now + 300 * ms, count: 2, isRepeat: false)
        two.navigate(to: 0, now: now + 600 * ms, count: 2, isRepeat: false, acrossEnd: true)
        XCTAssertEqual(two.direction, 1)
        XCTAssertEqual(two.history, [1, 1])
        XCTAssertEqual(two.offset(1), 1, "the other file is ahead")

        var ends = NavModel()
        ends.navigate(to: 9, now: now, count: 10, isRepeat: false)
        XCTAssertEqual(ends.index(at: 1, count: 10), nil, "a set with ends")
        ends.navigate(to: 0, now: now + 300 * ms, count: 10, isRepeat: false)
        XCTAssertTrue(ends.history.isEmpty, "without wrap, last to first is a jump")
    }

    /// On the last file of a set that wraps, the first files are prefetched as the next ones (screen tiers ahead,
    /// previews and the sweep too), each file once; without wrap nothing is planned past the end.
    func testThePlannerPrefetchesAcrossTheEnds() {
        func plan(count: Int, wraps: Bool, sweep: Bool = false) -> Plan {
            var nav = NavModel()
            if wraps { nav.wrap(around: count) }
            var now: UInt64 = 10_000 * ms
            for j in (count - 5)..<count {
                nav.navigate(to: j, now: now, count: count, isRepeat: false)
                now += 1000 * ms
            }
            let c = PlanContext(count: count, listingReady: true,
                                cached: { _, _ in false }, busy: { _, _ in false },
                                estimate: { _, t in t == .preview ? 4 : 30 }, cheapPreview: { _ in true }, fullRequested: false,
                                runningWorkMs: 0, decodeBacklog: false, sweepSlots: sweep ? 100 : 0, sweepPaused: false,
                                decodeLanes: 6, reservedLanes: 1)
            return planPrefetch(nav, now: now - 900 * ms, tuning: PrefetchTuning(), context: c)
        }
        func indices(_ plan: Plan, _ tier: Tier, _ kind: JobKind = .prefetch) -> [Int] {
            plan.jobs.filter { $0.tier == tier && $0.kind == kind }.map(\.index)
        }
        let wrapping = plan(count: 100, wraps: true)
        XCTAssertEqual(Set(indices(wrapping, .screen)), [0, 1, 98])
        XCTAssertTrue(indices(wrapping, .preview).contains(0))
        XCTAssertTrue(wrapping.screenWindow.contains(0))
        let ends = plan(count: 100, wraps: false)
        XCTAssertEqual(Set(indices(ends, .screen)), [98])
        XCTAssertFalse(ends.jobs.contains { $0.index < 90 })
        // A small ring: each file once, whatever the window's reach.
        for count in 2...6 {
            let small = plan(count: count, wraps: true, sweep: true)
            for tier in Tier.allCases {
                let all = small.jobs.filter { $0.tier == tier }.map(\.index)
                XCTAssertEqual(all.count, Set(all).count, "\(count) files, \(tier): \(all)")
                XCTAssertTrue(all.allSatisfy { $0 >= 0 && $0 < count })
            }
            XCTAssertTrue(small.jobs.contains { $0.index == 0 && $0.kind != .visible }, "\(count) files")
        }
        // Skimming at 30 Hz with wrap on a folder of 40: the window ahead keeps the reach it has without wrap (the first
        // photos across the end counted as ahead, not behind), and behind keeps its own.
        func skim(count: Int, at last: Int, wraps: Bool) -> Plan {
            var nav = NavModel()
            if wraps { nav.wrap(around: count) }
            var now: UInt64 = 10_000 * ms
            for j in (last - 9)...last {
                nav.navigate(to: j, now: now, count: count, isRepeat: false)
                now += 33 * ms
            }
            let c = PlanContext(count: count, listingReady: true,
                                cached: { _, _ in false }, busy: { _, _ in false },
                                estimate: { _, t in t == .preview ? 4 : 30 }, cheapPreview: { _ in true }, fullRequested: false,
                                runningWorkMs: 0, decodeBacklog: false, sweepSlots: 0, sweepPaused: false,
                                decodeLanes: 6, reservedLanes: 1)
            return planPrefetch(nav, now: now - 33 * ms + 1 * ms, tuning: PrefetchTuning(), context: c)
        }
        // The same photos, by their offset from the cursor: 20 of 80 without wrap, 20 of 40 with it.
        let unwrapped = skim(count: 80, at: 20, wraps: false)
        let round = skim(count: 40, at: 20, wraps: true)
        XCTAssertGreaterThan(unwrapped.previewWindow.filter { $0 > 20 }.count, 20, "the window ahead at 30 Hz")
        XCTAssertEqual(Set(round.previewWindow), Set(unwrapped.previewWindow.map { $0 % 40 }),
                       "with wrap the window ahead keeps its reach across the end")
        XCTAssertEqual(Set(round.screenWindow), Set(unwrapped.screenWindow.map { $0 % 40 }))
        XCTAssertEqual(Set(round.jobs.map(\.index)), Set(unwrapped.jobs.map { $0.index % 40 }))
        let windows = round.previewWindow + round.screenWindow
        XCTAssertEqual(windows.count, Set(windows).count)

        // The sweep goes round too.
        let swept = indices(plan(count: 40, wraps: true, sweep: true), .preview, .sweep)
        XCTAssertTrue(swept.contains { $0 < 20 }, "\(swept)")
        XCTAssertEqual(swept.count, Set(swept).count)
    }
}
