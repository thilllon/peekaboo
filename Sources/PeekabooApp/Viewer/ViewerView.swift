import AppKit
import PeekabooCore
import QuartzCore
import UniformTypeIdentifiers

/// Receives pointer gestures from the viewer view (view points, origin top-left).
protocol ViewerViewDelegate: AnyObject {
    func viewerViewDidResize(_ view: ViewerView)
    func viewer(_: ViewerView, magnifyBy factor: Double, at point: CGPoint, phase: NSEvent.Phase)
    func viewer(_: ViewerView, scrollBy delta: CGVector, at point: CGPoint, precise: Bool, modifiers: NSEvent.ModifierFlags, phase: NSEvent.Phase)
    /// A drag pans, from `.began` to `.ended`. A press that may still be a click the keymap has begins with `.mayBegin`
    /// and moves with `.stationary`: that counts, but draws nothing until a `.changed` makes it a drag; `.cancelled`: it
    /// was the click.
    func viewer(_: ViewerView, dragBy delta: CGVector, phase: NSEvent.Phase)
    /// Whether a drag that starts at `point` moves the window instead of panning the image.
    func viewer(_: ViewerView, dragMovesWindowAt point: CGPoint) -> Bool
    func viewer(_: ViewerView, doubleClickAt point: CGPoint)
    /// ⌘ and the mouse button went down at `point`: true when that shows 100 % around it until the button comes up
    /// (`zoom.hold`); false: the click goes on as one without ⌘.
    func viewer(_: ViewerView, beginHoldZoomAt point: CGPoint) -> Bool
    /// The button of a ⌘-click that began a hold came up (after a drag meanwhile, if any, which pans the 100 % view).
    func viewerEndHoldZoom(_: ViewerView)
    func viewerSmartMagnify(_: ViewerView, at point: CGPoint)
    /// The mouse button went down at `point` (a first click; before what it goes on to do: a drag, a hold, a move of
    /// the window). True: the click did what it was for (it stopped the slideshow), and the rest of the press does
    /// nothing: its drag, its button coming up, a double click it begins.
    func viewer(_: ViewerView, mouseDownAt point: CGPoint) -> Bool
    /// A pointer event named like a key (`KeyChord.pointerEvents`, #129): false when the keymap has nothing for it.
    func viewer(_: NSView, pointer chord: KeyChord) -> Bool
    /// The button went down at `point`: the click it may become, when the keymap has one there; nil: the press is the
    /// viewer's own, as it is by default.
    func viewer(_: ViewerView, clickOf event: NSEvent, at point: CGPoint) -> KeyChord?
    /// Whether a fling still moves the photo, which a press then stops.
    func viewerGlides(_: ViewerView) -> Bool
    /// Two fingers scroll: whether that may be a swipe (one is bound, and there is nothing to pan).
    func viewerSwipes(_: ViewerView) -> Bool
    /// Files or folders were dropped on the window. Return false to reject the drop.
    func viewer(_: NSView, didDrop urls: [URL]) -> Bool
    /// The pointer moved inside the window (cursor / traffic-light auto-hide).
    func viewerPointerMoved(_: NSView)
    /// An ⌥-click went down at `point`: the file an ⌥-drag from there drags out of the window, nil for none (#122).
    func viewer(_: ViewerView, dragOutFileAt point: CGPoint) -> URL?
    /// A right-click or a control-click at `point`: the context menu, made now (#122); nil for none.
    func viewer(_: ViewerView, menuAt point: CGPoint) -> NSMenu?
    /// VoiceOver asks for the photo on screen, or the one in compare mode's pane `pane` (#128), in words.
    func viewer(_: ViewerView, photoIn pane: Int?) -> PhotoInWords
    /// It asks what is in the view besides the photo on screen: compare mode's panes, the open help's lines.
    func viewerParts(_: ViewerView) -> [ViewerView.Part]
    /// It asks where line `line` of the open help is, to outline it.
    func viewer(_: ViewerView, frameOfHelpLine line: Int) -> CGRect
    /// It asks for what else the HUD says of the photo on screen.
    func viewerDetails(_: ViewerView) -> [(label: String, value: String)]
}

/// `CAMetalLayer` that can report when each drawable it vends reaches the glass.
///
/// The renderer hands each drawable to `track` right before presenting it (`Renderer.onPresent`; it may have taken the
/// drawable off the main thread, #188). Tracking is off unless tracing or the self-test enables it, so normal frames
/// pay one branch.
final class PresentationTrackingLayer: CAMetalLayer {
    /// Called on the main thread with the tag set before the frame was rendered and the
    /// `CACurrentMediaTime`-based presentation time (0 = the drawable was dropped).
    var onPresented: ((Int, CFTimeInterval) -> Void)?
    /// Tag for the next drawable (set by the controller right before `render()`).
    var nextTag = 0

    override init() { super.init() }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("unused") }

    func track(_ drawable: CAMetalDrawable) {
        guard let onPresented else { return }
        let tag = nextTag
        drawable.addPresentedHandler { presented in
            let time = presented.presentedTime
            DispatchQueue.main.async { onPresented(tag, time) }
        }
    }
}

/// Window content: black, hosts the viewer view (inset below the notch in instant full
/// screen) and the panel at its right edge (the image list), and accepts dropped files and
/// folders anywhere in the window.
final class ViewerRootView: NSView {
    weak var delegate: ViewerViewDelegate?
    let viewerView: ViewerView
    /// Top inset for the image area (camera housing in notch-aware full screen).
    var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true; layoutSubtreeIfNeeded() } } }
    /// Width given to the panel at the right edge; the viewer view gets the rest (it refits the image). Set before
    /// the panel exists, it keeps the room for it (the image list open at launch is built once the image is sharp).
    var sidebarWidth: CGFloat = 0 { didSet { if sidebarWidth != oldValue { needsLayout = true; layoutSubtreeIfNeeded() } } }
    /// The panel at the right edge, `sidebarWidth` wide; hidden while that is 0.
    var sidebar: NSView? {
        didSet {
            guard sidebar !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let sidebar { addSubview(sidebar) }
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }
    private var trackingArea: NSTrackingArea?
    private var dropHighlight = false { didSet { updateDropHighlight() } }

    override init(frame: NSRect) {
        viewerView = ViewerView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layerContentsRedrawPolicy = .never
        addSubview(viewerView)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var isOpaque: Bool { true }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        // At most half the window: the image keeps the larger part.
        let side = min(sidebarWidth, (bounds.width / 2).rounded(.down))
        let height = max(bounds.height - topInset, 1)
        let frame = NSRect(x: 0, y: topInset, width: max(bounds.width - side, 1), height: height)
        // The panel first: resizing the viewer view refits the image and updates the panel, at its new size.
        if let sidebar {
            // Closed, the panel keeps its frame (nothing to lay out again) and is hidden.
            if side > 0 {
                let panel = NSRect(x: frame.maxX, y: topInset, width: side, height: height)
                if sidebar.frame != panel { sidebar.frame = panel }
            }
            if sidebar.isHidden != (side == 0) { sidebar.isHidden = side == 0 }
        }
        if viewerView.frame != frame { viewerView.frame = frame }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layout()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) { delegate?.viewerPointerMoved(self) }

    /// The other mouse buttons and a three-finger swipe act wherever the pointer is in the window (the responder chain
    /// brings them here from the viewer view and the panel), as keys do.
    override func otherMouseDown(with event: NSEvent) {
        if !runsPointer(event) { super.otherMouseDown(with: event) }
    }

    override func swipe(with event: NSEvent) {
        if !runsPointer(event) { super.swipe(with: event) }
    }

    private func runsPointer(_ event: NSEvent) -> Bool {
        guard let chord = KeyChord(pointer: event) else { return false }
        return delegate?.viewer(self, pointer: chord) == true
    }

    // MARK: Drag & drop

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // A photo dragged out of one of the app's own windows (#122) opens nothing here.
        guard sender.draggingSource == nil, !fileURLs(sender).isEmpty else { return [] }
        dropHighlight = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropHighlight ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropHighlight = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropHighlight = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHighlight = false
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        return delegate?.viewer(self, didDrop: urls) ?? false
    }

    private func updateDropHighlight() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewerView.dropOutline.isHidden = !dropHighlight
        CATransaction.commit()
    }
}

/// Layer-backed view whose backing layer is the renderer's `CAMetalLayer`; the HUD layers
/// are its sublayers, composited above the Metal content (no blur views).
final class ViewerView: NSView, NSDraggingSource {
    weak var delegate: ViewerViewDelegate?
    let metalLayer = PresentationTrackingLayer()
    /// Container for HUD / toast / help layers (origin top-left, sized to the view).
    let overlayLayer = CALayer()
    let dropOutline = CALayer()
    /// The elements VoiceOver was given last (`accessibilityChildren`).
    var elements: [ViewerElement] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        overlayLayer.actions = ["sublayers": NSNull(), "bounds": NSNull(), "position": NSNull()]
        metalLayer.addSublayer(overlayLayer)
        dropOutline.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        dropOutline.borderWidth = 3
        dropOutline.isHidden = true
        overlayLayer.addSublayer(dropOutline)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func makeBackingLayer() -> CALayer { metalLayer }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutOverlay()
        delegate?.viewerViewDidResize(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        delegate?.viewerViewDidResize(self)
    }

    override func layout() {
        super.layout()
        layoutOverlay()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layoutOverlay()
    }

    func layoutOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Sublayers must use top-left coordinates. AppKit flips the layer tree of flipped views,
        // but only once the layer is attached; re-evaluated on every layout.
        if metalLayer.superlayer != nil { overlayLayer.isGeometryFlipped = !metalLayer.contentsAreFlipped() }
        overlayLayer.frame = metalLayer.bounds
        dropOutline.frame = overlayLayer.bounds.insetBy(dx: 2, dy: 2)
        CATransaction.commit()
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func magnify(with event: NSEvent) {
        delegate?.viewer(self, magnifyBy: 1 + Double(event.magnification), at: point(event), phase: event.phase)
    }

    override func smartMagnify(with event: NSEvent) { delegate?.viewerSmartMagnify(self, at: point(event)) }

    /// The two-finger gesture under way that may be a swipe (`viewerSwipes`), from its first event to the last of its
    /// momentum: how far the fingers went, until that is one. It runs one binding at most, and scrolls nothing.
    private enum Swipe { case none, moving(CGVector), over }
    private var swipe = Swipe.none
    /// How far along one axis (pt) makes a swipe: a few events of a quick one, more than fingers coming to rest.
    static let swipeDistance: CGFloat = 30

    override func scrollWheel(with event: NSEvent) {
        if event.phase.contains(.began) { swipe = .moving(.zero) }
        // A wheel (no phase at all) turning meanwhile is no part of it.
        if case .none = swipe {} else if !event.phase.isEmpty || !event.momentumPhase.isEmpty {
            guard case .moving(var movement) = swipe else { return }
            // Asked again at each event until it is a swipe: ⌘ zooms, whatever is bound, and a photo zoomed in meanwhile
            // (by a key, a pinch) pans.
            if !event.modifierFlags.contains(.command), delegate?.viewerSwipes(self) == true {
                let fingers = event.fingerMovement
                movement.dx += fingers.dx
                movement.dy += fingers.dy
                swipe = .moving(movement)
                if max(abs(movement.dx), abs(movement.dy)) >= Self.swipeDistance, let key = KeyChord.swipe(movement) {
                    swipe = .over
                    _ = delegate?.viewer(self, pointer: KeyChord(key: key, modifiers: KeyModifiers(event.modifierFlags)))
                }
                return
            }
            swipe = .none
        }
        let phase = event.phase.isEmpty ? event.momentumPhase : event.phase
        delegate?.viewer(self, scrollBy: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), at: point(event),
                         precise: event.hasPreciseScrollingDeltas, modifiers: event.modifierFlags, phase: phase)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // A control-click asks for the menu first; without one, it comes to `mouseDown`.
        if event.type == .leftMouseDown, delegate?.viewer(self, clickOf: event, at: point(event)) != nil { return nil }
        return delegate?.viewer(self, menuAt: point(event))
    }

    /// An ⌥-drag drags the photo out of the window, as a file (#122): an ⌥-click with a photo waits for the first move
    /// to begin it, and neither pans nor moves the window.
    private enum DragOut { case none, pending(URL, CGPoint), started }
    private var dragOut = DragOut.none

    /// Replaces the drag session of the photo dragged out (nil: `beginDraggingSession`): a headless viewer never begins
    /// one, and tests see what it would drag.
    var beginDragOut: ((_ item: NSDraggingItem, _ event: NSEvent) -> Void)?

    private func beginDraggingOut(_ url: URL, from start: CGPoint, with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        // The file type's icon: nothing is read or rendered for it.
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: url.pathExtension) ?? .image)
        let side: CGFloat = 64
        item.setDraggingFrame(NSRect(x: start.x - side / 2, y: start.y - side / 2, width: side, height: side), contents: icon)
        if let beginDragOut { beginDragOut(item, event) } else { beginDraggingSession(with: [item], event: event, source: self) }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // A copy: the photo stays in the folder being browsed (a move is the viewer's own, undoable `m`).
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    /// A ⌘-click holds 100 % until the button comes up (`zoom.hold`, Photo Mechanic's ⌘-click).
    private var holdingZoom = false
    /// The held ⌘-click has moved: it pans, as a drag (a still one never begins the drag's display-synced interaction).
    private var holdPanning = false

    /// The press went to the delegate's first click alone (`mouseDownAt` returned true): its drag, its button coming up
    /// and the further clicks of it (a double click) do nothing, until the next first click.
    private var swallowingPress = false

    /// The press of a click the keymap has (`clickOf`): the button coming up runs it, and a move of more than
    /// `clickSlop` makes it the press it is without the binding (a drag, a window move, a hold), from where it went down.
    private struct Click {
        let down: NSEvent
        let chord: KeyChord
        /// It pans when it moves: the delegate counts it from the button going down (`dragBy` `.mayBegin`), so the photo
        /// goes as far and is flung as fast as without the binding.
        let pans: Bool
        var moved = CGVector.zero
    }
    private var click: Click?
    private static let clickSlop: CGFloat = 3
    /// A click of this run of clicks (a double click) ran its binding: one that has none after it, since the first
    /// changed the zoom or ended a sequence, is a press of its own, and zooms nothing.
    private var clickRan = false

    override func mouseDown(with event: NSEvent) {
        if event.clickCount > 1, swallowingPress { return }
        swallowingPress = false
        click = nil
        if event.clickCount == 1 { clickRan = false }
        let chord = delegate?.viewer(self, clickOf: event, at: point(event))
        // A bound click waits for no second one: a double click is two clicks.
        if event.clickCount == 2, chord == nil, !clickRan { delegate?.viewer(self, doubleClickAt: point(event)); return }
        dragOut = .none
        if event.clickCount == 1, delegate?.viewer(self, mouseDownAt: point(event)) == true {
            swallowingPress = true
            return
        }
        guard let chord else { return beginPress(event) }
        let pans = event.modifierFlags.isDisjoint(with: [.command, .option])
            && delegate?.viewer(self, dragMovesWindowAt: point(event)) == false
        // A press that stops a gliding photo did what it was for: it is no click.
        if pans, delegate?.viewerGlides(self) == true { return beginPress(event) }
        click = Click(down: event, chord: chord, pans: pans)
        if pans { delegate?.viewer(self, dragBy: .zero, phase: .mayBegin) }
    }

    private func beginPress(_ event: NSEvent) {
        if event.modifierFlags.contains(.option), !event.modifierFlags.contains(.command),
           let url = delegate?.viewer(self, dragOutFileAt: point(event)) {
            dragOut = .pending(url, point(event))
            return
        }
        if event.modifierFlags.contains(.command), delegate?.viewer(self, beginHoldZoomAt: point(event)) == true {
            holdingZoom = true
            holdPanning = false
            return
        }
        // The view fills the window, title-bar strip included: a drag with nothing to pan moves the window, as on any
        // Mac window (AppKit tracks the move until the mouse goes up).
        if delegate?.viewer(self, dragMovesWindowAt: point(event)) == true, let window {
            window.performDrag(with: event)
            return
        }
        delegate?.viewer(self, dragBy: .zero, phase: .began)
    }

    override func mouseDragged(with event: NSEvent) {
        if swallowingPress { return }
        var delta = CGVector(dx: event.deltaX, dy: event.deltaY)
        if var press = click {
            press.moved.dx += delta.dx
            press.moved.dy += delta.dy
            if hypot(press.moved.dx, press.moved.dy) <= Self.clickSlop {
                click = press
                if press.pans { delegate?.viewer(self, dragBy: delta, phase: .stationary) }
                return
            }
            click = nil
            if !press.pans {
                beginPress(press.down)
                delta = press.moved
            }
        }
        switch dragOut {
        case .none: break
        case .pending(let url, let start):
            dragOut = .started
            beginDraggingOut(url, from: start, with: event)
            return
        case .started: return
        }
        if holdingZoom, !holdPanning {
            holdPanning = true
            delegate?.viewer(self, dragBy: .zero, phase: .began)
        }
        delegate?.viewer(self, dragBy: delta, phase: .changed)
    }

    override func mouseUp(with event: NSEvent) {
        if swallowingPress { return }
        if let press = click {
            click = nil
            clickRan = true
            if press.pans { delegate?.viewer(self, dragBy: .zero, phase: .cancelled) }
            _ = delegate?.viewer(self, pointer: press.chord)
            return
        }
        if case .none = dragOut {} else {
            dragOut = .none
            return
        }
        if holdingZoom {
            holdingZoom = false
            delegate?.viewerEndHoldZoom(self)
        } else {
            delegate?.viewer(self, dragBy: .zero, phase: .ended)
        }
    }

    override func mouseMoved(with event: NSEvent) { delegate?.viewerPointerMoved(self) }
}
