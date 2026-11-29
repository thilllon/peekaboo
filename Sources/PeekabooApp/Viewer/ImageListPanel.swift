import AppKit
import PeekabooCore

/// The image list (`view.image_list`): every image of the browsing set at the right edge of the window, each with its
/// thumbnail and name, picks flagged. The image on screen is the selected row and stays in view; a click shows another.
///
/// Speed first:
/// - Built the first time it opens, never at launch: when it was open at the last quit, the viewer keeps its width for
///   the first frame and builds it once that frame is on screen and the image there is sharp. Closed, it costs nothing.
/// - A view-based table with a fixed row height: only the rows on screen exist and they are reused, at 50 or 50,000
///   images alike. A change of image selects one row and scrolls nothing in the navigation's turn: a step at the edge of
///   the rows in view scrolls one row in the next main-queue turn, and after a far jump (Home, End, `[`, `]`) the list
///   follows once the image is sharp, in a turn of its own, never tiling a screenful of rows in the navigation's turn.
///   A file that leaves the set or comes back (a file operation, an undo, a step on from an un-picked photo in the
///   picks-only view) moves one row. Another browsing set (a rescan, the picks-only view) reloads the rows on screen and
///   leaves the rows the user scrolled to where they are; one that an open brings is reloaded once its image is sharp.
///   The rows read the pipeline's set when they need it (`source`) and tell a new one from its revision: the list holds
///   no array, so a restamp never copies the set and a replaced set is never freed on the main thread here.
/// - Rows are layers (thumbnail, name, flag): no controls and no view drawing; text is rasterised off the main thread.
/// - Thumbnails come from `ThumbnailLoader`: rows on screen only, off the main thread, paused while the viewer decodes
///   the image on screen, decoding a file only when the viewer's pipeline is idle.
/// - It never takes the keyboard focus: every key stays the viewer's.
final class ImageListPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let width: CGFloat = 240
    static let rowHeight: CGFloat = 48
    /// Thumbnails are made at twice the row height in pixels: sharp on a Retina screen.
    static let thumbnailPixels = Int(2 * rowHeight)
    static let background = NSColor(white: 0.07, alpha: 1)

    let table = ImageListTable()
    let scrollView = NSScrollView()
    let thumbnails: ThumbnailLoader
    /// Shows `files[row]`: a click on a row (main thread).
    var onSelect: ((Int) -> Void)?
    /// Whether `file` is a pick (the viewer's picks).
    var isPick: (ImageFile) -> Bool = { _ in false }
    /// The name a row shows for `file`: the viewer's, with its folder's when the set spans several (as in the HUD).
    var displayName: (ImageFile) -> String = { $0.name }
    /// The browsing set (the pipeline's), read when a row needs it.
    var source: () -> [ImageFile] = { [] }
    /// Where a file is in the browsing set (the pipeline's lookup by name, O(1)); nil when it is not there.
    var position: (URL) -> Int? = { _ in nil }
    /// The browsing set the rows show.
    var files: [ImageFile] { source() }
    /// The row of the image on screen (-1: none).
    private(set) var selectedRow = -1
    /// How many times every row in view was made anew (`reload`; tests).
    private(set) var reloadCount = 0
    /// How many cells the table asked for (`tableView(_:viewFor:row:)`: a row that came into view, a reload of rows;
    /// tests).
    private(set) var cellRequests = 0
    /// Its file: another set that keeps it on screen does not scroll the list.
    private var selectedURL: URL?
    /// The revision of the set the rows show (`ImagePipeline.filesRevision`; nil: none shown yet).
    private var shownRevision: Int?
    /// How many rows the table was told of (at the last reload, and by each row moved in or out since): the table never
    /// counts the set anew between a reload and the next, while the set it shows waits to be reloaded (`reloadPending`).
    private var shownCount = 0
    /// The last update: the browsing set's revision, the position of the image on screen in it, and whether the viewer
    /// decodes that image.
    private var latest = (revision: 0, index: 0, viewerBusy: false)
    /// The revision of the last set that replaced the browsing set (an open: `setReplaced`).
    private var replacedRevision: Int?
    /// A set that replaced the browsing set came while the viewer decodes the image on screen (`update`): the rows show
    /// the set before, take no click and select nothing until they are reloaded, once that image is sharp, in a
    /// main-queue turn of its own (`reloadScheduled`), so that its first and sharp frames never wait behind a screenful
    /// of rows made anew.
    private var reloadPending = false
    private var reloadScheduled = false
    /// The selected row is out of view and waits to be scrolled to (`select`): once the viewer no longer decodes the
    /// image on screen, in a main-queue turn of its own (`scrollScheduled`).
    private var scrollPending = false
    private var scrollScheduled = false
    /// The selected row is at the edge of the rows in view or next to them (a step) and is scrolled to in the next
    /// main-queue turn (`scrollStep`).
    private var stepScheduled = false
    /// The rows the user saw at the last reload, from the first the title bar leaves uncovered: each one's file and how
    /// far the view's top is from its top. Read from the rows' cells, which a reload discards until the next layout: a
    /// second reload before it keeps these.
    private var anchors: [(url: URL, offset: CGFloat)] = []
    private let separator = CALayer()
    private var observers: [NSObjectProtocol] = []

    init(thumbnails: ThumbnailLoader) {
        self.thumbnails = thumbnails
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 400))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor
        separator.backgroundColor = CGColor(gray: 1, alpha: 0.1)
        separator.actions = ImageListCell.noActions
        layer?.addSublayer(separator)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("image"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Self.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.selectionHighlightStyle = .none
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.onClick = { [weak self] row in self?.clicked(row) }
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .none
        // The panel's layer is the background: nothing behind the rows is drawn on the CPU.
        scrollView.drawsBackground = false
        // Below the title bar in a window, from the top in full screen; rows scroll on under the bar.
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.frame = NSRect(x: 1, y: 0, width: bounds.width - 1, height: bounds.height)
        scrollView.autoresizingMask = [.width, .height]
        addSubview(scrollView)
        table.sizeLastColumnToFit()

        thumbnails.onLoaded = { [weak self] file, entry in self?.loaded(file, entry) }
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                                queue: nil) { [weak self] _ in
            self?.requestThumbnailsOnScreen()
        })
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    override func layout() {
        super.layout()
        layoutSeparator()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutSeparator()
    }

    private func layoutSeparator() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        separator.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        CATransaction.commit()
    }

    // MARK: Following the viewer

    /// Follow the viewer: the browsing set's `revision` (`ImagePipeline.filesRevision`), the image on screen at `index`,
    /// and whether the viewer is decoding that image (no thumbnail starts meanwhile, and a selected row out of view
    /// waits to be scrolled to). The same set only checks the rows' picks, and another image selects its row (`select`).
    /// Another set reloads the rows on screen; with the same image on screen (a rescan, the picks-only view) the rows
    /// the user scrolled to stay where they are, and the selected row stays in view if it was. A set that replaced the
    /// browsing set while the viewer decodes the image on screen (an open: `setReplaced`) is reloaded once that image is
    /// sharp, in a turn of its own. A set that differs by one file (a file operation, an undo) moved its rows already
    /// (`setChanged`).
    func update(revision: Int, index: Int, viewerBusy: Bool) {
        thumbnails.isPaused = viewerBusy
        latest = (revision, index, viewerBusy)
        let files = self.files
        let url = files.indices.contains(index) ? files[index].url : nil
        let row = url == nil ? -1 : index
        if revision == shownRevision {
            refreshPicks()
            select(row, url: url)
        } else if reloadPending || (viewerBusy && shownRevision != nil && revision == replacedRevision) {
            reloadPending = true
        } else {
            reload(revision: revision, row: row, url: url)
        }
        guard !viewerBusy else { return }
        if reloadPending {
            scheduleReload()
        } else if scrollPending {
            scheduleScroll()
        }
    }

    /// The browsing set turned from revision `from` into `to` by one file alone (`ViewerWindowController.setFiles`): it
    /// left the set at `row` (`removed`, the set's position before), came into it at `row` (`inserted`), or none did
    /// (`same`).
    /// If the rows show `from`, they follow by that one row (`NSTableView.removeRows` / `insertRows`): the others keep
    /// their row views and their contents, and those in view stay where they are when the row was above them; a row in
    /// view lets the rows below it move up or down. Instead of a reload, which makes every row in view again (13 ms of
    /// main thread with their names drawn again, in the turn of a file operation on the photo on screen or of a step on
    /// from an un-picked photo in the picks-only view, against 2 ms closed).
    func setChanged(_ change: SetChange, from: Int, to: Int) {
        guard shownRevision == from, !reloadPending else { return }
        switch change {
        case .removed(let row):
            guard row >= 0, row < shownCount else { return }
            let above = row < firstRowInView
            shownRevision = to
            shownCount -= 1
            // The table drops the selection of a row it removes and moves those after it up.
            if selectedRow == row { selectedRow = -1 } else if selectedRow > row { selectedRow -= 1 }
            table.removeRows(at: IndexSet(integer: row), withAnimation: [])
            if above { scrollBy(rows: -1) }
        case .inserted(let row):
            guard row >= 0, row <= shownCount else { return }
            let above = row < firstRowInView
            shownRevision = to
            shownCount += 1
            if selectedRow >= row { selectedRow += 1 }
            table.insertRows(at: IndexSet(integer: row), withAnimation: [])
            if above { scrollBy(rows: 1) }
        case .appended(let count):
            // Below every row (a tree's next folders, #120): the table counts them, the rows in view stay as they are.
            guard count > 0 else { return }
            shownRevision = to
            shownCount += count
            table.noteNumberOfRowsChanged()
        case .same:
            shownRevision = to
        }
    }

    /// The browsing set was replaced, now at `revision` (an open: `ViewerWindowController.replaceFiles`). While the viewer
    /// decodes the image on screen, its rows wait (`update`).
    func setReplaced(revision: Int) { replacedRevision = revision }

    /// How the browsing set changed (`setChanged`).
    enum SetChange: Equatable {
        case removed(Int)
        case inserted(Int)
        /// This many files came at the end of the set.
        case appended(Int)
        /// The same files.
        case same
    }

    /// The list opens again: a set left waiting to be reloaded is reloaded and the selected row comes into view at once
    /// (the rows are laid out anew anyway), and rows on screen whose thumbnail was cancelled when it closed ask for it
    /// again.
    func opened() {
        if reloadPending {
            reloadLatest()
        } else if scrollPending, selectedRow >= 0, selectedRow < table.numberOfRows {
            scrollPending = false
            table.scrollRowToVisible(selectedRow)
        }
        requestThumbnailsOnScreen()
    }

    /// The list closed: nothing more is made for it.
    func closed() { thumbnails.cancelAll() }

    /// Select `row`, the image on screen. A row in view is scrolled to at once (wholly in view, nothing moves). A row at
    /// the edge of the rows in view or next to them (a step there) is scrolled to in the next main-queue turn: the table
    /// tiles one row and the commit draws its name (1–1.5 ms of main thread), after the navigation's turn, which showed
    /// the image, and its HUD. A row farther away (Home, End, a jump) is only selected: scrolling to it would tile and
    /// commit a screenful of rows (5–6 ms of main thread) in the navigation's turn, ahead of the decode of the image it
    /// shows. It is scrolled to once that image is sharp (`update`), in a turn of its own.
    private func select(_ row: Int, url: URL?) {
        selectedURL = url
        guard row != selectedRow else { return }
        selectedRow = row
        guard row >= 0 else {
            scrollPending = false
            table.deselectAll(nil)
            return
        }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        let inView = table.rows(in: table.visibleRect)
        scrollPending = row < inView.location - 1 || row > inView.location + inView.length
        guard !scrollPending else { return }
        if table.visibleRect.contains(table.rect(ofRow: row)) {
            table.scrollRowToVisible(row)
        } else {
            scrollStep()
        }
    }

    /// Scroll to the selected row in the next main-queue turn, if it is still next to the rows in view (a far jump since
    /// waits for its own scroll). Closed meanwhile, the list scrolls to it when it opens again.
    private func scrollStep() {
        guard !stepScheduled else { return }
        stepScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stepScheduled = false
            let row = self.selectedRow
            guard !self.scrollPending, !self.reloadPending, row >= 0, row < self.table.numberOfRows else { return }
            guard !self.isHiddenOrHasHiddenAncestor else {
                self.scrollPending = true
                return
            }
            self.table.scrollRowToVisible(row)
        }
    }

    /// Scroll to the selected row in a main-queue turn of its own, once however many updates ask: after the turn that
    /// made the image on screen sharp.
    private func scheduleScroll() {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollScheduled = false
            // Closed meanwhile: it is scrolled to when the list opens again. Decoding again (another far jump): once
            // that image is sharp.
            guard self.scrollPending, !self.latest.viewerBusy, !self.isHiddenOrHasHiddenAncestor else { return }
            self.scrollPending = false
            guard self.selectedRow >= 0, self.selectedRow < self.table.numberOfRows else { return }
            self.table.scrollRowToVisible(self.selectedRow)
        }
    }

    /// Reload the set that waits to be (`reloadPending`) in a main-queue turn of its own, once however many updates ask:
    /// after the turn that made the image on screen sharp.
    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            // Closed meanwhile: it is reloaded when the list opens again. Decoding again: once that image is sharp.
            guard self.reloadPending, !self.latest.viewerBusy, !self.isHiddenOrHasHiddenAncestor else { return }
            self.reloadLatest()
        }
    }

    /// Reload the set of the last update, with its image on screen selected.
    private func reloadLatest() {
        reloadPending = false
        let files = self.files
        let url = files.indices.contains(latest.index) ? files[latest.index].url : nil
        reload(revision: latest.revision, row: url == nil ? -1 : latest.index, url: url)
    }

    /// Show another set (its `revision`) with `row`, the image on screen, selected.
    private func reload(revision: Int, row: Int, url: URL?) {
        let sameImage = shownRevision != nil && url != nil && url == selectedURL
        // A far jump's row waiting to be scrolled to (`select`) still is with the same image on screen.
        let scrollWaits = sameImage && scrollPending
        shownRevision = revision
        // What the user sees until the reload: rows of the previous set (or, reloaded since the last layout, what the
        // last reload kept).
        anchors = sameImage ? (rowsInView() ?? anchors) : []
        let selectionInView = selectedRow >= 0 && isOnScreen(selectedRow)
        shownCount = files.count
        reloadCount += 1
        table.reloadData()
        selectedURL = url
        selectedRow = row
        scrollPending = false
        guard row >= 0 else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        // Another image: its row is shown at once (the rows in view are laid out anew wherever the list is).
        guard sameImage else {
            table.scrollRowToVisible(row)
            return
        }
        // Every row the user saw left the set (another set altogether): show the image on screen.
        if !keepAnchors() || selectionInView {
            table.scrollRowToVisible(row)
        } else {
            scrollPending = scrollWaits
        }
    }

    /// The rows in view, each one's file and how far the view's top is from its top: from the first row the title bar
    /// does not cover down, then those under the bar. Nil when the table holds no cell there (reloaded, not laid out
    /// since).
    private func rowsInView() -> [(url: URL, offset: CGFloat)]? {
        let top = scrollView.contentView.bounds.minY
        let uncovered = top + scrollView.contentInsets.top
        var below: [(url: URL, offset: CGFloat)] = [], under: [(url: URL, offset: CGFloat)] = []
        for row in rowsOnScreen {
            guard let url = cell(at: row)?.file?.url else { continue }
            let rect = table.rect(ofRow: row)
            if rect.maxY > uncovered {
                below.append((url, top - rect.minY))
            } else {
                under.append((url, top - rect.minY))
            }
        }
        let rows = below + under.reversed()
        return rows.isEmpty ? nil : rows
    }

    /// Scroll so that the first of `anchors` still in the set is where it was in view (files came or went above it).
    /// False when none is.
    private func keepAnchors() -> Bool {
        for anchor in anchors {
            guard let row = position(anchor.url), row < table.numberOfRows else { continue }
            let clip = scrollView.contentView
            var bounds = clip.bounds
            bounds.origin.y = table.rect(ofRow: row).minY + anchor.offset
            let origin = clip.constrainBoundsRect(bounds).origin
            if origin != clip.bounds.origin {
                clip.scroll(to: origin)
                scrollView.reflectScrolledClipView(clip)
            }
            return true
        }
        return false
    }

    /// The first row in view that the title bar does not cover (`shownCount` when there is none).
    private var firstRowInView: Int {
        let uncovered = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
        let row = table.row(at: NSPoint(x: table.bounds.midX, y: max(uncovered, 0)))
        return row >= 0 ? row : shownCount
    }

    /// Scroll by `rows` rows: the rows in view stay where they are when one above them left or came in (`setChanged`).
    private func scrollBy(rows: Int) {
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y += CGFloat(rows) * Self.rowHeight
        let origin = clip.constrainBoundsRect(bounds).origin
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    /// The rows on screen (their range in `files`).
    private var rowsOnScreen: Range<Int> {
        let rows = table.rows(in: table.visibleRect)
        let lower = max(rows.location, 0), upper = min(rows.location + rows.length, table.numberOfRows)
        return lower < upper ? lower..<upper : 0..<0
    }

    private func cell(at row: Int) -> ImageListCell? {
        table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageListCell
    }

    /// The names of the rows changed (a folder's images joined by its subfolders' now name their folder, #120): every row
    /// the table holds shows its name anew, without making the rows again (a few dozen strings).
    func refreshNames() {
        table.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? ImageListCell, let file = cell.file else { return }
            cell.setName(displayName(file))
        }
    }

    /// Picks change without another set (P, X, U, an undo, a tag read): every row the table holds shows them, those it
    /// prepared beyond the visible ones too (they come on screen as they are). A few dozen `Set` lookups.
    private func refreshPicks() {
        table.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? ImageListCell, let file = cell.file else { return }
            cell.setPick(isPick(file))
        }
    }

    /// A click on `row`, unless the rows show a set that waits to be reloaded (their positions are not the set's).
    private func clicked(_ row: Int) {
        guard !reloadPending, row >= 0, row < files.count, row != selectedRow else { return }
        onSelect?(row)
    }

    // MARK: Thumbnails

    private func isOnScreen(_ row: Int) -> Bool { table.visibleRect.intersects(table.rect(ofRow: row)) }

    /// Rows that came on screen (scrolling, a reload, the list opening) ask for their thumbnails.
    private func requestThumbnailsOnScreen() {
        guard !isHiddenOrHasHiddenAncestor else { return }
        for row in rowsOnScreen {
            guard let cell = cell(at: row), cell.needsThumbnail, let file = cell.file, let key = cell.key else { continue }
            thumbnails.request(file, key: key)
        }
    }

    private func loaded(_ file: ImageFile, _ entry: ThumbnailLoader.Entry) {
        let key = ThumbnailLoader.key(file)
        table.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? ImageListCell, cell.key == key else { return }
            cell.setThumbnail(entry)
        }
    }

    // MARK: NSTableViewDataSource, NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { shownCount }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: ImageListRowView.identifier, owner: nil) as? ImageListRowView ?? ImageListRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        cellRequests += 1
        let files = self.files
        guard files.indices.contains(row) else { return nil }
        let cell = tableView.makeView(withIdentifier: ImageListCell.identifier, owner: nil) as? ImageListCell ?? ImageListCell()
        let file = files[row]
        let key = ThumbnailLoader.key(file)
        let entry = thumbnails.cached(key)
        cell.configure(file, name: displayName(file), key: key, pick: isPick(file), thumbnail: entry)
        // Rows the table prepares beyond the visible ones ask once they come on screen.
        if entry == nil, isOnScreen(row) { thumbnails.request(file, key: key) }
        return cell
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        guard let cell = rowView.view(atColumn: 0) as? ImageListCell, cell.needsThumbnail, let key = cell.key else { return }
        thumbnails.cancel(key)
    }
}

/// The image list's table. It never takes the keyboard focus (every key stays the viewer's, and type-select would move
/// the selection), and a click shows the clicked image at once: there is no selection tracking, the selection follows
/// the viewer.
final class ImageListTable: NSTableView {
    var onClick: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The table draws nothing itself (no background, grid or drop feedback here): the panel's layer shows through, and
    /// a change of selection redraws no part of the table on the CPU.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    override func mouseDown(with event: NSEvent) {
        // The strip under the title bar moves the window, as it does over the image.
        if let window, window.styleMask.contains(.titled), !window.styleMask.contains(.fullScreen),
           event.locationInWindow.y > window.contentLayoutRect.maxY {
            window.performDrag(with: event)
            return
        }
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { onClick?(row) }
    }
}

/// A row of the image list: the selection is a layer (no drawing on the CPU when it moves).
final class ImageListRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("imageRow")
    private let highlight = CALayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: ImageListPanel.width, height: ImageListPanel.rowHeight))
        identifier = Self.identifier
        wantsLayer = true
        highlight.actions = ImageListCell.noActions
        highlight.cornerRadius = 5
        highlight.isHidden = true
        layer?.addSublayer(highlight)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var wantsUpdateLayer: Bool { true }

    /// Resolves the accent colour for the (dark) appearance; set only when it changes (a selection change asks again).
    override func updateLayer() {
        let colour = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
        if highlight.backgroundColor != colour { highlight.backgroundColor = colour }
    }

    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            highlight.isHidden = !isSelected
        }
    }

    override func layout() {
        super.layout()
        highlight.frame = bounds.insetBy(dx: 4, dy: 1)
    }

    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
}

/// The contents of a row, all layers: the thumbnail (a placeholder until it is made), the name (truncated in the middle)
/// and the Pick flag.
final class ImageListCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("imageCell")
    /// Layers change in the frame they are set, never animated.
    static let noActions: [String: CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull(),
        "string": NSNull(), "backgroundColor": NSNull(), "contentsScale": NSNull(), "onOrderIn": NSNull(),
        "onOrderOut": NSNull(), "sublayers": NSNull(),
    ]
    private static let thumbnailSide: CGFloat = 40
    private static let font = NSFont.systemFont(ofSize: 12)
    private static let placeholder = CGColor(gray: 1, alpha: 0.08)

    private(set) var file: ImageFile?
    /// `ThumbnailLoader.key(file)`.
    private(set) var key: NSString?
    /// No thumbnail yet: it was asked for, or is once the row is on screen.
    private(set) var needsThumbnail = true
    private(set) var isPick = false
    private let thumbnail = CALayer()
    private let name = CATextLayer()
    private let flag = CATextLayer()
    /// Width over height of the thumbnail shown (nil: the placeholder).
    private var aspect: CGFloat?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: ImageListPanel.width, height: ImageListPanel.rowHeight))
        identifier = Self.identifier
        wantsLayer = true
        for sublayer in [thumbnail, name, flag] {
            sublayer.actions = Self.noActions
            layer?.addSublayer(sublayer)
        }
        // Text is rasterised off the main thread when the layer tree is committed (as the HUD's).
        name.drawsAsynchronously = true
        flag.drawsAsynchronously = true
        thumbnail.contentsGravity = .resize
        thumbnail.cornerRadius = 3
        thumbnail.masksToBounds = true
        thumbnail.backgroundColor = Self.placeholder
        name.font = Self.font
        name.fontSize = Self.font.pointSize
        name.foregroundColor = CGColor(gray: 1, alpha: 0.88)
        name.truncationMode = .middle
        name.isWrapped = false
        name.alignmentMode = .left
        flag.string = "⚑"
        flag.font = Self.font
        flag.fontSize = 13
        flag.foregroundColor = CGColor(red: 1, green: 0.84, blue: 0.45, alpha: 1)
        flag.alignmentMode = .center
        flag.isHidden = true
        updateScale()
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    /// Show `file` under `shown` (its name, or its folder's and its own).
    func configure(_ file: ImageFile, name shown: String, key: NSString, pick: Bool,
                   thumbnail entry: ThumbnailLoader.Entry?) {
        self.file = file
        self.key = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        name.string = shown
        applyPick(pick)
        applyThumbnail(entry)
        CATransaction.commit()
        setAccessibilityLabel(shown)
    }

    func setName(_ shown: String) {
        guard name.string as? String != shown else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        name.string = shown
        CATransaction.commit()
        setAccessibilityLabel(shown)
    }

    func setThumbnail(_ entry: ThumbnailLoader.Entry?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyThumbnail(entry)
        CATransaction.commit()
    }

    func setPick(_ pick: Bool) {
        guard pick != isPick else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyPick(pick)
        CATransaction.commit()
    }

    private func applyPick(_ pick: Bool) {
        isPick = pick
        flag.isHidden = !pick
        setAccessibilityValue(pick ? "Pick" : nil)
    }

    private func applyThumbnail(_ entry: ThumbnailLoader.Entry?) {
        needsThumbnail = entry == nil
        let image = entry?.image
        thumbnail.contents = image
        thumbnail.backgroundColor = image == nil ? Self.placeholder : nil
        aspect = image.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) }
        layoutLayers()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutLayers()
        CATransaction.commit()
    }

    /// Everything is centred vertically, so the same frames hold whether the layer tree is flipped or not.
    private func layoutLayers() {
        let side = Self.thumbnailSide
        let box = CGRect(x: 10, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        if let aspect {
            let width = aspect >= 1 ? side : (side * aspect).rounded()
            let height = aspect >= 1 ? (side / aspect).rounded() : side
            thumbnail.frame = CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
        } else {
            thumbnail.frame = box
        }
        let line = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        let flagWidth: CGFloat = 20
        let textX = box.maxX + 10
        name.frame = CGRect(x: textX, y: ((bounds.height - line) / 2).rounded(),
                            width: max(bounds.width - textX - flagWidth - 8, 10), height: line)
        flag.frame = CGRect(x: bounds.width - flagWidth - 6, y: ((bounds.height - line - 2) / 2).rounded(),
                            width: flagWidth, height: line + 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for sublayer in [thumbnail, name, flag] where sublayer.contentsScale != scale { sublayer.contentsScale = scale }
    }
}
