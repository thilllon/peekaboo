import AppKit
import os
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Counts who hears of something.
final class CountingCenter: NotificationCenter, @unchecked Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var observers: Int { count.withLock { $0 } }

    override func addObserver(forName name: NSNotification.Name?, object: Any?, queue: OperationQueue?,
                              using block: @escaping @Sendable (Notification) -> Void) -> NSObjectProtocol {
        count.withLock { $0 += 1 }
        return super.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    override func removeObserver(_ observer: Any) {
        count.withLock { $0 -= 1 }
        super.removeObserver(observer)
    }
}

/// The Mac that an import asks (#131), made up: its cards and disks are folders of the test, and nothing of the real one is
/// looked at.
final class ImportMac: @unchecked Sendable {
    private let lock = NSLock()
    /// What is mounted, and which of it are disks and no cards, by name.
    private var volumes: [URL] = [], disks: [String: ImportDisk] = [:]
    private var asked = 0
    let mounts: URL
    let center = CountingCenter()
    var bounces = 0
    var chosen: String?
    var questions: [InstallAlert<ImportWindowController.QuitChoice>] = []
    var answer = ImportWindowController.QuitChoice.keep
    var willCopy: (ImportCopier) -> Void = { _ in }
    /// DiskArbitration is asked for the volume of that name: on the import's queue.
    var willDescribe: @Sendable (String) -> Void = { _ in }
    /// The disk of a place is asked for, on that queue too.
    var willAsk: @Sendable (URL) -> Void = { _ in }
    /// The second place that was unticked, as the app's defaults have it.
    var unticked: String?
    /// What was imported before: a file of the test, when one gives it.
    var record: ImportRecord?
    /// Volumes that share a card with another one, whose name this has, and what macOS cannot eject.
    var partners: [String: String] = [:], fixed: Set<String> = []
    /// A volume is to be ejected, on a thread of its own: what macOS says to that. nil: nothing can be ejected.
    var willEject: (@Sendable (URL) throws -> Void)? = { _ in }
    /// The drive that a card is in, when it is not the reader that is always there.
    var readers: [String: UInt64] = [:]
    /// A card that is not mounted any more is still in its reader.
    var isStillIn = false
    /// macOS tells of what is mounted and unmounted. (It may be late.)
    var tells = true
    /// The number of the medium that a volume is on: each card that is put in is another one, whatever its name.
    private var media: [String: UInt64] = [:], cards: UInt64 = 0
    private var asks: [String] = []
    /// What was to be ejected, by name.
    var ejects: [String] { lock.withLock { asks } }

    init(_ root: URL) { mounts = root.appendingPathComponent("Volumes", isDirectory: true) }

    /// How often the volumes were asked for, or one of them.
    var looks: Int { lock.withLock { asked } }

    var hooks: ImportWindowController.Hooks {
        .init(volumes: { [self] in
            lock.withLock {
                asked += 1
                return volumes.map { .init(url: $0, isReadOnly: false, isLocal: true, owner: getuid()) }
            }
        }, disk: { [self] url in
            lock.withLock { asked += 1 }
            let name = url.lastPathComponent, isCard = lock.withLock { disks[name] == nil }
            willDescribe(name)
            return DiskDescription(isDiskImage: false, isRemovable: isCard, fileSystem: isCard ? "exfat" : "apfs", volumeName: name,
                                   isEjectable: !fixed.contains(name), media: lock.withLock { media[partners[name] ?? name].map { [$0] } ?? [] })
        }, mounts: mounts.path + "/", destination: { [self] in willAsk($0); return disk(of: $0) }, record: record, notifications: { [center] in center },
              chooseFolder: { [self] _, done in chosen.map(done) }, untickedBackup: { [self] in unticked },
              keepUntickedBackup: { [self] in unticked = $0 }, askQuit: { [self] question in
            questions.append(question)
            return answer
        }, bounce: { [self] in bounces += 1 }, willCopy: { [self] copier in
            copier.wentWithItsDisk = { [mounts] in $0.path.hasPrefix(mounts.path + "/") }
            willCopy(copier)
        }, ejector: { [self] in
            guard let willEject else { return nil }
            return { [self] volume in
                lock.withLock { asks.append(volume.lastPathComponent) }
                try willEject(volume)
                // All that is on the card goes.
                let gone = lock.withLock { () -> [URL] in
                    func medium(_ url: URL) -> UInt64? { media[partners[url.lastPathComponent] ?? url.lastPathComponent] }
                    return volumes.filter { medium($0) != nil && medium($0) == medium(volume) }
                }
                gone.forEach(pull)
            }
        }, ejectAgainAfter: 0.01, isIn: { [self] in isStillIn && !$0.isEmpty })
    }

    /// What macOS says of a volume that another app reads.
    static let isBusy = NSError(domain: NSOSStatusErrorDomain, code: -47)

    /// The card `name` with files of random content at `paths`.
    @discardableResult
    func put(_ name: String, _ paths: [String], size: Int = 2_000) throws -> URL {
        let card = mounts.appendingPathComponent(name, isDirectory: true)
        for path in paths { try write(size, to: card.appendingPathComponent(path)) }
        plug(card)
        return card
    }

    /// Random content, last changed on 26 December 2026 at noon, or `seconds` later.
    func write(_ size: Int, to url: URL, _ seconds: Double = 0) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<size).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        let noon = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 12).date!
        try FileManager.default.setAttributes([.modificationDate: noon + seconds], ofItemAtPath: url.path)
    }

    func plug(_ volume: URL) {
        lock.withLock {
            volumes.append(volume)
            cards += 1
            if partners[volume.lastPathComponent] == nil { media[volume.lastPathComponent] = cards }
        }
        if tells { center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: volume]) }
    }

    /// The folder stays, as one can on the startup disk where a disk was mounted.
    func pull(_ volume: URL) {
        lock.withLock { volumes.removeAll { $0 == volume } }
        if tells { center.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: volume]) }
    }

    static let startupDisk = "Macintosh HD"

    /// The disk `name` to copy photos to, on a drive of its own unless `drive` says another; `startupDisk` is there from the start,
    /// as drive 1. Any other one is mounted as an empty folder unless it is there.
    @discardableResult
    func setDisk(_ name: String, free: Int64, drive: UInt64? = nil, pool: String? = nil) throws -> URL {
        let folder = mounts.appendingPathComponent(name, isDirectory: true)
        let isNew = lock.withLock {
            let isNew = disks[name] == nil
            disks[name] = ImportDisk(name: name, pool: pool ?? name, free: free, drives: [drive ?? (name == Self.startupDisk ? 1 : 2)],
                                     volume: name)
            return isNew
        }
        guard isNew, name != Self.startupDisk else { return folder }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        plug(folder)
        return folder
    }

    private func disk(of folder: URL) -> ImportDisk? {
        guard folder.hasDirectory else { return nil }
        guard folder.path.hasPrefix(mounts.path + "/") else {
            return lock.withLock { disks[Self.startupDisk] }
                ?? ImportDisk(name: Self.startupDisk, pool: "disk3", free: 500_000_000_000, drives: [1], volume: Self.startupDisk)
        }
        let name = String(folder.path.dropFirst(mounts.path.count + 1).prefix { $0 != "/" })
        return lock.withLock {
            guard volumes.contains(where: { $0.lastPathComponent == name }) else { return nil }
            return disks[name] ?? ImportDisk(name: name, pool: name, free: 50_000_000_000, drives: [readers[name] ?? 3], volume: name)
        }
    }
}

/// The import window (#131): what it shows and what Import does, headless, with folders of the test for cards, and a config whose
/// `[import] to` is in the test's folder.
final class ImportWindowTests: ViewerTestCase {
    private var mac: ImportMac!
    private var to: URL!
    private var delegate: AppDelegate?
    private var controller: ImportWindowController?
    private var toasts: [String] = [], left: [String] = [], opened: [[URL]] = [], isQuiet = true, ends = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        mac = ImportMac(root)
        to = root.appendingPathComponent("Pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
    }

    override func tearDown() {
        controller?.window?.close()
        XCTAssertTrue(spin(30) { controller?.isBusy != true && delegate?.importer?.isBusy != true }, "an import goes on")
        closeWindows(of: delegate)
        (controller, delegate) = (nil, nil)
        super.tearDown()
    }

    private func makeController(_ toml: String? = nil) throws -> ImportWindowController {
        let config = root.appendingPathComponent("config.toml")
        try Data((toml ?? "[import]\nto = \"\(to.path)\"\n").utf8).write(to: config)
        let store = ConfigStore(url: config)
        store.load()
        let app = ImportWindowController.App(open: { [weak self] in self?.opened.append($0) }, toast: { [weak self] in self?.toasts.append($0) },
                                             isQuiet: { [weak self] in self?.isQuiet ?? true }, ended: { [weak self] in self?.ends += 1 },
                                             letGo: { [weak self] volumes, done in
                                                 self?.left += volumes.map(\.lastPathComponent)
                                                 done(nil)
                                             })
        let controller = ImportWindowController(store: store, app: app, hooks: mac.hooks, presentation: .headless)
        self.controller = controller
        return controller
    }

    /// The window, open, once it can import, or what it says instead is `status`.
    private func open(_ toml: String? = nil, status: String? = nil, line: UInt = #line) throws -> ImportWindowController {
        let controller = try makeController(toml)
        controller.show()
        if let status { wait(controller, status, line: line) } else { ready(controller, line: line) }
        return controller
    }

    private func ready(_ controller: ImportWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !controller.isImporting && controller.importButton.isEnabled }, controller.status.stringValue, line: line)
    }

    private func wait(_ controller: ImportWindowController, _ status: String, line: UInt = #line) {
        XCTAssertTrue(spin(30) { controller.status.stringValue == status }, controller.status.stringValue, line: line)
    }

    /// Choose… `folder` for To. The next change waits until config.toml has this one: a change that comes sooner may meet the load of the
    /// one before it, which has the old folder.
    private func choose(_ folder: String, _ controller: ImportWindowController, line: UInt = #line) throws {
        mac.chosen = folder
        try button("Choose…", controller).performClick(nil)
        XCTAssertTrue(spin(30) { controller.model.config.importTo == folder }, controller.model.config.importTo, line: line)
    }

    private func finish(_ controller: ImportWindowController, line: UInt = #line) {
        controller.importButton.performClick(nil)
        ended(controller, line: line)
    }

    /// The import has ended, and the window says so.
    private func ended(_ controller: ImportWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { controller.report != nil && !controller.isBusy && controller.isDrawn }, controller.status.stringValue, line: line)
    }

    /// The first line of a report, without the time that it took: a busy Mac may need any.
    private func copied(_ controller: ImportWindowController) -> String {
        controller.status.stringValue.components(separatedBy: " in ")[0]
    }

    /// What the window says above its buttons, but for the time that an import took.
    private func said(_ controller: ImportWindowController) -> String {
        controller.status.stringValue.replacingOccurrences(of: "checked in [^:.]+", with: "checked in 1 s", options: .regularExpression)
    }

    private func waitToSay(_ controller: ImportWindowController, _ text: String, line: UInt = #line) {
        XCTAssertTrue(spin(30) { self.said(controller) == text }, controller.status.stringValue, line: line)
    }

    private func becomeKey(_ controller: ImportWindowController) {
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
    }

    /// The row of the only card or folder.
    private func waitForRow(_ controller: ImportWindowController, _ row: String, line: UInt = #line) {
        XCTAssertTrue(spin(30) { self.rows(controller) == [row] }, "\(rows(controller))", line: line)
    }

    private func rows(_ controller: ImportWindowController) -> [String] {
        zip(controller.boxes, controller.ejectButtons).map { box, button in
            guard box.isHidden else { return (box.state == .on ? "[x] " : "[ ] ") + box.title }
            return button!.superview!.subviews.filter { !$0.isHidden }.compactMap { ($0 as? NSTextField)?.stringValue }
                .joined(separator: " | ")
        }
    }

    private func labels(_ controller: ImportWindowController) -> [String] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(controller.window!.contentView!).compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSTextView)?.string }
    }

    /// Every file under To, or under another folder, by its path there.
    private func there(_ folder: URL? = nil) -> [String] {
        let folder = folder ?? to!
        return (try? FileManager.default.subpathsOfDirectory(atPath: folder.path))?
            .filter { !folder.appendingPathComponent($0).hasDirectory }.sorted() ?? []
    }

    // MARK: Launch and opening

    /// A launch makes no part of it and asks for no volume; ⇧⌘I opens it, also when no photo is open, with the focus on no field.
    func testNothingOfTheImportExistsAfterLaunch() throws {
        let delegate = try launch()
        spin(1.6)  // past the second after launch
        XCTAssertNil(delegate.importer)
        XCTAssertEqual(mac.looks, 0)
    }

    func testTheWindowOpensWithoutAPhoto() throws {
        let delegate = try launch()
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertNil(viewer.pipeline.currentFile)
        let item = MainMenu.make(keymap: .default, target: delegate).items.compactMap(\.submenu).flatMap(\.items)
            .first { $0.title == "Import…" }
        XCTAssertTrue(delegate.validateMenuItem(try XCTUnwrap(item)))
        viewer.perform(.importPhotos)
        let importer = try XCTUnwrap(delegate.importer)
        XCTAssertTrue(importer.window?.isVisible == true)
        XCTAssertTrue(importer.window?.firstResponder === importer.window)
        XCTAssertTrue(spin(30) { self.labels(importer).contains("No card found. Put one in, or add a folder.") }, "\(labels(importer))")
        XCTAssertGreaterThan(mac.looks, 0)
        XCTAssertFalse(importer.importButton.isEnabled)
        delegate.performMenuAction(try XCTUnwrap(item))
        XCTAssertTrue(delegate.importer === importer, "one window")
        // Before the viewer is made the menu item is on too, as Open… is.
        XCTAssertTrue(AppDelegate().validateMenuItem(try XCTUnwrap(item)))
    }

    private func launch() throws -> AppDelegate {
        let config = root.appendingPathComponent("launch.toml")
        try Data("[import]\nto = \"\(to.path)\"\n".utf8).write(to: config)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        delegate.importHooks = mac.hooks
        self.delegate = delegate
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        drainMainQueue()  // the drop hint
        return delegate
    }

    /// Headless, a delegate whose test set no hooks looks at nothing either.
    func testWithoutHooksNoVolumeIsSeen() {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        XCTAssertEqual(delegate.importHooks.volumes(), [])
        XCTAssertNil(delegate.importHooks.disk(URL(fileURLWithPath: "/")))
        XCTAssertNil(delegate.importHooks.record, "the user's own")
        XCTAssertFalse(delegate.importHooks.notifications() === NSWorkspace.shared.notificationCenter)
    }

    /// Making the window asks nothing; it asks when it opens and when a volume comes or goes, and never once it is closed.
    func testNoVolumeIsAskedUntilItOpens() throws {
        let controller = try makeController()
        let card = try mac.put("EOS_DIGITAL", ["DCIM/100CANON/IMG_0001.JPG"])
        spin(0.1)
        XCTAssertEqual(mac.looks, 0)
        controller.show()
        ready(controller)
        XCTAssertEqual(mac.looks, 2, "the mount table, and the disk of the one volume")
        mac.pull(card)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty })
        XCTAssertFalse(controller.importButton.isEnabled, "what it would have copied is gone too")
        XCTAssertEqual(mac.looks, 3)
        controller.window?.close()
        mac.plug(card)
        spin(0.2)
        XCTAssertEqual(mac.looks, 3, "closed")
        controller.show()
        ready(controller)
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   1 file, 2 KB · all new"])
    }

    // MARK: Cards

    func testACardAppearsAndGoes() throws {
        let controller = try open(status: " ")
        XCTAssertTrue(spin(30) { self.labels(controller).contains("No card found. Put one in, or add a folder.") })
        try mac.put("EOS_DIGITAL", ["DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0002.CR3"])
        ready(controller)
        XCTAssertFalse(labels(controller).contains("No card found. Put one in, or add a folder."))
        let nikon = try mac.put("NIKON Z 8", ["DCIM/100NZ_8/DSC_0001.NEF"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 && controller.boxes[1].title.hasSuffix("all new") })
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   2 files, 4 KB · all new", "[x] NIKON Z 8   1 file, 2 KB · all new"])
        XCTAssertEqual(controller.boxes[1].accessibilityLabel(), "NIKON Z 8, 1 file, 2 KB · all new")
        XCTAssertTrue(controller.status.stringValue.hasPrefix("3 files to copy, 6 KB. "), controller.status.stringValue)
        XCTAssertEqual(controller.example.stringValue, to.path + "/2026-12-26/IMG_0001.CR3")
        // An unticked card stays so when another one goes.
        controller.boxes[0].performClick(nil)
        XCTAssertTrue(spin(30) { controller.status.stringValue.hasPrefix("1 file to copy, 2 KB. ") }, controller.status.stringValue)
        mac.pull(nikon)
        XCTAssertTrue(spin(30) { controller.boxes.count == 1 && !controller.importButton.isEnabled })
        XCTAssertEqual(rows(controller), ["[ ] EOS_DIGITAL   2 files, 4 KB"])
        // Another card that comes to the place of the first is listed for itself.
        try FileManager.default.removeItem(at: nikon)
        try mac.put("NIKON Z 8", ["DCIM/100NZ_8/DSC_0002.NEF", "DCIM/100NZ_8/DSC_0003.NEF"])
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] NIKON Z 8   2 files, 4 KB · all new" }, "\(rows(controller))")
    }

    /// The card that To lies on is no source, unless the user says so, and then nothing can be imported.
    func testACardThatHoldsToIsNotTicked() throws {
        let card = try mac.put("SHUTTLE", ["DCIM/A.JPG"])
        let place = card.appendingPathComponent("Shoots", isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try mac.put("EOS_DIGITAL", ["DCIM/B.JPG"])
        let controller = try open("[import]\nto = \"\(place.path)\"\n")
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[ ] SHUTTLE   1 file, 2 KB", "[x] EOS_DIGITAL   1 file, 2 KB · all new"] },
                      "\(rows(controller))")
        controller.boxes[0].performClick(nil)
        wait(controller, "Choose a folder outside the ones the photos come from.")
        XCTAssertFalse(controller.importButton.isEnabled)
    }

    // MARK: Importing

    func testAnImportCopiesAndReports() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0001.JPG", "DCIM/100CANON/IMG_0002.CR3"])
        let controller = try open()
        XCTAssertFalse(controller.showButton.isEnabled)
        XCTAssertTrue(controller.window?.defaultButtonCell === controller.importButton.cell, "Return imports")
        var buttons: [String] = []
        mac.willCopy = { copier in copier.afterFile = { _ in } ; buttons.append(controller.importButton.title) }
        finish(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        XCTAssertEqual(there(), ["2026-12-26/IMG_0001.CR3", "2026-12-26/IMG_0001.JPG", "2026-12-26/IMG_0002.CR3"])
        for name in ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.CR3"] {
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("2026-12-26/\(name)")),
                           try Data(contentsOf: card.appendingPathComponent("DCIM/100CANON/\(name)")), name)
        }
        XCTAssertEqual(toasts, [], "the window says it")
        XCTAssertEqual(mac.bounces, 1)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_DIGITAL   3 files, 6 KB · nothing new"] }, "\(rows(controller))")
        XCTAssertFalse(controller.importButton.isEnabled)
        XCTAssertEqual(copied(controller), "3 files copied and checked", "until something is changed")
        controller.showButton.performClick(nil)
        XCTAssertEqual(opened.map { $0.map(\.path) }, [[to.path + "/2026-12-26"]])
        controller.boxes[0].performClick(nil)
        controller.boxes[0].performClick(nil)
        wait(controller, "Everything is there already.")
    }

    /// The first photo that has its name can be looked at, not a clip or a sidecar alone. The window stays and the import goes on.
    /// Pressed again, the button shows the folders there are by then.
    func testShowPhotosOpensTheFolderWhileTheRestArrives() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/C0001.MP4", "DCIM/IMG_0002.CR3", "DCIM/IMG_0003.JPG"])
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0002.CR3"), 10)
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0003.JPG"), 86_400)
        let controller = try open(), names = ["C0001.MP4", "IMG_0002.CR3", "IMG_0003.JPG"], days = ["/2026-12-26", "/2026-12-27"].map { to.path + $0 }
        let holds = Dictionary(uniqueKeysWithValues: names.map { ($0, Hold()) })
        defer { holds.values.forEach { $0.release() } }
        mac.willCopy = { $0.afterFile = { holds[$0.lastPathComponent]?.pass() } }
        controller.importButton.performClick(nil)
        for (name, folders) in zip(names, [[], [days[0]], days]) {
            XCTAssertTrue(spin(30) { holds[name]!.isReached && controller.isDrawn }, name)
            isQuiet = false
            let before = controller.showButton.isEnabled
            controller.tick()
            XCTAssertEqual(controller.showButton.isEnabled, before, "\(name): drawn while somebody steps")
            isQuiet = true
            controller.tick()
            XCTAssertEqual(controller.showButton.isEnabled, !folders.isEmpty, name)
            opened = []
            controller.showButton.performClick(nil)
            XCTAssertEqual(opened.map { $0.map(\.path) }, folders.isEmpty ? [] : [folders], name)
            XCTAssertTrue(controller.isImporting && controller.window?.isVisible == true, name)
            XCTAssertEqual(controller.importButton.title, "Stop", name)
            holds[name]!.release()
        }
        ended(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        controller.showButton.performClick(nil)
        XCTAssertEqual(opened.last?.map(\.path), days)
        // The next import has no photo to show before its own first one.
        try mac.put("SECOND", ["DCIM/IMG_0009.JPG"])
        ready(controller)
        let hold = Hold()
        mac.willCopy = { $0.beforeNaming = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isImporting && controller.isDrawn })
        XCTAssertFalse(controller.showButton.isEnabled)
        hold.release()
        ended(controller)
        XCTAssertTrue(controller.showButton.isEnabled)
    }

    /// Show Photos in the viewer: it opens the folder at its first photo. Pressed again it only comes to the front, on the photo it
    /// is on, with its filter, and what came since is there; a second folder joins the first, and the photo stays.
    func testShowPhotosAgainKeepsTheViewerWhereItIs() throws {
        let delegate = try launch(), card = mac.mounts.appendingPathComponent("EOS_DIGITAL", isDirectory: true)
        let noon = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 12).date!
        try FileManager.default.createDirectory(at: card.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        for n in 1...6 {
            let photo = writeImage(card.appendingPathComponent("DCIM/IMG_000\(n).JPG"), width: 90, height: 60, gray: 0.1 * CGFloat(n))
            try FileManager.default.setAttributes([.modificationDate: noon + (n < 5 ? 0 : 86_400)], ofItemAtPath: photo.path)
        }
        mac.plug(card)
        delegate.showImport()
        let controller = try XCTUnwrap(delegate.importer), viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        ready(controller)
        let holds = [2, 4, 5].map { ("IMG_000\($0).JPG", Hold()) }
        defer { holds.forEach { $0.1.release() } }
        mac.willCopy = { $0.afterFile = { url in holds.first { $0.0 == url.lastPathComponent }?.1.pass() } }
        controller.importButton.performClick(nil)
        func show(_ n: Int, files: Int, at name: String, line: UInt = #line) {
            XCTAssertTrue(spin(30) { holds[n].1.isReached && controller.isDrawn }, line: line)
            controller.tick()
            controller.showButton.performClick(nil)
            XCTAssertTrue(spin(30) {
                viewer.pipeline.files.count == files && viewer.displayedFile?.name == name && !viewer.isListingPendingForTests
            }, "\(viewer.pipeline.files.map(\.name)) \(viewer.displayedFile?.name ?? "")", line: line)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
        }
        show(0, files: 2, at: "IMG_0001.JPG")
        viewer.perform(.next)
        let opens: Int? = property(viewer, "openGeneration")
        holds[0].1.release()
        show(1, files: 4, at: "IMG_0002.JPG")
        XCTAssertEqual(property(viewer, "openGeneration"), opens, "the folder was opened again")
        holds[1].1.release()
        show(2, files: 5, at: "IMG_0002.JPG")
        XCTAssertNotEqual(property(viewer, "openGeneration"), opens)
        XCTAssertEqual(viewer.pipeline.files.map { $0.url.deletingLastPathComponent().lastPathComponent },
                       Array(repeating: "2026-12-26", count: 4) + ["2026-12-27"])
        holds[2].1.release()
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 6 }, "what comes into the second folder does not show")
        ended(controller)
        let last: Int? = property(viewer, "openGeneration")
        controller.showButton.performClick(nil)
        drainMainQueue()
        XCTAssertEqual(property(viewer, "openGeneration"), last)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "IMG_0002.JPG")
    }

    /// Photos that come into a folder while the window is open are seen when it comes to the front, when the folder is ticked or
    /// added again and at the end of an import: the window never says that everything is there because it once was.
    func testPhotosThatComeLaterAreSeen() throws {
        let controller = try open(status: " "), phone = root.appendingPathComponent("Phone", isDirectory: true)
        try mac.write(1_000, to: phone.appendingPathComponent("1.JPG"))
        mac.chosen = phone.path
        let add = try button("Add Folder…", controller)
        add.performClick(nil)
        ready(controller)
        for (n, again) in [{ self.becomeKey(controller) }, { controller.boxes[0].performClick(nil); controller.boxes[0].performClick(nil) },
                           { add.performClick(nil) }].enumerated() {
            finish(controller)
            waitForRow(controller, "[x] Phone   \(ImportReport.files(n + 1)), \(n + 1) KB · nothing new")
            try mac.write(1_000, to: phone.appendingPathComponent("\(n + 2).JPG"))
            again()
            waitForRow(controller, "[x] Phone   \(n + 2) files, \(n + 2) KB · 1 new")
            ready(controller)
        }
        // One that comes while the others are copied.
        let hold = Hold()
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        try mac.write(1_000, to: phone.appendingPathComponent("5.JPG"))
        hold.release()
        ended(controller)
        waitForRow(controller, "[x] Phone   5 files, 5 KB · 1 new")
        ready(controller)
        finish(controller)
        XCTAssertEqual(there().count, 5)
    }

    /// Import copies what is there when it is pressed, not what was there when the window was opened.
    func testImportListsTheCardAnew() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG", "DCIM/B.JPG"]), controller = try open()
        // As when its rotation is saved.
        try mac.write(3_000, to: card.appendingPathComponent("DCIM/A.JPG"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_798_300_000)],
                                              ofItemAtPath: card.appendingPathComponent("DCIM/A.JPG").path)
        try FileManager.default.removeItem(at: card.appendingPathComponent("DCIM/B.JPG"))
        try mac.write(1_000, to: card.appendingPathComponent("DCIM/C.JPG"))
        finish(controller)
        XCTAssertEqual(controller.report?.failures, [])
        XCTAssertEqual(controller.report?.isAllWell, true)
        XCTAssertEqual(there().map { ($0 as NSString).lastPathComponent }.sorted(), ["A.JPG", "C.JPG"])
        let copy = try XCTUnwrap(there().first { $0.hasSuffix("A.JPG") })
        XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent(copy)), try Data(contentsOf: card.appendingPathComponent("DCIM/A.JPG")))
        waitForRow(controller, "[x] EOS_DIGITAL   2 files, 4 KB · nothing new")
    }

    /// Import is pressed while a card that was just put in is looked at: both are imported when it is listed. Until then it counts as
    /// an import: a quit asks, and an update waits.
    func testAPressWaitsForACardThatComesIn() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(), hold = Hold()
        defer { hold.release() }
        mac.willDescribe = { if $0 == "NIKON" { hold.pass() } }
        try mac.put("NIKON", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { hold.isReached })
        controller.importButton.performClick(nil)
        XCTAssertTrue(controller.isBusy)
        XCTAssertEqual(controller.status.stringValue, "Comparing with what is there…")
        XCTAssertEqual(controller.importButton.title, "Stop")
        XCTAssertFalse(controller.mayQuit())
        XCTAssertEqual(mac.questions.map(\.information), ["No file is copied yet. The next import brings them all."])
        // Closed and opened again meanwhile.
        controller.window?.close()
        controller.show()
        XCTAssertTrue(controller.isBusy)
        hold.release()
        ended(controller)
        XCTAssertEqual(there(), ["2026-12-26/A.JPG", "2026-12-26/B.JPG"])
        XCTAssertTrue(controller.mayQuit())
        XCTAssertEqual(mac.questions.count, 1)
    }

    /// Return in the Folder field before the cards are found imports them as soon as they are.
    func testReturnBeforeTheCardsAreListedImports() throws {
        let hold = Hold()
        defer { hold.release() }
        mac.willDescribe = { _ in hold.pass() }
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try makeController()
        controller.show()
        XCTAssertTrue(spin(30) { hold.isReached })
        XCTAssertTrue(controller.window?.makeFirstResponder(controller.folderField) == true)
        try XCTUnwrap(controller.folderField.currentEditor() as? NSTextView).insertNewline(nil)
        XCTAssertTrue(controller.isBusy)
        // Closed meanwhile, it goes on, and then looks for nothing more.
        controller.window?.close()
        XCTAssertTrue(controller.isBusy)
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isBusy })
        XCTAssertEqual(toasts, ["1 file imported and checked"])
        XCTAssertEqual(there(), ["2026-12-26/A.JPG"])
        let looks = mac.looks
        try mac.put("NIKON", ["DCIM/B.JPG"])
        spin(0.2)
        XCTAssertEqual(mac.looks, looks)
    }

    /// The window looks for cards, as when a disk came, and waits at the first one until the hold is released.
    private func holdLook() throws -> Hold {
        let hold = Hold()
        mac.willDescribe = { _ in hold.pass() }
        mac.center.post(name: NSWorkspace.didMountNotification, object: nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        return hold
    }

    /// Stop, a change and Stop and Quit take a press back that has not begun yet, and what waited for the import goes on.
    func testAPressIsTakenBack() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open()
        mac.answer = .stop
        for (n, back) in [{ controller.importButton.performClick(nil) }, { controller.boxes[0].performClick(nil); controller.boxes[0].performClick(nil) },
                          { XCTAssertTrue(controller.mayQuit()) }].enumerated() {
            let hold = try holdLook()
            controller.importButton.performClick(nil)
            XCTAssertTrue(controller.isBusy)
            XCTAssertEqual(ends, n)
            back()
            XCTAssertFalse(controller.isBusy, "\(n)")
            XCTAssertEqual(ends, n + 1)
            hold.release()
            XCTAssertTrue(spin(30) { controller.importButton.title == "Import" && controller.importButton.isEnabled
                && controller.status.stringValue.hasPrefix("1 file to copy") }, controller.status.stringValue)
        }
        XCTAssertNil(controller.report)
        XCTAssertEqual(there(), [])
    }

    /// From now on the current event is a click, the first or the second of two, `ago` seconds old.
    private func event(_ count: Int, _ controller: ImportWindowController, ago: Double = 0) throws {
        NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime - ago,
            windowNumber: controller.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1)), atStart: false)
        let event = NSApp.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 10), inMode: .eventTracking, dequeue: true)
        XCTAssertEqual(event?.clickCount, count)
    }

    /// The second click of a double click on Import is no Stop.
    func testADoubleClickImports() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(), hold = try holdLook()
        func click(_ count: Int) throws {
            try event(count, controller)
            controller.importButton.performClick(nil)
        }
        defer { try? event(1, controller) }  // (it stays the current one for the tests after this)
        try click(1)
        XCTAssertTrue(controller.isBusy)
        try click(2)
        XCTAssertTrue(controller.isBusy)
        try click(1)
        XCTAssertFalse(controller.isBusy, "a click of its own")
        // The button says Import again already.
        try click(2)
        XCTAssertFalse(controller.isBusy, "the second click of a double click on Stop")
        try event(2, controller, ago: 10)
        controller.importButton.performClick(nil)
        XCTAssertTrue(controller.isBusy, "a press without an event of its own")
        hold.release()
    }

    /// Import waits for a folder that was added just before, as for a card; one that is added after it takes the press back.
    func testAPressWaitsForAFolderJustAdded() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        for name in ["Drone", "Phone"] { try mac.write(2_000, to: root.appendingPathComponent("\(name)/\(name).JPG")) }
        let controller = try open()
        var hold = try holdLook()
        controller.add(root.appendingPathComponent("Drone").path)
        controller.importButton.performClick(nil)
        XCTAssertTrue(controller.isBusy)
        hold.release()
        ended(controller)
        XCTAssertEqual(there(), ["A.JPG", "Drone.JPG"].map { "2026-12-26/" + $0 })
        try mac.write(2_000, to: root.appendingPathComponent("Drone/B.JPG"))
        becomeKey(controller)
        ready(controller)
        hold = try holdLook()
        controller.importButton.performClick(nil)
        XCTAssertTrue(controller.isBusy)
        controller.add(root.appendingPathComponent("Phone").path)
        XCTAssertFalse(controller.isBusy)
        XCTAssertEqual(controller.importButton.title, "Import")
        hold.release()
        XCTAssertTrue(spin(30) { controller.boxes.count == 3 && controller.status.stringValue.hasPrefix("2 files to copy") },
                      controller.status.stringValue)
        XCTAssertFalse(controller.isBusy)
    }

    /// Between a new listing and its comparison the window has nothing to say of what is new: not what it said of the files before.
    func testNothingOldIsSaidOfNewFiles() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        try mac.put("NIKON", ["DCIM/B.JPG"])
        let controller = try open()
        finish(controller)
        for _ in 0..<2 { controller.boxes[0].performClick(nil) }
        wait(controller, "Everything is there already.")
        let hold = Hold()
        defer { ImportSource.identity = nil }
        ImportSource.identity = { url in
            if url.path.contains("/NIKON/") { hold.pass() }
            return (1, UInt64(bitPattern: Int64(url.path.hashValue)))
        }
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/C.JPG"))
        becomeKey(controller)
        XCTAssertTrue(spin(30) { hold.isReached && self.rows(controller)[0].contains("2 files") }, "\(rows(controller))")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   2 files, 4 KB", "[x] NIKON   1 file, 2 KB · nothing new"])
        XCTAssertTrue([" ", "Comparing with what is there…"].contains(controller.status.stringValue), controller.status.stringValue)
        hold.release()
        ready(controller)
        XCTAssertEqual(rows(controller)[0], "[x] EOS_DIGITAL   2 files, 4 KB · 1 new")
    }

    /// Closed, the window is not drawn: it shows what happened when it is opened again.
    func testAClosedWindowIsNotDrawn() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(), hold = Hold()
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        controller.window?.close()
        let shown = controller.status.stringValue
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isImporting })
        spin(0.3)
        XCTAssertEqual(controller.status.stringValue, shown)
        XCTAssertFalse(controller.isDrawn)
        XCTAssertEqual(toasts, ["1 file imported and checked"])
        controller.show()
        XCTAssertEqual(said(controller), "Last import, from EOS_DIGITAL to Pictures: 1 file copied and checked in 1 s.")
    }

    /// The plan of an import may name ten thousands of files: the thread that copied them gives it back, never the main thread.
    func testTheMainThreadFreesNoPlan() throws {
        final class Last {
            let end: (Bool) -> Void
            init(_ end: @escaping (Bool) -> Void) { self.end = end }
            deinit { end(Thread.isMainThread) }
        }
        let card = try mac.put("EOS_DIGITAL", ["DCIM/0.JPG"]), controller = try open()
        let ends = OSAllocatedUnfairLock(initialState: [Bool]())
        var key = 0
        mac.willCopy = { copier in
            objc_setAssociatedObject(copier, &key, Last { isMain in ends.withLock { $0.append(isMain) } }, .OBJC_ASSOCIATION_RETAIN)
        }
        for n in 1...10 {
            finish(controller)
            try mac.write(1_000, to: card.appendingPathComponent("DCIM/\(n).JPG"))
            becomeKey(controller)
            ready(controller)
        }
        XCTAssertTrue(spin(30) { ends.withLock { $0.count } == 10 })
        XCTAssertEqual(ends.withLock { $0 }, Array(repeating: false, count: 10))
    }

    func testTheQuestionOfAQuit() {
        func text(_ left: Int, _ all: Int) -> String { ImportWindowController.question(left: left, of: all).information }
        XCTAssertEqual(text(1_814, 2_226), "1,814 of 2,226 files are not copied yet. The next import goes on where this one stopped.")
        XCTAssertEqual(text(1, 2_226), "1 of 2,226 files is not copied yet. The next import goes on where this one stopped.")
        XCTAssertEqual(text(1, 1), "1 of 1 file is not copied yet. The next import goes on where this one stopped.")
        XCTAssertEqual(ImportWindowController.question(left: 0, of: 0, isAnyway: true).information,
                       "No file is copied yet. Import Anyway brings them all.")
    }

    /// Stop ends it between two files, at whole ones; it has no key. The next import brings what is left.
    func testStopThenImportGoesOn() throws {
        try mac.put("EOS_DIGITAL", (1...4).map { "DCIM/100CANON/IMG_000\($0).CR3" })
        let controller = try open()
        let hold = Hold()
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        XCTAssertEqual(controller.importButton.title, "Stop")
        XCTAssertEqual(controller.importButton.keyEquivalent, "", "no key stops it")
        for control in [controller.boxes[0], controller.folderField!] as [NSControl] { XCTAssertFalse(control.isEnabled) }
        controller.importButton.performClick(nil)
        XCTAssertFalse(controller.importButton.isEnabled)
        hold.release()
        ended(controller)
        XCTAssertEqual(controller.status.stringValue, "Stopped: 1 of 4 files copied and checked. Import goes on where it stopped.")
        XCTAssertEqual(there(), ["2026-12-26/IMG_0001.CR3"])
        mac.willCopy = { _ in }
        ready(controller)
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   4 files, 8 KB · 3 new"])
        XCTAssertEqual(controller.status.stringValue, "Stopped: 1 of 4 files copied and checked. Import goes on where it stopped.")
        finish(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        XCTAssertEqual(there().count, 4)
    }

    /// ⌘W closes the window and the import goes on; the viewer says how it went, and the window still says it when it is
    /// opened again.
    func testClosingTheWindowKeepsImporting() throws {
        try mac.put("EOS_DIGITAL", (1...3).map { "DCIM/100CANON/IMG_000\($0).CR3" })
        let controller = try open()
        let hold = Hold()
        mac.willCopy = { copier in
            copier.afterFile = { _ in hold.pass() }
            copier.reads = { $0.lastPathComponent == "IMG_0002.CR3" ? EIO : 0 }
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        controller.window?.close()
        XCTAssertTrue(controller.isImporting)
        let looks = mac.looks
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isImporting })
        XCTAssertEqual(there(), ["2026-12-26/IMG_0001.CR3", "2026-12-26/IMG_0003.CR3"])
        XCTAssertEqual(toasts, ["Import: 1 file was not copied (⇧⌘I shows it)"])
        XCTAssertEqual(mac.looks, looks, "closed: nothing is looked for")
        mac.willCopy = { _ in }
        controller.show()
        ready(controller)
        XCTAssertEqual(said(controller), "1 file to copy, 2 KB. 500 GB free on Macintosh HD.\n"
            + "Last import, from EOS_DIGITAL to Pictures: 2 files copied and checked in 1 s.")
        XCTAssertTrue(labels(controller).contains("1 file was not copied:\nEOS_DIGITAL/DCIM/100CANON/IMG_0002.CR3: Input/output error"),
                      "\(labels(controller))")
        // Closed right after Import, while it still compares: it goes on too.
        controller.importButton.performClick(nil)
        XCTAssertFalse(controller.isImporting)
        controller.window?.close()
        XCTAssertTrue(spin(30) { self.toasts.count == 2 })
        XCTAssertEqual(toasts.last, "1 file imported and checked")
        XCTAssertEqual(there().count, 3)
        // Nothing is left to copy by then: said too.
        try mac.put("NIKON Z 8", ["DCIM/DSC_0001.NEF"])
        controller.show()
        ready(controller)
        try FileManager.default.copyItem(at: mac.mounts.appendingPathComponent("NIKON Z 8/DCIM/DSC_0001.NEF"),
                                         to: to.appendingPathComponent("2026-12-26/DSC_0001.NEF"))
        controller.importButton.performClick(nil)
        controller.window?.close()
        XCTAssertTrue(spin(30) { self.toasts.count == 3 })
        XCTAssertEqual(toasts.last, "Import: Everything is there already.")
    }

    func testProgressWaitsForAPauseOfTheViewer() throws {
        try mac.put("EOS_DIGITAL", (1...2).map { "DCIM/100CANON/IMG_000\($0).CR3" })
        writeSequence(3)
        let viewer = try makeViewer()
        openAndWait(viewer, [folder], file: "img00.jpg")
        let controller = try open()
        let start = Hold(), hold = Hold()
        mac.willCopy = { copier in
            copier.reads = { _ in
                start.pass()
                return 0
            }
            copier.afterFile = { _ in hold.pass() }
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { controller.isImporting && controller.isDrawn })
        isQuiet = false
        start.release()  // what was drawn is from before the first file
        XCTAssertTrue(spin(30) { hold.isReached })
        let before = controller.status.stringValue
        XCTAssertTrue(before.hasPrefix("0 of 2 files · "), before)
        controller.tick()
        spin(0.7)  // (the timer's too)
        XCTAssertEqual(controller.status.stringValue, before)
        XCTAssertEqual(controller.bar.doubleValue, 0)
        isQuiet = true
        controller.tick()
        XCTAssertTrue(controller.status.stringValue.hasPrefix("1 of 2 files · 0.0 of 0.0 MB · "), controller.status.stringValue)
        XCTAssertEqual(controller.bar.doubleValue, 2_000)
        // Nor does its end draw anything.
        isQuiet = false
        let shown = controller.status.stringValue
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isImporting })
        spin(0.3)
        XCTAssertEqual(controller.status.stringValue, shown)
        XCTAssertEqual(controller.importButton.title, "Stop")
        controller.importButton.performClick(nil)
        XCTAssertEqual(copied(controller), "2 files copied and checked", "what the user does there shows at once")
        XCTAssertFalse(controller.isBusy, "Stop begins nothing, though nothing is left to stop")
        isQuiet = true
        ended(controller)
        // What the app says: a step is no pause until `quietTime` after it.
        viewer.quietTime = 3600
        viewer.perform(.next)
        XCTAssertFalse(viewer.isQuiet)
        viewer.quietTime = 0
        XCTAssertTrue(viewer.isQuiet)
    }

    func testProgressText() throws {
        let card = mac.mounts.appendingPathComponent("EOS", isDirectory: true)
        try FileManager.default.createDirectory(at: card.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        for n in 0..<3 {
            let file = card.appendingPathComponent("DCIM/\(n).MOV")
            try Data().write(to: file)
            XCTAssertEqual(truncate(file.path, 30_400_000_000), 0)
        }
        let source = try XCTUnwrap(ImportSource(folder: card)), files = try XCTUnwrap(source.list()).files
        var compared: [ImportPlan.Pair: Bool] = [:]
        let plan = try XCTUnwrap(ImportPlan.make(.init(sources: [source], destinations: [to], folder: ImportFolder("")), files: [files],
                                                 compared: &compared))
        func text(_ files: Int, _ bytes: Int64, _ speed: Double, _ left: Double?, _ ended: [String] = []) -> String {
            ImportWindowController.progressText(.init(files: files, bytes: bytes, bytesPerSecond: speed, secondsLeft: left, ended: ended), of: plan)
        }
        XCTAssertEqual(text(1, 17_000_000_000, 182_000_000, 408), "1 of 3 files · 17.0 of 91.2 GB · 182 MB/s · about 7 min left")
        XCTAssertEqual(text(0, 0, 0, nil), "0 of 3 files · 0.0 of 91.2 GB")
        XCTAssertEqual(text(1, 17_000_000_000, 182_000_000, 408, ["Backup is full"]),
                       "1 of 3 files · 17.0 of 91.2 GB · 182 MB/s · about 7 min left · Backup is full")
    }

    // MARK: The second place

    /// A config with the disk Backup, of 2 TB, for a second place.
    private func withBackup(_ folder: String = "") throws -> (toml: String, disk: URL) {
        let disk = try mac.setDisk("Backup", free: 2_000_000_000_000)
        return ("[import]\nto = \"\(to.path)\"\nbackup = \"\(disk.path)\(folder)\"\n", disk)
    }

    private static let away = "Backup is not connected. Connect it, choose another folder, or untick it."

    /// The checkbox comes with the cards, to a place that is kept for it: the window does not jump.
    func testTheCheckboxComesOnceTheCardsWereLookedFor() throws {
        let controller = try makeController(), height = try XCTUnwrap(controller.window).frame.height
        XCTAssertNil(controller.backupBox)
        controller.show()
        XCTAssertTrue(spin(30) { controller.backupBox != nil })
        XCTAssertTrue(labels(controller).contains("No card found. Put one in, or add a folder."), "\(labels(controller))")
        XCTAssertEqual(controller.window?.frame.height, height)
        XCTAssertGreaterThan(height, 200)
    }

    /// The first tick asks where to; what is unticked stays known, to the next window too, and config.toml has no second place then.
    func testTheSecondPlaceIsTickedAndUnticked() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let disk = try mac.setDisk("Backup", free: 2_000_000_000_000), controller = try open()
        let one = "1 file to copy, 2 KB. 500 GB free on Macintosh HD.", two = "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 2 TB on Backup."
        XCTAssertEqual(controller.status.stringValue, one)
        XCTAssertEqual(controller.backupBox.state, .off)
        XCTAssertNil(controller.backupViews, "made when it is needed")
        controller.backupBox.performClick(nil)
        XCTAssertEqual(controller.backupBox.state, .off, "no folder was chosen")
        XCTAssertNil(controller.backupViews)
        mac.chosen = disk.path
        controller.backupBox.performClick(nil)
        XCTAssertEqual(controller.backupBox.state, .on)
        let views = try XCTUnwrap(controller.backupViews)
        XCTAssertEqual(views.path.stringValue, disk.path)
        XCTAssertFalse(views.row.isHidden)
        wait(controller, two)
        XCTAssertTrue(views.note.isHidden)
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == disk.path })
        mac.chosen = nil
        controller.backupBox.performClick(nil)
        wait(controller, one)
        XCTAssertTrue(views.row.isHidden)
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == "" })
        XCTAssertEqual(mac.unticked, disk.path)
        XCTAssertTrue(try String(contentsOf: controller.model.store.url, encoding: .utf8).contains("backup = \"\""))
        controller.backupBox.performClick(nil)
        XCTAssertEqual(controller.backupBox.state, .on, "nothing is asked again")
        wait(controller, two)
        // Another folder, as Choose… beside it gives it.
        let other = try mac.setDisk("Archive", free: 3_000_000_000_000)
        mac.chosen = other.path
        views.choose.performClick(nil)
        wait(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 3 TB on Archive.")
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == other.path })
        controller.backupBox.performClick(nil)
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == "" })
        controller.window?.close()
        // The next start.
        mac.chosen = nil
        let next = try open()
        XCTAssertEqual(next.backupBox.state, .off)
        next.backupBox.performClick(nil)
        wait(next, "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 3 TB on Archive.")
        XCTAssertEqual(there() + there(other) + there(disk), [])
    }

    func testAnImportToTwoDisksSaysSo() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.CR3", "DCIM/A.JPG", "DCIM/B.JPG"]), (toml, disk) = try withBackup()
        let controller = try open(toml), files = ["2026-12-26/A.CR3", "2026-12-26/A.JPG", "2026-12-26/B.JPG"]
        XCTAssertEqual(controller.backupBox.state, .on)
        var controls: [Bool] = []
        mac.willCopy = { [unowned controller] copier in
            copier.afterFile = { _ in
                DispatchQueue.main.sync { controls += [controller.backupBox.isEnabled, controller.backupViews!.choose.isEnabled] }
            }
        }
        finish(controller)
        XCTAssertEqual(copied(controller), "3 files copied to 2 disks and checked")
        XCTAssertEqual(controls, Array(repeating: false, count: 6), "nothing can be changed meanwhile")
        XCTAssertTrue(controller.backupBox.isEnabled)
        for file in files {
            let photo = try Data(contentsOf: card.appendingPathComponent("DCIM/" + (file as NSString).lastPathComponent))
            for place in [to!, disk] { XCTAssertEqual(try Data(contentsOf: place.appendingPathComponent(file)), photo) }
        }
        XCTAssertEqual([there(), there(disk)], [files, files])
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · nothing new")
        // What one of them lacks is new, and "Everything is there already" is about both.
        try FileManager.default.removeItem(at: disk.appendingPathComponent(files[2]))
        controller.boxes[0].performClick(nil)
        controller.boxes[0].performClick(nil)
        wait(controller, "1 file to copy to Backup, 2 KB. 500 GB free on Macintosh HD, 2 TB on Backup.")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   3 files, 6 KB · 1 new"])
        try FileManager.default.removeItem(at: to.appendingPathComponent(files[0]))
        try FileManager.default.removeItem(at: to.appendingPathComponent(files[1]))
        becomeKey(controller)
        wait(controller, "3 files to copy, 6 KB: 2 to Macintosh HD, 1 to Backup. 500 GB free on Macintosh HD, 2 TB on Backup.")
        mac.willCopy = { _ in }
        controller.importButton.performClick(nil)
        controller.window?.close()
        XCTAssertTrue(spin(30) { self.toasts.count == 1 })
        XCTAssertEqual(toasts, ["3 files imported and checked"])
        controller.show()
        XCTAssertTrue(controller.status.stringValue.hasSuffix(": 2 to Macintosh HD, 1 to Backup."), controller.status.stringValue)
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · nothing new")
        controller.boxes[0].performClick(nil)
        controller.boxes[0].performClick(nil)
        wait(controller, "Everything is there already.")
        XCTAssertEqual([there(), there(disk)], [files, files])
    }

    /// The disk of the second place is not there when the window opens, comes, and goes: Import never runs to To alone meanwhile, and
    /// the window says which disk is missing and what to do.
    func testTheBackupsDiskIsNamed() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let (toml, disk) = try withBackup("/Shoots"), shoots = disk.appendingPathComponent("Shoots", isDirectory: true)
        mac.pull(disk)
        let controller = try open(toml, status: Self.away)
        XCTAssertFalse(controller.importButton.isEnabled)
        controller.importButton.performClick(nil)
        XCTAssertFalse(controller.isBusy)
        // The folder it was mounted on stays, on the startup disk: it gets nothing, and Shoots is not made in it.
        XCTAssertEqual(there(disk), [])
        XCTAssertFalse(shoots.hasDirectory)
        mac.plug(disk)
        wait(controller, "Shoots is not there. Choose another folder, or untick it.")
        try FileManager.default.createDirectory(at: shoots, withIntermediateDirectories: true)
        becomeKey(controller)
        ready(controller)
        mac.pull(disk)
        wait(controller, Self.away)
        XCTAssertFalse(controller.importButton.isEnabled)
        // It goes, or another folder comes to its place, without a word: Import looks again.
        mac.plug(disk)
        ready(controller)
        try FileManager.default.removeItem(at: disk)
        controller.importButton.performClick(nil)
        wait(controller, Self.away)
        XCTAssertFalse(controller.isBusy)
        XCTAssertNil(controller.report)
        XCTAssertFalse(disk.hasDirectory)
        XCTAssertEqual(there(), [])
        // Unticked, it is not needed.
        controller.backupBox.performClick(nil)
        ready(controller)
        finish(controller)
        XCTAssertEqual(copied(controller), "1 file copied and checked")
        // After an import too, why Import is off is said beside how it went; not when there is nothing to import.
        XCTAssertTrue(spin(30) { controller.isDrawn && controller.status.stringValue.hasSuffix(" s.") })
        controller.backupBox.performClick(nil)
        wait(controller, Self.away)
    }

    /// The disk is taken out after the import: how it went stays, and why nothing more can be imported is said as well.
    func testADiskThatGoesAfterTheImport() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"]), (toml, disk) = try withBackup()
        let controller = try open(toml)
        finish(controller)
        waitForRow(controller, "[x] EOS_DIGITAL   1 file, 2 KB · nothing new")
        let end = controller.status.stringValue
        XCTAssertTrue(end.hasPrefix("1 file copied to 2 disks and checked in "), end)
        mac.pull(disk)
        wait(controller, end + " " + Self.away)
        mac.pull(card)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn })
        XCTAssertEqual(controller.status.stringValue, end, "there is nothing to import")
    }

    /// One disk is full in the middle: the window says so at once and does not say that the photos are on both; the other one has all.
    func testAFullBackupDoesNotStopThePhotos() throws {
        try mac.put("EOS_DIGITAL", (1...4).map { "DCIM/IMG_000\($0).CR3" })
        let (toml, disk) = try withBackup(), controller = try open(toml), hold = Hold(), all = (1...4).map { "2026-12-26/IMG_000\($0).CR3" }
        defer { hold.release() }
        mac.willCopy = { copier in
            copier.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "IMG_0002.CR3" ? ENOSPC : 0 }
            copier.afterFile = { if $0.lastPathComponent == "IMG_0002.CR3" { hold.pass() } }
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        controller.tick()
        XCTAssertTrue(controller.status.stringValue.hasSuffix(" · Backup is full"), controller.status.stringValue)
        hold.release()
        ended(controller)
        XCTAssertEqual(copied(controller), "4 files copied to Macintosh HD and checked")
        XCTAssertTrue(labels(controller).contains("Backup is full: 3 files are not on it."), "\(labels(controller))")
        XCTAssertEqual([there(), there(disk)], [all, Array(all[..<1])])
        // To is full instead, or taken out: the photos are shown where they are.
        for reason in ["is full", "was moved or renamed"] {
            for name in all where to.appendingPathComponent(name).isThere { try FileManager.default.removeItem(at: to.appendingPathComponent(name)) }
            try FileManager.default.removeItem(at: disk.appendingPathComponent("2026-12-26"))
            let away = root.appendingPathComponent("Away"), to = to!
            mac.willCopy = {
                $0.writes = { copy, _ in
                    guard copy.path.contains("/Pictures/") else { return 0 }
                    if reason != "is full" { try? FileManager.default.moveItem(at: to, to: away) }
                    return ENOSPC
                }
            }
            becomeKey(controller)
            ready(controller)
            controller.importButton.performClick(nil)
            controller.window?.close()
            XCTAssertTrue(spin(30) { !controller.isBusy && !self.toasts.isEmpty })
            XCTAssertEqual(toasts.popLast(), "Import: 4 files were not copied to Macintosh HD (⇧⌘I shows them)")
            controller.show()
            XCTAssertEqual(said(controller), "Last import, from EOS_DIGITAL to Macintosh HD and Backup: 4 files copied to Backup and checked in 1 s.")
            XCTAssertTrue(labels(controller).contains(reason == "is full" ? "Macintosh HD is full: 4 files are not on it."
                : "Pictures was moved or renamed: 4 files are not in it."), "\(labels(controller))")
            controller.showButton.performClick(nil)
            XCTAssertEqual(opened.popLast()?.map(\.path), [disk.path + "/2026-12-26"])
            if reason != "is full" { try FileManager.default.moveItem(at: away, to: to) }
        }
        mac.willCopy = { _ in }
        becomeKey(controller)
        ready(controller)
        finish(controller)
        XCTAssertEqual(copied(controller), "4 files copied to Macintosh HD and checked")
        XCTAssertEqual([there(), there(disk)], [all, all])
    }

    /// To is full early, and no place has everything in the end, as the card has a bad file or somebody stops: Show Photos opens the
    /// second place all the same, as it did while the rest was copied.
    func testShowPhotosAtTheEndGoesWhereThePhotosAre() throws {
        try mac.put("EOS_DIGITAL", (1...6).map { "DCIM/IMG_000\($0).CR3" })
        let (toml, disk) = try withBackup(), controller = try open(toml), day = "2026-12-26", there = [disk.path + "/" + day]
        for isStopped in [false, true] {
            let hold = Hold()
            defer { hold.release() }
            mac.willCopy = { copier in
                copier.reads = { !isStopped && $0.lastPathComponent == "IMG_0004.CR3" ? EIO : 0 }
                copier.writes = { copy, source in copy.path.contains("/Pictures/") && source.lastPathComponent == "IMG_0002.CR3" ? ENOSPC : 0 }
                copier.afterFile = { if $0.lastPathComponent == "IMG_0005.CR3" { hold.pass() } }
            }
            becomeKey(controller)
            ready(controller)
            controller.importButton.performClick(nil)
            XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
            controller.tick()
            controller.showButton.performClick(nil)
            XCTAssertEqual(opened.popLast()?.map(\.path), there)
            if isStopped { controller.importButton.performClick(nil) }
            hold.release()
            ended(controller)
            XCTAssertEqual(controller.report?.places.map(\.isWhole), [false, false], "\(isStopped)")
            controller.showButton.performClick(nil)
            XCTAssertEqual(opened.popLast()?.map(\.path), there, "stopped: \(isStopped)")
            for place in [to!, disk] { try FileManager.default.removeItem(at: place.appendingPathComponent(day)) }
        }
    }

    /// What each disk needs is counted for itself, and together when one disk has both places, which is said as well.
    func testTheSpaceOfTwoPlaces() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"], size: 2_000_000)
        let (toml, disk) = try withBackup()
        try mac.setDisk("Backup", free: 1_000_000)
        let full = "Not enough space on Backup: 2 MB to copy, 1 MB free."
        let controller = try open(toml, status: full), note = try XCTUnwrap(controller.backupViews?.note)
        XCTAssertFalse(controller.importButton.isEnabled)
        try mac.setDisk(ImportMac.startupDisk, free: 500_000)
        becomeKey(controller)
        wait(controller, "Not enough space on Macintosh HD: 2 MB to copy, 500 KB free. " + full)
        XCTAssertTrue(note.isHidden)
        // Two partitions of one drive, then two volumes of one APFS container, which share what is free.
        try mac.setDisk(ImportMac.startupDisk, free: 5_000_000)
        try mac.setDisk("Backup", free: 3_000_000, drive: 1)
        becomeKey(controller)
        wait(controller, "1 file to copy, 2 MB. 5 MB free on Macintosh HD, 3 MB on Backup.")
        XCTAssertFalse(note.isHidden)
        XCTAssertEqual(note.stringValue, "This is the same disk as the photos: it helps against mistakes, not against a broken disk.")
        try mac.setDisk(ImportMac.startupDisk, free: 3_000_000, pool: "one")
        try mac.setDisk("Backup", free: 3_000_000, drive: 1, pool: "one")
        becomeKey(controller)
        wait(controller, "Not enough space on Macintosh HD and Backup: 4 MB to copy, 3 MB free.")
        XCTAssertFalse(note.isHidden)
        try mac.setDisk(ImportMac.startupDisk, free: 9_000_000, pool: "one")
        try mac.setDisk("Backup", free: 9_000_000, drive: 1, pool: "one")
        becomeKey(controller)
        ready(controller)
        finish(controller)
        XCTAssertEqual(copied(controller), "1 file copied to 2 places and checked", "one disk")
        // The note is about the places shown.
        mac.chosen = try mac.setDisk("Archive", free: 9_000_000).path
        controller.backupViews?.choose.performClick(nil)
        XCTAssertTrue(note.isHidden)
        wait(controller, "1 file to copy to Archive, 2 MB. 9 MB free on Macintosh HD, 9 MB on Archive.")
        XCTAssertTrue(note.isHidden)
        XCTAssertEqual(there(disk), ["2026-12-26/A.JPG"])
    }

    /// The card that the second place lies on is not ticked by itself, and what makes no second place is said.
    func testACardThatHoldsTheBackupIsNotTicked() throws {
        let card = try mac.put("SHUTTLE", ["DCIM/A.JPG", "Copies/B.JPG"])
        try mac.put("EOS_DIGITAL", ["DCIM/C.JPG"])
        let controller = try open("[import]\nto = \"\(to.path)\"\nbackup = \"\(card.path)/Copies\"\n")
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[ ] SHUTTLE   1 file, 2 KB", "[x] EOS_DIGITAL   1 file, 2 KB · all new"] },
                      "\(rows(controller))")
        controller.boxes[0].performClick(nil)
        wait(controller, "The second place is inside a folder the photos come from. Choose another folder, or untick it.")
        controller.boxes[0].performClick(nil)
        mac.chosen = to.path
        controller.backupViews?.choose.performClick(nil)
        wait(controller, "The second place is the same folder as To. Choose another folder, or untick it.")
        XCTAssertFalse(controller.importButton.isEnabled)
    }

    /// What is written into config.toml counts, also while a folder is typed; during an import from its end on.
    func testTheConfigsSecondPlaceShows() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let (toml, disk) = try withBackup(), controller = try open(), store = controller.model.store
        func load(_ toml: String) throws {
            try Data(toml.utf8).write(to: store.url)
            store.load()
        }
        XCTAssertTrue(controller.window?.makeFirstResponder(controller.folderField) == true)
        controller.folderField.currentEditor()?.string = "Kim"
        try load(toml)
        wait(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 2 TB on Backup.")
        XCTAssertEqual(controller.backupBox.state, .on)
        XCTAssertEqual(controller.backupViews?.path.stringValue, disk.path)
        XCTAssertEqual(controller.folderField.currentEditor()?.string, "Kim")
        controller.folderField.currentEditor()?.string = "{date}"
        controller.window?.makeFirstResponder(nil)
        ready(controller)
        let hold = Hold()
        defer { hold.release() }
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        try load("[import]\nto = \"\(to.path)\"\nbackup = \"\"\n")
        drainMainQueue()
        XCTAssertEqual(controller.backupBox.state, .on, "it is what is copied to")
        hold.release()
        ended(controller)
        waitToSay(controller, "Everything is there already.\nLast import, from EOS_DIGITAL to Macintosh HD and Backup: "
            + "1 file copied to 2 disks and checked in 1 s.")
        XCTAssertEqual(controller.backupBox.state, .off)
        XCTAssertTrue(controller.backupViews?.row.isHidden == true)
    }

    /// The second place is ticked or changed, or To or Folder is, and its disk needs a while to answer: what the window said of the
    /// places before is gone at once, also while somebody steps through photos in the viewer.
    func testNothingOldIsSaidOfAnotherPlace() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG", "DCIM/B.JPG"]), disk = try mac.setDisk("Backup", free: 2_000_000_000_000)
        let other = root.appendingPathComponent("Other", isDirectory: true), controller = try open()
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        finish(controller)
        let there = "[x] EOS_DIGITAL   2 files, 4 KB · nothing new", unknown = "[x] EOS_DIGITAL   2 files, 4 KB"
        let store = controller.model.store, toml = "[import]\nto = \"\(to.path)\"\n"
        func load(_ toml: String) throws {
            try Data(toml.utf8).write(to: store.url)
            store.load()
        }
        let changes: [(String, () throws -> Void)] = [
            ("2 files to copy to Backup, 4 KB. 500 GB free on Macintosh HD, 2 TB on Backup.", { controller.backupBox.performClick(nil) }),
            ("2 files to copy, 4 KB. 500 GB free on Macintosh HD.", { try self.button("Choose…", controller).performClick(nil) }),
            ("2 files to copy, 4 KB. 500 GB free on Macintosh HD.", { try self.type("Kim", controller) }),
            ("2 files to copy to Backup, 4 KB. 500 GB free on Macintosh HD, 2 TB on Backup.", { try load(toml + "backup = \"\(disk.path)\"\n") }),
        ]
        for (n, (new, change)) in changes.enumerated() {
            try load(toml)
            waitForRow(controller, there)
            for _ in 0..<2 { controller.boxes[0].performClick(nil) }
            wait(controller, "Everything is there already.")
            spin(0.4)  // (past the look of the timer that was set before)
            let hold = Hold()
            mac.willAsk = { _ in hold.pass() }
            mac.chosen = n == 1 ? other.path : disk.path
            isQuiet = n == 3
            try change()
            if n == 3 { XCTAssertTrue(spin(30) { controller.isDrawn }) }
            XCTAssertEqual(rows(controller), [unknown], "\(n)")
            XCTAssertTrue([" ", "Comparing with what is there…"].contains(controller.status.stringValue), "\(n): \(controller.status.stringValue)")
            isQuiet = true
            XCTAssertTrue(spin(30) { hold.isReached })
            mac.willAsk = { _ in }
            hold.release()
            wait(controller, new)
            XCTAssertEqual(rows(controller), [unknown + " · all new"])
            // (What the window writes into config.toml is there.)
            XCTAssertTrue(spin(30) {
                let config = store.config
                return config.importTo == (n == 1 ? other : self.to).path && config.importFolder == (n == 2 ? "Kim" : AppConfig().importFolder)
                    && config.importBackup == ([0, 3].contains(n) ? disk.path : "")
            })
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: disk.path), [])
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: card.path).count, 3)
        // Nor of a card that is ticked only now.
        try load(toml)
        waitForRow(controller, there)
        try mac.put("NIKON", ["DCIM/C.JPG"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 })
        ready(controller)
        controller.boxes[1].performClick(nil)
        wait(controller, "Everything is there already.")
        XCTAssertTrue(spin(30) { self.rows(controller) == [there, "[ ] NIKON   1 file, 2 KB"] }, "\(rows(controller))")
        let hold = Hold()
        defer { hold.release() }
        mac.willAsk = { _ in hold.pass() }
        controller.boxes[1].performClick(nil)
        XCTAssertEqual(controller.status.stringValue, " ")
        XCTAssertTrue(spin(30) { hold.isReached })
        XCTAssertTrue([" ", "Comparing with what is there…"].contains(controller.status.stringValue), controller.status.stringValue)
        mac.willAsk = { _ in }
        hold.release()
        wait(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD.")
    }

    /// The next card is put in after an import to two disks, as one does with one reader, or while the import runs: what is to be
    /// copied of it comes first, and what is said of the last import says what that was about. So it is when config.toml names
    /// another second place.
    func testTheNextCardComesFirst() throws {
        let first = try mac.put("EOS_A", ["DCIM/A.JPG", "DCIM/B.JPG"]), (toml, disk) = try withBackup(), controller = try open(toml)
        let end = "2 files copied to 2 disks and checked in 1 s.", past = "\nLast import, from EOS_A to Macintosh HD and Backup: " + end
        let free = "500 GB free on Macintosh HD, 2 TB on Backup."
        finish(controller)
        waitForRow(controller, "[x] EOS_A   2 files, 4 KB · nothing new")
        XCTAssertEqual(said(controller), end)
        mac.pull(first)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn })
        XCTAssertEqual(said(controller), end, "how it went stays")
        // (A card that comes in may be another one, also with this name and as many files.)
        mac.plug(first)
        waitToSay(controller, "Everything is there already." + past)
        mac.pull(first)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn })
        let second = try mac.put("EOS_B", ["DCIM/C.JPG", "DCIM/D.JPG", "DCIM/E.JPG"])
        waitToSay(controller, "3 files to copy, 6 KB. " + free + past)
        XCTAssertTrue(controller.importButton.isEnabled)
        controller.window?.close()
        controller.show()
        waitToSay(controller, "3 files to copy, 6 KB. " + free + past)
        // Another card of the first one's name, with as many files of the same sizes, while the window is closed: only the photos tell.
        mac.pull(second)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn })
        mac.plug(first)
        waitToSay(controller, "Everything is there already." + past)
        for name in ["A.JPG", "B.JPG"] { try mac.write(2_000, to: first.appendingPathComponent("DCIM/\(name)"), 60) }
        becomeKey(controller)
        ready(controller)
        finish(controller)
        waitForRow(controller, "[x] EOS_A   2 files, 4 KB · nothing new")
        XCTAssertEqual(said(controller), end)
        controller.window?.close()
        for name in ["A.JPG", "B.JPG"] { try mac.write(2_000, to: first.appendingPathComponent("DCIM/\(name)"), 120) }
        controller.show()
        waitToSay(controller, "2 files to copy, 4 KB. " + free + past)
        // One that is put in while the first is copied.
        let hold = Hold()
        defer { hold.release() }
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        mac.plug(second)
        hold.release()
        ended(controller)
        waitToSay(controller, "3 files to copy, 6 KB. " + free + past)
        XCTAssertEqual(rows(controller), ["[x] EOS_A   2 files, 4 KB · nothing new", "[x] EOS_B   3 files, 6 KB · all new"])
        mac.pull(second)
        // Another second place in config.toml, after an import and once it is gone.
        controller.boxes[0].performClick(nil)
        controller.boxes[0].performClick(nil)
        wait(controller, "Everything is there already.")
        try mac.write(2_000, to: first.appendingPathComponent("DCIM/F.JPG"))
        becomeKey(controller)
        ready(controller)
        finish(controller)
        waitForRow(controller, "[x] EOS_A   3 files, 6 KB · nothing new")
        let one = "1 file copied to 2 disks and checked in 1 s.", pastOne = "Last import, from EOS_A to Macintosh HD and Backup: " + one
        XCTAssertEqual(said(controller), one)
        // More on the card: nothing is said of it before the disks have answered.
        let more = first.appendingPathComponent("DCIM/G.JPG"), slow = Hold()
        defer { slow.release() }
        try mac.write(2_000, to: more)
        mac.willAsk = { _ in slow.pass() }
        becomeKey(controller)
        waitForRow(controller, "[x] EOS_A   4 files, 8 KB")
        XCTAssertTrue([pastOne, "Comparing with what is there…\n" + pastOne].contains(said(controller)), controller.status.stringValue)
        mac.willAsk = { _ in }
        slow.release()
        waitToSay(controller, "1 file to copy, 2 KB. " + free + "\n" + pastOne)
        try FileManager.default.removeItem(at: more)
        let other = try mac.setDisk("Other", free: 3_000_000_000_000), store = controller.model.store
        try Data("[import]\nto = \"\(to.path)\"\nbackup = \"\(other.path)\"\n".utf8).write(to: store.url)
        store.load()
        waitToSay(controller, "3 files to copy to Other, 6 KB. 500 GB free on Macintosh HD, 3 TB on Other.\n" + pastOne)
        XCTAssertEqual(there(disk).count, 7)
        XCTAssertEqual(there(other), [])
    }

    /// Another card of the same name that cannot be read: nobody may take it for the one that is on two disks. It comes while the
    /// window is closed, and so quickly after the first one that the window never saw it without a card.
    func testAnotherCardThatCannotBeRead() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"]), photos = card.appendingPathComponent("DCIM"), controller = try open(withBackup().toml)
        func lock(_ isLocked: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: isLocked ? 0 : 0o755], ofItemAtPath: photos.path)
        }
        defer { try? lock(false) }
        let end = "1 file copied to 2 disks and checked in 1 s.", past = "Last import, from EOS_DIGITAL to Macintosh HD and Backup: " + end
        for isClosed in [true, false] {
            finish(controller)
            waitForRow(controller, "[x] EOS_DIGITAL   1 file, 2 KB · nothing new")
            XCTAssertEqual(said(controller), end)
            let hold = Hold()
            defer { hold.release() }
            mac.willAsk = { _ in hold.pass() }
            if isClosed { controller.window?.close() } else {
                becomeKey(controller)
                XCTAssertTrue(spin(30) { hold.isReached })
                mac.pull(card)
            }
            try mac.write(2_000, to: photos.appendingPathComponent("A.JPG"), isClosed ? 60 : 120)
            try lock(true)
            if isClosed { controller.show() } else { mac.plug(card) }
            waitToSay(controller, past)
            XCTAssertTrue(rows(controller)[0].hasSuffix("Looking…"), "\(rows(controller))")
            hold.release()
            mac.willAsk = { _ in }
            waitForRow(controller, "[x] EOS_DIGITAL   ")
            XCTAssertEqual(said(controller), past)
            XCTAssertTrue(labels(controller).contains { $0.hasPrefix("Peekaboo cannot read this card.") }, "\(labels(controller))")
            try lock(false)
            becomeKey(controller)
            ready(controller)
            XCTAssertEqual(said(controller), "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 2 TB on Backup.\n" + past)
        }
    }

    /// The disk goes as the import begins, which is refused, and comes back: what can be done now comes first.
    func testARefusedImportThatCanBegin() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let (toml, disk) = try withBackup(), controller = try open(toml), away = root.appendingPathComponent("away")
        mac.willCopy = { _ in try? FileManager.default.moveItem(at: disk, to: away) }
        finish(controller)
        waitToSay(controller, Self.away)
        XCTAssertFalse(controller.importButton.isEnabled)
        mac.willCopy = { _ in }
        try FileManager.default.moveItem(at: away, to: disk)
        mac.plug(disk)
        waitToSay(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD, 2 TB on Backup.\n"
            + "Last import, from EOS_DIGITAL to Macintosh HD and Backup: Backup is not there. Its disk may not be connected.")
        finish(controller)
        XCTAssertEqual(copied(controller), "1 file copied to 2 disks and checked")
    }

    /// After an import, too little space is said as any other reason why Import is off: for the next card, and for what the disk that
    /// was full lacks.
    func testNoRoomIsSaidAfterAnImport() throws {
        let first = try mac.put("EOS_A", ["DCIM/A.JPG"]), (toml, _) = try withBackup()
        try mac.setDisk("Backup", free: 5_000_000)
        let controller = try open(toml)
        finish(controller)
        waitForRow(controller, "[x] EOS_A   1 file, 2 KB · nothing new")
        mac.pull(first)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn })
        try mac.put("EOS_B", (0..<8).map { "DCIM/B\($0).JPG" }, size: 1_000_000)
        let full = "Not enough space on Backup: 8 MB to copy, 5 MB free."
        waitToSay(controller, full + "\nLast import, from EOS_A to Macintosh HD and Backup: 1 file copied to 2 disks and checked in 1 s.")
        XCTAssertFalse(controller.importButton.isEnabled)
        // It has less room than it said, and is full in the middle.
        try mac.setDisk("Backup", free: 9_000_000)
        becomeKey(controller)
        ready(controller)
        mac.willCopy = { $0.writes = { copy, source in copy.path.contains("/Backup/") && source.lastPathComponent == "B3.JPG" ? ENOSPC : 0 } }
        try mac.setDisk("Backup", free: 8_500_000)
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { controller.isImporting })
        try mac.setDisk("Backup", free: 500_000)
        ended(controller)
        waitToSay(controller, "8 files copied to Macintosh HD and checked in 1 s. Not enough space on Backup: 5 MB to copy, 500 KB free.")
        XCTAssertFalse(controller.importButton.isEnabled)
        XCTAssertTrue(labels(controller).contains("Backup is full: 5 files are not on it."), "\(labels(controller))")
    }

    /// Tab goes through what was added to the window after it came up, with Keyboard Navigation on: AppKit made its round before.
    func testTheKeysReachWhatComesLater() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(withBackup().toml), all = [controller.boxes[0], controller.backupBox!, controller.backupViews!.choose]
        /// The controls after the folder field.
        func round() -> [NSView] {
            var views: [NSView] = [controller.folderField]
            while let next = views.last?.nextKeyView, !views.contains(next) { views.append(next) }
            return views
        }
        for view in all { XCTAssertTrue(round().contains(view), "\(view)") }
        try mac.put("NIKON", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 })
        for view in controller.boxes + all.dropFirst() { XCTAssertTrue(round().contains(view), "\(view)") }
        // A folder that is looked up when the window is closed already.
        let drone = root.appendingPathComponent("Drone"), hold = try holdLook()
        try mac.write(2_000, to: drone.appendingPathComponent("C.JPG"))
        controller.add(drone.path)
        XCTAssertTrue(spin(30) { controller.isDrawn })
        controller.window?.close()
        hold.release()
        XCTAssertTrue(spin(30) { controller.boxes.count == 3 || !controller.isDrawn }, "it is known")
        controller.show()
        XCTAssertTrue(spin(30) { controller.boxes.count == 3 && controller.isDrawn })
        for view in controller.boxes + all.dropFirst() { XCTAssertTrue(round().contains(view), "\(view)") }
    }

    /// A folder is asked for: a press on Import that has not begun is taken back, or it would copy to the places before.
    func testChoosingAPlaceTakesAPressBack() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open()
        for choose in [try button("Choose…", controller), controller.backupBox!] {
            let hold = try holdLook()
            controller.importButton.performClick(nil)
            XCTAssertTrue(controller.isBusy)
            choose.performClick(nil)  // (nothing is chosen)
            XCTAssertFalse(controller.isBusy, choose.title)
            hold.release()
            ready(controller)
        }
        XCTAssertNil(controller.report)
        XCTAssertEqual(there(), [])
    }

    // MARK: What was imported before

    /// The card `EOS_DIGITAL` with three photos, all of them imported, and the first two trashed since; the window is closed.
    private func putCulledCard(_ toml: String? = nil) throws -> URL {
        mac.record = ImportRecord(root.appendingPathComponent("imported"))
        let card = try mac.put("EOS_DIGITAL", (1...3).map { "DCIM/IMG_000\($0).JPG" }), controller = try open(toml)
        XCTAssertNil(controller.anywayButton, "made when it is needed")
        finish(controller)
        for n in 1...2 { try FileManager.default.removeItem(at: to.appendingPathComponent("2026-12-26/IMG_000\(n).JPG")) }
        controller.window?.close()
        return card
    }

    /// What is said of the first two photos of that card, before an import and at its end.
    private static let two = "2 files were imported into Pictures before, but are not found in Pictures/2026-12-26, the only folder looked into"
    private static let twoLeft = "2 files were imported into Pictures before, but were not found in Pictures/2026-12-26, the only folder looked "
        + "into, and were not copied again."

    /// A card with nothing but photos that To has or had: nothing says that they are there. Import Anyway copies them, once.
    func testImportedBeforeCanBeCopiedAgain() throws {
        _ = try putCulledCard()
        let controller = try open(status: Self.two + ": Import Anyway copies them there.")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   3 files, 6 KB · 2 imported before, not found"])
        XCTAssertEqual(controller.boxes[0].accessibilityLabel(), "EOS_DIGITAL, 3 files, 6 KB · 2 imported before, not found")
        XCTAssertFalse(controller.importButton.isEnabled)
        let anyway = try XCTUnwrap(controller.anywayButton)
        XCTAssertEqual([anyway.title, anyway.keyEquivalent], ["Import Anyway", ""])
        XCTAssertFalse(anyway.isHidden)
        XCTAssertEqual([anyway.toolTip, anyway.accessibilityHelp()],
                       Array(repeating: "Also copies the files that were imported into Pictures before", count: 2))
        XCTAssertTrue(controller.window?.defaultButtonCell === controller.importButton.cell)
        let hold = Hold()
        defer { hold.release() }
        mac.willCopy = { $0.beforeNaming = { _ in hold.pass() } }
        anyway.performClick(nil)
        XCTAssertTrue(anyway.isHidden)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isImporting && controller.isDrawn })
        XCTAssertTrue(anyway.isHidden)
        anyway.performClick(nil)  // (a hidden button does nothing twice)
        XCTAssertFalse(controller.mayQuit())
        XCTAssertEqual(mac.questions.last?.information, "2 of 2 files are not copied yet. Import Anyway goes on where this one stopped.")
        hold.release()
        ended(controller)
        waitToSay(controller, "2 files copied and checked in 1 s.")
        XCTAssertEqual(there(), (1...3).map { "2026-12-26/IMG_000\($0).JPG" })
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · nothing new")
        XCTAssertTrue(anyway.isHidden)
        // Nothing of it is on for the next import.
        try FileManager.default.removeItem(at: to.appendingPathComponent("2026-12-26/IMG_0003.JPG"))
        becomeKey(controller)
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · 1 imported before, not found")
        let one = "1 file was imported into Pictures before, but is not found in Pictures/2026-12-26, the only folder looked into: Import "
            + "Anyway copies it there."
        waitToSay(controller, one + "\nLast import, from EOS_DIGITAL to Pictures: 2 files copied and checked in 1 s.")
        controller.importButton.performClick(nil)
        folderReturn(controller)
        XCTAssertTrue(spin(30) { !controller.isBusy && controller.isDrawn })
        XCTAssertEqual(there().count, 2)
        waitToSay(controller, one)
    }

    /// Return in the folder field, which presses Import.
    private func folderReturn(_ controller: ImportWindowController) {
        controller.folderField.sendAction(controller.folderField.action, to: controller.folderField.target)
    }

    /// New photos come from a card that has others from before: both are said, before and at the end, also once another card is in.
    func testNewPhotosBesideThoseOfBefore() throws {
        let card = try putCulledCard()
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0004.JPG"), 4)
        let controller = try open(status: "1 file to copy, 2 KB. 500 GB free on Macintosh HD. " + Self.two
            + ": Import Anyway copies them there too.")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   4 files, 8 KB · 1 new · 2 imported before, not found"])
        finish(controller)
        let first = "1 file copied and checked in 1 s. " + Self.twoLeft
        waitToSay(controller, first + " Import Anyway copies them there.")
        XCTAssertEqual(there(), ["2026-12-26/IMG_0003.JPG", "2026-12-26/IMG_0004.JPG"])
        XCTAssertEqual(ImportWindowController.toast(try XCTUnwrap(controller.report), key: "⇧⌘I"),
                       "1 file imported and checked; 2 imported before were not found in Pictures/2026-12-26")
        try mac.put("SECOND", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { self.said(controller).hasSuffix("\nLast import, from EOS_DIGITAL to Pictures: " + first) }, said(controller))
        XCTAssertTrue(said(controller).hasPrefix("1 file to copy, "), said(controller))
        // The second card's photo comes too, as it is new.
        try XCTUnwrap(controller.anywayButton).performClick(nil)
        ended(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        XCTAssertEqual(there().count, 5)
    }

    /// The disk has room for what is new and not for the rest: Import is on, Import Anyway is not, and why is said.
    func testNoRoomForThoseOfBefore() throws {
        let card = try putCulledCard()
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0004.JPG"), 4)
        try mac.setDisk(ImportMac.startupDisk, free: 5_000)
        let text = "1 file to copy, 2 KB. 5 KB free on Macintosh HD. \(Self.two). There is not enough space to copy them there too."
        let controller = try open(status: text)
        XCTAssertTrue(controller.importButton.isEnabled)
        XCTAssertNotEqual(controller.anywayButton?.isHidden, false)
        // The disk fills up after the window said that there is room: Import Anyway begins nothing, and what Import would do is said.
        try mac.setDisk(ImportMac.startupDisk, free: 500_000_000_000)
        becomeKey(controller)
        XCTAssertTrue(spin(30) { controller.anywayButton?.isHidden == false })
        try mac.setDisk(ImportMac.startupDisk, free: 5_000)
        controller.anywayButton?.performClick(nil)
        wait(controller, text)
        XCTAssertFalse(controller.isBusy)
        XCTAssertTrue(controller.importButton.isEnabled)
        XCTAssertEqual(there(), ["2026-12-26/IMG_0003.JPG"])
        // Import takes the room, and what it left out is no longer offered: why is said at the end as well.
        try mac.setDisk(ImportMac.startupDisk, free: 500_000_000_000)
        mac.willCopy = { [mac] in $0.afterFile = { _ in _ = try? mac?.setDisk(ImportMac.startupDisk, free: 5_000) } }
        finish(controller)
        waitToSay(controller, "1 file copied and checked in 1 s. \(Self.twoLeft) There is not enough space to copy them there.")
        XCTAssertEqual(controller.anywayButton?.isHidden, true)
    }

    /// Stopped, and the disk has no room for the rest by now: each thing is said once.
    func testStoppedAndThenFull() throws {
        let card = try putCulledCard()
        for n in 4...6 { try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_000\(n).JPG"), Double(n)) }
        let controller = try open()
        mac.willCopy = { [mac] copier in
            copier.afterFile = { [unowned copier] _ in
                _ = try? mac?.setDisk(ImportMac.startupDisk, free: 1_000)
                copier.stop()
            }
        }
        finish(controller)
        waitToSay(controller, "Stopped: 1 of 3 files copied and checked. Import goes on where it stopped. \(Self.twoLeft) Not enough space on "
            + "Macintosh HD: 8 KB to copy, 1 KB free.")
    }

    /// Folder is another one now, and every photo is where it was: nobody is told that they are gone.
    func testAnotherFolderSaysWhereItLooked() throws {
        mac.record = ImportRecord(root.appendingPathComponent("imported"))
        try mac.put("EOS_DIGITAL", (1...3).map { "DCIM/IMG_000\($0).JPG" })
        let controller = try open()
        finish(controller)
        try type("Kim and Lee", controller)
        waitToSay(controller, "3 files were imported into Pictures before, but are not found in Pictures/Kim and Lee, the only folder looked into: "
            + "Import Anyway copies them there.")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   3 files, 6 KB · 3 imported before, not found"])
    }

    /// Photos that come back to To after an import, from the Trash: what its end says of them stays true.
    func testPhotosPutBackAfterTheImport() throws {
        let card = try putCulledCard(), photo = to.appendingPathComponent("2026-12-26/IMG_0001.JPG")
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0004.JPG"), 4)
        let controller = try open(), end = "1 file copied and checked in 1 s. " + Self.twoLeft
        finish(controller)
        waitToSay(controller, end + " Import Anyway copies them there.")
        try FileManager.default.copyItem(at: card.appendingPathComponent("DCIM/IMG_0001.JPG"), to: photo)
        becomeKey(controller)
        waitToSay(controller, end + " Import Anyway copies 1 file there.")
        try FileManager.default.copyItem(at: card.appendingPathComponent("DCIM/IMG_0002.JPG"),
                                         to: to.appendingPathComponent("2026-12-26/IMG_0002.JPG"))
        becomeKey(controller)
        waitToSay(controller, end)
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   4 files, 8 KB · nothing new"])
    }

    /// A press on Import Anyway is taken back while it still compares, in every way there is: what it would have copied never stands in the
    /// window as what Import does.
    func testImportAnywayIsTakenBack() throws {
        let card = try putCulledCard(), asks = OSAllocatedUnfairLock(initialState: 0)
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0004.JPG"), 4)
        let controller = try open(), text = said(controller), row = rows(controller), choose = try button("Choose…", controller)
        let anyway = try XCTUnwrap(controller.anywayButton), nowhere = root.appendingPathComponent("nowhere").path
        for (name, back) in [("Stop", { controller.importButton.performClick(nil) }), ("Choose…", { choose.performClick(nil) }),
                             ("Add Folder…", { controller.add(nowhere) })] as [(String, () -> Void)] {
            let hold = Hold()
            defer { hold.release() }
            asks.withLock { $0 = 0 }
            mac.willAsk = { _ in
                asks.withLock { $0 += 1 }
                hold.pass()
            }
            anyway.performClick(nil)
            XCTAssertTrue(spin(30) { hold.isReached }, name)
            back()
            XCTAssertFalse(controller.isBusy, name)
            hold.release()
            XCTAssertTrue(spin(30) { asks.withLock { $0 } > 1 }, "\(name): nobody asks what Import would copy")
            XCTAssertTrue(spin(30) { controller.isDrawn && !anyway.isHidden && controller.importButton.isEnabled }, name)
            XCTAssertEqual(said(controller), text, name)
            XCTAssertEqual(rows(controller), row, name)
        }
        finish(controller)
        XCTAssertEqual(copied(controller), "1 file copied and checked")
        XCTAssertEqual(there(), ["2026-12-26/IMG_0003.JPG", "2026-12-26/IMG_0004.JPG"])
    }

    /// What Import Anyway did not come to is new alone, once the photos of before are there again: Import goes on then, and so say the
    /// window and the question of a quit.
    func testImportGoesOnAfterImportAnyway() throws {
        let card = try putCulledCard(), holds = [Hold(), Hold()]
        defer { holds.forEach { $0.release() } }
        for n in 4...5 { try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_000\(n).JPG"), Double(n)) }
        let controller = try open(), files = ["IMG_0001.JPG", "IMG_0002.JPG"]
        mac.willCopy = { $0.afterFile = { file in files.firstIndex(of: file.lastPathComponent).map { holds[$0].pass() } } }
        controller.anywayButton?.performClick(nil)
        for (hold, text) in zip(holds, ["3 of 4 files are not copied yet. Import Anyway goes on where this one stopped.",
                                        "2 of 4 files are not copied yet. The next import goes on where this one stopped."]) {
            XCTAssertTrue(spin(30) { hold.isReached })
            XCTAssertFalse(controller.mayQuit())
            XCTAssertEqual(mac.questions.last?.information, text)
            if hold === holds[1] { controller.importButton.performClick(nil) }
            hold.release()
        }
        ended(controller)
        waitForRow(controller, "[x] EOS_DIGITAL   5 files, 10 KB · 2 new")
        XCTAssertEqual(said(controller), "Stopped: 2 of 4 files copied and checked. Import goes on where it stopped.")
        XCTAssertEqual(controller.anywayButton?.isHidden, true)
        finish(controller)
        XCTAssertEqual(copied(controller), "2 files copied and checked")
        XCTAssertEqual(there().count, 5)
    }

    /// Stopped with a second place, the end stays: a photo that both lack is one, and nothing is new.
    func testImportAnywayStoppedWithASecondPlace() throws {
        _ = try putCulledCard()
        let controller = try open(withBackup().toml)
        mac.willCopy = { copier in copier.afterFile = { [unowned copier] _ in copier.stop() } }
        controller.anywayButton?.performClick(nil)
        ended(controller)
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · 1 new · 1 imported before, not found")
        XCTAssertEqual(said(controller), "Stopped: 1 of 3 files copied and checked. Import Anyway goes on where it stopped.")
    }

    /// To is away as Import Anyway begins, and comes back: that it is not there is no longer said beside a button that works.
    func testARefusedImportAnywayThatCanBegin() throws {
        _ = try putCulledCard()
        let controller = try open(status: Self.two + ": Import Anyway copies them there."), away = root.appendingPathComponent("away")
        mac.willCopy = { [to] _ in try? FileManager.default.moveItem(at: to!, to: away) }
        controller.anywayButton?.performClick(nil)
        let gone = "Pictures is not there. Its disk may not be connected."
        waitToSay(controller, gone)
        XCTAssertEqual(controller.anywayButton?.isHidden, true)
        mac.willCopy = { _ in }
        try FileManager.default.moveItem(at: away, to: to)
        becomeKey(controller)
        waitToSay(controller, Self.two + ": Import Anyway copies them there.\nLast import, from EOS_DIGITAL to Pictures: " + gone)
        XCTAssertEqual(controller.anywayButton?.isHidden, false)
    }

    /// Another card comes in while Import Anyway still compares: it brings what is new on that one, and not what nobody asked for.
    func testACardThatComesDuringImportAnyway() throws {
        let nikon = try mac.put("NIKON", (5...6).map { "DCIM/IMG_000\($0).JPG" })
        _ = try putCulledCard()
        try FileManager.default.removeItem(at: to.appendingPathComponent("2026-12-26/IMG_0005.JPG"))
        try mac.write(2_000, to: nikon.appendingPathComponent("DCIM/IMG_0007.JPG"), 7)
        mac.pull(nikon)
        let controller = try open(status: Self.two + ": Import Anyway copies them there."), hold = Hold()
        defer { hold.release() }
        mac.willAsk = { _ in hold.pass() }
        controller.anywayButton?.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        mac.plug(nikon)
        drainMainQueue()  // it is heard of
        hold.release()
        ended(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        XCTAssertEqual(there(), [1, 2, 3, 6, 7].map { "2026-12-26/IMG_000\($0).JPG" })
        XCTAssertEqual(controller.report?.before, 1)
    }

    /// The card is taken out while Import Anyway still compares, and one of its name comes: that may be any card.
    func testAnotherCardOfTheNameDuringImportAnyway() throws {
        let card = try putCulledCard(), controller = try open(status: Self.two + ": Import Anyway copies them there."), hold = Hold()
        defer { hold.release() }
        mac.willAsk = { _ in hold.pass() }
        controller.anywayButton?.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        mac.pull(card)
        mac.plug(card)
        drainMainQueue()
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isBusy && controller.isDrawn && controller.anywayButton?.isHidden == false }, said(controller))
        XCTAssertNil(controller.report)
        XCTAssertEqual(there(), ["2026-12-26/IMG_0003.JPG"])
    }

    /// A folder is added while the card is read for what was imported before, seconds for a full one: it does not wait for that. What was
    /// read of a card stays known until that card goes.
    func testAnAddedFolderDoesNotWaitForTheCard() throws {
        let card = try putCulledCard(), first = Hold(), second = Hold(), holds = ["IMG_0001.JPG": first, "IMG_0002.JPG": second]
        defer { holds.values.forEach { $0.release() } }
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0002.JPG"))  // another photo by all that the list tells
        let reads = OSAllocatedUnfairLock(initialState: [String]()), drone = root.appendingPathComponent("Drone")
        try mac.write(2_000, to: drone.appendingPathComponent("A.JPG"))
        mac.record?.willRead = { file in
            reads.withLock { $0.append(file.lastPathComponent) }
            holds[file.lastPathComponent]?.pass()
        }
        let controller = try open(status: Self.two + ": Import Anyway copies them there.")
        XCTAssertTrue(spin(30) { first.isReached })
        controller.add(drone.path)
        first.release()
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_DIGITAL   3 files, 6 KB · 2 imported before, not found",
                                                           "[x] Drone   1 file, 2 KB · all new"] }, "\(rows(controller))")
        // One that is not there changes nothing, and what it interrupted goes on.
        XCTAssertTrue(spin(30) { second.isReached })
        controller.add(root.appendingPathComponent("nowhere").path)
        second.release()
        XCTAssertTrue(spin(30) { self.rows(controller).first == "[x] EOS_DIGITAL   3 files, 6 KB · 1 new · 1 imported before, not found" },
                      "\(rows(controller))")
        try mac.put("NIKON", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 3 && controller.importButton.isEnabled }, "\(rows(controller))")
        finish(controller)
        XCTAssertEqual(copied(controller), "3 files copied and checked")
        XCTAssertEqual(reads.withLock { $0 }, ["IMG_0001.JPG", "IMG_0002.JPG"], "once")
        mac.pull(card)
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 })
        mac.plug(card)
        XCTAssertTrue(spin(30) { reads.withLock { $0 } == ["IMG_0001.JPG", "IMG_0002.JPG", "IMG_0001.JPG"] }, "\(reads.withLock { $0 })")
    }

    /// A folder that was added is on a drive. Once that went, another one of its name may come, with other photos at the same paths.
    func testAnAddedFolderOnADriveThatComesBack() throws {
        mac.record = ImportRecord(root.appendingPathComponent("imported"))
        let drive = try mac.setDisk("SSD", free: 1_000_000_000), photos = drive.appendingPathComponent("Card 1")
        for n in 1...3 { try mac.write(2_000, to: photos.appendingPathComponent("IMG_000\(n).JPG"), Double(n)) }
        let controller = try open(status: " "), reads = OSAllocatedUnfairLock(initialState: 0)
        controller.add(photos.path)
        ready(controller)
        finish(controller)
        for n in 1...2 { try FileManager.default.removeItem(at: to.appendingPathComponent("2026-12-26/IMG_000\(n).JPG")) }
        mac.record?.willRead = { _ in reads.withLock { $0 += 1 } }
        becomeKey(controller)
        XCTAssertTrue(spin(30) { reads.withLock { $0 } == 2 && self.rows(controller) == ["[x] Card 1   3 files, 6 KB · 2 imported before, not found"] },
                      "\(rows(controller))")
        mac.pull(drive)
        try mac.write(2_000, to: photos.appendingPathComponent("IMG_0001.JPG"), 1)  // another photo by all that the list tells
        mac.plug(drive)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] Card 1   3 files, 6 KB · 1 new · 1 imported before, not found"] },
                      "\(rows(controller))")
        XCTAssertEqual(reads.withLock { $0 }, 4)
    }

    /// What was imported before is said before the card is read for it, which can take seconds; what turns out to be another photo is
    /// new then, and Import does not begin with less.
    func testTheFirstAnswerDoesNotWaitForTheCard() throws {
        let card = try putCulledCard(), hold = Hold()
        defer { hold.release() }
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0001.JPG"))  // another photo by all that the list tells
        mac.record?.willRead = { if $0.lastPathComponent == "IMG_0001.JPG" { hold.pass() } }
        let controller = try open(status: Self.two + ": Import Anyway copies them there.")
        XCTAssertTrue(spin(30) { hold.isReached })
        XCTAssertFalse(controller.importButton.isEnabled)
        hold.release()
        ready(controller)
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   3 files, 6 KB · 1 new · 1 imported before, not found"])
        finish(controller)
        XCTAssertEqual(there(), ["2026-12-26/IMG_0001.JPG", "2026-12-26/IMG_0003.JPG"])
    }

    /// Import pressed on that first answer does not copy by it: another photo of a known name would stay on the card.
    func testImportWaitsUntilTheCardIsRead() throws {
        let card = try putCulledCard(), hold = Hold()
        defer { hold.release() }
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0002.JPG"))
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_0004.JPG"), 4)
        mac.record?.willRead = { if $0.lastPathComponent == "IMG_0001.JPG" { hold.pass() } }
        let controller = try open()
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   4 files, 8 KB · 1 new · 2 imported before, not found"])
        XCTAssertTrue(spin(30) { hold.isReached })
        controller.importButton.performClick(nil)
        hold.release()
        ended(controller)
        XCTAssertEqual(copied(controller), "2 files copied and checked")
        XCTAssertEqual(there(), (2...4).map { "2026-12-26/IMG_000\($0).JPG" })
    }

    /// A second place that is new gets what To holds and what was culled from it; To gets nothing, and Show Photos shows the other.
    func testANewSecondPlaceGetsThemAll() throws {
        _ = try putCulledCard()
        let (toml, disk) = try withBackup(), controller = try open(toml), day = "2026-12-26"
        XCTAssertEqual(controller.status.stringValue, "3 files to copy to Backup, 6 KB. 500 GB free on Macintosh HD, 2 TB on Backup. "
            + Self.two + ": Import Anyway copies them there too.")
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   3 files, 6 KB · 1 new · 2 imported before, not found"])
        let hold = Hold()
        defer { hold.release() }
        try FileManager.default.removeItem(at: to.appendingPathComponent(day))
        becomeKey(controller)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_DIGITAL   3 files, 6 KB · 3 imported before, not found"] }, "\(rows(controller))")
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        controller.tick()
        controller.showButton.performClick(nil)
        XCTAssertEqual(opened.popLast()?.map(\.path), [disk.path + "/" + day])
        hold.release()
        ended(controller)
        XCTAssertEqual(said(controller).components(separatedBy: ". ")[0], "3 files copied to Backup and checked in 1 s")
        controller.showButton.performClick(nil)
        XCTAssertEqual(opened.popLast()?.map(\.path), [disk.path + "/" + day])
        XCTAssertEqual(there(disk).count, 3)
        XCTAssertEqual(there(), [])
    }

    // MARK: Ejecting a card

    /// Press the button of the `n`th row, once it is on.
    private func eject(_ n: Int, _ controller: ImportWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { controller.ejectButtons.count > n && controller.ejectButtons[n]?.isEnabled == true }, "\(rows(controller))",
                      line: line)
        controller.ejectButtons[n]?.performClick(nil)
    }

    /// The row of a card that may be taken out says what of it is only there, and stays where it was until another card comes.
    func testACardIsEjected() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG", "DCIM/B.JPG"])
        try mac.put("NIKON", ["DCIM/C.JPG"])
        try mac.write(2_000, to: root.appendingPathComponent("Drone/D.JPG"))
        let controller = try open(), hold = Hold()
        defer { hold.release() }
        controller.add(root.appendingPathComponent("Drone").path)
        wait(controller, "4 files to copy, 8 KB. 500 GB free on Macintosh HD.")
        XCTAssertEqual(controller.ejectButtons.map { $0?.accessibilityLabel() }, ["Eject EOS_DIGITAL", "Eject NIKON", nil])
        XCTAssertEqual(controller.ejectButtons.map { $0?.toolTip }, ["Eject EOS_DIGITAL", "Eject NIKON", nil])
        mac.willEject = { _ in hold.pass() }
        eject(0, controller)
        XCTAssertEqual(rows(controller)[0], "[x] EOS_DIGITAL   Ejecting…")
        XCTAssertFalse(controller.boxes[0].isEnabled || controller.ejectButtons[0]!.isEnabled)
        XCTAssertTrue(spin(30) { hold.isReached })
        wait(controller, "2 files to copy, 4 KB. 500 GB free on Macintosh HD.")
        XCTAssertEqual(rows(controller)[0], "[x] EOS_DIGITAL   Ejecting…")
        hold.release()
        XCTAssertTrue(spin(30) { self.rows(controller) == ["EOS_DIGITAL   2 files not copied | can be taken out now",
                                                           "[x] NIKON   1 file, 2 KB · all new", "[x] Drone   1 file, 2 KB · all new"] },
                      "\(rows(controller))")
        XCTAssertTrue(controller.ejectButtons[0]!.isHidden)
        ready(controller)
        XCTAssertEqual(controller.status.stringValue, "2 files to copy, 4 KB. 500 GB free on Macintosh HD.")
        XCTAssertEqual(mac.ejects, ["EOS_DIGITAL"])
        XCTAssertEqual(toasts, [], "the window says it")
        // A look for cards that finds none new changes nothing; the next card takes its place, also one of the same name.
        mac.center.post(name: NSWorkspace.didUnmountNotification, object: nil)
        spin(0.1)
        XCTAssertEqual(controller.boxes.count, 3)
        try mac.put("EOS_DIGITAL", ["DCIM/E.JPG"])
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] NIKON   1 file, 2 KB · all new", "[x] EOS_DIGITAL   3 files, 6 KB · all new",
                                                           "[x] Drone   1 file, 2 KB · all new"] }, "\(rows(controller))")
        XCTAssertTrue(controller.ejectButtons[1]!.isEnabled)
    }

    /// Whatever is known of the photos of a card is in what its row says once it may be taken out, and no more than that. What the
    /// window said of the last import stays.
    func testWhatIsSaidOfAnEjectedCard() throws {
        func eject(_ controller: ImportWindowController, _ said: String, line: UInt = #line) {
            self.eject(0, controller, line: line)
            XCTAssertTrue(spin(30) { self.rows(controller) == ["EOS_DIGITAL   \(said) | can be taken out now"] }, "\(rows(controller))", line: line)
        }
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG", "DCIM/B.JPG", "DCIM/C.JPG"]), controller = try open()
        mac.willCopy = { copier in copier.afterFile = { _ in copier.stop() } }
        finish(controller)
        mac.willCopy = { _ in }
        ready(controller)
        let stopped = "Stopped: 1 of 3 files copied and checked. Import goes on where it stopped."
        XCTAssertEqual(controller.status.stringValue, stopped)
        eject(controller, "2 of 3 files not copied")
        XCTAssertEqual(controller.status.stringValue, stopped)
        mac.plug(card)
        ready(controller)
        finish(controller)
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · nothing new")
        let all = said(controller)
        XCTAssertEqual(all, "2 files copied and checked in 1 s.")
        eject(controller, "nothing new")
        spin(0.1)
        XCTAssertEqual(said(controller), all, "how it went stays")
        // Nothing reads as if all of a card were copied that was not compared.
        mac.plug(card)
        waitToSay(controller, "Everything is there already.\nLast import, from EOS_DIGITAL to Pictures: 2 files copied and checked in 1 s.")
        controller.boxes[0].performClick(nil)
        waitForRow(controller, "[ ] EOS_DIGITAL   3 files, 6 KB")
        eject(controller, "3 files, not compared")
        wait(controller, " ")
        // One that nobody has looked into yet.
        let hold = Hold()
        defer { hold.release() }
        mac.plug(card)
        waitForRow(controller, "[x] EOS_DIGITAL   3 files, 6 KB · nothing new")
        mac.willAsk = { _ in hold.pass() }
        becomeKey(controller)
        XCTAssertTrue(spin(30) { hold.isReached })
        controller.window?.close()
        controller.show()
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   Looking…"])
        self.eject(0, controller)
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   Ejecting…"])
        mac.willAsk = { _ in }
        hold.release()
        waitForRow(controller, "EOS_DIGITAL   not looked at | can be taken out now")
    }

    /// Everything is there, but for what is on the card that is ejected: the window does not say it of that one.
    func testEverythingIsThereIsNotSaidOfAnEjectedCard() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open()
        finish(controller)
        try mac.put("NIKON", ["DCIM/B.JPG"])
        ready(controller)
        controller.boxes[0].performClick(nil)
        controller.boxes[0].performClick(nil)
        wait(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD.")
        eject(1, controller)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_DIGITAL   1 file, 2 KB · nothing new",
                                                           "NIKON   1 file not copied | can be taken out now"] }, "\(rows(controller))")
        wait(controller, "Everything that is ticked is there already.")
    }

    /// While photos are copied: a card that they come from stays until the last of its own is checked and has its name; then it may
    /// go, though the import goes on with the others. So may a card that the import is not about.
    func testACardIsEjectedDuringAnImport() throws {
        try mac.put("EOS_A", ["DCIM/A.JPG", "DCIM/B.JPG"])
        try mac.put("EOS_B", ["DCIM/C.JPG"])
        try mac.put("EOS_C", ["DCIM/1/D.JPG", "DCIM/2/E.JPG"])
        let controller = try open(), holds = ["A.JPG": Hold(), "C.JPG": Hold()]
        defer { holds.values.forEach { $0.release() } }
        controller.boxes[2].performClick(nil)
        XCTAssertTrue(spin(30) { controller.status.stringValue.hasPrefix("3 files to copy") }, controller.status.stringValue)
        mac.willCopy = { $0.afterFile = { holds[$0.lastPathComponent]?.pass() } }
        // (The one that is not ticked is listed last, while photos are copied already. First its listing from before has to end.)
        let queue: DispatchQueue = try XCTUnwrap(property(controller, "queue"))
        queue.sync {}
        let listing = Hold(), listed = OSAllocatedUnfairLock(initialState: 0)
        ImportSource.names = { folder, names in
            if folder.path.contains("/EOS_C") {
                listed.withLock { $0 += 1 }
                listing.pass()
            }
            return names
        }
        defer {
            ImportSource.names = nil
            listing.release()
        }
        func enabled() -> [Bool] { controller.ejectButtons.map { $0!.isEnabled } }
        controller.importButton.performClick(nil)
        XCTAssertEqual(enabled(), [false, false, true])
        XCTAssertTrue(spin(30) { holds["A.JPG"]!.isReached && controller.isDrawn })
        controller.tick()
        XCTAssertEqual(enabled(), [false, false, true])
        XCTAssertEqual(controller.ejectButtons.map { $0?.toolTip }, ["Photos are copied from EOS_A", "Photos are copied from EOS_B", "Eject EOS_C"])
        XCTAssertEqual(controller.ejectButtons[0]?.accessibilityLabel(), "Eject EOS_A")
        XCTAssertTrue(spin(30) { listing.isReached })
        eject(2, controller)
        XCTAssertEqual(rows(controller)[2], "[ ] EOS_C   Ejecting…")
        listing.release()
        XCTAssertTrue(spin(30) { self.rows(controller)[2] == "EOS_C   2 files, not compared | can be taken out now" }, "\(rows(controller))")
        XCTAssertEqual(listed.withLock { $0 }, 1, "its listing went on")
        holds["A.JPG"]!.release()
        XCTAssertTrue(spin(30) { holds["C.JPG"]!.isReached })
        controller.tick()
        XCTAssertEqual(enabled(), [true, false, false])
        XCTAssertEqual(rows(controller)[...1], ["[x] EOS_A   2 files, 4 KB · 2 copied and checked", "[x] EOS_B   1 file, 2 KB · all new"])
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0] == "EOS_A   2 copied and checked | can be taken out now" }, "\(rows(controller))")
        // Another card with its name comes meanwhile: nothing is said of that one, and it is looked at after the import.
        try mac.put("EOS_A", ["DCIM/E.JPG"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 1 && controller.isDrawn })
        XCTAssertTrue(controller.isImporting)
        holds["C.JPG"]!.release()
        ended(controller)
        XCTAssertEqual(controller.report?.copied, 3)
        XCTAssertEqual(controller.report?.isAllWell, true)
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 && controller.importButton.isEnabled }, "\(rows(controller))")
        XCTAssertEqual(mac.ejects, ["EOS_C", "EOS_A"])
    }

    /// A file of a card could not be copied, or not even be looked up: the button waits for the end of the import, which says so.
    func testACardWithAFileThatFailedWaitsForTheReport() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG", "DCIM/B.JPG"]), hold = Hold()
        try mac.put("EOS_D", ["DCIM/D.JPG"])
        try mac.put("EOS_B", ["DCIM/C.JPG"])
        ImportSource.names = { folder, names in names + (folder.path.contains("/EOS_D") ? ["LOST.JPG"] : []) }
        defer {
            ImportSource.names = nil
            hold.release()
        }
        let controller = try open()
        mac.willCopy = {
            try? FileManager.default.removeItem(at: card.appendingPathComponent("DCIM/B.JPG"))
            $0.afterFile = { if $0.lastPathComponent == "C.JPG" { hold.pass() } }
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        controller.tick()
        XCTAssertEqual(controller.ejectButtons.map { $0!.isEnabled }, [false, false, false])
        XCTAssertFalse(rows(controller)[0].contains("copied and checked"), "\(rows(controller))")
        hold.release()
        ended(controller)
        XCTAssertTrue(controller.ejectButtons.allSatisfy { $0!.isEnabled })
    }

    /// The two slots of a camera, the second one a backup of the first: the same photos on both cards.
    private func putPair() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG", "DCIM/B.JPG"]), other = mac.mounts.appendingPathComponent("EOS_B", isDirectory: true)
        try FileManager.default.copyItem(at: card, to: other)
        mac.plug(other)
    }

    /// The photos of a card come from another one that has them too. Nothing of them is anywhere else: of neither card is it said that
    /// nothing is new, not before Import is pressed either.
    func testACardWithTheSamePhotosAsAnother() throws {
        try putPair()
        let controller = try open()
        XCTAssertEqual(controller.status.stringValue, "2 files to copy, 4 KB. 500 GB free on Macintosh HD.")
        XCTAssertEqual(rows(controller), ["[x] EOS_A   2 files, 4 KB · all new", "[x] EOS_B   2 files, 4 KB · all new, also on EOS_A"])
        eject(1, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[1] == "EOS_B   2 files not copied, also on EOS_A | can be taken out now" },
                      "\(rows(controller))")
        // Some of them, with one of its own.
        let card = mac.mounts.appendingPathComponent("EOS_B", isDirectory: true)
        try mac.write(2_000, to: card.appendingPathComponent("DCIM/C.JPG"))
        mac.plug(card)
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] EOS_B   3 files, 6 KB · all new, 2 of them also on EOS_A" }, "\(rows(controller))")
        // From three cards, and folders.
        try FileManager.default.copyItem(at: card.appendingPathComponent("DCIM"), to: root.appendingPathComponent("Copy"))
        controller.add(root.appendingPathComponent("Copy").path)
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] Copy   3 files, 6 KB · all new, also on 2 other cards" }, "\(rows(controller))")
        controller.boxes[0].performClick(nil)
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] Copy   3 files, 6 KB · all new, also on EOS_B" }, "\(rows(controller))")
        controller.boxes[2].performClick(nil)
        ready(controller)
        eject(1, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[1] == "EOS_B   3 files not copied | can be taken out now" }, "\(rows(controller))")
        // Once they are there, nothing is new on either.
        mac.plug(card)
        XCTAssertTrue(spin(30) { controller.isDrawn && self.rows(controller).contains { $0.hasPrefix("[x] EOS_B") } })
        controller.boxes[0].performClick(nil)
        ready(controller)
        finish(controller)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_A   2 files, 4 KB · nothing new", "[x] EOS_B   3 files, 6 KB · nothing new",
                                                           "[ ] Copy   3 files, 6 KB"] }, "\(rows(controller))")
    }

    /// While they are copied, the other card stays in until all of them are checked: a file that cannot be read from the first is only
    /// there.
    func testACardWithTheSamePhotosDuringAnImport() throws {
        try putPair()
        try mac.put("EOS_C", ["DCIM/C.JPG"])
        let controller = try open(), holds = ["A.JPG": Hold(), "C.JPG": Hold()]
        defer { holds.values.forEach { $0.release() } }
        mac.willCopy = { $0.afterFile = { holds[$0.lastPathComponent]?.pass() } }
        func enabled() -> [Bool] { controller.ejectButtons.map { $0!.isEnabled } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { holds["A.JPG"]!.isReached && controller.isDrawn })
        controller.tick()
        XCTAssertEqual(enabled(), [false, false, false])
        XCTAssertEqual(rows(controller)[1], "[x] EOS_B   2 files, 4 KB · all new, also on EOS_A")
        XCTAssertEqual(controller.ejectButtons.map { $0?.toolTip },
                       ["Photos are copied from EOS_A", "The same photos are copied from EOS_A", "Photos are copied from EOS_C"])
        holds["A.JPG"]!.release()
        XCTAssertTrue(spin(30) { holds["C.JPG"]!.isReached })
        controller.tick()
        XCTAssertEqual(enabled(), [true, true, false])
        XCTAssertEqual(rows(controller)[...1], ["[x] EOS_A   2 files, 4 KB · 2 copied and checked",
                                                "[x] EOS_B   2 files, 4 KB · 2 copied and checked from EOS_A"])
        eject(1, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[1] == "EOS_B   2 copied and checked from EOS_A | can be taken out now" }, "\(rows(controller))")
        holds["C.JPG"]!.release()
        ended(controller)
        // The first one has a bad file; the second one has its own too, which is there long before.
        controller.window?.close()
        for path in there() { try FileManager.default.removeItem(at: to.appendingPathComponent(path)) }
        let other = mac.mounts.appendingPathComponent("EOS_B", isDirectory: true), last = Hold()
        defer { last.release() }
        try mac.write(2_000, to: other.appendingPathComponent("DCIM/D.JPG"))
        mac.plug(other)
        controller.show()
        ready(controller)
        mac.willCopy = {
            $0.reads = { $0.path.hasSuffix("/EOS_A/DCIM/B.JPG") ? EIO : 0 }
            $0.afterFile = { if $0.lastPathComponent == "C.JPG" { last.pass() } }
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { last.isReached && controller.isDrawn })
        controller.tick()
        XCTAssertEqual(enabled(), [false, false, false], "\(rows(controller))")
        last.release()
        ended(controller)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_A   2 files, 4 KB · 1 new", "[x] EOS_C   1 file, 2 KB · nothing new",
                                                           "[x] EOS_B   3 files, 6 KB · 1 new, also on EOS_A"] }, "\(rows(controller))")
    }

    /// The first card is through while the second one is copied. It is taken out without the button, and the next one, which was never
    /// imported and has the camera's name too, is put in: nothing of the first is said of that one, and no button is on for it, also when
    /// the window was closed meanwhile, or macOS did not tell of it.
    func testTheNextCardDuringAnImport() throws {
        for (n, (closes, tells)) in [(false, true), (true, true), (true, false)].enumerated() {
            let what = "\(n)", card = try mac.put("EOS_DIGITAL", ["DCIM/\(n)A.JPG", "DCIM/\(n)B.JPG"]), hold = Hold()
            let nikon = try mac.put("NIKON", ["DCIM/\(n)N.JPG"])
            defer { hold.release() }
            let controller = try open()
            mac.willCopy = { $0.reads = { if $0.path.contains("NIKON") { hold.pass() }; return 0 } }
            controller.importButton.performClick(nil)
            XCTAssertTrue(spin(30) { controller.tick(); return hold.isReached && controller.ejectButtons[0]?.isEnabled == true }, what)
            if closes { controller.window?.close() }
            mac.tells = tells
            mac.pull(card)
            if !closes {
                XCTAssertTrue(spin(30) { self.rows(controller)[0] == "[x] EOS_DIGITAL   taken out · 2 copied and checked" }, "\(rows(controller))")
                XCTAssertTrue(controller.ejectButtons[0]!.isHidden)
                controller.ejectButtons[0]!.performClick(nil)
                XCTAssertEqual(mac.ejects, [])
            }
            try FileManager.default.removeItem(at: card)
            try mac.put("EOS_DIGITAL", (1...5).map { "DCIM/\(n)NEW_\($0).JPG" })
            let left = ["[x] NIKON   1 file, 2 KB · all new"]
            if closes, tells {
                // It is right at once.
                XCTAssertTrue(spin(30) { (self.property(controller, "rows") as [Any]?)?.count == 1 }, what)
                controller.show()
                XCTAssertEqual(rows(controller), left)
            } else if closes { controller.show() }
            XCTAssertTrue(spin(30) { controller.isDrawn && self.rows(controller) == left }, "\(what) \(rows(controller))")
            hold.release()
            mac.tells = true
            XCTAssertTrue(spin(30) { !controller.isBusy })
            waitToSay(controller, "5 files to copy, 10 KB. 500 GB free on Macintosh HD.\n"
                + "Last import, from EOS_DIGITAL, NIKON to Pictures: 3 files copied and checked in 1 s.")
            XCTAssertEqual(rows(controller), ["[x] NIKON   1 file, 2 KB · nothing new", "[x] EOS_DIGITAL   5 files, 10 KB · all new"])
            controller.window?.close()
            for volume in [card, nikon] {
                mac.pull(volume)
                try FileManager.default.removeItem(at: volume)
            }
            mac.willCopy = { _ in }
        }
    }

    /// One that is still copied is only taken out; so is one that the import is not about, and a folder on it, which is looked at again
    /// when it is back.
    func testACardThatIsTakenOutDuringAnImport() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG"]), other = try mac.put("EOS_B", ["DCIM/B.JPG", "More/C.JPG"])
        let controller = try open(), hold = Hold()
        defer { hold.release() }
        controller.add(other.appendingPathComponent("More").path)
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] More   1 file, 2 KB · all new" }, "\(rows(controller))")
        controller.boxes[1].performClick(nil)
        controller.boxes[2].performClick(nil)
        ready(controller)
        mac.willCopy = { $0.reads = { _ in hold.pass(); return 0 } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached && controller.isDrawn })
        XCTAssertEqual(controller.ejectButtons.map { $0?.isEnabled }, [false, true, nil])
        mac.pull(card)
        mac.pull(other)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_A   taken out", "[ ] EOS_B   taken out", "[ ] More   taken out"] }, "\(rows(controller))")
        mac.plug(other)
        XCTAssertTrue(spin(30) { controller.isDrawn && self.rows(controller) == ["[ ] More   taken out"] }, "\(rows(controller))")
        hold.release()
        ended(controller)
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_B   1 file, 2 KB · all new", "[ ] More   1 file, 2 KB"] }, "\(rows(controller))")
    }

    /// Between the look for cards and the first file nobody has said that another card is in.
    func testAnotherCardJustBeforeTheImport() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG"]), hold = Hold(), copying = Hold()
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        defer { [hold, copying].forEach { $0.release() } }
        let controller = try open()
        controller.boxes[0].performClick(nil)
        ready(controller)
        mac.willAsk = { _ in hold.pass() }
        mac.willCopy = { $0.reads = { _ in copying.pass(); return 0 } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        mac.tells = false
        mac.pull(card)
        mac.plug(card)
        hold.release()
        XCTAssertTrue(spin(30) { copying.isReached && controller.isDrawn && self.rows(controller) == ["[x] EOS_B   1 file, 2 KB · all new"] },
                      "\(rows(controller))")
    }

    /// Eject is pressed while a card is still read. It is pulled, and the next one, of the same name, is put in: that one is not ejected.
    func testTheNextCardIsNotEjected() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"]), controller = try open(), hold = Hold()
        defer {
            ImportSource.names = nil
            hold.release()
        }
        ImportSource.names = { _, names in
            hold.pass()
            return names
        }
        becomeKey(controller)
        XCTAssertTrue(spin(30) { hold.isReached })
        eject(0, controller)
        mac.pull(card)
        try FileManager.default.removeItem(at: card)
        try mac.put("EOS_DIGITAL", ["DCIM/B.JPG", "DCIM/C.JPG"])
        ImportSource.names = nil
        hold.release()
        waitForRow(controller, "[x] EOS_DIGITAL   2 files, 4 KB · all new")
        XCTAssertEqual(left, [], "nor does the viewer leave its photos")
        XCTAssertEqual(mac.ejects, [])
    }

    /// The card is in use, and before the next try another one, of the same name, is at its place: that one is not ejected.
    func testTheNextCardIsNotEjectedByTheNextTry() {
        let card = mac.mounts.appendingPathComponent("EOS_DIGITAL", isDirectory: true)
        let asked = OSAllocatedUnfairLock(initialState: 0), ejects = OSAllocatedUnfairLock(initialState: 0)
        var hooks = mac.hooks
        hooks.volumes = { [.init(url: card, isReadOnly: false, isLocal: true, owner: getuid())] }
        // (It is the same card before the first try and after it.)
        hooks.disk = { _ in
            let n = asked.withLock { $0 += 1; return $0 }
            return DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "EOS_DIGITAL", isEjectable: true, media: [n <= 2 ? 1 : 2])
        }
        let end = CardEjector(volumes: [card], media: [1], hooks: hooks) { _ in
            ejects.withLock { $0 += 1 }
            throw ImportMac.isBusy
        }.run()
        XCTAssertEqual(ejects.withLock { $0 }, 1)
        XCTAssertEqual(end, .gone)
    }

    /// Import Anyway was pressed for the first card, and the second one, which has photos of before too, came in while it was still
    /// compared: these are not copied, and its row says so, also once it is ejected.
    func testWhatIsSaidOfACardThatCameDuringImportAnyway() throws {
        mac.record = ImportRecord(root.appendingPathComponent("imported"))
        let other = try mac.put("EOS_B", ["DCIM/B1.JPG", "DCIM/B2.JPG"])
        try mac.put("EOS_A", ["DCIM/A1.JPG"])
        let controller = try open()
        finish(controller)
        for name in there() where name.hasSuffix("JPG") { try FileManager.default.removeItem(at: to.appendingPathComponent(name)) }
        mac.pull(other)
        try mac.write(2_000, to: other.appendingPathComponent("DCIM/B3.JPG"))
        XCTAssertTrue(spin(30) { controller.boxes.count == 1 })
        becomeKey(controller)
        XCTAssertTrue(spin(30) { controller.anywayButton?.isHidden == false && controller.isDrawn }, "\(rows(controller))")
        let hold = Hold(), read = Hold()
        defer { [hold, read].forEach { $0.release() } }
        mac.willAsk = { _ in hold.pass() }
        mac.willCopy = {
            $0.lane = { $0.name == "EOS_A" ? 0 : 1 }
            $0.reads = { if $0.path.contains("EOS_A") { read.pass() }; return 0 }
        }
        controller.anywayButton!.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        mac.plug(other)
        drainMainQueue()
        hold.release()
        let row = "[x] EOS_B   3 files, 6 KB · 1 copied and checked · 2 imported before, not found"
        XCTAssertTrue(spin(30) { controller.tick(); return self.rows(controller).contains(row) }, "\(rows(controller))")
        let n = try XCTUnwrap(controller.boxes.firstIndex { $0.title.hasPrefix("EOS_B") })
        eject(n, controller)
        XCTAssertTrue(spin(30) {
            self.rows(controller)[n] == "EOS_B   1 copied and checked · 2 imported before, not found | can be taken out now"
        }, "\(rows(controller))")
        read.release()
        ended(controller)
        XCTAssertEqual(there().filter { $0.hasSuffix("JPG") }.count, 2)
    }

    /// While macOS ejects a card no import begins that reads it through a link, or that copies onto it: To was chosen there meanwhile.
    /// The folder that leads there was listed anew before it was known what is ejected.
    func testNoImportBeginsWithACardThatIsBeingEjected() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG"]), link = root.appendingPathComponent("Link")
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: card)
        let controller = try open(), hold = Hold(), asked = Hold()
        defer { [hold, asked].forEach { $0.release() } }
        controller.add(link.path + "/DCIM")
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] DCIM   1 file, 2 KB · all new, also on EOS_A" }, "\(rows(controller))")
        mac.willEject = { _ in
            hold.pass()
            throw ImportMac.isBusy
        }
        ready(controller)
        mac.willDescribe = { _ in asked.pass() }
        eject(0, controller)
        XCTAssertTrue(spin(30) { asked.isReached })
        XCTAssertTrue(spin(30) { self.rows(controller).last == "[x] DCIM   1 file, 2 KB · all new" }, "\(rows(controller))")
        asked.release()
        XCTAssertTrue(spin(30) { hold.isReached && self.labels(controller).contains("It is on EOS_A, which is being ejected") }, "\(labels(controller))")
        wait(controller, "1 file to copy, 2 KB. 500 GB free on Macintosh HD.")
        // To, and the second place.
        try choose(card.path, controller)
        wait(controller, "EOS_A is being ejected. Choose another folder.")
        XCTAssertFalse(controller.importButton.isEnabled)
        controller.importButton.performClick(nil)
        try choose(link.path, controller)
        wait(controller, "Link is on EOS_A, which is being ejected. Choose another folder.")
        try choose(to.path, controller)
        ready(controller)
        mac.chosen = link.path + "/DCIM"
        controller.backupBox.performClick(nil)
        wait(controller, "DCIM is on EOS_A, which is being ejected. Choose another folder, or untick it.")
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == link.path + "/DCIM" })
        XCTAssertFalse(controller.isBusy)
        // It stays after all: then both are what they were.
        controller.backupBox.performClick(nil)
        hold.release()
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] EOS_A   1 file, 2 KB · all new", "[x] EOS_B   1 file, 2 KB · all new",
                                                           "[x] DCIM   1 file, 2 KB · all new, also on EOS_A"] }, "\(rows(controller))")
        wait(controller, "2 files to copy, 4 KB. 500 GB free on Macintosh HD.")
        finish(controller)
        XCTAssertEqual(controller.report?.copied, 2)
    }

    /// macOS has unmounted the card and says that something went wrong all the same: the row stays, with that, and what is known of the
    /// photos. It does not say that all is well.
    func testACardThatIsUnmountedWithAnError() throws {
        let card = try mac.put("EOS_A", ["DCIM/A.JPG"]), controller = try open()
        mac.isStillIn = true
        mac.willEject = { [mac] in
            mac!.pull($0)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The disk couldn’t be ejected."])
        }
        let note = "EOS_A is not mounted any more, but macOS reported: The disk couldn’t be ejected."
        eject(0, controller)
        waitForRow(controller, "EOS_A   1 file not copied")
        XCTAssertTrue(labels(controller).contains(note), "\(labels(controller))")
        XCTAssertEqual(toasts, [])
        // The window was closed meanwhile.
        mac.plug(card)
        ready(controller)
        eject(0, controller)
        controller.window?.close()
        XCTAssertTrue(spin(30) { self.toasts == [note] }, "\(toasts)")
    }

    /// Another volume of a card is mounted while photos are copied: the button is for both then. A press before that is known says so, and
    /// the next one ejects them.
    func testAVolumeThatComesDuringAnImport() throws {
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        let controller = try open(), copying = Hold()
        defer { copying.release() }
        controller.boxes[0].performClick(nil)
        ready(controller)
        mac.willCopy = { $0.reads = { _ in copying.pass(); return 0 } }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { copying.isReached && controller.isDrawn })
        mac.partners = ["DATA": "EOS_A"]
        let data = mac.mounts.appendingPathComponent("DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        mac.tells = false
        mac.plug(data)
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains(
            "EOS_A could not be ejected: DATA on it was mounted meanwhile. Eject it again to eject EOS_A and DATA.") }, "\(labels(controller))")
        XCTAssertTrue(spin(30) { controller.ejectButtons[0]?.toolTip == "Eject EOS_A and DATA" }, controller.ejectButtons[0]?.toolTip ?? "")
        XCTAssertEqual(mac.ejects, [])
        mac.tells = true
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0] == "EOS_A   1 file, not compared | can be taken out now" }, "\(rows(controller))")
        XCTAssertTrue(controller.isImporting)
        XCTAssertEqual(mac.ejects, ["EOS_A"])
    }

    /// What photos go to is not ejected: To, the second place, on whatever of the card's volumes, and also when only the disk knows it.
    func testWhatPhotosGoToIsNotEjected() throws {
        let shuttle = try mac.put("SHUTTLE", ["DCIM/A.JPG"]), data = mac.mounts.appendingPathComponent("DATA", isDirectory: true)
        mac.partners = ["DATA": "SHUTTLE"]
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        mac.plug(data)
        let controller = try open("[import]\nto = \"\(to.path)\"\nbackup = \"\(data.path)\"\n")
        XCTAssertEqual(controller.ejectButtons.map { $0?.accessibilityLabel() }, ["Eject SHUTTLE and DATA"])
        XCTAssertEqual(controller.ejectButtons[0]?.toolTip, "Photos are copied to SHUTTLE and DATA")
        XCTAssertFalse(controller.ejectButtons[0]!.isEnabled)
        controller.backupBox.performClick(nil)
        XCTAssertTrue(controller.ejectButtons[0]!.isEnabled)
        XCTAssertTrue(spin(30) { controller.model.config.importBackup == "" })
        // To leads there through a link: nobody knows before the disk is asked.
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: shuttle)
        try choose(link.path, controller)
        XCTAssertTrue(controller.ejectButtons[0]!.isEnabled)
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains("SHUTTLE and DATA could not be ejected: photos are copied to it.") },
                      "\(labels(controller))")
        XCTAssertEqual(mac.ejects, [])
        // Both go together.
        try choose(to.path, controller)
        XCTAssertTrue(spin(30) { controller.isDrawn && self.rows(controller) == ["[x] SHUTTLE   1 file, 2 KB · all new"] }, "\(rows(controller))")
        eject(0, controller)
        waitForRow(controller, "SHUTTLE   1 file not copied | can be taken out now")
        XCTAssertEqual(mac.ejects, ["SHUTTLE"])
        XCTAssertEqual(mac.hooks.volumes(), [])
    }

    /// What macOS cannot eject has no button, nor has a folder that was added; and nothing has one where nothing can be ejected.
    func testWhatCannotBeEjectedHasNoButton() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        mac.fixed = ["EOS_DIGITAL"]
        let controller = try open()
        XCTAssertEqual(controller.ejectButtons, [nil])
        mac.fixed = []
        mac.willEject = nil
        controller.window?.close()
        controller.show()
        ready(controller)
        XCTAssertEqual(controller.ejectButtons, [nil])
        // A volume that came to the card since: the button did not name it.
        mac.willEject = { _ in }
        controller.window?.close()
        controller.show()
        XCTAssertTrue(spin(30) { controller.ejectButtons.first??.isEnabled == true })
        ready(controller)
        mac.partners = ["DATA": "EOS_DIGITAL"]
        let hold = Hold()
        defer { hold.release() }
        mac.willDescribe = { _ in hold.pass() }
        let data = mac.mounts.appendingPathComponent("DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        mac.plug(data)
        XCTAssertTrue(spin(30) { hold.isReached })
        eject(0, controller)
        mac.willDescribe = { _ in }
        hold.release()
        XCTAssertTrue(spin(30) { self.labels(controller).contains(
            "EOS_DIGITAL could not be ejected: DATA on it was mounted meanwhile. Eject it again to eject EOS_DIGITAL and DATA.") },
                      "\(labels(controller))")
        XCTAssertEqual(mac.ejects, [])
        XCTAssertTrue(spin(30) { controller.ejectButtons.first??.accessibilityLabel() == "Eject EOS_DIGITAL and DATA" })
    }

    /// No test's process, whatever its hooks are, comes to the one that ejects.
    func testAHeadlessWindowCannotEject() throws {
        XCTAssertNil(ImportWindowController.Hooks.live.ejector())
        XCTAssertNil(ImportWindowController.Hooks().ejector())
        let delegate = AppDelegate()
        delegate.presentation = .headless
        XCTAssertNil(delegate.importHooks.ejector())
    }

    /// Another app reads the card: it is tried again, then the row says so, and all is as it was. The next press may work.
    func testACardInUseSaysSo() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(), there = "[x] EOS_DIGITAL   1 file, 2 KB · all new", note = "EOS_DIGITAL could not be ejected: it is in use."
        mac.willEject = { _ in throw ImportMac.isBusy }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains(note) }, "\(labels(controller))")
        XCTAssertEqual(mac.ejects.count, 3)
        waitForRow(controller, there)
        XCTAssertEqual(controller.boxes[0].accessibilityLabel(), "EOS_DIGITAL, 1 file, 2 KB · all new, " + note)
        ready(controller)
        mac.willEject = { _ in throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: "Not permitted."]) }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains("EOS_DIGITAL could not be ejected: Not permitted.") }, "\(labels(controller))")
        XCTAssertEqual(mac.ejects.count, 4)
        ready(controller)
        finish(controller)
        XCTAssertEqual(there.isEmpty, false)
        XCTAssertEqual(controller.report?.copied, 1)
        waitForRow(controller, "[x] EOS_DIGITAL   1 file, 2 KB · nothing new")
        mac.willEject = { _ in }
        eject(0, controller)
        waitForRow(controller, "EOS_DIGITAL   nothing new | can be taken out now")
        XCTAssertFalse(labels(controller).contains { $0.contains("could not") })
    }

    /// It is pulled out while macOS ejects it, and another one is put in: nothing says that it may be taken out, and that one stays.
    func testACardThatIsPulledWhileItIsEjected() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"]), controller = try open()
        mac.willEject = { [mac] volume in
            mac!.pull(volume)
            throw ImportMac.isBusy
        }
        eject(0, controller)
        XCTAssertTrue(spin(30) { controller.boxes.isEmpty && controller.isDrawn }, "\(rows(controller))")
        XCTAssertEqual(mac.ejects.count, 1)
        mac.plug(card)
        ready(controller)
        mac.willEject = { [mac] volume in
            mac!.pull(volume)
            mac!.plug(volume)
            throw ImportMac.isBusy
        }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.mac.ejects.count == 2 && self.rows(controller) == ["[x] EOS_DIGITAL   1 file, 2 KB · all new"] },
                      "\(rows(controller))")
        ready(controller)
        XCTAssertEqual(mac.ejects.count, 2, "the other card")
    }

    /// Another app has a file open on the other volume of the card: its own is gone, and nothing says that it may be taken out.
    func testACardOfWhichAVolumeStays() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"]), data = mac.mounts.appendingPathComponent("DATA", isDirectory: true)
        mac.partners = ["DATA": "EOS_DIGITAL"]
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        mac.plug(data)
        let controller = try open()
        mac.willEject = { [mac] _ in
            if mac!.hooks.volumes().contains(where: { $0.url == card }) { mac!.pull(card) }
            throw ImportMac.isBusy
        }
        eject(0, controller)
        waitForRow(controller, "EOS_DIGITAL   1 file not copied")
        XCTAssertTrue(labels(controller).contains("Leave it in: DATA on it could not be ejected: it is in use."), "\(labels(controller))")
        XCTAssertEqual(mac.ejects, ["EOS_DIGITAL", "DATA", "DATA"])
    }

    /// macOS may never answer: the row says to leave it in, the other card is imported, the window closes and Peekaboo may quit.
    /// Whatever comes of it is said by the viewer then.
    func testADiskServiceThatDoesNotAnswer() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        try mac.put("NIKON", ["DCIM/B.JPG"])
        let controller = try open(), hold = Hold()
        defer { hold.release() }
        mac.willEject = { _ in hold.pass() }
        controller.ejectPatience = 0
        eject(0, controller)
        XCTAssertTrue(spin(30) { hold.isReached && self.labels(controller).contains { $0.hasPrefix("It is not ejected yet. Leave it in") } },
                      "\(labels(controller))")
        ready(controller)
        finish(controller)
        XCTAssertEqual(there(), ["2026-12-26/B.JPG"])
        controller.window?.close()
        XCTAssertTrue(controller.mayQuit())
        controller.show()
        XCTAssertTrue(spin(30) { self.rows(controller).first == "[x] EOS_DIGITAL   Ejecting…" }, "\(rows(controller))")
        controller.window?.close()
        hold.release()
        XCTAssertTrue(spin(30) { self.toasts == ["EOS_DIGITAL can be taken out now · 1 file not copied"] }, "\(toasts)")
        controller.show()
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] NIKON   1 file, 2 KB · nothing new"] }, "\(rows(controller))")
        // And that it did not work.
        mac.willEject = { _ in throw ImportMac.isBusy }
        eject(0, controller)
        controller.window?.close()
        XCTAssertTrue(spin(30) { self.toasts.last == "NIKON could not be ejected: it is in use." }, "\(toasts)")
    }

    /// 64 KB of each photo are read for what was imported before: ejecting ends that, and nothing more is read.
    func testEjectingEndsTheReading() throws {
        let card = try putCulledCard(), hold = Hold(), reads = OSAllocatedUnfairLock(initialState: 0)
        defer { hold.release() }
        for n in 1...2 { try mac.write(2_000, to: card.appendingPathComponent("DCIM/IMG_000\(n).JPG")) }  // other photos by all that the list tells
        mac.record?.willRead = { _ in
            reads.withLock { $0 += 1 }
            hold.pass()
        }
        let controller = try open(status: Self.two + ": Import Anyway copies them there.")
        XCTAssertTrue(spin(30) { hold.isReached })
        eject(0, controller)
        spin(0.1)
        XCTAssertEqual(mac.ejects, [], "it is read")
        hold.release()
        waitForRow(controller, "EOS_DIGITAL   2 imported before, not found | can be taken out now")
        XCTAssertEqual(reads.withLock { $0 }, 1)
        wait(controller, " ")
    }

    /// The window lists the cards that are not ticked while photos are copied, one after another. One that never answers holds up the
    /// eject of no other card, but its own.
    func testAnEjectWaitsForNoOtherCard() throws {
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        try mac.put("EOS_C", ["DCIM/C.JPG"])
        let controller = try open(), copying = Hold(), listing = Hold()
        defer {
            ImportSource.names = nil
            [copying, listing].forEach { $0.release() }
        }
        controller.boxes[2].performClick(nil)
        XCTAssertTrue(spin(30) { controller.status.stringValue.hasPrefix("2 files to copy") }, controller.status.stringValue)
        mac.willCopy = {
            $0.lane = { $0.name == "EOS_A" ? 0 : 1 }
            $0.reads = { if $0.lastPathComponent == "B.JPG" { copying.pass() }; return 0 }
        }
        let queue: DispatchQueue = try XCTUnwrap(property(controller, "queue"))
        queue.sync {}  // its listing from before has to end first
        ImportSource.names = { folder, names in
            if folder.path.contains("/EOS_C") { listing.pass() }
            return names
        }
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) {
            controller.tick()
            return copying.isReached && listing.isReached && controller.isDrawn && controller.ejectButtons[0]?.isEnabled == true
        }, "\(rows(controller))")
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0] == "EOS_A   1 copied and checked | can be taken out now" }, "\(rows(controller))")
        eject(2, controller)
        spin(0.1)
        XCTAssertEqual(mac.ejects, ["EOS_A"], "EOS_C is read")
        listing.release()
        XCTAssertTrue(spin(30) { self.rows(controller)[2].hasSuffix("| can be taken out now") }, "\(rows(controller))")
        XCTAssertEqual(mac.ejects, ["EOS_A", "EOS_C"])
        copying.release()
        XCTAssertTrue(spin(30) { !controller.isBusy })
    }

    /// What is in was asked before the card was ejected, and the answer comes after: its row still says that it may be taken out.
    func testALateLookDoesNotTakeTheRowOfAnEjectedCard() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        try mac.put("NIKON", ["DCIM/B.JPG"])
        let controller = try open(), hold = Hold(), asked = OSAllocatedUnfairLock(initialState: 0)
        defer { hold.release() }
        mac.willDescribe = { _ in if asked.withLock({ $0 += 1; return $0 }) == 1 { hold.pass() } }  // the look, not who asks later
        mac.center.post(name: NSWorkspace.didMountNotification, object: nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        eject(0, controller)
        let row = "EOS_DIGITAL   1 file not copied | can be taken out now"
        XCTAssertTrue(spin(30) { self.rows(controller)[0] == row }, "\(rows(controller))")
        hold.release()
        let queue: DispatchQueue = try XCTUnwrap(property(controller, "queue"))
        for _ in 0..<3 {
            // (What the queue does may wait for the main thread.)
            var isThrough = false
            queue.async { DispatchQueue.main.async { isThrough = true } }
            XCTAssertTrue(spin(30) { isThrough })
            XCTAssertEqual(rows(controller)[0], row)
        }
        XCTAssertEqual(rows(controller).count, 2)
    }

    /// A card with photos that can be shown, the viewer and the import window, open.
    private func openBoth(_ names: [String] = ["IMG_0001.JPG", "IMG_0002.JPG", "IMG_0003.JPG"]) throws
        -> (card: URL, viewer: ViewerWindowController, controller: ImportWindowController) {
        let delegate = try launch(), card = mac.mounts.appendingPathComponent("EOS_DIGITAL", isDirectory: true)
        try FileManager.default.createDirectory(at: card.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        for (n, name) in names.enumerated() {
            writeImage(card.appendingPathComponent("DCIM/" + name), width: 90, height: 60, gray: 0.1 * CGFloat(n + 1))
        }
        mac.plug(card)
        delegate.showImport()
        let controller = try XCTUnwrap(delegate.importer)
        ready(controller)
        return (card, try XCTUnwrap(property(delegate, "viewer")), controller)
    }

    private func shows(_ viewer: ViewerWindowController, _ name: String, of files: Int, line: UInt = #line) {
        XCTAssertTrue(spin(30) {
            viewer.pipeline.files.count == files && viewer.displayedFile?.name == name && !viewer.isListingPendingForTests
        }, "\(viewer.pipeline.files.map(\.name)) \(viewer.displayedFile?.name ?? "")", line: line)
    }

    /// The viewer shows a photo of the card: it lets go of it before macOS is asked, says what goes on, and is back on that photo when
    /// the card stays. Its window does not come to the front.
    func testTheViewerLeavesACardThatIsEjected() throws {
        let (card, viewer, controller) = try openBoth()
        viewer.open([card.appendingPathComponent("DCIM/IMG_0002.JPG")])
        shows(viewer, "IMG_0002.JPG", of: 3)
        viewer.window?.orderOut(nil)
        let hold = Hold(), says = OSAllocatedUnfairLock(initialState: [String]())
        defer { hold.release() }
        mac.willEject = { _ in
            hold.pass()
            throw ImportMac.isBusy
        }
        eject(0, controller)
        XCTAssertTrue(spin(30) { hold.isReached })
        XCTAssertEqual(viewer.pipeline.files, [])
        XCTAssertNil(viewer.displayedFile)
        XCTAssertEqual(hudMessage(viewer), "“EOS_DIGITAL” is being ejected")
        hold.release()
        XCTAssertTrue(spin(30) { self.labels(controller).contains("EOS_DIGITAL could not be ejected: it is in use.") }, "\(labels(controller))")
        shows(viewer, "IMG_0002.JPG", of: 3)
        XCTAssertFalse(viewer.window!.isVisible, "it came to the front")
        XCTAssertNil(hudMessage(viewer))
        mac.willEject = { _ in says.withLock { $0.append("asked") } }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.hudMessage(viewer) == "“EOS_DIGITAL” was ejected\nDrop images here or press ⌘O" }, hudMessage(viewer) ?? "")
        XCTAssertEqual(viewer.pipeline.files, [])
        XCTAssertNil(toastText(viewer), "nothing is said to be deleted")
        XCTAssertEqual(says.withLock { $0 }, ["asked"])
        // It is in again, and photos of it are opened as ever. Pulled out, it was not ejected.
        mac.plug(card)
        viewer.open([card.appendingPathComponent("DCIM", isDirectory: true)])
        shows(viewer, "IMG_0001.JPG", of: 3)
        mac.willEject = { [mac] in
            mac!.pull($0)
            throw ImportMac.isBusy
        }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.hudMessage(viewer)?.hasPrefix("Drop images or a folder here") == true }, hudMessage(viewer) ?? "")
    }

    /// Photos of the card are browsed with others: those stay, and the photo on screen when it is one of them. Something else that is
    /// opened while macOS ejects the card stays too, whatever comes of it.
    func testTheViewerKeepsWhatIsNotOnTheCard() throws {
        let (card, viewer, controller) = try openBoth(), other = root.appendingPathComponent("Other", isDirectory: true)
        writeSequence(2, in: other, width: 90, height: 60)
        viewer.open([card.appendingPathComponent("DCIM", isDirectory: true), other])
        shows(viewer, "IMG_0001.JPG", of: 5)
        for _ in 0..<4 { viewer.perform(.next) }
        shows(viewer, "img01.jpg", of: 5)
        let hold = Hold()
        defer { hold.release() }
        mac.willEject = { _ in
            hold.pass()
            throw ImportMac.isBusy
        }
        eject(0, controller)
        XCTAssertTrue(spin(30) { hold.isReached })
        shows(viewer, "img01.jpg", of: 2)
        hold.release()
        shows(viewer, "img01.jpg", of: 5)
        // Not when something else was opened.
        let second = Hold()
        defer { second.release() }
        mac.willEject = { _ in
            second.pass()
            throw ImportMac.isBusy
        }
        ready(controller)
        eject(0, controller)
        XCTAssertTrue(spin(30) { second.isReached })
        viewer.open([other])
        shows(viewer, "img00.jpg", of: 2)
        second.release()
        XCTAssertTrue(spin(30) { controller.ejectButtons[0]!.isEnabled && controller.isDrawn })
        spin(0.1)
        shows(viewer, "img00.jpg", of: 2)
        // The viewer is on something else: it stays as it is.
        mac.willEject = { _ in }
        ready(controller)
        let opens: Int? = property(viewer, "openGeneration")
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0].contains("can be taken out now") })
        XCTAssertEqual(property(viewer, "openGeneration"), opens)
        XCTAssertNil(hudMessage(viewer))
    }

    /// The viewer left a card that stays: it is back on its photo wherever that was, whether folders are opened where they were left or not.
    func testTheViewerIsBackWhereItWas() throws {
        for (what, toml, isTree) in [("folder", "", false), ("tree", "", true), ("tree, no resume", "[view]\nresume = false\n", true),
                                     ("folder, no resume", "[view]\nresume = false\n", false)] {
            let card = root.appendingPathComponent(what + "/EOS", isDirectory: true), folder = card.appendingPathComponent("DCIM", isDirectory: true)
            for n in 1...4 {
                let place = isTree ? folder.appendingPathComponent(n < 3 ? "100CANON" : "101CANON") : folder
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                writeImage(place.appendingPathComponent("P\(n).JPG"), width: 90, height: 60, gray: CGFloat(n) / 5)
            }
            let viewer = try makeViewer(toml: toml, resumeStore: ResumeMemory().store())
            viewer.open([folder])
            shows(viewer, "P1.JPG", of: 4)
            for _ in 0..<2 { viewer.perform(.next) }
            shows(viewer, "P3.JPG", of: 4)
            var isLeft = false
            viewer.letGo(of: [card]) { _ in isLeft = true }
            XCTAssertTrue(spin(30) { isLeft }, what)
            XCTAssertEqual(viewer.pipeline.files, [], what)
            viewer.ejected([card], .failed("it is in use"))
            shows(viewer, "P3.JPG", of: 4)
            spin(0.05)
            XCTAssertNil(toastText(viewer), what)
            viewer.close()
        }
    }

    /// Two cards browsed as one set are ejected one after the other: whatever comes of each, in whatever order, what stays is browsed
    /// again, on the photo that showed.
    func testTwoCardsOfOneSetStay() throws {
        let folders = try ["EOS_A", "EOS_B"].map { name in
            let folder = mac.mounts.appendingPathComponent(name + "/DCIM", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for n in 1...2 { writeImage(folder.appendingPathComponent("\(name.suffix(1))\(n).JPG"), width: 90, height: 60, gray: CGFloat(n) / 5) }
            return folder
        }
        let cards = folders.map { $0.deletingLastPathComponent() }, stays = CardEjector.End.failed("it is in use")
        func leave(_ viewer: ViewerWindowController, line: UInt = #line) {
            viewer.open(folders)
            shows(viewer, "A1.JPG", of: 4, line: line)
            viewer.perform(.next)
            shows(viewer, "A2.JPG", of: 4, line: line)
            var left = 0
            for card in cards { viewer.letGo(of: [card]) { _ in left += 1 } }
            XCTAssertTrue(spin(30) { left == 2 }, line: line)
            XCTAssertEqual(viewer.pipeline.files, [], line: line)
            XCTAssertEqual(hudMessage(viewer), "“EOS_B” is being ejected", line: line)
        }
        for order in [[0, 1], [1, 0]] {
            let viewer = try makeViewer()
            leave(viewer)
            viewer.ejected([cards[order[0]]], stays)
            shows(viewer, order[0] == 0 ? "A2.JPG" : "B1.JPG", of: 2)
            viewer.ejected([cards[order[1]]], stays)
            shows(viewer, "A2.JPG", of: 4)
            XCTAssertEqual(viewer.pipeline.files.map(\.name), ["A1.JPG", "A2.JPG", "B1.JPG", "B2.JPG"])
            // One goes, and the other stays.
            leave(viewer)
            viewer.ejected([cards[order[0]]], .out)
            XCTAssertEqual(hudMessage(viewer), "“\(["EOS_A", "EOS_B"][order[1]])” is being ejected")
            viewer.ejected([cards[order[1]]], stays)
            shows(viewer, order[1] == 0 ? "A2.JPG" : "B1.JPG", of: 2)
            viewer.close()
        }
        // A set of two photos alone does not become the folder of the one that stays.
        let viewer = try makeViewer()
        viewer.open(zip(folders, ["A1.JPG", "B1.JPG"]).map { $0.appendingPathComponent($1) })
        shows(viewer, "A1.JPG", of: 2)
        viewer.letGo(of: [cards[1]]) { _ in }
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests })
        shows(viewer, "A1.JPG", of: 1)
        viewer.ejected([cards[1]], stays)
        shows(viewer, "A1.JPG", of: 2)
    }

    /// The viewer's window was closed on a photo of the card: opened again, it shows that photo when the card stays, and what is not on the
    /// card when it went.
    func testAClosedViewerIsBackWhereItWas() throws {
        let (card, viewer, controller) = try openBoth(), other = root.appendingPathComponent("Other", isDirectory: true)
        writeSequence(2, in: other, width: 90, height: 60)
        viewer.open([card.appendingPathComponent("DCIM/IMG_0002.JPG")])
        shows(viewer, "IMG_0002.JPG", of: 3)
        viewer.window?.close()
        mac.willEject = { _ in throw ImportMac.isBusy }
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains("EOS_DIGITAL could not be ejected: it is in use.") }, "\(labels(controller))")
        XCTAssertEqual(viewer.pipeline.files, [])
        XCTAssertFalse(viewer.window!.isVisible)
        viewer.reopen()
        shows(viewer, "IMG_0002.JPG", of: 3)
        XCTAssertTrue(viewer.window!.isVisible)
        // Opened again while macOS is still asked, and closed for good.
        viewer.open([card.appendingPathComponent("DCIM", isDirectory: true), other])
        shows(viewer, "IMG_0001.JPG", of: 5)
        viewer.window?.close()
        let hold = Hold()
        defer { hold.release() }
        mac.willEject = { _ in
            hold.pass()
            throw ImportMac.isBusy
        }
        ready(controller)
        eject(0, controller)
        XCTAssertTrue(spin(30) { hold.isReached })
        viewer.reopen()
        shows(viewer, "img00.jpg", of: 2)
        hold.release()
        shows(viewer, "IMG_0001.JPG", of: 5)
        viewer.window?.close()
        mac.willEject = { _ in }
        ready(controller)
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0].contains("can be taken out now") }, "\(rows(controller))")
        viewer.reopen()
        shows(viewer, "img00.jpg", of: 2)
    }

    /// The photo on screen is on the card, and others stay: these are listed first, and nothing of the card can be shown meanwhile, as macOS
    /// is asked already.
    func testNothingOfTheCardIsShownWhileTheOthersAreListed() throws {
        let (card, viewer, _) = try openBoth(), other = root.appendingPathComponent("Other", isDirectory: true)
        writeSequence(2, in: other, width: 90, height: 60)
        viewer.open([card.appendingPathComponent("DCIM", isDirectory: true), other])
        shows(viewer, "IMG_0001.JPG", of: 5)
        var isLeft = false
        viewer.letGo(of: [card]) { _ in isLeft = true }
        XCTAssertTrue(isLeft)
        XCTAssertEqual(viewer.pipeline.files.filter { $0.url.isIn([card]) }, [])
        XCTAssertNil(viewer.displayedFile)
        shows(viewer, "img00.jpg", of: 2)
    }

    /// A photo is copied to the card, or from it: it is not ejected, and the row says what goes on.
    func testAFileOperationKeepsTheCardIn() throws {
        let (card, viewer, controller) = try openBoth(), photo = card.appendingPathComponent("DCIM/IMG_0002.JPG"), hold = Hold()
        viewer.open([photo])
        shows(viewer, "IMG_0002.JPG", of: 3)
        FileOperations.whileCopying = { _ in hold.pass() }
        defer {
            FileOperations.whileCopying = nil
            hold.release()
        }
        viewer.perform(.copy(root.appendingPathComponent("Copies").path))
        XCTAssertTrue(spin(30) { hold.isReached })
        eject(0, controller)
        XCTAssertTrue(spin(30) {
            self.labels(controller).contains("EOS_DIGITAL could not be ejected: Peekaboo is still copying IMG_0002.JPG to Copies.")
        }, "\(labels(controller))")
        XCTAssertEqual(mac.ejects, [])
        shows(viewer, "IMG_0002.JPG", of: 3)
        hold.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        // Several, of which nobody has looked up yet which those are.
        let several = Hold()
        ChangedFolders.whileLookingUp = { _ in several.pass() }
        defer {
            ChangedFolders.whileLookingUp = nil
            several.release()
        }
        viewer.perform(.flag("pick"))
        viewer.perform(.copyPicks(root.appendingPathComponent("Picks").path))
        XCTAssertTrue(spin(30) { several.isReached })
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.labels(controller).contains("EOS_DIGITAL could not be ejected: Peekaboo is still copying the picks.") },
                      "\(labels(controller))")
        XCTAssertEqual(mac.ejects, [])
        several.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        eject(0, controller)
        XCTAssertTrue(spin(30) { self.rows(controller)[0].contains("can be taken out now") }, "\(rows(controller))")
    }

    /// A rating is still to be written into a sidecar on the card: that comes first. One elsewhere is not waited for.
    func testSidecarsAreWrittenBeforeTheCardGoes() throws {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n", decoder: RAWFullTierTests.CameraRAWDecoder())
        let card = mac.mounts.appendingPathComponent("EOS_DIGITAL", isDirectory: true), raw = card.appendingPathComponent("a.nef")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data("RAW".utf8).write(to: raw)
        viewer.open([raw])
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests && viewer.displayedFile?.name == "a.nef" })
        let hold = Hold()
        defer { hold.release() }
        FileActions.sidecarQueue.async { hold.pass() }
        viewer.perform(.rate(3))
        var goes: [String?] = []
        viewer.letGo(of: [root.appendingPathComponent("Elsewhere")]) { goes.append($0) }
        XCTAssertEqual(goes, [nil])
        XCTAssertEqual(viewer.pipeline.files.count, 1)
        viewer.letGo(of: [card]) { goes.append($0) }
        XCTAssertTrue(spin(30) { hold.isReached })
        drainMainQueue()
        XCTAssertEqual(goes, [nil])
        XCTAssertEqual(viewer.pipeline.files, [])
        hold.release()
        XCTAssertTrue(spin(30) { goes.count == 2 })
        XCTAssertEqual(goes, [nil, nil])
        XCTAssertTrue(card.appendingPathComponent("a.xmp").isThere)
    }

    /// The second click of a double click comes to a row that is another one by then, or to one that could not be ejected.
    func testTheSecondClickEjectsNothing() throws {
        for name in ["EOS_A", "EOS_B"] { try mac.put(name, ["DCIM/\(name).JPG"]) }
        let controller = try open()
        defer { try? event(1, controller) }  // (it stays the current one for the tests after this)
        try event(2, controller)
        eject(0, controller)
        XCTAssertEqual(rows(controller)[0], "[x] EOS_A   1 file, 2 KB · all new")
        try event(1, controller)
        eject(0, controller)
        XCTAssertEqual(rows(controller)[0], "[x] EOS_A   Ejecting…")
        XCTAssertTrue(spin(30) { self.rows(controller)[0].hasSuffix("| can be taken out now") }, "\(rows(controller))")
        XCTAssertEqual(mac.ejects, ["EOS_A"])
    }

    // MARK: What cannot be imported

    func testTooLittleSpaceTurnsImportOff() throws {
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        // A file without content, larger than any disk.
        let clip = card.appendingPathComponent("DCIM/B.MOV")
        try Data().write(to: clip)
        guard truncate(clip.path, 2_000_000_000_000_000) == 0 else { throw XCTSkip("the volume takes no such file") }
        let controller = try open(status: " ")
        XCTAssertTrue(spin(30) { controller.status.stringValue.hasPrefix("Not enough space on ") }, controller.status.stringValue)
        XCTAssertTrue(controller.status.stringValue.contains(": 2 PB to copy, "), controller.status.stringValue)
        XCTAssertFalse(controller.importButton.isEnabled)
        controller.importButton.performClick(nil)
        spin(0.1)
        XCTAssertFalse(controller.isImporting)
    }

    func testWhyNothingCanBeImported() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open("[import]\nto = \"\(to.path)\"\nfolder = \"{camera}\"\n", status: "{camera} cannot be used here")
        XCTAssertFalse(controller.importButton.isEnabled)
        try type("{date}", controller)
        ready(controller)
        // To goes: it is not made again.
        let away = root.appendingPathComponent("Away", isDirectory: true)
        try FileManager.default.moveItem(at: to, to: away)
        controller.importButton.performClick(nil)
        wait(controller, "Pictures is not there. Its disk may not be connected.")
        XCTAssertFalse(controller.importButton.isEnabled)
        XCTAssertFalse(controller.isImporting)
        // Another folder is chosen, and config.toml gets it.
        mac.chosen = away.path
        let choose = try button("Choose…", controller)
        choose.performClick(nil)
        ready(controller)
        XCTAssertTrue(labels(controller).contains(away.path))
        XCTAssertTrue(spin(30) { controller.model.config.importTo == away.path })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: away.path), [])
    }

    /// What could not be listed is said beside the card and in the report, and never is all well then.
    func testAFolderThatCannotBeListedIsSaid() throws {
        guard getuid() != 0 else { throw XCTSkip("root reads everything") }
        let card = try mac.put("EOS_DIGITAL", ["DCIM/100CANON/A.JPG", "DCIM/101CANON/B.JPG"])
        let locked = try mac.put("LOCKED", ["DCIM/C.JPG"])
        let folders = [card.appendingPathComponent("DCIM/101CANON"), locked.appendingPathComponent("DCIM")]
        for folder in folders { XCTAssertEqual(chmod(folder.path, 0), 0) }
        defer { for folder in folders { chmod(folder.path, 0o755) } }
        let controller = try open()
        XCTAssertEqual(rows(controller), ["[x] EOS_DIGITAL   1 file, 2 KB · all new · 1 cannot be read", "[x] LOCKED   "])
        let reason = "Peekaboo cannot read this card. Its permissions do not let you read it: Finder › Get Info › Sharing & Permissions"
        XCTAssertTrue(labels(controller).contains(reason), "\(labels(controller))")
        XCTAssertEqual(controller.boxes[1].accessibilityLabel(), "LOCKED, " + reason)
        finish(controller)
        XCTAssertEqual(copied(controller), "1 file copied and checked")
        XCTAssertEqual(controller.report?.isAllWell, false)
        XCTAssertTrue(labels(controller).contains("These could not be read, and nothing of them was copied:\n"
            + "EOS_DIGITAL/DCIM/101CANON: Permission denied\nLOCKED: " + reason), "\(labels(controller))")
        XCTAssertEqual(ImportWindowController.toast(try XCTUnwrap(controller.report), key: "⇧⌘I"),
                       "Import: 1 file copied and checked (⇧⌘I shows more)")
        controller.boxes[1].performClick(nil)
        wait(controller, "Everything that could be read is there already.")
    }

    // MARK: Folders and the config

    /// Return in the Folder field, or a click on Import while it is edited, imports into the folder just typed, not into the one
    /// before, and config.toml keeps it.
    func testReturnInTheFolderFieldImportsIntoTheNewFolder() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open()
        let window = try XCTUnwrap(controller.window)
        var files: [String] = []
        // Return with something to import and with nothing new, then a click with something to import again.
        for (folder, file, isClick) in [("Kim and Lee/{card}", "Kim and Lee/EOS_DIGITAL/A.JPG", false), ("", "A.JPG", false),
                                        ("Selects", "Selects/A.JPG", true)] {
            if isClick {
                try mac.put("NIKON", ["DCIM/B.JPG"])
                XCTAssertTrue(spin(30) { controller.importButton.isEnabled })
                files.append("Selects/B.JPG")
            }
            files = (files + [file]).sorted()
            XCTAssertTrue(window.makeFirstResponder(controller.folderField))
            let editor = try XCTUnwrap(controller.folderField.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(folder, replacementRange: editor.selectedRange())
            if isClick {
                controller.importButton.performClick(nil)
            } else {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                    isARepeat: false, keyCode: 36)))
            }
            XCTAssertTrue(spin(30) { self.there() == files && controller.report != nil && !controller.isImporting },
                          "\(there()), \(controller.status.stringValue)")
            XCTAssertTrue(spin(30) { controller.model.config.importFolder == folder })
            XCTAssertEqual(controller.folderField.stringValue, folder)
            XCTAssertTrue(spin(30) { self.rows(controller).allSatisfy { $0.hasSuffix("1 file, 2 KB · nothing new") } })
        }
    }

    private func type(_ text: String, _ controller: ImportWindowController) throws {
        XCTAssertTrue(controller.window?.makeFirstResponder(controller.folderField) == true)
        let editor = try XCTUnwrap(controller.folderField.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        controller.window?.makeFirstResponder(nil)
    }

    private func button(_ title: String, _ controller: ImportWindowController) throws -> NSButton {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return try XCTUnwrap(all(controller.window!.contentView!).lazy.compactMap { $0 as? NSButton }.first { $0.title == title })
    }

    /// Add Folder… takes any folder too, once, and a config.toml with an error keeps nobody from importing.
    func testAddedFoldersOfOneNameAreToldApart() throws {
        let controller = try open(status: " ")
        for (parent, count) in [("Canon", 1), ("Nikon", 2)] {
            let folder = root.appendingPathComponent(parent + "/DCIM", isDirectory: true)
            for n in 1...count { try mac.write(1_000, to: folder.appendingPathComponent("\(parent)\(n).JPG")) }
            mac.chosen = folder.path
            try button("Add Folder…", controller).performClick(nil)
        }
        XCTAssertTrue(spin(30) { self.rows(controller) == ["[x] Canon/DCIM   1 file, 1 KB · all new", "[x] Nikon/DCIM   2 files, 2 KB · all new"] },
                      "\(rows(controller))")
        mac.willCopy = { $0.reads = { $0.lastPathComponent == "Nikon2.JPG" ? EIO : 0 } }
        finish(controller)
        XCTAssertEqual(controller.report?.failures, ["Nikon/DCIM/Nikon2.JPG: Input/output error"])
    }

    func testAnAddedFolderAndABrokenConfig() throws {
        let controller = try open(status: " ")
        let copied = root.appendingPathComponent("Copied", isDirectory: true)
        try mac.write(1_000, to: copied.appendingPathComponent("Ceremony/A.JPG"))
        mac.chosen = copied.path
        for _ in 0..<2 {
            try button("Add Folder…", controller).performClick(nil)
            ready(controller)
            drainMainQueue()
        }
        XCTAssertEqual(rows(controller), ["[x] Copied   1 file, 1 KB · all new"])
        try Data("[import\n".utf8).write(to: controller.model.store.url)
        controller.model.store.load()
        XCTAssertTrue(spin(30) { self.labels(controller).contains { $0.hasPrefix("config.toml has a problem") } })
        try type("Selects", controller)
        XCTAssertTrue(spin(30) { controller.example.stringValue == self.to.path + "/Selects/A.JPG" }, controller.example.stringValue)
        finish(controller)
        XCTAssertEqual(there(), ["Selects/A.JPG"])
        // What somebody writes into the file shows in the window.
        try Data("[import]\nto = \"\(to.path)\"\nfolder = \"{year}\"\n".utf8).write(to: controller.model.store.url)
        controller.model.store.load()
        XCTAssertTrue(spin(30) { controller.folderField.stringValue == "{year}" })
        XCTAssertTrue(spin(30) { controller.example.stringValue == self.to.path + "/2026/A.JPG" }, controller.example.stringValue)
    }

    func testToasts() {
        func toast(_ change: (inout ImportReport) -> Void) -> String {
            var report = ImportReport()
            report.copied = 2_226
            report.total = 2_230
            change(&report)
            return ImportWindowController.toast(report, key: "⇧⌘I")
        }
        XCTAssertEqual(toast { _ in }, "2,226 files imported and checked")
        XCTAssertEqual(toast { $0.failures = ["a", "b"]; $0.missing = 2 }, "Import: 2 files were not copied (⇧⌘I shows them)")
        XCTAssertEqual(toast { report in
            (report.copied, report.missing, report.failures) = (2_226, 4, ["a", "b"])
            report.ended = [.init(name: "Shoots", reason: "is full", files: 4)]
        }, "Import: 4 files were not copied (⇧⌘I shows them)", "two of the four that are not on it are named too")
        // Two places.
        func place(_ name: String, _ got: Int, isKept: Bool = true) -> ImportReport.Place {
            .init(name: name, needed: 2_226, got: got, failures: [], isKept: isKept)
        }
        let photos = place("Macintosh HD", 2_226)
        XCTAssertEqual(toast { ($0.places, $0.areTwoDisks) = ([photos, place("Backup", 2_226)], true) }, "2,226 files imported to 2 disks and checked")
        XCTAssertEqual(toast { ($0.places, $0.missing) = ([photos, place("Backup", 1_414)], 812) },
                       "Import: 812 files were not copied to Backup (⇧⌘I shows them)")
        XCTAssertEqual(toast { ($0.places, $0.missing) = ([place("Macintosh HD", 2_225), place("Backup", 1_414)], 813) },
                       "Import: 813 files were not copied (⇧⌘I shows them)")
        XCTAssertEqual(toast { ($0.places, $0.notes) = ([photos, place("Backup", 2_226, isKept: false)], ["a"]) },
                       "Import: 2,226 files copied and checked (⇧⌘I shows more)")
        XCTAssertEqual(toast { $0.notes = ["a"] }, "Import: 2,226 files copied and checked (⇧⌘I shows more)")
        XCTAssertEqual(toast { $0.refused = "Shoots is not there." }, "Import: Shoots is not there.")
        XCTAssertEqual(toast { $0.before = 84 },
                       "2,226 files imported and checked; 84 imported before were not found in the folders they would go to")
        XCTAssertEqual(toast { ($0.before, $0.beforeFolder) = (1, "Pictures/Kim and Lee") },
                       "2,226 files imported and checked; 1 imported before was not found in Pictures/Kim and Lee")
        XCTAssertEqual(toast { $0.isStopped = true }, "Import: 2,226 files copied and checked, then stopped (⇧⌘I shows more)")
    }
}

/// Holds the threads of the app that come to a place, until the test lets them go on.
final class Hold: @unchecked Sendable {
    private let reached = OSAllocatedUnfairLock(initialState: false), go = DispatchSemaphore(value: 0)

    func pass() {
        reached.withLock { $0 = true }
        if go.wait(timeout: .now() + 60) == .success { go.signal() }
    }

    /// Somebody came here, and stays that way.
    var isReached: Bool { reached.withLock { $0 } }
    func release() { go.signal() }
}

private extension URL {
    var hasDirectory: Bool {
        var isDirectory: ObjCBool = false  // (a URL keeps the values it was asked for)
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
    var isThere: Bool { FileManager.default.fileExists(atPath: path) }
}
