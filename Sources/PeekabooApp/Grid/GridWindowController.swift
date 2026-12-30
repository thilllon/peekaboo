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
    /// The pictures kept, in bytes: some 600 at 2x.
    static let pictureBytes = 128 << 20
    private static let side: CGFloat = 160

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
    /// It became the window with the keys, and is that no more.
    var onFront: (() -> Void)?, onKeysGone: (() -> Void)?
    var onClose: (() -> Void)?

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

    init(tiles: PhotoTiles, beside viewer: NSWindow?, textSize: HUDStyle, presentation: Presentation) {
        self.tiles = tiles
        self.textSize = textSize
        self.presentation = presentation
        page = GridPage(tiles.layer)
        let screen = (viewer?.screen ?? .main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let window = GridWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: true)
        tiles.warmUp(style: .grid(side: Self.side, text: textSize.scaled(1)), scale: window.backingScaleFactor)
        window.staysOffScreen = presentation == .headless
        window.setFrame(screen.insetBy(dx: 40, dy: 40), display: false)
        window.contentMinSize = NSSize(width: 2 * Self.side, height: Self.side)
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
        onClose?()
        tiles.close()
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

    /// The rows for the set, the width and the size of the letters there are now.
    private func layOut() {
        let clip = scroll.contentView, view = clip.bounds, before = tiles.layout, old = tiles.cursor
        let isNewSet = latest.revision != shownRevision
        let count = tiles.files().count, cursor = latest.cursor < count ? max(0, latest.cursor) : nil
        let layout = TileLayout.grid(count: count, side: Self.side, width: view.width)
        // What stays where it is on screen: the border if it is in view, else the first photo there that is still in the
        // set. Neither (the grid opens, or another folder): the border comes into the middle.
        var kept: (photo: Int, offset: CGFloat)?
        if shownRevision != nil {
            if let old, let cursor, old < before.count, before.frame(of: old).intersects(view) {
                kept = (cursor, before.frame(of: old).minY - view.minY)
            } else {
                kept = tiles.photosInView.lazy.compactMap { photo in
                    self.position(photo.file).map { ($0, photo.top - view.minY) }
                }.first
            }
        }
        shownRevision = latest.revision
        tiles.set(layout: layout, style: .grid(side: Self.side, text: textSize.scaled(1)), scale: scale, isNewSet: isNewSet)
        tiles.setCursor(cursor)
        pause()
        var y = view.minY
        if let kept {
            y = layout.frame(of: kept.photo).minY - kept.offset
        } else if let cursor {
            y = layout.frame(of: cursor).midY - view.height / 2
        }
        // On a whole point: the middle of the window may be between two, which at one pixel a point blurs every name.
        y = max(0, y.rounded())
        let height = pageHeight(layout, CGRect(x: 0, y: y, width: view.width, height: view.height))
        y = min(y, height - view.height)
        isLayingOut = true
        page.setFrameSize(NSSize(width: view.width, height: height))
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        isLayingOut = false
        tiles.show(clip.bounds, heading: heading(to: y))
        // Rows more than fit bring a scroller, and fewer take it away.
        if clip.bounds.width != view.width { return layOut() }
        if scrollPending, let cursor { reveal(cursor) }
    }

    /// The page is as long as its rows, or as what is in view. While photos are selected it ends below the box that says how many,
    /// or the names of the last row would stay under that; and until somebody scrolls away from there, or the photos would jump.
    /// Another length is 0.26 M instructions of work: only once the end is a screenful away. (Not where every row is in view: a page a
    /// little longer may bring a scroller, and rows of fewer photos with it.)
    private func pageHeight(_ layout: TileLayout, _ view: CGRect) -> CGFloat {
        let rows = layout.size.height
        guard rows > view.height else { return view.height }
        let whole = rows + count.box.bounds.height + 20
        guard selected > 0 else { return max(rows, min(view.maxY, page.frame.height, whole)) }
        return page.frame.height == whole || view.maxY > rows - view.height ? whole : rows
    }

    private func makeRoom() {
        guard !isLayingOut, shownRevision == latest.revision else { return }  // (else its rows are laid out soon)
        let height = pageHeight(tiles.layout, scroll.contentView.bounds)
        guard page.frame.height != height else { return }
        page.setFrameSize(NSSize(width: page.frame.width, height: height))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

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
    }

    /// The whole rows in view.
    var rowsInView: Int { max(1, Int(scroll.contentView.bounds.height / Self.side)) }
}
