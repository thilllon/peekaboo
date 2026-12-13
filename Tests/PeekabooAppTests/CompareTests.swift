import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Compare mode (#104) on a headless viewer: 2 or 4 consecutive photos side by side, the selected pane the photo on
/// screen, zoom and pan locked across the panes, marks on the selected photo, and the single view again after it.
final class CompareTests: ViewerTestCase {
    private func panes(_ viewer: ViewerWindowController, line: UInt = #line) throws -> ComparePanes {
        try XCTUnwrap(viewer.comparePanesForTests, "compare mode is off", line: line)
    }

    private func names(_ panes: ComparePanes) -> [String] { panes.panes.map { $0.file?.name ?? "-" } }

    /// Every pane shows a sharp tier of its photo.
    private func allSharp(_ panes: ComparePanes) -> Bool {
        panes.panes.allSatisfy { pane in pane.renderer.image.map { $0.tier >= .screen && !$0.isApproximate } ?? false }
    }

    private func current(_ viewer: ViewerWindowController) -> String? { viewer.pipeline.currentFile?.name }

    /// The panes show the photo on screen and the ones after it; the arrows move the selection, and past the last or
    /// the first pane the panes move on by one, a photo that stays in view keeping its renderer. Each pane gets its
    /// photo's sharp tier, the compared photos are pinned in the pipeline, and the single view's renderer draws nothing
    /// meanwhile. Esc goes back to the single view of the selected photo, before it would close the window.
    func testThePanesShowConsecutivePhotosAndFollowTheSelection() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[2]])
        let main = renderer(viewer)
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertEqual(viewer.menuState(for: .compare(2)), .on)
        XCTAssertEqual(viewer.menuState(for: .compare(4)), .off)
        XCTAssertEqual(names(compare), ["img02.jpg", "img03.jpg"])
        XCTAssertEqual(compare.selected, 0)
        XCTAssertTrue(spin(10) { self.allSharp(compare) }, "both panes sharp")
        XCTAssertEqual(Set(viewer.pipeline.pinnedFiles.map(\.name)), ["img02.jpg", "img03.jpg"])
        XCTAssertFalse(compare.renderers.contains { $0 === main })

        viewer.perform(.next)
        XCTAssertEqual(names(compare), ["img02.jpg", "img03.jpg"], "within the panes: the selection moves")
        XCTAssertEqual(compare.selected, 1)
        XCTAssertEqual(current(viewer), "img03.jpg")
        let third = compare.panes[1].renderer
        viewer.perform(.next)
        XCTAssertEqual(names(compare), ["img03.jpg", "img04.jpg"], "past the last pane: the panes move on by one")
        XCTAssertEqual(compare.selected, 1)
        XCTAssertTrue(compare.panes[0].renderer === third, "img03 keeps its renderer, moved to the first pane")
        XCTAssertTrue(spin(10) { self.allSharp(compare) })
        viewer.perform(.last)
        XCTAssertEqual(names(compare), ["img04.jpg", "img05.jpg"])
        XCTAssertEqual(compare.selected, 1)
        viewer.perform(.first)
        XCTAssertEqual(names(compare), ["img00.jpg", "img01.jpg"])
        XCTAssertEqual(compare.selected, 0)
        XCTAssertTrue(spin(10) { self.allSharp(compare) })

        viewer.perform(.escape)
        XCTAssertNil(viewer.comparePanesForTests)
        XCTAssertEqual(viewer.menuState(for: .compare(2)), .off)
        XCTAssertTrue(viewer.window?.isVisible == true, "Esc left compare mode, not the window")
        XCTAssertEqual(viewer.displayedFile?.name, "img00.jpg")
        XCTAssertTrue(main.image != nil && main.image?.pixels === viewer.pipeline.best(for: viewer.pipeline.currentFile!)?.pixels)
        XCTAssertEqual(viewer.pipeline.pinnedFiles.map(\.name), ["img00.jpg"])
    }

    /// Four panes in two rows: opened on the last photos, they end with the last one, the photo on screen selected; the
    /// other key goes to two panes, and the same key again to the single view.
    func testFourPanesEndWithTheLastPhoto() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[4]])
        viewer.perform(.compare(4))
        let four = try panes(viewer)
        XCTAssertEqual(names(four), ["img02.jpg", "img03.jpg", "img04.jpg", "img05.jpg"])
        XCTAssertEqual(four.selected, 2)
        XCTAssertTrue(spin(10) { self.allSharp(four) }, "four panes sharp")
        XCTAssertEqual(Set(viewer.pipeline.pinnedFiles.map(\.name)), Set(names(four)))
        viewer.perform(.compare(2))
        let two = try panes(viewer)
        XCTAssertEqual(two.count, 2)
        XCTAssertEqual(names(two), ["img04.jpg", "img05.jpg"])
        viewer.perform(.compare(2))
        XCTAssertNil(viewer.comparePanesForTests)
        XCTAssertEqual(current(viewer), "img04.jpg")
    }

    /// Zoom and pan are locked: a zoom key, a drag and a wheel zoom on the selected pane show in every pane (the same
    /// zoom, the same point of each picture at the centre), also after the selection moves; the single view after it
    /// shows the photo at that zoom and pan.
    func testZoomAndPanAreLockedAcrossThePanes() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4, width: 2400, height: 1600)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(10) { self.allSharp(compare) })
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.perform(.zoomActual)
        XCTAssertEqual(compare.panes.map(\.renderer.zoomMode), [.scale(1), .scale(1)])
        viewer.viewer(view, dragBy: .zero, phase: .began)
        viewer.viewer(view, dragBy: CGVector(dx: 40, dy: 25), phase: .changed)
        XCTAssertTrue(compare.panes[1].renderer.isInteracting, "the other pane takes the gesture")
        viewer.viewer(view, dragBy: .zero, phase: .ended)
        XCTAssertTrue(compare.panes[0].renderer.sharedView.matches(compare.panes[1].renderer.sharedView))
        XCTAssertNotEqual(compare.panes[1].renderer.sharedView.zoomMode, .fit)
        let point = CGPoint(x: compare.paneSize.width * 1.5, y: compare.paneSize.height / 3)   // in the second pane
        viewer.viewer(view, scrollBy: CGVector(dx: 0, dy: 3), at: point, precise: false, modifiers: [], phase: [])
        XCTAssertTrue(compare.panes[0].renderer.sharedView.matches(compare.panes[1].renderer.sharedView))
        let zoomed = compare.selectedRenderer.sharedView
        viewer.perform(.next)
        XCTAssertEqual(compare.selected, 1)
        XCTAssertTrue(compare.selectedRenderer.sharedView.matches(zoomed), "the zoom stays with the selection")
        viewer.perform(.next)   // the panes move on: the photo coming in takes the zoom too
        XCTAssertEqual(names(compare), ["img01.jpg", "img02.jpg"])
        XCTAssertTrue(compare.panes[1].renderer.sharedView.matches(zoomed))
        viewer.perform(.escape)
        XCTAssertTrue(renderer(viewer).sharedView.matches(zoomed), "the single view keeps the zoom and pan")
    }

    /// Ratings, labels and flags go to the selected pane's photo: the one the arrows or a click selected, never the
    /// others on screen.
    func testMarksApplyToTheSelectedPane() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        viewer.perform(.next)
        viewer.perform(.rate(3))
        viewer.perform(.flag("pick"))
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.viewer(view, mouseDownAt: CGPoint(x: 10, y: compare.paneSize.height / 2))   // the first pane
        XCTAssertEqual(compare.selected, 0)
        XCTAssertEqual(current(viewer), "img00.jpg")
        viewer.perform(.flag("reject"))
        func marks(_ url: URL) -> CullMarks { FileOperations.marks(of: [FileOperations.imageFile(at: url)], star: "★")[0] }
        guard marks(urls[1]) != CullMarks() else { throw XCTSkip("volume does not store Finder tags") }
        XCTAssertEqual(marks(urls[1]), CullMarks(pick: true, rating: 3))
        XCTAssertEqual(marks(urls[0]), CullMarks(reject: true))
        XCTAssertEqual(marks(urls[2]), CullMarks())
        // A click on the selected pane, or in the gap between the panes, selects nothing else.
        viewer.viewer(view, mouseDownAt: CGPoint(x: compare.paneSize.width + ComparePanes.gap / 2, y: 20))
        XCTAssertEqual(current(viewer), "img00.jpg")
    }

    /// Zoomed in beyond what the screen tiers hold, every pane gets its photo's full tier: the current photo's as in the
    /// single view, the other pane's through the pipeline's compared full tiers.
    func testZoomingInDecodesEveryPanesFullTier() throws {
        let viewer = try makeViewer()
        // Twice the screen tier and more: a hardware JPEG decode at half size covers the screen tier, which is then less
        // than the full resolution.
        let side = 2 * max(ViewerWindowController.largestScreenLongSide(), 1024) + 400
        let urls = (0..<2).map {
            writeImage(folder.appendingPathComponent(String(format: "big%02d.jpg", $0)), width: side, height: side * 2 / 3,
                       gray: 0.2 + 0.2 * CGFloat($0))
        }
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(15) { self.allSharp(compare) })
        XCTAssertTrue(compare.panes.allSatisfy { $0.renderer.image?.tier == .screen }, "fit: the screen tiers")
        viewer.perform(.zoomSet(2))
        XCTAssertTrue(spin(20) { compare.panes.allSatisfy { $0.renderer.image?.tier == .full } }, "every pane's full tier")
        XCTAssertEqual(compare.panes.map(\.renderer.zoomMode), [.scale(2), .scale(2)])
    }

    /// The layout: two panes side by side, or one above the other in a view taller than wide; four in two rows of two;
    /// whole points, `gap` apart. A point maps to its pane and the point in it; a gap to none.
    func testThePaneLayout() {
        let wide = ComparePanes.frames(count: 2, in: CGSize(width: 1001, height: 700))
        XCTAssertEqual(wide, [CGRect(x: 0, y: 0, width: 499, height: 700), CGRect(x: 501, y: 0, width: 499, height: 700)])
        let tall = ComparePanes.frames(count: 2, in: CGSize(width: 600, height: 900))
        XCTAssertEqual(tall, [CGRect(x: 0, y: 0, width: 600, height: 449), CGRect(x: 0, y: 451, width: 600, height: 449)])
        let four = ComparePanes.frames(count: 4, in: CGSize(width: 1000, height: 800))
        XCTAssertEqual(four.map(\.origin), [CGPoint(x: 0, y: 0), CGPoint(x: 501, y: 0), CGPoint(x: 0, y: 401), CGPoint(x: 501, y: 401)])
        XCTAssertTrue(four.allSatisfy { $0.size == CGSize(width: 499, height: 399) })
        XCTAssertEqual(ComparePanes.first(for: 0, from: 0, panes: 2, files: 10), 0)
        XCTAssertEqual(ComparePanes.first(for: 1, from: 0, panes: 2, files: 10), 0, "in view: the panes stay")
        XCTAssertEqual(ComparePanes.first(for: 2, from: 0, panes: 2, files: 10), 1, "one past: on by one")
        XCTAssertEqual(ComparePanes.first(for: 7, from: 1, panes: 4, files: 10), 4, "a jump: just far enough")
        XCTAssertEqual(ComparePanes.first(for: 3, from: 4, panes: 4, files: 10), 3, "back past the first pane")
        XCTAssertEqual(ComparePanes.first(for: 9, from: 9, panes: 4, files: 10), 6, "never past the end")
        XCTAssertEqual(ComparePanes.first(for: 1, from: 0, panes: 4, files: 3), 0, "fewer photos than panes")
    }
}
