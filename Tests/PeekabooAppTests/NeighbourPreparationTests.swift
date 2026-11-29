import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Browsing forwards at about 3 Hz (#147): every step finds the next image prepared, makes one GPU image (the new
/// next-but-one, off the main thread) and evicts one, keeps ±1 and +2 prepared, and frees no GPU image on the main
/// thread.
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
        spin(0.4)   // retired images are freed 100 ms after they were let go
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "a GPU image was freed on the main thread")
    }
}
