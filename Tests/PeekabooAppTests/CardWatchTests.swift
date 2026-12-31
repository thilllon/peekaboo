import AppKit
import os
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[import] open_on_card` (#131): the import window that opens by itself when a card is put in, headless, with cards that are folders
/// of the test, on a Mac that sleeps when the test says so.
final class CardWatchTests: ViewerTestCase {
    private var mac: ImportMac!
    private var delegate: AppDelegate!
    /// What the hooks of the watch answer: on its queue.
    private var slept = 0.0, isOnScreen = true, ids: [String: String] = [:]
    private var isActive = false, isHidden = false, isSeen = true
    /// How often the watch wanted to know whose session is on the screen, and the app whether it is hidden.
    private let asked = OSAllocatedUnfairLock(initialState: 0)

    override func setUpWithError() throws {
        try super.setUpWithError()
        mac = ImportMac(root)
    }

    override func tearDown() {
        closeWindows(of: delegate)
        delegate = nil
        super.tearDown()
    }

    /// Peekaboo, launched more than a second ago, with `open_on_card = <isOn>`; the cards that are in by then are known.
    private func launch(_ isOn: Bool = true, delay: Double = 0.1) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Pictures"), withIntermediateDirectories: true)
        delegate = try makeDelegate(toml: toml(isOn))
        delegate.importHooks = mac.hooks
        delegate.cardHooks = CardWatch.Hooks(id: { [self] in ids[$0.lastPathComponent] ?? $0.lastPathComponent }, slept: { [self] in slept },
                                             isOnScreen: { [self] in
            defer { asked.withLock { $0 += 1 } }
            return isOnScreen
        }, delay: delay, again: 0.05)
        delegate.isActive = { [self] in isActive }
        delegate.isHidden = { [self] in
            defer { asked.withLock { $0 += 1 } }
            return isHidden
        }
        delegate.isViewerSeen = { [self] in isSeen && $0.isVisible }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if isOn { listens() } else { spin(1.6) }
    }

    private func toml(_ isOn: Bool) -> String {
        "[import]\nto = \"\(root.appendingPathComponent("Pictures").path)\"\nopen_on_card = \(isOn)\n"
    }

    /// It hears of cards by now, and knows those that are in.
    private func listens(line: UInt = #line) {
        XCTAssertTrue(spin(30) { delegate.cardWatch != nil && mac.center.observers == 1 }, line: line)
        settle()
    }

    /// Past what the watch was about to do. (Long enough here; where it is not, a test that expects nothing sees nothing.)
    private func settle() { spin(0.35) }

    private var isOpen: Bool { delegate.importer?.window?.isVisible == true }
    private func viewer() throws -> ViewerWindowController { try XCTUnwrap(property(try XCTUnwrap(delegate), "viewer")) }

    private func opens(_ what: String, line: UInt = #line) {
        XCTAssertTrue(spin(30) { isOpen }, what, line: line)
        delegate.importer?.window?.close()
        drainMainQueue()
    }

    private func staysClosed(_ what: String, line: UInt = #line) {
        settle()
        XCTAssertFalse(isOpen, what, line: line)
    }

    /// Without the setting there is no watch and no observer, and no volume is asked for; so it is with every other headless app, and
    /// in the config that everybody has. The checkbox and config.toml turn it on and off while Peekaboo runs.
    func testNothingHearsOfCardsWithoutTheSetting() throws {
        XCTAssertFalse(AppConfig().importOpenOnCard)
        let other = AppDelegate()
        other.presentation = .headless
        XCTAssertNil(other.cardHooks)
        try launch(false)
        XCTAssertNil(delegate.cardWatch)
        try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        staysClosed("off")
        XCTAssertNil(delegate.importer)
        XCTAssertEqual(mac.looks, 0)
        XCTAssertEqual(mac.center.observers, 0)
        // By an edit of the file.
        let store: ConfigStore = try XCTUnwrap(property(delegate!, "configStore"))
        func load(_ isOn: Bool) throws {
            try Data(toml(isOn).utf8).write(to: store.url)
            store.load()
        }
        try load(true)
        listens()
        weak var watch = delegate.cardWatch
        XCTAssertFalse(isOpen, "it was in already")
        try mac.put("NIKON", ["DCIM/B.JPG"])
        opens("on")
        try load(false)
        XCTAssertNil(delegate.cardWatch)
        XCTAssertTrue(spin(30) { watch == nil && mac.center.observers == 0 }, "it lives on")
        try mac.put("SONY", ["DCIM/C.JPG"])
        staysClosed("off again")
        // By the checkbox.
        delegate.showImport()
        let controller = try XCTUnwrap(delegate.importer)
        XCTAssertTrue(spin(30) { controller.openBox != nil })
        XCTAssertEqual(controller.openBox?.state, .off)
        XCTAssertEqual(controller.openBox?.title, "Open this window when a card is put in")
        controller.openBox?.performClick(nil)
        XCTAssertTrue(spin(30) { store.config.importOpenOnCard && delegate.cardWatch != nil })
        XCTAssertTrue(try String(contentsOf: store.url, encoding: .utf8).contains("open_on_card = true"))
        try load(false)
        XCTAssertEqual(controller.openBox?.state, .off, "the file says so")
    }

    /// It opens with the card in it, and does nothing else: nothing is imported, and no window is key.
    func testTheWindowOpensAndDoesNothingElse() throws {
        try launch()
        let card = try mac.put("EOS_DIGITAL", ["DCIM/A.JPG"])
        XCTAssertTrue(spin(30) { isOpen })
        let controller = try XCTUnwrap(delegate.importer)
        XCTAssertTrue(spin(30) { controller.importButton.isEnabled })
        XCTAssertEqual(controller.boxes.map(\.title), ["EOS_DIGITAL   1 file, 2 KB · all new"])
        settle()
        XCTAssertFalse(controller.isBusy || controller.window!.isKeyWindow || controller.window!.isMainWindow)
        XCTAssertNil(controller.report)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Pictures").path), [])
        XCTAssertNil(toastText(try viewer()))
        // Closed by the user, it stays so until the next card; one that is put in while it is open or in the Dock comes as ever.
        controller.window?.close()
        staysClosed("closed")
        controller.show()
        try mac.put("NIKON", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { controller.boxes.count == 2 })
        settle()
        controller.window?.close()
        staysClosed("it was seen in the window")
        mac.pull(card)
        mac.plug(card)
        opens("put in by hand again")
    }

    /// No card, or none that somebody has put in.
    func testWhatDoesNotOpenIt() throws {
        let first = try mac.put("EOS_A", ["DCIM/A.JPG"])
        try launch()
        staysClosed("it was in at launch")
        try mac.setDisk("Backup", free: 1_000_000)
        staysClosed("a disk")
        try mac.put("USB", ["Documents/A.JPG"])
        staysClosed("no camera's card")
        mac.tells = false
        let pulled = try mac.put("EOS_B", ["DCIM/B.JPG"])
        mac.pull(pulled)
        mac.tells = true
        mac.center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: pulled])
        staysClosed("pulled at once")
        XCTAssertEqual(asked.withLock { $0 }, 0)
        isHidden = true
        try mac.put("EOS_C", ["DCIM/C.JPG"])
        XCTAssertTrue(spin(30) { asked.withLock { $0 } == 2 }, "the session, then the app")
        staysClosed("Peekaboo is hidden")
        isHidden = false
        isOnScreen = false
        try mac.put("EOS_D", ["DCIM/D.JPG"])
        XCTAssertTrue(spin(30) { asked.withLock { $0 } == 3 })
        staysClosed("somebody else's session")
        isOnScreen = true
        staysClosed("nor later")
        XCTAssertNil(delegate.importer)
        // macOS mounts it again after a sleep, also at another place, and so it does when the reader is plugged in again.
        slept = 3_600
        mac.pull(first)
        mac.plug(first)
        staysClosed("the Mac woke up")
        let other = mac.mounts.appendingPathComponent("EOS_A 1", isDirectory: true)
        try FileManager.default.copyItem(at: first, to: other)
        ids["EOS_A 1"] = "EOS_A"
        slept = 7_200
        mac.pull(first)
        mac.plug(other)
        staysClosed("the Mac woke up, and another card was first")
        mac.pull(other)
        mac.readers["EOS_A"] = 77
        mac.plug(first)
        staysClosed("the reader was plugged in")
        // Until it was in a camera meanwhile, or somebody puts it into the reader that is there.
        mac.pull(first)
        mac.readers["EOS_A"] = 78
        try mac.write(3_000, to: first.appendingPathComponent("DCIM/B.JPG"), 60)
        mac.plug(first)
        opens("new photos")
        mac.pull(first)
        mac.plug(first)
        opens("by hand")
        // Neither a photo that is gone, nor what an app has written beside the others, is a new photo; a clip is.
        mac.pull(first)
        mac.readers["EOS_A"] = 81
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1.9e9)],
                                              ofItemAtPath: first.appendingPathComponent("DCIM/B.JPG").path)
        mac.plug(first)
        staysClosed("the same photo at another time, as the Mac's time zone has changed")
        mac.pull(first)
        mac.readers["EOS_A"] = 79
        try FileManager.default.removeItem(at: first.appendingPathComponent("DCIM/B.JPG"))
        mac.plug(first)
        staysClosed("the newest photo was deleted")
        mac.pull(first)
        mac.readers["EOS_A"] = 80
        for name in ["A.XMP", "A.JPG.xmp", "A.THM"] { try mac.write(100, to: first.appendingPathComponent("DCIM/" + name), 120) }
        mac.plug(first)
        staysClosed("a rating was written")
        mac.pull(first)
        mac.readers["EOS_A"] = 82
        try mac.write(3_000, to: first.appendingPathComponent("DCIM/C.MOV"), 1e9)
        mac.plug(first)
        opens("a new clip")
        // A card that is seen for the first time after a sleep was put in then.
        slept = 10_000
        try mac.put("EOS_E", ["DCIM/E.JPG"])
        opens("another card")
    }

    /// A thread that lists a card for the watch: none of the import window's queue.
    private static var isWatch: Bool { String(cString: __dispatch_queue_get_label(nil)) != "peekaboo.import" }

    /// A card of many photos is listed for the watch, or does not answer: the next card is told of all the same, and so is one that came
    /// with it. Once the setting is off there is no watch any more, and the listing ends.
    func testACardDoesNotWaitForAnother() throws {
        let old = try mac.put("OLD", ["DCIM/1/A.JPG", "DCIM/2/A.JPG"]), hold = Hold(), listed = OSAllocatedUnfairLock(initialState: [String]())
        try launch()
        slept = 3_600  // mounted again by macOS: whether it has new photos takes a listing
        mac.pull(old)
        ImportSource.names = { folder, names in
            if folder.path.contains("/OLD"), Self.isWatch {
                listed.withLock { $0.append(folder.lastPathComponent) }
                hold.pass()
            }
            return names
        }
        defer {
            ImportSource.names = nil
            hold.release()
        }
        mac.plug(old)
        try mac.put("NEW", ["DCIM/B.JPG"])
        opens("with one that is still listed")
        try mac.put("NEWER", ["DCIM/C.JPG"])
        opens("after it")
        XCTAssertEqual(listed.withLock { $0 }, ["DCIM"])
        // A card that does not even say whether it is one.
        let silent = Hold()
        defer { silent.release() }
        mac.willDescribe = { if $0 == "SILENT", Self.isWatch { silent.pass() } }
        try mac.put("SILENT", ["DCIM/D.JPG"])
        try mac.put("NEWEST", ["DCIM/E.JPG"])
        XCTAssertTrue(spin(30) { silent.isReached })
        opens("with one that does not answer")
        weak var watch = delegate.cardWatch
        let store: ConfigStore = try XCTUnwrap(property(delegate!, "configStore"))
        try Data(toml(false).utf8).write(to: store.url)
        store.load()
        XCTAssertTrue(spin(30) { watch == nil && mac.center.observers == 0 }, "it lives on")
        hold.release()
        settle()
        XCTAssertEqual(listed.withLock { $0 }, ["DCIM"], "its listing goes on")
    }

    /// The watch still lists the card that it has just told of when that is ejected: this ends, and macOS is asked only then. It reads
    /// nothing of the card until it is known what came of that, also when the setting was turned on meanwhile.
    func testEjectingEndsTheWatchsReading() throws {
        try launch()
        let hold = Hold(), reads = OSAllocatedUnfairLock(initialState: [String]()), silent = Hold()
        ImportSource.names = { folder, names in
            if Self.isWatch {
                reads.withLock { $0.append(folder.lastPathComponent) }
                hold.pass()
            }
            return names
        }
        defer {
            ImportSource.names = nil
            [hold, silent].forEach { $0.release() }
        }
        mac.willEject = { _ in
            silent.pass()
            throw ImportMac.isBusy
        }
        let card = try mac.put("EOS_A", ["DCIM/1/A.JPG"])
        XCTAssertTrue(spin(30) { isOpen && hold.isReached })
        let controller = try XCTUnwrap(delegate.importer)
        XCTAssertTrue(spin(30) { controller.importButton.isEnabled && controller.ejectButtons.first??.isEnabled == true })
        controller.ejectButtons[0]?.performClick(nil)
        settle()
        XCTAssertEqual(mac.ejects, [], "the card is still read")
        hold.release()
        XCTAssertTrue(spin(30) { silent.isReached })
        XCTAssertEqual(reads.withLock { $0 }, ["DCIM"], "the listing went on")
        // While macOS ejects it, it says that it was mounted; and a new watch begins.
        mac.center.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
        settle()
        let store: ConfigStore = try XCTUnwrap(property(delegate!, "configStore"))
        for isOn in [false, true] {
            try Data(toml(isOn).utf8).write(to: store.url)
            store.load()
        }
        XCTAssertTrue(spin(30) { mac.center.observers == 3 }, "with the window's two")
        settle()
        XCTAssertEqual(reads.withLock { $0 }, ["DCIM"], "it is read while macOS ejects it")
        // It stays: another one that is put in there is looked at again.
        silent.release()
        XCTAssertTrue(spin(30) { controller.ejectButtons.first??.isEnabled == true })
        controller.window?.close()
        mac.pull(card)
        mac.plug(card)
        opens("the next one")
    }

    /// A card is looked at a second after it was put in, no sooner: it may be pulled at once.
    func testACardIsNotLookedAtAtOnce() throws {
        XCTAssertEqual(CardWatch.Hooks().delay, 1)
        try launch(delay: 600)
        let looks = mac.looks
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        staysClosed("not yet")
        XCTAssertEqual(mac.looks, looks)
    }

    /// Two cards in one second, as with a reader for two: once, with both.
    func testTwoCardsOpenItOnce() throws {
        try launch()
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { isOpen && delegate.importer?.boxes.count == 2 })
        delegate.importer?.window?.close()
        staysClosed("once")
    }

    /// Somebody culls the first card while the second is put in: in full screen, or with the app in front, the viewer says so and
    /// the window stays away. While they step, a slideshow plays or something is asked, nothing comes.
    func testItDoesNotCoverAPhoto() throws {
        try launch()
        let viewer = try viewer(), photos = writeSequence(4, width: 90, height: 60)
        viewer.quietTime = 0
        viewer.open([photos[0]])
        XCTAssertTrue(spin(30) { viewer.displayedFile != nil && !viewer.isListingPendingForTests })
        func says(_ name: String, line: UInt = #line) {
            XCTAssertTrue(spin(30) { toastText(viewer) == "“\(name)” is in: ⇧⌘I opens the import window" }, toastText(viewer) ?? "", line: line)
            XCTAssertFalse(isOpen, line: line)
        }
        isActive = true
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        says("EOS_A")
        isActive = false
        viewer.perform(.fullscreen)
        try mac.put("EOS_B", ["DCIM/B.JPG"])
        says("EOS_B")
        XCTAssertNil(delegate.importer, "it is not even made")
        viewer.perform(.fullscreen)
        // Stepping, then not any more.
        viewer.quietTime = 1_000
        viewer.perform(.next)
        try mac.put("EOS_C", ["DCIM/C.JPG"])
        staysClosed("while somebody steps")
        XCTAssertNotEqual(toastText(viewer), "“EOS_C” is in: ⇧⌘I opens the import window")
        // It goes and comes again before anybody is told: that is one card.
        let twice = mac.mounts.appendingPathComponent("EOS_C", isDirectory: true)
        mac.pull(twice)
        mac.plug(twice)
        settle()
        isActive = true
        viewer.quietTime = 0
        says("EOS_C")
        isActive = false
        try mac.put("EOS_C2", ["DCIM/C.JPG"])
        opens("after the last step")
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        let card = try mac.put("EOS_D", ["DCIM/D.JPG"])
        staysClosed("during a slideshow")
        mac.pull(card)
        settle()
        viewer.perform(.slideshow)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        staysClosed("the card went meanwhile")
        // Something is asked, and a menu is open.
        viewer.isOpenPanelUp = { true }
        try mac.put("EOS_F", ["DCIM/F.JPG"])
        staysClosed("during the open panel")
        viewer.isOpenPanelUp = { false }
        opens("after the panel")
        try mac.put("EOS_G", ["DCIM/G.JPG"])
        let end = Date() + 0.5
        while Date() < end { RunLoop.main.run(mode: .eventTracking, before: end) }
        XCTAssertFalse(isOpen, "a menu is open")
        opens("the menu is closed")
        // A sheet of another window, such as the reset of the Settings, asks something too.
        let settings = AskingWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        settings.isReleasedWhenClosed = false
        settings.asks = true
        try mac.put("EOS_I", ["DCIM/I.JPG"])
        staysClosed("during a sheet")
        settings.asks = false
        opens("after the sheet")
        // Full screen on another Space, or behind another app's window: nobody sees what the viewer says, and nothing is covered.
        viewer.perform(.fullscreen)
        isSeen = false
        try mac.put("EOS_J", ["DCIM/J.JPG"])
        opens("the viewer is not seen")
        XCTAssertNotEqual(toastText(viewer), "“EOS_J” is in: ⇧⌘I opens the import window")
        isSeen = true
        viewer.perform(.fullscreen)
        // The window is open: it shows the card itself, and the viewer says nothing.
        isActive = true
        delegate.showImport()
        try mac.put("EOS_H", ["DCIM/H.JPG"])
        XCTAssertTrue(spin(30) { delegate.importer?.boxes.contains { $0.title.hasPrefix("EOS_H") } == true })
        settle()
        XCTAssertNotEqual(toastText(viewer), "“EOS_H” is in: ⇧⌘I opens the import window")
        delegate.importer?.window?.close()
        // Without a photo there is nothing to cover.
        viewer.showEmpty(nil)
        viewer.close()
        try mac.put("EOS_E", ["DCIM/E.JPG"])
        opens("no photo is shown")
    }

    private final class AskingWindow: NSWindow {
        var asks = false
        private let question = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        override var attachedSheet: NSWindow? { asks ? question : nil }
    }

    /// Nobody asked for the window: it takes no key and no focus, from no app, and stays below a window that is typed in. Opened with its
    /// key it has both.
    func testTheWindowTakesNoFocus() throws {
        typealias Rise = ImportWindowController.Rise
        final class Spy: NSWindow {
            var orders: [String] = []
            override func makeKeyAndOrderFront(_ sender: Any?) { orders.append("key") }
            override func makeKey() { orders.append("key") }
            override func makeMain() { orders.append("main") }
            override func orderFront(_ sender: Any?) { orders.append("front") }
            override func orderFrontRegardless() { orders.append("front") }
            override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) { orders.append("\(place == .below ? "below" : "above") \(other)") }
        }
        try launch()
        let viewer = try viewer(), settings = Spy(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        settings.isReleasedWhenClosed = false
        XCTAssertEqual(Rise(byItself: true, key: nil), .front, "another app is in front")
        XCTAssertEqual(Rise(byItself: true, key: viewer.window), .front)
        XCTAssertEqual(Rise(byItself: true, key: settings), .below(settings.windowNumber))
        for key in [nil, viewer.window, settings] { XCTAssertEqual(Rise(byItself: false, key: key), .asked) }
        for (rise, order) in [(Rise.front, "front"), (.below(7), "below 7")] {
            let window = Spy(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            rise.show(window)
            XCTAssertEqual(window.orders, [order])
        }
        XCTAssertFalse(NSApp.isActive)
        try mac.put("EOS_A", ["DCIM/A.JPG"])
        XCTAssertTrue(spin(30) { isOpen })
        XCTAssertEqual(delegate.importer?.lastRise, .front)
        delegate.importer?.window?.close()
        delegate.showImport()
        XCTAssertEqual(delegate.importer?.lastRise, .asked)
    }

    /// The window was closed while its import goes on: the next card does not bring it back, and says nothing once Peekaboo quits.
    func testACardDuringAnImport() throws {
        try launch()
        let hold = Hold(), viewer = try viewer()
        defer { hold.release() }
        mac.willCopy = { $0.afterFile = { _ in hold.pass() } }
        delegate.importHooks = mac.hooks
        try mac.put("EOS_A", ["DCIM/A.JPG", "DCIM/B.JPG"])
        XCTAssertTrue(spin(30) { isOpen && delegate.importer!.importButton.isEnabled })
        let controller = try XCTUnwrap(delegate.importer)
        controller.importButton.performClick(nil)
        XCTAssertTrue(spin(30) { hold.isReached })
        controller.window?.close()
        try mac.put("EOS_B", ["DCIM/C.JPG"])
        XCTAssertTrue(spin(30) { toastText(viewer) == "“EOS_B” is in: ⇧⌘I opens the import window" }, toastText(viewer) ?? "")
        XCTAssertFalse(isOpen)
        // Unless nobody would hear of it.
        isSeen = false
        try mac.put("EOS_D", ["DCIM/E.JPG"])
        opens("the viewer is not seen")
        XCTAssertTrue(controller.isImporting)
        isSeen = true
        // Nor is anything said while Peekaboo quits, and waits for the file that is being copied.
        mac.answer = .stop
        delegate.replyToTerminate = {}
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        try mac.put("EOS_C", ["DCIM/D.JPG"])
        staysClosed("a quit")
        XCTAssertNotEqual(toastText(viewer), "“EOS_C” is in: ⇧⌘I opens the import window")
        hold.release()
        XCTAssertTrue(spin(30) { !controller.isBusy })
    }
}
