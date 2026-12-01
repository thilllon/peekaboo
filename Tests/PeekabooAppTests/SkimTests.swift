import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Key auto-repeat navigation (skimming) and what follows it.
final class SkimTests: ViewerTestCase {
    /// A neighbour whose sharp tier was cached before the skim gets its fit canvas once the skim ends, so the
    /// first step afterwards is a present-only frame.
    func testNeighboursArePreparedOnceSkimmingEnds() throws {
        let viewer = try makeViewer()
        // Larger than the window (the fit view is a reduction). On a display over 1500 device pixels wide the screen
        // tier is the whole image; on CI's 1024 × 768 one it is half of it.
        let urls = writeSequence(12, width: 3000, height: 2000)
        openAndWait(viewer, [urls[0]])
        spin(0.6)
        // Two steps 400 ms apart: the screen window reaches three images ahead of img02.
        for _ in 0..<2 {
            viewer.perform(.next)
            spin(0.4)
        }
        let ahead = viewer.pipeline.files[3...5]
        XCTAssertTrue(spin(5) { ahead.allSatisfy { viewer.pipeline.cachedTiers(for: $0).contains(.screen) } },
                      "the screen window was not prefetched")
        let r = renderer(viewer)
        let next = viewer.pipeline.files[5]
        /// img05 is prepared: its fit canvas is rendered (it lands with its pyramid level).
        func nextIsPrepared() -> Bool {
            guard let best = viewer.pipeline.best(for: next) else { return false }
            return r.gpuImageForTests(best)?.fitCanvas != nil
        }

        // Hold →: two auto-repeats 33 ms apart (img03, img04), then key-up. img05 was cached at img02, where it was
        // not a neighbour to prepare. Each step shows its cached screen tier in its own turn, where it is checked: a
        // full tier may replace it moments later (one the view asks for where the screen tier holds fewer pixels than
        // the fit view shows, or a pause's speculative one where the screen tier is a reduction).
        for name in ["img03.jpg", "img04.jpg"] {
            viewer.perform(.next, isRepeat: true)
            XCTAssertEqual(viewer.displayedFile?.name, name)
            XCTAssertEqual(viewer.shownTierForTests, .screen, "\(name): its cached screen tier, in the step's turn")
            spin(0.033)
        }
        XCTAssertEqual(viewer.pipeline.index, 4)
        // The skim is over: img05 is prepared.
        XCTAssertTrue(spin(10) { !viewer.pipeline.isSkimming && nextIsPrepared() },
                      "img05 was not prepared after the skim")

        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile?.name, "img05.jpg")
        XCTAssertEqual(r.lastPath, "canvas")
        XCTAssertFalse(r.lastFrameRasterised, "the first frame after the skim ran a resampling pass")
    }
}
