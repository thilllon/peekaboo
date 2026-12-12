import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

final class ZoomTests: ViewerTestCase {
    /// `zoom.set` accepts any positive finite factor: huge ones are clamped like zoom steps and labelled without
    /// trapping (help overlay, menu, HUD).
    func testHugeZoomFactorsAreClampedAndLabelled() throws {
        XCTAssertEqual(KeyLabels.title(.zoomSet(2)), "Zoom 200%")
        XCTAssertTrue(KeyLabels.title(.zoomSet(1e17)).hasPrefix("Zoom "))
        let viewer = try makeViewer(toml: "[keys]\n\"z\" = \"zoom.set:1e17\"\n")
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 1200, height: 800, gray: 0.4)])
        viewer.perform(.help)
        viewer.perform(.zoomSet(1e17))
        XCTAssertEqual(renderer(viewer).effectiveScale, ViewerWindowController.maximumZoom)
        viewer.perform(.help)
    }

    /// A drag moves the window where it has nothing to pan (#72): an empty window, an image at fit, and always the
    /// title-bar strip; zoomed in, it pans the image; in full screen it never moves the window.
    func testDragMovesTheWindowWhereThereIsNothingToPan() throws {
        let viewer = try makeViewer()
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let middle = CGPoint(x: 400, y: 400), titleBar = CGPoint(x: 400, y: 5)
        XCTAssertTrue(viewer.viewer(view, dragMovesWindowAt: middle), "empty window")
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 1200, height: 800, gray: 0.4)])
        XCTAssertTrue(viewer.viewer(view, dragMovesWindowAt: middle), "image at fit")
        viewer.perform(.zoomSet(4))
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
        XCTAssertFalse(viewer.viewer(view, dragMovesWindowAt: middle), "zoomed in: the drag pans")
        XCTAssertTrue(viewer.viewer(view, dragMovesWindowAt: titleBar), "the title-bar strip still moves the window")
        viewer.perform(.fullscreen)
        XCTAssertFalse(viewer.viewer(view, dragMovesWindowAt: titleBar), "full screen")
        XCTAssertFalse(viewer.viewer(view, dragMovesWindowAt: middle), "full screen")
        viewer.perform(.fullscreen)
    }
}

/// 100 % while held (`zoom.hold`, #110): `` ` `` or a ⌘-click shows the photo at 100 % around the pointer, and letting
/// go shows it as before, zoom and pan.
final class ZoomHoldTests: ViewerTestCase {
    private func key(_ viewer: ViewerWindowController, _ type: NSEvent.EventType, code: Int = kVK_ANSI_Grave,
                     characters: String = "`", isRepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: viewer.window?.windowNumber ?? 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: UInt16(code))!
    }

    private func center(_ renderer: Renderer) -> SIMD2<Double> { property(renderer, "center")! }

    /// Held from fit, and from 200 % panned to a corner: 100 % while the key is down (its auto-repeats change nothing,
    /// another key's key-up neither), then exactly the zoom and pan from before.
    func testHoldingTheKeyShowsActualSizeUntilItIsLetGo() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 4000, height: 3000, gray: 0.4)])
        let renderer = renderer(viewer)
        for zoomed in [false, true] {
            if zoomed {
                viewer.perform(.zoomSet(2))
                renderer.pan(by: CGVector(dx: 1e7, dy: 1e7))
            }
            let before = renderer.viewState
            XCTAssertTrue(viewer.handleKey(key(viewer, .keyDown)))
            XCTAssertEqual(renderer.zoomMode, .scale(1))
            XCTAssertTrue(viewer.handleKey(key(viewer, .keyDown, isRepeat: true)))
            XCTAssertEqual(renderer.zoomMode, .scale(1), "an auto-repeat")
            XCTAssertFalse(viewer.handleKeyUp(key(viewer, .keyUp, code: kVK_ANSI_A, characters: "a")))
            XCTAssertEqual(renderer.zoomMode, .scale(1), "another key's key-up")
            XCTAssertTrue(viewer.handleKeyUp(key(viewer, .keyUp)))
            XCTAssertEqual(renderer.viewState, before, "zoomed \(zoomed)")
            XCTAssertFalse(viewer.handleKeyUp(key(viewer, .keyUp)), "once")
        }
        // The window losing the key status ends it too: the key-up goes elsewhere.
        viewer.perform(.zoomFit)
        XCTAssertTrue(viewer.handleKey(key(viewer, .keyDown)))
        viewer.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: viewer.window))
        XCTAssertEqual(renderer.zoomMode, .fit)
        // Run from a menu (no key held): 100 %, and back when run again.
        viewer.perform(.zoomHold)
        XCTAssertEqual(renderer.zoomMode, .scale(1))
        viewer.perform(.zoomHold)
        XCTAssertEqual(renderer.zoomMode, .fit)
    }

    /// A ⌘-click holds 100 % around the pointer, the image point under it staying put, until the button comes up.
    func testACommandClickHoldsActualSizeAroundThePointer() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 4000, height: 3000, gray: 0.4)])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let renderer = renderer(viewer)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: viewer.window?.windowNumber ?? 0,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let point = CGPoint(x: view.bounds.midX + view.bounds.width / 8, y: view.bounds.midY + view.bounds.height / 8)
        let scale = Double(viewer.window?.backingScaleFactor ?? 2)
        func imagePoint() -> SIMD2<Double> {
            let p = SIMD2(Double(point.x), Double(point.y)) * scale
            return (p - SIMD2(Double(view.bounds.width), Double(view.bounds.height)) * scale / 2) / renderer.effectiveScale
                + center(renderer)
        }
        let before = renderer.viewState, under = imagePoint()
        view.mouseDown(with: mouse(.leftMouseDown, point, .command))
        XCTAssertEqual(renderer.zoomMode, .scale(1))
        XCTAssertEqual(imagePoint().x, under.x, accuracy: 0.01)
        XCTAssertEqual(imagePoint().y, under.y, accuracy: 0.01)
        view.mouseUp(with: mouse(.leftMouseUp, point, .command))
        XCTAssertEqual(renderer.viewState, before)
    }

    /// A move to another photo while the key is held: once it is on screen, it keeps the fit it opened with when the key
    /// is let go, and with keep zoom on (which carried the 100 % to it), goes back to the zoom from before the hold.
    func testLettingGoOnAnotherPhotoKeepsItsZoom() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 4000, height: 3000)
        openAndWait(viewer, [urls[0]])
        let renderer = renderer(viewer)
        XCTAssertTrue(viewer.handleKey(key(viewer, .keyDown)))
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.url == urls[1] })
        XCTAssertEqual(renderer.zoomMode, .fit)
        XCTAssertTrue(viewer.handleKeyUp(key(viewer, .keyUp)))
        XCTAssertEqual(renderer.zoomMode, .fit)
        viewer.perform(.zoomKeep)
        XCTAssertTrue(viewer.handleKey(key(viewer, .keyDown)))
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.url == urls[2] })
        XCTAssertEqual(renderer.zoomMode, .scale(1), "keep zoom carried 100 %")
        XCTAssertTrue(viewer.handleKeyUp(key(viewer, .keyUp)))
        XCTAssertEqual(renderer.zoomMode, .fit)
        viewer.perform(.zoomKeep)
    }
}
