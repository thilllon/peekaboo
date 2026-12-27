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

    /// Photos that leave the folder or come into it elsewhere move no pane; the photo on screen keeps its pane
    /// when another one's leaves.
    func testThePanesStayWhenTheFolderChangesElsewhere() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        openAndWait(viewer, [urls[3]])
        viewer.perform(.compare(2))
        viewer.perform(.next)
        let compare = try panes(viewer)
        XCTAssertEqual(names(compare), ["img03.jpg", "img04.jpg"])
        spin(1)
        func change(_ count: Int, _ expected: [String], line: UInt = #line, _ act: () throws -> Void) rethrows {
            try act()
            viewer.rescanFolder()
            XCTAssertTrue(spin(20) { viewer.pipeline.files.count == count }, line: line)
            XCTAssertEqual(names(compare), expected, line: line)
            XCTAssertEqual(compare.selected, 1, line: line)
            XCTAssertEqual(current(viewer), "img04.jpg", line: line)
        }
        try change(7, ["img03.jpg", "img04.jpg"]) { try FileManager.default.removeItem(at: urls[0]) }
        change(8, ["img03.jpg", "img04.jpg"]) { writeImage(folder.appendingPathComponent("img015.jpg"), width: 600, height: 400, gray: 0.5) }
        try change(7, ["img02.jpg", "img04.jpg"]) { try FileManager.default.removeItem(at: urls[3]) }
        try change(6, ["img02.jpg", "img04.jpg"]) { try FileManager.default.removeItem(at: urls[5]) }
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

    /// The HUD line (and full mode's details) is drawn at the selected pane's bottom-left corner, inside its drawable,
    /// whichever pane is selected: side by side, one above the other and in two rows.
    func testTheHUDLineIsDrawnInTheSelectedPane() throws {
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\n")
        let urls = writeSequence(4, width: 1200, height: 800)
        openAndWait(viewer, [urls[0]])
        let window = try XCTUnwrap(viewer.window)
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        for (count, size) in [(2, NSSize(width: 1100, height: 700)), (2, NSSize(width: 640, height: 900)),
                              (4, NSSize(width: 1100, height: 800))] {
            window.setContentSize(size)
            viewer.perform(.first)
            viewer.perform(.compare(count))
            let compare = try panes(viewer)
            let scale = window.backingScaleFactor
            let frames = ComparePanes.frames(count: count, in: view.bounds.size)
            for k in 0..<count {
                let what = "\(count) panes in \(size), pane \(k)"
                if k > 0 { viewer.perform(.next) }
                XCTAssertEqual(compare.selected, k, what)
                let r = compare.selectedRenderer
                XCTAssertTrue(spin(10) {
                    viewer.redraw()
                    return r.overlay.count == 2 + 4 && !hud(viewer).isDrawing
                }, "\(what): no line (and the selection's four edges)")
                let pane = CGRect(origin: .zero, size: CGSize(width: frames[k].width * scale, height: frames[k].height * scale))
                for box in r.overlay {
                    XCTAssertTrue(pane.contains(box.rect), "\(what): \(box.rect) outside \(pane)")
                }
                let edges = r.overlay.suffix(4).map(\.rect)
                XCTAssertEqual(edges.reduce(CGRect.null) { $0.union($1) }, pane, "\(what): the selection along the pane's edges")
                let line = try XCTUnwrap(r.overlay.first)
                XCTAssertEqual(line.rect.maxY, pane.maxY - 12 * scale, accuracy: 0.5, "\(what): at the bottom, 12 points in")
                XCTAssertEqual(line.rect.minX, 12 * scale, accuracy: 0.5, "\(what): at the left, 12 points in")
                for other in compare.panes where other.renderer !== r { XCTAssertTrue(other.renderer.overlay.isEmpty, what) }
            }
            viewer.perform(.escape)
            XCTAssertNil(viewer.comparePanesForTests)
        }
    }

    /// Zoomed in and panned, a jump to a photo that has no pixels yet keeps the shared view when its pixels land: the
    /// selected pane (the one the others follow) does not snap to the picture's top-left corner.
    func testAJumpToAnUndecodedPhotoKeepsTheZoomAndPan() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(30, width: 2400, height: 1600)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(10) { self.allSharp(compare) })
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.perform(.zoomActual)
        viewer.viewer(view, dragBy: .zero, phase: .began)
        viewer.viewer(view, dragBy: CGVector(dx: -120, dy: 60), phase: .changed)
        viewer.viewer(view, dragBy: .zero, phase: .ended)
        let before = compare.selectedRenderer.sharedView
        XCTAssertEqual(before.zoomMode, .scale(1))
        XCTAssertGreaterThan(abs(before.relativeCenter.x - 0.5), 0.01, "panned off the centre")
        viewer.perform(.last)
        XCTAssertEqual(names(compare), ["img28.jpg", "img29.jpg"])
        XCTAssertNil(compare.selectedRenderer.image, "the photo jumped to has no pixels yet")
        XCTAssertTrue(spin(15) { self.allSharp(compare) }, "both panes sharp")
        viewer.redraw()
        for pane in compare.panes {
            XCTAssertTrue(pane.renderer.sharedView.matches(before, tolerance: 1e-6),
                          "\(pane.file?.name ?? "-"): \(pane.renderer.sharedView) after \(before)")
        }
    }

    /// The photo's rotation and flips go with it into its pane and back to the single view, also onto another photo's
    /// pane the selection moved to; the other panes keep their own.
    func testRotationAndFlipsCarryBetweenTheSingleViewAndThePane() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.rotateClockwise)
        viewer.perform(.flipHorizontal)
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertEqual(compare.selectedRenderer.quarterTurns, 1)
        XCTAssertTrue(compare.selectedRenderer.flippedHorizontally)
        XCTAssertEqual(compare.panes[1].renderer.quarterTurns, 0, "the other pane keeps its own")
        viewer.perform(.rotateClockwise)
        viewer.perform(.escape)
        let main = renderer(viewer)
        XCTAssertEqual(main.quarterTurns, 2, "the turn made in the pane")
        XCTAssertTrue(main.flippedHorizontally)
        viewer.perform(.compare(2))
        viewer.perform(.next)
        viewer.perform(.flipVertical)
        viewer.perform(.escape)
        XCTAssertEqual(current(viewer), "img01.jpg")
        XCTAssertEqual(main.quarterTurns, 0)
        XCTAssertFalse(main.flippedHorizontally)
        XCTAssertTrue(main.flippedVertically, "the selected pane's flip, on its photo")
    }

    /// A pan key moves by the pane's share of the view, not the whole view's (each pane follows the selected one).
    func testPanKeysUseThePaneSize() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[0]])
        let motion: MotionDriver = try XCTUnwrap(property(viewer, "$__lazy_storage_$_motion"))
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        XCTAssertEqual(motion.viewport(), view.bounds.size)
        viewer.perform(.compare(4))
        let compare = try panes(viewer)
        XCTAssertEqual(motion.viewport(), compare.paneSize)
        viewer.perform(.escape)
        XCTAssertEqual(motion.viewport(), view.bounds.size)
    }

    /// A pane whose photo cannot be decoded says so; it goes when the pane shows another photo.
    func testAPaneWhosePhotoFailedSaysSo() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        try Data("not a jpeg".utf8).write(to: urls[1])
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(10) { compare.panes[1].showsFailure }, "the damaged photo's pane says why")
        XCTAssertFalse(compare.panes[0].showsFailure)
        viewer.perform(.last)
        XCTAssertEqual(names(compare), ["img02.jpg", "img03.jpg"])
        XCTAssertFalse(compare.panes.contains { $0.showsFailure })
    }

    /// Another app saves the photo of a pane that is not the selected one: its new contents show, at their own size, and once
    /// it is no picture any more the pane says so. The other panes and the selection stay as they are (#230).
    func testAPhotoSavedAgainShowsInItsPane() throws {
        let viewer = try makeViewer()
        for count in [2, 4] {
            let urls = writeSequence(4, in: folder.appendingPathComponent("\(count)"))
            openAndWait(viewer, [urls[0]])
            viewer.perform(.compare(count))
            let compare = try panes(viewer)
            XCTAssertTrue(spin(10) { self.allSharp(compare) })
            let others = compare.panes.enumerated().filter { $0.offset != 1 }.map { $0.element.renderer.image?.pixels }

            atomicallyReplace(urls[1], width: 900, height: 900, gray: 0.95, type: .jpeg)
            XCTAssertTrue(spin(10) { compare.panes[1].renderer.image.map { $0.pixels.width == $0.pixels.height && $0.tier >= .screen } ?? false },
                          "\(count) panes: the old picture stayed")
            XCTAssertEqual(names(compare), urls.prefix(count).map(\.lastPathComponent))
            XCTAssertEqual(compare.selected, 0)
            for (old, pane) in zip(others, compare.panes.enumerated().filter { $0.offset != 1 }.map(\.element)) {
                XCTAssertTrue(pane.renderer.image?.pixels === old, "\(count) panes: \(pane.file?.name ?? "-") was shown anew")
            }

            let bad = folder.appendingPathComponent("\(count)/.bad")
            try Data("not a jpeg".utf8).write(to: bad)
            XCTAssertEqual(rename(bad.path, urls[1].path), 0)
            XCTAssertTrue(spin(10) { compare.panes[1].showsFailure && compare.panes[1].renderer.image == nil }, "\(count) panes")
            viewer.perform(.escape)
        }
    }

    /// Another app writes into the file of the next photo, and the user goes there, or compare mode puts it in a pane, before
    /// it is quiet: the picture it had shows, and then the new one, though that is of the same tier.
    func testAPhotoGoneToWhileItIsSavedShowsItsNewContents() throws {
        let viewer = try makeViewer()
        var config = viewer.pipeline.config
        config.tuning.settleMs = 60_000  // looked at all along
        config.tuning.recheckMs = 40
        config.tuning.quietMs = 1500
        config.tuning.fullMaxCostMs = 0  // as for a large photo: a full tier would hide it
        viewer.pipeline.updateConfig(config)
        for (name, action) in [("step", Action.next), ("compare", .compare(2))] {
            let urls = writeSequence(3, in: folder.appendingPathComponent(name))
            openAndWait(viewer, [urls[0]])
            XCTAssertTrue(spin(10) { (viewer.pipeline.best(for: viewer.pipeline.files[1])?.tier ?? .preview) >= .screen }, name)
            let new = try Data(contentsOf: writeImage(root.appendingPathComponent("\(name).jpg"), width: 900, height: 900, gray: 0.95))
            let file = try FileHandle(forWritingTo: urls[1])
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: new)
            try file.close()
            spin(0.3)
            viewer.perform(action)
            XCTAssertTrue(spin(10) {
                let shown = action == .next ? self.renderer(viewer).image : viewer.comparePanesForTests?.panes[1].renderer.image
                return shown.map { $0.pixels.width == $0.pixels.height && $0.tier >= .screen } ?? false
            }, "\(name): the old picture stayed")
        }
        viewer.perform(.escape)
    }

    /// Four panes settling at once (entering, a zoom settling, a resize) make at most `Renderer.canvasesPerFrame`
    /// canvases in a frame, the selected pane's first; the others draw the gesture path, and their canvases come in the
    /// frame after. Two panes make both at once.
    func testFourPanesSpreadTheirCanvasesOverTwoFrames() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6, width: 2400, height: 1600)
        openAndWait(viewer, [urls[1]])
        for count in [4, 2] {
            viewer.perform(.compare(count))
            let compare = try panes(viewer)
            XCTAssertTrue(spin(10) { self.allSharp(compare) })
            XCTAssertTrue(spin(5) { !compare.renderers.contains(where: \.deferredRaster) })
            viewer.perform(.next)
            spin(0.2)
            // Only a frame that every pane drew counts, with its canvas or without it for the limit's sake: on a slow machine
            // a pane may get no drawable in time, or draw the gesture path while its photo's pyramid level is still made.
            XCTAssertTrue(spin(10) {
                let before = compare.renderers.map(\.frames)
                for r in compare.renderers { r.discardCanvas() }
                viewer.redraw()
                return zip(compare.renderers, before).allSatisfy {
                    $0.frames > $1 && ($0.lastFrameRasterised || $0.deferredRaster)
                }
            }, "\(count) panes: no frame")
            let rasterised = compare.renderers.filter(\.lastFrameRasterised)
            XCTAssertEqual(rasterised.count, min(count, Renderer.canvasesPerFrame), "\(count) panes")
            XCTAssertTrue(compare.selectedRenderer.lastFrameRasterised, "the selected pane's canvas first")
            let held = compare.renderers.filter(\.deferredRaster)
            XCTAssertEqual(held.count, count - rasterised.count)
            if !held.isEmpty {
                XCTAssertTrue(spin(2) { held.allSatisfy { $0.lastFrameRasterised } }, "the held-back canvases in a later frame")
                XCTAssertFalse(compare.renderers.contains(where: \.deferredRaster))
            }
            viewer.perform(.escape)
        }
    }

    /// The photos a slide by one brings in are prepared ahead, off the main thread, in the pane renderer that takes
    /// them: the step that slides shows a GPU image made before it, as a step of the single view shows a prepared
    /// neighbour.
    func testTheIncomingPhotosArePreparedInTheirPanes() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[2]])
        viewer.perform(.compare(2))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(10) { self.allSharp(compare) })
        let files = viewer.pipeline.files
        func sharp(_ i: Int) -> DecodedImage? { viewer.pipeline.best(for: files[i]).flatMap { $0.tier == .preview ? nil : $0 } }
        let first = compare.panes[0].renderer, last = compare.panes[1].renderer
        XCTAssertTrue(spin(10) {
            sharp(4).map(first.isPrepared) == true && sharp(1).map(last.isPrepared) == true
        }, "img04 in the first pane's renderer, img01 in the last one's")
        let next = try XCTUnwrap(sharp(4))
        viewer.perform(.next)
        viewer.perform(.next)   // past the last pane: img04 comes in
        XCTAssertEqual(names(compare), ["img03.jpg", "img04.jpg"])
        XCTAssertTrue(compare.panes[1].renderer === first, "the renderer that prepared it shows it")
        XCTAssertTrue(first.image?.pixels === next.pixels)
    }

    /// A step draws only the panes whose picture changed: the selected one and the one it left (the HUD line moves),
    /// a photo coming in; a pane that keeps its photo, or only moves, keeps its last frame on screen. A zoom draws them
    /// all.
    func testAStepDrawsOnlyThePanesThatChanged() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(4))
        let compare = try panes(viewer)
        XCTAssertTrue(spin(10) { self.allSharp(compare) })
        spin(0.3)
        func counts() -> [Int] { compare.panes.map(\.renderer.frames) }
        var before = counts()
        viewer.perform(.next)   // pane 0 → pane 1
        var drawn = zip(counts(), before).map { $0 - $1 }
        XCTAssertGreaterThan(drawn[0], 0, "the pane left: its HUD line goes")
        XCTAssertGreaterThan(drawn[1], 0, "the selected pane")
        XCTAssertEqual(drawn[2], 0, "unchanged")
        XCTAssertEqual(drawn[3], 0, "unchanged")
        viewer.perform(.next)
        viewer.perform(.next)
        spin(0.3)
        let shown = compare.panes.map(\.renderer)
        before = counts()
        viewer.perform(.next)   // past the last pane: img04 comes in, the others move
        XCTAssertEqual(names(compare), ["img01.jpg", "img02.jpg", "img03.jpg", "img04.jpg"])
        drawn = compare.panes.map { pane in pane.renderer.frames - before[shown.firstIndex { $0 === pane.renderer }!] }
        XCTAssertEqual(drawn[0], 0, "moved only")
        XCTAssertEqual(drawn[1], 0, "moved only")
        XCTAssertGreaterThan(drawn[2], 0, "the pane left")
        XCTAssertGreaterThan(drawn[3], 0, "the photo come in, selected")
        spin(0.3)
        before = counts()
        viewer.perform(.zoomIn)
        XCTAssertTrue(zip(counts(), before).allSatisfy { $0 > $1 }, "a zoom draws every pane")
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
