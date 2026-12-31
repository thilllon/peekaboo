import AppKit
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
    private var isActive = false, isHidden = false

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
                                             isOnScreen: { [self] in isOnScreen }, delay: delay, again: 0.05)
        delegate.isActive = { [self] in isActive }
        delegate.isHidden = { [self] in isHidden }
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
        mac.pull(try mac.put("EOS_B", ["DCIM/B.JPG"]))
        staysClosed("pulled at once")
        isHidden = true
        try mac.put("EOS_C", ["DCIM/C.JPG"])
        staysClosed("Peekaboo is hidden")
        isHidden = false
        isOnScreen = false
        try mac.put("EOS_D", ["DCIM/D.JPG"])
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
        // A card that is seen for the first time after a sleep was put in then.
        slept = 10_000
        try mac.put("EOS_E", ["DCIM/E.JPG"])
        opens("another card")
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
        viewer.quietTime = 0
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
