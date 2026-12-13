import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The slideshow (#123): a timer steps through what is browsed as `nav.next` does, each next photo a prefetch hit;
/// looping, shuffled as `[slideshow]` says; any key or click stops it. On a headless viewer.
final class SlideshowTests: ViewerTestCase {
    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    /// One step of the show, once the photo it goes to is decoded (the prefetch's work): it is on screen in the frame
    /// of the step, as a prefetch hit.
    private func step(_ viewer: ViewerWindowController, to name: String, line: UInt = #line) {
        let next = viewer.pipeline.files.first { $0.name == name }
        XCTAssertNotNil(next, name, line: line)
        if let next {
            XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "\(name) was not prefetched",
                          line: line)
        }
        let hits = viewer.pipeline.stats.hits
        viewer.slideshowStep()
        XCTAssertEqual(viewer.displayedFile?.name, name, "on screen in the frame of the step", line: line)
        XCTAssertEqual(viewer.pipeline.stats.hits, hits + 1, "a prefetch hit", line: line)
    }

    func testTheSlideshowStepsAsNextDoesLoopsAndAnyKeyStopsIt() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 0.5\n")
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[1]])
        // Browsing backwards before: the show goes forwards all the same.
        viewer.perform(.previous)
        viewer.perform(.next)
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.menuState(for: .slideshow), .on)
        XCTAssertEqual(toastText(viewer), "Slideshow: 0.5 s · any key stops it")
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "the set as it is")
        step(viewer, to: "img02.jpg")
        step(viewer, to: "img03.jpg")
        // After the last, the first again; looping, the first photo is decoded ahead while the last one shows.
        step(viewer, to: "img00.jpg")

        // The timer: a step every half second.
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img01.jpg" }, "the timer did not step")
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img02.jpg" }, "the timer did not step again")

        // Any key stops it and does nothing else: p does not pick the photo, nor does a step happen.
        let shown = viewer.pipeline.currentFile
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_P, characters: "p")))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.menuState(for: .slideshow), .off)
        XCTAssertEqual(toastText(viewer), "Slideshow stopped")
        XCTAssertEqual(viewer.pipeline.currentFile, shown)
        spin(1.2)
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "no step after it stopped")
        XCTAssertFalse(urls.contains(where: FileOperations.isPicked), "the key only stopped the show")
        // The next key does what it does.
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_RightArrow, characters: "\u{F703}")))
        XCTAssertNotEqual(viewer.pipeline.currentFile, shown)
    }

    func testWithoutLoopTheSlideshowEndsAtTheLastPhoto() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nloop = false\n")
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[1]])
        viewer.perform(.slideshow)
        step(viewer, to: "img02.jpg")
        viewer.slideshowStep()
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(toastText(viewer), "Slideshow ended")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
    }

    /// A click stops it, as does another action (a menu item), which then runs; the slideshow's key again too.
    func testAClickAnotherActionOrTheKeyAgainStopIt() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\n")
        let urls = writeSequence(5)
        openAndWait(viewer, [urls[0]])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.perform(.slideshow)
        viewer.viewer(view, mouseDownAt: CGPoint(x: 20, y: 20))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")

        viewer.perform(.slideshow)
        viewer.perform(.last)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg", "the action ran")

        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        viewer.perform(.slideshow)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(toastText(viewer), "Slideshow stopped")

        // A single photo has nothing to play.
        let single = root.appendingPathComponent("single", isDirectory: true)
        let one = writeSequence(1, in: single, prefix: "one")
        openAndWait(viewer, one)
        viewer.perform(.slideshow)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(toastText(viewer), "Slideshow: only one photo")
    }

    /// Shuffled: the browsing set in a random order from the photo on screen (one new set, every decoded photo kept),
    /// every photo once a round; stopped, the set is in its own order again, on the photo shown last.
    func testTheShuffledSlideshowPlaysEveryPhotoOnceAndPutsTheOrderBack() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n")
        let urls = writeSequence(12)
        let folderOrder = urls.map(\.lastPathComponent)
        openAndWait(viewer, [urls[4]])
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: viewer.pipeline.files[5]).contains(.screen) })
        viewer.perform(.slideshow)
        XCTAssertEqual(toastText(viewer), "Slideshow: 60 s · shuffled · any key stops it")
        XCTAssertEqual(names(viewer)[0], "img04.jpg", "it starts at the photo on screen")
        XCTAssertEqual(Set(names(viewer)), Set(folderOrder))
        XCTAssertNotEqual(names(viewer), folderOrder)
        XCTAssertEqual(viewer.displayedFile?.name, "img04.jpg")
        let img05 = try XCTUnwrap(viewer.pipeline.files.first { $0.name == "img05.jpg" })
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: img05).contains(.screen), "the photos decoded before stay decoded")
        XCTAssertTrue(hudLine(viewer).contains("1/12"), hudLine(viewer))
        let order = names(viewer)
        for name in order.dropFirst() { step(viewer, to: name) }
        step(viewer, to: "img04.jpg")
        step(viewer, to: order[1])
        XCTAssertEqual(names(viewer), order, "the same order each round")

        // The folder changes meanwhile: held until the show stops, then compared with the set in its own order.
        writeImage(folder.appendingPathComponent("img05b.jpg"), width: 600, height: 400, gray: 0.3)
        spin(1)
        XCTAssertEqual(names(viewer), order)
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.viewer(view, mouseDownAt: CGPoint(x: 20, y: 20))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(names(viewer), folderOrder, "in its own order at once")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, order[1], "the photo shown last stays")
        XCTAssertEqual(viewer.displayedFile?.name, order[1])
        XCTAssertTrue(spin(10) { self.names(viewer).count == 13 }, "the held rescan did not run: \(names(viewer))")
        var expected = folderOrder
        expected.insert("img05b.jpg", at: 6)
        XCTAssertEqual(names(viewer), expected)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, order[1])
    }

    /// The filtered set plays, the picks-only view's included; the burst view keeps it within the burst on screen, in
    /// its order (never shuffled).
    func testItPlaysThePicksOnlyViewAndTheBurstViewInOrder() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n")
        let urls = writeSequence(10)
        let ops = FileOperations()
        for url in [urls[2], urls[5], urls[8]] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        guard FileOperations.isPicked(urls[2]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[2]])
        XCTAssertTrue(spin(10) { self.hudLine(viewer).contains("Picks 3") }, hudLine(viewer))
        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["img02.jpg", "img05.jpg", "img08.jpg"])
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isPicksOnly, "the filter stays")
        let order = names(viewer)
        XCTAssertEqual(order.first, "img02.jpg")
        XCTAssertEqual(Set(order), ["img02.jpg", "img05.jpg", "img08.jpg"])
        step(viewer, to: order[1])
        step(viewer, to: order[2])
        step(viewer, to: order[0])
        viewer.perform(.slideshow)
        XCTAssertEqual(names(viewer), ["img02.jpg", "img05.jpg", "img08.jpg"], "the picks in their order again")
        XCTAssertTrue(viewer.isPicksOnly)
        viewer.perform(.picksOnly)

        // The burst view: these photos have no capture time, so each is in no burst and the steps go on as without it.
        viewer.perform(.bursts)
        XCTAssertTrue(viewer.burstView)
        viewer.perform(.slideshow)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "not shuffled in the burst view")
        let i = viewer.pipeline.index
        step(viewer, to: urls[i + 1].lastPathComponent)
        viewer.perform(.slideshow)
        viewer.perform(.bursts)
    }

    /// Off, the slideshow costs nothing: no step is ever scheduled, and a step asked for does nothing.
    func testNothingRunsWhenItIsOff() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 0.5\n")
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        viewer.slideshowStep()
        spin(1)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        XCTAssertFalse(viewer.isSlideshowPlaying)
        let hints: ((Int) -> [Int])? = viewer.pipeline.prefetchHints
        XCTAssertNil(hints, "no prefetch hint either")
    }
}
