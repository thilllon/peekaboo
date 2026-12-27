import AppKit
import PeekabooCore

/// The metadata window's panel. Headless (tests): its frame stays where it is put, off every screen (`Presentation`).
final class MetadataPanel: NSPanel {
    var staysOffScreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        staysOffScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// The metadata window (`view.metadata`, ⌘I, #121): every EXIF, IPTC and XMP field of the photo on screen, in
/// sections that stay collapsed or expanded as they were left (`ViewerUIState.collapsedSections`), and a map where the
/// photo has GPS.
///
/// Nothing of it exists until it is first opened. The viewer hands it the photo on screen only once browsing pauses
/// (`ViewerWindowController.metadataCheck`), never at a step; the file's metadata is read on a utility queue
/// (`MetadataReport.read`), and only the latest photo's lands: it sets the rows of one view that draws them
/// (`MetadataListView`). MapKit is loaded when a map first shows (`MapPane`).
final class MetadataWindowController: NSWindowController, NSWindowDelegate {
    typealias Row = MetadataListView.Row

    /// The name the interactive window's frame is saved and restored under; a headless one keeps none (#182).
    static let frameAutosaveName = "PeekabooMetadata"

    let presentation: Presentation
    private let uiState: ViewerUIState
    /// Reads a file's metadata and its sidecars' (tests pass their own); called on `queue`.
    var read: (ImageFile) -> MetadataReport? = { MetadataReport.read($0, place: FileActions.current) }
    /// Makes the map (tests pass their own); nil: no map.
    var makeMap: (NSRect) -> MapPane? = MapPane.make
    /// Called when the window closes (its close button, ⌘I, the viewer's close).
    var onClose: (() -> Void)?

    private let queue = DispatchQueue(label: "peekaboo.metadata", qos: .utility)
    private let list = MetadataListView(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
    private let header = NSTextField(labelWithString: "")
    private var collapsed: Set<String>
    private var offScreenObserver: NSObjectProtocol?

    /// The file asked for last (`asked`: anything was, nil included), and the report shown (of `shownFile`).
    private(set) var requestedFile: ImageFile?
    private var asked = false
    /// The listing whose names the read under way goes by (`FileActions.listing`, #125); nil: none runs.
    private var reading: Int?
    private(set) var shownFile: ImageFile?
    private(set) var report: MetadataReport?
    /// The map, made the first time one shows (tests).
    private(set) var map: MapPane?
    /// Reports applied (tests).
    private(set) var applied = 0

    init(uiState: ViewerUIState, presentation: Presentation) {
        self.uiState = uiState
        self.presentation = presentation
        collapsed = uiState.collapsedSections()
        let panel = MetadataPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                                  styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                  backing: .buffered, defer: true)
        panel.title = "Metadata"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        // Never key: the keys stay with the viewer. The panel hides with the app.
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = presentation == .interactive
        panel.hidesOnDeactivate = presentation == .interactive
        panel.staysOffScreen = presentation == .headless
        panel.minSize = NSSize(width: 280, height: 240)
        // Restores the frame saved under the name; named again after `super.init`, which clears it on macOS 26 (#189).
        if presentation == .interactive { panel.setFrameAutosaveName(Self.frameAutosaveName) }
        super.init(window: panel)
        if presentation == .interactive { panel.setFrameAutosaveName(Self.frameAutosaveName) }
        panel.delegate = self
        buildContent(in: panel)
        if presentation == .headless {
            offScreenObserver = panel.keepOffScreen()
        } else if panel.frame.origin == .zero {
            panel.center()
        }
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit {
        if let offScreenObserver { NotificationCenter.default.removeObserver(offScreenObserver) }
    }

    private func buildContent(in panel: NSPanel) {
        list.autoresizingMask = .width
        list.onToggle = { [weak self] title in
            guard let self else { return }
            self.setSection(title, expanded: self.collapsed.contains(title))
        }
        let scroll = NSScrollView()
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        header.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        header.lineBreakMode = .byTruncatingMiddle
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [header, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: MetadataListView.inset, bottom: 0, right: 0)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        panel.contentView = stack
    }

    // MARK: Showing

    var isOpen: Bool { window?.isVisible == true }

    /// Order the window in (headless: out of sight) without taking the keys from the viewer.
    func open() {
        guard let window else { return }
        if presentation == .headless {
            window.orderInOutOfSight()
        } else {
            window.orderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    /// Show `file`'s metadata (nil: none): read on the utility queue unless this version of it (a file written in place
    /// is read again) is shown or asked for already; a later call wins over one still reading.
    func display(_ file: ImageFile?) {
        let listing = FileActions.listing
        guard !asked || file != requestedFile || file?.version != requestedFile?.version
                || (reading != nil && reading != listing) else { return }
        asked = true
        requestedFile = file
        reading = file == nil ? nil : listing
        guard let file else {
            apply(nil, of: nil)
            return
        }
        let read = self.read
        queue.async { [weak self] in
            let report = read(file)
            DispatchQueue.main.async {
                guard let self, self.requestedFile == file, self.requestedFile?.version == file.version,
                      self.reading == listing else { return }
                self.reading = nil
                // The photos were listed by new names meanwhile, and `file`'s may have been another photo's when it was read:
                // the viewer asks again, as after every listing.
                guard listing == FileActions.listing else { self.asked = false; return }
                self.apply(report, of: file)
            }
        }
    }

    private func apply(_ report: MetadataReport?, of file: ImageFile?) {
        let started = Trace.now()
        applied += 1
        shownFile = file
        self.report = report
        let name = file.map { report == nil ? "\($0.name): no metadata" : $0.name } ?? "No photo"
        if header.stringValue != name { header.stringValue = name }
        showRows()
        Trace.log(String(format: "metadata window: %d rows of %@ in %.2f ms", rows.count, file?.name ?? "nothing",
                         Trace.ms(since: started)))
    }

    /// The list's rows for the report and the collapsed sections. The map shows in an expanded GPS section of a photo
    /// with a location; the first time, the rows show without it while MapKit loads (`loadMap`).
    private func showRows() {
        var shownMap: NSView?
        if let location = report?.location, !collapsed.contains(MetadataReport.gpsSection) {
            if let map {
                map.show(location)
                shownMap = map.view
            } else {
                loadMap()
            }
        }
        list.show(report?.sections ?? [], collapsed: collapsed, map: shownMap)
    }

    /// MapKit is loading (`loadMap`), or could not be: no other attempt.
    private var mapRequested = false

    /// The first map to show: MapKit is loaded on the utility queue, then the view is made on the main thread and the
    /// rows show again with it.
    private func loadMap() {
        guard !mapRequested else { return }
        mapRequested = true
        let started = Trace.now()
        queue.async { [weak self] in
            let loaded = MapPane.loadFramework()
            let loadMs = Trace.ms(since: started)
            DispatchQueue.main.async {
                guard let self else { return }
                let made = Trace.now()
                self.map = loaded ? self.makeMap(NSRect(x: 0, y: 0, width: 400, height: MetadataListView.mapHeight)) : nil
                Trace.log(String(format: "metadata window: MapKit %@ in %.1f ms (utility), map made in %.1f ms",
                                 loaded ? "loaded" : "unavailable", loadMs, Trace.ms(since: made)))
                if self.map != nil { self.showRows() }
            }
        }
    }

    /// The list and its rows (tests).
    var listView: MetadataListView { list }
    var rows: [Row] { list.rows }

    /// The titles of the sections shown, and whether each is expanded (tests).
    var shownSections: [(title: String, expanded: Bool)] {
        list.sections.map { ($0.title, !collapsed.contains($0.title)) }
    }

    // MARK: Collapsed sections

    /// Expand or collapse a section (a click on its header), remembered for every photo and the next launches.
    func setSection(_ title: String, expanded: Bool) {
        guard list.sections.contains(where: { $0.title == title }), collapsed.contains(title) == expanded else { return }
        if expanded { collapsed.remove(title) } else { collapsed.insert(title) }
        uiState.setCollapsedSections(collapsed)
        showRows()
    }
}
