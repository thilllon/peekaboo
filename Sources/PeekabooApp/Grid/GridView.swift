import AppKit
import PeekabooCore

/// The page of the thumbnail grid (#115), as long as its rows are: what a scroll view moves. It draws nothing: the rows are
/// layers of `PhotoTiles`.
final class GridPage: NSView {
    /// A click at a point of the page: the photo there, which it shows; nil: there is none.
    var onClick: ((CGPoint) -> ImageFile?)?
    var onDoubleClick: ((ImageFile) -> Void)?
    /// The photo with the border, when VoiceOver asks.
    var photoInWords: (() -> PhotoInWords)?
    /// The photo the first of two clicks showed. The second one is for it too, wherever it is by then: showing it may have
    /// scrolled the page by a part of a row.
    private var clicked: ImageFile?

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
        switch event.clickCount {
        case 1: clicked = onClick?(convert(event.locationInWindow, from: nil))
        case 2: if let clicked { onDoubleClick?(clicked) }
        default: break
        }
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
