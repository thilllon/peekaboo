import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Bursts (#106): the next and previous burst of the browsing set (`nav.next_burst`, `nav.prev_burst`) and the burst view
/// (`view.bursts`), which keeps next, previous, Home, End and the jumps within the burst on screen, from the capture
/// times the metadata sweep reads.
final class BurstTests: ViewerTestCase {
    /// Seconds after 15:04:00 each photo was taken: bursts of three, two, one and three at the default 2 s gap.
    private let seconds: [Double] = [0, 0.5, 1, 10, 10.5, 20, 30, 30.5, 31]

    /// A small JPEG taken `second` seconds after 15:04:00 (EXIF `DateTimeOriginal` with `SubSecTimeOriginal`) by one camera.
    private func writePhotos() -> [URL] {
        seconds.enumerated().map { i, second in
            let url = folder.appendingPathComponent(String(format: "shot%02d.jpg", i))
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(colorSpace: space, components: [CGFloat(i) / 10, 0.5, 0.6, 1])!)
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
    }

    private func open(_ viewer: ViewerWindowController, at i: Int, urls: [URL]) {
        openAndWait(viewer, [urls[i]])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == urls.count },
                      "the sweep did not read the folder")
    }

    /// Run `action` and wait until photo `index` is on screen (the bursts are made off the main thread: the first burst
    /// key waits for them).
    private func perform(_ viewer: ViewerWindowController, _ action: Action, expect index: Int, line: UInt = #line) {
        viewer.perform(action)
        XCTAssertTrue(spin(5) { viewer.pipeline.index == index }, "\(action.id): at \(viewer.pipeline.index), not \(index)",
                      line: line)
    }

    private func hudParts(_ viewer: ViewerWindowController) -> [String] {
        (viewer.builtHUDContentForTests?.line ?? "").components(separatedBy: "  ·  ")
    }

    /// What VoiceOver reads of the photo on screen besides its name (#128).
    private func spoken(_ viewer: ViewerWindowController) -> String? {
        (property(viewer, "viewerView") as ViewerView?)?.accessibilityValue() as? String
    }

    /// ⌥→ and ⌥← go to the first photo of the next and previous burst, from anywhere in one; at the ends they stay and
    /// say so. Nothing is made before the first burst key: browsing without them costs nothing, nor does VoiceOver, which
    /// reads a photo's place in its burst once they are made.
    func testTheNextAndPreviousBurst() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        open(viewer, at: 1, urls: urls)
        viewer.perform(.next)
        XCTAssertEqual(spoken(viewer), "3 of 9")
        spin(0.3)
        XCTAssertNil(viewer.burstsForTests, "bursts were made before a burst key asked for them")
        perform(viewer, .nextBurst, expect: 3)
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 3, 5, 6])
        XCTAssertEqual(spoken(viewer), "4 of 9, 1 of 2 in its burst")
        perform(viewer, .nextBurst, expect: 5)
        XCTAssertEqual(spoken(viewer), "6 of 9")
        perform(viewer, .nextBurst, expect: 6)
        perform(viewer, .nextBurst, expect: 6)
        XCTAssertEqual(toastText(viewer), "Last burst")
        perform(viewer, .next, expect: 7)
        perform(viewer, .previousBurst, expect: 5, line: #line)
        perform(viewer, .previousBurst, expect: 3)
        perform(viewer, .previousBurst, expect: 0)
        perform(viewer, .previousBurst, expect: 0)
        XCTAssertEqual(toastText(viewer), "First burst")
        // Without the burst view, next and previous cross bursts as before, and the HUD names none.
        perform(viewer, .next, expect: 1)
        perform(viewer, .next, expect: 2)
        perform(viewer, .next, expect: 3)
        XCTAssertFalse(hudParts(viewer).contains { $0.hasPrefix("Burst") })
    }

    /// In the burst view next and previous stay within the burst on screen (and say which key goes on), Home, End and the
    /// jumps go to its ends; the HUD says where in it the photo is. The browsing set does not change: entering and leaving
    /// the view lets nothing go.
    func testTheBurstViewKeepsWithinTheBurst() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        open(viewer, at: 3, urls: urls)
        let revision = viewer.pipeline.filesRevision
        XCTAssertEqual(viewer.menuState(for: .bursts), .off)
        XCTAssertTrue(viewer.canPerform(.bursts, plainKeyEquivalent: false, keyWindow: nil))
        viewer.perform(.bursts)
        XCTAssertTrue(viewer.burstView)
        XCTAssertEqual(viewer.menuState(for: .bursts), .on)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 1/2") }, "\(hudParts(viewer))")
        XCTAssertEqual(Array(hudParts(viewer).prefix(3)), ["shot03.jpg", "4/9", "Burst 1/2"])
        perform(viewer, .next, expect: 4)
        XCTAssertTrue(hudParts(viewer).contains("Burst 2/2"))
        perform(viewer, .next, expect: 4)
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
        perform(viewer, .previous, expect: 3)
        perform(viewer, .previous, expect: 3)
        XCTAssertEqual(toastText(viewer), "First in burst · ⌥←: previous burst")
        perform(viewer, .last, expect: 4)
        perform(viewer, .first, expect: 3)
        perform(viewer, .jump(10), expect: 4)
        perform(viewer, .jump(-10), expect: 3)
        // Between bursts with ⌥→ and ⌥←, then within the next one.
        perform(viewer, .nextBurst, expect: 5)
        XCTAssertTrue(hudParts(viewer).contains("Burst 1/1"))
        perform(viewer, .next, expect: 5)
        perform(viewer, .nextBurst, expect: 6)
        perform(viewer, .next, expect: 7)
        perform(viewer, .next, expect: 8)
        perform(viewer, .next, expect: 8)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision, "the burst view changed the browsing set")
        // Off: next goes on across bursts again.
        viewer.perform(.bursts)
        XCTAssertFalse(viewer.burstView)
        XCTAssertFalse(hudParts(viewer).contains { $0.hasPrefix("Burst") })
        perform(viewer, .previous, expect: 7)
        perform(viewer, .previousBurst, expect: 5)
        perform(viewer, .previous, expect: 4)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision)
    }

    /// The slideshow in the burst view (#123) plays the burst on screen and starts again at its first photo (never
    /// shuffled); a photo that is a burst of its own has nothing to play, and says so.
    func testTheSlideshowPlaysTheBurstOnScreen() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n")
        let urls = writePhotos()
        open(viewer, at: 6, urls: urls)
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 1/3") }, "\(hudParts(viewer))")
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.pipeline.files.map(\.name), urls.map(\.lastPathComponent), "shuffled in the burst view")
        for expected in [7, 8, 6, 7] {
            viewer.slideshowStep()
            XCTAssertEqual(viewer.pipeline.index, expected)
        }
        XCTAssertTrue(viewer.isSlideshowPlaying)
        viewer.perform(.slideshow)
        // A burst of two: back and forth within it.
        perform(viewer, .previousBurst, expect: 5)
        perform(viewer, .previousBurst, expect: 3)
        viewer.perform(.slideshow)
        for expected in [4, 3, 4] {
            viewer.slideshowStep()
            XCTAssertEqual(viewer.pipeline.index, expected)
        }
        viewer.perform(.slideshow)
        // A photo alone in its burst: nothing to play.
        perform(viewer, .nextBurst, expect: 5)
        viewer.perform(.slideshow)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(toastText(viewer), "Slideshow: only one photo in this burst")
        XCTAssertEqual(viewer.pipeline.index, 5)
        viewer.perform(.bursts)
    }

    /// `[cull] burst_gap` sets how far apart the photos of a burst may be; a change applies at once.
    func testTheGapIsASetting() throws {
        let viewer = try makeViewer(toml: "[cull]\nburst_gap = 0.25\n")
        let urls = writePhotos()
        open(viewer, at: 0, urls: urls)
        perform(viewer, .nextBurst, expect: 1)
        XCTAssertEqual(viewer.burstsForTests?.count, 9, "0.5 s apart: every photo alone")
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        try Data("[cull]\nburst_gap = 15\n".utf8).write(to: store.url)
        store.load()
        viewer.apply(store.config)
        XCTAssertTrue(spin(5) { viewer.burstsForTests?.count == 1 }, "10 s apart at most: one burst")
        perform(viewer, .nextBurst, expect: 1)
        XCTAssertEqual(toastText(viewer), "Last burst")
        perform(viewer, .previousBurst, expect: 1)
        XCTAssertEqual(toastText(viewer), "First burst")
    }

    /// With a filter on, the bursts are those of the photos it keeps.
    func testBurstsFollowTheFilter() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        let ops = FileOperations()
        for i in [0, 1, 4, 6] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[i])), of: urls[i])
        }
        guard FileOperations.isPicked(urls[0]) else { throw XCTSkip("volume does not store Finder tags") }
        open(viewer, at: 0, urls: urls)
        XCTAssertTrue(spin(10) { viewer.perform(.picksOnly); return viewer.isPicksOnly }, "no picks-only view")
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["shot00.jpg", "shot01.jpg", "shot04.jpg", "shot06.jpg"])
        perform(viewer, .nextBurst, expect: 2)
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 2, 3])
        perform(viewer, .nextBurst, expect: 3)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "shot06.jpg")
    }

    /// The thumbnail grid numbers the photos of each burst (#115). The bursts are made for it once it shows and as long as it does:
    /// again after another gap, a filter and a photo that comes, and not while it is out of sight or closed. The next burst's photos
    /// are not decoded ahead for it, as they are for the burst keys.
    func testTheGridNumbersThePhotosOfABurst() throws {
        let viewer = try makeViewer(), urls = writePhotos()
        try FileOperations().setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[0])), of: urls[0])
        try FileOperations().setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[1])), of: urls[1])
        guard FileOperations.isPicked(urls[0]) else { throw XCTSkip("volume does not store Finder tags") }
        open(viewer, at: 0, urls: urls)
        spin(0.7)  // (a batch of the sweep may be on its way)
        XCTAssertNil(viewer.burstsForTests, "made for nobody")
        viewer.run([.grid])
        let grid = try XCTUnwrap(viewer.grid), ask = grid.tiles.bursts
        /// The bursts the tiles were painted with last.
        var shown: Bursts?
        grid.tiles.bursts = {
            shown = ask()
            return shown
        }
        func assertShown(_ starts: [Int], of count: Int, _ message: String, line: UInt = #line) {
            XCTAssertTrue(spin(20) { shown?.starts == starts && shown?.fileCount == count },
                          "\(message): \(String(describing: shown?.starts))", line: line)
            XCTAssertNil(viewer.pipeline.prefetchHints, message, line: line)
        }
        assertShown([0, 3, 5, 6], of: 9, "opened")
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        func write(gap: Double) throws {
            try Data("[cull]\nburst_gap = \(gap)\n".utf8).write(to: store.url)
            store.load()
            viewer.apply(store.config)
        }
        try write(gap: 9)
        assertShown([0, 5, 6], of: 9, "a wider gap")
        try write(gap: 2)
        assertShown([0, 3, 5, 6], of: 9, "the gap as it was")
        viewer.run([.picksOnly])
        assertShown([0], of: 2, "the two picks")
        viewer.run([.picksOnly])
        assertShown([0, 3, 5, 6], of: 9, "all again")
        let ninth = try Data(contentsOf: urls[8])
        try ninth.write(to: folder.appendingPathComponent("shot09.jpg"))
        viewer.rescanFolder()
        assertShown([0, 3, 5, 6], of: 10, "one more in the last burst")

        // Out of sight, then in sight again, then closed.
        grid.window?.orderOut(nil)
        grid.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
        XCTAssertTrue(grid.isCovered)
        shown = nil
        try write(gap: 9)
        Self.drainBursts()
        spin(0.1)
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 3, 5, 6], "made for nobody")
        XCTAssertNil(shown)
        grid.bringForward()
        assertShown([0, 5, 6], of: 10, "in sight again")
        grid.close()
        try write(gap: 2)
        Self.drainBursts()
        spin(0.1)
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 5, 6], "made for a grid that is closed")
        // The burst keys do as ever.
        perform(viewer, .nextBurst, expect: 3)
        XCTAssertNotNil(viewer.pipeline.prefetchHints)
    }

    /// The grid has made the bursts by the time a burst key first asks for them: from that key on the first photos of the next and
    /// previous burst are decoded ahead, as they are without a grid.
    func testABurstKeyAfterTheGridDecodesTheNextBurstsAhead() throws {
        for closes in [false, true] {
            let viewer = try makeViewer()
            open(viewer, at: 0, urls: writePhotos())
            viewer.run([.grid])
            XCTAssertTrue(spin(20) { viewer.burstsForTests?.starts == [0, 3, 5, 6] })
            drainMainQueue()
            if closes { viewer.grid?.close() }
            XCTAssertNil(viewer.pipeline.prefetchHints, "nobody asked for the next burst")
            viewer.perform(.nextBurst)
            XCTAssertEqual(viewer.pipeline.index, 3, "they are made already")
            XCTAssertEqual(viewer.pipeline.prefetchHints?(3), [5, 0], closes ? "closed" : "open")
            viewer.window?.close()
        }
    }

    /// Another filter before the bursts for the last one are made: what is painted then are the numbers of the set before both. Once
    /// the bursts are there no photo has one that is not its own.
    func testNumbersOfASetTwoBeforeDoNotStay() throws {
        let viewer = try makeViewer(), urls = writePhotos()
        for (photo, flag) in [(3, "reject"), (5, "reject"), (0, "pick"), (4, "pick"), (6, "pick")] {
            try FileOperations.write(FileOperations.flag(flag, in: FileOperations.tags(of: urls[photo])), to: urls[photo])
        }
        guard FileOperations.isPicked(urls[0]) else { throw XCTSkip("volume does not store Finder tags") }
        open(viewer, at: 0, urls: urls)
        viewer.run([.grid])
        let tiles = try XCTUnwrap(viewer.grid).tiles
        XCTAssertTrue(spin(20) { tiles.showsBursts })
        let gate = DispatchSemaphore(value: 0)
        Self.burstQueueWaits(for: gate)
        viewer.run([.filter("rejects")])
        XCTAssertTrue(spin(20) { viewer.pipeline.files.map(\.name) == ["shot00.jpg", "shot03.jpg", "shot05.jpg"] })
        XCTAssertTrue(tiles.showsBursts, "they keep the numbers they had")
        XCTAssertTrue(spin(20) { self.property(viewer, "makingBursts") == true }, "nobody asks for those of this set")
        viewer.run([.filter("picks")])
        XCTAssertTrue(spin(20) { viewer.pipeline.files.map(\.name) == ["shot00.jpg", "shot04.jpg", "shot06.jpg"] })
        // (A picture that lands paints its row again, with the numbers there are by then.)
        XCTAssertTrue(spin(20) { tiles.loader.pendingCount == 0 })
        spin(0.2)
        XCTAssertTrue(tiles.showsBursts)
        gate.signal()
        XCTAssertTrue(spin(20) { viewer.burstsForTests?.starts == [0, 1, 2] && !tiles.showsBursts }, "each of them is alone")
    }

    private static func burstQueueWaits(for gate: DispatchSemaphore) {
        ViewerWindowController.burstQueue.async { _ = gate.wait(timeout: .now() + 60) }
    }

    /// The numbers come with the sweep: until it has read a photo it has none. Those of photos without a time are never painted.
    func testTheGridsNumbersComeWithTheCaptureTimes() throws {
        let viewer = try makeViewer(), urls = writePhotos()
        holdSweep(viewer, true)
        openAndWait(viewer, [urls[1]])
        viewer.run([.grid])
        let grid = try XCTUnwrap(viewer.grid)
        XCTAssertTrue(spin(20) { viewer.burstsForTests?.count == 9 && grid.tiles.loader.pendingCount == 0 })
        spin(0.1)
        let painted = grid.tiles.stats.painted
        spin(0.1)
        XCTAssertEqual(grid.tiles.stats.painted, painted)
        holdSweep(viewer, false)
        XCTAssertTrue(spin(20) { viewer.burstsForTests?.starts == [0, 3, 5, 6] })
        XCTAssertTrue(spin(20) { grid.tiles.stats.painted > painted }, "the numbers are not painted")
    }

    private static func drainBursts() { ViewerWindowController.burstQueue.sync {} }

    /// The metadata sweep off (as before it reaches a folder's photos): nothing is read, every photo is in no burst yet.
    private func holdSweep(_ viewer: ViewerWindowController, _ hold: Bool) {
        var config = viewer.pipeline.config
        config.tuning.metadataSweep = !hold
        viewer.pipeline.updateConfig(config)
    }

    /// Before the sweep reads the photos, the burst view stops no step (each photo is in no burst yet: `Burst …`), a burst
    /// key pressed before the first grouping waits for it, and at either end the toasts say `so far`. As the sweep's batches
    /// land the bursts are made again mid-browse, and the view keeps within them from then on.
    func testTheBurstViewWaitsForTheCaptureTimes() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        holdSweep(viewer, true)
        openAndWait(viewer, [urls[1]])
        spin(0.3)
        XCTAssertEqual(viewer.pipeline.captureIndex.count, 0, "the sweep read photos")
        // The first burst key, before any grouping: it waits for it, and every photo is a burst of its own so far.
        viewer.perform(.nextBurst)
        XCTAssertTrue(spin(5) { viewer.pipeline.index == 2 }, "at \(viewer.pipeline.index)")
        XCTAssertEqual(viewer.burstsForTests?.starts, Array(0..<9))
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst …") }, "\(hudParts(viewer))")
        perform(viewer, .next, expect: 3)
        perform(viewer, .next, expect: 4)
        perform(viewer, .previous, expect: 3)
        perform(viewer, .first, expect: 0)
        perform(viewer, .previousBurst, expect: 0)
        XCTAssertEqual(toastText(viewer), "First burst so far (reading capture times…)")
        perform(viewer, .last, expect: 8)
        perform(viewer, .nextBurst, expect: 8)
        XCTAssertEqual(toastText(viewer), "Last burst so far (reading capture times…)")
        // The sweep reads them: the bursts are made again as its batches land, and the view keeps within them.
        perform(viewer, .jump(-7), expect: 1)
        holdSweep(viewer, false)
        XCTAssertTrue(spin(20) { viewer.burstsForTests?.starts == [0, 3, 5, 6] }, "\(String(describing: viewer.burstsForTests?.starts))")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 2/3") }, "\(hudParts(viewer))")
        perform(viewer, .next, expect: 2)
        perform(viewer, .next, expect: 2)
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
        perform(viewer, .nextBurst, expect: 3)
        // The bursts can be whole before the sweep's last pass marks the index complete.
        XCTAssertTrue(spin(10) { viewer.pipeline.isMetadataComplete })
        perform(viewer, .last, expect: 4)
        perform(viewer, .last, expect: 4)
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
    }

    /// Photos without a capture time (screenshots, exports without EXIF) are in no burst: in the burst view next,
    /// previous, Home and End go where they would without it, and the HUD says so.
    func testPhotosWithoutCaptureTimesAreInNoBurst() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5, width: 300, height: 200)
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == 5 })
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("No capture time") }, "\(hudParts(viewer))")
        perform(viewer, .next, expect: 2)
        perform(viewer, .next, expect: 3)
        perform(viewer, .previous, expect: 2)
        perform(viewer, .last, expect: 4)
        perform(viewer, .first, expect: 0)
        perform(viewer, .nextBurst, expect: 1)
        XCTAssertEqual(viewer.burstsForTests?.state(of: 3), .timeless)
    }

    /// A filter changed in the burst view: the bursts are made again for the photos it keeps. A step right after goes
    /// where it would without the view (no stale burst holds it), a burst key right after waits for the new bursts, and
    /// once they land the view keeps within them.
    func testAFilterChangeInTheBurstView() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        let ops = FileOperations()
        for i in [0, 1, 4, 6] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[i])), of: urls[i])
        }
        guard FileOperations.isPicked(urls[0]) else { throw XCTSkip("volume does not store Finder tags") }
        open(viewer, at: 0, urls: urls)
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 1/3") }, "\(hudParts(viewer))")
        XCTAssertTrue(spin(10) { viewer.perform(.picksOnly); return viewer.isPicksOnly }, "no picks-only view")
        let revision = viewer.pipeline.filesRevision
        // At once, a step: shot01 is in shot00's burst either way.
        perform(viewer, .next, expect: 1)
        // At once, a burst key: it waits for the bursts of the picks (shot00 and shot01, shot04, shot06).
        viewer.perform(.nextBurst)
        XCTAssertTrue(spin(5) { viewer.pipeline.currentFile?.name == "shot04.jpg" }, "\(String(describing: viewer.pipeline.currentFile))")
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 2, 3])
        XCTAssertEqual(viewer.pipeline.filesRevision, revision)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 1/1") }, "\(hudParts(viewer))")
        perform(viewer, .next, expect: 2)
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
        perform(viewer, .previous, expect: 2)
        perform(viewer, .previousBurst, expect: 0)
        perform(viewer, .next, expect: 1)
        perform(viewer, .next, expect: 1)
        // Out of the picks-only view: every photo again, its bursts made again, the view keeping within them.
        viewer.perform(.picksOnly)
        XCTAssertFalse(viewer.isPicksOnly)
        XCTAssertTrue(spin(5) { viewer.burstsForTests?.starts == [0, 3, 5, 6] })
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "shot01.jpg")
        perform(viewer, .next, expect: 2)
        perform(viewer, .next, expect: 2)
    }
}
