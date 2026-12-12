import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The pixel grid (#112): `[view] pixel_grid` reaches the renderer, and `view.pixel_grid` (`'`, View › Show Pixel Grid)
/// turns it on and off for the session without writing the file. Where the renderer draws it (from a zoom of 800 %, at
/// full resolution only, never at fit or fill) is `PeekabooRenderTests.testThePixelGridDrawsFrom800PercentOnly` and
/// `testThePixelGridIsNotDrawnAtFitOrFill`.
final class PixelGridTests: ViewerTestCase {
    private var configURL: URL { root.appendingPathComponent("config.toml") }

    /// On by default; the file turns it off, and a changed value applies at once.
    func testTheSettingReachesTheRenderer() throws {
        let viewer = try makeViewer(toml: "[view]\npixel_grid = false\n")
        XCTAssertFalse(renderer(viewer).settings.pixelGrid)
        XCTAssertEqual(viewer.menuState(for: .pixelGrid), .off)
        viewer.apply(AppConfig.default)
        XCTAssertTrue(renderer(viewer).settings.pixelGrid, "the built-in default")
        XCTAssertEqual(viewer.menuState(for: .pixelGrid), .on)
    }

    /// The action flips it for the session (any time, an image open or not) and says so; a reload for another change
    /// keeps the user's choice, a changed `pixel_grid` overrides it, and nothing is written.
    func testTheActionTurnsTheGridOnAndOffForTheSession() throws {
        let viewer = try makeViewer()
        XCTAssertTrue(renderer(viewer).settings.pixelGrid, "on by default")
        XCTAssertTrue(viewer.canPerform(.pixelGrid, plainKeyEquivalent: false, keyWindow: nil), "with no image too")
        viewer.perform(.pixelGrid)
        XCTAssertFalse(renderer(viewer).settings.pixelGrid)
        XCTAssertEqual(toastText(viewer), "Pixel grid: off")
        XCTAssertEqual(viewer.menuState(for: .pixelGrid), .off)
        var config = AppConfig.default
        config.background = "gray"
        viewer.apply(config)
        XCTAssertFalse(renderer(viewer).settings.pixelGrid, "a reload for another change turned the grid back on")
        config.pixelGrid = false
        viewer.apply(config)
        viewer.perform(.pixelGrid)
        XCTAssertTrue(renderer(viewer).settings.pixelGrid)
        XCTAssertEqual(toastText(viewer), "Pixel grid: on (from 800 %, not at fit or fill)")
        XCTAssertEqual(viewer.menuState(for: .pixelGrid), .on)
        viewer.apply(config)
        XCTAssertTrue(renderer(viewer).settings.pixelGrid, "an unchanged pixel_grid overrode the user's toggle")
        viewer.perform(.pixelGrid)
        config.pixelGrid = true
        viewer.apply(config)
        XCTAssertTrue(renderer(viewer).settings.pixelGrid, "a changed pixel_grid applies")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "the toggle wrote a config file")
    }

    /// `'` toggles it, at fit and zoomed in (the zoomed table falls back to it); a held key toggles it once. View › Show
    /// Pixel Grid shows the key, the help overlay lists it under View.
    func testTheKeyTheMenuAndTheHelpToggleTheGrid() throws {
        XCTAssertEqual(KeyLabels.menuChord(for: .pixelGrid, in: Keymap.default), KeyChord(key: "'"))
        XCTAssertEqual(KeyLabels.title(.pixelGrid), "Show Pixel Grid")
        let help = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "View" })
        XCTAssertTrue(help.lines.contains { $0.keys == "'" && $0.title == "Show Pixel Grid" }, "\(help.lines)")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let viewMenu = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        let item = try XCTUnwrap(viewMenu.items.first { ($0.representedObject as? ActionBox)?.action == .pixelGrid })
        XCTAssertEqual(item.title, "Show Pixel Grid")
        XCTAssertEqual(item.keyEquivalent, "'")
        XCTAssertEqual(item.keyEquivalentModifierMask, [])

        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 1200, height: 800, gray: 0.4)])
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_Quote, characters: "'")))
        XCTAssertFalse(renderer(viewer).settings.pixelGrid)
        viewer.perform(.zoomSet(8))
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_Quote, characters: "'")))
        XCTAssertTrue(renderer(viewer).settings.pixelGrid)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_Quote, characters: "'", isRepeat: true)))
        XCTAssertTrue(renderer(viewer).settings.pixelGrid, "an auto-repeat toggled the grid again")
    }
}
