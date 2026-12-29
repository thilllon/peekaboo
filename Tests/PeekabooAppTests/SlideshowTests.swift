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
        // Stepped by hand first: the timer's step is a minute away, however long a prefetch takes on a loaded machine.
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\n")
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[1]])
        // Browsing backwards before: the show goes forwards all the same.
        viewer.perform(.previous)
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.menuState(for: .slideshow), .on)
        XCTAssertEqual(toastText(viewer), "Slideshow: 60 s · any key stops it")
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "the set as it is")
        step(viewer, to: "img01.jpg")
        step(viewer, to: "img02.jpg")
        step(viewer, to: "img03.jpg")
        // After the last, the first again; looping, the first photo is decoded ahead while the last one shows.
        step(viewer, to: "img00.jpg")
        viewer.perform(.slideshow)
        let noHints: ((Int) -> [Int])? = viewer.pipeline.prefetchHints
        XCTAssertNil(noHints, "the show's prefetch hint stays after it")

        // The timer: a step every half second.
        try Data("[slideshow]\ninterval = 0.5\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        viewer.perform(.reloadConfig)
        viewer.perform(.slideshow)
        XCTAssertEqual(toastText(viewer), "Slideshow: 0.5 s · any key stops it")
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

    /// Stopped on a photo looked at for longer than the prefetch horizon (2.5 s), a shuffled show leaves the photos next to it
    /// in the folder's order decoded for the next key press.
    func testStoppingAShuffledShowAfterALongLookPrefetchesTheNextPhoto() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n")
        let urls = writeSequence(40)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.slideshow)
        // On to a photo whose next one in the folder's order the show has not decoded, nor decodes for itself.
        let next = { urls.firstIndex(of: viewer.pipeline.currentFile!.url)! + 1 }
        let isSharp = { (i: Int) in
            viewer.pipeline.files.contains { $0.url == urls[i] && viewer.pipeline.cachedTiers(for: $0).contains(.screen) }
        }
        repeat {
            step(viewer, to: names(viewer)[viewer.pipeline.index + 1])
            if next() < urls.count, !isSharp(next()) { spin(3) }
        } while next() == urls.count || isSharp(next())
        viewer.perform(.slideshow)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.pipeline.files.map(\.name), urls.map(\.lastPathComponent))
        XCTAssertTrue(spin(10) { isSharp(next()) }, "the next photo was not prefetched")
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

    /// A click stops it and does nothing else: a ⌘-click holds no 100 %, its drag pans nothing, the double click it
    /// begins zooms nothing. A scroll, a pinch or a smart zoom stop it too, and the rest of that gesture does nothing;
    /// the next gesture works.
    func testAClickOrAGestureStopsItAndDoesNothingElse() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\n")
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let zoom = renderer(viewer).zoomMode
        func mouse(_ type: NSEvent.EventType, clicks: Int, command: Bool = false) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 200, y: 150), modifierFlags: command ? .command : [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: viewer.window?.windowNumber ?? 0,
                               context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        viewer.perform(.slideshow)
        view.mouseDown(with: mouse(.leftMouseDown, clicks: 1, command: true))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(renderer(viewer).zoomMode, zoom, "the ⌘-click held 100 %")
        view.mouseDragged(with: mouse(.leftMouseDragged, clicks: 1, command: true))
        view.mouseUp(with: mouse(.leftMouseUp, clicks: 1, command: true))
        view.mouseDown(with: mouse(.leftMouseDown, clicks: 2))
        view.mouseUp(with: mouse(.leftMouseUp, clicks: 2))
        XCTAssertEqual(renderer(viewer).zoomMode, zoom, "the double click it began zoomed")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        // The next double click zooms.
        view.mouseDown(with: mouse(.leftMouseDown, clicks: 1))
        view.mouseUp(with: mouse(.leftMouseUp, clicks: 1))
        view.mouseDown(with: mouse(.leftMouseDown, clicks: 2))
        view.mouseUp(with: mouse(.leftMouseUp, clicks: 2))
        XCTAssertNotEqual(renderer(viewer).zoomMode, zoom, "a double click after it did not zoom")
        viewer.perform(.zoomFit)
        XCTAssertEqual(renderer(viewer).zoomMode, zoom)

        // A wheel turn (zooms when it acts): it stops the show, and its next events within the gesture do nothing.
        viewer.perform(.slideshow)
        let point = CGPoint(x: 200, y: 150)
        for _ in 0..<3 {
            viewer.viewer(view, scrollBy: CGVector(dx: 0, dy: 3), at: point, precise: false, modifiers: [], phase: [])
        }
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(renderer(viewer).zoomMode, zoom, "the scroll that stopped the show zoomed")
        viewer.perform(.slideshow)
        viewer.viewer(view, magnifyBy: 1.5, at: point, phase: .began)
        viewer.viewer(view, magnifyBy: 1.5, at: point, phase: .changed)
        viewer.viewer(view, magnifyBy: 1, at: point, phase: .ended)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(renderer(viewer).zoomMode, zoom, "the pinch that stopped the show zoomed")
        viewer.perform(.slideshow)
        viewer.viewerSmartMagnify(view, at: point)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(renderer(viewer).zoomMode, zoom, "the smart zoom that stopped the show zoomed")
        // After a pause, the next gesture acts.
        spin(0.4)
        viewer.viewer(view, scrollBy: CGVector(dx: 0, dy: 3), at: point, precise: false, modifiers: [], phase: [])
        XCTAssertNotEqual(renderer(viewer).zoomMode, zoom, "the next scroll did not zoom")
    }

    /// Minimized, hidden, or a file of the set opened from Finder: the show stops (the order back first, so the file
    /// is looked up in the set in its own order).
    func testMinimizingHidingOrOpeningAFileStopsIt() throws {
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n")
        let urls = writeSequence(8)
        openAndWait(viewer, [urls[2]])
        viewer.perform(.slideshow)
        viewer.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: viewer.window))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        viewer.perform(.slideshow)
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))

        viewer.perform(.slideshow)
        XCTAssertNotEqual(names(viewer), urls.map(\.lastPathComponent))
        viewer.open([urls[6]])
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        XCTAssertTrue(spin(5) { viewer.pipeline.currentFile?.name == "img06.jpg" }, "\(viewer.pipeline.currentFile?.name ?? "-")")
        XCTAssertEqual(viewer.pipeline.index, 6)
    }

    /// A shuffled show that comes back to the photo it began with: the folder's position stays that photo, not its
    /// first image (the shuffled set's first is the photo the show began with).
    func testAShuffledShowRemembersThePhotoShownNotTheShufflesFirst() throws {
        let memory = ResumeMemory()
        let store = memory.store()
        let viewer = try makeViewer(toml: "[slideshow]\ninterval = 60\nshuffle = true\n", resumeStore: store)
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.last)
        viewer.perform(.first)
        viewer.perform(.jump(4))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
        viewer.rememberPosition()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "img04.jpg")
        viewer.perform(.slideshow)
        let order = names(viewer)
        XCTAssertEqual(order[0], "img04.jpg")
        for name in order.dropFirst() {
            viewer.slideshowStep()
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name)
            viewer.rememberPosition()  // each pause
        }
        viewer.slideshowStep()
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
        viewer.rememberPosition()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "img04.jpg", "the shuffle's first taken for the folder's first")
        viewer.perform(.slideshow)
        viewer.rememberPosition()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "img04.jpg")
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
