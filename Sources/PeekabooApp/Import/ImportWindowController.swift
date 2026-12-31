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
        /// The mounted volumes, and what DiskArbitration says of one. Asked on any thread but the main one.
        var volumes: () -> [AppInstall.Volume] = { [] }
        var disk: (URL) -> DiskDescription? = { _ in nil }
        /// Where volumes are mounted.
        var mounts = "/Volumes/"
        /// The disk of a folder that photos are to go to; nil when the folder or its disk is not there. Asked on any thread but the main
        /// one.
        var destination: (URL) -> ImportDisk? = { _ in nil }
        /// What was imported before; nil: nothing is known of it, and nothing kept.
        var record: ImportRecord?
        /// Where the mount and unmount notifications come from; asked on any thread but the main one.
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
        /// Ejects the volume at a URL and all else that is on its card, and returns once it may be taken out. Asked for on the main
        /// thread, and called on another one. nil: nothing can be ejected, and there is no button for it.
        var ejector: () -> ((URL) throws -> Void)? = { nil }
        /// A card in use is tried again after this many seconds.
        var ejectAgainAfter = 1.0
        /// One of these media (`DiskDescription.media`) is still in, mounted or not. Asked on another thread than the main one.
        var isIn: (Set<UInt64>) -> Bool = { _ in false }

        /// `disk`, asked once for each volume.
        func describing() -> (URL) -> DiskDescription? {
            var known: [URL: DiskDescription?] = [:]
            return { url in
                if let disk = known[url] { return disk }
                let disk = disk(url)
                known[url] = .some(disk)
                return disk
            }
        }

        static let live = Hooks(
            volumes: { AppInstall.mountedVolumes() }, disk: { DiskDescription($0) },
            destination: { ImportDisk(folder: $0) }, record: .standard, notifications: { NSWorkspace.shared.notificationCenter },
            chooseFolder: FilesPane.chooseFolder, untickedBackup: { UserDefaults.standard.string(forKey: untickedBackupKey) },
            keepUntickedBackup: { UserDefaults.standard.set($0, forKey: untickedBackupKey) },
            askQuit: { $0.run() }, bounce: { if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) } },
            // (Never in a test's process, whoever asks.)
            ejector: { NSApp.activationPolicy() == .prohibited ? nil : { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) } },
            isIn: ImportDisk.isIn)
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
        /// These volumes are about to be ejected: have the viewer and its file actions let go of all that is on them, and say when
        /// that is so, or what still reads or writes there (`copying the picks`).
        var letGo: ([URL], @escaping (String?) -> Void) -> Void = { $1(nil) }
        /// What came of it.
        var ejected: ([URL], CardEjector.End) -> Void = { _, _ in }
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
            /// It is being ejected, and not read any more.
            case ejecting(Ejection)
            /// It was ejected. The row says so (`farewell`) until another card is put in or the window closes, and keeps its place: no
            /// other card's button comes under the pointer.
            case out
            /// Somebody took it out while photos are copied, which nothing else is looked at for: another card may be at its place, of the
            /// same name. The row says no more of it than what is copied (`farewell`), until the end or until another card is put in.
            case taken
        }

        let source: ImportSource
        /// The user added it: it is no card that was found.
        let isAdded: Bool
        var isTicked: Bool
        var state = State.looking
        /// The volumes that go when it is ejected (`ImportSource.ejected`); none: it has no button for that.
        var ejects: [URL] = []
        /// Why it, or something else on it, could not be ejected.
        var stays = ""
        /// What it says of its photos once it was ejected.
        var farewell = ""
        /// The volume that it is or lies on, and what that is on: only this tells it from another card of its name. nil: no such volume.
        var mount: Mount?

        var path: String { source.root.path }
        var isLooking: Bool { if case .looking = state { true } else { false } }
        var isOut: Bool { if case .out = state { true } else { false } }
        var isTaken: Bool { if case .taken = state { true } else { false } }
        var isLeaving: Bool { if case .ejecting = state { true } else { isOut } }
        /// It may be taken out: nothing on it is mounted any more.
        var isFree: Bool { isOut && stays.isEmpty }
    }

    private struct Mount {
        let volume: URL
        let media: Set<UInt64>

        /// `disk` describes what is at its place now.
        func isSame(_ disk: DiskDescription?) -> Bool { media.isEmpty ? disk != nil : disk?.media.isDisjoint(with: media) == false }
    }

    /// A card that is being ejected, with all that is on it.
    private final class Ejection {
        let volumes: [URL]
        /// What was known of the cards and folders on it, by their paths: it counts again when the card stays.
        let states: [String: Row.State]
        /// Where the volumes are (`ImportSource.place`), once it is known that macOS is asked for them.
        var places: Set<String> = []
        /// macOS has not answered for a while.
        var isSlow = false

        init(_ volumes: [URL], _ rows: [Row]) {
            self.volumes = volumes
            states = Dictionary(rows.map { ($0.path, $0.state) }, uniquingKeysWith: { first, _ in first })
        }

        static func ~= (ejection: Ejection, other: Ejection) -> Bool { ejection === other }

        /// `EOS_DIGITAL and DATA`
        static func name(_ volumes: [URL]) -> String {
            volumes.map(\.lastPathComponent).formatted(.list(type: .and).locale(.init(identifier: "en")))
        }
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
        /// The paths of those of which it brings what To had before too, as a press on Import Anyway asks for: nothing to show, as Import
        /// would copy less.
        let anyway: Set<String>
        /// By the path of each card and folder.
        let counts: [String: ImportPlan.Count]
        /// Where else the files are that come from another card or folder (`ImportPlan.Count.shared`): `on`, `EOS_DIGITAL`.
        let elsewhere: [String: (at: String, name: String)]

        init(_ plan: ImportPlan, folder: String) {
            (destinations, self.folder) = (plan.request.destinations, folder)
            (files, bytes, example, places, spaces) = (plan.items.count, plan.bytes, plan.example, plan.places, plan.spaces)
            (isOneDisk, before, beforeFolder) = (plan.isOneDisk, plan.before, plan.beforeFolder)
            (hasSpaceForBefore, lacking, counts) = (plan.hasSpaceForBefore, plan.lacking, plan.countsByPath)
            let sources = plan.request.sources
            anyway = Set(plan.request.anyway.map { sources[$0].root.path })
            elsewhere = counts.filter { $1.shared > 0 }.mapValues { count in
                let others = count.others.map { sources[$0] }, areCards = others.allSatisfy(\.isCard)
                return (areCards ? "on" : "in",
                        others.count == 1 ? others[0].name : "\(others.count) \(areCards ? "other cards" : "others of these")")
            }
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

    /// Ends what runs on another thread: its result is not wanted any more.
    final class Flag: Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: false)
        var isUp: Bool { lock.withLock { $0 } }
        func raise() { lock.withLock { $0 = true } }
    }

    /// The cards and folders that the queue reads now, by their paths: ejecting a card waits for what reads that one, and for no other.
    private final class Reads: @unchecked Sendable {
        private let condition = NSCondition()
        private var now: Set<String> = []

        /// `read` reads what is at `paths`. On the queue only: one at a time.
        func of<T>(_ paths: [String], _ read: () throws -> T) rethrows -> T {
            condition.withLock { now = Set(paths) }
            defer {
                condition.withLock {
                    now = []
                    condition.broadcast()
                }
            }
            return try read()
        }

        /// Blocks until none of `paths` is read.
        func wait(for paths: Set<String>) {
            condition.withLock { while !now.isDisjoint(with: paths) { condition.wait() } }
        }
    }
    private let reads = Reads()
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
    /// The cards and folders that go with one that is ejected, by their paths: a listing of one ends here, also while photos of others are
    /// copied. And the volumes that macOS is asked for, as `ImportSource.place` has them: what else leads there is not read either, and
    /// no photo goes there. Any thread.
    private let ejecting = OSAllocatedUnfairLock(initialState: (rows: Set<String>(), volumes: Set<String>()))
    /// Counts the looks at what is still in (`check`): only the last one says something.
    private var checks = 0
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
    private(set) var isOpen = false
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
    private(set) var lastRise: Rise?
    private let banner: ConfigProblemBanner
    private let sourceList = NSStackView()
    private(set) var boxes: [NSButton] = []
    /// Beside each checkbox: nil where macOS cannot eject what it is.
    private(set) var ejectButtons: [NSButton?] = []
    private var notes: [NSTextField] = []
    private let toLabel = ImportWindowController.pathLabel()
    private var chooseButton: NSButton!
    /// Made once the cards were looked for: the first checkbox of a process takes 4 ms, which the opening does not wait for.
    private(set) var backupBox: NSButton!
    private let backupStack = NSStackView()
    /// Made then too.
    private(set) var openBox: NSButton?
    private let openStack = NSStackView()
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

    /// The volumes that are being ejected.
    var leaving: [URL] { rows.flatMap { row -> [URL] in if case .ejecting(let ejection) = row.state { ejection.volumes } else { [] } } }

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
        openStack.heightAnchor.constraint(equalToConstant: 16).isActive = true  // the checkbox's place
        for view in [status, bar, buttons, openStack] { bottom.addArrangedSubview(view) }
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

    /// How the window comes up.
    enum Rise: Equatable {
        /// Somebody asked for it: it is the key window, of the app in front.
        case asked
        /// It takes no key and no focus, from no app.
        case front
        /// Nor does it cover the window of this number, which is typed in.
        case below(Int)

        init(byItself: Bool, key: NSWindow?) {
            self = !byItself ? .asked : key.flatMap { $0.windowController is ViewerWindowController ? nil : .below($0.windowNumber) } ?? .front
        }

        func show(_ window: NSWindow) {
            switch self {
            case .asked:
                window.makeKeyAndOrderFront(nil)
                NSApp.activate()
            case .front: window.orderFrontRegardless()
            case .below(let key): window.order(.below, relativeTo: key)
            }
        }
    }

    /// Bring the window to the front, and look for cards when it was closed; headless: order it in out of sight. `byItself`: nobody
    /// asked for it (`CardWatch`).
    func show(byItself: Bool = false) {
        if !isOpen {
            isOpen = true
            // Before the first look, so that no card comes in between.
            watchVolumes()
            if isImporting {
                startTimer()
                check()
            } else {
                outcome?.isPast = true  // no card was heard of meanwhile: one of the same name may be in
                forgetListings()
                offer = nil
                look()
            }
            draw()
        }
        let wasVisible = window?.isVisible == true, rise = Rise(byItself: byItself, key: NSApp.keyWindow)
        lastRise = rise
        if let window { if presentation == .headless { window.orderInOutOfSight() } else { rise.show(window) } }
        // No field has the focus: Return is the button's.
        if !wasVisible { window?.makeFirstResponder(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)  // (a folder just typed is saved)
        isOpen = false
        timer?.invalidate()
        timer = nil
        rows.removeAll(where: \.isOut)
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
        openBox?.state = store.config.importOpenOnCard ? .on : .off
        if banner.show(model.problem) { window?.fitContent() }
    }

    // MARK: Cards and folders

    /// Look for the cards on the queue. While photos are copied the window only looks whether they are still in: for others, at the end.
    private func look() {
        guard !isImporting else { return check() }
        guard isOpen else { return }
        let hooks = hooks, destinations = destinations, canEject = hooks.ejector() != nil, added = rows.filter(\.isAdded).map(\.source)
        queue.async { [weak self] in
            let volumes = hooks.volumes(), disk = hooks.describing()
            let cards = ImportSource.cards(in: volumes, under: hooks.mounts, disk: disk).map { card in
                Row(source: card, isAdded: false, isTicked: !destinations.contains(where: card.holds),
                    ejects: canEject ? card.ejected(among: volumes, disk: disk) : [],
                    mount: Mount(volume: card.root, media: disk(card.root)?.media ?? []))
            }
            let mounts = added.map { ($0.root.path, Self.mount(of: $0, volumes, hooks, disk)) }
            DispatchQueue.main.async { self?.found(cards, Dictionary(mounts) { first, _ in first }) }
        }
    }

    /// Which volume an added folder is on; nil on the startup disk. Asks the folder's: not on the main thread.
    private static func mount(of folder: ImportSource, _ volumes: [AppInstall.Volume], _ hooks: Hooks,
                              _ disk: (URL) -> DiskDescription?) -> Mount? {
        let mounted = volumes.map(\.url).filter { $0.path.hasPrefix(hooks.mounts) }
        guard !mounted.isEmpty, let place = ImportSource.place(of: folder.root),
              let volume = mounted.first(where: { isOn($0.path, folder.root.path) || isOn($0.path, place) }) else { return nil }
        return Mount(volume: volume, media: disk(volume)?.media ?? [])
    }

    /// While photos are copied no card is looked for or listed; but one may be taken out, and the next one, of the same name, put in its
    /// place: nothing that is known of the first may be read as if it were of that one. Not on the queue, which may still list a card.
    private func check() {
        checks += 1
        let hooks = hooks, number = checks, rows = rows.filter { !$0.isLeaving && $0.mount != nil }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let volumes = hooks.volumes(), disk = hooks.describing()
            let taken = rows.compactMap { row -> (String, Bool)? in
                guard let mount = row.mount, volumes.contains(where: { $0.url == mount.volume }) else { return (row.path, false) }
                return mount.isSame(disk(mount.volume)) ? nil : (row.path, true)
            }
            DispatchQueue.main.async { self?.checked(number, taken: Dictionary(taken) { first, _ in first }) }
            // What else was mounted from a card goes with it too. (This asks the card.)
            let ejects = rows.filter { !$0.ejects.isEmpty }.map { ($0.path, $0.source.ejected(among: volumes, disk: disk)) }
            DispatchQueue.main.async { self?.checked(number, ejects: Dictionary(ejects) { first, _ in first }) }
        }
    }

    /// `taken`: the paths of what is not there any more, and whether something else is at its place.
    private func checked(_ number: Int, taken: [String: Bool] = [:], ejects: [String: [URL]] = [:]) {
        guard isImporting, number == checks else { return }
        for index in rows.indices.reversed() where !rows[index].isLeaving {
            let row = rows[index]
            guard let isOther = taken[row.path] else {
                if !row.isTaken, let all = ejects[row.path], !all.isEmpty { rows[index].ejects = all }
                continue
            }
            if isOther, !row.isAdded { rows.remove(at: index) } else if !row.isTaken {
                let isCopied = offer?.counts[row.path] != nil && copied(from: row) != nil
                rows[index].farewell = isCopied ? farewell(to: row) : ""
                (rows[index].state, rows[index].stays) = (.taken, "")
            }
        }
        redraw()
    }

    /// `mounts`: where the added folders are, by their paths.
    private func found(_ cards: [Row], _ mounts: [String: Mount?]) {
        guard isOpen || isStarting, !isImporting else { return }
        // (At the place of a card that was taken out another one is in; an added folder is looked at again.)
        let before = rows.filter { !$0.isTaken || $0.isAdded }.map { row in
            var row = row
            if row.isTaken { row.state = .looking }
            return row
        }
        var now = cards.map { card in
            // (macOS was asked what is in before it ejected this one: the row says still that it may be taken out.)
            let media = card.mount?.media ?? []
            if let out = before.first(where: { $0.isOut && $0.source == card.source && $0.mount?.media.isDisjoint(with: media) == false }) {
                return out
            }
            // (Where a card was that could be taken out, another one is in.)
            guard var row = before.first(where: { $0.source == card.source && !$0.isAdded && !$0.isOut }) else { return card }
            row.ejects = card.ejects
            if !row.isLeaving { row.mount = card.mount }
            return row
        }
        for (index, row) in before.enumerated() where row.isLeaving && !now.contains(where: { $0.path == row.path }) {
            now.insert(row, at: min(index, now.count))
        }
        rows = now + before.filter { row in row.isAdded && !now.contains { $0.path == row.path } }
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
        guard !flag.isUp, let index = rows.firstIndex(where: { $0.path == path && !$0.isLeaving }) else { return }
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
        for index in rows.indices where !rows[index].isLeaving && volume.map({ Self.isOn($0, rows[index].path) }) != false {
            rows[index].state = .looking
            rows[index].stays = ""
        }
    }

    /// The card or folder at `path` is the volume at `volume`, or lies on it.
    private static func isOn(_ volume: String, _ path: String) -> Bool { path == volume || path.hasPrefix(volume + "/") }

    /// While the window is open or photos are copied: hear of cards that are put in or taken out (`DiskImageUpdate.start` says why on the queue).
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
                        // Also while photos are copied, with the window closed too: this one may have the name of one that was taken out.
                        guard let self, self.isOpen || self.isImporting else { return }
                        if name == NSWorkspace.didMountNotification, self.rows.contains(where: { $0.isOut || $0.isTaken && !$0.isAdded }) {
                            self.rows.removeAll { $0.isOut || $0.isTaken && !$0.isAdded }
                            self.redraw()
                        }
                        if let volume {
                            if !self.isImporting { self.forgetListings(on: volume) }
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
        let url = Self.url(path), hooks = hooks
        queue.async { [weak self] in
            let source = ImportSource(folder: url), mount = source.flatMap { Self.mount(of: $0, hooks.volumes(), hooks, hooks.disk) }
            DispatchQueue.main.async {
                guard let self, !self.isImporting else { return }
                guard let source else { return self.replan() }
                let row = Row(source: source, isAdded: true, isTicked: true, mount: mount)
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

    // MARK: Ejecting a card

    /// How many cards and folders the rows say this import is done with.
    private var shownDone = 0
    /// How long macOS may take to eject a card until the row says that it takes long. Internal for tests.
    var ejectPatience = 10.0

    private static let slow = "It is not ejected yet. Leave it in until it says here that it can be taken out."

    /// The import that goes on, or is about to, reads nothing more from there: it never did, or it has copied all that it is to copy
    /// (`ImportCopier.done`): how many files. nil: it does.
    private func copied(from row: Row) -> Int? {
        if isStarting { return row.isTicked ? nil : 0 }
        guard let copier, let n = copier.plan.request.sources.firstIndex(where: { $0.root == row.source.root }) else { return 0 }
        return copier.done[n]
    }

    /// Why the card cannot be ejected now, with all that is on it: photos are copied from there, or go there. What could not be read of
    /// it is said at the end of the import: until then it is not done with.
    private func whyNotEject(_ row: Row) -> String? {
        let volumes = row.ejects.map(\.path)
        func isOnIt(_ path: String) -> Bool { volumes.contains { Self.isOn($0, path) } }
        if destinations.contains(where: { isOnIt($0.path) }) { return "Photos are copied to \(Ejection.name(row.ejects))" }
        guard isBusy else { return nil }
        let read = rows.filter { other in
            guard isOnIt(other.path) else { return false }
            if other.isTicked, case .listed(let listing) = other.state, !listing.unread.isEmpty { return true }
            return copied(from: other) == nil
        }
        guard !read.isEmpty else { return nil }
        // Nothing is copied from it, but it has the only other copy of what comes from another card.
        if read.map(\.path) == [row.path], let offer, offer.counts[row.path]?.new == 0, let other = offer.elsewhere[row.path],
           !offer.anyway.contains(row.path) { return "The same photos are copied from \(other.name)" }
        return "Photos are copied from \(Ejection.name(row.ejects))"
    }

    /// Eject the card at `path`: macOS ejects all that is on it. Whatever Peekaboo reads there ends first, but for an import, which
    /// has the button off; nobody waits for it. Asked no question though photos may not be copied yet: they stay on the card, and the
    /// row says so. What the window said of the last import stays.
    private func eject(_ path: String) {
        // (The second click of a double click may come to what the first one led to.)
        guard !Self.isSecondClick(NSApp.currentEvent), let eject = hooks.ejector(),
              let row = rows.first(where: { $0.path == path && !$0.isLeaving && !$0.isTaken && !$0.ejects.isEmpty }),
              whyNotEject(row) == nil else { return }
        let card = row.source, volumes = row.ejects, media = row.mount?.media ?? [], hooks = hooks, destinations = destinations
        let read = isBusy ? rows.filter { copied(from: $0) == nil }.map(\.source.root) : []
        func isOnIt(_ row: Row) -> Bool { volumes.contains { Self.isOn($0.path, row.path) } }
        let ejection = Ejection(volumes, rows.filter(isOnIt))
        /// The card, and what is on it: added folders that lead there through a link too.
        let its = Set(rows.filter { row in isOnIt(row) || row.mount.map { volumes.contains($0.volume) } == true }.map(\.path))
        ejecting.withLock { $0.rows.formUnion(ejection.states.keys) }
        for index in rows.indices where isOnIt(rows[index]) {
            rows[index].farewell = farewell(to: rows[index])
            rows[index].stays = ""
            rows[index].state = .ejecting(ejection)
        }
        // (Not on the queue, which may be listing another card for long.)
        DispatchQueue(label: "peekaboo.import.eject", qos: .userInitiated).async { [ejecting, reads, weak self] in
            reads.wait(for: its)
            // Only the card that the button was for is ejected, with what the button said, and never what photos are copied to or from, also
            // through a link.
            let disk = hooks.describing(), isSame = disk(card.root).map { !$0.media.isDisjoint(with: media) } ?? false
            let all = isSame ? card.ejected(among: hooks.volumes(), disk: disk) : [], more = all.filter { !volumes.contains($0) }
            func has(_ folders: [URL]) -> Bool { all.contains { volume in folders.contains { ImportSource.isFolder($0, in: volume) } } }
            let reason = !more.isEmpty ? "\(Ejection.name(more)) on it was mounted meanwhile. Eject it again to eject \(Ejection.name(all))"
                : has(destinations) ? "photos are copied to it" : has(read) ? "photos are copied from it" : nil
            if reason == nil {
                ejection.places = Set(all.compactMap(ImportSource.place))
                ejecting.withLock { $0.volumes.formUnion(ejection.places) }
                reads.wait(for: its)  // (a folder that leads there through a link; what is listed from now on does not)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if all.isEmpty { return self.ended(ejection, of: path, .gone) }
                if let reason { return self.ended(ejection, of: path, .failed(reason)) }
                // An added folder may lead there through a link, and may have been listed before that was known.
                if self.rows.contains(where: { $0.isAdded && !$0.isLeaving }) { self.replan() }
                self.app.letGo(volumes) { use in
                    if let use { return self.ended(ejection, of: path, .failed("Peekaboo is still " + use)) }
                    let ejector = CardEjector(volumes: volumes, media: media, hooks: hooks, eject: eject)
                    DispatchQueue(label: "peekaboo.import.eject", qos: .userInitiated).async {
                        let end = ejector.run()
                        DispatchQueue.main.async { self.ended(ejection, of: path, end) }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + ejectPatience) { [weak self] in
            guard let self, rows.contains(where: { if case .ejecting(ejection) = $0.state { true } else { false } }) else { return }
            ejection.isSlow = true
            redraw()
        }
        replan()  // of the others
        draw()
    }

    /// `1,204 of 2,310 files not copied · 3 cannot be read`: all that is known of what is only on this card. Somebody may format it
    /// because of what it says here.
    private func farewell(to row: Row) -> String {
        guard case .listed(let listing) = row.state else { return "not looked at" }
        let all = ImportReport.files(listing.files), unread = Self.unread(listing)
        guard let news = news(of: row, listing) else { return (listing.files == 0 ? "No photos" : all + ", not compared") + unread }
        return news.text(new: (news.new == listing.files ? all : "\(news.new.formatted()) of \(all)") + " not copied") + unread
    }

    /// macOS has answered, or it was not asked after all.
    private func ended(_ ejection: Ejection, of path: String, _ end: CardEjector.End) {
        let name = Ejection.name(ejection.volumes), its = rows.filter { if case .ejecting(ejection) = $0.state { !$0.isAdded } else { false } }
        var said: String?
        ejecting.withLock {
            $0.rows.subtract(ejection.states.keys)
            $0.volumes.subtract(ejection.places)
        }
        for index in rows.indices.reversed() {
            guard case .ejecting(ejection) = rows[index].state else { continue }
            switch end {
            case .failed(let reason):
                rows[index].state = ejection.states[rows[index].path] ?? .looking
                guard rows[index].path == path else { continue }
                rows[index].stays = "\(name) could not be ejected: \(reason)."
                said = rows[index].stays
            case .gone: rows.remove(at: index)
            case .out, .partly, .unmounted:
                said = "\(name) \(Self.free) · "
                    + its.map { (its.count > 1 ? $0.source.name + ": " : "") + $0.farewell }.joined(separator: ", ")
                if case .partly(let reason, let other) = end {
                    rows[index].stays = "Leave it in: \(other.lastPathComponent) on it could not be ejected: \(reason)."
                    said = rows[index].stays
                }
                if case .unmounted(let reason) = end {
                    rows[index].stays = "\(name) is not mounted any more, but macOS reported: \(reason)."
                    said = rows[index].stays
                }
                if isOpen, !rows[index].isAdded { rows[index].state = .out } else { rows.remove(at: index) }
            }
        }
        app.ejected(ejection.volumes, end)
        if window?.isVisible != true, let said { app.toast(said) }
        look()
        redraw()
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
        let all = zip(rows, named).filter { !$0.0.isLeaving && !$0.0.isTaken }
        let ticked = all.filter { $0.0.isTicked && place != nil }.map(\.1)
        let others = all.filter { !$0.0.isTicked || place == nil }.map(\.1)
        planning = flag
        isComparing = place != nil
        isSlow = false
        queue.async { [compared, ejecting, reads, weak self] in
            /// `folder` leads to a card that is being ejected: the name of that. (What does so by its path is known by the rows: a card that
            /// was put in there meanwhile is another one.)
            func isLeaving(_ folder: URL) -> String? {
                let volumes = ejecting.withLock { $0.volumes }
                guard !volumes.isEmpty, let place = ImportSource.place(of: folder) else { return nil }
                return volumes.first { Self.isOn($0, place) }.map { ($0 as NSString).lastPathComponent }
            }
            func list(_ source: ImportSource) -> (ImportSource, [ImageFile])? {
                let path = source.root.path
                func isStopped() -> Bool { flag.isUp || ejecting.withLock { $0.rows.contains(path) } }
                guard !isStopped() else { return nil }
                if let volume = isLeaving(source.root) {
                    let state = Row.State.failed("It is on \(volume), which is being ejected")
                    DispatchQueue.main.async { self?.listed(path, state, flag) }
                    return nil
                }
                let source = source.refreshed(), state: Row.State
                var files: [ImageFile]?
                do {
                    guard let listing = try source.list(isStopped: isStopped) else { return nil }
                    files = listing.files
                    state = .listed(Listed(listing))
                } catch {
                    state = .failed(Self.reason(error, source))
                }
                DispatchQueue.main.async { self?.listed(source.root.path, state, flag) }
                return files.map { (source, $0) }
            }
            let found = ticked.compactMap { source in reads.of([source.root.path]) { list(source) } }
            /// True when a card is to be read to be sure.
            func plan(isSure: Bool) -> Bool {
                guard let place, !flag.isUp else { return false }
                let sources = found.map(\.0), comeAnyway = sources.indices.filter { anyway.contains(sources[$0].root.path) }
                let request = ImportPlan.Request(sources: sources, destinations: destinations, folder: place, anyway: Set(comeAnyway))
                let made = Result {
                    for (n, folder) in destinations.enumerated() {
                        guard let volume = isLeaving(folder) else { continue }
                        let name = folder.lastPathComponent
                        throw ImportPlan.Refused(description: (name == volume ? volume : "\(name) is on \(volume), which") + " is being ejected."
                            + " Choose another folder" + (n > 0 ? ", or untick it." : "."))
                    }
                    return try reads.of(sources.map(\.root.path)) {
                        try ImportPlan.make(request, files: found.map(\.1), compared: &compared.pairs, record: hooks.record, reads: isSure,
                                            mounts: hooks.mounts, disk: hooks.destination, isStopped: { flag.isUp })
                    }
                }
                let offer = made.map { $0.map { Offer($0, folder: folder) } }, plan = try? made.get()
                // (Only an import needs the files. Waits for it, as the end of the import does.)
                DispatchQueue.main.sync { self?.planned(offer, starts ? plan : nil, flag) }
                return plan?.isUnread == true
            }
            let isUnread = plan(isSure: starts)
            for source in others { reads.of([source.root.path]) { _ = list(source) } }
            if isUnread { _ = plan(isSure: true) }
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
            if made?.anyway.isEmpty == false, !begins, isOpen {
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
            case .looking, .ejecting, .out, .taken: return []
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
            case .looking, .ejecting, .out, .taken: false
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
            // (Nor may that be read of a card that is not counted any more, as it is ejected.)
            return !unlisted.isEmpty ? "Everything that could be read is there already."
                : rows.contains(where: \.isLeaving) ? "Everything that is ticked is there already." : "Everything is there already."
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
        switch row.state {
        case .looking: return "Looking…"
        case .failed: return ""
        case .ejecting: return "Ejecting…"
        case .out: return row.farewell
        case .taken: return "taken out" + (row.farewell.isEmpty ? "" : " · " + row.farewell)
        case .listed(let listing):
            let all = listing.files == 0 ? "No photos" : "\(ImportReport.files(listing.files)), \(Self.size(listing.bytes))"
            guard let news = news(of: row, listing) else { return all + Self.unread(listing) }
            return all + " · " + news.text(new: news.new == listing.files ? "all new" : "\(news.new.formatted()) new") + Self.unread(listing)
        }
    }

    /// What is known of the files of a listed card or folder.
    private struct News {
        /// How many are not there, and of these, how many come from another card that has them too (the second slot of a camera): nobody
        /// may read of this one that nothing is new, and format it, while its copies are nowhere yet.
        let new: Int, shared: Int
        /// The import that goes on is done with them: how many it has copied from here, and those of the other card with them.
        let copied: Int?
        /// To had them before.
        let before: Int
        /// The other card: `on`, `EOS_DIGITAL`.
        let other: (at: String, name: String)?

        /// `1,204 new, 2 of them also on EOS_DIGITAL · 84 imported before, not found`; `new` says the first of it.
        func text(new said: String) -> String {
            var parts: [String] = []
            if let copied, copied + shared > 0 {
                parts = [(copied + shared).formatted() + " copied and checked" + (other.map {
                    (copied > 0 ? ", \(shared.formatted()) of them" : "") + " from " + $0.name
                } ?? "")]
            } else if new > 0 {
                parts = [said + (other.map { (shared < new ? ", \(shared.formatted()) of them also " : ", also ") + $0.at + " " + $0.name } ?? "")]
            } else if before == 0 { parts = ["nothing new"] }
            if before > 0 { parts.append("\(before.formatted()) imported before, not found") }
            return parts.joined(separator: " · ")
        }
    }

    /// nil when that is not known, and when it has no file.
    private func news(of row: Row, _ listing: Listed) -> News? {
        guard listing.files > 0, row.isTicked, let offer, isForPlaces(offer), let count = offer.counts[row.path],
              !Self.isOld(count, listing) else { return nil }
        let copied = isImporting ? copied(from: row) : nil
        // (Import Anyway has copied those too.)
        return News(new: count.new + count.shared, shared: count.shared, copied: copied,
                    before: copied != nil && offer.anyway.contains(row.path) ? 0 : count.before, other: offer.elsewhere[row.path])
    }

    /// Files and folders.
    private static func unread(_ listing: Listed) -> String {
        listing.unread.isEmpty ? "" : " · \(listing.unread.count.formatted()) cannot be read"
    }

    /// The paths that have a checkbox and whether each has a button beside it, or what is said instead of them.
    private var shown: [String] = []

    /// A checkbox for each card and folder, built again only when others are there. True when the window may need another height.
    private func showRows() -> Bool {
        shownDone = copier?.done.count ?? 0
        let paths = rows.map(\.path), hint = hasLooked ? "No card found. Put one in, or add a folder." : "Looking…"
        let all = paths.isEmpty ? [hint] : rows.map { $0.path + ($0.ejects.isEmpty ? "" : "/⏏") }
        var isNew = false
        if shown != all {
            (isNew, hasNewViews) = (true, true)
            shown = all
            for view in sourceList.arrangedSubviews { view.removeFromSuperview() }
            boxes = []
            notes = []
            ejectButtons = []
            for (path, row) in zip(paths, rows) {
                let target = ControlAction { [weak self] box in self?.tick(path, (box as? NSButton)?.state == .on) }
                let box = NSButton(checkboxWithTitle: "", target: target, action: #selector(ControlAction.fire(_:)))
                objc_setAssociatedObject(box, &Self.targetKey, target, .OBJC_ASSOCIATION_RETAIN)
                box.lineBreakMode = .byTruncatingMiddle
                box.widthAnchor.constraint(lessThanOrEqualToConstant: Self.rowWidth - (row.ejects.isEmpty ? 0 : 30)).isActive = true
                box.toolTip = path
                let button = row.ejects.isEmpty ? nil : makeEject(path)
                let note = SettingsForm.noteLabel("")
                note.isHidden = true
                boxes.append(box)
                notes.append(note)
                ejectButtons.append(button)
                sourceList.addArrangedSubview(button.map { Self.line(box, $0) } ?? box)
                sourceList.addArrangedSubview(note)
            }
            if paths.isEmpty { sourceList.addArrangedSubview(NSTextField(labelWithString: hint)) }
        }
        for (n, (row, source)) in zip(rows, named).enumerated() {
            _ = Self.set(boxes[n], \.state, row.isTicked ? .on : .off)
            _ = Self.set(boxes[n], \.isEnabled, !isImporting && !row.isLeaving)
            if let button = ejectButtons[n] { show(button, row, source.name) }
            let text = text(of: row), title = source.name + "   " + text
            var reason = row.stays
            if case .failed(let why) = row.state { reason = [why, reason].filter { !$0.isEmpty }.joined(separator: "\n") }
            if case .ejecting(let ejection) = row.state, ejection.isSlow { reason = Self.slow }
            guard boxes[n].title != title || notes[n].stringValue != reason else { continue }
            isNew = true
            boxes[n].attributedTitle = Self.styled(title, source.name)
            boxes[n].setAccessibilityLabel([source.name, text, reason].filter { !$0.isEmpty }.joined(separator: ", "))
            notes[n].stringValue = reason
            notes[n].isHidden = reason.isEmpty
        }
        return isNew
    }

    /// `title`, which begins with `name`.
    private static func styled(_ title: String, _ name: String) -> NSAttributedString {
        let styled = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
        styled.addAttribute(.foregroundColor, value: NSColor.controlTextColor, range: NSRange(location: 0, length: name.utf16.count))
        return styled
    }

    private static var targetKey = 0
    private static let rowWidth: CGFloat = 508

    /// The row of a card: its checkbox, and the button at the end. (No stack view: one in each row makes the window's `fitContent` cost
    /// half as much again.) The label before the rows is on the line of the first one's text.
    private final class Line: NSView {
        override var firstBaselineOffsetFromTop: CGFloat { subviews[0].firstBaselineOffsetFromTop }
    }

    private static func line(_ box: NSButton, _ button: NSButton) -> NSView {
        let line = Line(), isLow = line.heightAnchor.constraint(equalToConstant: 0)
        isLow.priority = .defaultLow
        put(box, in: line, box.leadingAnchor.constraint(equalTo: line.leadingAnchor))
        put(button, in: line, button.trailingAnchor.constraint(equalTo: line.trailingAnchor))
        NSLayoutConstraint.activate([isLow, line.widthAnchor.constraint(equalToConstant: rowWidth)])
        return line
    }

    /// `view` at the place that `x` says, in the middle of `line`, which is as high as its highest view.
    private static func put(_ view: NSView, in line: NSView, _ x: NSLayoutConstraint) {
        view.translatesAutoresizingMaskIntoConstraints = false
        line.addSubview(view)
        NSLayoutConstraint.activate([x, view.centerYAnchor.constraint(equalTo: line.centerYAnchor),
                                     line.heightAnchor.constraint(greaterThanOrEqualTo: view.heightAnchor)])
    }

    private func makeEject(_ path: String) -> NSButton {
        let target = ControlAction { [weak self] _ in self?.eject(path) }
        let button = NSButton(image: Self.ejectSymbol, target: target, action: #selector(ControlAction.fire(_:)))
        objc_setAssociatedObject(button, &Self.targetKey, target, .OBJC_ASSOCIATION_RETAIN)
        button.isBordered = false
        return button
    }

    private static let ejectSymbol = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "Eject") ?? NSImage()

    private static let free = "can be taken out now"

    /// The button says which card it ejects, or why it does not. Of a card that was ejected nothing can be ticked or pressed: the row
    /// says what is known of its photos, as clearly as before, and where the button was that the card may be taken out.
    private func show(_ button: NSButton, _ row: Row, _ name: String) {
        if let line = button.superview, row.isOut || line.subviews.count > 2 {
            if line.subviews.count == 2 {
                let label = NSTextField(wrappingLabelWithString: ""), free = NSTextField(labelWithString: Self.free)
                label.preferredMaxLayoutWidth = Self.rowWidth - 167
                Self.put(label, in: line, label.leadingAnchor.constraint(equalTo: line.leadingAnchor, constant: 22))  // the checkbox's
                Self.put(free, in: line, free.trailingAnchor.constraint(equalTo: line.trailingAnchor))
            }
            let views = line.subviews, said = row.isOut ? Self.styled(name + "   " + row.farewell, name) : NSAttributedString()
            _ = Self.set(views[2] as! NSTextField, \.attributedStringValue, said)
            for (view, isShown) in zip([views[0], views[2], views[3]], [!row.isOut, row.isOut, row.isFree]) {
                _ = Self.set(view, \.isHidden, !isShown)
            }
        }
        let reason = whyNotEject(row), title = "Eject " + Ejection.name(row.ejects)
        _ = Self.set(button, \.isHidden, row.isOut || row.isTaken)
        _ = Self.set(button, \.isEnabled, reason == nil && !row.isLeaving)
        if Self.set(button, \.toolTip, reason ?? title) { button.setAccessibilityLabel(title) }
    }

    /// The second place's checkbox and, while it is ticked, where it is. True when the window may need another height.
    private func showBackup() -> Bool {
        guard hasLooked else { return false }
        if backupBox == nil {
            let ticked = ControlAction { [weak self] box in self?.tickBackup((box as? NSButton)?.state == .on) }
            form.retain(ticked)
            backupBox = NSButton(checkboxWithTitle: "Copy everything to a second place too", target: ticked,
                                 action: #selector(ControlAction.fire(_:)))
            backupStack.addArrangedSubview(backupBox)
            let box = form.checkbox("Open this window when a card is put in", "import", "open_on_card", default: false)
            box.state = store.config.importOpenOnCard ? .on : .off
            openStack.setViews([box, SettingsForm.noteLabel("while Peekaboo is running")], in: .leading)
            (openBox, hasNewViews) = (box, true)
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
        check()  // since the cards were looked for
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
        if copier.done.count != shownDone { draw() }  // all of a card is copied: it may be ejected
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
