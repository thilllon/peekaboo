import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The window's title names the photo on screen for the Window menu, Mission Control and VoiceOver, but setting it
/// costs the main thread 1–2 ms (#147): it follows the photo once browsing pauses, and whenever the Window menu is
/// about to show, never at every step.
final class WindowTitleTests: ViewerTestCase {
    private var delegate: AppDelegate?

    override func tearDown() {
        closeWindows(of: delegate)
        delegate = nil
        super.tearDown()
    }

    func testTheTitleFollowsThePhotoAtAPauseNotAtEveryStep() throws {
        let viewer = try makeViewer()
        // Far more than the steps' 0.2 s: a runner that stalls a step for a while still makes no pause of it.
        viewer.titleQuietTime = 1.0
        let urls = writeSequence(8, width: 1200, height: 800)
        openAndWait(viewer, [urls[0]])
        let window = try XCTUnwrap(viewer.window)
        XCTAssertTrue(spin(4) { window.title == "img00.jpg — 1/8" }, window.title)
        // Steps 0.2 s apart: no pause, the title stays.
        for _ in 0..<4 {
            viewer.perform(.next)
            spin(0.2)
            XCTAssertEqual(window.title, "img00.jpg — 1/8", "retitled at a step")
        }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
        // A pause: the photo on screen.
        XCTAssertTrue(spin(4) { window.title == "img04.jpg — 5/8" }, window.title)
    }

    /// The Window menu's delegate titles the window with the photo on screen before the menu shows.
    func testTheWindowMenuNamesThePhotoOnScreen() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        let titles = delegate.windowMenuTitles
        let menu = MainMenu.make(keymap: Keymap.default, target: delegate, windowMenu: titles)
        let windowMenu = try XCTUnwrap(menu.items.first { $0.title == "Window" }?.submenu)
        XCTAssertTrue(windowMenu.delegate === titles, "the Window menu has no delegate")

        writeSequence(4, width: 1200, height: 800)
        delegate.application(NSApp, open: [folder])
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img00.jpg" && viewer.pipeline.files.count == 4 })
        viewer.perform(.next)
        viewer.perform(.next)
        let window = try XCTUnwrap(viewer.window)
        XCTAssertNotEqual(window.title, "img02.jpg — 3/4", "titled before a pause")
        titles.menuNeedsUpdate(windowMenu)
        XCTAssertEqual(window.title, "img02.jpg — 3/4")
    }
}
