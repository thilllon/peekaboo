import AppKit
import PeekabooCore
import os

/// The import window (`app.import`, ⇧⌘I, #131): the cards that are in and folders the user adds, the folder their photos go to
/// (`[import]` of config.toml), what is to be copied, the progress of it and what happened.
///
/// Nothing of it exists, and no volume is asked for, until it is first opened. The main thread has the labels and buttons: cards
/// are found, listed and compared with what is there on one utility queue, and copied by `ImportCopier` on threads of its own.
/// The window can be closed while photos are copied; the viewer then says how it went.
final class ImportWindowController: NSWindowController, NSWindowDelegate {
    /// What the import asks of the system. As made here nothing is asked: `live` is the app's, and tests set what they need.
    struct Hooks {
        /// The mounted volumes, and what DiskArbitration says of one. Asked on the utility queue.
        var volumes: () -> [AppInstall.Volume] = { [] }
        var disk: (URL) -> DiskDescription? = { _ in nil }
        /// Where volumes are mounted.
        var mounts = "/Volumes/"
        /// Where the mount and unmount notifications come from; asked on the utility queue.
        var notifications: () -> NotificationCenter = { .default }
        /// Ask for a folder; its path, `~/…` in the home folder.
        var chooseFolder: (NSWindow?, @escaping (String) -> Void) -> Void = { _, _ in }
        /// Ask whether a quit may stop the import, at once.
        var askQuit: (InstallAlert<QuitChoice>) -> QuitChoice = { _ in .keep }
        /// Peekaboo is not in front: have its Dock icon bounce once.
        var bounce: () -> Void = {}
        /// An import is about to begin.
        var willCopy: (ImportCopier) -> Void = { _ in }

        static let live = Hooks(
            volumes: { AppInstall.mountedVolumes() }, disk: { DiskDescription($0) },
            notifications: { NSWorkspace.shared.notificationCenter }, chooseFolder: FilesPane.chooseFolder,
            askQuit: { $0.run() }, bounce: { if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) } })
    }

    /// What the import asks of the app.
    struct App {
        /// Open folders in the viewer.
        var open: ([URL]) -> Void = { _ in }
        var toast: (String) -> Void = { _ in }
        var openConfigFile: () -> Void = {}
        /// Nobody steps through photos just now: the progress may be drawn.
        var isQuiet: () -> Bool = { true }
        /// What a quit waits for: the import is in it.
        var work: () -> FileActions.FileWork? = { nil }
        /// The import has ended.
        var ended: () -> Void = {}
    }

    enum QuitChoice { case keep, stop }

    /// A card or folder in the window.
    private struct Row {
        enum State {
            case new
            case looking(Flag)
            case listed(ImportSource.Listing)
            /// Why it cannot be listed.
            case failed(String)
        }

        let source: ImportSource
        /// The user added it: it is no card that was found.
        let isAdded: Bool
        var isTicked: Bool
        var state = State.new

        var isLooking: Bool {
            switch state {
            case .new, .looking: return true
            case .listed, .failed: return false
            }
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
    /// The cards were looked for since the window opened.
    private var hasLooked = false
    /// What the window says of To and Folder. What it could not save (config.toml has an error) counts all the same.
    private var to: String
    private var folder: String
    /// What config.toml said of them when it was last loaded.
    private var saved: (to: String, folder: String)

    /// The plan of what the window shows, or of what it showed a moment ago; nil when that cannot be imported.
    private var plan: ImportPlan?
    private var planning: (request: ImportPlan.Request, flag: Flag)?
    /// Import was pressed: the plan under way is to begin.
    private var isStarting = false
    /// The import that runs, and what could not be listed of its cards.
    private var copier: ImportCopier?
    private var unread: [String] = []
    private var isStopping = false
    /// How the last import went, until something in the window is changed.
    private(set) var report: ImportReport?
    /// The folders its photos went to.
    private var folders: [URL] = []
    /// Between the window's opening and its closing; also while it is in the Dock.
    private var isOpen = false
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
    private let toLabel = NSTextField(labelWithString: "")
    private var chooseButton: NSButton!
    private var addButton: NSButton!
    private(set) var folderField: NSTextField!
    private(set) var example = SettingsForm.noteLabel(" ")
    private(set) var status = NSTextField(wrappingLabelWithString: " ")
    private(set) var bar = NSProgressIndicator()
    /// The rest of a report: made at the first one that has more to say (its layout costs the first opening 6 ms).
    private var details: (view: NSScrollView, height: NSLayoutConstraint)?
    private let bottom = NSStackView()
    private(set) var showButton: NSButton!
    private(set) var importButton: NSButton!
    private static let width: CGFloat = 620

    var isImporting: Bool { copier != nil }

    init(store: ConfigStore, app: App, hooks: Hooks, presentation: Presentation = .interactive) {
        model = SettingsModel(store: store)
        form = SettingsForm(model: model)
        self.app = app
        self.hooks = hooks
        self.presentation = presentation
        banner = ConfigProblemBanner(app.openConfigFile)
        saved = (store.config.importTo, store.config.importFolder)
        (to, folder) = saved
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
        showTo()
        showRows()
        showState()
        window.contentView = content
        configObserver = NotificationCenter.default.addObserver(forName: ConfigStore.didLoadNotification, object: store,
                                                                queue: .main) { [weak self] _ in self?.configLoaded() }
        model.onProblemChanged = { [weak self] in self?.showProblem() }
        showProblem()
        window.fitContent()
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
        chooseButton = form.button("Choose…") { [weak self] in
            guard let self else { return }
            hooks.chooseFolder(self.window) { [weak self] path in self?.choose(path) }
        }
        toLabel.lineBreakMode = .byTruncatingMiddle
        toLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        form.row("To:", toLabel, chooseButton)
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
            guard let self else { return }
            app.open(folders)
        }
        importButton = form.button("Import") { [weak self] in
            guard let self else { return }
            if isImporting { stop() } else { startImport() }
        }
        let buttons = NSStackView(views: [NSView(), showButton, importButton])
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

    /// Bring the window to the front, and look for cards when it was closed; headless: order it in out of sight.
    func show() {
        if !isOpen {
            isOpen = true
            // Before the first look, so that no card comes in between.
            watchVolumes()
            if isImporting { startTimer() } else {
                forgetListings()
                showRows()
                stay(" ")
                look()
            }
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
        if !isImporting, !isStarting { rest() }
    }

    /// Closed, and nothing is copied: nothing is asked, listed or heard of any more.
    private func rest() {
        planning?.flag.raise()
        planning = nil
        forgetListings()
        queue.async { [observers] in observers.remove() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // To may have changed in Finder meanwhile.
        replan()
    }

    private func showProblem() {
        if banner.show(model.problem) { window?.fitContent() }
    }

    // MARK: Cards and folders

    /// Look for the cards on the queue. While photos are copied the window stays as it is: it looks again at the end.
    private func look() {
        guard isOpen, !isImporting else { return }
        let hooks = hooks, to = toURL
        queue.async { [weak self] in
            let cards = ImportSource.cards(in: hooks.volumes(), under: hooks.mounts, disk: hooks.disk).map { ($0, $0.holds(to)) }
            DispatchQueue.main.async { self?.found(cards) }
        }
    }

    private func found(_ cards: [(card: ImportSource, holdsTo: Bool)]) {
        guard isOpen, !isImporting else { return }
        let before = rows, first = !hasLooked
        rows = cards.map { card, holdsTo in
            before.first { $0.source == card && !$0.isAdded } ?? Row(source: card, isAdded: false, isTicked: !holdsTo)
        } + before.filter { row in row.isAdded && !cards.contains { $0.card.root.path == row.source.root.path } }
        hasLooked = true
        for row in before where !rows.contains(where: { $0.source == row.source }) {
            if case .looking(let flag) = row.state { flag.raise() }
        }
        let isNew = rows.contains { if case .new = $0.state { true } else { false } }
        // (To's disk may be what came.)
        if first || isNew || rows.map(\.source) != before.map(\.source) { sourcesChanged() } else { replan() }
    }

    private func sourcesChanged() {
        // Another card of the same name may come to the same place, with other photos under the same paths.
        queue.async { [compared] in compared.pairs = [:] }
        list()
        showRows()
        replan()
    }

    /// List each card and folder that is not listed yet, on the queue.
    private func list() {
        for index in rows.indices {
            guard case .new = rows[index].state else { continue }
            let flag = Flag(), source = rows[index].source
            rows[index].state = .looking(flag)
            queue.async { [weak self] in
                let state: Row.State
                do {
                    guard let listing = try source.list(isStopped: { flag.isUp }) else { return }
                    state = .listed(listing)
                } catch {
                    state = .failed(Self.reason(error, source))
                }
                DispatchQueue.main.async { self?.listed(state, flag) }
            }
        }
    }

    private func listed(_ state: Row.State, _ flag: Flag) {
        guard let index = rows.firstIndex(where: { if case .looking(let own) = $0.state { own === flag } else { false } }) else { return }
        rows[index].state = state
        showRows()
        replan()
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

    /// The listings are not of now any more: each is made again at the next look.
    private func forgetListings(at path: String? = nil) {
        for index in rows.indices where path == nil || rows[index].source.root.path == path {
            if case .looking(let flag) = rows[index].state { flag.raise() }
            rows[index].state = .new
        }
    }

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
                        if let volume { self?.forgetListings(at: volume) }
                        self?.look()
                    }
                }
            }
        }
    }

    /// Add Folder…: photos are taken from it too, until Peekaboo quits.
    func add(_ path: String) {
        let url = Self.url(path)
        queue.async { [weak self] in
            let source = ImportSource(folder: url)
            DispatchQueue.main.async {
                guard let self, let source, !self.isImporting else { return }
                self.report = nil
                if let index = self.rows.firstIndex(where: { $0.source.root.path == source.root.path }) {
                    self.rows[index].isTicked = true
                } else {
                    self.rows.append(Row(source: source, isAdded: true, isTicked: true))
                }
                self.sourcesChanged()
            }
        }
    }

    private func tick(_ source: ImportSource, _ isTicked: Bool) {
        guard let index = rows.firstIndex(where: { $0.source == source }) else { return }
        rows[index].isTicked = isTicked
        showRows()
        changed()
    }

    // MARK: To and Folder

    private static func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true) }
    private var toURL: URL { Self.url(to) }

    /// Choose…: photos go to the folder at `path`.
    private func choose(_ path: String) {
        guard path != to else { return }
        to = path
        model.set("to", in: "import", to: .string(path), default: .string(AppConfig().importTo))
        showTo()
        changed()
    }

    private func typed(_ text: String) {
        guard text != folder else { return }
        folder = text
        changed()
    }

    private func showTo() {
        toLabel.stringValue = to
        toLabel.toolTip = to
    }

    /// config.toml was loaded: what somebody else wrote there counts, what this window did is known.
    private func configLoaded() {
        model.fileLoaded()
        showProblem()
        takeSaved()
    }

    private func takeSaved() {
        let now = (to: store.config.importTo, folder: store.config.importFolder)
        guard now != saved, !isImporting else { return }
        saved = now
        guard now != (to, folder), folderField.currentEditor() == nil else { return }
        (to, folder) = now
        form.refresh()
        showTo()
        replan()
    }

    private var store: ConfigStore { model.store }

    // MARK: What is to be copied

    /// The user changed something: what the last import did is no longer the news.
    private func changed() {
        report = nil
        replan()
    }

    /// Work out on the queue what the window as it is would copy; a newer request ends the one before. `starts`: and begin.
    private func replan(starts: Bool = false) {
        guard isOpen, !isImporting else { return }
        let ticked = rows.filter(\.isTicked)
        let place: ImportFolder
        do {
            guard !ticked.contains(where: \.isLooking), hasLooked else { return stay(" ") }
            place = try ImportFolder(folder)
        } catch {
            return stay("\(error)")
        }
        var sources: [ImportSource] = [], files: [[ImageFile]] = []
        for row in ticked {
            guard case .listed(let listing) = row.state else { continue }
            sources.append(row.source)
            files.append(listing.files)
        }
        let request = ImportPlan.Request(sources: sources, destinations: [toURL], folder: place)
        isStarting = starts || isStarting && request == planning?.request
        planning?.flag.raise()
        let flag = Flag()
        planning = (request, flag)
        queue.async { [compared, weak self] in
            let result = Result { try ImportPlan.make(request, files: files, compared: &compared.pairs, isStopped: { flag.isUp }) }
            DispatchQueue.main.async { self?.planned(result, flag) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, planning?.flag === flag else { return }
            showState("Comparing with what is there…")
        }
    }

    /// Nothing can be imported, for the reason in `text`.
    private func stay(_ text: String) {
        planning?.flag.raise()
        planning = nil
        isStarting = false
        plan = nil
        example.stringValue = " "
        showState(text)
    }

    private func planned(_ result: Result<ImportPlan?, Error>, _ flag: Flag) {
        guard planning?.flag === flag else { return }
        let starts = isStarting
        planning = nil
        isStarting = false
        switch result {
        case .failure(let error): stay("\(error)")
        case .success(nil): break
        case .success(let made?):
            plan = made
            example.stringValue = made.example.map { (to as NSString).appendingPathComponent($0) } ?? " "
            if starts, canStart { return begin(made) }
            showState()
        }
        showRows()
        if !isOpen {
            app.toast("Import: " + status.stringValue)
            rest()
        }
    }

    private var canStart: Bool { plan.map { !$0.items.isEmpty && $0.spaces.allSatisfy(\.isEnough) } ?? false }

    /// What of the ticked cards and folders could not be listed.
    private var unlisted: [String] {
        rows.filter(\.isTicked).flatMap { row -> [String] in
            switch row.state {
            case .listed(let listing): return listing.unread
            case .failed(let reason): return ["\(row.source.name): \(reason)"]
            case .new, .looking: return []
            }
        }
    }

    /// The line above the buttons, before an import.
    private var planText: String {
        guard let plan else { return " " }
        guard !plan.items.isEmpty else {
            guard plan.counts.contains(where: { $0.files > 0 }) else { return " " }
            return unlisted.isEmpty ? "Everything is there already." : "Everything that could be read is there already."
        }
        if let full = plan.spaces.first(where: { !$0.isEnough }) {
            return "Not enough space on \(full.volume): \(Self.size(full.needed)) to copy, \(Self.size(max(0, full.free))) free."
        }
        let free = plan.spaces.map { "\(Self.size($0.free)) free on \($0.volume)" }.joined(separator: ", ")
        return "\(ImportReport.files(plan.items.count)) to copy, \(Self.size(plan.bytes)). \(free)."
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    // MARK: Showing it

    /// `2,310 files, 96.4 GB · 1,204 new`, or why there is nothing.
    private func text(of row: Row) -> String {
        guard case .listed(let listing) = row.state else { return row.isLooking ? "Looking…" : "" }
        var parts = [listing.files.isEmpty ? "No photos" : "\(ImportReport.files(listing.files.count)), \(Self.size(listing.bytes))"]
        if !listing.files.isEmpty, row.isTicked, let plan, let n = plan.request.sources.firstIndex(of: row.source) {
            let count = plan.counts[n]
            parts.append(count.new == 0 ? "nothing new" : count.new == count.files ? "all new" : "\(count.new.formatted()) new")
        }
        if !listing.unread.isEmpty {
            let count = listing.unread.count
            parts.append(count == 1 ? "1 folder cannot be read" : "\(count.formatted()) folders cannot be read")
        }
        return parts.joined(separator: " · ")
    }

    private var shownSources: [ImportSource]?

    /// A checkbox for each card and folder, built again only when others are there.
    private func showRows() {
        let sources = rows.map(\.source)
        if shownSources != sources || sources.isEmpty {
            shownSources = sources
            for view in sourceList.arrangedSubviews { view.removeFromSuperview() }
            boxes = []
            notes = []
            for source in sources {
                let target = ControlAction { [weak self] box in self?.tick(source, (box as? NSButton)?.state == .on) }
                let box = NSButton(checkboxWithTitle: "", target: target, action: #selector(ControlAction.fire(_:)))
                objc_setAssociatedObject(box, &Self.targetKey, target, .OBJC_ASSOCIATION_RETAIN)
                box.lineBreakMode = .byTruncatingMiddle
                box.widthAnchor.constraint(lessThanOrEqualToConstant: 480).isActive = true
                let note = SettingsForm.noteLabel("")
                boxes.append(box)
                notes.append(note)
                sourceList.addArrangedSubview(box)
                sourceList.addArrangedSubview(note)
            }
            if sources.isEmpty {
                let text = hasLooked ? "No card found. Put one in, or add a folder." : "Looking…"
                sourceList.addArrangedSubview(NSTextField(labelWithString: text))
            }
        }
        for (n, row) in rows.enumerated() {
            let text = text(of: row)
            let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let title = NSMutableAttributedString(string: row.source.name,
                                                  attributes: [.font: font, .foregroundColor: NSColor.controlTextColor])
            title.append(NSAttributedString(string: "   " + text,
                                            attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            var reason = ""
            if case .failed(let why) = row.state { reason = why }
            boxes[n].attributedTitle = title
            boxes[n].state = row.isTicked ? .on : .off
            boxes[n].isEnabled = !isImporting
            boxes[n].toolTip = row.source.root.path
            boxes[n].setAccessibilityLabel([row.source.name, text, reason].filter { !$0.isEmpty }.joined(separator: ", "))
            notes[n].stringValue = reason
            notes[n].isHidden = reason.isEmpty
        }
        window?.fitContent()
    }

    private static var targetKey = 0

    /// The line above the buttons, the bar, what went wrong and what can be pressed. `text`: instead of the plan's.
    private func showState(_ text: String? = nil) {
        if let copier {
            status.stringValue = isStopping ? "Stopping…" : Self.progressText(copier.progress, of: copier.plan)
        } else if let report {
            let lines = report.text.split(separator: "\n", maxSplits: 1).map(String.init)
            status.stringValue = lines[0]
            showDetails(lines.count > 1 ? lines[1] : "")
        } else {
            status.stringValue = text ?? planText
        }
        if copier != nil || report == nil { showDetails("") }
        bar.isHidden = copier == nil
        for control in [addButton, chooseButton, folderField] as [NSControl] { control.isEnabled = copier == nil }
        showButton.isEnabled = copier == nil && !folders.isEmpty
        importButton.title = copier == nil ? "Import" : "Stop"
        // Stop has no key: a stray one stops nothing.
        importButton.keyEquivalent = copier == nil ? "\r" : ""
        importButton.isEnabled = copier == nil ? canStart : !isStopping
        window?.fitContent()
    }

    /// The rest of a report, which may name thousands of files: text that scrolls and can be copied.
    private func showDetails(_ text: String) {
        details?.view.isHidden = text.isEmpty
        guard !text.isEmpty else { return }
        let (view, height) = details ?? makeDetails()
        let textView = view.documentView as! NSTextView
        if textView.string != text { textView.string = text }
        let lines = text.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        height.constant = CGFloat(min(max(lines, 3), 10)) * 15 + 6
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
        details = made
        return made
    }

    // MARK: Importing

    private func startImport() {
        guard !isImporting else { return }
        // What was typed last counts: the end of the editing says it.
        window?.makeFirstResponder(nil)
        // The plan is made again: To may have got files since.
        report = nil
        replan(starts: true)
    }

    private func begin(_ plan: ImportPlan) {
        let copier = ImportCopier(plan)
        hooks.willCopy(copier)
        self.copier = copier
        unread = unlisted
        folders = []
        bar.maxValue = Double(max(plan.bytes, 1))
        bar.doubleValue = 0
        startTimer()
        showRows()
        showState()
        let work = app.work()
        work?.begin()
        // The Mac does not go to sleep meanwhile, unless its lid is closed.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Importing photos")
        DispatchQueue(label: "peekaboo.import.copy", qos: .utility).async { [weak self] in
            let report = copier.run(), folders = Self.folders(of: plan)
            ProcessInfo.processInfo.endActivity(activity)
            work?.end()
            DispatchQueue.main.async { self?.ended(report, folders) }
        }
    }

    /// The folders that the photos of `plan` went to. Looks at the disk.
    private static func folders(of plan: ImportPlan) -> [URL] {
        var seen: Set<String> = []
        return plan.items.map(\.folder).filter { seen.insert($0).inserted }.map {
            $0.isEmpty ? plan.request.destinations[0] : plan.request.destinations[0].appendingPathComponent($0, isDirectory: true)
        }.filter { access($0.path, F_OK) == 0 }
    }

    private func stop() {
        isStopping = true
        copier?.stop()
        showState()
    }

    private func ended(_ report: ImportReport, _ folders: [URL]) {
        var report = report
        if !unread.isEmpty {
            report.notes.append((unread.count == 1 ? "This could not be read, and nothing of it was copied:"
                : "These could not be read, and nothing of them was copied:") + "\n" + unread.joined(separator: "\n"))
        }
        copier = nil
        isStopping = false
        timer?.invalidate()
        timer = nil
        self.report = report
        self.folders = report.copied > 0 ? folders : []
        plan = nil
        showRows()
        showState()
        if window?.isVisible != true { app.toast(Self.toast(report, key: key)) }
        hooks.bounce()
        app.ended()
        takeSaved()
        // Nothing is new now, or what was not copied is.
        if isOpen { look() } else { rest() }
    }

    /// The key that shows the window.
    private var key: String? { KeyLabels.menuChord(for: .importPhotos, in: store.config.keymap).map(KeyLabels.label) }

    /// What the viewer says at the end when the window is closed.
    static func toast(_ report: ImportReport, key: String?) -> String {
        if report.isAllWell { return "\(ImportReport.files(report.copied)) imported and checked" }
        if let refused = report.refused { return "Import: " + refused }
        let missing = report.missing
        let more = key.map { " (\($0) shows \(missing == 1 ? "it" : missing > 1 ? "them" : "more"))" } ?? ""
        if missing > 0 { return "Import: \(ImportReport.files(missing)) \(missing == 1 ? "was" : "were") not copied" + more }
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
        guard let copier, !isStopping, window?.isVisible == true, app.isQuiet() else { return }
        let progress = copier.progress
        status.stringValue = Self.progressText(progress, of: copier.plan)
        bar.doubleValue = Double(progress.bytes)
    }

    /// `412 of 2,226 files · 17.0 of 91.2 GB · 182 MB/s · about 7 min left`.
    static func progressText(_ progress: ImportCopier.Progress, of plan: ImportPlan) -> String {
        let total = plan.bytes
        let (unit, name) = total >= 1_000_000_000_000 ? (1e12, "TB") : total >= 1_000_000_000 ? (1e9, "GB") : (1e6, "MB")
        func amount(_ bytes: Int64) -> String { (Double(bytes) / unit).formatted(.number.precision(.fractionLength(1))) }
        var parts = ["\(progress.files.formatted()) of \(ImportReport.files(plan.items.count))",
                     "\(amount(progress.bytes)) of \(amount(total)) \(name)"]
        if progress.bytesPerSecond > 0 { parts.append("\(Int(progress.bytesPerSecond / 1e6).formatted()) MB/s") }
        if let left = progress.secondsLeft { parts.append("about \(ImportReport.duration(left)) left") }
        return parts.joined(separator: " · ")
    }

    // MARK: Quit

    /// Peekaboo is about to quit or to restart: false when photos are still imported and the user keeps it. Stop and Quit ends
    /// the import; the quit then waits until the files under way are gone (`App.work`).
    func mayQuit() -> Bool {
        guard let copier, !isStopping else { return true }
        let all = copier.plan.items.count, left = all - copier.progress.files
        guard left > 0 else { return true }
        guard hooks.askQuit(Self.question(left: left, of: all)) == .stop else { return false }
        if isImporting { stop() }  // (it may have ended while the question was up)
        return true
    }

    static func question(left: Int, of all: Int) -> InstallAlert<QuitChoice> {
        InstallAlert(message: "Photos are still being imported.",
                     information: "\(left.formatted()) of \(ImportReport.files(all)) are not copied yet. "
                         + "The next import goes on where this one stopped.",
                     buttons: [.init(title: "Keep Importing", choice: .keep), .init(title: "Stop and Quit", choice: .stop)],
                     escape: .keep)
    }
}
