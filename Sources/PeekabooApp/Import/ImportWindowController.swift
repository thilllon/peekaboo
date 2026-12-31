import AppKit
import PeekabooCore
import os

/// The import window (`app.import`, ⇧⌘I, #131): the cards that are in and folders the user adds, the folder their photos go to
/// and a second one for the same photos (`[import]` of config.toml), what is to be copied, the progress of it and what happened.
///
/// Nothing of it exists, and no volume is asked for, until it is first opened. The main thread has the labels and buttons: cards
/// are found, listed and compared with what is there on one utility queue, and copied by `ImportCopier` on threads of its own.
/// What the window says of a card or folder, and what Import copies, always comes from a listing made for it (`replan`).
/// The window can be closed while photos are copied; the viewer then says how it went.
final class ImportWindowController: NSWindowController, NSWindowDelegate {
    /// What the import asks of the system. As made here nothing is asked: `live` is the app's, and tests set what they need.
    struct Hooks {
        /// The mounted volumes, and what DiskArbitration says of one. Asked on the utility queue.
        var volumes: () -> [AppInstall.Volume] = { [] }
        var disk: (URL) -> DiskDescription? = { _ in nil }
        /// Where volumes are mounted.
        var mounts = "/Volumes/"
        /// The disk of a folder that photos are to go to; nil when the folder or its disk is not there. Asked on the utility queue.
        var destination: (URL) -> ImportDisk? = { _ in nil }
        /// What was imported before; nil: nothing is known of it, and nothing kept.
        var record: ImportRecord?
        /// Where the mount and unmount notifications come from; asked on the utility queue.
        var notifications: () -> NotificationCenter = { .default }
        /// Ask for a folder; its path, `~/…` in the home folder.
        var chooseFolder: (NSWindow?, @escaping (String) -> Void) -> Void = { _, _ in }
        /// The second place that was unticked last: it is not in config.toml any more, and ticking it again needs no choosing.
        var untickedBackup: () -> String? = { nil }
        var keepUntickedBackup: (String) -> Void = { _ in }
        /// Ask whether a quit may stop the import, at once.
        var askQuit: (InstallAlert<QuitChoice>) -> QuitChoice = { _ in .keep }
        /// Peekaboo is not in front: have its Dock icon bounce once.
        var bounce: () -> Void = {}
        /// An import is about to begin.
        var willCopy: (ImportCopier) -> Void = { _ in }

        static let live = Hooks(
            volumes: { AppInstall.mountedVolumes() }, disk: { DiskDescription($0) },
            destination: { ImportDisk(folder: $0) }, record: .standard, notifications: { NSWorkspace.shared.notificationCenter },
            chooseFolder: FilesPane.chooseFolder, untickedBackup: { UserDefaults.standard.string(forKey: untickedBackupKey) },
            keepUntickedBackup: { UserDefaults.standard.set($0, forKey: untickedBackupKey) },
            askQuit: { $0.run() }, bounce: { if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) } })
    }

    /// What the import asks of the app.
    struct App {
        /// Show folders in the viewer.
        var open: ([URL]) -> Void = { _ in }
        var toast: (String) -> Void = { _ in }
        var openConfigFile: () -> Void = {}
        /// Nobody steps through photos just now: the progress may be drawn.
        var isQuiet: () -> Bool = { true }
        /// What a quit waits for: the import is in it.
        var work: () -> FileActions.FileWork? = { nil }
        /// The import has ended, or a press on Import led to none.
        var ended: () -> Void = {}
    }

    enum QuitChoice { case keep, stop }
    static let untickedBackupKey = "PeekabooImportBackup"

    /// A card or folder in the window.
    private struct Row {
        enum State {
            /// It was not listed yet, or another card may be at its place now.
            case looking
            case listed(Listed)
            /// Why it cannot be listed.
            case failed(String)
        }

        let source: ImportSource
        /// The user added it: it is no card that was found.
        let isAdded: Bool
        var isTicked: Bool
        var state = State.looking

        var isLooking: Bool { if case .looking = state { true } else { false } }
    }

    // What the main thread knows of a listing, a plan and a report. The files, maybe ten thousands, stay on the threads that
    // work on them: adding them up, or giving their memory back, takes longer the more they are.

    private struct Listed {
        let files: Int
        let bytes: Int64
        let unread: [String]

        init(_ listing: ImportSource.Listing) { (files, bytes, unread) = (listing.files.count, listing.bytes, listing.unread) }
    }

    /// What Import would copy.
    private struct Offer {
        /// Where to: the window may show other places by now.
        let destinations: [URL]
        let folder: String
        let files: Int
        let bytes: Int64
        let example: String?
        let places: [ImportPlan.Place]
        let spaces: [ImportPlan.Space]
        let isOneDisk: Bool?
        /// What To had before and lacks now, and where that was looked for: Import leaves it out, and Import Anyway does not.
        let before: Int
        let beforeFolder: String?
        let hasSpaceForBefore: Bool
        /// Files that a place lacks or that To had before, each once.
        let lacking: Int
        /// It is what a press on Import Anyway copies, and nothing to show: Import would copy less.
        let isAnyway: Bool
        /// By the path of each card and folder.
        let counts: [String: ImportPlan.Count]

        init(_ plan: ImportPlan, folder: String) {
            (destinations, self.folder) = (plan.request.destinations, folder)
            (files, bytes, example, places, spaces) = (plan.items.count, plan.bytes, plan.example, plan.places, plan.spaces)
            (isOneDisk, before, beforeFolder) = (plan.isOneDisk, plan.before, plan.beforeFolder)
            (hasSpaceForBefore, lacking, isAnyway) = (plan.hasSpaceForBefore, plan.lacking, !plan.request.anyway.isEmpty)
            counts = plan.countsByPath
        }

        var canStart: Bool { files > 0 && spaces.allSatisfy(\.isEnough) }

        /// `Not enough space on Backup: 8 MB to copy, 5 MB free.`
        var noSpace: String? {
            let full = spaces.filter { !$0.isEnough }, size = ImportWindowController.size
            return files == 0 || full.isEmpty ? nil : full.map {
                "Not enough space on \($0.volume): \(size($0.needed)) to copy, \(size(max(0, $0.free))) free."
            }.joined(separator: " ")
        }
    }

    /// How an import went: the report, its first line, the others and how many those are.
    private struct Outcome {
        let report: ImportReport
        let first: String
        let rest: String
        let lines: Int
        /// What it was about: where to, and by the path of each card and folder what that held.
        let destinations: [URL]
        let counts: [String: ImportPlan.Count]
        /// The first line for a window that shows something else by now: `Last import, from EOS_DIGITAL to Pictures: …`.
        let past: String
        var isPast = false

        init(_ report: ImportReport, of plan: ImportPlan) {
            self.report = report
            (destinations, counts) = (plan.request.destinations, plan.countsByPath)
            let lines = report.text.split(separator: "\n", maxSplits: 1).map(String.init)
            (first, rest) = (lines[0], lines.count > 1 ? lines[1] : "")
            self.lines = rest.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
            past = "Last import, from \(plan.request.sources.map(\.name).joined(separator: ", ")) to "
                + "\(plan.places.map(\.name).joined(separator: " and ")): \(first)"
        }
    }

    /// Ends what runs on the queue: its result is not wanted any more.
    private final class Flag: Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: false)
        var isUp: Bool { lock.withLock { $0 } }
        func raise() { lock.withLock { $0 = true } }
    }

    /// What was compared by content; on the queue only.
    private final class Compared: @unchecked Sendable { var pairs: [ImportPlan.Pair: Bool] = [:] }

    let model: SettingsModel
    private let form: SettingsForm
    private let app: App
    private let hooks: Hooks
    private let presentation: Presentation
    /// Finds cards, lists them and plans, one after another.
    private let queue = DispatchQueue(label: "peekaboo.import", qos: .utility)
    private let compared = Compared()

    private var rows: [Row] = []
    /// The cards were looked for at least once.
    private var hasLooked = false
    /// What the window says of To and Folder. What it could not save (config.toml has an error) counts all the same.
    private var to: String
    private var folder: String
    /// The second place, also while it is not ticked; empty: none was ever chosen.
    private var backup: String
    private var isBackedUp: Bool
    /// What config.toml said of them when it was last loaded. No second place is `""` there.
    private var saved: (to: String, folder: String, backup: String)
    private var shownPlaces: (to: String, folder: String, backup: String) { (to, folder, isBackedUp ? backup : "") }
    /// To and the second place, when they were found to be on one disk.
    private var sameDisk: [URL]?

    /// What the window as it is would copy, or would have a moment ago, from the same cards and folders; nil while that is not
    /// known, and when nothing can be imported, for the reason in `problem`.
    private var offer: Offer?
    private var problem: String?
    /// The listing and comparing for the window as it is; `isComparing` until the offer is there, `isSlow` from 0.3 s on.
    private var planning: Flag?
    private var isComparing = false, isSlow = false
    /// Import was pressed: the first offer for all that is ticked begins, also when a card came in meanwhile, unless the user
    /// changes something before.
    private var isStarting = false {
        didSet {
            guard oldValue, !isStarting, !isImporting else { return }
            app.ended()
            if !isOpen { rest() }
        }
    }
    /// The last press was on Import Anyway: the cards and folders, by their paths, of which it brings all that To lacks. One that comes
    /// in while it still compares is none of them: nobody asked for what To had before of that one.
    private var anyway: Set<String> = []
    /// The import that runs.
    private var copier: ImportCopier?
    private var isStopping = false
    /// How the last import went, until something in the window is changed. Once the window shows what it was not about (`age`), what
    /// is to be copied now comes first: nobody may read of the card before that everything is on two disks, and format this one.
    private var outcome: Outcome?
    /// The folders its photos went to.
    private var lastFolders: [URL] = []
    /// What Show Photos shows: of an import that goes on, the folders that have photos so far.
    private var folders: [URL] { copier?.folders() ?? lastFolders }
    /// Between the window's opening and its closing; also while it is in the Dock.
    private var isOpen = false
    /// The window shows what is known; false: `redraw` is to show it.
    private(set) var isDrawn = false
    private var isDrawing = false
    /// Views were added to the window as it was drawn.
    private var hasNewViews = false
    private var timer: Timer?
    /// Of the mounts; on the queue only.
    private let observers = Observers()
    private var configObserver: NSObjectProtocol?
    private var offScreenObserver: NSObjectProtocol?

    private final class Observers: @unchecked Sendable {
        var center: NotificationCenter?
        var tokens: [NSObjectProtocol] = []

        func remove() {
            for token in tokens { center?.removeObserver(token) }
            tokens = []
        }

        deinit { remove() }
    }

    // (Internal for tests, but for the containers.)
    private let banner: ConfigProblemBanner
    private let sourceList = NSStackView()
    private(set) var boxes: [NSButton] = []
    private var notes: [NSTextField] = []
    private let toLabel = ImportWindowController.pathLabel()
    private var chooseButton: NSButton!
    /// Made once the cards were looked for: the first checkbox of a process takes 4 ms, which the opening does not wait for.
    private(set) var backupBox: NSButton!
    private let backupStack = NSStackView()
    /// Where the second place is, and that it is on the disk of the photos: made when it is first ticked.
    private(set) var backupViews: (row: NSStackView, path: NSTextField, choose: NSButton, note: NSTextField)?
    private var addButton: NSButton!
    private(set) var folderField: NSTextField!
    private(set) var example = SettingsForm.noteLabel(" ")
    private(set) var status = NSTextField(wrappingLabelWithString: " ")
    private(set) var bar = NSProgressIndicator()
    /// The rest of a report: made at the first one that has more to say (its layout costs the first opening 6 ms). `hasDetails`:
    /// it has that of `outcome`.
    private var details: (view: NSScrollView, height: NSLayoutConstraint)?
    private var hasDetails = false
    private let bottom = NSStackView()
    private(set) var showButton: NSButton!
    private(set) var importButton: NSButton!
    private let buttons = NSStackView()
    /// Copies also what To had before, once: made when a card first has such photos, and there only while one does.
    private(set) var anywayButton: NSButton?
    private static let width: CGFloat = 620
    private static let importTitle = "Import"

    var isImporting: Bool { copier != nil }
    /// Photos are copied, or are about to be: Import was pressed.
    var isBusy: Bool { isImporting || isStarting }
    var report: ImportReport? { outcome?.report }

    init(store: ConfigStore, app: App, hooks: Hooks, presentation: Presentation = .interactive) {
        model = SettingsModel(store: store)
        form = SettingsForm(model: model)
        self.app = app
        self.hooks = hooks
        self.presentation = presentation
        banner = ConfigProblemBanner(app.openConfigFile)
        saved = (store.config.importTo, store.config.importFolder, store.config.importBackup)
        (to, folder) = (saved.to, saved.folder)
        isBackedUp = !saved.backup.isEmpty
        backup = isBackedUp ? saved.backup : hooks.untickedBackup() ?? ""
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300),
                                    styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Import"
        window.staysOffScreen = presentation == .headless
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        // (Filled before the window has it: one layout.)
        let content = makeContent()
        form.refresh()
        (toLabel.stringValue, toLabel.toolTip) = (to, to)
        window.contentView = content
        configObserver = NotificationCenter.default.addObserver(forName: ConfigStore.didLoadNotification, object: store,
                                                                queue: .main) { [weak self] _ in self?.configLoaded() }
        model.onProblemChanged = { [weak self] in self?.showProblem() }
        showProblem()
        draw()
        window.center()
        if presentation == .headless { offScreenObserver = window.keepOffScreen() }
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit {
        for observer in [configObserver, offScreenObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
        timer?.invalidate()
    }

    // MARK: The window

    private func makeContent() -> NSView {
        sourceList.orientation = .vertical
        sourceList.alignment = .leading
        sourceList.spacing = 4
        addButton = form.button("Add Folder…") { [weak self] in
            guard let self else { return }
            hooks.chooseFolder(self.window) { [weak self] path in self?.add(path) }
        }
        let sources = NSStackView(views: [sourceList, addButton])
        sources.orientation = .vertical
        sources.alignment = .leading
        form.row("From:", sources)
        chooseButton = form.button("Choose…") { [weak self] in self?.chooseFolder { $0.choose($1) } }
        form.row("To:", toLabel, chooseButton)
        backupStack.orientation = .vertical
        backupStack.alignment = .leading
        backupStack.spacing = 4
        backupStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 16).isActive = true  // the checkbox's place
        form.row("", backupStack)
        // The field says what is typed 0.6 s after the last keystroke, and when its editing ends.
        folderField = form.text("import", "folder", default: AppConfig().importFolder, width: 380) { [weak self] text in
            self?.typed(text)
            return (try? ImportFolder(text)) != nil
        }
        // Return imports into the folder just typed, as in a save panel, also when there was nothing to import before. No other
        // end of the editing does.
        let returned = ControlAction { [weak self] _ in self?.startImport() }
        form.retain(returned)
        folderField.target = returned
        folderField.action = #selector(ControlAction.fire(_:))
        (folderField.cell as! NSTextFieldCell).sendsActionOnEndEditing = false
        form.row("Folder:", folderField)
        example = form.note(" ")
        example.lineBreakMode = .byTruncatingMiddle
        example.maximumNumberOfLines = 1
        form.note("\(ImportFolder.placeholderList); / makes a folder inside a folder")
        let settings = form.makeView(width: Self.width)

        status.isSelectable = true
        status.preferredMaxLayoutWidth = Self.width - 60
        bar.isIndeterminate = false
        bar.isHidden = true
        showButton = form.button("Show Photos") { [weak self] in
            // (To may be full or gone since the button was drawn, and the second place without a photo yet.)
            if let self, !folders.isEmpty { app.open(folders) }
        }
        importButton = form.button(Self.importTitle) { [weak self] in
            guard let self else { return }
            // What is pressed is what the button says, which the first click of a double click changes: the second does nothing.
            guard !Self.isSecondClick(NSApp.currentEvent) else { return }
            if importButton.title == Self.importTitle { startImport() } else { stop() }
        }
        for view in [NSView(), showButton, importButton] as [NSView] { buttons.addArrangedSubview(view) }
        for view in [status, bar, buttons] { bottom.addArrangedSubview(view) }
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.edgeInsets = NSEdgeInsets(top: 0, left: 30, bottom: 20, right: 30)

        let content = NSStackView(views: [banner, settings, bottom])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 0
        NSLayoutConstraint.activate([
            banner.widthAnchor.constraint(equalTo: content.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: content.widthAnchor),
            bar.widthAnchor.constraint(equalToConstant: Self.width - 60),
            buttons.widthAnchor.constraint(equalToConstant: Self.width - 60),
        ])
        return content
    }

    /// The press comes from the second click of a double click. (A press by VoiceOver has no event: the last one, of whatever time,
    /// is still the current one then.)
    static func isSecondClick(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .leftMouseUp else { return false }
        return event.clickCount > 1 && ProcessInfo.processInfo.systemUptime - event.timestamp < 2
    }

    /// Bring the window to the front, and look for cards when it was closed; headless: order it in out of sight.
    func show() {
        if !isOpen {
            isOpen = true
            // Before the first look, so that no card comes in between.
            watchVolumes()
            if isImporting { startTimer() } else {
                outcome?.isPast = true  // no card was heard of meanwhile: one of the same name may be in
                forgetListings()
                offer = nil
                look()
            }
            draw()
        }
        let wasVisible = window?.isVisible == true
        if presentation == .headless { window?.orderInOutOfSight() } else {
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        // No field has the focus: Return is the button's.
        if !wasVisible { window?.makeFirstResponder(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)  // (a folder just typed is saved)
        isOpen = false
        timer?.invalidate()
        timer = nil
        // An import that was just begun goes on, also while it still compares.
        if !isBusy { rest() }
    }

    /// Closed, and nothing is copied: nothing is asked, listed or heard of any more.
    private func rest() {
        planning?.raise()
        isComparing = false
        queue.async { [observers] in observers.remove() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Something may have come into a folder, or To may have changed, in Finder meanwhile. (What a press on Import waits for is
        // listed anew already.)
        if !isStarting { replan() }
    }

    private func showProblem() {
        if banner.show(model.problem) { window?.fitContent() }
    }

    // MARK: Cards and folders

    /// Look for the cards on the queue. While photos are copied the window stays as it is: it looks again at the end.
    private func look() {
        guard isOpen, !isImporting else { return }
        let hooks = hooks, destinations = destinations
        queue.async { [weak self] in
            let cards = ImportSource.cards(in: hooks.volumes(), under: hooks.mounts, disk: hooks.disk).map { card in
                (card, destinations.contains(where: card.holds))
            }
            DispatchQueue.main.async { self?.found(cards) }
        }
    }

    private func found(_ cards: [(card: ImportSource, getsPhotos: Bool)]) {
        guard isOpen || isStarting, !isImporting else { return }
        let before = rows
        rows = cards.map { card, getsPhotos in
            before.first { $0.source == card && !$0.isAdded } ?? Row(source: card, isAdded: false, isTicked: !getsPhotos)
        } + before.filter { row in row.isAdded && !cards.contains { $0.card.root.path == row.source.root.path } }
        hasLooked = true
        // A card that comes in is another one, whatever its name.
        if rows.contains(where: { row in row.isTicked && !before.contains { $0.source == row.source } }) { outcome?.isPast = true }
        let isOther = rows.map(\.source) != before.map(\.source)
        if isOther { offer = nil }
        // Another card of the same name may come to the same place, with other photos under the same paths.
        forgetComparisons(under: before.filter { old in !rows.contains { $0.source == old.source } }
            + rows.filter { row in row.isLooking || !before.contains { $0.source == row.source } })
        // (Always: the disk of To or of the second place may be what came or went.)
        replan()
        redraw()
    }

    /// What was read of `rows` counts no more. (What is known of the other cards stays: to read it again can take seconds.)
    private func forgetComparisons(under rows: [Row]) {
        guard !rows.isEmpty else { return }
        let paths = rows.map { $0.source.root.path + "/" }
        queue.async { [compared, record = hooks.record] in
            func isUnder(_ file: URL) -> Bool {
                let path = file.path
                return paths.contains(where: path.hasPrefix)
            }
            compared.pairs = compared.pairs.filter { !isUnder($0.key.a) && !isUnder($0.key.b) }
            record?.forget(isUnder)
        }
    }

    /// The rows' cards and folders, with names that tell them apart.
    private var named: [ImportSource] { ImportSource.apart(rows.map(\.source)) }

    private func listed(_ path: String, _ state: Row.State, _ flag: Flag) {
        guard !flag.isUp, let index = rows.firstIndex(where: { $0.source.root.path == path }) else { return }
        rows[index].state = state
        redraw()
    }

    /// Why `source` cannot be listed, and the way to allow it. Asks its volume: not on the main thread.
    private static func reason(_ error: Error, _ source: ImportSource) -> String {
        let code = FolderScanner.posixCode(error), kind = source.isCard ? "card" : "folder"
        switch code {
        case EPERM: return "macOS does not let Peekaboo read this \(kind). \(ViewerWindowController.privacySetting(for: source.root))"
        case EACCES:
            return "Peekaboo cannot read this \(kind). Its permissions do not let you read it: Finder › Get Info › Sharing & Permissions"
        default: return "Peekaboo cannot read this \(kind): \(code.map { String(cString: strerror($0)) } ?? error.localizedDescription)"
        }
    }

    /// What is shown of them, or of those on `volume`, may be another card's now. To be followed by a `look`, as the listing under way
    /// ends here.
    private func forgetListings(on volume: String? = nil) {
        planning?.raise()
        for index in rows.indices where volume.map({ Self.isOn($0, rows[index].source.root.path) }) != false { rows[index].state = .looking }
    }

    /// The card or folder at `path` is the volume at `volume`, or lies on it.
    private static func isOn(_ volume: String, _ path: String) -> Bool { path == volume || path.hasPrefix(volume + "/") }

    /// While the window is open: hear of cards that are put in or taken out (`DiskImageUpdate.start` says why on the queue).
    private func watchVolumes() {
        let hooks = hooks
        queue.async { [observers, weak self] in
            guard observers.tokens.isEmpty else { return }
            let center = hooks.notifications()
            observers.center = center
            observers.tokens = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { note in
                    let volume = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.standardizedFileURL.path
                    DispatchQueue.main.async {
                        guard let self, self.isOpen else { return }
                        if let volume {
                            self.forgetListings(on: volume)
                            self.anyway = self.anyway.filter { !Self.isOn(volume, $0) }
                            if name == NSWorkspace.didMountNotification, self.outcome?.counts[volume] != nil { self.outcome?.isPast = true }
                        }
                        self.look()
                    }
                }
            }
        }
    }

    /// Add Folder…: photos are taken from it too, all that is in it, until Peekaboo quits. It takes back a press on Import from
    /// before; one that comes while the folder is looked up waits for it.
    func add(_ path: String) {
        if isStarting { stop() }
        planning?.raise()  // it may read a card for seconds, which the folder would wait for; `replan` goes on with it
        let url = Self.url(path)
        queue.async { [weak self] in
            let source = ImportSource(folder: url)
            DispatchQueue.main.async {
                guard let self, !self.isImporting else { return }
                guard let source else { return self.replan() }
                let row = Row(source: source, isAdded: true, isTicked: true)
                if let index = self.rows.firstIndex(where: { $0.source.root.path == source.root.path }) {
                    self.rows[index].isTicked = true
                } else {
                    self.rows.append(row)
                }
                self.forgetComparisons(under: [row])
                self.outcome = nil
                self.replan()
                if self.isOpen { self.draw() } else { self.redraw() }
            }
        }
    }

    private func tick(_ path: String, _ isTicked: Bool) {
        guard let index = rows.firstIndex(where: { $0.source.root.path == path }) else { return }
        rows[index].isTicked = isTicked
        changed()
    }

    // MARK: To, the second place and Folder

    private static func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true) }
    /// To, and the second place when it is ticked.
    private var destinations: [URL] { [Self.url(to)] + (isBackedUp ? [Self.url(backup)] : []) }

    /// Ask for a folder. A press on Import from before is taken back: no import begins behind the panel with what is about to change.
    private func chooseFolder(_ done: @escaping (ImportWindowController, String) -> Void) {
        if isStarting { stop() }
        hooks.chooseFolder(window) { [weak self] path in if let self { done(self, path) } }
    }

    /// Choose…: photos go to the folder at `path`.
    private func choose(_ path: String) {
        guard path != to else { return }
        to = path
        model.set("to", in: "import", to: .string(path), default: .string(AppConfig().importTo))
        changed()
    }

    /// The second place is ticked or unticked. Without one to go back to, one is asked for; unticked, it stays known.
    private func tickBackup(_ isOn: Bool) {
        if isOn, backup.isEmpty {
            draw()  // not ticked until there is one
            return chooseFolder { $0.setBackup($1, true) }
        }
        if !isOn { hooks.keepUntickedBackup(backup) }
        setBackup(backup, isOn)
    }

    private func setBackup(_ path: String, _ isOn: Bool) {
        guard (path, isOn) != (backup, isBackedUp) else { return }
        (backup, isBackedUp) = (path, isOn)
        model.set("backup", in: "import", to: .string(isOn ? path : ""), default: .string(AppConfig().importBackup))
        changed()
    }

    private func typed(_ text: String) {
        guard text != folder else { return }
        folder = text
        changed()
    }

    /// config.toml was loaded: what somebody else wrote there counts, what this window did is known.
    private func configLoaded() {
        model.fileLoaded()
        showProblem()
        takeSaved()
    }

    private func takeSaved() {
        let now = (to: store.config.importTo, folder: store.config.importFolder, backup: store.config.importBackup)
        guard now != saved, !isImporting else { return }
        saved = now
        guard now != shownPlaces else { return }
        (to, isBackedUp) = (now.to, !now.backup.isEmpty)
        if isBackedUp { backup = now.backup }
        // (Not while a folder is typed.)
        if folderField.currentEditor() == nil {
            folder = now.folder
            form.refresh()
        }
        isStarting = false
        replan()
        redraw()
    }

    private var store: ConfigStore { model.store }

    // MARK: What is to be copied

    /// The user changed something: what the last import did is no longer the news, and no import begins with what was pressed
    /// before.
    private func changed() {
        outcome = nil
        isStarting = false
        replan()
        draw()
    }

    /// List what is ticked and work out what the window as it is would copy, on the queue, then list what is not ticked; a newer
    /// request ends the one before. What was imported before is known at once by name, size and time; that it is the same photo takes
    /// reading 64 KB of each, seconds for a card of thousands: that comes last, and first when Import waits for it. Always listed anew:
    /// photos come into a folder, and change on a card, while the window is open, and nobody may be told that everything is there
    /// because it once was. (30 ms for 10,000 files on the SSD.)
    private func replan() {
        guard isOpen || isStarting, !isImporting else { return }
        planning?.raise()
        let place: ImportFolder?
        do { place = try ImportFolder(folder) } catch {
            place = nil
            cannotImport("\(error)")
        }
        guard hasLooked else { return }  // `found` goes on
        let flag = Flag(), destinations = destinations, folder = folder, hooks = hooks, starts = isStarting
        let anyway = starts ? anyway : []
        let ticked = zip(rows, named).filter { $0.0.isTicked && place != nil }.map(\.1)
        let others = zip(rows, named).filter { !$0.0.isTicked || place == nil }.map(\.1)
        planning = flag
        isComparing = place != nil
        isSlow = false
        queue.async { [compared, weak self] in
            func list(_ source: ImportSource) -> (ImportSource, [ImageFile])? {
                let source = source.refreshed(), state: Row.State
                var files: [ImageFile]?
                do {
                    guard let listing = try source.list(isStopped: { flag.isUp }) else { return nil }
                    files = listing.files
                    state = .listed(Listed(listing))
                } catch {
                    state = .failed(Self.reason(error, source))
                }
                DispatchQueue.main.async { self?.listed(source.root.path, state, flag) }
                return files.map { (source, $0) }
            }
            let found = ticked.compactMap(list)
            /// True when a card is to be read to be sure.
            func plan(reads: Bool) -> Bool {
                guard let place, !flag.isUp else { return false }
                let sources = found.map(\.0), comeAnyway = sources.indices.filter { anyway.contains(sources[$0].root.path) }
                let request = ImportPlan.Request(sources: sources, destinations: destinations, folder: place, anyway: Set(comeAnyway))
                let made = Result {
                    try ImportPlan.make(request, files: found.map(\.1), compared: &compared.pairs, record: hooks.record, reads: reads,
                                        mounts: hooks.mounts, disk: hooks.destination, isStopped: { flag.isUp })
                }
                let offer = made.map { $0.map { Offer($0, folder: folder) } }, plan = try? made.get()
                // (Only an import needs the files. Waits for it, as the end of the import does.)
                DispatchQueue.main.sync { self?.planned(offer, starts ? plan : nil, flag) }
                return plan?.isUnread == true
            }
            let isUnread = plan(reads: starts)
            for source in others { _ = list(source) }
            if isUnread { _ = plan(reads: true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, planning === flag, isComparing else { return }
            isSlow = true
            redraw()
        }
    }

    private func cannotImport(_ reason: String) {
        (offer, problem) = (nil, reason)
        isStarting = false
    }

    private func planned(_ result: Result<Offer?, Error>, _ plan: ImportPlan?, _ flag: Flag) {
        guard !flag.isUp else { return }
        (isComparing, isSlow) = (false, false)
        switch result {
        case .failure(let error):
            sameDisk = nil
            cannotImport("\(error)")
        case .success(let made):
            let begins = isStarting && plan != nil && made?.canStart == true
            // What Import Anyway would copy is never shown as what Import would, whether it cannot begin or was taken back.
            if made?.isAnyway == true, !begins, isOpen {
                isStarting = false
                return replan()
            }
            (offer, problem, sameDisk) = (made, nil, made?.isOneDisk == true ? destinations : nil)
            if begins, let plan { return begin(plan) }
            isStarting = false
        }
        redraw()
        if !isOpen {
            let text = statusText
            app.toast("Import: " + (text == " " ? unlisted.first ?? "No photos" : text))
        }
    }

    /// What of the ticked cards and folders could not be listed.
    private var unlisted: [String] {
        zip(rows, named).filter(\.0.isTicked).flatMap { row, source -> [String] in
            switch row.state {
            case .listed(let listing): return listing.unread
            case .failed(let reason): return ["\(source.name): \(reason)"]
            case .looking: return []
            }
        }
    }

    /// `count` is of other files than `listing`: a card or folder was listed again since the offer was made, and is still compared.
    private static func isOld(_ count: ImportPlan.Count, _ listing: Listed) -> Bool {
        (count.files, count.bytes) != (listing.files, listing.bytes)
    }

    /// A ticked card or folder is none of `counts`, holds other files by now (it may be another one of its name) or cannot be read
    /// any more.
    private func areOthers(than counts: [String: ImportPlan.Count]) -> Bool {
        rows.contains { row in
            let count = counts[row.source.root.path]
            return switch row.state {
            case _ where !row.isTicked: false
            case .looking: false
            case .listed(let listing): count.map { Self.isOld($0, listing) } ?? true
            case .failed: count != nil
            }
        }
    }

    /// The offer is not of what the rows say, or not for the places that the window shows: it says nothing of what is new there.
    private var isOfferOld: Bool { offer.map { !isForPlaces($0) || areOthers(than: $0.counts) } ?? false }

    private func isForPlaces(_ offer: Offer) -> Bool { offer.destinations == destinations && offer.folder == folder }

    /// The window may show something that the last import was not about: other places, other cards or files, or more that is not there
    /// than that import left, to copy or from before. Of one that did not begin, as a disk was away, nothing is true any more once the
    /// places can be looked into; only that there is no room for the files is said instead (`reason`).
    private func age() {
        guard let outcome, !outcome.isPast else { return }
        let report = outcome.report
        func isNews(_ offer: Offer) -> Bool {
            report.refused == nil ? offer.lacking > report.left + report.before : offer.files == 0 || offer.canStart
        }
        self.outcome?.isPast = outcome.destinations != destinations || areOthers(than: outcome.counts)
            || !isLooking && !isOfferOld && offer.map(isNews) ?? false
    }

    /// A card or folder that counts is not listed yet.
    private var isLooking: Bool { rows.contains { $0.isTicked && $0.isLooking } }

    /// The line above the buttons.
    private var statusText: String {
        if let copier { return isStopping ? "Stopping…" : Self.progressText(copier.progress, of: copier.plan) }
        guard let outcome else { return offeredText }
        guard outcome.isPast else {
            // With why Import is off, when there is something to import: the disk of a place may have gone since, or be full.
            guard let more = reason ?? again(outcome.report) else { return outcome.first }
            return outcome.report.refused == nil ? outcome.first + " " + more : more
        }
        let now = offeredText
        return now == " " ? outcome.past : now + "\n" + outcome.past
    }

    /// Why Import is off though something ticked has files.
    private var reason: String? {
        guard rows.contains(where: { row in
            if row.isTicked, case .listed(let listing) = row.state { listing.files > 0 } else { false }
        }) else { return nil }
        return problem ?? (isLooking || isOfferOld ? nil : offer?.noSpace)
    }

    /// After an import, what Import Anyway does about the files of before that To did not get, or why it is not there.
    private func again(_ report: ImportReport) -> String? {
        guard let offer, offer.before > 0, !isBusy, !isLooking, !isOfferOld else { return nil }
        let them = offer.before != report.before ? ImportReport.files(offer.before) : offer.before == 1 ? "it" : "them"
        guard offer.hasSpaceForBefore else { return "There is not enough space to copy \(them) there." }
        return report.before > 0 ? "\(ImportReport.anyway) copies \(them) there." : nil  // (else the report names it)
    }

    /// What Import would do, or why it is off.
    private var offeredText: String {
        if isStarting || isSlow && !isLooking { return "Comparing with what is there…" }
        return problem ?? offerText
    }

    private var offerText: String {
        guard let offer, !isLooking, !isOfferOld else { return " " }
        // Never that they are there, nor that they are anywhere: somebody may format the card because of it.
        var before = ""
        if offer.before > 0 {
            let them = offer.before == 1 ? "it" : "them"
            before = ImportReport.before(offer.before, offer.places[0].folder, offer.beforeFolder)
                + (offer.hasSpaceForBefore ? ": \(ImportReport.anyway) copies \(them)" : ". There is not enough space to copy \(them)")
                + (offer.files > 0 ? " there too." : " there.")
        }
        guard offer.files > 0 else {
            guard before.isEmpty else { return before }
            guard offer.counts.values.contains(where: { $0.files > 0 }) else { return " " }
            return unlisted.isEmpty ? "Everything is there already." : "Everything that could be read is there already."
        }
        if let noSpace = offer.noSpace { return noSpace + (before.isEmpty ? "" : " " + before) }
        let free = offer.spaces.enumerated().map { "\(Self.size($1.free))\($0 == 0 ? " free" : "") on \($1.volume)" }.joined(separator: ", ")
        // Where they go, when one of two places has some of them already.
        let lacking = offer.places.filter { $0.needs > 0 }
        let only = lacking.count < offer.places.count ? " to \(lacking[0].name)" : ""
        let each = only.isEmpty && lacking.contains { $0.needs < offer.files }
            ? ": " + lacking.map { "\($0.needs.formatted()) to \($0.name)" }.joined(separator: ", ") : ""
        return "\(ImportReport.files(offer.files)) to copy\(only), \(Self.size(offer.bytes))\(each). \(free)."
            + (before.isEmpty ? "" : " " + before)
    }

    /// Import Anyway has something to copy that Import would leave out, and room for it.
    private var canStartAnyway: Bool { !isBusy && !isLooking && !isOfferOld && offer.map { $0.before > 0 && $0.hasSpaceForBefore } == true }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    // MARK: Showing it

    /// Show what is known, once, in a turn of its own: later when somebody steps through photos just now, and when it is closed
    /// not before it is opened. What the user does in the window itself shows at once (`draw`).
    private func redraw(after delay: Double = 0) {
        isDrawn = false
        guard isOpen, !isDrawing else { return }
        isDrawing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            isDrawing = false
            guard isOpen, !isDrawn else { return }
            if app.isQuiet() { draw() } else { redraw(after: 0.1) }
        }
    }

    private func draw() {
        isDrawn = true
        age()
        hasNewViews = false
        let isOther = (showRows(), showBackup(), showState())
        // Tab goes through them too, with Keyboard Navigation on. (AppKit makes its round only when the window first comes up.)
        if hasNewViews, isOpen { window?.recalculateKeyViewLoop() }
        if isOther != (false, false, false) { window?.fitContent() }  // (most of the cost)
    }

    /// `view` has `value`; true when that is new.
    private static func set<View: AnyObject, Value: Equatable>(_ view: View, _ key: ReferenceWritableKeyPath<View, Value>, _ value: Value) -> Bool {
        guard view[keyPath: key] != value else { return false }
        view[keyPath: key] = value
        return true
    }

    /// `2,310 files, 96.4 GB · 1,204 new · 84 imported before, not found`, or why there is nothing.
    private func text(of row: Row) -> String {
        guard case .listed(let listing) = row.state else { return row.isLooking ? "Looking…" : "" }
        var parts = [listing.files == 0 ? "No photos" : "\(ImportReport.files(listing.files)), \(Self.size(listing.bytes))"]
        if listing.files > 0, row.isTicked, let offer, isForPlaces(offer), let count = offer.counts[row.source.root.path],
           !Self.isOld(count, listing) {
            if count.new > 0 || count.before == 0 {
                parts.append(count.new == 0 ? "nothing new" : count.new == count.files ? "all new" : "\(count.new.formatted()) new")
            }
            if count.before > 0 { parts.append("\(count.before.formatted()) imported before, not found") }
        }
        if !listing.unread.isEmpty { parts.append("\(listing.unread.count.formatted()) cannot be read") }  // files and folders
        return parts.joined(separator: " · ")
    }

    /// The paths that have a checkbox, or what is said instead of them.
    private var shown: [String] = []

    /// A checkbox for each card and folder, built again only when others are there. True when the window may need another height.
    private func showRows() -> Bool {
        let paths = rows.map(\.source.root.path), hint = hasLooked ? "No card found. Put one in, or add a folder." : "Looking…"
        var isNew = false
        if shown != (paths.isEmpty ? [hint] : paths) {
            (isNew, hasNewViews) = (true, true)
            shown = paths.isEmpty ? [hint] : paths
            for view in sourceList.arrangedSubviews { view.removeFromSuperview() }
            boxes = []
            notes = []
            for path in paths {
                let target = ControlAction { [weak self] box in self?.tick(path, (box as? NSButton)?.state == .on) }
                let box = NSButton(checkboxWithTitle: "", target: target, action: #selector(ControlAction.fire(_:)))
                objc_setAssociatedObject(box, &Self.targetKey, target, .OBJC_ASSOCIATION_RETAIN)
                box.lineBreakMode = .byTruncatingMiddle
                box.widthAnchor.constraint(lessThanOrEqualToConstant: 508).isActive = true
                box.toolTip = path
                let note = SettingsForm.noteLabel("")
                note.isHidden = true
                boxes.append(box)
                notes.append(note)
                sourceList.addArrangedSubview(box)
                sourceList.addArrangedSubview(note)
            }
            if paths.isEmpty { sourceList.addArrangedSubview(NSTextField(labelWithString: hint)) }
        }
        for (n, (row, source)) in zip(rows, named).enumerated() {
            _ = Self.set(boxes[n], \.state, row.isTicked ? .on : .off)
            _ = Self.set(boxes[n], \.isEnabled, !isImporting)
            let text = text(of: row), title = source.name + "   " + text
            var reason = ""
            if case .failed(let why) = row.state { reason = why }
            guard boxes[n].title != title || notes[n].stringValue != reason else { continue }
            isNew = true
            let styled = NSMutableAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
            styled.addAttribute(.foregroundColor, value: NSColor.controlTextColor, range: NSRange(location: 0, length: source.name.utf16.count))
            boxes[n].attributedTitle = styled
            boxes[n].setAccessibilityLabel([source.name, text, reason].filter { !$0.isEmpty }.joined(separator: ", "))
            notes[n].stringValue = reason
            notes[n].isHidden = reason.isEmpty
        }
        return isNew
    }

    private static var targetKey = 0

    /// The second place's checkbox and, while it is ticked, where it is. True when the window may need another height.
    private func showBackup() -> Bool {
        guard hasLooked else { return false }
        if backupBox == nil {
            let ticked = ControlAction { [weak self] box in self?.tickBackup((box as? NSButton)?.state == .on) }
            form.retain(ticked)
            backupBox = NSButton(checkboxWithTitle: "Copy everything to a second place too", target: ticked,
                                 action: #selector(ControlAction.fire(_:)))
            backupStack.addArrangedSubview(backupBox)
            hasNewViews = true
        }
        _ = Self.set(backupBox, \.state, isBackedUp ? .on : .off)
        _ = Self.set(backupBox, \.isEnabled, !isImporting)
        guard isBackedUp || backupViews != nil else { return false }
        let views = backupViews ?? makeBackup()
        _ = Self.set(views.path, \.stringValue, backup)
        _ = Self.set(views.path, \.toolTip, backup)
        _ = Self.set(views.choose, \.isEnabled, !isImporting)
        let isNew = (Self.set(views.row, \.isHidden, !isBackedUp), Self.set(views.note, \.isHidden, !isBackedUp || sameDisk != destinations))
        return isNew != (false, false)
    }

    private func makeBackup() -> (row: NSStackView, path: NSTextField, choose: NSButton, note: NSTextField) {
        let path = Self.pathLabel(), choose = form.button("Choose…") { [weak self] in self?.chooseFolder { $0.setBackup($1, true) } }
        choose.setAccessibilityLabel("Choose the second place")
        let made = (SettingsForm.hstack([path, choose]), path, choose, SettingsForm.noteLabel(
            "This is the same disk as the photos: it helps against mistakes, not against a broken disk."))
        for view in [made.0, made.3] as [NSView] {
            view.isHidden = true
            backupStack.addArrangedSubview(view)
        }
        (backupViews, hasNewViews) = (made, true)
        return made
    }

    private static func pathLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        return label
    }

    /// The line above the buttons, the bar, what went wrong and what can be pressed. True when the window may need another height.
    private func showState() -> Bool {
        var isNew = Self.set(status, \.stringValue, statusText)
        _ = Self.set(toLabel, \.stringValue, to)
        _ = Self.set(toLabel, \.toolTip, to)
        // (It stays until the next offer is there.)
        if offer != nil || problem != nil, Self.set(example, \.stringValue, exampleText) { isNew = true }
        if showDetails() { isNew = true }
        if let copier {
            bar.maxValue = Double(max(copier.plan.bytes, 1))
            bar.doubleValue = Double(copier.progress.bytes)
        }
        if Self.set(bar, \.isHidden, !isImporting) { isNew = true }
        for control in [addButton, chooseButton, folderField] as [NSControl] { _ = Self.set(control, \.isEnabled, !isImporting) }
        _ = Self.set(showButton, \.isEnabled, !folders.isEmpty)
        _ = Self.set(importButton, \.title, isBusy ? "Stop" : Self.importTitle)
        // Stop has no key: a stray one stops nothing.
        _ = Self.set(importButton, \.keyEquivalent, isBusy ? "" : "\r")
        _ = Self.set(importButton, \.isEnabled, isBusy ? !isStopping : offer?.canStart == true && !isLooking)
        if canStartAnyway || anywayButton != nil {
            let button = anywayButton ?? makeAnyway()
            _ = Self.set(button, \.isHidden, !canStartAnyway)
            _ = Self.set(button, \.toolTip, offer.map { "Also copies the files that were imported into \($0.places[0].folder) before" })
        }
        return isNew
    }

    private func makeAnyway() -> NSButton {
        let button = form.button(ImportReport.anyway) { [weak self] in
            if let self { startImport(anyway: Set(rows.filter(\.isTicked).map(\.source.root.path))) }
        }
        buttons.insertArrangedSubview(button, at: 0)
        (anywayButton, hasNewViews) = (button, true)
        return button
    }

    /// Where the first photo goes.
    private var exampleText: String { offer?.example.map { (to as NSString).appendingPathComponent($0) } ?? " " }

    /// The rest of a report, which may name thousands of files: text that scrolls and can be copied.
    private func showDetails() -> Bool {
        let outcome = isImporting ? nil : outcome, isEmpty = outcome?.rest.isEmpty ?? true
        if isEmpty { return details.map { Self.set($0.view, \.isHidden, true) } ?? false }
        guard let outcome, !hasDetails || details?.view.isHidden == true else { return false }
        let (view, height) = details ?? makeDetails()
        view.isHidden = false
        guard !hasDetails else { return true }
        hasDetails = true
        (view.documentView as! NSTextView).string = outcome.rest
        height.constant = CGFloat(min(max(outcome.lines, 3), 10)) * 15 + 6
        return true
    }

    private func makeDetails() -> (view: NSScrollView, height: NSLayoutConstraint) {
        let view = NSTextView.scrollableTextView(), text = view.documentView as! NSTextView
        text.isEditable = false
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.textColor = .labelColor
        text.setAccessibilityLabel("Files that were not copied")
        view.borderType = .bezelBorder
        let made = (view, view.heightAnchor.constraint(equalToConstant: 0))
        bottom.insertArrangedSubview(view, at: 2)  // under the status and the progress
        NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: Self.width - 60), made.1])
        (details, hasNewViews) = (made, true)
        return made
    }

    // MARK: Importing

    /// `anyway`: of which cards and folders what To had before comes too, this once.
    private func startImport(anyway: Set<String> = []) {
        guard !isBusy else { return }
        // What was typed last counts: the end of the editing says it.
        window?.makeFirstResponder(nil)
        outcome = nil
        (self.anyway, isStarting) = (anyway, true)
        replan()
        draw()
    }

    private func begin(_ plan: ImportPlan) {
        let copier = ImportCopier(plan, record: hooks.record)
        hooks.willCopy(copier)
        self.copier = copier
        isStarting = false
        lastFolders = []
        startTimer()
        redraw()
        let work = app.work(), unread = unlisted
        work?.begin()
        // The Mac does not go to sleep meanwhile, unless its lid is closed.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Importing photos")
        DispatchQueue(label: "peekaboo.import.copy", qos: .utility).async { [weak self] in
            var report = copier.run()
            let folders = copier.folders(in: report.places.firstIndex { $0.isWhole }).filter { access($0.path, F_OK) == 0 }
            ProcessInfo.processInfo.endActivity(activity)
            work?.end()
            report.unread = unread
            let outcome = Outcome(report, of: plan)
            // (Waits for it: so the plan, which may name ten thousands of files, is given back here and not on the main thread.)
            DispatchQueue.main.sync { self?.ended(outcome, folders) }
        }
    }

    private func stop() {
        isStarting = false
        if let copier {
            isStopping = true
            copier.stop()
        }
        if isOpen { draw() }
    }

    private func ended(_ outcome: Outcome, _ folders: [URL]) {
        copier = nil
        isStopping = false
        timer?.invalidate()
        timer = nil
        (self.outcome, hasDetails) = (outcome, false)
        lastFolders = folders
        offer = nil
        if window?.isVisible != true { app.toast(Self.toast(outcome.report, key: key)) }
        hooks.bounce()
        app.ended()
        takeSaved()
        redraw()
        // What is new now, on the cards too: photos may have come into a folder meanwhile.
        if isOpen { look() } else { rest() }
    }

    /// The key that shows the window.
    private var key: String? { KeyLabels.menuChord(for: .importPhotos, in: store.config.keymap).map(KeyLabels.label) }

    /// What the viewer says at the end when the window is closed.
    static func toast(_ report: ImportReport, key: String?) -> String {
        if report.isAllWell {
            return "\(ImportReport.files(report.copied)) imported\(report.destination) and checked" + (report.before == 0 ? ""
                : "; \(report.before.formatted()) imported before \(report.before == 1 ? "was" : "were") not found in "
                    + (report.beforeFolder ?? ImportReport.anyFolder))
        }
        if let refused = report.refused { return "Import: " + refused }
        let missing = report.missing
        let more = key.map { " (\($0) shows \(missing == 1 ? "it" : missing > 1 ? "them" : "more"))" } ?? ""
        // (To the one place that lacks them, when the other has everything.)
        let lacking = report.places.filter { !$0.isWhole }, place = report.places.count == 2 && lacking.count == 1 ? " to \(lacking[0].name)" : ""
        if missing > 0 { return "Import: \(ImportReport.files(missing)) \(missing == 1 ? "was" : "were") not copied" + place + more }
        return "Import: \(ImportReport.files(report.copied)) copied and checked" + (report.isStopped ? ", then stopped" : "") + more
    }

    // MARK: Progress

    private func startTimer() {
        guard timer == nil, isOpen else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Twice a second while photos are copied and the window is open; nothing while the viewer is being used.
    func tick() {
        guard let copier, !isStopping, isDrawn, window?.isVisible == true, app.isQuiet() else { return }
        let progress = copier.progress
        status.stringValue = Self.progressText(progress, of: copier.plan)
        bar.doubleValue = Double(progress.bytes)
        _ = Self.set(showButton, \.isEnabled, !folders.isEmpty)
    }

    /// `412 of 2,226 files · 17.0 of 91.2 GB · 182 MB/s · about 7 min left`, and `Backup is full` while the other place still gets
    /// everything.
    static func progressText(_ progress: ImportCopier.Progress, of plan: ImportPlan) -> String {
        let total = plan.bytes
        let (unit, name) = total >= 1_000_000_000_000 ? (1e12, "TB") : total >= 1_000_000_000 ? (1e9, "GB") : (1e6, "MB")
        func amount(_ bytes: Int64) -> String { (Double(bytes) / unit).formatted(.number.precision(.fractionLength(1))) }
        var parts = ["\(progress.files.formatted()) of \(ImportReport.files(plan.items.count))",
                     "\(amount(progress.bytes)) of \(amount(total)) \(name)"]
        if progress.bytesPerSecond > 0 { parts.append("\(Int(progress.bytesPerSecond / 1e6).formatted()) MB/s") }
        if let left = progress.secondsLeft { parts.append("about \(ImportReport.duration(left)) left") }
        parts += progress.ended
        return parts.joined(separator: " · ")
    }

    // MARK: Quit

    /// Peekaboo is about to quit or to restart: false when photos are still imported, or are about to be, and the user keeps it.
    /// Stop and Quit ends the import; the quit then waits until the files under way are gone (`App.work`).
    func mayQuit() -> Bool {
        guard isBusy, !isStopping else { return true }
        let all = copier?.plan.items.count ?? 0, left = all - (copier?.progress.files ?? 0)
        guard left > 0 || isStarting else { return true }
        guard hooks.askQuit(Self.question(left: left, of: all, isAnyway: copier?.needsAnyway ?? !anyway.isEmpty)) == .stop
        else { return false }
        if isBusy { stop() }  // (it may have ended while the question was up)
        return true
    }

    /// `all` 0: Import was just pressed, and nothing is known yet. `isAnyway`: Import alone would not bring all that is left.
    static func question(left: Int, of all: Int, isAnyway: Bool = false) -> InstallAlert<QuitChoice> {
        let next = isAnyway ? ImportReport.anyway : "The next import"
        return InstallAlert(message: "Photos are still being imported.",
                            information: all == 0 ? "No file is copied yet. \(next) brings them all."
                                : "\(left.formatted()) of \(ImportReport.files(all)) \(left == 1 ? "is" : "are") not copied yet. "
                                    + "\(next) goes on where this one stopped.",
                            buttons: [.init(title: "Keep Importing", choice: .keep), .init(title: "Stop and Quit", choice: .stop)],
                            escape: .keep)
    }
}

private extension ImportPlan {
    /// By the path of each card and folder.
    var countsByPath: [String: Count] { Dictionary(uniqueKeysWithValues: zip(request.sources.map(\.root.path), counts)) }
}
