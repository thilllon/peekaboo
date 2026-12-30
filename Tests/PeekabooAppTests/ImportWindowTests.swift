import AppKit
import os
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The Mac that an import asks (#131), made up: its cards are folders of the test, and nothing of the real one is looked at.
final class ImportMac: @unchecked Sendable {
    private let lock = NSLock()
    private var cards: [URL] = []
    private var asked = 0
    let mounts: URL
    let center = NotificationCenter()
    var bounces = 0
    var chosen: String?
    var questions: [InstallAlert<ImportWindowController.QuitChoice>] = []
    var answer = ImportWindowController.QuitChoice.keep
    var willCopy: (ImportCopier) -> Void = { _ in }
    /// DiskArbitration is asked for the volume of that name: on the import's queue.
    var willDescribe: @Sendable (String) -> Void = { _ in }

    init(_ root: URL) { mounts = root.appendingPathComponent("Volumes", isDirectory: true) }

    /// How often the volumes were asked for, or one of them.
    var looks: Int { lock.withLock { asked } }

    var hooks: ImportWindowController.Hooks {
        .init(volumes: { [self] in
            lock.withLock {
                asked += 1
                return cards.map { .init(url: $0, isReadOnly: false, isLocal: true, owner: getuid()) }
            }
        }, disk: { [self] url in
            lock.withLock { asked += 1 }
            willDescribe(url.lastPathComponent)
            return DiskDescription(isDiskImage: false, isRemovable: true, fileSystem: "exfat", volumeName: url.lastPathComponent)
        }, mounts: mounts.path + "/", notifications: { [center] in center }, chooseFolder: { [self] _, done in chosen.map(done) },
              askQuit: { [self] question in
            questions.append(question)
            return answer
        }, bounce: { [self] in bounces += 1 }, willCopy: { [self] in willCopy($0) })
    }

    /// The card `name` with files of random content at `paths`.
    @discardableResult
    func put(_ name: String, _ paths: [String], size: Int = 2_000) throws -> URL {
        let card = mounts.appendingPathComponent(name, isDirectory: true)
        for path in paths { try write(size, to: card.appendingPathComponent(path)) }
        plug(card)
        return card
    }

    /// Random content, last changed on 26 December 2026 at noon.
    func write(_ size: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<size).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        let noon = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 12).date!
        try FileManager.default.setAttributes([.modificationDate: noon], ofItemAtPath: url.path)
    }

    func plug(_ card: URL) {
        lock.withLock { cards.append(card) }
        center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
    }

    func pull(_ card: URL) {
        lock.withLock { cards.removeAll { $0 == card } }
        center.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
    }
}

/// The import window (#131): what it shows and what Import does, headless, with folders of the test for cards, and a config whose
/// `[import] to` is in the test's folder.
final class ImportWindowTests: ViewerTestCase {
    private var mac: ImportMac!
    private var to: URL!
    private var delegate: AppDelegate?
    private var controller: ImportWindowController?
    private var toasts: [String] = [], opened: [[URL]] = [], isQuiet = true, ends = 0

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
                                             isQuiet: { [weak self] in self?.isQuiet ?? true }, ended: { [weak self] in self?.ends += 1 })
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

    private func becomeKey(_ controller: ImportWindowController) {
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
    }

    /// The row of the only card or folder.
    private func waitForRow(_ controller: ImportWindowController, _ row: String, line: UInt = #line) {
        XCTAssertTrue(spin(30) { self.rows(controller) == [row] }, "\(rows(controller))", line: line)
    }

    private func rows(_ controller: ImportWindowController) -> [String] {
        controller.boxes.map { ($0.state == .on ? "[x] " : "[ ] ") + $0.title }
    }

    private func labels(_ controller: ImportWindowController) -> [String] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(controller.window!.contentView!).compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSTextView)?.string }
    }

    /// Every file under To, by its path there.
    private func there() -> [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: to.path))?.filter { !to.appendingPathComponent($0).hasDirectory }.sorted() ?? []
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

    /// The second click of a double click on Import is no Stop.
    func testADoubleClickImports() throws {
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        let controller = try open(), hold = try holdLook()
        /// From now on the current event is a click, the first or the second of two, `ago` seconds old.
        func event(_ count: Int, ago: Double = 0) throws {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime - ago,
                windowNumber: controller.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1)), atStart: false)
            let event = NSApp.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 10), inMode: .eventTracking, dequeue: true)
            XCTAssertEqual(event?.clickCount, count)
        }
        func click(_ count: Int) throws {
            try event(count)
            controller.importButton.performClick(nil)
        }
        defer { try? event(1) }  // (it stays the current one for the tests after this)
        try click(1)
        XCTAssertTrue(controller.isBusy)
        try click(2)
        XCTAssertTrue(controller.isBusy)
        try click(1)
        XCTAssertFalse(controller.isBusy, "a click of its own")
        // The button says Import again already.
        try click(2)
        XCTAssertFalse(controller.isBusy, "the second click of a double click on Stop")
        try event(2, ago: 10)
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
        XCTAssertEqual(copied(controller), "1 file copied and checked")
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
        XCTAssertEqual(copied(controller), "2 files copied and checked")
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
        func text(_ files: Int, _ bytes: Int64, _ speed: Double, _ left: Double?) -> String {
            ImportWindowController.progressText(.init(files: files, bytes: bytes, bytesPerSecond: speed, secondsLeft: left), of: plan)
        }
        XCTAssertEqual(text(1, 17_000_000_000, 182_000_000, 408), "1 of 3 files · 17.0 of 91.2 GB · 182 MB/s · about 7 min left")
        XCTAssertEqual(text(0, 0, 0, nil), "0 of 3 files · 0.0 of 91.2 GB")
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
        XCTAssertEqual(toast { $0.notes = ["a"] }, "Import: 2,226 files copied and checked (⇧⌘I shows more)")
        XCTAssertEqual(toast { $0.refused = "Shoots is not there." }, "Import: Shoots is not there.")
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
    var hasDirectory: Bool { (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
}
