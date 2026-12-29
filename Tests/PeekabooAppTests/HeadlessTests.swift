import AppKit
import CoreGraphics
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// A test run never shows a window or takes the keyboard focus: the process cannot activate, and a headless viewer is
/// ordered in (it renders, `isVisible` holds) but transparent and off every screen. Every viewer test checks this when
/// it ends; these go through each way the app puts a window on screen.
final class HeadlessTests: ViewerTestCase {
    /// Open, open a file of the browsed folder, instant and native full screen, close and Dock reopen, the drop hint.
    func testTheViewerNeverComesOnScreenNorTakesTheFocus() throws {
        let viewer = try makeViewer()
        let window = try XCTUnwrap(viewer.window)
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(window.isVisible, "a headless window is ordered in")
        assertNothingOnScreen()
        viewer.open([urls[2]])
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img02.jpg" })
        assertNothingOnScreen()

        let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
        viewer.perform(.fullscreen)
        XCTAssertFalse(window.styleMask.contains(.titled), "not in instant full screen")
        XCTAssertEqual(window.frame.size, screen.frame.size, "instant full screen has the screen's size")
        assertNothingOnScreen()
        viewer.perform(.fullscreen)
        XCTAssertTrue(window.styleMask.contains(.titled))
        viewer.perform(.fullscreenNative)
        spin(0.3)
        XCTAssertFalse(window.styleMask.contains(.fullScreen), "native full screen takes a Space on a screen")
        assertNothingOnScreen()

        window.close()
        viewer.reopen()
        XCTAssertTrue(window.isVisible)
        viewer.showEmpty(nil, ordersIn: true)
        spin(0.2)
        assertNothingOnScreen()
        assertWindowServerShowsNothing()
    }

    /// The system's memory pressure reaches neither the viewer, nor its pipeline, nor its renderer: on a busy Mac it would
    /// drop in the middle of a test what that test waits for (#268).
    func testAHeadlessViewerDoesNotHearOfMemoryPressure() throws {
        let viewer = try makeViewer()
        let renderer = try XCTUnwrap(property(viewer, "mainRenderer") as Renderer?)
        for (object, name) in [(viewer, "memoryPressure"), (renderer, "pressureSource"),
                               (viewer.pipeline, "pressureSource")] as [(Any, String)] {
            let source = try XCTUnwrap(Mirror(reflecting: object).children.first { $0.label == name }, "no \(name)").value
            XCTAssertNil(source as? DispatchSourceMemoryPressure, name)
        }
        // Another configuration keeps it so.
        var config = AppConfig.default
        config.cacheBudgetMB = 512
        viewer.apply(config)
        XCTAssertFalse(viewer.pipeline.config.monitorsMemoryPressure)
    }

    /// Instant full screen changes the app's presentation options (menu bar and Dock hidden, then shown): another
    /// headless window that is ordered in meanwhile stays where it is, off every screen.
    func testFullScreenLeavesOtherHeadlessWindowsOffScreen() throws {
        let store = ConfigStore(url: root.appendingPathComponent("other.toml"))
        let other = ViewerWindowController(configStore: store, presentation: .headless)
        defer {
            other.window?.close()
            spin(0.05)
        }
        other.showEmpty(nil, ordersIn: true)
        let frame = try XCTUnwrap(other.window?.frame)
        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)])
        viewer.perform(.fullscreen)
        spin(0.3)
        assertNothingOnScreen()
        viewer.perform(.fullscreen)
        spin(0.3)
        XCTAssertEqual(other.window?.frame, frame)
        assertNothingOnScreen()
    }

    /// When the presentation options change, AppKit moves ordered-in windows to fit the screens: onto the main one, and
    /// with a display above it to a place off every screen but not where the window was parked, where it stayed
    /// (#111). Wherever a headless window is moved (below, above or right of the displays, further left), it goes back
    /// to where it is parked, a Settings window too: its frame does not depend on the displays' arrangement.
    func testAMovedHeadlessWindowGoesBackToWhereItIsParked() throws {
        let viewer = try makeViewer()
        viewer.showEmpty(nil, ordersIn: true)
        let store = ConfigStore(url: root.appendingPathComponent("config.toml"))
        store.load()
        let settings = SettingsWindowController(store: store, updateStatus: { nil }, presentation: .headless) {}
        defer { settings.window?.close() }
        settings.show()
        let screens = NSScreen.screens.reduce(NSRect.zero) { $0.union($1.frame) }
        for window in [try XCTUnwrap(viewer.window), try XCTUnwrap(settings.window)] {
            let parked = window.frame
            XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(parked) }, Self.describe(window))
            let offEveryScreen = [NSPoint(x: screens.minX + 378, y: screens.minY - parked.height - 297),
                                  NSPoint(x: screens.minX, y: screens.maxY + 100),
                                  NSPoint(x: screens.maxX + 100, y: screens.midY),
                                  NSPoint(x: parked.minX - 5000, y: parked.minY + 300)]
            for origin in offEveryScreen {
                window.setFrameOrigin(origin)
                XCTAssertEqual(window.frame, parked, "\(Self.describe(window)) moved to \(origin)")
            }
        }
        assertNothingOnScreen()
    }

    /// The app delegate activates the app when it launches, while it presents the first frame and when it shows the
    /// Settings window: never headless.
    func testTheAppDelegateNeverActivatesTheApp() throws {
        let config = root.appendingPathComponent("launch.toml")
        try Data().write(to: config)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }

        let delegate = AppDelegate()
        delegate.presentation = .headless
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        defer { closeWindows(of: delegate) }
        XCTAssertEqual(viewer.presentation, .headless)
        // An open-documents event during launch: the first frame is presented synchronously, in an active app.
        let url = writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)
        delegate.application(NSApp, open: [url])
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "a.jpg" })
        assertNothingOnScreen()
        viewer.window?.close()
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertTrue(viewer.window?.isVisible == true, "a Dock click shows the window again")
        viewer.perform(.config)
        let settings = try XCTUnwrap(delegate.settings, "app.config opens the Settings window")
        XCTAssertEqual(settings.presentation, .headless)
        XCTAssertTrue(settings.window?.isVisible == true, "the Settings window is ordered in")
        spin(0.2)
        assertNothingOnScreen()
        assertWindowServerShowsNothing()
    }

    /// A headless viewer neither restores nor saves a window frame (#182): a frame saved under the app's autosave name
    /// does not size it, and its resizes, instant full screen included, are saved under no name, so no test leaves a
    /// size to the next tests' windows. The app's viewer keeps its autosave name.
    func testAHeadlessViewerNeitherRestoresNorSavesItsFrame() throws {
        let name = ViewerWindowController.frameAutosaveName(for: .interactive)
        XCTAssertEqual(name, "PeekabooViewer")
        XCTAssertEqual(ViewerWindowController.frameAutosaveName(for: .headless), "")
        let key = "NSWindow Frame \(name)"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let saved = NSRect(x: 100, y: 100, width: 700, height: 500)
        let other = NSWindow(contentRect: saved, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        other.saveFrame(usingName: name)
        let written = try XCTUnwrap(defaults.string(forKey: key))
        let savedSize = other.frame.size
        other.close()

        let viewer = try makeViewer()
        let window = try XCTUnwrap(viewer.window)
        XCTAssertEqual(window.frameAutosaveName, "")
        XCTAssertNotEqual(window.frame.size, savedSize, "the frame saved under \(name) sized a headless window")

        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)])
        viewer.perform(.fullscreen)
        viewer.perform(.fullscreen)
        XCTAssertEqual(window.frameAutosaveName, "", "leaving instant full screen gave the headless window a name")
        window.setContentSize(NSSize(width: 640, height: 400))
        spin(0.1)
        XCTAssertEqual(defaults.string(forKey: key), written, "a headless window's resize was saved under \(name)")
    }

    /// The app's viewer saves its frame from the start (#189): `NSWindowController.init(window:)` clears the window's
    /// autosave name on macOS 26, so the viewer names it again after taking it, not only on leaving instant full
    /// screen. Built interactive but never shown: it opens at the frame saved under the name, and a resize of the
    /// window, ordered out, is saved under it.
    func testTheInteractiveViewerSavesItsFrameFromTheStart() throws {
        let name = ViewerWindowController.frameAutosaveName(for: .interactive)
        let key = "NSWindow Frame \(name)"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let other = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 500), styleMask: [.titled, .resizable],
                             backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        other.saveFrame(usingName: name)
        let savedSize = other.frame.size
        other.close()

        let store = ConfigStore(url: root.appendingPathComponent("config.toml"))
        store.load()
        let viewer = ViewerWindowController(configStore: store, presentation: .interactive, uiState: .inMemory())
        let window = try XCTUnwrap(viewer.window)
        defer { window.close() }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frame.size, savedSize, "the frame saved under \(name) did not size the viewer")
        XCTAssertEqual(window.frameAutosaveName, name, "the interactive viewer lost its autosave name in init")
        window.setFrame(NSRect(x: 120, y: 140, width: 760, height: 520), display: false)
        spin(0.1)
        // "x y width height screen-x screen-y screen-width screen-height"
        XCTAssertEqual(defaults.string(forKey: key)?.split(separator: " ").dropFirst(2).prefix(2), ["760", "520"],
                       "the viewer's resize was not saved under \(name)")
        XCTAssertFalse(window.isVisible)
    }

    /// Out of sight, a window still renders: the viewer's frames are encoded (`Renderer.render()` skips a frame when
    /// the layer has no drawable), and its layer keeps vending drawables whose presents complete (a throttled layer
    /// would hold each `nextDrawable()` for a second, then return nil).
    func testAHeadlessWindowStillRenders() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        openAndWait(viewer, [urls[0]])
        let renderer = renderer(viewer)
        XCTAssertNotEqual(renderer.lastPath, "background")
        viewer.showEmpty(nil)
        XCTAssertEqual(renderer.lastPath, "background", "the frame of the drop hint was not encoded")
        openAndWait(viewer, [urls[1]])
        XCTAssertNotEqual(renderer.lastPath, "background", "the frame of the image was not encoded")

        // Four times the layer's drawables, as fast as the run loop turns.
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let started = Trace.now()
        var longestWait = 0.0
        var completed = 0
        for i in 0..<12 {
            let asked = Trace.now()
            let drawable = try XCTUnwrap(view.metalLayer.nextDrawable(), "no drawable \(i)")
            longestWait = max(longestWait, Trace.ms(since: asked))
            let commands = try XCTUnwrap(RenderContext.shared.queue.makeCommandBuffer())
            commands.present(drawable)
            commands.addCompletedHandler { _ in DispatchQueue.main.async { completed += 1 } }
            commands.commit()
            spin(0.005)
        }
        let total = Trace.ms(since: started)
        print(String(format: "headless drawables: 12 in %.1f ms, longest nextDrawable wait %.1f ms", total, longestWait))
        XCTAssertLessThan(total, 5000, "the layer's drawables are throttled")
        XCTAssertTrue(spin(5) { completed == 12 }, "\(completed) of 12 presents completed")
    }

    /// The window server agrees: every window of the process it has ordered in is transparent and off every display.
    private func assertWindowServerShowsNothing(file: StaticString = #filePath, line: UInt = #line) {
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = listed.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid() }
        XCTAssertFalse(windows.isEmpty, "the window server lists no window of the process", file: file, line: line)
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        for window in windows {
            let number = window[kCGWindowNumber as String] ?? "?"
            XCTAssertEqual((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, 0,
                           "window \(number) is not transparent", file: file, line: line)
            guard let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
            for display in displays.prefix(Int(count)) where CGDisplayBounds(display).intersects(bounds) {
                XCTFail("window \(number) is on display \(display) at \(bounds)", file: file, line: line)
            }
        }
    }
}
