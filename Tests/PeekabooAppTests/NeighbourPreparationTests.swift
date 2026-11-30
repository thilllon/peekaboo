import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Browsing forwards at about 3 Hz (#147): every step finds the next image prepared, makes one GPU image (the new
/// next-but-one, off the main thread) and evicts one, keeps ±1 and +2 prepared, and frees no GPU image on the main
/// thread. A step back finds the image just left prepared, with its fit canvas.
final class NeighbourPreparationTests: ViewerTestCase {
    func testEachForwardStepMakesOneGPUImageAndEvictsOne() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(14, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        let r = renderer(viewer)
        let pipeline = viewer.pipeline
        func prepared(_ offsets: [Int]) -> Bool {
            offsets.allSatisfy { offset in
                let j = pipeline.index + offset
                guard pipeline.files.indices.contains(j), let best = pipeline.best(for: pipeline.files[j]) else { return false }
                return best.tier != .preview && r.isPrepared(best)
            }
        }
        XCTAssertTrue(spin(10) { prepared([1, 2]) }, "the neighbours of the first image")
        let freedOnMain = GPUImage.freedOnMainThread
        for step in 1...9 {
            let before = r.preparedStats
            let started = Date()
            viewer.perform(.next)
            XCTAssertEqual(viewer.displayedFile, pipeline.currentFile, "step \(step): the next image was not ready")
            XCTAssertTrue(spin(10) { prepared([-1, 1, 2]) }, "step \(step): ±1 and +2 prepared")
            // About 3 Hz, so that the steps are not a skim (which prepares nothing).
            spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
            guard step >= 2 else { continue }
            XCTAssertEqual(r.preparedStats.made - before.made, 1, "step \(step): GPU images made")
            XCTAssertEqual(r.preparedStats.evicted - before.evicted, 1, "step \(step): GPU images evicted")
        }
        spin(0.4)   // retired images are freed 20 ms after they were let go
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "a GPU image was freed on the main thread")
    }

    /// A step against the direction of travel (back one photo, an A/B comparison) finds the photo just left with its fit
    /// canvas: its first frame only presents, as a step forwards does. Every prepared neighbour keeps its canvas.
    func testAStepBackIsAPresentOnlyFrame() throws {
        let viewer = try makeViewer()
        // Larger than the window (the fit view is a reduction), small enough that the screen tier is the whole image.
        let urls = writeSequence(12, width: 3000, height: 2000)
        openAndWait(viewer, [urls[0]])
        let r = renderer(viewer)
        let pipeline = viewer.pipeline
        func ready(_ offsets: [Int]) -> Bool {
            offsets.allSatisfy { offset in
                let j = pipeline.index + offset
                guard pipeline.files.indices.contains(j), let best = pipeline.best(for: pipeline.files[j]) else { return false }
                return best.tier != .preview && r.isPrepared(best)
            }
        }
        XCTAssertTrue(spin(10) { ready([1, 2]) }, "the neighbours of the first image")
        /// The fit canvas of the photo `offset` away is rendered (it lands with its pyramid level).
        func canvas(_ offset: Int) -> Bool {
            let j = pipeline.index + offset
            guard pipeline.files.indices.contains(j), let best = pipeline.best(for: pipeline.files[j]) else { return false }
            return r.gpuImageForTests(best)?.fitCanvas != nil
        }
        for (k, action) in [Action.next, .next, .next, .previous, .next, .previous, .previous].enumerated() {
            let started = Date()
            XCTAssertTrue(spin(10) { canvas(action == .next ? 1 : -1) }, "step \(k): no fit canvas for its photo")
            viewer.perform(action)
            XCTAssertEqual(viewer.displayedFile, pipeline.currentFile, "step \(k): not shown in its frame")
            XCTAssertEqual(r.lastPath, "canvas", "step \(k) (\(action.id))")
            XCTAssertFalse(r.lastFrameRasterised, "step \(k) (\(action.id)): its first frame ran a resampling pass")
            XCTAssertTrue(spin(10) { ready([-1, 1]) }, "step \(k): ±1 prepared")
            spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
        }
    }

    /// Closing the window (the app stays resident) gives back what the renderer holds for other photos: the prepared
    /// neighbours with their pyramids and fit canvases, each canvas the drawable's size.
    func testClosingTheWindowLetsTheRendererGoOfTheNeighbours() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        let r = renderer(viewer)
        let pipeline = viewer.pipeline
        func neighbours() -> [DecodedImage] {
            [1, 3].compactMap { pipeline.best(for: pipeline.files[$0]) }.filter { $0.tier != .preview }
        }
        XCTAssertTrue(spin(10) { neighbours().count == 2 && neighbours().allSatisfy(r.isPrepared) }, "the neighbours were not prepared")
        let prepared = neighbours()
        viewer.window?.close()
        XCTAssertFalse(prepared.contains(where: r.isPrepared), "the renderer keeps the neighbours of a closed window")
    }
}
