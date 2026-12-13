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
}
