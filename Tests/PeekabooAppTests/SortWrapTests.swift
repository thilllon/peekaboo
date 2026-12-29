import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[general] sort` and `wrap` on a headless viewer (#118): a folder browses in the order set, a change of it lists the
/// folder again off the main thread and keeps the photo on screen and its tiers, the picks-only view follows it, several
/// folders and a tree order each folder in place, an undo puts a file back in the order; with wrap, next on the last
/// photo goes to the first, which is prefetched like any neighbour, except in the burst view and while a tree lists.
final class SortWrapTests: ViewerTestCase {
    override func tearDown() {
        super.tearDown()
        FolderScanner.order = .name
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    /// `urls[i]` modified `ranks[i]` minutes after the others' first (rank 0 the oldest).
    private func age(_ urls: [URL], ranks: [Int]) throws {
        for (url, rank) in zip(urls, ranks) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(rank) * 60)],
                                                  ofItemAtPath: url.path)
        }
    }

    /// Pad `url` with `bytes` after the JPEG's end (decoders ignore it): a larger file.
    private func pad(_ url: URL, _ bytes: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(Data(count: bytes))
        try handle.close()
    }

    /// Flag `urls` Pick on disk, as `meta.flag:pick` does.
    private func pick(_ urls: [URL]) throws {
        let ops = FileOperations()
        for url in urls { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    /// Each file of the browsing set as `folder/name`.
    private func places(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.name)" }
    }

    /// The order of the config file; a change lists the folder again (off the main thread), the photo on screen stays
    /// on screen with its tiers, and its neighbours in the new order are the ones prefetched.
    func testTheFolderBrowsesInTheOrderSetAndFollowsAChange() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"modified\"\n")
        let urls = writeSequence(6, width: 600, height: 400)
        // Oldest first: img02, img04, img00, img05, img03, img01 (no order of names).
        try age(urls, ranks: [2, 5, 0, 4, 1, 3])
        openAndWait(viewer, [urls[2]])
        XCTAssertEqual(names(viewer), ["img02.jpg", "img04.jpg", "img00.jpg", "img05.jpg", "img03.jpg", "img01.jpg"])
        XCTAssertEqual(viewer.pipeline.index, 0)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg", "next is the next newer photo")
        let shown = try XCTUnwrap(viewer.pipeline.currentFile)
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: shown).contains(.screen) })

        let compared = viewer.rescanStats.compared
        var config = AppConfig.default
        config.sort = .nameDescending
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer).first == "img05.jpg" }, "\(names(viewer))")
        XCTAssertGreaterThan(viewer.rescanStats.compared, compared, "the folder was not listed again")
        XCTAssertEqual(names(viewer), ["img05.jpg", "img04.jpg", "img03.jpg", "img02.jpg", "img01.jpg", "img00.jpg"])
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "the photo on screen stays")
        XCTAssertEqual(viewer.pipeline.index, 1)
        config.sort = .name
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer).first == "img00.jpg" }, "\(names(viewer))")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img02.jpg", "img03.jpg", "img04.jpg", "img05.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "the photo on screen stays")
        XCTAssertEqual(viewer.displayedFile, shown)
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: shown).contains(.screen), "and keeps its tiers")
        let next = viewer.pipeline.files[5]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "the new next one is prefetched")
        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile, next)
    }

    /// Several folders keep their order and browse each folder's photos in the order set; so does a tree.
    func testSeveralFoldersAndATreeOrderEachFolderInPlace() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"modified-desc\"\n")
        let trip = writeSequence(3, in: root.appendingPathComponent("Trip"), prefix: "t", width: 240, height: 160)
        let home = writeSequence(3, in: root.appendingPathComponent("Home"), prefix: "h", width: 240, height: 160)
        try age(trip, ranks: [1, 0, 2])
        try age(home, ranks: [0, 2, 1])
        openAndWait(viewer, [root.appendingPathComponent("Trip"), root.appendingPathComponent("Home")], file: "t02.jpg")
        XCTAssertEqual(places(viewer), ["Trip/t02.jpg", "Trip/t00.jpg", "Trip/t01.jpg", "Home/h01.jpg", "Home/h02.jpg",
                                        "Home/h00.jpg"])
        viewer.perform(.nextFolder)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "h01.jpg", "a folder starts at its first photo in the order")

        // A tree: the folder's own photos first, then each subfolder's, each in the order set.
        let mine = writeSequence(3, in: folder, prefix: "r", width: 240, height: 160)
        let card = writeSequence(3, in: folder.appendingPathComponent("Card"), prefix: "c", width: 240, height: 160)
        try age(mine, ranks: [0, 2, 1])
        try age(card, ranks: [2, 1, 0])
        viewer.open([folder])
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests && !viewer.isListingTree && viewer.pipeline.files.count == 6 })
        XCTAssertEqual(places(viewer), ["images/r01.jpg", "images/r02.jpg", "images/r00.jpg", "Card/c00.jpg", "Card/c01.jpg",
                                        "Card/c02.jpg"])
    }

    /// An undo puts the file back at its place in the order set, not by name.
    func testAnUndoPutsTheFileBackInTheOrder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"size\"\n")
        let urls = writeSequence(5, width: 600, height: 400)
        // Smallest first: img04, img02, img00, img03, img01.
        for (i, extra) in [(4, 0), (2, 10_000), (0, 20_000), (3, 30_000), (1, 40_000)] { try pad(urls[i], extra) }
        openAndWait(viewer, [urls[0]])
        XCTAssertEqual(names(viewer), ["img04.jpg", "img02.jpg", "img00.jpg", "img03.jpg", "img01.jpg"])
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertEqual(names(viewer), ["img04.jpg", "img02.jpg", "img00.jpg", "img01.jpg"])
        viewer.perform(.jump(-3))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
        viewer.perform(.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[3].path), "the undo did not put img03 back")
        XCTAssertEqual(names(viewer), ["img04.jpg", "img02.jpg", "img00.jpg", "img03.jpg", "img01.jpg"])
    }

    /// The picks-only view keeps to the order: its picks in it, and again after a change.
    func testThePicksOnlyViewFollowsTheOrder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"size-desc\"\n")
        let urls = writeSequence(5, width: 600, height: 400)
        // Sizes: img03 > img01 > img04 > the others (padding after the JPEG's end, which decoders ignore).
        for (i, extra) in [(3, 60_000), (1, 40_000), (4, 20_000)] { try pad(urls[i], extra) }
        try pick([urls[1], urls[3], urls[4]])
        openAndWait(viewer, [urls[3]])
        XCTAssertEqual(Array(names(viewer).prefix(3)), ["img03.jpg", "img01.jpg", "img04.jpg"])
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false }, "the picks were not read")
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(10) { viewer.isPicksOnly })
        XCTAssertEqual(names(viewer), ["img03.jpg", "img01.jpg", "img04.jpg"])
        var config = AppConfig.default
        config.sort = .size
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer) == ["img04.jpg", "img01.jpg", "img03.jpg"] }, "\(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        XCTAssertTrue(viewer.isPicksOnly)
    }

    /// With wrap: on the last photo the first is prefetched like the next one, next shows it in the frame of the key
    /// press, a toast says so, and previous goes back across the end; a repeated key stops at the end. Without wrap,
    /// the last photo is the end.
    func testWrapGoesRoundAndPrefetchesAcrossTheEnd() throws {
        let viewer = try makeViewer(toml: "[general]\nwrap = true\n")
        let urls = writeSequence(10, width: 600, height: 400)
        openAndWait(viewer, [urls[9]])
        let first = viewer.pipeline.files[0]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: first).contains(.screen) },
                      "the first photo was not prefetched on the last")
        // A memory warning keeps the screen tiers of the photos near the one on screen: the first is one of them.
        viewer.pipeline.pressureHold = 0
        viewer.pipeline.handleMemoryPressure(critical: false)
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: first).contains(.screen), "the first photo's tier was evicted")
        XCTAssertFalse(viewer.pipeline.cachedTiers(for: viewer.pipeline.files[4]).contains(.screen))
        viewer.perform(.next, isRepeat: true)
        XCTAssertEqual(viewer.pipeline.index, 9, "a repeated key stops at the end")
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.index, 0)
        XCTAssertEqual(viewer.displayedFile, first, "shown in the frame of the key press")
        XCTAssertEqual(toastText(viewer), "Wrapped to the first image")
        XCTAssertEqual(viewer.pipeline.navigation.direction, 1, "a step forwards, not a jump")
        XCTAssertEqual(viewer.pipeline.navigation.history.count, 1)
        let last = viewer.pipeline.files[9]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: last).contains(.screen) })
        viewer.perform(.previous)
        XCTAssertEqual(viewer.displayedFile, last)
        XCTAssertEqual(toastText(viewer), "Wrapped to the last image")

        var config = AppConfig.default
        config.wrap = false
        viewer.apply(config)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.index, 9)
        XCTAssertEqual(toastText(viewer), "Last image")
    }

    /// In the picks-only view wrap goes round the picks, and says so.
    func testWrapInThePicksOnlyViewNamesThePicks() throws {
        let viewer = try makeViewer(toml: "[general]\nwrap = true\n")
        let urls = writeSequence(5, width: 600, height: 400)
        try pick([urls[1], urls[3]])
        openAndWait(viewer, [urls[3]])
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false }, "the picks were not read")
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(10) { viewer.isPicksOnly })
        XCTAssertEqual(names(viewer), ["img01.jpg", "img03.jpg"])
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertEqual(toastText(viewer), "Wrapped to the first pick")
        viewer.perform(.previous)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        XCTAssertEqual(toastText(viewer), "Wrapped to the last pick")
        XCTAssertEqual(viewer.pipeline.navigation.direction, -1, "a step backwards")
    }

    /// Wrap stops at the end of a burst in the burst view (which keeps within its burst).
    func testWrapStopsAtTheEndOfTheBurstView() throws {
        let viewer = try makeViewer(toml: "[general]\nwrap = true\n")
        // Two bursts: shot00–shot01, shot02–shot03.
        let urls = [0.0, 0.5, 10, 10.5].enumerated().map { i, second in
            writeBurstPhoto(folder.appendingPathComponent(String(format: "shot%02d.jpg", i)), second: second, gray: CGFloat(i) / 5)
        }
        openAndWait(viewer, [urls[3]])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == urls.count },
                      "the sweep did not read the folder")
        viewer.perform(.bursts)
        XCTAssertTrue(viewer.burstView)
        XCTAssertTrue(spin(5) { viewer.burstsForTests != nil })
        viewer.perform(.next)
        spin(0.2)
        XCTAssertEqual(viewer.pipeline.index, 3, "the burst view went round")
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Last in burst") == true, toastText(viewer) ?? "no toast")
        viewer.perform(.bursts)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.index, 0, "out of the burst view it goes round")
    }

    /// Wrap does not go round a tree still listing its subfolders: more photos come after the last one listed.
    func testWrapWaitsForATreeStillListing() throws {
        let viewer = try makeViewer(toml: "[general]\nwrap = true\n")
        writeSequence(2, in: folder, prefix: "r", width: 240, height: 160)
        for k in 0..<30 {
            let card = folder.appendingPathComponent(String(format: "Card %02d", k), isDirectory: true)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            for i in 0..<600 {
                FileManager.default.createFile(atPath: card.appendingPathComponent(String(format: "x%05d.jpg", i)).path,
                                               contents: nil)
            }
        }
        viewer.open([folder])
        var checked = false
        let done = spin(60) {
            if !checked, viewer.isListingTree, viewer.pipeline.currentFile != nil, viewer.pipeline.files.count > 1 {
                checked = true
                viewer.perform(.last)
                let last = viewer.pipeline.index
                viewer.perform(.next)
                XCTAssertEqual(viewer.pipeline.index, last, "went round a tree still listing")
                XCTAssertEqual(self.toastText(viewer), "Still listing the folders")
            }
            return !viewer.isListingTree && !viewer.isListingPendingForTests
        }
        XCTAssertTrue(done, "the tree was not listed")
        XCTAssertTrue(checked, "the tree was listed before the test could step")
        viewer.perform(.last)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.index, 0, "once listed it goes round")
    }

    /// A small JPEG taken `second` seconds after 15:04:00 (EXIF `DateTimeOriginal` with `SubSecTimeOriginal`).
    private func writeBurstPhoto(_ url: URL, second: Double, gray: CGFloat) -> URL {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [gray, 0.5, 0.6, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let whole = Int(second)
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:04:%02d", whole),
                kCGImagePropertyExifSubsecTimeOriginal: String(Int((second - Double(whole)) * 10)),
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R6"],
        ]
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// Without wrap the first photo is not prefetched on the last (it is no neighbour).
    func testWithoutWrapTheFirstPhotoIsNoNeighbourOfTheLast() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 600, height: 400)
        openAndWait(viewer, [urls[9]])
        let before = viewer.pipeline.files[8]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: before).contains(.screen) })
        spin(0.5)
        XCTAssertFalse(viewer.pipeline.cachedTiers(for: viewer.pipeline.files[0]).contains(.screen))
        XCTAssertNil(viewer.pipeline.neighbour(1))
    }

    /// The self-test goes on across the end with wrap (its 3 Hz steps), and stops there without.
    func testTheSelfTestStepsAcrossTheEndWithWrap() throws {
        let viewer = try makeViewer(toml: "[general]\nwrap = true\n")
        writeSequence(3, width: 600, height: 400)
        let test = SelfTest(folder: folder, viewer: viewer)
        test.stepCounts = (slow: 5, fast: 4)
        test.launchWait = 0.5
        var results: [String: Any]?
        test.onFinish = { results = $0 }
        test.start()
        XCTAssertTrue(spin(30) { results != nil }, "the self-test did not finish")
        let json = try XCTUnwrap(results)
        XCTAssertEqual((json["nav_3hz"] as? [String: Any])?["steps"] as? Int, 5, "round the folder of 3")
        XCTAssertEqual((json["nav_3hz"] as? [String: Any])?["stale"] as? Int, 0, "every step prefetched")
    }
}
