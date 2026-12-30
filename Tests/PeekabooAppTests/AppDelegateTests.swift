import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The app delegate's launch and open-documents handling.
final class AppDelegateTests: ViewerTestCase {
    private var delegate: AppDelegate?

    override func tearDown() {
        closeWindows(of: delegate)
        delegate = nil
        super.tearDown()
    }

    /// Unknown keys in the config present at launch are toasted once the app has launched (`load()` runs before the
    /// toast callbacks are installed), over the drop hint of a launch without documents, which orders the window in.
    func testConfigWarningsAtLaunchAreToasted() throws {
        let config = root.appendingPathComponent("launch.toml")
        try Data("[view]\nupscale_filter = \"lanczos\"\n".utf8).write(to: config)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }

        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertNotEqual(viewer.window?.isVisible, true, "the window was ordered in before the drop hint")
        drainMainQueue()  // the drop hint of a launch without documents
        let toast = try XCTUnwrap(toastText(viewer), "no toast at launch")
        XCTAssertTrue(toast.contains("view.upscale_filter"), toast)
        // The only empty set that orders the window in (`showEmpty`).
        XCTAssertEqual(viewer.window?.isVisible, true, "the drop hint did not order the window in")
        XCTAssertEqual(hudMessage(viewer), "Drop images or a folder here\nor press ⌘O to open")
    }

    /// The upgrade of an untouched starter file (a second after launch) never runs headless: a test never rewrites a
    /// config file, its own or the user's. The interactive app's call is `ConfigStore.upgradeFile`, tested in Core.
    func testAHeadlessLaunchNeverRewritesTheConfigFile() throws {
        let config = root.appendingPathComponent("starter.toml")
        let starter = Data("# Peekaboo configuration — every key is optional.\n".utf8)  // the first starter file
        try starter.write(to: config)
        XCTAssertNotNil(ConfigStore.upgraded(String(decoding: starter, as: UTF8.self)), "a starter file the interactive app rewrites")
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }

        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        spin(1.6)  // past the second after launch
        XCTAssertEqual(try Data(contentsOf: config), starter)
    }

    /// A quit while a batch renames photos (#125) stops it, but not between a photo and its RAW and sidecar: the quit
    /// waits for the photo the batch is at, and goes on without the main queue.
    func testAQuitWaitsForThePhotoABatchRenames() throws {
        let photos = try (1...3).map { i -> URL in
            let url = writeImage(folder.appendingPathComponent("I\(i).jpg"), width: 90, height: 60, gray: 0.4)
            for ext in ["CR3", "xmp"] { try Data("x".utf8).write(to: folder.appendingPathComponent("I\(i).\(ext)")) }
            try FileOperations().setTags(FileOperations.Tags(names: ["Pick"]), of: url)
            return url
        }
        guard photos.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        var replies = 0
        delegate.replyToTerminate = { replies += 1 }
        delegate.application(NSApp, open: [photos[0]])
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateNow, "nothing runs")
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(10) { (self.property(viewer, "picksListing") as [ImageFile]?)?.count == 3 })
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.count == 3 })
        let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        FileOperations.beforeRenaming = { url, _ in
            guard url.lastPathComponent == "I2.CR3" else { return }
            reached.signal()
            _ = go.wait(timeout: .now() + 30)
        }
        defer {
            FileOperations.beforeRenaming = nil
            go.signal()
        }
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("W2.jpg").path), "in the middle of a photo")
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateCancel, "a second quit")
        spin(0.1)
        XCTAssertEqual(replies, 0, "the photo is not whole yet")
        go.signal()
        // In a block of the main queue, which runs no other block until this one ends.
        var ran = false
        DispatchQueue.main.async {
            let deadline = giveUp(after: 10)
            while replies == 0, Date() < deadline { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01)) }
            ran = true
        }
        XCTAssertTrue(spin(20) { ran })
        XCTAssertEqual(replies, 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, ["I3.CR3", "I3.jpg", "I3.xmp", "W1.CR3", "W1.jpg", "W1.xmp", "W2.CR3", "W2.jpg", "W2.xmp"])
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(replies, 1)
    }

    /// A delegate whose import (#131) is at its second file of three, which waits for `hold`, and its viewer's window is open.
    private func importing(_ mac: ImportMac, _ hold: Hold, work: URL, backup: String = "") throws -> (AppDelegate, ImportWindowController) {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let delegate = try makeDelegate(toml: "[import]\nto = \"\(work.path)\"\nbackup = \"\(backup)\"\n")
        self.delegate = delegate
        delegate.importHooks = mac.hooks
        delegate.application(NSApp, open: [writeImage(folder.appendingPathComponent("a.jpg"), width: 90, height: 60, gray: 0.4)])
        try mac.put("EOS_DIGITAL", (1...3).map { "DCIM/100CANON/IMG_000\($0).CR3" })
        mac.willCopy = { $0.afterWriting = { _, source in if source.lastPathComponent == "IMG_0002.CR3" { hold.pass() } } }
        delegate.showImport()
        let importer = try XCTUnwrap(delegate.importer)
        XCTAssertTrue(spin(30) { importer.importButton.isEnabled })
        importer.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        return (delegate, importer)
    }

    /// A quit during an import (#131) asks. Stop and Quit ends the import at whole files, on both disks, and the quit waits for that.
    func testAQuitAsksDuringAnImport() throws {
        let mac = ImportMac(root), hold = Hold(), to = root.appendingPathComponent("Pictures", isDirectory: true)
        let backup = try mac.setDisk("Backup", free: 2_000_000_000_000)
        let (delegate, importer) = try importing(mac, hold, work: to, backup: backup.path)
        defer { hold.release() }
        var replies = 0
        delegate.replyToTerminate = { replies += 1 }
        mac.answer = .stop
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertEqual(mac.questions.map(\.message), ["Photos are still being imported."])
        XCTAssertEqual(mac.questions.map(\.information), ["2 of 3 files are not copied yet. The next import goes on where this one stopped."])
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateCancel, "a second quit")
        spin(0.1)
        XCTAssertEqual(replies, 0, "the half copy is there still")
        for place in [to, backup] { XCTAssertTrue(FileManager.default.fileExists(atPath: place.path + "/.peekaboo-import")) }
        hold.release()
        XCTAssertTrue(spin(30) { replies == 1 })
        for place in [to, backup] {
            XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: place.path).sorted(), ["2026-12-26", "2026-12-26/IMG_0001.CR3"])
        }
        XCTAssertTrue(spin(30) { !importer.isImporting })
        XCTAssertEqual(mac.questions.count, 1, "asked once")
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateNow, "nothing runs any more")
        XCTAssertEqual(mac.questions.count, 1)
        // One that was only pressed counts as well: here the volumes are looked at once more first.
        XCTAssertTrue(spin(30) { importer.importButton.isEnabled && importer.importButton.title == "Import" })
        let look = Hold()
        defer { look.release() }
        mac.willDescribe = { _ in look.pass() }
        mac.center.post(name: NSWorkspace.didMountNotification, object: nil)
        XCTAssertTrue(spin(30) { look.isReached })
        XCTAssertFalse(delegate.isRunningFileOperation)
        importer.importButton.performClick(nil)
        XCTAssertTrue(delegate.isRunningFileOperation)
        mac.answer = .keep
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateCancel)
        mac.answer = .stop
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateNow, "nothing was begun")
        XCTAssertEqual(mac.questions.count, 3)
        XCTAssertFalse(delegate.isRunningFileOperation)
    }

    /// Keep Importing cancels the quit, and the restart into an update before its installer starts, which waits for a quit and is
    /// never started twice.
    func testKeepImportingCancelsTheQuitAndTheUpdate() throws {
        let mac = ImportMac(root), hold = Hold(), to = root.appendingPathComponent("Pictures", isDirectory: true)
        let (delegate, importer) = try importing(mac, hold, work: to)
        defer { hold.release() }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateCancel)
        XCTAssertEqual(mac.questions.count, 1)
        XCTAssertTrue(importer.isImporting)
        let updater = try XCTUnwrap(Updater(settings: AppConfig.Updates(check: false),
                                            bundle: try fakePeekabooApp(in: root, version: releaseVersion(25)),
                                            cache: root.appendingPathComponent("caches", isDirectory: true)))
        let updates = delegate.connect(UpdateController(updater: updater) { nil })
        XCTAssertFalse(updates.mayRestart())
        XCTAssertEqual(mac.questions.count, 2)
        // A disk image's newer copy waits for it as for a file operation.
        XCTAssertTrue(delegate.isRunningFileOperation)
        hold.release()
        XCTAssertTrue(spin(30) { !importer.isBusy })
        XCTAssertEqual(importer.report?.copied, 3)
        XCTAssertEqual(importer.report?.isAllWell, true)
        XCTAssertFalse(delegate.isRunningFileOperation)
        XCTAssertTrue(updates.mayRestart(), "nothing to ask")
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateNow)
        XCTAssertEqual(mac.questions.count, 2)
    }

    /// Exports in line (#127) end one after another: a quit waits for all of them, each as long as for one photo's files, and
    /// goes on without them once none ended in that time.
    func testAQuitWaitsForTheExportsWhileTheyGoOn() throws {
        let photo = writeImage(folder.appendingPathComponent("a.jpg"), width: 600, height: 400, gray: 0.4)
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        var replies = 0, looks: [@Sendable () -> Void] = []
        delegate.replyToTerminate = { replies += 1 }
        let (lookLater, lock) = (FileActions.lookLater, NSLock())
        FileActions.lookLater = { look in lock.withLock { looks.append(look) } }
        defer { FileActions.lookLater = lookLater }
        delegate.application(NSApp, open: [photo])
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "a.jpg" })
        // The time a photo's files have is over.
        func timeIsUp() throws {
            let look = try XCTUnwrap(lock.withLock { looks.popLast() })
            XCTAssertEqual(lock.withLock { looks.count }, 0)
            look()
            drainMainQueue()
        }
        // Lets one export after another go by.
        let next = DispatchSemaphore(value: 0), begun = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { next.signal() } }
        func hold() {
            FileActions.exports.async {
                begun.signal()
                _ = next.wait(timeout: .now() + 60)
            }
        }
        for side in [300, 200, 100] {
            hold()
            viewer.perform(.export("size=\(side) to=./Web name={stem}_\(side)"))
        }
        hold()
        begun.wait()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        for _ in 0..<2 {
            next.signal()
            begun.wait()
            try timeIsUp()
            XCTAssertEqual(replies, 0, "another export ended meanwhile")
        }
        try timeIsUp()
        XCTAssertEqual(replies, 1, "nothing goes on")
        let web = folder.appendingPathComponent("Web").path
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: web).sorted(), ["a_200.jpg", "a_300.jpg"])
        next.signal()
        next.signal()
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(replies, 1)
        // One that ends in time: no look is waited for.
        viewer.perform(.export("size=50 to=./Web"))
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(spin(20) { replies == 2 })
        try timeIsUp()
        XCTAssertEqual(replies, 2)
    }

    /// ⌘Z waits for a photo that is trashed with its RAW, and then the app quits: the quit waits for the photo, and the undo
    /// does not begin after it, in the middle of which the app would end.
    func testAQuitDropsTheUndoThatWaits() throws {
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        let photo = writeImage(folder.appendingPathComponent("P0.JPG"), width: 90, height: 60, gray: 0.4)
        writeImage(folder.appendingPathComponent("P1.JPG"), width: 90, height: 60, gray: 0.5)
        try Data("raw".utf8).write(to: folder.appendingPathComponent("P0.CR3"))
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        var replies = 0
        delegate.replyToTerminate = { replies += 1 }
        delegate.application(NSApp, open: [photo])
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 2 && !viewer.isListingPendingForTests })
        let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        FileOperations.afterTrashing = { url in
            guard url.lastPathComponent == "P0.JPG" else { return }
            FileOperations.afterTrashing = nil
            reached.signal()
            _ = go.wait(timeout: .now() + 30)
        }
        defer {
            FileOperations.afterTrashing = nil
            go.signal()
            spin(0.1)
            FileOperations.trashFolder = nil
        }
        viewer.perform(.trash)
        XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success })
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still moving P0.JPG to the Trash")
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        go.signal()
        XCTAssertTrue(spin(20) { replies == 1 && !viewer.isRunningFileOperation })
        spin(0.3)
        XCTAssertFalse(viewer.isRunningFileOperation)
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trash.path).sorted()
        XCTAssertEqual(trashed, ["P0.CR3", "P0.JPG"], "whole, and left there")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["P1.JPG"])
    }

    /// Opening the file that was just closed (Esc, then a double-click in Finder within 1.5 s) shows it again.
    func testReopeningTheSameFileRightAfterClosingShowsIt() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        let url = writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)
        delegate.application(NSApp, open: [url])
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "a.jpg" })
        viewer.window?.close()
        XCTAssertFalse(viewer.window?.isVisible == true)

        delegate.application(NSApp, open: [url])
        XCTAssertTrue(viewer.window?.isVisible == true, "the re-open was dropped as a duplicate")
    }

    /// AppKit may deliver the files of the launch's arguments once more, as an event, before the launch has ended: they are
    /// open already. After it every open is one, the same again at once too: what shows may have changed since (#134).
    func testOnlyTheFilesOfTheLaunchAreNotOpenedAgain() throws {
        let config = root.appendingPathComponent("launch.toml")
        try Data().write(to: config)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let folders = ["A", "B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in folders { writeSequence(2, in: folder, prefix: folder.lastPathComponent) }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo", folders[0].path]
        defer { CommandLine.arguments = arguments }

        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        func open(_ urls: [URL]) -> [String] {
            delegate.application(NSApp, open: urls)
            XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests })
            return viewer.pipeline.files.map(\.name)
        }
        let a = ["A00.jpg", "A01.jpg"], b = ["B00.jpg", "B01.jpg"]
        viewer.perform(.next)
        XCTAssertEqual(open([URL(fileURLWithPath: folders[0].path, isDirectory: false)]), a)
        XCTAssertEqual(viewer.pipeline.index, 1, "opened twice")
        XCTAssertEqual(open([folders[1]]), b, "another folder")
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        for (urls, names) in [([folders[0]], a), ([folders[0]], a), (folders, a + b), (folders, a + b), ([folders[0]], a)] {
            XCTAssertEqual(open(urls), names)
            XCTAssertEqual(viewer.pipeline.index, 0, "dropped")
            viewer.perform(.next)
        }
    }
}
