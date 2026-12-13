import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[general] sort` and `wrap` on a headless viewer (#118): a folder browses in the order set, a change of it lists the
/// folder again off the main thread and keeps the photo on screen and its tiers, the picks-only view follows it; with
/// wrap, next on the last photo goes to the first, which is prefetched like any neighbour.
final class SortWrapTests: ViewerTestCase {
    override func tearDown() {
        super.tearDown()
        FolderScanner.order = .name
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    /// `img00.jpg` … with modification times in the reverse of their names (img00 the newest).
    private func writeAged(_ count: Int) throws -> [URL] {
        let urls = writeSequence(count, width: 600, height: 400)
        for (i, url) in urls.enumerated() {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(i) * 60)],
                                                  ofItemAtPath: url.path)
        }
        return urls
    }

    /// The order of the config file; a change lists the folder again (off the main thread), the photo on screen stays
    /// on screen with its tiers, and its neighbours in the new order are the ones prefetched.
    func testTheFolderBrowsesInTheOrderSetAndFollowsAChange() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"modified\"\n")
        let urls = try writeAged(6)
        openAndWait(viewer, [urls[2]])
        XCTAssertEqual(names(viewer), ["img05.jpg", "img04.jpg", "img03.jpg", "img02.jpg", "img01.jpg", "img00.jpg"])
        XCTAssertEqual(viewer.pipeline.index, 3)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg", "next is the next newer photo")
        let shown = try XCTUnwrap(viewer.pipeline.currentFile)
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: shown).contains(.screen) })

        let compared = viewer.rescanStats.compared
        var config = AppConfig.default
        config.sort = .nameDescending
        viewer.apply(config)
        XCTAssertTrue(spin(10) { viewer.rescanStats.compared > compared }, "the folder was not listed again")
        XCTAssertEqual(names(viewer), ["img05.jpg", "img04.jpg", "img03.jpg", "img02.jpg", "img01.jpg", "img00.jpg"])
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        config.sort = .name
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer).first == "img00.jpg" }, "\(names(viewer))")
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img02.jpg", "img03.jpg", "img04.jpg", "img05.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "the photo on screen stays")
        XCTAssertEqual(viewer.displayedFile, shown)
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: shown).contains(.screen), "and keeps its tiers")
        let next = viewer.pipeline.files[2]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "the new next one is prefetched")
        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile, next)
    }

    /// The picks-only view keeps to the order: its picks in it, and again after a change.
    func testThePicksOnlyViewFollowsTheOrder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"size-desc\"\n")
        let urls = writeSequence(5, width: 600, height: 400)
        // Sizes: img03 > img01 > img04 > the others (padding after the JPEG's end, which decoders ignore).
        for (i, extra) in [(3, 60_000), (1, 40_000), (4, 20_000)] {
            let handle = try FileHandle(forWritingTo: urls[i])
            handle.seekToEndOfFile()
            handle.write(Data(count: extra))
            try handle.close()
        }
        let ops = FileOperations()
        for url in [urls[1], urls[3], urls[4]] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        guard FileOperations.isPicked(urls[1]) else { throw XCTSkip("volume does not store Finder tags") }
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
