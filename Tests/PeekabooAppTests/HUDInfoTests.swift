import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The info line in the viewer (#147): drawn in the frame, the neighbours' lines ahead of time. A step to the next or
/// the previous photo shows its line in the same frame; a line not drawn ahead (a jump, a mark, a zoom, a filter, a
/// resize) keeps the one shown until it is drawn, a frame or two later; the modes show and hide it at once.
final class HUDInfoTests: ViewerTestCase {
    private func content(_ viewer: ViewerWindowController) -> HUDContent { property(hud(viewer), "content") ?? HUDContent() }

    /// The line the frame shows and its overlay box on the renderer.
    private func shown(_ viewer: ViewerWindowController) -> String? { hud(viewer).shownText.line }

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

    /// Until the neighbours' lines are drawn ahead: a while for their decodes to land, then the HUD's drawing.
    private func waitForTheNeighboursLines(_ viewer: ViewerWindowController) {
        spin(0.4)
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
        // The viewer's frame is saved under its autosave name: this size must not become the next tests' windows'.
        window.setFrameAutosaveName("")
        let size = try XCTUnwrap(window.contentView?.bounds.size)
        defer { window.setContentSize(size) }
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
}
