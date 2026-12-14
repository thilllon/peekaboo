import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The inspection overlays (#116): `view.histogram` (⌥H), `view.clipping` (⌥C), `view.focus_peaking` (⌥F) and
/// `view.exposure_boost` (⌥E, by `[view] exposure_boost` stops) turn each on and off for the session without writing
/// the file, and reach the renderer (compare's panes too). What the renderer draws is `PeekabooRenderTests`'s
/// inspection tests.
final class InspectionOverlayTests: ViewerTestCase {
    private var configURL: URL { root.appendingPathComponent("config.toml") }
    private let overlays: [(action: Action, key: Int, letter: String, title: String, flag: (RenderSettings) -> Bool)] = [
        (.histogram, kVK_ANSI_H, "h", "Show Histogram", { $0.histogram }),
        (.clipping, kVK_ANSI_C, "c", "Show Clipping", { $0.clipping }),
        (.focusPeaking, kVK_ANSI_F, "f", "Show Focus Peaking", { $0.focusPeaking }),
        (.exposureBoost, kVK_ANSI_E, "e", "Brighten View", { $0.exposureBoost }),
    ]

    /// Each action flips its overlay for the session (an image open or not) and says so, saying that it is computed from
    /// the image on screen; a reload keeps them, and nothing is written.
    func testTheActionsTurnTheOverlaysOnAndOffForTheSession() throws {
        let viewer = try makeViewer()
        XCTAssertFalse(renderer(viewer).settings.inspects, "off by default")
        let toasts = ["Histogram: on (of the image on screen)", "Clipping: on (as displayed: red at white, blue at black)",
                      "Focus peaking: on (sharp edges on screen in green)",
                      "Exposure boost: +1 EV (the view only; the file is unchanged)"]
        for (overlay, toast) in zip(overlays, toasts) {
            XCTAssertTrue(viewer.canPerform(overlay.action, plainKeyEquivalent: false, keyWindow: nil), "with no image too")
            XCTAssertEqual(viewer.menuState(for: overlay.action), .off)
            viewer.perform(overlay.action)
            XCTAssertTrue(overlay.flag(renderer(viewer).settings), "\(overlay.action)")
            XCTAssertEqual(toastText(viewer), toast)
            XCTAssertEqual(viewer.menuState(for: overlay.action), .on)
        }
        var config = AppConfig.default
        config.background = "gray"
        viewer.apply(config)
        XCTAssertTrue(overlays.allSatisfy { $0.flag(renderer(viewer).settings) }, "a reload turned an overlay off")
        for overlay in overlays {
            viewer.perform(overlay.action)
            XCTAssertFalse(overlay.flag(renderer(viewer).settings))
            XCTAssertEqual(viewer.menuState(for: overlay.action), .off)
        }
        XCTAssertEqual(toastText(viewer), "Exposure boost: off")
        XCTAssertFalse(renderer(viewer).settings.inspects)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "a toggle wrote a config file")
    }

    /// `[view] exposure_boost` sets the boost's stops, which the toast names; a changed value applies at once.
    func testTheExposureBoostSettingReachesTheRenderer() throws {
        let viewer = try makeViewer(toml: "[view]\nexposure_boost = 2.5\n")
        XCTAssertEqual(renderer(viewer).settings.exposureStops, 2.5)
        viewer.perform(.exposureBoost)
        XCTAssertEqual(toastText(viewer), "Exposure boost: +2.5 EV (the view only; the file is unchanged)")
        var config = AppConfig.default
        config.exposureBoost = 0.75
        viewer.apply(config)
        XCTAssertEqual(renderer(viewer).settings.exposureStops, 0.75)
        XCTAssertTrue(renderer(viewer).settings.exposureBoost, "a reload turned the boost off")
    }

    /// ⌥H, ⌥C, ⌥F and ⌥E toggle them, at fit and zoomed in (the zoomed table falls back to them); a held key toggles once.
    /// View's items show the keys, and the help overlay lists them under View. With one on, the viewer's frames draw the
    /// overlays once their pipelines are made (on a utility thread, the frames before drawing without them); compare's
    /// panes draw them too.
    func testTheKeysTheMenuAndTheFrames() throws {
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let viewMenu = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        let help = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "View" })
        for overlay in overlays {
            XCTAssertEqual(KeyLabels.menuChord(for: overlay.action, in: Keymap.default),
                           KeyChord(key: overlay.letter, modifiers: .option))
            XCTAssertEqual(KeyLabels.title(overlay.action), overlay.title)
            let item = try XCTUnwrap(viewMenu.items.first { ($0.representedObject as? ActionBox)?.action == overlay.action })
            XCTAssertEqual(item.title, overlay.title)
            XCTAssertEqual(item.keyEquivalent, overlay.letter)
            XCTAssertEqual(item.keyEquivalentModifierMask, [.option])
            XCTAssertTrue(help.lines.contains { $0.title == overlay.title }, "\(help.lines)")
        }

        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 1200, height: 800, gray: 0.4),
                             writeImage(folder.appendingPathComponent("b.jpg"), width: 1200, height: 800, gray: 0.6)])
        XCTAssertFalse(renderer(viewer).holdsInspectionResources)
        for overlay in overlays {
            XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: overlay.key, characters: overlay.letter, modifiers: .option)))
            XCTAssertTrue(overlay.flag(renderer(viewer).settings), "\(overlay.action)")
        }
        XCTAssertTrue(spin(10) { self.renderer(viewer).holdsInspectionResources }, "no frame drew the overlays")
        viewer.perform(.zoomSet(4))
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
        let histogram = overlays[0]
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: histogram.key, characters: "h", modifiers: .option)))
        XCTAssertFalse(renderer(viewer).settings.histogram)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: histogram.key, characters: "h", isRepeat: true,
                                               modifiers: .option)))
        XCTAssertFalse(renderer(viewer).settings.histogram, "an auto-repeat toggled the histogram again")

        viewer.perform(.compare(2))
        let compare = try XCTUnwrap(viewer.comparePanesForTests)
        XCTAssertTrue(spin(10) { compare.renderers.allSatisfy { $0.holdsInspectionResources } }, "a pane drew no overlay")
        XCTAssertTrue(compare.renderers.allSatisfy { $0.settings.clipping && !$0.settings.histogram })
        viewer.perform(.compare(2))
        for overlay in overlays.dropFirst() { viewer.perform(overlay.action) }
        XCTAssertFalse(renderer(viewer).settings.inspects)
        XCTAssertFalse(renderer(viewer).holdsInspectionResources, "held with every overlay off")
    }
}
