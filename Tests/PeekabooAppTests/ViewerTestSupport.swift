import AppKit
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// When a wait of `seconds` for a condition gives up. One of a second or more is for something that must happen: it ends when
/// that has happened, and its limit only ends a test that fails, so it is half a minute at least (a thread of a busy Mac may
/// get nothing done for seconds). A shorter one says how long something must not happen, and is taken as it is.
func giveUp(after seconds: TimeInterval) -> Date { Date().addingTimeInterval(seconds < 1 ? seconds : max(seconds, 30)) }

/// Runs the main run loop until `condition` holds or the time to `end` has passed; returns the condition's last value. A turn
/// counts for a tenth of a second at most: while the Mac sleeps, or a busy one stops, nothing waited for gets done either.
func spinMainRunLoop(to end: Date, until condition: () -> Bool = { false }) -> Bool {
    var last = Date(), left = end.timeIntervalSince(last)
    while !condition() {
        if left <= 0 { return condition() }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        let now = Date()
        left -= min(now.timeIntervalSince(last), 0.1)
        last = now
    }
    return true
}

/// Base class of the tests that drive a real `ViewerWindowController` (window, Metal renderer, pipeline, folder
/// watcher) on the main run loop. Skipped without a Metal device.
///
/// Nothing of a test run reaches the screen or the keyboard focus: the process can never become the active app, and
/// viewers are `.headless` (ordered in, rendering, but transparent and off every screen). Every test fails if the
/// process activated or a window became key or came on screen meanwhile (`assertNothingOnScreen`), or if it leaves a
/// viewer, Settings, import, metadata or grid window open.
class ViewerTestCase: XCTestCase {
    /// Scratch directory of the test; `folder` (the browsed images) lives inside it.
    private(set) var root: URL!
    private(set) var folder: URL!
    private(set) var viewer: ViewerWindowController? {
        didSet { if let viewer { viewersMade.append(Made(viewer: viewer)) } }
    }
    private struct Made { weak var viewer: ViewerWindowController? }
    private var viewersMade: [Made] = []
    /// Activations and windows that became key or visible during the test.
    private var focusEvents: [String] = []
    private var focusObservers: [NSObjectProtocol] = []

    /// Scroll bars lie over what scrolls, whatever this Mac's settings and mice are: with a mouse AppKit gives them room of their
    /// own some moments after the first window came. (An argument of this process, which no file keeps. A test of the others sets
    /// `scrollerStyle`.)
    private static let scrollBars: Void = {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "WhenScrolling"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }()

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        // Windows need a window-server session (none for a runner started as a daemon).
        guard CGSessionCopyCurrentDictionary() != nil else { throw XCTSkip("no window-server session") }
        Self.scrollBars
        _ = NSApplication.shared
        // No Dock icon, no menu bar, and `NSApp.activate()` does nothing: the user's focus stays where it is.
        NSApp.setActivationPolicy(.prohibited)
        watchFocus()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("peekaboo-app-tests-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Fails a test whose viewer outlives it. Closed as it is, such a viewer goes on listing its folder and reading its photos,
    /// and what the viewers of a process share (`FolderScanner.captures`) changes under the tests after it (#268).
    override func invokeTest() {
        autoreleasepool { super.invokeTest() }
        let made = viewersMade
        viewersMade = []
        XCTAssertTrue(spin(30) { made.allSatisfy { $0.viewer == nil } },
                      "the test keeps its viewer alive: does a closure that the viewer has hold the viewer?")
    }

    override func tearDown() {
        if let viewer {
            viewer.window?.close()
            spin(0.05)
        }
        viewer = nil
        // Subclasses close their own windows before this runs: one still ordered in would stay for the rest of the run.
        let open = NSApp.windows.filter {
            $0.isVisible && ($0 is ViewerWindow || $0 is SettingsWindow || $0 is MetadataPanel || $0 is GridWindow)
        }
        XCTAssertEqual(open.map(Self.describe), [], "the test left windows open")
        // Closed now: the test that left them fails, the ones after it start without them (#82).
        for window in open { window.close() }
        if let root { try? FileManager.default.removeItem(at: root) }
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers = []
        super.tearDown()
    }

    /// A headless viewer with the default configuration, or `toml` as its config file. Window state (`uiState`) is kept
    /// in memory, never in the defaults, and so are the folders' positions (`resumeStore`, none by default);
    /// `thumbnailMaker` makes the image list's thumbnails (nil: the standard one), `decoder` decodes the images.
    func makeViewer(toml: String? = nil, uiState: ViewerUIState = .inMemory(), resumeStore: ResumeStore? = nil,
                    thumbnailMaker: ThumbnailLoader.Maker? = nil,
                    decoder: ImageDecoder = ImageIODecoder()) throws -> ViewerWindowController {
        let configURL = root.appendingPathComponent("config.toml")
        if let toml { try Data(toml.utf8).write(to: configURL) }
        let store = ConfigStore(url: configURL)
        store.load()
        let viewer = ViewerWindowController(configStore: store, presentation: .headless, uiState: uiState,
                                            resumeStore: resumeStore, thumbnailMaker: thumbnailMaker, decoder: decoder)
        self.viewer = viewer
        objc_setAssociatedObject(viewer, &Self.storeKey, store, .OBJC_ASSOCIATION_RETAIN)
        return viewer
    }

    private static var storeKey = 0

    /// An app delegate, headless, with `toml` as its config file, never the user's.
    func makeDelegate(toml: String) throws -> AppDelegate {
        let config = root.appendingPathComponent("launch.toml")
        try Data(toml.utf8).write(to: config)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", config.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        let store: ConfigStore = try XCTUnwrap(property(delegate, "configStore"))
        store.load()
        return delegate
    }

    // MARK: Images

    /// Writes a solid image (`gray` 0…1) of the given size and type, with `properties` (EXIF, TIFF, …).
    @discardableResult
    func writeImage(_ url: URL, width: Int, height: Int, gray: CGFloat, type: UTType = .jpeg,
                    properties: [CFString: Any]? = nil) -> URL {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [gray, gray, gray, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // A small mark, so encoders cannot collapse the image to a constant.
        context.setFillColor(CGColor(colorSpace: space, components: [1 - gray, 0.5, gray, 1])!)
        context.fill(CGRect(x: width / 3, y: height / 3, width: max(width / 8, 1), height: max(height / 8, 1)))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary?)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "cannot write \(url.lastPathComponent)")
        return url
    }

    /// Writes an animation of 96 × 64 pixels whose `frames` show for `delay` seconds each.
    func writeGIF(_ url: URL, delay: Double, frames: Int = 4) throws -> URL {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, frames, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for i in 0..<frames {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let v = CGFloat(i) / CGFloat(frames)
            context.setFillColor(CGColor(colorSpace: space, components: [v, 1 - v, 0.5, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                                        kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// `count` JPEGs named `prefix00.jpg`, `prefix01.jpg`, … in `directory`, each with its own gray.
    @discardableResult
    func writeSequence(_ count: Int, in directory: URL? = nil, prefix: String = "img", width: Int = 1200,
                       height: Int = 800) -> [URL] {
        let directory = directory ?? folder!
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (0..<count).map { i in
            writeImage(directory.appendingPathComponent(String(format: "%@%02d.jpg", prefix, i)),
                       width: width, height: height, gray: CGFloat(i % 10) / 10 + 0.05)
        }
    }

    /// Replaces `url` the way editors save: write a hidden temporary file next to it, rename it over the original.
    func atomicallyReplace(_ url: URL, width: Int, height: Int, gray: CGFloat, type: UTType) {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".saving-\(url.lastPathComponent)")
        writeImage(temporary, width: width, height: height, gray: gray, type: type)
        XCTAssertEqual(rename(temporary.path, url.path), 0, "rename failed")
    }

    // MARK: Waiting

    /// Runs the main run loop until `condition` holds, or not (`giveUp(after:)`); returns the condition's last value.
    @discardableResult
    func spin(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        spinMainRunLoop(to: giveUp(after: seconds), until: condition)
    }

    /// Runs the main run loop for `seconds`.
    func spin(_ seconds: TimeInterval) { _ = spinMainRunLoop(to: Date().addingTimeInterval(seconds)) }

    /// Run `act` in the turn of the main thread that makes `condition` true: what that turn began has not answered yet.
    func asSoonAs(_ condition: @escaping () -> Bool, line: UInt = #line, _ act: @escaping () -> Void) {
        var done = false
        func look() { DispatchQueue.main.async { if condition() { act(); done = true } else { look() } } }
        look()
        XCTAssertTrue(spin(20) { done }, "it did not come to that", line: line)
        if !done { act() }  // (what it holds is let go)
    }

    /// Runs the main run loop until every block queued on the main queue before this call has run: a marker queued
    /// now runs after them (the queue is serial). Spinning for a while promises no such thing: on a busy machine one
    /// turn of the run loop can outlast the whole spin and serve another source (#82).
    func drainMainQueue(file: StaticString = #filePath, line: UInt = #line) {
        var drained = false
        DispatchQueue.main.async { drained = true }
        XCTAssertTrue(spin(10) { drained }, "the main queue did not drain", file: file, line: line)
    }

    /// Waits until the file operation `name`, begun when `rescanStats.compared` was `compared`, has ended, the listing after
    /// it has been compared and none is under way or due any more: the folder events of what came before bring listings of
    /// their own. What the operation asks for at its end is under way, or due, by the time it has ended.
    func waitForListing(after name: String, in viewer: ViewerWindowController, since compared: Int, line: UInt = #line) {
        XCTAssertTrue(spin(60) { !viewer.isRunningFileOperation }, "\(name) did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared && !viewer.isListingAgainForTests },
                      "no listing after \(name)", line: line)
    }

    /// Closes the windows of an app delegate the test made, once the main-queue work it queued has run: a launch
    /// without documents shows its drop hint in the next turn (#82), before the close rather than after it (where it
    /// leaves the closed viewer closed, #154). A delegate that built no window (an installing launch) costs the drain
    /// only.
    func closeWindows(of delegate: AppDelegate?) {
        guard let delegate else { return }
        drainMainQueue()
        let viewer: ViewerWindowController? = property(delegate, "viewer")
        guard delegate.settings != nil || delegate.importer != nil || viewer != nil else { return }
        delegate.settings?.window?.close()
        delegate.importer?.window?.close()
        viewer?.window?.close()
        spin(0.05)
    }

    /// Opens `urls` and waits until the folder is listed and the opened file shows a tier.
    func openAndWait(_ viewer: ViewerWindowController, _ urls: [URL], file: String? = nil,
                     line: UInt = #line) {
        viewer.open(urls)
        let expected = file ?? urls[0].lastPathComponent
        let ready = spin(10) {
            viewer.displayedFile?.name == expected && viewer.shownTierForTests != nil
                && !viewer.isListingPendingForTests
        }
        XCTAssertTrue(ready, "\(expected) was not shown", line: line)
    }

    // MARK: Focus and screen

    /// Records, until the test ends, every activation of the process and every window that becomes key or visible; a
    /// teardown block (it runs before `tearDown`, so before subclasses close their windows) then checks the state.
    private func watchFocus() {
        func record(_ name: Notification.Name, _ event: @escaping (Notification) -> String?) {
            focusObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                if let event = event(note) { self?.focusEvents.append(event) }
            })
        }
        record(NSApplication.didBecomeActiveNotification) { _ in "the test process became the active app" }
        record(NSWindow.didBecomeKeyNotification) { note in "\((note.object as? NSWindow).map(Self.describe) ?? "a window") became key" }
        record(NSWindow.didChangeOcclusionStateNotification) { note in
            guard let window = note.object as? NSWindow, window.occlusionState.contains(.visible) else { return nil }
            return "\(Self.describe(window)) came on screen"
        }
        addTeardownBlock { [weak self] in self?.assertNothingOnScreen() }
    }

    /// The process is not the active app, never was during the test, and none of its windows can be seen: every
    /// ordered-in window is transparent, off every screen and not key.
    func assertNothingOnScreen(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(focusEvents, [], file: file, line: line)
        XCTAssertFalse(NSApp.isActive, "the test process is the active app", file: file, line: line)
        let screens = NSScreen.screens.map(\.frame)
        for window in NSApp.windows where window.isVisible {
            XCTAssertEqual(window.alphaValue, 0, "\(Self.describe(window)) is not transparent", file: file, line: line)
            XCTAssertFalse(screens.contains { $0.intersects(window.frame) }, "\(Self.describe(window)) is on a screen \(screens)",
                           file: file, line: line)
            XCTAssertFalse(window.isKeyWindow, "\(Self.describe(window)) is key", file: file, line: line)
        }
    }

    /// A window, for failure messages: class, number, title, frame, alpha, and whether a controller still owns it.
    static func describe(_ window: NSWindow) -> String {
        let offScreen = (window as? ViewerWindow)?.staysOffScreen ?? (window as? SettingsWindow)?.staysOffScreen
            ?? (window as? MetadataPanel)?.staysOffScreen ?? (window as? GridWindow)?.staysOffScreen
        return "\(type(of: window)) #\(window.windowNumber) “\(window.title)” at \(window.frame) alpha \(window.alphaValue)"
            + " staysOffScreen \(offScreen.map { "\($0)" } ?? "-") controller \(window.windowController.map { "\(type(of: $0))" } ?? "none")"
    }

    // MARK: Introspection

    func renderer(_ viewer: ViewerWindowController) -> Renderer { property(viewer, "mainRenderer")! }
    func hud(_ viewer: ViewerWindowController) -> HUD { property(viewer, "hud")! }

    /// Centred HUD message (nil = hidden).
    func hudMessage(_ viewer: ViewerWindowController) -> String? {
        let text: String?? = property(hud(viewer), "messageText")
        return text ?? nil
    }

    /// The 2-px progress line is visible.
    func isLoading(_ viewer: ViewerWindowController) -> Bool {
        let layer: CALayer = property(hud(viewer), "progress")!
        return !layer.isHidden
    }

    /// Text of the last toast (it stays in its layer after fading out).
    func toastText(_ viewer: ViewerWindowController) -> String? {
        guard let box: Any = property(hud(viewer), "toast"), let layer: CATextLayer = property(box, "text") else { return nil }
        return (layer.string as? NSAttributedString)?.string
    }

    /// A key-down event for `viewer`'s window (`keyCode` from Carbon's `kVK_*`).
    func keyDown(_ viewer: ViewerWindowController, keyCode: Int, characters: String, isRepeat: Bool = false,
                 modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: viewer.window?.windowNumber ?? 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: isRepeat, keyCode: UInt16(keyCode))!
    }

    /// Stored property `label` of `object` (any access level), through `Mirror`.
    func property<T>(_ object: Any, _ label: String) -> T? {
        var mirror: Mirror? = Mirror(reflecting: object)
        while let current = mirror {
            if let child = current.children.first(where: { $0.label == label }) { return child.value as? T }
            mirror = current.superclassMirror
        }
        return nil
    }
}

/// Stands for the app's defaults value of the folders' positions (#100): every store made on it reads and writes it,
/// so a new store is the next launch. Never the defaults.
final class ResumeMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    private var written: [Data] = []

    /// Every value written, in order.
    var writes: [Data] { lock.withLock { written } }

    /// The photo `folder` was at in each value written, in order.
    func names(of folder: URL) -> [String?] {
        writes.map { ResumePositions(data: $0).position(for: ResumePositions.key(folder, volume: nil))?.name }
    }

    /// The position of `folder` (on the volume of identity `volume`) in the value written last.
    func position(of folder: URL, volume: String? = nil) -> ResumePosition? {
        ResumePositions(data: lock.withLock { value }).position(for: ResumePositions.key(folder, volume: volume))
    }

    func store() -> ResumeStore {
        ResumeStore(read: { [self] in lock.withLock { value } }, write: { [self] data in
            lock.withLock {
                value = data
                written.append(data)
            }
        })
    }
}

/// The photos a test steps to and when: a Mac that stands still between two quick steps makes a pause of them, and what comes
/// at a pause may come then, for the photo it stood on and for no other.
struct QuickSteps {
    private var steps: [(name: String, at: UInt64)] = []

    /// Before the step to `name`.
    mutating func willStep(to name: String) { steps.append((name, Trace.now())) }

    /// The photos that were on screen for `seconds` or more by now.
    func paused(for seconds: TimeInterval) -> Set<String> {
        let ends = steps.dropFirst().map(\.at) + [Trace.now()]
        return Set(zip(steps, ends).filter { Double($1 - $0.at) / 1e9 >= seconds }.map(\.0.name))
    }
}

/// Holds a rename (#125) as it is about to give the file of a name its new one, or right after it did, before the viewer knows
/// (`FileOperations.beforeRenaming` and `afterRenaming`, which the test clears as it ends), on the renaming thread.
final class RenameHold: @unchecked Sendable {
    private let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)

    init(before name: String) {
        FileOperations.beforeRenaming = { [self] url, _ in
            guard url.lastPathComponent == name else { return }
            FileOperations.beforeRenaming = nil
            reached.signal()
            _ = go.wait(timeout: .now() + 30)
        }
    }

    init(after name: String) {
        FileOperations.afterRenaming = { [self] url, _ in
            guard url.lastPathComponent == name else { return }
            FileOperations.afterRenaming = nil
            reached.signal()
            _ = go.wait(timeout: .now() + 30)
        }
    }

    var isReached: Bool { reached.wait(timeout: .now()) == .success }
    func wait() { _ = reached.wait(timeout: .now() + 30) }
    func release() { go.signal() }
}

/// Holds the listing of what `viewer` opens next once the first images are handed over (`beforeListingRest`), on the
/// listing's thread, until `release`: what shows meanwhile shows for as long as a test looks. Polling for it without holding
/// sees nothing when the main thread stops for the time the whole listing takes (#268).
final class ListingHold {
    private let go = DispatchSemaphore(value: 0)
    private let viewer: ViewerWindowController

    init(_ viewer: ViewerWindowController) {
        self.viewer = viewer
        viewer.beforeListingRest = { [go] in _ = go.wait(timeout: .now() + 60) }
    }

    func release() {
        viewer.beforeListingRest = nil
        go.signal()
    }
}

extension ViewerWindowController {
    var shownTierForTests: Tier? {
        Mirror(reflecting: self).children.first { $0.label == "shownTier" }?.value as? Tier
    }

    var isListingPendingForTests: Bool { listingPending }

    /// A listing of the folder (or folders) browsed is under way or due, after the open's own.
    var isListingAgainForTests: Bool {
        Mirror(reflecting: self).children.contains {
            ($0.label == "rescanInFlight" || $0.label == "rescanQueued") && $0.value as? Bool == true
        }
    }
}
