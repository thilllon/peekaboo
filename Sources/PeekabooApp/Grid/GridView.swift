import AppKit
import PeekabooCore

/// The page of the thumbnail grid (#115), as long as its rows are: what a scroll view moves. It draws nothing: the rows are
/// layers of `PhotoTiles`.
///
/// The mouse picks photos on it. A press shows the photo under it at once. What it does to photos selected before waits until it
/// is known what it is: a click lets them go, a drag from the ground draws a rectangle around others, and a drag from a photo
/// does nothing: whoever pulls at one of 300 selected photos keeps them.
final class GridPage: NSView {
    /// What is held down while the mouse is pressed: ⌘ adds photos to those selected or takes them out, Shift adds all up to one.
    enum Press { case plain, command, shift }

    /// The mouse is pressed at a point of the page: the photo there, which it shows; nil: there is none.
    var onPress: ((CGPoint, Press) -> ImageFile?)?
    /// It is let go where it was pressed, with nothing held down.
    var onClick: (() -> Void)?
    var onDoubleClick: ((ImageFile) -> Void)?
    /// The rectangle drawn since, in points of the page. Only with ⌘ or Shift does it begin on a photo.
    var onRectangle: ((_ rectangle: CGRect, _ begins: Bool) -> Void)?
    var onRectangleEnd: (() -> Void)?
    /// The photo with the border, when VoiceOver asks.
    var photoInWords: (() -> PhotoInWords)?
    /// The photo the first of two clicks showed. The second one is for it too, wherever it is by then: showing it may have
    /// scrolled the page by a part of a row.
    private var clicked: ImageFile?
    /// What the last press was.
    private(set) var press = Press.plain
    /// Since the mouse was pressed: where (on the page, and in the window, which a page that scrolls under it does not move),
    /// whether it was dragged from there, and when that was (`NSEvent.timestamp`).
    private var held: (start: CGPoint, at: CGPoint, isDrag: Bool, since: TimeInterval)?
    /// A rectangle is being drawn.
    private(set) var isDrawing = false
    private var rectangle: CALayer?
    /// While the pointer is above or below what is in view the page scrolls on, whether it rests or moves: by the newest event.
    private var scrolling: Timer?, newest: NSEvent?
    /// When the window got the keys: the press that did it, before that, does not let photos go. (Told of it before or after the
    /// press.)
    var keySince: TimeInterval = 0

    init(_ tiles: CALayer) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.addSublayer(tiles)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    // A scroll is drawn in the turn of its event (AppKit scrolls responsively), and AppKit prepares nothing beyond what is
    // in view, which it would then show without asking for more: `PhotoTiles` has the next rows ready itself.
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override func prepareContent(in rect: NSRect) { super.prepareContent(in: visibleRect) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        finishRectangle()  // the mouse was let go where nobody saw it (a question came up)
        held = nil
        let flags = event.modifierFlags
        if flags.contains(.control) { return }  // it asks for a menu
        press = flags.contains(.shift) ? .shift : flags.contains(.command) ? .command : .plain
        if press == .plain, event.clickCount > 1 {
            if event.clickCount == 2, let clicked { onDoubleClick?(clicked) }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        clicked = onPress?(point, press)
        held = (point, event.locationInWindow, false, event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = held else { return }
        let at = event.locationInWindow
        if !start.isDrag {
            guard hypot(at.x - start.at.x, at.y - start.at.y) >= 4 else { return }  // a hand is never quite still
            held?.isDrag = true
        }
        guard press != .plain || clicked == nil else { return }
        draw(to: event)
        guard isDrawing, !visibleRect.contains(convert(at, from: nil)) else { return stopScrolling() }
        newest = event
        guard scrolling == nil else { return }  // (one that began anew with each event would never fire while they come)
        scrolling = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self, self.isDrawing, let event = self.newest else { return timer.invalidate() }
            if self.autoscroll(with: event) { self.draw(to: event) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let held else { return }
        self.held = nil
        if !finishRectangle(), !held.isDrag, press == .plain, held.since > keySince { onClick?() }
    }

    /// The rectangle from where the mouse was pressed to where it is.
    private func draw(to event: NSEvent) {
        guard let start = held?.start else { return }
        let end = convert(event.locationInWindow, from: nil), begins = !isDrawing
        let drawn = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        isDrawing = true
        let layer = rectangle ?? {
            // Seen on light photos and on dark ones: a grey veil in a light line.
            let layer = CALayer()
            layer.actions = noActions
            layer.backgroundColor = CGColor(gray: 0.5, alpha: 0.3)
            layer.borderColor = CGColor(gray: 1, alpha: 0.9)
            layer.borderWidth = 1
            layer.zPosition = 1
            self.layer?.addSublayer(layer)
            rectangle = layer
            return layer
        }()
        layer.frame = drawn.intersection(bounds)
        layer.isHidden = false
        onRectangle?(drawn, begins)
    }

    /// The rectangle drawn is as it is to be; false when there is none.
    @discardableResult
    func finishRectangle() -> Bool {
        guard endRectangle() else { return false }
        onRectangleEnd?()
        return true
    }

    /// No rectangle is drawn any more; false when none was.
    @discardableResult
    func endRectangle() -> Bool {
        guard isDrawing else { return false }
        isDrawing = false
        held = nil
        rectangle?.isHidden = true
        stopScrolling()
        return true
    }

    private func stopScrolling() {
        scrolling?.invalidate()
        (scrolling, newest) = (nil, nil)
    }

    // What VoiceOver reads: the photo with the border, as the viewer's view reads its own (#128).
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { photoInWords?().name }
    override func accessibilityValue() -> Any? { photoInWords?().state }
}

/// What the window of the thumbnail grid holds: the scroll view, and its toasts above it.
final class GridHost: NSView {
    var onResize: (() -> Void)?, onNewScale: (() -> Void)?
    /// A pointer event the keymap may have something for (`ViewerViewDelegate`); false when it does not.
    var onPointer: ((KeyChord) -> Bool)?

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onNewScale?()
    }

    // The other mouse buttons and a three-finger swipe act wherever the pointer is, as in the viewer's window (#129). A
    // click shows a photo, and two fingers scroll.
    override func otherMouseDown(with event: NSEvent) {
        if !runsPointer(event) { super.otherMouseDown(with: event) }
    }

    override func swipe(with event: NSEvent) {
        if !runsPointer(event) { super.swipe(with: event) }
    }

    private func runsPointer(_ event: NSEvent) -> Bool { KeyChord(pointer: event).flatMap { onPointer?($0) } ?? false }
}
