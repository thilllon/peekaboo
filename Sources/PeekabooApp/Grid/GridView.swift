import AppKit
import PeekabooCore

/// The page of the thumbnail grid (#115), as long as its rows are: what a scroll view moves. It draws nothing: the rows are
/// layers of `PhotoTiles`.
///
/// The mouse picks photos on it. A press shows the photo under it at once. What it does to photos selected before waits until it
/// is known what it is: a click lets them go, a drag from the ground draws a rectangle around others, and a drag from a photo
/// takes it out to another app, or all those selected if it is one of them, and lets none go. (Here nothing else is dragged: in
/// the viewer a drag moves the photo or the window, and ⌥ makes it this one.)
final class GridPage: NSView, NSDraggingSource {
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
    /// The photo is pulled out of the page, with nothing held down: `dragOut` of this pull is to follow, once it is known what comes
    /// along.
    var onPull: ((ImageFile, _ pull: Int) -> Void)?
    /// Replaces the drag session of photos dragged out (nil: `beginDraggingSession`): a headless grid never begins one, and tests
    /// see what it would drag.
    var beginDragOut: ((_ items: [NSDraggingItem], _ event: NSEvent) -> Void)?
    /// What VoiceOver asks for (#115): the photos in view, the one with the border and the one at a point; where a photo is and
    /// whether it is selected, and what is to say of it (nil: it has gone); and what is said when there is none.
    var photosInView: (() -> [ImageFile])?, photoWithBorder: (() -> ImageFile?)?, photoAt: ((CGPoint) -> ImageFile?)?
    var cell: ((ImageFile) -> (frame: CGRect, isSelected: Bool)?)?
    var inWords: ((ImageFile) -> PhotoInWords?)?, messageInWords: (() -> String?)?
    /// The photo is pressed with VoiceOver: the border goes there, and those selected stay so.
    var onChoose: ((ImageFile) -> Void)?
    /// The elements VoiceOver was given last (`accessibilityChildren`).
    private var elements: [GridElement] = []
    /// The context menu for the photo at a point of the page, nil where there is none; without a point a key asks for it.
    var onMenu: ((CGPoint?) -> NSMenu?)?
    /// The cell with the border, for that menu to be beside, which comes into view.
    var onMenuKey: (() -> CGRect)?
    /// Two fingers were moved apart by so much of the distance they had (negative: together), with the pointer there in the window.
    var onPinch: ((CGFloat, NSEvent.Phase, CGPoint) -> Void)?
    /// The photo the first of two clicks showed. The second one is for it too, wherever it is by then: showing it may have
    /// scrolled the page by a part of a row.
    private var clicked: ImageFile?
    /// What the last press was.
    private(set) var press = Press.plain
    /// Of the presses in a row, how many came up to the last one with ⌘ or Shift: these are no part of a double click, so that the
    /// photos picked that way can be pulled out at once.
    private var pressesBefore = 0
    /// Since the mouse was pressed: where (on the page, and in the window, which a page that scrolls under it does not move),
    /// whether it was dragged from there, and when that was (`NSEvent.timestamp`).
    private var held: (start: CGPoint, at: CGPoint, isDrag: Bool, since: TimeInterval)?
    /// A rectangle is being drawn.
    private(set) var isDrawing = false
    /// The newest event of a pull whose drag has not begun, and how many there were: the number of the last one.
    private var pulled: NSEvent?, pulls = 0
    /// Photos are being dragged out.
    private var isDraggingOut = false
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

    // For the key that asks for a context menu (macOS 15): AppKit asks the view with the keys for it.
    override var acceptsFirstResponder: Bool { true }
    private var menuKeyRect: CGRect?

    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(menuKeyRect == nil ? convert(event.locationInWindow, from: nil) : nil)
    }

    /// Shows a menu at a point of the page (a headless grid: none).
    var popUpMenu: (NSMenu, CGPoint, NSView) -> Void = { $0.popUp(positioning: nil, at: $1, in: $2) }

    /// The context menu for the photo of a cell, which VoiceOver asks for: at its name, which is there whatever the picture's shape.
    fileprivate func showMenu(forCell frame: CGRect) {
        let point = CGPoint(x: frame.midX, y: frame.maxY - 16)
        if let menu = onMenu?(point) { popUpMenu(menu, point, self) }
    }

    @available(macOS 15, *)
    override func showContextMenuForSelection(_ sender: Any?) {
        menuKeyRect = onMenuKey?()
        defer { menuKeyRect = nil }
        super.showContextMenuForSelection(sender)
    }

    override func mouseDown(with event: NSEvent) {
        finishRectangle()  // the mouse was let go where nobody saw it (a question came up)
        (held, pulled, isDraggingOut) = (nil, nil, false)
        let flags = event.modifierFlags
        if flags.contains(.control) { return }  // it asks for a menu
        press = flags.contains(.shift) ? .shift : flags.contains(.command) ? .command : .plain
        if press != .plain { pressesBefore = event.clickCount } else if event.clickCount <= pressesBefore { pressesBefore = 0 }
        let clicks = event.clickCount - pressesBefore
        if clicks > 1 {
            if clicks == 2, let clicked { onDoubleClick?(clicked) }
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
            if press == .plain, let clicked {
                pulled = event
                pulls += 1
                onPull?(clicked, pulls)
            }
        }
        guard press != .plain || clicked == nil else {
            if pulled != nil { pulled = event }
            return
        }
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
        (self.held, pulled) = (nil, nil)
        if !finishRectangle(), !held.isDrag, press == .plain, held.since > keySince { onClick?() }
    }

    override func magnify(with event: NSEvent) { onPinch?(event.magnification, event.phase, event.locationInWindow) }

    /// The cells have another size with the mouse pressed: a rectangle still to be drawn begins where that was in the window.
    func cellsMoved() {
        if let held, !held.isDrag { self.held?.start = convert(held.at, from: nil) }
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

    /// Drags the files at `urls` out, from where the mouse is by now, with `picture` (a `DragPile`) under it. False when it was let
    /// go first: another photo may have been pulled since, whose files these are not.
    func dragOut(_ urls: [URL], _ picture: CGImage?, pull: Int) -> Bool {
        guard pull == pulls, let event = pulled else { return false }
        (held, pulled) = (nil, nil)  // the drag takes the events of the mouse from here
        let at = convert(event.locationInWindow, from: nil), size = DragPile.size
        let frame = NSRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height)
        var image = picture.map { NSImage(cgImage: $0, size: size) }
        let items = FilePromise.writers(for: urls).map { file in
            let item = NSDraggingItem(pasteboardWriter: file)
            item.setDraggingFrame(frame, contents: image)
            image = nil  // one picture for all
            return item
        }
        if let beginDragOut {
            beginDragOut(items, event)
        } else {
            isDraggingOut = true
            FilePromise.keep(urls, on: beginDraggingSession(with: items, event: event, source: self).draggingPasteboard)
        }
        return true
    }

    /// Escape, or the end of what could be dragged: no drag begins any more. False when there is none, nor one under way, which
    /// ends itself at Escape.
    @discardableResult
    func endPull() -> Bool {
        defer { pulled = nil }
        return pulled != nil || isDraggingOut
    }

    /// Other apps get copies, whatever key is held: none can move or delete the photos, or make links to them. Peekaboo's own
    /// windows get nothing.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        Self.operations(context)
    }

    static func operations(_ context: NSDraggingContext) -> NSDragOperation { context == .outsideApplication ? .copy : [] }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDraggingOut = false
    }

    private func stopScrolling() {
        scrolling?.invalidate()
        (scrolling, newest) = (nil, nil)
    }

    // MARK: VoiceOver

    // What VoiceOver finds (#115): a list of the photos in view, whatever there are beyond. Worked out when it asks: nothing here
    // is made or kept up to date before. The keys and a scroll bring others into view, which it is told at a pause.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { messageInWords?() ?? "Photos" }

    /// The same element for a photo as long as it is in view: VoiceOver's cursor stays on it.
    override func accessibilityChildren() -> [Any]? {
        let photos = photosInView?() ?? []
        guard photos != elements.map(\.photo) else { return elements }
        let known = Dictionary(elements.map { ($0.photo.url, $0) }, uniquingKeysWith: { first, _ in first })
        elements = photos.map { photo in
            guard let element = known[photo.url], element.photo == photo else { return GridElement(photo, on: self) }
            return element
        }
        return elements
    }

    /// The grid closes: none is kept, nor its photo. (One that VoiceOver still has says nothing.)
    func forgetElements() { elements = [] }

    override func accessibilityVisibleChildren() -> [Any]? { accessibilityChildren() }
    override func accessibilitySelectedChildren() -> [Any]? {
        _ = accessibilityChildren()
        return elements.filter { $0.isAccessibilitySelected() }
    }

    private func element(of photo: ImageFile?) -> GridElement? {
        guard let photo else { return nil }
        _ = accessibilityChildren()
        return elements.first { $0.photo == photo }
    }

    override var accessibilityFocusedUIElement: Any? { element(of: photoWithBorder?()) ?? self }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return self }
        return element(of: photoAt?(convert(window.convertPoint(fromScreen: point), from: nil))) ?? self
    }
}

/// A photo in view of the thumbnail grid, as VoiceOver reads it: in the words of the viewer's own (`PhotoInWords`).
final class GridElement: NSAccessibilityElement {
    let photo: ImageFile
    private weak var page: GridPage?

    init(_ photo: ImageFile, on page: GridPage) {
        self.photo = photo
        self.page = page
        super.init()
        setAccessibilityParent(page)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { page?.inWords?(photo)?.name }
    override func accessibilityValue() -> Any? { page?.inWords?(photo)?.state }
    override func isAccessibilitySelected() -> Bool { page?.cell?(photo)?.isSelected ?? false }
    override func isAccessibilityFocused() -> Bool { page?.photoWithBorder?() == photo }
    override func accessibilityFrame() -> NSRect {
        guard let page, let cell = page.cell?(photo) else { return .zero }
        return NSAccessibility.screenRect(fromView: page, rect: cell.frame)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let page, page.cell?(photo) != nil else { return false }
        page.onChoose?(photo)
        return true
    }

    /// Its context menu, beside it. (In a turn of its own: it holds the main thread until it is closed, and VoiceOver waits for the
    /// answer.)
    override func accessibilityPerformShowMenu() -> Bool {
        guard let page, let cell = page.cell?(photo) else { return false }
        DispatchQueue.main.async { page.showMenu(forCell: cell.frame) }
        return true
    }
}

extension GridPage: NSViewContentSelectionInfo {
    @available(macOS 15, *)
    var selectionAnchorRect: NSRect { menuKeyRect ?? .null }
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
