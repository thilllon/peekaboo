import AppKit
import PeekabooCore

/// The window of the thumbnail grid. Headless (tests): its frame stays where it is put, off every screen (`Presentation`).
final class GridWindow: NSWindow {
    var staysOffScreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        staysOffScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// The thumbnail grid (`view.grid`, #115): every photo of the browsing set in rows, the photo on screen with a border.
///
/// It is a second view of what the viewer browses and has no set, no position and no mark of its own: it reads the
/// viewer's (`tiles.files`, `cursor`), and a click or a key there moves the viewer, which moves the border. Nothing of it
/// exists before it is first opened; closed, it keeps its empty window alone.
///
/// With the grid in front everything happens in the turn of the key. With the viewer in front its photo goes first: in the
/// turn of a step only the border moves, and what else there is to do (another set, a scroll to the border) waits until the
/// photo is sharp and then has a turn of its own.
final class GridWindowController: NSWindowController, NSWindowDelegate {
    /// The name the interactive window's frame is saved and restored under; a headless one keeps none (#182).
    static let frameAutosaveName = "PeekabooGrid"
    /// The pictures kept, in bytes: some 600 of the first size at 2x.
    static let pictureBytes = 128 << 20
    /// The sizes of the cells, in points, that `zoom.in`, `zoom.out` and a pinch go through, and the first one. `zoom.fit` takes
    /// whatever is between them.
    static let sides: [CGFloat] = [96, 128, 160, 200, 256, 320, 400, 512]
    static let firstSide: CGFloat = 160

    let presentation: Presentation
    let tiles: PhotoTiles
    let toast = Toast()
    /// How many photos are selected, at the bottom of the page while there are any: the title is cut short in a small window, is
    /// not there in full screen, and has letters of one size.
    let count = TextBox(cornerRadius: 8, alpha: 0.8)
    var selected = 0 {
        didSet {
            guard selected != oldValue else { return }
            showCount()
            if selected == 0 || oldValue == 0 { makeRoom() }
        }
    }
    /// Where a photo is in the browsing set by now; nil: gone.
    var position: (ImageFile) -> Int? = { _ in nil }
    /// The photo that a context menu a key asks for is beside.
    var photoForMenu: (() -> Int?)?
    /// It became the window with the keys, and is that no more.
    var onFront: (() -> Void)?, onKeysGone: (() -> Void)?
    var onClose: (() -> Void)?
    /// Other cells are in view, or may be.
    var onShow: (() -> Void)?
    /// A size was chosen, one of `sides`: the next grid begins with it.
    var onSide: ((CGFloat) -> Void)?

    let host = GridHost()
    let page: GridPage
    let scroll = NSScrollView()
    private var observers: [NSObjectProtocol] = []

    /// The browsing set the tiles show (`ImagePipeline.filesRevision`; nil: none, -1: by names it no longer has), and the
    /// newest one, with the photo on screen in it and the steps the user made so far.
    private var shownRevision: Int?
    private var latest = (revision: 0, cursor: 0, step: UInt64(0))
    private var scrollPending = false, catchUpScheduled = false
    /// The clip view is moved here, not by the user.
    private var isLayingOut = false

    /// `side`: the size chosen last (0: none was).
    init(tiles: PhotoTiles, beside viewer: NSWindow?, textSize: HUDStyle, side: CGFloat = 0, presentation: Presentation) {
        self.tiles = tiles
        self.textSize = textSize
        let side = side > 0 ? Self.sides.min { abs($0 - side) < abs($1 - side) } ?? Self.firstSide : Self.firstSide
        self.side = side
        self.presentation = presentation
        page = GridPage(tiles.layer)
        let screen = (viewer?.screen ?? .main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let window = GridWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: true)
        tiles.warmUp(style: .grid(side: side, text: textSize.scaled(1)), scale: window.backingScaleFactor)
        window.staysOffScreen = presentation == .headless
        window.setFrame(screen.insetBy(dx: 40, dy: 40), display: false)
        window.contentMinSize = NSSize(width: 2 * Self.firstSide, height: Self.firstSide)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(cgColor: TilePainter.ground)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.animationBehavior = .none
        // Over a viewer in full screen, in its Space.
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        // Restores the frame saved under the name; named again after `super.init`, which clears it on macOS 26 (#189).
        if presentation == .interactive { window.setFrameAutosaveName(Self.frameAutosaveName) }
        super.init(window: window)
        if presentation == .interactive { window.setFrameAutosaveName(Self.frameAutosaveName) }
        window.delegate = self
        buildContent(in: window)
        if presentation == .headless {
            observers.append(window.keepOffScreen())
            page.beginDragOut = { _, _ in }
            page.popUpMenu = { _, _, _ in }
        }
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    private func buildContent(in window: NSWindow) {
        host.wantsLayer = true
        host.layerContentsRedrawPolicy = .never
        scroll.documentView = page
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.drawsBackground = true
        scroll.backgroundColor = window.backgroundColor
        // One point stays free below the title bar: a scroll view that touches it costs every scrolled frame twice as much
        // (0.74 against 0.37 million instructions; the title bar then follows what scrolls below it).
        scroll.automaticallyAdjustsContentInsets = false  // for the bar it is not under: it moves the page in a resize
        let size = window.contentLayoutRect.size
        host.frame = NSRect(origin: .zero, size: size)
        scroll.frame = NSRect(x: 0, y: 1, width: size.width, height: size.height - 1)
        scroll.autoresizingMask = [.width, .height]
        host.addSubview(scroll)
        for box in [toast.box, count.box] {
            box.zPosition = 1
            host.layer?.addSublayer(box)
        }
        page.onPinch = { [weak self] in self?.pinch(by: $0, phase: $1, at: $2) }
        page.onMenuKey = { [weak self] in
            guard let self, let photo = self.photoForMenu?() else { return .null }
            self.reveal(photo)
            return self.tiles.layout.frame(of: photo)
        }
        window.initialFirstResponder = page
        page.photosInView = { [weak self] in self?.tiles.photosInView.map(\.file) ?? [] }
        page.photoWithBorder = { [weak self] in
            guard let self, self.isUpToDate, let cursor = self.tiles.cursor else { return nil }
            return self.tiles.files()[cursor]
        }
        page.photoAt = { [weak self] in self?.tiles.photo(at: $0) }
        page.cell = { [weak self] photo in
            guard let self, self.isUpToDate, let index = self.position(photo) else { return nil }
            return (self.tiles.layout.frame(of: index), self.tiles.isSelected(index))
        }
        window.contentView = host
        host.onResize = { [weak self] in self?.layOutBoxes() }
        host.onNewScale = { [weak self] in
            self?.layOutBoxes()
            self?.resized()
        }
        // The room for the rows changes with the window, and with a scroller that takes some of it.
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for (name, act) in [(NSView.boundsDidChangeNotification, GridWindowController.scrolled),
                            (NSView.frameDidChangeNotification, GridWindowController.resized)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: clip, queue: nil) { [weak self] _ in
                self.map { act($0)() }
            })
        }
        showFront()
        layOutBoxes()
    }

    // MARK: Showing

    /// In front and key; headless: ordered in out of sight.
    func bringForward() {
        if presentation == .headless { window?.orderInOutOfSight() } else { window?.makeKeyAndOrderFront(nil) }
        isCovered = false
    }

    /// It is the window the keys, the menus and the toasts are for, rather than the viewer's. What had to wait for the viewer
    /// is done now: the keys are for the photo with the border.
    var isInFront = false {
        didSet {
            guard isInFront != oldValue else { return }
            showFront()
            if isInFront { catchUpInTurn() }
        }
    }

    private func showFront() {
        tiles.borderColor = isInFront ? NSColor.controlAccentColor.cgColor : CGColor(gray: 0.55, alpha: 1)
    }

    /// The viewer decodes the photo on screen, which goes first: no picture is begun meanwhile.
    var waitsForViewer = false { didSet { pause() } }
    /// Minimized, hidden or behind other windows: nothing is painted for nobody, nor made. What the viewer did meanwhile is
    /// caught up with when it shows again.
    private(set) var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            pause()
            if isCovered { return tiles.trim() }
            // Of the set of now, laid out while nobody saw it (its size changed): its rows are painted in this turn.
            if shownRevision == latest.revision { scrolled() }
            catchUpInTurn()
        }
    }

    private func pause() {
        tiles.isPaused = isCovered || latest.revision != shownRevision && shownRevision != nil
        tiles.loader.isPaused = isCovered || waitsForViewer
    }

    /// It was covered, minimized or hidden (the app too), or shows again. (Closed it is none of these. A headless window shows
    /// as long as it is ordered in.)
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard shownRevision != nil, let window else { return }
        isCovered = !window.isVisible || window.isMiniaturized
            || presentation == .interactive && !window.occlusionState.contains(.visible)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        isCovered = false
        page.keySince = ProcessInfo.processInfo.systemUptime
        onFront?()
    }

    func windowDidResignKey(_ notification: Notification) { onKeysGone?() }

    /// Closed with the viewer while it asks something: the answer is no.
    override func close() {
        if let window, let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        page.finishRectangle()
        page.endPull()
        page.forgetElements()
        onClose?()
        tiles.close()
        showsWholeSet = false
        shownRevision = nil
        scrollPending = false
        isCovered = false
    }

    /// The size of the names, the toasts and the number selected (`[hud] font_size`, #128).
    var textSize: HUDStyle {
        didSet {
            guard textSize != oldValue else { return }
            layOutBoxes()
            resized()
        }
    }

    private func layOutBoxes() {
        toast.setScale(scale)
        toast.layout(in: host.bounds.size, top: 0, style: textSize)
        count.setScale(scale)
        count.text.string = nil
        showCount()
    }

    private func showCount() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        count.box.isHidden = selected == 0
        guard selected > 0 else { return }
        let size = host.bounds.size, text = ViewerWindowController.grouped(selected) + " selected"
        if let shown = count.text.string as? NSAttributedString, shown.length == text.utf16.count {
            // As wide as the one before, whose box fits: a rectangle that is drawn changes the number with every photo.
            count.text.string = NSAttributedString(string: text, attributes: shown.attributes(at: 0, effectiveRange: nil))
            return
        }
        count.set(style: textSize, maxWidth: size.width - 20, wraps: false) { style in
            NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: style.scaled(13), weight: .semibold), .foregroundColor: NSColor.white,
            ])
        }
        count.box.frame.origin = CGPoint(x: ((size.width - count.box.bounds.width) / 2).rounded(),
                                         y: size.height - count.box.bounds.height - 10)
    }

    // MARK: Following the viewer

    /// Follow the viewer: its browsing set (`ImagePipeline.filesRevision`) and the photo on screen in it, which `step` counts
    /// the user's steps to. It says so after every step and change of the set, and again once the photo is sharp
    /// (`waitsForViewer`).
    func follow(revision: Int, cursor: Int, step: UInt64) {
        if step != latest.step { scrollPending = true }
        latest = (revision, cursor, step)
        if shownRevision == nil { return layOut() }  // it opens
        if revision != shownRevision { pause() } else { tiles.setCursor(cursor) }
        catchUpInTurn()
    }

    /// The photos are named after their folders now, or no more.
    func namesChanged() {
        guard shownRevision != nil else { return }
        shownRevision = -1
        follow(revision: latest.revision, cursor: latest.cursor, step: latest.step)
    }

    /// What there is to catch up with now, or, with the viewer in front, in a turn of its own once the photo is sharp.
    private func catchUpInTurn() {
        if isInFront { return catchUp() }
        guard !isCovered, !waitsForViewer, !catchUpScheduled, scrollPending || latest.revision != shownRevision else { return }
        catchUpScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.catchUpScheduled = false
            // (Another step since: its photo first. The viewer says so when that is sharp.)
            if self.isInFront || !self.waitsForViewer { self.catchUp() }
        }
    }

    /// (It may have been closed since: then it shows nothing until it opens again.)
    private func catchUp() {
        guard !isCovered, let shownRevision else { return }
        if latest.revision != shownRevision { layOut() } else if scrollPending { reveal(latest.cursor) }
    }

    private func resized() {
        if shownRevision != nil, !isLayingOut { layOut() }
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// A photo that stays where it is on screen while the cells get another size, the window another width or the set other
    /// photos.
    private struct Stay {
        /// The middle of its cell was so far below the top of what is in view, with cells of `side`.
        var photo: Int, middle: CGFloat, side: CGFloat
        /// The border then, and the pointer of the pinch that chose the photo.
        var cursor: Int?, pointer: CGPoint?
        /// The border is in view, as it was then or as the last size chosen has it.
        var showsBorder: Bool
        /// What was in view reached so far below the last row (`pageHeight`).
        var room: CGFloat
        /// Where the page has stood since.
        var y: CGFloat = 0
    }
    /// Of the last change. The next one goes on with it unless the page was scrolled since or the border moved: however often the
    /// cells grow and shrink, at an end of the page too, it is where it was once they have the size they had. (A size may bring the
    /// border into view and the next one take it out again. After another window, another set or the whole set the border counts
    /// by where it is.)
    private var stay: Stay?

    /// The photo under the `pointer` of a pinch, else the one with the border if it is in view, else the first one there that is
    /// still in the set (one whose upper half is out of view only if there is no other).
    private func photoThatStays(isNewSet: Bool, cursor: Int?, pointer: CGPoint?) -> Stay? {
        guard shownRevision != nil else { return nil }
        let view = scroll.contentView.bounds, before = tiles.layout, side = before.cell.height
        let border = tiles.cursor.flatMap { $0 < before.count ? before.frame(of: $0) : nil }.flatMap { $0.intersects(view) ? $0 : nil }
        if !isNewSet, let stay, stay.y == view.minY, stay.cursor == tiles.cursor, stay.pointer == pointer,
           stay.showsBorder == (border != nil) { return stay }
        let rows = before.size.height, room = rows > view.height ? max(0, min(view.maxY, page.frame.height) - rows) : 0
        func stays(_ photo: Int, _ cell: CGRect) -> Stay {
            Stay(photo: photo, middle: cell.midY - view.minY, side: side, cursor: cursor, pointer: pointer, showsBorder: border != nil,
                 room: room)
        }
        if !isNewSet, let photo = pointer.flatMap({ before.index(at: page.convert($0, from: nil)) }) {
            return stays(photo, before.frame(of: photo))
        }
        if let border, let cursor { return stays(cursor, border) }
        let there = tiles.photosInView.lazy.compactMap { photo in
            self.position(photo.file).map { stays($0, CGRect(x: 0, y: photo.top, width: side, height: side)) }
        }
        return there.first { $0.middle >= 0 } ?? there.first
    }

    /// The rows for so many photos. They have the whole width if all of them are in view, else what a scroller leaves of it (all but
    /// where a mouse is attached or scroll bars always show). No cell is wider than that: in the whole width it would be larger
    /// than beside the scroller, and too large for the window to do without one.
    private func layout(of count: Int) -> TileLayout {
        let room = scroll.bounds.size
        let beside = NSScrollView.contentSize(forFrameSize: room, horizontalScrollerClass: nil, verticalScrollerClass: NSScroller.self,
                                              borderType: .noBorder, controlSize: .regular, scrollerStyle: scroll.scrollerStyle).width
        let side = showsWholeSet ? TileLayout.side(fitting: count, in: room) : min(side, max(Self.sides[0], beside.rounded(.down)))
        let layout = TileLayout.grid(count: count, side: side, width: room.width)
        guard beside < room.width, layout.size.height > room.height else { return layout }
        return .grid(count: count, side: side, width: beside)
    }

    /// The rows for the set, the size of the cells and of the letters, and the width there are now. `pointer`: of a pinch, in the
    /// window.
    private func layOut(around pointer: CGPoint? = nil) {
        let clip = scroll.contentView, view = clip.bounds
        let isNewSet = latest.revision != shownRevision
        let count = tiles.files().count, cursor = latest.cursor < count ? max(0, latest.cursor) : nil
        let layout = layout(of: count), side = layout.cell.height
        // Without one (the grid opens, or another folder) the border comes into the middle.
        stay = photoThatStays(isNewSet: isNewSet, cursor: cursor, pointer: pointer)
        shownRevision = latest.revision
        tiles.set(layout: layout, style: .grid(side: side, text: textSize.scaled(1)), scale: scale, isNewSet: isNewSet)
        tiles.setCursor(cursor)
        pause()
        var y = view.minY
        if let stay {
            let cell = layout.frame(of: stay.photo)
            y = cell.midY - stay.middle
            // In another size all of it is in view, or its upper edge where it is higher than that.
            if side != stay.side { y = min(max(y, cell.maxY - view.height), cell.minY) }
        } else if let cursor {
            y = layout.frame(of: cursor).midY - view.height / 2
        }
        // On a whole point: the middle of the window may be between two, which at one pixel a point blurs every name. (On a pixel
        // while only the cells and the width change: a wheel may have left the page there.)
        let unit = isNewSet || stay == nil ? 1 : scale
        y = max(0, (y * unit).rounded() / unit)
        let room = stay.map { $0.side == side ? $0.room : 0 } ?? 0
        let height = pageHeight(layout, CGRect(x: 0, y: y, width: view.width, height: view.height), atMost: layout.size.height + room)
        y = min(y, height - view.height)
        isLayingOut = true
        page.setFrameSize(NSSize(width: layout.size.width, height: height))
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        isLayingOut = false
        stay?.y = clip.bounds.minY
        tiles.show(clip.bounds, heading: heading(to: y))
        onShow?()
        if scrollPending, let cursor { reveal(cursor) }
    }

    /// The page is as long as its rows, or as what is in view. While photos are selected it ends below the box that says how many,
    /// or the names of the last row would stay under that; and until somebody scrolls away from there, or the photos would jump
    /// (`atMost`: as long as the page is, or was in this size).
    /// Another length is 0.26 M instructions of work: only once the end is a screenful away. (Not where every row is in view: a page a
    /// little longer may bring a scroller, and rows of fewer photos with it.)
    private func pageHeight(_ layout: TileLayout, _ view: CGRect, atMost: CGFloat) -> CGFloat {
        let rows = layout.size.height
        guard rows > view.height else { return view.height }
        let whole = rows + count.box.bounds.height + 20
        guard selected > 0 else { return max(rows, min(view.maxY, atMost, whole)) }
        return page.frame.height == whole || view.maxY > rows - view.height ? whole : rows
    }

    private func makeRoom() {
        guard !isLayingOut, shownRevision == latest.revision else { return }  // (else its rows are laid out soon)
        let height = pageHeight(tiles.layout, scroll.contentView.bounds, atMost: page.frame.height)
        guard page.frame.height != height else { return }
        page.setFrameSize(NSSize(width: page.frame.width, height: height))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// The cells are those of the viewer's set of now: not for the moment until they are laid out for a new one.
    private var isUpToDate: Bool { shownRevision == latest.revision }

    /// The cells in view: others are other elements for VoiceOver.
    struct Cells: Equatable { var rows: Range<Int>, layout: TileLayout, revision: Int? }
    var cells: Cells { Cells(rows: tiles.layout.tiles(in: scroll.contentView.bounds), layout: tiles.layout, revision: shownRevision) }

    /// Whether any of the photo is in view.
    func shows(_ photo: Int) -> Bool { tiles.layout.frame(of: photo).intersects(scroll.contentView.bounds) }

    /// Scrolls by as little as shows the photo's row: none if it is in view.
    private func reveal(_ photo: Int) {
        scrollPending = false
        let clip = scroll.contentView, view = clip.bounds, row = tiles.layout.frame(of: photo)
        guard row.minY < view.minY || row.maxY > view.maxY else { return }
        let y = row.minY < view.minY ? row.minY : row.maxY - view.height
        clip.scroll(to: NSPoint(x: 0, y: max(0, y)))
        scroll.reflectScrolledClipView(clip)
    }

    /// Where the page was, for the way it moves.
    private var lastY: CGFloat = 0, lastHeading = 1

    private func heading(to y: CGFloat) -> Int {
        if y != lastY { lastHeading = y < lastY ? -1 : 1 }
        lastY = y
        return lastHeading
    }

    private func scrolled() {
        guard !isLayingOut, let shownRevision else { return }
        // The tiles are of a set the viewer has left: the new one first.
        if shownRevision != latest.revision { return layOut() }
        let view = scroll.contentView.bounds
        tiles.show(view, heading: heading(to: view.minY))
        makeRoom()
        onShow?()
    }

    /// The whole rows in view.
    var rowsInView: Int { max(1, Int(scroll.contentView.bounds.height / tiles.layout.cell.height)) }

    // MARK: Sizes

    /// The size chosen last.
    private var side: CGFloat
    /// The cells are as large as has every photo of the set in view, whichever these are and however large the window is by then:
    /// until a size is chosen or the grid closes.
    private(set) var showsWholeSet = false

    /// `zoom.in` (`larger`) and `zoom.out`: the next of `sides` from the size there is.
    func zoom(larger: Bool) {
        let now = tiles.layout.cell.height
        if let next = larger ? largerSides.first : Self.sides.last(where: { $0 < now }) { choose(next) }
    }

    /// Those larger than the cells are; none when these are as wide as the window and would be larger in a wider one.
    private var largerSides: ArraySlice<CGFloat> {
        let now = tiles.layout.cell.height
        return !showsWholeSet && now < side ? [] : Self.sides.drop { $0 <= now }
    }

    private func choose(_ side: CGFloat, around pointer: CGPoint? = nil) {
        self.side = side
        showsWholeSet = false
        onSide?(side)
        layOut(around: pointer)
        stay?.showsBorder = tiles.cursor.map(shows) ?? false
        page.cellsMoved()
    }

    /// `zoom.fit`. False when there are too many photos for that: then the cells are the smallest.
    func showWholeSet() -> Bool {
        showsWholeSet = true
        layOut()
        page.cellsMoved()
        return tiles.layout.size.height <= scroll.contentView.bounds.height
    }

    /// The size the fingers of a pinch are at.
    private var pinched: CGFloat?

    /// A pinch goes through `sides`, and to each once the fingers are there: to go back they have to come back all the way, so that
    /// a hand that is never quite still does not have the page jump between two sizes.
    func pinch(by amount: CGFloat, phase: NSEvent.Phase, at pointer: CGPoint) {
        guard shownRevision != nil, !page.isDrawing, window?.attachedSheet == nil else { return }
        let now = tiles.layout.cell.height, from = phase.contains(.began) ? now : pinched ?? now
        let asked = min(max(from * (1 + amount), Self.sides[0]), Self.sides[Self.sides.count - 1])
        pinched = phase.contains(.ended) || phase.contains(.cancelled) ? nil : asked
        let next = asked > now ? largerSides.last { $0 <= asked } : Self.sides.first { $0 < now && $0 >= asked }
        if let next { choose(next, around: pointer) }
    }
}
