import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Applying a (re)loaded configuration to a running viewer.
final class ConfigReloadTests: ViewerTestCase {
    /// `app.reload_config` with no image open reports a broken config instead of "Config reloaded".
    func testReloadWithoutAnImageReportsTheError() throws {
        let viewer = try makeViewer(toml: "[view]\nbackground = \"gray\"\n")
        try Data("[keys]\n\"z\" = \"nav.nxt\"\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        viewer.perform(.reloadConfig)
        let toast = try XCTUnwrap(toastText(viewer))
        XCTAssertNotEqual(toast, "Config reloaded")
        XCTAssertTrue(toast.contains("nav.nxt"), toast)
    }

    /// Skipped unknown keys are named after a reload with no image open too.
    func testReloadWithoutAnImageNamesSkippedKeys() throws {
        let viewer = try makeViewer()
        try Data("[view]\nupscale_filter = \"lanczos\"\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        viewer.perform(.reloadConfig)
        let toast = try XCTUnwrap(toastText(viewer))
        XCTAssertTrue(toast.hasPrefix("Config reloaded · "), toast)
        XCTAssertTrue(toast.contains("view.upscale_filter"), toast)
    }

    /// A reload (for any other change) keeps the keep-zoom toggle the user set with `zoom.keep`.
    func testReloadKeepsTheKeepZoomToggle() throws {
        let viewer = try makeViewer()
        viewer.perform(.zoomKeep)
        XCTAssertTrue(renderer(viewer).keepZoom)
        var config = AppConfig.default
        config.background = "gray"
        viewer.apply(config)
        XCTAssertTrue(renderer(viewer).keepZoom, "a config reload switched keep-zoom off")
        config.keepZoom = true
        viewer.apply(config)
        viewer.perform(.zoomKeep)
        XCTAssertFalse(renderer(viewer).keepZoom)
        viewer.apply(config)
        XCTAssertFalse(renderer(viewer).keepZoom, "an unchanged keep_zoom overrode the user's toggle")
        config.keepZoom = false
        viewer.apply(config)
        XCTAssertFalse(renderer(viewer).keepZoom)
    }

    /// `view.fit = "shrink"` (#113): a photo smaller than the window shows at 100 % instead of enlarged, the one on screen
    /// as the setting applies too; `zoom.fit` goes to that fit, `zoom.toggle` from there enlarges it, and `always` brings
    /// the enlarging fit back.
    func testShrinkOnlyFitShowsASmallPhotoAtActualSize() throws {
        let viewer = try makeViewer()
        let small = writeImage(folder.appendingPathComponent("small.jpg"), width: 48, height: 32, gray: 0.4)
        openAndWait(viewer, [small])
        let r = renderer(viewer)
        XCTAssertEqual(r.zoomMode, .fit)
        XCTAssertGreaterThan(r.effectiveScale, 1, "the default fit enlarges a small photo")

        var config = AppConfig.default
        config.fit = .shrink
        viewer.apply(config)
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        XCTAssertEqual(r.effectiveScale, 1)
        viewer.perform(.zoomToggle)
        XCTAssertEqual(r.zoomMode, .fit, "the toggle enlarges what 100 % already shows")
        viewer.perform(.zoomFit)
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        viewer.perform(.zoomActual)
        viewer.apply(config)
        XCTAssertEqual(r.zoomMode, .scale(1), "an unchanged setting kept a zoom the user set")

        config.fit = .always
        viewer.apply(config)
        XCTAssertEqual(r.zoomMode, .scale(1), "a zoom the user set stays")
        viewer.perform(.zoomFit)
        XCTAssertEqual(r.zoomMode, .fit)
        XCTAssertGreaterThan(r.effectiveScale, 1)
    }

    /// With `keep_zoom = true`, a photo opens at the zoom mode on screen, so the first one of a launch with `fit =
    /// "shrink"` in the file must open at the shrink-only fit too (the config applies before any photo is open): a small
    /// photo shows at 100 %, and so does the next one.
    func testShrinkOnlyFitAppliesBeforeTheFirstPhotoUnderKeepZoom() throws {
        let viewer = try makeViewer(toml: "[view]\nfit = \"shrink\"\nkeep_zoom = true\n")
        let first = writeImage(folder.appendingPathComponent("a.jpg"), width: 48, height: 32, gray: 0.4)
        writeImage(folder.appendingPathComponent("b.jpg"), width: 40, height: 30, gray: 0.6)
        openAndWait(viewer, [first])
        let r = renderer(viewer)
        XCTAssertTrue(r.keepZoom)
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        XCTAssertEqual(r.effectiveScale, 1)
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "b.jpg" && viewer.shownTierForTests != nil })
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        XCTAssertEqual(r.effectiveScale, 1)
    }
}
