import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The high-quality pass's settings (#114): `[view] resample_filter`, `sharpness` and `anti_ringing` reach the renderer,
/// and a changed file applies at once. What each kernel draws is `PeekabooRenderTests.testEveryKernelMatchesItsCPUResample`.
final class ResampleSettingsTests: ViewerTestCase {
    func testTheSettingsReachTheRenderer() throws {
        let viewer = try makeViewer(toml: "[view]\nresample_filter = \"crisp\"\nsharpness = 1.5\nanti_ringing = false\n")
        XCTAssertEqual(renderer(viewer).settings.filter, .crisp)
        XCTAssertEqual(renderer(viewer).settings.sharpness, 1.5)
        XCTAssertFalse(renderer(viewer).settings.antiRinging)
        var config = AppConfig.default
        config.resampleFilter = .soft
        viewer.apply(config)
        XCTAssertEqual(renderer(viewer).settings.filter, .soft)
        XCTAssertEqual(renderer(viewer).settings.sharpness, 0)
        XCTAssertTrue(renderer(viewer).settings.antiRinging)
        viewer.apply(AppConfig.default)
        XCTAssertEqual(renderer(viewer).settings, RenderSettings(), "the built-in defaults are the renderer's")
    }
}
