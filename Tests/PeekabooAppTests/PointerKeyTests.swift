import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Swipes, clicks and mouse buttons bound like keys (#129).
final class PointerKeyTests: ViewerTestCase {
    private static let toml = """
        [keys]
        "nav.next" = ["right", "swipe_left", "click"]
        "nav.prev" = ["left", "swipe_right", "mouse4"]
        "nav.last" = "shift+mouse5"
        "zoom.toggle" = "middle_click"

        """

    /// The keymap above, on the third of eight photos.
    private func openViewer(_ toml: String = PointerKeyTests.toml) throws -> (ViewerWindowController, ViewerView) {
        let viewer = try makeViewer(toml: toml)
        let urls = writeSequence(8, width: 4000, height: 3000)
        openAndWait(viewer, [urls[2]])
        return (viewer, try XCTUnwrap(property(viewer, "viewerView")))
    }

    /// A trackpad's scroll event: the fingers moved by `dx`, `dy` pt (right and down positive).
    private func scroll(_ dx: Int32, _ dy: Int32 = 0, _ phase: CGScrollPhase? = .changed, momentum: CGMomentumScrollPhase = .none,
                        natural: Bool = true, flags: CGEventFlags = []) -> NSEvent {
        let sign: Int32 = natural ? 1 : -1
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: sign * dy, wheel2: sign * dx, wheel3: 0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        event.setIntegerValueField(CGEventField(rawValue: 137)!, value: natural ? 1 : 0)
        event.flags = flags
        return NSEvent(cgEvent: event)!
    }

    /// A whole two-finger gesture: `steps` events of `dx`, `dy` each, the fingers lifted, then `momentum` more.
    private func gesture(_ view: ViewerView, _ dx: Int32, _ dy: Int32 = 0, steps: Int = 5, momentum: Int = 0,
                         natural: Bool = true, flags: CGEventFlags = []) {
        for i in 0..<steps { view.scrollWheel(with: scroll(dx, dy, i == 0 ? .began : .changed, natural: natural, flags: flags)) }
        view.scrollWheel(with: scroll(0, 0, .ended, natural: natural, flags: flags))
        for i in 0..<momentum {
            view.scrollWheel(with: scroll(dx, dy, nil, momentum: i == 0 ? .begin : i == momentum - 1 ? .end : .continuous,
                                          natural: natural, flags: flags))
        }
    }

    /// A three-finger swipe: `direction` 1 up, 2 down, 4 left, 8 right, as the window server says it: the way the fingers
    /// go without natural scrolling, the opposite with it.
    private func swipe(_ direction: Int64, natural: Bool, flags: CGEventFlags = []) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.type = try XCTUnwrap(CGEventType(rawValue: 29))
        for (field, value) in [(110, 16), (132, 1), (115, direction), (136, natural ? 1 : 0)] as [(UInt32, Int64)] {
            event.setIntegerValueField(try XCTUnwrap(CGEventField(rawValue: field)), value: value)
        }
        event.flags = flags
        let made = try XCTUnwrap(NSEvent(cgEvent: event))
        guard made.type == .swipe else { throw XCTSkip("no swipe event could be made") }
        return made
    }

    private func button(_ number: UInt32, flags: CGEventFlags = []) -> NSEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero,
                            mouseButton: CGMouseButton(rawValue: number)!)!
        event.flags = flags
        return NSEvent(cgEvent: event)!
    }

    private func mouse(_ view: ViewerView, _ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1,
                       _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    private func click(_ view: ViewerView, _ point: CGPoint, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = []) {
        view.mouseDown(with: mouse(view, .leftMouseDown, point, clicks: clicks, flags))
        view.mouseUp(with: mouse(view, .leftMouseUp, point, clicks: clicks, flags))
    }

    private func dragged(_ view: ViewerView, _ point: CGPoint, by dx: CGFloat, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        let event = mouse(view, .leftMouseDragged, point, flags).cgEvent!
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        return NSEvent(cgEvent: event)!
    }

    private func center(_ viewer: ViewerWindowController) -> SIMD2<Double> { property(renderer(viewer), "center")! }
    /// The driver of pans and flings, made at the first use.
    private func motion(_ viewer: ViewerWindowController) throws -> MotionDriver {
        try XCTUnwrap(property(viewer, "$__lazy_storage_$_motion"))
    }
    private let middle = CGPoint(x: 400, y: 400)

    // MARK: Two fingers

    /// One step per gesture, taken as soon as the fingers have gone 30 pt, however far they go on and whatever momentum
    /// follows; the next gesture is another, one that begins during that momentum too.
    func testAGestureOfTwoFingersIsOneStep() throws {
        let (viewer, view) = try openViewer()
        view.scrollWheel(with: scroll(-14, 2, .began))
        view.scrollWheel(with: scroll(-14, 2))
        XCTAssertEqual(viewer.pipeline.index, 2, "after 28 pt")
        view.scrollWheel(with: scroll(-14, 2))
        XCTAssertEqual(viewer.pipeline.index, 3, "after 42 pt")
        for _ in 0..<60 { view.scrollWheel(with: scroll(-40, 3)) }
        view.scrollWheel(with: scroll(0, 0, .ended))
        for i in 0..<60 { view.scrollWheel(with: scroll(-60, 0, nil, momentum: i == 0 ? .begin : .continuous)) }
        XCTAssertEqual(viewer.pipeline.index, 3, "the same gesture stepped again")
        // Its momentum still runs when the fingers come down again.
        gesture(view, -40, momentum: 30)
        XCTAssertEqual(viewer.pipeline.index, 4)
        gesture(view, 40, momentum: 30)
        XCTAssertEqual(viewer.pipeline.index, 3, "swipe_right")
        // A quick flick: the fingers were lifted before 30 pt, and its momentum goes on.
        gesture(view, -8, steps: 2, momentum: 20)
        XCTAssertEqual(viewer.pipeline.index, 4, "a flick")
    }

    /// The binding is named for the way the fingers go, whichever way the content does.
    func testSwipesFollowTheFingersWithoutNaturalScrolling() throws {
        let (viewer, view) = try openViewer()
        gesture(view, -40, natural: false)
        XCTAssertEqual(viewer.pipeline.index, 3)
        gesture(view, 40, natural: false)
        XCTAssertEqual(viewer.pipeline.index, 2)
    }

    /// Fingers that come to rest, go diagonally or along the other axis are no swipe; nor is a scroll without a binding.
    func testOnlyAClearMovementIsASwipe() throws {
        let (viewer, view) = try openViewer()
        gesture(view, -5, steps: 5)
        gesture(view, -40, 30, momentum: 10)
        gesture(view, 0, -40, momentum: 10)
        XCTAssertEqual(viewer.pipeline.index, 2)
        // A wheel that turns after a swipe is no part of it: it zooms.
        gesture(view, -40)
        XCTAssertEqual(viewer.pipeline.index, 3)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit, "the wheel did not zoom")
    }

    /// Two fingers pan a photo zoomed in, to its edge and no further; ⌘ and two fingers zoom at fit too.
    func testTwoFingersStillPanAndZoom() throws {
        let (viewer, view) = try openViewer("[keys]\n\"nav.next\" = [\"swipe_left\", \"cmd+swipe_up\"]\n")
        viewer.perform(.zoomActual)
        let before = center(viewer)
        gesture(view, -40)
        XCTAssertGreaterThan(center(viewer).x, before.x, "did not pan")
        for _ in 0..<5 { gesture(view, -400, steps: 20, momentum: 20) }
        XCTAssertEqual(viewer.pipeline.index, 2, "the pan went over the edge to the next photo")
        viewer.perform(.zoomFit)
        gesture(view, 0, 40, flags: .maskCommand)
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit, "⌘-scroll did not zoom")
        XCTAssertEqual(viewer.pipeline.index, 2)
    }

    /// Until it is a swipe, a gesture turns into the pan or the zoom it is without the binding when the photo is zoomed
    /// in meanwhile (by a key here), its momentum too, or ⌘ goes down.
    func testAGestureIsNoSwipeOnceThePhotoIsZoomedInOrCommandIsDown() throws {
        let (viewer, view) = try openViewer("""
            [keys]
            "nav.next" = ["swipe_left", "cmd+swipe_left", "cmd+swipe_up"]
            "zoom.toggle" = "z"

            """)
        let z = keyDown(viewer, keyCode: kVK_ANSI_Z, characters: "z")
        view.scrollWheel(with: scroll(-20, 0, .began))
        XCTAssertTrue(viewer.handleKey(z))
        var before = center(viewer).x
        for _ in 0..<5 { view.scrollWheel(with: scroll(-20)) }
        XCTAssertEqual(viewer.pipeline.index, 2, "the fingers stepped a photo zoomed in under them")
        XCTAssertGreaterThan(center(viewer).x, before, "did not pan")
        // At fit again, what is left of that gesture is no swipe either.
        viewer.perform(.zoomFit)
        for _ in 0..<5 { view.scrollWheel(with: scroll(-20)) }
        XCTAssertEqual(viewer.pipeline.index, 2, "a pan became a swipe")

        gesture(view, -5, steps: 4)
        XCTAssertTrue(viewer.handleKey(z))
        before = center(viewer).x
        for _ in 0..<10 { view.scrollWheel(with: scroll(-5, 0, nil, momentum: .continuous)) }
        XCTAssertEqual(viewer.pipeline.index, 2, "the momentum stepped a photo zoomed in")
        XCTAssertGreaterThan(center(viewer).x, before, "the momentum did not pan")

        viewer.perform(.zoomFit)
        view.scrollWheel(with: scroll(0, 10, .began))
        for _ in 0..<5 { view.scrollWheel(with: scroll(0, 20, flags: .maskCommand)) }
        XCTAssertEqual(viewer.pipeline.index, 2, "two fingers ran a ⌘ swipe")
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit, "⌘ and two fingers did not zoom")
    }

    // MARK: Three fingers and buttons

    /// Each of the four directions runs its own binding, from two fingers and from three, with natural scrolling and
    /// without.
    func testEachDirectionHasItsOwnBinding() throws {
        let (viewer, view) = try openViewer("""
            [keys]
            "nav.first" = "swipe_up"
            "nav.last" = "swipe_down"
            "nav.jump:+2" = "swipe_left"
            "nav.jump:-1" = "swipe_right"

            """)
        let directions: [(name: String, dx: Int32, dy: Int32, fingers: Int64, opposite: Int64, index: Int)] = [
            ("up", 0, -40, 1, 2, 0), ("left", -40, 0, 4, 8, 2), ("right", 40, 0, 8, 4, 1), ("down", 0, 40, 2, 1, 7),
        ]
        for natural in [true, false] {
            for direction in directions {
                gesture(view, direction.dx, direction.dy, natural: natural)
                XCTAssertEqual(viewer.pipeline.index, direction.index, "two fingers \(direction.name), natural \(natural)")
            }
            for direction in directions {
                view.swipe(with: try swipe(natural ? direction.opposite : direction.fingers, natural: natural))
                XCTAssertEqual(viewer.pipeline.index, direction.index, "three fingers \(direction.name), natural \(natural)")
            }
        }
    }

    /// A three-finger swipe is a key press of its own, zoomed in or not, named for the way the fingers go.
    func testThreeFingerSwipes() throws {
        let (viewer, view) = try openViewer()
        view.swipe(with: try swipe(4, natural: false))
        XCTAssertEqual(viewer.pipeline.index, 3)
        view.swipe(with: try swipe(8, natural: true))
        XCTAssertEqual(viewer.pipeline.index, 4)
        viewer.perform(.zoomActual)
        view.swipe(with: try swipe(4, natural: true))
        XCTAssertEqual(viewer.pipeline.index, 3)
        view.swipe(with: try swipe(1, natural: true))
        view.swipe(with: try swipe(4, natural: true, flags: .maskShift))
        XCTAssertEqual(viewer.pipeline.index, 3, "an unbound swipe")
    }

    /// The other buttons act as they go down, with their modifiers, over the image list too.
    func testMouseButtons() throws {
        let (viewer, view) = try openViewer()
        view.otherMouseDown(with: button(3))
        XCTAssertEqual(viewer.pipeline.index, 1, "mouse4")
        view.otherMouseDown(with: button(4))
        XCTAssertEqual(viewer.pipeline.index, 1, "mouse5 has a binding with ⇧ only")
        view.otherMouseDown(with: button(4, flags: .maskShift))
        XCTAssertEqual(viewer.pipeline.index, 7, "shift+mouse5")
        view.otherMouseDown(with: button(5))
        XCTAssertEqual(viewer.pipeline.index, 7, "a sixth button")
        view.otherMouseDown(with: button(2))
        XCTAssertEqual(renderer(viewer).zoomMode, .scale(1), "middle_click")
        viewer.perform(.zoomFit)
        viewer.perform(.imageList)
        var list: ImageListPanel?
        XCTAssertTrue(spin(10) { list = property(viewer, "imageList"); return list != nil })
        list?.table.otherMouseDown(with: button(3))
        XCTAssertEqual(viewer.pipeline.index, 6, "over the image list")
    }

    // MARK: Clicks

    /// A click runs as the button comes up, each click of a double click too (nothing zooms then), however long the
    /// second one waits.
    func testAClickRunsAtOnceAndADoubleClickIsTwo() throws {
        let (viewer, view) = try openViewer()
        view.mouseDown(with: mouse(view, .leftMouseDown, middle))
        XCTAssertEqual(viewer.pipeline.index, 2, "as the button goes down it may still be a drag")
        view.mouseUp(with: mouse(view, .leftMouseUp, middle))
        XCTAssertEqual(viewer.pipeline.index, 3)
        click(view, middle, clicks: 2)
        click(view, middle, clicks: 3)
        XCTAssertEqual(viewer.pipeline.index, 5)
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
        // Without a binding for it, a double click zooms: ⇧ here.
        click(view, middle, .shift)
        click(view, middle, clicks: 2, .shift)
        XCTAssertEqual(viewer.pipeline.index, 5)
        XCTAssertNotEqual(renderer(viewer).zoomMode, .fit)
    }

    /// A press that moves is what it is without the binding: a pan of a photo zoomed in, a file dragged out with ⌥, a
    /// hold with ⌘. One that trembles is still a click.
    func testAPressThatMovesIsNoClick() throws {
        let (viewer, view) = try openViewer("[keys]\n\"nav.next\" = [\"click\", \"opt+click\"]\n")
        func drag(by dx: CGFloat, _ flags: NSEvent.ModifierFlags = [], held: () -> Void = {}) {
            view.mouseDown(with: mouse(view, .leftMouseDown, middle, flags))
            held()
            let to = CGPoint(x: middle.x + dx, y: middle.y)
            view.mouseDragged(with: dragged(view, to, by: dx, flags))
            view.mouseUp(with: mouse(view, .leftMouseUp, to, flags))
        }
        viewer.perform(.zoomActual)
        let before = center(viewer)
        drag(by: 2)
        XCTAssertEqual(viewer.pipeline.index, 3, "2 pt")
        viewer.perform(.previous)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "img02.jpg" })
        viewer.perform(.zoomActual)
        XCTAssertEqual(center(viewer), before)
        drag(by: 40)
        XCTAssertEqual(viewer.pipeline.index, 2, "a drag is no click")
        XCTAssertNotEqual(center(viewer), before, "a drag did not pan")
        viewer.perform(.zoomFit)
        drag(by: 40)
        XCTAssertEqual(viewer.pipeline.index, 2, "at fit (it moves the window)")

        var draggedOut = 0
        view.beginDragOut = { _, _ in draggedOut += 1 }
        drag(by: 40, .option)
        XCTAssertEqual(draggedOut, 1, "⌥-drag did not drag the photo out")
        XCTAssertEqual(viewer.pipeline.index, 2)
        click(view, middle, .option)
        XCTAssertEqual(viewer.pipeline.index, 3, "opt+click")
        XCTAssertEqual(draggedOut, 1)
        // ⌘ has no binding here: it holds 100 % as the button goes down.
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "img03.jpg" })
        drag(by: 40, .command) { XCTAssertEqual(renderer(viewer).zoomMode, .scale(1), "⌘-click did not hold 100 %") }
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
        XCTAssertEqual(viewer.pipeline.index, 3)
    }

    /// A second click that has no binding, since the first one's changed the zoom or ended a sequence, zooms nothing; a
    /// double click whose first one had none zooms as ever.
    func testADoubleClickOfWhichOnlyTheFirstHasABindingDoesNotZoom() throws {
        let (viewer, view) = try openViewer("""
            [keys]
            "nav.last" = "g click"
            [keys.zoomed]
            "zoom.fit" = "click"

            """)
        viewer.perform(.zoomActual)
        click(view, middle)
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
        click(view, middle, clicks: 2)
        XCTAssertEqual(renderer(viewer).zoomMode, .fit, "the second click zoomed in again")
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_G, characters: "g")))
        click(view, middle)
        click(view, middle, clicks: 2)
        XCTAssertEqual(viewer.pipeline.index, 7, "g click")
        XCTAssertEqual(renderer(viewer).zoomMode, .fit, "the click after g click zoomed")
        click(view, middle)
        click(view, middle, clicks: 2)
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit, "a double click without a binding")
    }

    /// The drag of a photo zoomed in is the same with `click` bound: as far as the pointer went from where the button
    /// went down, and flung as fast. ⇧ has no binding here, so a ⇧-drag is the drag as it is without one.
    func testADragGoesAsFarAndAsFastAsWithoutTheBinding() throws {
        let (viewer, view) = try openViewer()
        func drag(_ steps: [CGFloat], every ms: UInt32, _ flags: NSEvent.ModifierFlags) throws -> (moved: Double, speed: Double, fling: Double) {
            viewer.perform(.zoomFit)
            viewer.perform(.zoomActual)
            let before = center(viewer).x
            view.mouseDown(with: mouse(view, .leftMouseDown, middle, flags))
            var x = middle.x
            for step in steps {
                usleep(ms * 1000)
                x += step
                view.mouseDragged(with: dragged(view, CGPoint(x: x, y: middle.y), by: step, flags))
            }
            view.mouseUp(with: mouse(view, .leftMouseUp, CGPoint(x: x, y: middle.y), flags))
            let speed: CGVector = try XCTUnwrap(property(viewer, "dragVelocity"))
            let motion = try motion(viewer)
            defer { motion.stopMomentum() }
            return (before - center(viewer).x, speed.dx, motion.velocity.dx)
        }
        for (steps, ms) in [([4], 20), ([1, 1, 1, 1], 20), ([2, -1, 2, 5], 20), ([10, 10], 20)] as [([CGFloat], UInt32)] {
            // The speeds come from the clock, which other work on the Mac disturbs.
            var speeds: [(Double, Double)] = []
            for _ in 0..<10 where speeds.last.map({ abs($0.0 - $0.1) > 0.15 * abs($0.1) }) ?? true {
                let bound = try drag(steps, every: ms, []), unbound = try drag(steps, every: ms, .shift)
                XCTAssertGreaterThan(unbound.moved, 0)
                XCTAssertEqual(bound.moved, unbound.moved, accuracy: 1e-6, "\(steps)")
                speeds.append((bound.speed, unbound.speed))
            }
            let last = try XCTUnwrap(speeds.last)
            XCTAssertEqual(last.0, last.1, accuracy: 0.15 * abs(last.1), "\(steps): \(speeds)")
        }
        // Held still, then moved a little: not flung (it was, as if it had gone all the way since the last event).
        XCTAssertEqual(try drag([4], every: 300, []).fling, 0)
        XCTAssertEqual(viewer.pipeline.index, 2)
        // A click that trembled draws nothing, and leaves its movement to no later drag (of a double click here, which
        // zooms and begins no drag of its own).
        let ten = try drag([10], every: 1, .shift).moved
        XCTAssertEqual(try drag([2], every: 1, []).moved, 0)
        XCTAssertEqual(viewer.pipeline.index, 3)
        XCTAssertFalse(renderer(viewer).isInteracting)
        viewer.perform(.zoomFit)
        click(view, middle, .shift)
        view.mouseDown(with: mouse(view, .leftMouseDown, middle, clicks: 2, .shift))
        let before = center(viewer).x
        view.mouseDragged(with: dragged(view, middle, by: 10, .shift))
        XCTAssertEqual(before - center(viewer).x, ten, accuracy: 1e-6)
        view.mouseUp(with: mouse(view, .leftMouseUp, middle, clicks: 2, .shift))
    }

    /// The press that stops a photo gliding after a drag does only that, and drags it on; a photo that stands still at
    /// its edge glides no more, whatever is left of the fling.
    func testAPressThatStopsAGlidingPhotoIsNoClick() throws {
        let (viewer, view) = try openViewer()
        viewer.perform(.zoomActual)
        view.mouseDown(with: mouse(view, .leftMouseDown, middle, .shift))
        view.mouseUp(with: mouse(view, .leftMouseUp, middle, .shift))
        let motion = try motion(viewer)
        motion.fling(CGVector(dx: 900, dy: 0))
        let before = center(viewer)
        view.mouseDown(with: mouse(view, .leftMouseDown, middle))
        XCTAssertEqual(motion.velocity, .zero, "the press did not stop it")
        XCTAssertEqual(center(viewer), before)
        view.mouseUp(with: mouse(view, .leftMouseUp, middle))
        XCTAssertEqual(viewer.pipeline.index, 2, "the press that stopped it stepped")
        motion.fling(CGVector(dx: 900, dy: 0))
        view.mouseDown(with: mouse(view, .leftMouseDown, middle))
        view.mouseDragged(with: dragged(view, middle, by: 2))
        XCTAssertLessThan(center(viewer).x, before.x, "caught, it did not follow the pointer")
        usleep(60_000)
        view.mouseUp(with: mouse(view, .leftMouseUp, middle))
        XCTAssertEqual(viewer.pipeline.index, 2)

        // At the left or the top edge. The drag of a hand is never quite straight, so its fling creeps along the edge.
        for (along, still) in [(0, true), (5, true), (40, false)] as [(CGFloat, Bool)] {
            for left in [true, false] {
                let index = viewer.pipeline.index
                XCTAssertTrue(spin(10) { viewer.displayedFile == viewer.pipeline.currentFile })
                viewer.perform(.zoomFit)
                viewer.perform(.zoomActual)
                renderer(viewer).pan(by: left ? CGVector(dx: 100_000, dy: 0) : CGVector(dx: 0, dy: 100_000))
                motion.fling(left ? CGVector(dx: 900, dy: along) : CGVector(dx: along, dy: 900))
                click(view, middle)
                XCTAssertEqual(motion.velocity, .zero)
                XCTAssertEqual(viewer.pipeline.index, still ? index + 1 : index, "\(along) pt/s along the \(left ? "left" : "top") edge")
            }
        }
    }

    /// A drag whose button-up never came ends with the next click, with a binding or without.
    func testAClickEndsADragThatLostItsButtonUp() throws {
        let (viewer, view) = try openViewer()
        viewer.perform(.zoomActual)
        for flags in [.shift, []] as [NSEvent.ModifierFlags] {
            view.mouseDown(with: mouse(view, .leftMouseDown, middle))
            view.mouseDragged(with: dragged(view, middle, by: 10))
            XCTAssertTrue(renderer(viewer).isInteracting)
            view.mouseDown(with: mouse(view, .leftMouseDown, middle, flags))
            if flags.isEmpty { view.mouseDragged(with: dragged(view, middle, by: 2)) }
            view.mouseUp(with: mouse(view, .leftMouseUp, middle, flags))
            XCTAssertFalse(renderer(viewer).isInteracting, flags.isEmpty ? "with a binding" : "without one")
            XCTAssertEqual(try motion(viewer).velocity, .zero, "a click that trembled flung the photo")
        }
        XCTAssertEqual(viewer.pipeline.index, 3)
    }

    /// The title-bar strip stays the window's, compare mode's clicks the panes', and the click that brings the window
    /// forward does only that.
    func testClicksThatAreNotTheKeymaps() throws {
        let (viewer, view) = try openViewer()
        click(view, CGPoint(x: 400, y: 5))
        XCTAssertEqual(viewer.pipeline.index, 2, "in the title-bar strip")
        let down = mouse(view, .leftMouseDown, middle)
        viewer.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: viewer.window))
        view.mouseDown(with: down)
        view.mouseUp(with: mouse(view, .leftMouseUp, middle))
        XCTAssertEqual(viewer.pipeline.index, 2, "the click that brought the window forward")
        click(view, middle)
        XCTAssertEqual(viewer.pipeline.index, 3, "the next one")

        viewer.perform(.compare(2))
        let compare = try XCTUnwrap(viewer.comparePanesForTests)
        let other = 1 - compare.selected
        let name = try XCTUnwrap(compare.panes[other].file?.name)
        let point = CGPoint(x: view.bounds.width * (other == 0 ? 0.25 : 0.75), y: 300)
        click(view, point)
        XCTAssertEqual(compare.selected, other)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, name, "the click that selected a pane stepped too")
        click(view, point)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, name, "a click on the selected pane")
        click(view, point, clicks: 2)
        XCTAssertNotEqual(compare.selectedRenderer.zoomMode, .fit, "a double click in a pane")
        let index = viewer.pipeline.index
        view.otherMouseDown(with: button(3))
        XCTAssertEqual(viewer.pipeline.index, index - 1, "a button acts as the key does")
    }

    /// A control-click with a binding is a click; without one it opens the menu.
    func testAControlClickWithABindingOpensNoMenu() throws {
        let (viewer, view) = try openViewer("[keys]\n\"nav.next\" = \"ctrl+click\"\n")
        XCTAssertNil(view.menu(for: mouse(view, .leftMouseDown, middle, .control)))
        XCTAssertNotNil(view.menu(for: mouse(view, .rightMouseDown, middle)))
        click(view, middle, .control)
        XCTAssertEqual(viewer.pipeline.index, 3)
        viewer.window?.close()
        XCTAssertNotNil(try openViewer().1.menu(for: mouse(view, .leftMouseDown, middle, .control)))
    }

    // MARK: As keys

    /// Zoomed in and at fit a binding is a key's: `[keys.zoomed]` first, sequences, and at fit a click bound only zoomed
    /// in leaves the double click its zoom.
    func testContextsAndSequences() throws {
        let (viewer, view) = try openViewer("""
            [keys]
            "nav.last" = "g click"
            "pan.left" = "mouse5"
            [keys.zoomed]
            "zoom.fit" = "click"

            """)
        click(view, middle)
        click(view, middle, clicks: 2)
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
        // A pan is one step (nothing is held): the display link, which a headless window has none of, moves it.
        view.otherMouseDown(with: button(4))
        let motion = try motion(viewer)
        let owed: [Action.Direction: CGFloat] = try XCTUnwrap(property(motion, "owed"))
        XCTAssertGreaterThan(owed[.left] ?? 0, 0, "pan.left")
        let held: [UInt16: Action.Direction] = try XCTUnwrap(property(motion, "held"))
        XCTAssertEqual(held, [:], "no key-up ends it")
        click(view, middle)
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_G, characters: "g")))
        click(view, middle)
        XCTAssertEqual(viewer.pipeline.index, 7, "g click")
    }

    /// Nothing is held with a button: `zoom.hold` goes on until it is run again.
    func testZoomHoldStaysUntilItIsRunAgain() throws {
        let (viewer, view) = try openViewer("[keys]\n\"zoom.hold\" = \"middle_click\"\n")
        view.otherMouseDown(with: button(2))
        XCTAssertEqual(renderer(viewer).zoomMode, .scale(1))
        let release = try XCTUnwrap(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, characters: "a",
                                                     charactersIgnoringModifiers: "a", isARepeat: false,
                                                     keyCode: UInt16(kVK_ANSI_A)))
        XCTAssertFalse(viewer.handleKeyUp(release), "a key's release ended it")
        XCTAssertEqual(renderer(viewer).zoomMode, .scale(1))
        view.otherMouseDown(with: button(2))
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
    }

    /// During the slideshow a bound button or swipe stops it and does nothing else, as any key; so do two fingers, with
    /// the rest of their gesture, whichever way they go.
    func testTheyStopTheSlideshowAndDoNothingElse() throws {
        let (viewer, view) = try openViewer(PointerKeyTests.toml + "[slideshow]\ninterval = 60\n")
        viewer.perform(.slideshow)
        view.otherMouseDown(with: button(3))
        XCTAssertFalse(viewer.isSlideshowPlaying)
        viewer.perform(.slideshow)
        gesture(view, -40, momentum: 10)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        viewer.perform(.slideshow)
        gesture(view, 0, 5, steps: 2)
        XCTAssertFalse(viewer.isSlideshowPlaying, "a scroll that is no swipe")
        viewer.perform(.slideshow)
        click(view, middle)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        XCTAssertEqual(viewer.pipeline.index, 2)
        view.otherMouseDown(with: button(3))
        XCTAssertEqual(viewer.pipeline.index, 1, "the next one acts")
    }

    /// A reload of the config brings the bindings, or takes them away.
    func testNothingIsBoundUntilTheConfigSaysSo() throws {
        let (viewer, view) = try openViewer("[view]\nloop = false\n")
        XCTAssertEqual(Keymap.default.pointerChords, [])
        func all() throws {
            gesture(view, -40, momentum: 10)
            view.swipe(with: try swipe(4, natural: false))
            for number in 2...4 { view.otherMouseDown(with: button(UInt32(number))) }
            click(view, middle)
        }
        try all()
        XCTAssertEqual(viewer.pipeline.index, 2)
        XCTAssertEqual(renderer(viewer).zoomMode, .fit)
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        try Data(PointerKeyTests.toml.utf8).write(to: root.appendingPathComponent("config.toml"))
        store.load()
        viewer.apply(store.config)
        gesture(view, -40)
        XCTAssertEqual(viewer.pipeline.index, 3)
    }

    /// The menus and the toasts name keys, never a pointer event.
    func testLabels() {
        var keymap = Keymap.default
        for spec in ["cmd+click", "mouse5"] { keymap.bind([KeyChord(spec: spec)!], to: [.fullscreen]) }
        keymap.bind([KeyChord(spec: "swipe_up")!], to: [.copyName])
        XCTAssertEqual(KeyLabels.menuChord(for: .fullscreen, in: keymap)?.spec, "cmd+ctrl+f")
        XCTAssertNil(KeyLabels.menuChord(for: .copyName, in: keymap))
        XCTAssertEqual(KeyLabels.label(KeyChord(spec: "shift+swipe_left")!), "⇧Swipe ←")
    }

    /// The help overlay names both: the pointer events after the keys, which make room for them in its column.
    func testTheHelpOverlayListsPointerEventsBesideTheKeys() throws {
        func keys(_ title: String, _ specs: [Action: [String]]) throws -> String {
            var keymap = Keymap.default
            for (action, specs) in specs { for spec in specs { keymap.bind(try KeyChord.parseSequence(spec), to: [action]) } }
            return try XCTUnwrap(KeyLabels.helpSections(keymap).flatMap(\.lines).first { $0.title == title }).keys
        }
        // The example of docs/CONFIG.md, over the default keymap.
        XCTAssertEqual(try keys("Next Image", [.next: ["swipe_left", "mouse5"]]), "→  ↓  Mouse 5  Swipe ←")
        XCTAssertEqual(try keys("Previous Image", [.previous: ["swipe_right", "mouse4"]]), "←  ↑  Mouse 4  Swipe →")
        XCTAssertEqual(try keys("Toggle Fit / 100 %", [.zoomToggle: ["middle_click"]]), "Z  Middle Click")
        XCTAssertLessThanOrEqual("→  ↓  Mouse 5  Swipe ←".count, KeyLabels.helpKeyWidth, "the overlay cuts longer ones")
        XCTAssertEqual(try keys("Next Image", [.next: ["swipe_left"]]), "→  ↓  PgDn  Swipe ←")
        // One key stays, whatever is bound; alone, a pointer event is the line; without one, the four shortest keys.
        XCTAssertEqual(try keys("Next Image", [.next: ["swipe_left", "mouse5", "g click"]]), "→  G Click  Mouse 5  Swipe ←")
        XCTAssertEqual(try keys("Copy Name", [.copyName: ["swipe_up"]]), "Swipe ↑")
        XCTAssertEqual(try keys("Next Image", [:]), "→  ↓  PgDn  Space")
    }
}
