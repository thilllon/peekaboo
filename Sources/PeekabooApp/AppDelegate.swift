import AppKit
import PeekabooCore
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Windows in front and the app active, or out of sight and never active for tests (`.headless`).
    var presentation = Presentation.interactive
    private var viewer: ViewerWindowController?
    /// The viewer for commands of other apps (#134): none while Peekaboo installs itself or measures itself.
    var commandedViewer: ViewerWindowController? { selfTest == nil ? viewer : nil }
    private let configStore = ConfigStore()
    /// Every path opened (`ejectDiskImages`, `application(_:open:)`).
    private var openedPaths: Set<String> = []
    private var openedSomething = false
    private var selfTest: SelfTest?
    private var lastKeymap: Keymap?
    /// In-app updates (nil outside Peekaboo.app, and in the self-test).
    private var updates: UpdateController?
    /// The updater's current status line, for a window that opens after the last `PeekabooUpdateStatusChanged`.
    var updateStatus: String? { updates?.updater.status }
    /// Built the first time `app.config` (⌘,) runs, never at launch.
    private(set) var settings: SettingsWindowController?
    /// Built the first time `app.import` (⇧⌘I) runs, never at launch (#131).
    private(set) var importer: ImportWindowController?
    /// What the import asks of the system: nothing headless (tests set some).
    lazy var importHooks: ImportWindowController.Hooks = presentation == .interactive ? .live : .init()
    /// `[import] open_on_card`: there only while that is on (internal for tests).
    private(set) var cardWatch: CardWatch?
    /// What it asks of the system, for the app that the user runs; nil: no card opens anything (tests set some).
    lazy var cardHooks: CardWatch.Hooks? = presentation == .interactive && selfTest == nil && getenv("PEEKABOO_ACTIONS") == nil ? .live : nil
    /// Launch was a second ago.
    private var isSettled = false
    /// First launch: macOS asks for Desktop, Documents and Downloads then (built a second after launch; tests set it).
    lazy var folderAccess = FolderAccessRequest()
    /// This launch installs Peekaboo into Applications instead of opening a window: it was started from a disk image or
    /// a translocated path (main.swift decides; tests set one). nil again once Peekaboo stays here after all.
    var installation: Installation?
    /// Ejects the Peekaboo disk images in a copy that one of them installed (tests set one).
    lazy var diskImageEjector = DiskImageEjector()
    /// A newer Peekaboo on a disk image the user opened, installed over this one if the user agrees when the app comes to
    /// the front (set a second after launch in the interactive Peekaboo.app only; tests set one).
    var diskImageUpdate: DiskImageUpdate? {
        didSet { if let diskImageUpdate { connect(diskImageUpdate) } }
    }
    /// Where each folder was left (#100): the app's defaults, for the app the user runs. None headless (tests set one),
    /// in the self-test or in scripted runs, which start each folder at its first photo and remember nothing.
    lazy var resumeStore: ResumeStore? = presentation == .interactive && getenv("PEEKABOO_ACTIONS") == nil
        && !CommandLine.arguments.contains("--selftest") ? .standard : nil
    /// The folders and files opened lately (File › Open Recent, the Dock menu): macOS's list for Peekaboo.app, else one
    /// in memory (tests set one).
    lazy var recentItems = RecentItems.forApp(presentation: presentation)
    /// Opened, not noted in `recentItems` yet: that waits for the viewer's next pause.
    private var unnotedRecents: [URL] = []
    /// File › Open Recent (internal for tests).
    lazy var openRecentMenu = OpenRecentMenu(urls: { [weak self] in self?.recentItems.urls() ?? [] },
                                             open: { [weak self] url in self?.openRecent(url) },
                                             clear: { [weak self] in self?.recentItems.clear() })
    /// The Window menu titles the viewer's window with the photo on screen before it shows (internal for tests).
    lazy var windowMenuTitles = WindowMenuTitles { [weak self] in self?.viewer?.updateTitleNow() }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let installation {
            // No window: the files go to the installed copy.
            return installation.collect(Self.paths(in: arguments))
        }
        launchViewer(arguments)
    }

    /// Every launch but an installation's: the viewer window, the config and the menu.
    private func launchViewer(_ arguments: [String]) {
        // The View menu carries its own full-screen items (instant and native); stop AppKit
        // from inserting a second "Enter Full Screen".
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        configStore.load()
        // Build the window now so its creation overlaps the wait for the open-documents event.
        let viewer = makeViewer()
        self.viewer = viewer
        // Until launch finishes, `open` presents the first frame in its own turn (AppKit's launch keeps the main
        // queue waiting ~70 ms) — and the app must be active for that frame to be in front.
        viewer.presentsSynchronously = true
        viewer.onOpenURLs = { [weak self] urls in self?.open(urls) }
        viewer.onOpenPanel = { [weak self] ended in self?.showOpenPanel(ended: ended) }
        viewer.isOpenPanelUp = { [weak self] in self?.openPanel != nil }
        viewer.onOpenSettings = { [weak self] in self?.showSettings() }
        viewer.onImport = { [weak self] in self?.showImport() }
        configStore.onChange = { [weak self] config in
            self?.viewer?.apply(config)
            self?.rebuildMenu(config.keymap)
            self?.updates?.updater.apply(config.updates)
            self?.followCards()
        }
        configStore.onError = { [weak self] message in self?.viewer?.toast(message) }
        configStore.startWatching()

        if let flag = arguments.firstIndex(of: "--selftest") {
            let path = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : FileManager.default.currentDirectoryPath
            let test = SelfTest(folder: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true), viewer: viewer,
                                grid: arguments.contains("--grid") ? GridSelfTest(viewer: viewer) : nil)
            selfTest = test
            openedSomething = true
            activate()
            test.start()
            rebuildMenu(configStore.config.keymap)
            return
        }
        // `Peekaboo <path>` from a terminal: start immediately.
        let paths = Self.paths(in: arguments)
        if !paths.isEmpty { open(paths) }
        // After the first frame: the menu is not needed to draw it.
        rebuildMenu(configStore.config.keymap)
    }

    private func makeViewer() -> ViewerWindowController {
        ViewerWindowController(configStore: configStore, presentation: presentation, resumeStore: resumeStore)
    }

    /// `Peekaboo <path>…` from a terminal: the arguments that name existing files.
    private static func paths(in arguments: [String]) -> [URL] {
        arguments.filter { !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let installation { return install(installation) }
        finishLaunchingViewer()
    }

    /// Ask, then install into Applications and hand over to the installed copy, which quits this one (or just quit). If
    /// Peekaboo stays here instead (the install or the start failed), launch as usual now, with the files collected
    /// meanwhile.
    private func install(_ installation: Installation) {
        installation.run { [weak self] reason in
            guard let self else { return }
            self.installation = nil
            self.launchViewer([])
            self.finishLaunchingViewer()
            self.open(installation.urls)
            self.viewer?.toast(reason, seconds: 6)
        }
    }

    private func finishLaunchingViewer() {
        viewer?.presentsSynchronously = false
        activate()
        // `load()` ran before `onError` was set: show a broken config, or the keys it skipped, now.
        if let problem = configStore.lastError ?? configStore.lastWarning { viewer?.toast(problem) }
        scheduleScriptedActions()
        // Launched from the Dock or Spotlight without a document: show the drop hint, in the window ordered in.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.openedSomething else { return }
            self.viewer?.showEmpty(nil, ordersIn: true)
        }
        // In-app updates start a second after launch, behind the first frame and its sharp tier; the first check
        // waits 10 s more. The first launch's folder-access prompts start then too, a copy just installed from a disk
        // image ejects the disk images then, config.toml is brought up to date, and the viewer hears of VoiceOver.
        if selfTest == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.startUpdates()
                self?.watchDiskImages()
                self?.requestFolderAccess()
                self?.ejectDiskImages()
                self?.upgradeConfigFile()
                self?.followVoiceOver()
                self?.isSettled = true
                self?.followCards()
            }
        }
    }

    /// From a second after launch, and whenever config.toml changes: hear of the cards that are put in, or not any more.
    private func followCards() {
        guard isSettled, configStore.config.importOpenOnCard != (cardWatch != nil) else { return }
        guard cardWatch == nil else { return cardWatch = nil }
        guard let cardHooks else { return }
        let started = Trace.now(), watch = CardWatch(mac: importHooks, hooks: cardHooks, leaving: importer?.leaving ?? []) { [weak self] in
            self?.cameIn($0) ?? true
        }
        cardWatch = watch
        watch.start()
        Trace.log(String(format: "cards: followed in %.3f ms on the main thread", Trace.ms(since: started)))
    }

    /// The app is in front, or hidden (tests say).
    var isActive: () -> Bool = { NSApp.isActive }
    var isHidden: () -> Bool = { NSApp.isHidden }
    /// Something of the viewer can be seen, on this Space, so that a toast there tells somebody something.
    var isViewerSeen: (NSWindow) -> Bool = { $0.isVisible && $0.isOnActiveSpace && $0.occlusionState.contains(.visible) }

    /// Cards of these names were put in: open the import window, or say so in the viewer where that would be in the way. An open
    /// window shows them itself, also in the Dock. False: not now.
    private func cameIn(_ names: [String]) -> Bool {
        guard cardWatch != nil, !quitWaits, !isHidden(), importer?.isOpen != true else { return true }
        let isSeen = viewer?.window.map(isViewerSeen) ?? false
        guard let opens = viewer?.letsImportOpen(isActive: isActive(), isSeen: isSeen) else { return false }
        // (An import of a closed window goes on: that one is not brought back, unless nothing else can say it.)
        if opens, importer?.isBusy != true || !isSeen { showImport(byItself: true) } else {
            let key = KeyLabels.menuChord(for: .importPhotos, in: configStore.config.keymap).map(KeyLabels.label) ?? "File › Import…"
            let cards = names.map { "“\($0)”" }.formatted(.list(type: .and).locale(.init(identifier: "en")))
            viewer?.toast("\(cards) \(names.count == 1 ? "is" : "are") in: \(key) opens the import window", seconds: 6)
        }
        return true
    }

    /// A second after launch, on the config store's queue: an untouched starter file of an earlier version becomes the
    /// file of every setting and the whole keymap, and such a file of an older generation gets what later versions
    /// added (`ConfigStore.upgradeFile`). Never headless: a test never writes a config file it did not make.
    private func upgradeConfigFile() {
        guard presentation == .interactive else { return }
        configStore.upgradeFile()
    }

    /// From a second after launch: the viewer speaks while VoiceOver runs (#128). Never headless: a test says nothing.
    private func followVoiceOver() {
        guard presentation == .interactive else { return }
        let started = Trace.now()
        viewer?.followVoiceOver()
        Trace.log(String(format: "VoiceOver: followed in %.3f ms", Trace.ms(since: started)))
    }

    /// From a second after launch: a newer Peekaboo on a disk image the user opens is staged on a utility queue; the next
    /// time the app comes to the front it asks whether to install it now or when the app quits (`DiskImageUpdate`). The
    /// main thread only creates it; its workspace observers are registered on its queue.
    private func watchDiskImages() {
        let started = Trace.now()
        guard let update = DiskImageUpdate.forApp(presentation: presentation, selfTest: selfTest != nil,
                                                 installing: installation != nil, updates: updates?.updater) else { return }
        diskImageUpdate = update
        update.start()
        Trace.log(String(format: "disk image: set up in %.3f ms on the main thread", Trace.ms(since: started)))
    }

    /// A file operation or an import (#131) runs, or is about to.
    var isRunningFileOperation: Bool { viewer?.isRunningFileOperation == true || importer?.isBusy == true }

    /// What the disk-image update asks of the app: the file shown, a file operation in flight, a toast.
    private func connect(_ update: DiskImageUpdate) {
        update.shownFile = { [weak self] in (self?.viewer?.pipeline.currentFile?.url).map(FileActions.current) }
        update.isRunningFileOperation = { [weak self] in self?.isRunningFileOperation ?? false }
        update.toast = { [weak self] text in self?.viewer?.toast(text, seconds: 6) }
        viewer?.onFileOperationsEnded = { [weak self] in self?.diskImageUpdate?.fileOperationsEnded() }
    }

    /// Started by the copy that installed this one (`--eject-disk-images=<pid>`): eject the Peekaboo disk images on a
    /// utility queue (never one that holds a file opened here) and say so. Never headless: tests eject nothing.
    private func ejectDiskImages() {
        let arguments = CommandLine.arguments
        guard presentation == .interactive, let pid = AppInstall.installingProcess(in: arguments) else { return }
        let installed = DiskImageEjector.installedText(version: BuildInfo.version, app: Bundle.main.bundleURL,
                                                       keptNewer: arguments.contains(AppInstall.keptNewerFlag))
        diskImageEjector.run(after: pid, keeping: { [weak self] in
            self?.openedPaths.map { URL(fileURLWithPath: $0) } ?? []
        }) { [weak self] failures in
            self?.viewer?.toast(DiskImageEjector.toast(installed, failures: failures), seconds: failures.isEmpty ? 2 : 6)
        }
    }

    /// First launch only: macOS asks for Desktop, Documents and Downloads now, not in the middle of browsing.
    private func requestFolderAccess() {
        let started = Trace.now()
        guard folderAccess.start(presentation: presentation, selfTest: selfTest != nil, finished: { [weak self] in
            self?.folderAccessFinished()
        }) else { return }
        let ms = Trace.ms(since: started)
        Trace.log(String(format: "folder access: first launch, listing %@ on a utility queue (main thread %.3f ms)",
                         FolderAccessRequest.folders.map(\.lastPathComponent).joined(separator: ", "), ms))
    }

    /// The first launch's folder prompts are answered (main thread). The last one leaves UserNotificationCenter in front
    /// with no window, where a key pressed now (⌘O) would reach no app: take the front back, and with nothing opened
    /// yet show the open panel (`FolderAccessRequest.afterListing`, #92). Interactive only, like the request itself.
    func folderAccessFinished(frontmost: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
        guard presentation == .interactive else { return }
        let next = FolderAccessRequest.afterListing(frontmost: frontmost, ownIdentifier: Bundle.main.bundleIdentifier,
                                                    openedSomething: openedSomething)
        Trace.log("folder access: done; in front: \(frontmost ?? "none"); activate \(next.activate), open panel \(next.openPanel)")
        if next.activate { activate() }
        if next.openPanel { showOpenPanel() }
    }

    private func startUpdates() {
        let started = Trace.now()
        updates = Updater(settings: configStore.config.updates).map { updater in
            connect(UpdateController(updater: updater) { [weak self] in self?.viewer })
        }
        updates?.updater.start()
        if updates != nil {
            Trace.log(String(format: "update: set up in %.3f ms, first check in %.0f s", Trace.ms(since: started),
                             UpdatePolicy().firstCheckDelay))
        }
    }

    /// A restart into an update asks about a running import first, as a quit does (#131; internal for tests).
    func connect(_ updates: UpdateController) -> UpdateController {
        updates.mayRestart = { [weak self] in self?.importer?.mayQuit() ?? true }
        return updates
    }

    /// Tells AppKit that the quit it waits for goes on (tests take it).
    var replyToTerminate: () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
    /// Lets the end of a file operation reach the delegate; only dereferenced on the main thread.
    private struct WeakDelegate: @unchecked Sendable { weak var value: AppDelegate? }
    /// The quit waits for a file operation (`applicationShouldTerminate`).
    private var quitWaits = false

    /// A quit while photos are renamed, trashed or moved with their companions (#125, #107): the work stops as with Esc, but
    /// never between a photo and its RAW or sidecar, so the quit waits for the photo it is at. The wait does not need
    /// the main queue: a quit may come from a block of it, which then never goes on to the next one. An import (#131) is
    /// stopped only if the user agrees, and the quit waits until its files under way are gone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitWaits else { return .terminateCancel }  // a second ⌘Q: the first one goes on
        guard importer?.mayQuit() ?? true else { return .terminateCancel }
        let delegate = WeakDelegate(value: self)
        let goOn: @Sendable () -> Void = {
            RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                guard let delegate = delegate.value, delegate.quitWaits else { return }
                delegate.quitWaits = false
                delegate.replyToTerminate()
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        guard viewer?.stopFileOperationsForQuit(goOn) == true else { return .terminateNow }
        quitWaits = true
        Trace.log("quit: waits for the file operation")
        return .terminateLater
    }

    /// The photo on screen is remembered for its folder and written, the opens of the last moments are noted as recent
    /// items, and a ready update installs behind the quitting app (`[updates] auto_install`), or the copy staged from a
    /// disk image (`DiskImageUpdate` decides between the two; nothing more after its hand-over). A command of another app
    /// that still waits is answered.
    func applicationWillTerminate(_ notification: Notification) {
        ViewerCommand.quit()
        viewer?.rememberPosition()
        resumeStore?.flush()
        noteRecentItems()
        // A rating set just before the quit reaches its RAW's XMP sidecar (#108).
        FileActions.finishSidecarWrites()
        if let diskImageUpdate { diskImageUpdate.willTerminate() } else { updates?.updater.installOnQuit() }
    }

    /// In front: a newer Peekaboo staged from a disk image is asked about (a quarter second later). Double-clicking it in
    /// Finder brings this copy forward instead of starting it (Gatekeeper's first launch of a quarantined copy). One check
    /// when none is staged, or the one staged was left for later.
    func applicationDidBecomeActive(_ notification: Notification) {
        diskImageUpdate?.activated()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let installation { return installation.collect(urls) }
        guard selfTest == nil else { return }
        // Until the launch has ended, AppKit may deliver the files of its arguments as an event too: they are open. After
        // that the same open again, however soon, brings back what a key or a script has changed since (#134).
        if openedSomething, viewer?.presentsSynchronously == true,
           urls.allSatisfy({ openedPaths.contains($0.standardizedFileURL.path) }) { return }
        // AppleScript's `open POSIX file "/…/Wedding"` comes without the slash that says it is a folder, and one named as a
        // photo is (`Smith.RAW`) is a folder too: one look at the file tells. Of several, the listing tells those apart:
        // nothing here for each photo.
        open(urls.count == 1 ? urls.map(Self.asFolder) : urls.map { FolderScanner.isSupported($0) ? $0 : Self.asFolder($0) })
    }

    /// Stay resident after the last window closes so the next open is instant.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Dock click: bring back the window with the last image (or what it says without one: the drop hint, an empty
    /// folder), unless the app is quitting for a copy staged from a disk image. With one staged, the click starts that
    /// hand-over too.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if diskImageUpdate?.activated() == true { return false }
        if !hasVisibleWindows { viewer?.reopen() }
        return true
    }

    /// `imported`: folders that an import copies photos to (`ViewerWindowController.open(imported:)`).
    private func open(_ urls: [URL], imported: Bool = false) {
        guard !urls.isEmpty else { return }
        openedPaths.formUnion(urls.map(\.standardizedFileURL.path))
        openedSomething = true
        if viewer == nil { viewer = makeViewer() }
        if viewer?.presentsSynchronously == true { activate() }
        if imported { viewer?.open(imported: urls) } else { viewer?.open(urls) }
        noteRecent(urls)
    }

    // MARK: Recent items

    /// `urls` were opened: their recent items are noted at the viewer's next pause, after the first frame.
    private func noteRecent(_ urls: [URL]) {
        let items = RecentItems.items(of: urls)
        guard !items.isEmpty else { return }
        let waiting = !unnotedRecents.isEmpty
        unnotedRecents += items
        guard !waiting, let viewer else { return }
        viewer.afterPause { [weak self] in self?.noteRecentItems() }
    }

    private func noteRecentItems() {
        guard !unnotedRecents.isEmpty else { return }
        let started = Trace.now()
        // The list keeps its last `limit` items: noting more (a set of 200 folders) would be main-thread work it drops.
        let urls = Array(unnotedRecents.suffix(max(recentItems.limit(), 0)))
        unnotedRecents = []
        recentItems.note(urls)
        Trace.log(String(format: "recent items: %d noted in %.3f ms", urls.count, Trace.ms(since: started)))
    }

    /// File › Open Recent: open the item as an open from Finder would (a folder as a folder, also when its URL comes
    /// without the trailing slash that says so).
    private func openRecent(_ url: URL) { open([Self.asFolder(url)]) }

    /// `url` with the slash that says it is a folder, when it is one, or when nothing is there and its name is no photo's:
    /// a folder that is gone or misspelt says so, where a file would browse the folder it is in. This alone decides that:
    /// whatever lists the URL goes by its slash where nothing is.
    private static func asFolder(_ url: URL) -> URL {
        guard !url.hasDirectoryPath else { return url }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let isFolder = exists ? isDirectory.boolValue : !FolderScanner.isSupported(url)
        return isFolder ? URL(fileURLWithPath: url.path, isDirectory: true) : url
    }

    /// Bring the app to the front (never headless).
    private func activate() {
        if presentation == .interactive { NSApp.activate() }
    }

    /// Development aid for scripted screenshots: `PEEKABOO_ACTIONS="view.hud,view.help"` performs
    /// those action ids one after another (400 ms apart), starting 1 s after launch.
    private func scheduleScriptedActions() {
        guard let script = ProcessInfo.processInfo.environment["PEEKABOO_ACTIONS"], !script.isEmpty else { return }
        let actions = script.split(separator: ",").compactMap { Action(id: String($0)) }
        for (i, action) in actions.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 + 0.4 * Double(i)) { [weak self] in
                self?.viewer?.run([action])
            }
        }
    }

    // MARK: Settings

    /// `app.config`: the Settings window, built on first use (internal for tests).
    func showSettings(_ pane: SettingsWindowController.Pane? = nil) {
        let started = Trace.now()
        let built = settings == nil
        let controller = settings ?? SettingsWindowController(store: configStore, updateStatus: { [weak self] in
            self?.updateStatus
        }, presentation: presentation) { [weak self] in
            self?.viewer?.perform(.configFile)
        }
        settings = controller
        controller.show(pane)
        controller.window?.displayIfNeeded()
        Trace.log(String(format: "settings window %@ in %.2f ms", built ? "built" : "shown", Trace.ms(since: started)))
    }

    /// `app.import`: the import window (#131), built on first use (internal for tests). `byItself`: a card was put in.
    func showImport(byItself: Bool = false) {
        let started = Trace.now()
        let built = importer == nil
        let controller = importer ?? ImportWindowController(store: configStore, app: importsApp, hooks: importHooks,
                                                            presentation: presentation)
        importer = controller
        controller.show(byItself: byItself)
        controller.window?.displayIfNeeded()
        Trace.log(String(format: "import window %@ in %.2f ms", built ? "built" : "shown", Trace.ms(since: started)))
    }

    private var importsApp: ImportWindowController.App {
        .init(open: { [weak self] in self?.open($0, imported: true) }, toast: { [weak self] in self?.viewer?.toast($0, seconds: 6) },
              openConfigFile: { [weak self] in self?.viewer?.perform(.configFile) },
              isQuiet: { [weak self] in self?.viewer?.isQuiet ?? true }, work: { [weak self] in self?.viewer?.fileWork },
              ended: { [weak self] in self?.diskImageUpdate?.fileOperationsEnded() },
              letGo: { [weak self] in self?.letGo(of: $0, $1) }, ejected: { [weak self] volumes, end in
                  self?.viewer?.ejected(volumes, end)
                  self?.cardWatch?.ejected(volumes)
              })
    }

    /// The viewer, then the watch, which may still list a card that came a moment ago.
    private func letGo(of volumes: [URL], _ done: @escaping (_ use: String?) -> Void) {
        guard let viewer else { return done(nil) }
        viewer.letGo(of: volumes) { [weak self] use in
            guard use == nil, let watch = self?.cardWatch else { return done(use) }
            watch.letGo(of: volumes) { done(nil) }
        }
    }

    // MARK: Open panel

    /// The open panel while it is up. ⌘O brings it forward then: there is never a second one.
    private var openPanel: NSWindow?

    /// Shows an open panel and gives what was chosen in it, nothing when it was closed. Tests put a window of their own in
    /// its place.
    var beginOpenPanel: (_ chosen: @escaping ([URL]) -> Void) -> NSWindow = { chosen in
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.message = "Choose images or folders"
        panel.begin { chosen($0 == .OK ? panel.urls : []) }
        return panel
    }

    /// `ended`: the panel was closed, true once what the user chose in it is open.
    func showOpenPanel(ended: @escaping (Bool) -> Void = { _ in }) {
        if let openPanel {
            openPanel.makeKeyAndOrderFront(nil)
            return ended(false)
        }
        openPanel = beginOpenPanel { [weak self] urls in
            self?.openPanel = nil
            if !urls.isEmpty { self?.open(urls) }
            ended(!urls.isEmpty)
        }
    }

    // MARK: Menu

    private func rebuildMenu(_ keymap: Keymap) {
        guard keymap != lastKeymap else { return }
        lastKeymap = keymap
        let menu = MainMenu.make(keymap: keymap, target: self, openRecent: openRecentMenu, windowMenu: windowMenuTitles)
        NSApp.mainMenu = menu
        updates?.refresh(menu.items.first?.submenu)
        if Trace.enabled {
            for top in menu.items {
                let items = (top.submenu?.items ?? []).filter { !$0.isSeparatorItem }.map { item -> String in
                    let mods = item.keyEquivalentModifierMask
                    let key = item.keyEquivalent.isEmpty ? "" : " [\(mods.contains(.command) ? "⌘" : "")\(mods.contains(.shift) ? "⇧" : "")\(mods.contains(.option) ? "⌥" : "")\(mods.contains(.control) ? "⌃" : "")\(item.keyEquivalent.unicodeScalars.map { $0.value < 0x20 || $0.value > 0xF000 ? String(format: "U+%04X", $0.value) : String($0) }.joined())]"
                    return item.title + key
                }
                Trace.log("menu \(top.submenu?.title ?? "?"): \(items.joined(separator: ", "))")
            }
        }
    }

    @objc func performMenuAction(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? ActionBox)?.action else { return }
        switch action {
        case .open: showOpenPanel()
        case .quit: NSApp.terminate(nil)
        case .config: showSettings()
        case .importPhotos: showImport()
        case .close where NSApp.keyWindow.map { $0 !== viewer?.window } == true:
            NSApp.keyWindow?.performClose(nil)  // File › Close Window closes the window in front (Settings)
        default: viewer?.run([action])
        }
    }

    /// The standard About panel: "Version 20261125-ab2342 (35)", from `CFBundleShortVersionString` and the build
    /// number `CFBundleVersion`.
    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: [:])
    }

    @objc func checkForUpdates(_ sender: Any?) { updates?.checkForUpdates() }

    @objc func performUpdate(_ sender: Any?) { updates?.performUpdate() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(checkForUpdates(_:)): return updates != nil
        case #selector(performUpdate(_:)): return updates?.canPerformUpdate ?? false
        default: break
        }
        guard let action = (item.representedObject as? ActionBox)?.action else { return true }
        // Plain-key equivalents must never fire while another window (open panel, alert) is key.
        let plain = !item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isDisjoint(with: [.command, .control])
        guard let viewer else { return action == .open || action == .importPhotos || action == .quit }
        if let state = viewer.menuState(for: action) { item.state = state }
        return viewer.canPerform(action, plainKeyEquivalent: plain)
    }
}
