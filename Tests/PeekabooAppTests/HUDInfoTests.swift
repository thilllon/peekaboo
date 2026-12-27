import AppKit
import ImageIO
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The info line in the viewer (#147): drawn in the frame, the neighbours' lines ahead of time. A step to the next or
/// the previous photo shows its line in the same frame, also while skimming and after a zoom gesture; a line not drawn
/// ahead (a jump, a mark, a zoom, a filter, a resize) keeps the one shown until it is drawn, and a frame shows it then;
/// the modes show and hide it at once.
final class HUDInfoTests: ViewerTestCase {
    private func content(_ viewer: ViewerWindowController) -> HUDContent { property(hud(viewer), "content") ?? HUDContent() }

    /// The line the frame shows and its overlay box on the renderer.
    private func shown(_ viewer: ViewerWindowController) -> String? { hud(viewer).shownText.line }

    /// What each frame committed from now on drew over the image: its line ("" for none) and its boxes.
    private final class FrameLog {
        private(set) var lines: [String] = []
        private(set) var boxes: [[ObjectIdentifier]] = []
        var last: String? { lines.last }

        init(_ viewer: ViewerWindowController, hud: HUD, renderer: Renderer) {
            viewer.tracksFrames = true
            let inner = viewer.onFrameCommitted
            viewer.onFrameCommitted = { [weak self, weak hud, weak renderer] record in
                if let self, let hud, let renderer {
                    self.lines.append(hud.shownText.line ?? "")
                    self.boxes.append(renderer.overlay.map { ObjectIdentifier($0.text) })
                }
                inner?(record)
            }
        }
    }

    private func frameLog(_ viewer: ViewerWindowController) -> FrameLog {
        FrameLog(viewer, hud: hud(viewer), renderer: renderer(viewer))
    }

    /// The last frame drew the boxes the renderer holds now: the screen shows the HUD as it is.
    private func lastFrameIsCurrent(_ log: FrameLog, _ viewer: ViewerWindowController) -> Bool {
        log.boxes.last == renderer(viewer).overlay.map { ObjectIdentifier($0.text) }
    }

    /// Until the viewer changes the line on its own no more: the folder's tags are read (the counters) and so are the
    /// photos' own (their stars), and the line shown is the content's. A slow runner reads them late, and their line
    /// would replace one a test sets.
    private func waitForTheTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(10) {
            (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false
                && (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true
        }
        XCTAssertTrue(read, "the tags were not read", line: line)
        settle(viewer, line: line)
    }

    /// Until the boxes being drawn have landed: the line shown is the content's.
    @discardableResult
    private func settle(_ viewer: ViewerWindowController, line: UInt = #line) -> Bool {
        let settled = spin(5) { !self.hud(viewer).isDrawing && self.shown(viewer) == self.content(viewer).line }
        XCTAssertTrue(settled, "shown \(shown(viewer) ?? "nothing"), wanted \(content(viewer).line)", line: line)
        return settled
    }

    /// A step at about 3 Hz (no skim): the step, then the rest of a third of a second.
    private func step(_ viewer: ViewerWindowController, _ action: Action, check: (String) -> Void) {
        let started = Date()
        viewer.perform(action)
        check("\(action.id) to \(viewer.pipeline.currentFile?.name ?? "-")")
        spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
        _ = spin(2) { !self.hud(viewer).isDrawing }
    }

    /// Until the neighbours' lines are drawn ahead: their sharp tiers decoded, their lines drawn for them (a neighbour
    /// that never gets one, which no test here has, would wait 5 s).
    private func waitForTheNeighboursLines(_ viewer: ViewerWindowController) {
        _ = spin(5) { viewer.neighbourLinesDrawnForTests }
        _ = spin(2) { !self.hud(viewer).isDrawing }
    }

    func testAStepShowsTheNeighboursLineInItsFrameBothWays() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        openAndWait(viewer, [urls[3]])
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        let r = renderer(viewer)
        for action in [Action.next, .next, .next, .next, .previous, .previous, .previous, .previous, .previous] {
            step(viewer, action) { what in
                // In the same turn as the frame: the line is the new photo's, and its box is on the renderer.
                XCTAssertEqual(shown(viewer), content(viewer).line, "\(what): the line was not drawn ahead")
                XCTAssertTrue(content(viewer).line.hasPrefix(viewer.pipeline.currentFile?.name ?? "?"), what)
                XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "\(what): the line drawn ahead is not the photo's")
                XCTAssertEqual(r.overlay.count, 1, what)
            }
        }
    }

    /// Full mode: the details box of the neighbour (its tier among them) is drawn ahead too, and is the photo's.
    func testAStepInFullModeShowsTheNeighboursDetailsInItsFrame() throws {
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        let urls = writeSequence(8, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        for action in [Action.next, .next, .previous, .previous, .previous] {
            step(viewer, action) { what in
                XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "\(what): the line drawn ahead is not the photo's")
                XCTAssertEqual(hud(viewer).shownText.details, content(viewer).details, "\(what): details not drawn ahead")
                XCTAssertEqual(renderer(viewer).overlay.count, 2, what)
            }
        }
    }

    /// Something every line shows changes between two steps (the mode here; the folder listed after the photo opened,
    /// the picks, a filter): the neighbours' boxes are drawn again then, so the next step still shows its own in its
    /// frame (full mode's details had never been drawn for them).
    func testAChangeEveryLineShowsDrawsTheNeighboursLinesAgainBeforeTheNextStep() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        viewer.perform(.hud)   // minimal → full
        XCTAssertEqual(hud(viewer).mode, .full)
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        step(viewer, .next) { what in
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "\(what): the line drawn ahead is not the photo's")
            XCTAssertNotNil(content(viewer).details, what)
            XCTAssertEqual(hud(viewer).shownText.details, content(viewer).details, "\(what): the details were not drawn ahead")
            XCTAssertEqual(shown(viewer), content(viewer).line, what)
        }
    }

    func testALineNotDrawnAheadKeepsTheOneShownUntilItIsDrawn() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        let before = try XCTUnwrap(shown(viewer))
        viewer.perform(.last)   // far from the neighbours drawn ahead
        XCTAssertEqual(shown(viewer), before, "the line shown stays until the new one is drawn")
        settle(viewer)
        XCTAssertTrue(shown(viewer)?.hasPrefix("img11.jpg  ·  12/12") == true, shown(viewer) ?? "")
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "img11.jpg" }, "the last photo was not shown")
        settle(viewer)
        XCTAssertTrue(shown(viewer)?.contains("Zoom") == true, "its pixels: dimensions and zoom: \(shown(viewer) ?? "")")

        // The zoom % (a key), a resize: drawn, then shown.
        viewer.perform(.zoomIn)
        XCTAssertTrue(content(viewer).line.contains("Zoom"), content(viewer).line)
        settle(viewer)
        let window = try XCTUnwrap(viewer.window)
        window.setContentSize(NSSize(width: 700, height: 500))
        settle(viewer)
        let frame = try XCTUnwrap(hud(viewer).shownFrames.line)
        let height = try XCTUnwrap(window.contentView?.bounds.height)
        XCTAssertEqual(frame.maxY, height - 12, accuracy: 0.5, "at the bottom left, 12 points in")
        XCTAssertEqual(frame.minX, 12)
        let box = try XCTUnwrap(renderer(viewer).overlay.first)
        let scale = window.backingScaleFactor
        XCTAssertEqual(box.rect.minY, frame.minY * scale, accuracy: 0.01, "the frame's box where the HUD put it")
    }

    func testMarksAndTheFilterChangeTheLineOnceDrawn() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6, width: 1200, height: 800)
        openAndWait(viewer, [urls[0]])
        guard spin(10, until: { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false }) else {
            throw XCTSkip("the folder's tags were not read")
        }
        settle(viewer)
        viewer.perform(.flag("pick"))
        guard spin(5, until: { self.content(viewer).line.contains("Picks 1") }) else { throw XCTSkip("no Finder tags here") }
        settle(viewer)
        XCTAssertTrue(shown(viewer)?.contains("Picks 1") == true, shown(viewer) ?? "")
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(5) { self.content(viewer).line.contains("Picks 1/1") }, content(viewer).line)
        settle(viewer)
        viewer.perform(.picksOnly)
        settle(viewer)
        XCTAssertTrue(shown(viewer)?.hasPrefix("img00.jpg  ·  1/6") == true, shown(viewer) ?? "")
    }

    func testTheModesShowAndHideTheLineAtOnce() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 1200, height: 800)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        let line = shown(viewer)
        let r = renderer(viewer)
        viewer.perform(.hudHide)
        XCTAssertNil(shown(viewer), "hidden")
        XCTAssertTrue(r.overlay.isEmpty)
        viewer.perform(.hudHide)
        XCTAssertEqual(shown(viewer), line, "back at once: drawn before")
        XCTAssertEqual(r.overlay.count, 1)
        // minimal → full (with the details) → off → minimal.
        viewer.perform(.hud)
        XCTAssertEqual(hud(viewer).mode, .full)
        settle(viewer)
        XCTAssertNotNil(hud(viewer).shownText.details, "full mode's details")
        XCTAssertEqual(r.overlay.count, 2)
        viewer.perform(.hud)
        XCTAssertEqual(hud(viewer).mode, .off)
        XCTAssertNil(shown(viewer))
        XCTAssertTrue(r.overlay.isEmpty)
        viewer.perform(.hud)
        XCTAssertEqual(shown(viewer), line)
    }

    // MARK: A line that changes without a step

    /// Hiding the HUD, its line drawn later, two changes in a row: each reaches the screen, in a frame drawn for it when
    /// no other comes. A change after a frame drawn for an earlier one is drawn too (it used to wait for a frame that had
    /// come already). On a sharp still nothing else draws one: the frame comes in the turn the box lands, not a refresh
    /// later.
    func testALineThatChangesWithoutAStepReachesAFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        let r = renderer(viewer), h = hud(viewer)
        XCTAssertTrue(spin(2) { !r.isWaitingForLevel }, "the photo did not settle")
        let log = frameLog(viewer)
        let line = try XCTUnwrap(shown(viewer))
        viewer.perform(.hudHide)
        XCTAssertTrue(spin(1) { log.last == "" }, "no frame hid the line: it stays on screen")
        viewer.perform(.hudHide)
        XCTAssertTrue(spin(1) { log.last == line }, "no frame showed the line again")
        // The lines below are the test's own. An update of the viewer's (a late rescan or tag read on a slow runner) can
        // replace one: that trial is made again.
        func replaced(_ line: String) -> Bool { content(viewer).line != line }
        var passed = 0, trial = 0
        while passed < 4, trial < 12 {
            trial += 1
            let first = "img00.jpg  ·  1/3  ·  trial \(trial)", second = "img00.jpg  ·  1/3  ·  trial \(trial) again"
            h.setContent(HUDContent(line: first))
            guard spin(5, until: { self.shown(viewer) == first || replaced(first) }), !replaced(first) else { continue }
            viewer.redraw()   // a frame between the two (a pyramid level, a decode landing)
            h.setContent(HUDContent(line: second))
            guard spin(5, until: { self.shown(viewer) == second || replaced(second) }), !replaced(second) else { continue }
            // The frame is drawn in the turn the box landed: once the main queue has run what that turn queued.
            drainMainQueue()
            guard !replaced(second) else { continue }
            XCTAssertEqual(log.last, second, "trial \(trial): the second line did not reach a frame at once")
            XCTAssertTrue(lastFrameIsCurrent(log, viewer), "trial \(trial)")
            passed += 1
        }
        XCTAssertEqual(passed, 4, "the test's lines kept being replaced or were not drawn (shown \(shown(viewer) ?? "-"))")
        // Lines drawn before show at once and ask for a frame. One that comes first (in the same turn) shows the change,
        // and no frame is drawn for it after; the latest change still gets its own: two changes in one turn, a frame
        // between them.
        let first = "img00.jpg  ·  1/3  ·  trial \(trial)", second = "img00.jpg  ·  1/3  ·  trial \(trial) again"
        var checked = false
        for _ in 0..<3 where !checked {
            var frames = log.lines.count
            h.setContent(HUDContent(line: first))
            viewer.redraw()
            drainMainQueue()
            spin(0.05)
            guard !replaced(first) else { continue }
            XCTAssertEqual(log.lines.count - frames, 1, "a frame for the line alone came after the one that showed it")
            XCTAssertEqual(log.last, first)
            frames = log.lines.count
            h.setContent(HUDContent(line: second))
            viewer.redraw()
            h.setContent(HUDContent(line: first))
            drainMainQueue()
            spin(0.05)
            guard !replaced(first) else { continue }
            XCTAssertEqual(log.last, first, "the change after the frame was not drawn")
            XCTAssertEqual(log.lines.count - frames, 2, "the frame between the changes, and one for the last")
            checked = true
        }
        XCTAssertTrue(checked, "the test's lines kept being replaced")
    }

    /// A resize that cuts the line elsewhere: the resize's frame shows the box drawn for the old width, and the box drawn
    /// for the new one reaches a frame once it lands.
    func testAResizeShowsTheLineCutForTheNewWidth() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        let window = try XCTUnwrap(viewer.window)
        let log = frameLog(viewer)
        for width in [230.0, 640.0, 250.0, 640.0, 210.0, 640.0] {
            window.setContentSize(NSSize(width: width, height: 400))
            settle(viewer)
            XCTAssertTrue(spin(1) { self.lastFrameIsCurrent(log, viewer) }, "\(width) pt: the frame shows a box drawn for another width")
            let frame = try XCTUnwrap(hud(viewer).shownFrames.line)
            XCTAssertLessThanOrEqual(frame.maxX, width - 12 + 0.5, "\(width) pt: the line runs past its room")
        }
    }

    /// The steps after a resize show the photos' own lines (their zoom % at the new size): the first one once drawn (the
    /// resize drew no neighbour's line again), the next ones in their frames, drawn ahead for the new size.
    func testTheStepsAfterAResizeShowThePhotosZoom() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        let window = try XCTUnwrap(viewer.window)
        let size = try XCTUnwrap(window.contentView?.bounds.size)
        window.setContentSize(NSSize(width: size.width * 0.6, height: size.height * 0.6))
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        for (k, action) in [Action.next, .next, .previous].enumerated() {
            step(viewer, action) { what in
                if k > 0 { XCTAssertEqual(shown(viewer), content(viewer).line, "\(what): the line was not drawn ahead") }
            }
            settle(viewer)
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "step \(k): the line shown is not the photo's")
        }
    }

    // MARK: The neighbours' lines

    /// A neighbour's rating, read ahead with its line (its tags land after the line was first drawn, and nothing every line
    /// shows changes then): stepping there shows its line with the stars, the line the photo has.
    func testANeighboursTagsReadAheadAreInItsLine() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 1600, height: 1067)
        let tags = FileOperations.rating(3, star: "★", in: FileOperations.tags(of: urls[5]))
        try FileOperations().setTags(tags, of: urls[5])
        guard !FileOperations.tags(of: urls[5]).names.isEmpty else { throw XCTSkip("the volume keeps no Finder tags") }
        openAndWait(viewer, [urls[0]])
        guard spin(10, until: { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false }) else {
            throw XCTSkip("the folder's tags were not read")
        }
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        // Two steps 400 ms apart: the screen window reaches three photos ahead of img02, so img05 is decoded before it is a
        // neighbour. Its line is first drawn at the step to img03 (its pixels final, the folder's picks with its rating
        // read), and its own tags (the stars of its line) land after that: nothing else draws its line again.
        for _ in 0..<2 {
            viewer.perform(.next)
            spin(0.4)
        }
        let fifth = viewer.pipeline.files[5]
        XCTAssertTrue(spin(5) { viewer.pipeline.cachedTiers(for: fifth).contains(.screen) }, "img05 was not prefetched")
        for _ in 0..<2 {
            step(viewer, .next) { _ in }
            waitForTheNeighboursLines(viewer)
        }
        step(viewer, .next) { what in
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img05.jpg")
            XCTAssertTrue(content(viewer).line.contains("★★★"), "\(what): no rating in \(content(viewer).line)")
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, what)
            XCTAssertEqual(shown(viewer), content(viewer).line, "\(what): the line was not drawn ahead")
        }
    }

    /// A pinch through many zoom percentages draws a box for each: the neighbours' boxes drawn ahead are kept among them,
    /// so the steps after it still show their lines in their frames.
    func testStepsAfterAZoomGestureStillShowTheirLinesDrawnAhead() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        let root = try XCTUnwrap(viewer.window?.contentView as? ViewerRootView)
        let view = root.viewerView
        let centre = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        viewer.viewer(view, magnifyBy: 1.03, at: centre, phase: .began)
        for _ in 0..<24 {
            spin(1.0 / 120)
            viewer.viewer(view, magnifyBy: 1.03, at: centre, phase: .changed)
        }
        viewer.viewer(view, magnifyBy: 1, at: centre, phase: .ended)
        settle(viewer)
        XCTAssertGreaterThan(hud(viewer).boxesDrawn, 20, "a box per zoom %")
        viewer.perform(.zoomFit)
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        for action in [Action.next, .next, .next] {
            step(viewer, action) { what in
                XCTAssertEqual(shown(viewer), content(viewer).line, "\(what): the neighbour's box was dropped")
                XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, what)
            }
        }
    }

    /// Key repeat (a skim) over photos already decoded: the renderer prepares nothing while skimming, but the next photo's
    /// line is drawn ahead, so each step shows its own line in its frame and draws no second frame for it.
    func testASkimShowsEachPhotosLineInItsStepsFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(24, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        // Every photo decoded: a pass at about 8 Hz, then back to the first.
        for _ in 0..<14 {
            viewer.perform(.next)
            spin(0.12)
        }
        viewer.perform(.first)
        settle(viewer)
        // The lines drawn ahead during that pass are dropped (a change every line shows: the modes, round to minimal), so
        // that the skim finds none but the ones it draws itself.
        for _ in 0..<3 { viewer.perform(.hud) }
        XCTAssertEqual(hud(viewer).mode, .minimal)
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        var frames: [Int] = []
        for i in 0..<12 {
            let started = Date(), before = log.lines.count
            viewer.perform(.next, isRepeat: i > 0)
            let target = try XCTUnwrap(viewer.pipeline.currentFile)
            XCTAssertEqual(viewer.displayedFile, target, "step \(i): the photo was not decoded")
            // The first steps begin the skim (the first is no repeat; the second still finds nothing drawn ahead).
            if i >= 2 {
                XCTAssertTrue(viewer.pipeline.isSkimming, "step \(i)")
                XCTAssertTrue(log.last?.hasPrefix("\(target.name)  ·  ") == true, "step \(i): its frame shows \(log.last ?? "-")")
            }
            spin(max(1.0 / 30 - Date().timeIntervalSince(started), 0.002))
            // The next photo's line, drawn ahead at this repeat, has landed (a slow runner may take longer than a repeat:
            // up to 90 ms, still a skim, which lasts while repeats come within 120 ms).
            _ = spin(max(0.09 - Date().timeIntervalSince(started), 0)) { !self.hud(viewer).isDrawing }
            frames.append(log.lines.count - before)
        }
        XCTAssertEqual(Array(frames.dropFirst(2)), Array(repeating: 1, count: 10), "frames per step")
    }

    // MARK: A mark and a step in one turn

    /// A key that marks the photo and goes on (`[rating] auto_advance`, #101): the mark changes the counters every line
    /// shows, so the neighbours' lines are drawn again; the step's frame shows the new photo's line drawn before the mark
    /// (its counters one mark behind) until the new one lands, never the line of the photo it leaves.
    func testAMarkThatGoesOnShowsTheNextPhotosLineInTheStepsFrame() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        let urls = writeSequence(10, width: 1600, height: 1067)
        openAndWait(viewer, [urls[1]])
        guard spin(10, until: { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false }) else {
            throw XCTSkip("the folder's tags were not read")
        }
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        // P (a pick), 3 (a rating), X (a reject): kVK_ANSI_P, kVK_ANSI_3, kVK_ANSI_X.
        for (characters, keyCode) in [("p", 35), ("3", 20), ("x", 7), ("p", 35)] {
            let started = Date()
            let from = viewer.pipeline.index
            XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: keyCode, characters: characters)), characters)
            let to = try XCTUnwrap(viewer.pipeline.currentFile)
            XCTAssertEqual(viewer.pipeline.index, from + 1, "\(characters) did not go on")
            XCTAssertEqual(viewer.displayedFile, to, characters)
            let position = "\(viewer.pipeline.index + 1)/10"
            XCTAssertTrue(log.last?.hasPrefix("\(to.name)  ·  \(position)  ·  ") == true,
                          "\(characters): the step's frame shows \(log.last ?? "-")")
            settle(viewer)
            drainMainQueue()
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, characters)
            XCTAssertEqual(log.last, content(viewer).line, "\(characters): no frame showed the line once drawn")
            spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
            _ = spin(2) { !self.hud(viewer).isDrawing }
        }
    }

    // MARK: Steps whose turn changes the set

    /// Culling in the picks-only view (#147, review round 2): a photo un-picked leaves the view at the next step. The
    /// neighbours' lines are drawn as they read once it has left (their places after it one lower, the view one
    /// smaller), so that step shows the next photo's own line in its frame and draws no second frame. A key that
    /// un-picks and goes on in one turn (`shift+u`) shows that photo's line from before the mark meanwhile (its place
    /// one mark behind), never the line of the photo it leaves.
    func testCullingInThePicksOnlyViewShowsTheNextPhotosLineInTheStepsFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        let ops = FileOperations()
        for url in urls[1...9] { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url) }
        guard urls[1...9].allSatisfy({ !FileOperations.tags(of: $0).names.isEmpty }) else {
            throw XCTSkip("the volume keeps no Finder tags")
        }
        openAndWait(viewer, [urls[1]])
        waitForTheTags(viewer)
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(5) { self.content(viewer).line.contains("Picks 1/9") }, content(viewer).line)
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        // `u` (no flag), then the step in a turn of its own: it takes the photo un-picked out of the view.
        for k in 0..<3 {
            viewer.perform(.flag("none"))
            waitForTheTags(viewer)
            waitForTheNeighboursLines(viewer)
            let frames = log.lines.count, built = viewer.linesBuilt
            step(viewer, .next) { what in
                // The lines drawn ahead are the view's without the photo left: only the new next-but-one's is built.
                XCTAssertEqual(viewer.linesBuilt - built, 1, "\(what): lines built")
                XCTAssertEqual(viewer.pipeline.files.count, 8 - k, "\(what): the photo un-picked is still in the view")
                XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "\(what): the line swapped in is not the photo's")
                XCTAssertEqual(log.last, content(viewer).line, "\(what): the step's frame shows another line")
            }
            // Every frame since shows that line: none came for another one.
            XCTAssertEqual(Set(log.lines.dropFirst(frames)), [content(viewer).line], "step \(k): the lines of its frames")
        }
        guard case .actions(let unpickAndGoOn) = Keymap.default.resolve(try KeyChord.parseSequence("shift+u"),
                                                                        context: .normal) else {
            return XCTFail("shift+u is unbound")
        }
        for k in 0..<2 {
            let started = Date()
            for action in unpickAndGoOn { viewer.perform(action) }
            let to = try XCTUnwrap(viewer.pipeline.currentFile)
            XCTAssertEqual(viewer.displayedFile, to, "shift+u \(k)")
            XCTAssertTrue(log.last?.hasPrefix("\(to.name)  ·  ") == true, "shift+u \(k): the step's frame shows \(log.last ?? "-")")
            waitForTheTags(viewer)
            drainMainQueue()
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "shift+u \(k)")
            XCTAssertEqual(log.last, content(viewer).line, "shift+u \(k): no frame showed the line once drawn")
            spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
            waitForTheNeighboursLines(viewer)
        }
    }

    /// A move of the photo on screen shows the next photo in the same turn, in a set one smaller: the step's frame shows
    /// that photo's line drawn ahead (its place one behind, for a frame), never the line of the photo moved; then its own
    /// line once drawn.
    func testMovingThePhotoOnScreenShowsTheNextPhotosLineInItsFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        for k in 0..<3 {
            let moved = try XCTUnwrap(viewer.pipeline.currentFile)
            viewer.perform(.move("./_kept"))
            let to = try XCTUnwrap(viewer.pipeline.currentFile)
            XCTAssertNotEqual(to, moved, "move \(k): not moved")
            XCTAssertEqual(viewer.displayedFile, to, "move \(k): the next photo was not shown")
            XCTAssertTrue(log.last?.hasPrefix("\(to.name)  ·  ") == true, "move \(k): its frame shows \(log.last ?? "-")")
            waitForTheTags(viewer)
            drainMainQueue()
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "move \(k)")
            XCTAssertEqual(log.last, content(viewer).line, "move \(k): no frame showed the line once drawn")
            waitForTheNeighboursLines(viewer)
        }
    }

    /// The steps made while `hud_hide` hides the HUD draw no line ahead: showing it again draws the neighbours' lines,
    /// so the next step shows its own in its frame.
    func testTheFirstStepAfterTheHUDShowsAgainShowsItsLineInItsFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        openAndWait(viewer, [urls[1]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        viewer.perform(.hudHide)
        for _ in 0..<3 { step(viewer, .next) { _ in } }
        viewer.perform(.hudHide)
        settle(viewer)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        step(viewer, .next) { what in
            XCTAssertEqual(log.last, content(viewer).line, "\(what): the step's frame shows another line")
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, what)
        }
    }

    /// With keep zoom on, the neighbours open at the zoom kept, which their lines show: turning it on and every zoom (a
    /// key here, a gesture's end) draw them again, so the next step shows its own line in its frame.
    func testStepsAtAKeptZoomShowTheirLinesInTheirFrames() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12, width: 1600, height: 1067)
        openAndWait(viewer, [urls[1]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        viewer.perform(.zoomKeep)
        XCTAssertTrue(renderer(viewer).keepZoom)
        waitForTheNeighboursLines(viewer)
        let log = frameLog(viewer)
        for action in [Action.none, .zoomIn, .zoomIn, .zoomOut] {
            viewer.perform(action)
            settle(viewer)
            waitForTheNeighboursLines(viewer)
            let built = viewer.linesBuilt
            step(viewer, .next) { what in
                // Swapped in: the lines built are the new neighbours' that were none (the photo left, whose line the
                // zoom did not draw while it was on screen, and the new next-but-one), not the step's own and all three.
                XCTAssertEqual(viewer.linesBuilt - built, 2, "\(what) after \(action.id): lines built")
                XCTAssertEqual(log.last, content(viewer).line, "\(what) after \(action.id): the step's frame shows another line")
                XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, "\(what) after \(action.id)")
            }
        }
    }

    /// A label given to the photo on screen changes no count every line shows: its line drawn ahead when it was a
    /// neighbour is forgotten once the label is read, so a step back to it shows the label.
    func testAStepBackShowsALabelGivenOnScreen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        waitForTheTags(viewer)
        waitForTheNeighboursLines(viewer)
        step(viewer, .next) { _ in }   // onto img03, whose line was drawn ahead
        waitForTheNeighboursLines(viewer)
        viewer.perform(.label("red"))
        guard spin(5, until: { self.content(viewer).line.contains("Red") }) else { throw XCTSkip("no Finder tags here") }
        waitForTheTags(viewer)
        step(viewer, .next) { _ in }
        waitForTheNeighboursLines(viewer)
        step(viewer, .previous) { what in
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg", what)
            XCTAssertTrue(content(viewer).line.contains("Red"), "\(what): \(content(viewer).line)")
            XCTAssertEqual(content(viewer), viewer.builtHUDContentForTests, what)
        }
    }

    /// The tags read are forgotten past a limit, but the photo on screen's and its neighbours': a neighbour's read ahead
    /// past it leaves the stars of the photo on screen in its line.
    func testForgettingTagsKeepsThePhotoOnScreensStars() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10, width: 1600, height: 1067)
        let ops = FileOperations()
        for url in urls { try ops.setTags(FileOperations.rating(3, star: "★", in: FileOperations.tags(of: url)), of: url) }
        guard urls.allSatisfy({ !FileOperations.tags(of: $0).names.isEmpty }) else {
            throw XCTSkip("the volume keeps no Finder tags")
        }
        viewer.tagCacheLimit = 2
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        for _ in 0..<5 {
            step(viewer, .next) { _ in }
            waitForTheTags(viewer)
            waitForTheNeighboursLines(viewer)
        }
        // Its line built again: the stars are still known.
        viewer.perform(.zoomIn)
        settle(viewer)
        XCTAssertTrue(content(viewer).line.contains("★★★"), content(viewer).line)
    }

    // MARK: Gestures and animations

    /// A line that changes while a drag is held still (the button down, the pointer resting) reaches a frame: a drag
    /// draws a frame at every event, but none comes while it rests.
    func testALineChangeWhileADragIsHeldStillReachesAFrame() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        let root = try XCTUnwrap(viewer.window?.contentView as? ViewerRootView)
        let view = root.viewerView
        let log = frameLog(viewer)
        let h = hud(viewer)
        viewer.viewer(view, dragBy: .zero, phase: .began)
        viewer.viewer(view, dragBy: CGVector(dx: 5, dy: 3), phase: .changed)
        // The line is the test's own: an update of the viewer's (a late tag read on a slow runner) can replace it, and that
        // try is made again.
        var drawn = false
        for attempt in 0..<3 where !drawn {
            let line = content(viewer).line + "  ·  held \(attempt)"
            h.setContent(HUDContent(line: line))
            let shown = spin(1) { log.last == line || self.content(viewer).line != line }
            guard content(viewer).line == line else { continue }
            XCTAssertTrue(shown, "the line waited for the drag to move or end")
            drawn = true
        }
        XCTAssertTrue(drawn, "the test's line kept being replaced")
        viewer.viewer(view, dragBy: .zero, phase: .ended)
    }

    /// One mouse-wheel notch zooms at once; its zoom % is drawn off the main thread and reaches the screen about a
    /// refresh after it lands, not with the refine 90 ms later or when the wheel's 120 ms gesture ends.
    func testAWheelNotchsZoomIsDrawnBeforeTheGestureEnds() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        waitForTheTags(viewer)
        let log = frameLog(viewer)
        let root = try XCTUnwrap(viewer.window?.contentView as? ViewerRootView)
        let view = root.viewerView
        // Neither the refine nor the gesture's end comes here: a frame that shows the line is the line's own.
        renderer(viewer).settings.refineDelayMs = 60_000
        var gate: InteractionGate?
        defer { gate?.release() }
        // Its delay: the shortest of a few notches, on a machine that may be busy.
        var delay = Double.infinity
        for _ in 0..<8 where delay >= 60 {
            let before = try XCTUnwrap(shown(viewer))
            viewer.viewer(view, scrollBy: CGVector(dx: 0, dy: 1), at: CGPoint(x: view.bounds.midX, y: view.bounds.midY),
                          precise: false, modifiers: [], phase: [])
            if gate == nil {
                let made: InteractionGate = try XCTUnwrap(property(viewer, "$__lazy_storage_$_gate"))
                made.acquire()
                gate = made
            }
            let line = content(viewer).line
            XCTAssertNotEqual(line, before, "the zoom % changed")
            XCTAssertTrue(spin(1) { self.shown(viewer) == line }, "the new zoom % was not drawn")
            let landed = Trace.now()
            guard spin(1, until: { log.last == line }) else { return XCTFail("the new zoom % waited for another frame") }
            delay = min(delay, Trace.ms(since: landed))
            XCTAssertTrue(renderer(viewer).isInteracting, "the wheel's gesture ended")
        }
        XCTAssertLessThan(delay, 60, "ms from the line's landing to its frame")
    }

    private func writeGIF(_ url: URL, delay: Double, frames: Int = 4) throws -> URL {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, frames, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for i in 0..<frames {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let v = CGFloat(i) / CGFloat(frames)
            context.setFillColor(CGColor(colorSpace: space, components: [v, 1 - v, 0.5, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                                        kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// While an animation with long frames plays, a line that changes (a rating here) reaches the screen in a frame of
    /// its own, not with the animation's next frame a second later. (The display link never ticks off screen: no frame
    /// of the animation comes meanwhile.)
    func testALineChangeWhileAnAnimationPlaysIsDrawnBeforeItsNextFrame() throws {
        let gif = try writeGIF(folder.appendingPathComponent("slow.gif"), delay: 1.5)
        let viewer = try makeViewer()
        openAndWait(viewer, [gif])
        let player: () -> AnimationPlayer? = { self.property(viewer, "player") }
        if player()?.isPlaying != true { viewer.perform(.playPause) }
        guard let playing = player(), playing.isPlaying, renderer(viewer).isAnimating else { throw XCTSkip("not playing") }
        XCTAssertTrue(spin(2) { playing.deadline != nil }, "the animation's timing was not read")
        waitForTheTags(viewer)
        let log = frameLog(viewer)
        let h = hud(viewer)
        // The line is the test's own: an update of the viewer's (a late tag read on a slow runner) can replace it, and that
        // try is made again.
        var drawn = false
        for attempt in 0..<3 where !drawn {
            let line = content(viewer).line + "  ·  changed \(attempt)"
            h.setContent(HUDContent(line: line))
            // Within a second: before the animation's next frame (1.5 s), had the display link ticked.
            let shown = spin(1) { log.last == line || self.content(viewer).line != line }
            guard content(viewer).line == line else { continue }
            XCTAssertTrue(shown, "the line waited for the animation's next frame")
            drawn = true
        }
        XCTAssertTrue(drawn, "the test's line kept being replaced")
        XCTAssertTrue(playing.isPlaying)
    }

    /// Full mode names the frame on screen of a playing animation: each frame shows its own number in that frame (its
    /// details are drawn ahead), not the one of the frame before. The display link is emulated: a tick at each deadline.
    func testFullModeShowsEachPlayingFramesNumberInThatFrame() throws {
        let gif = try writeGIF(folder.appendingPathComponent("a.gif"), delay: 0.25)
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        openAndWait(viewer, [gif])
        let player: () -> AnimationPlayer? = { self.property(viewer, "player") }
        if player()?.isPlaying != true { viewer.perform(.playPause) }
        guard let playing = player(), playing.isPlaying else { throw XCTSkip("not playing") }
        let clock: AnimationClock = try XCTUnwrap(property(viewer, "animationClock"))
        func frameRow(_ rows: [HUDContent.Row]?) -> String? { rows?.first { $0.label == "Frame" }?.value }
        var last: Int? = property(viewer, "shownFrame") ?? nil
        var checked = 0
        settle(viewer)
        let deadline = giveUp(after: 8)
        while Date() < deadline, checked < 6 {
            // However long the next frame's details take to be drawn here.
            if !hud(viewer).isDrawing, let due = playing.deadline, CACurrentMediaTime() >= due - 1.0 / 120 {
                clock.onTick?(CACurrentMediaTime() + 1.0 / 120, 1.0 / 120)   // as the display link at the deadline
                let now: Int? = property(viewer, "shownFrame") ?? nil
                if let now, now != last {
                    last = now
                    checked += 1
                    // That frame was drawn in the tick: the details box on the renderer is the one it showed.
                    XCTAssertEqual(frameRow(hud(viewer).shownText.details), "\(now + 1)/4",
                                   "frame \(now + 1) was drawn with another frame's number")
                }
            }
            spin(0.004)
        }
        XCTAssertGreaterThanOrEqual(checked, 4, "the animation did not advance")
    }

    /// Frames that come late (a slow decode, a stalled display: here every 150 ms for 40 ms frames) are each 100 ms or
    /// more after the one before: full mode refreshes at each and draws the next one's details ahead, so each frame
    /// shows its own number in that frame, as frames on time do 10 times a second.
    func testFullModeShowsTheNumberOfEachFrameThatComesLate() throws {
        let gif = try writeGIF(folder.appendingPathComponent("late.gif"), delay: 0.04, frames: 24)
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        openAndWait(viewer, [gif])
        let player: () -> AnimationPlayer? = { self.property(viewer, "player") }
        if player()?.isPlaying != true { viewer.perform(.playPause) }
        guard let playing = player(), playing.isPlaying else { throw XCTSkip("not playing") }
        XCTAssertTrue(spin(3) { playing.deadline != nil }, "the animation's timing was not read")
        waitForTheTags(viewer)
        let clock: AnimationClock = try XCTUnwrap(property(viewer, "animationClock"))
        func frameRow() -> String? { hud(viewer).shownText.details?.first { $0.label == "Frame" }?.value }
        var shown: [(index: Int, row: String?)] = []
        var last: Int? = property(viewer, "shownFrame") ?? nil
        var lastTick = CACurrentMediaTime()
        let deadline = giveUp(after: 10)
        while Date() < deadline, shown.count < 8 {
            if CACurrentMediaTime() >= lastTick + 0.15 {
                // The details drawn ahead have landed (a slow runner: the frame comes later still, as late ones do).
                _ = spin(0.5) { !self.hud(viewer).isDrawing }
                let now = CACurrentMediaTime()
                lastTick = now
                clock.onTick?(now + 1.0 / 120, 1.0 / 120)   // as a display link that stalls between ticks
                let index: Int? = property(viewer, "shownFrame") ?? nil
                if let index, index != last {
                    last = index
                    shown.append((index, frameRow()))   // the details box the tick's frame drew
                }
            }
            spin(0.002)
        }
        XCTAssertEqual(shown.count, 8, "the animation did not advance")
        // The first frame late came after details drawn ahead for frames on time; from the next one on, each shows its own.
        for (index, row) in shown.dropFirst() {
            XCTAssertEqual(row, "\(index + 1)/24", "frame \(index + 1) was drawn with another frame's number")
        }
    }

    /// Full mode with the info hidden (`hud_hide`) builds no details while an animation plays (nothing would show them),
    /// and the first frame after the info shows again names itself.
    func testHiddenInfoBuildsNoDetailsWhileAnAnimationPlays() throws {
        let gif = try writeGIF(folder.appendingPathComponent("b.gif"), delay: 0.25)
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        openAndWait(viewer, [gif])
        let player: () -> AnimationPlayer? = { self.property(viewer, "player") }
        if player()?.isPlaying != true { viewer.perform(.playPause) }
        guard let playing = player(), playing.isPlaying else { throw XCTSkip("not playing") }
        XCTAssertTrue(spin(3) { playing.deadline != nil }, "the animation's timing was not read")
        waitForTheTags(viewer)
        let clock: AnimationClock = try XCTUnwrap(property(viewer, "animationClock"))
        var last: Int? = property(viewer, "shownFrame") ?? nil
        /// Ticks at each deadline (the display link emulated) until `count` more frames have shown.
        func play(_ count: Int, line: UInt = #line) {
            var frames = 0
            let deadline = giveUp(after: 5)
            while Date() < deadline, frames < count {
                if let due = playing.deadline, CACurrentMediaTime() >= due - 1.0 / 120 {
                    clock.onTick?(CACurrentMediaTime() + 1.0 / 120, 1.0 / 120)
                    let now: Int? = property(viewer, "shownFrame") ?? nil
                    if now != last {
                        last = now
                        frames += 1
                    }
                }
                spin(0.004)
            }
            XCTAssertEqual(frames, count, "the animation did not advance", line: line)
        }
        func frameRow() -> String? { content(viewer).details.first { $0.label == "Frame" }?.value }
        play(2)
        viewer.perform(.hudHide)
        let updates: Int = try XCTUnwrap(property(viewer, "hudUpdates"))
        // Two frames (of four): the frame after them is not the one shown last with the info.
        play(2)
        XCTAssertEqual(property(viewer, "hudUpdates") as Int?, updates, "details built while the info was hidden")
        viewer.perform(.hudHide)
        play(1)
        XCTAssertEqual(frameRow(), "\((last ?? -1) + 1)/4", "the first frame after the info shows again names another")
    }

    /// Full mode shown again (`hud_hide`) while an animation plays names the frame on screen at once, before the next
    /// animation frame, and never shows the number of the frame it was hidden on meanwhile (nothing was built while it
    /// was hidden). The display link is emulated: a tick at each deadline, none after the info shows again.
    func testShowingTheInfoAgainNamesTheFrameOnScreen() throws {
        let gif = try writeGIF(folder.appendingPathComponent("c.gif"), delay: 0.25)
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        openAndWait(viewer, [gif])
        let player: () -> AnimationPlayer? = { self.property(viewer, "player") }
        if player()?.isPlaying != true { viewer.perform(.playPause) }
        guard let playing = player(), playing.isPlaying else { throw XCTSkip("not playing") }
        XCTAssertTrue(spin(3) { playing.deadline != nil }, "the animation's timing was not read")
        waitForTheTags(viewer)
        let clock: AnimationClock = try XCTUnwrap(property(viewer, "animationClock"))
        var last: Int? = property(viewer, "shownFrame") ?? nil
        func play(_ count: Int, line: UInt = #line) {
            var frames = 0
            let deadline = giveUp(after: 5)
            while Date() < deadline, frames < count {
                if let due = playing.deadline, CACurrentMediaTime() >= due - 1.0 / 120 {
                    clock.onTick?(CACurrentMediaTime() + 1.0 / 120, 1.0 / 120)
                    let now: Int? = property(viewer, "shownFrame") ?? nil
                    if now != last {
                        last = now
                        frames += 1
                    }
                }
                spin(0.004)
            }
            XCTAssertEqual(frames, count, "the animation did not advance", line: line)
        }
        func frameRow(_ rows: [HUDContent.Row]?) -> String? { rows?.first { $0.label == "Frame" }?.value }
        play(1)
        _ = settle(viewer)
        viewer.perform(.hudHide)
        // Two frames (of four) while hidden: the frame on screen is not the one the info was hidden on.
        play(2)
        let onScreen = try XCTUnwrap(property(viewer, "shownFrame") as Int?)
        let right = "\(onScreen + 1)/4"
        viewer.perform(.hudHide)
        XCTAssertEqual(frameRow(content(viewer).details), right, "the details were not built for the frame on screen")
        XCTAssertTrue([nil, right].contains(frameRow(hud(viewer).shownText.details)), "the older frame's number showed")
        XCTAssertTrue(spin(2) { frameRow(self.hud(viewer).shownText.details) == right },
                      "the frame on screen's number did not show before the next animation frame")
        XCTAssertEqual(property(viewer, "shownFrame") as Int?, onScreen, "the animation moved on: the check says nothing")
    }
}
