import Metal
import QuartzCore
import XCTest
@testable import PeekabooCore
@testable import PeekabooRender

/// The prepared neighbours (#147): a step to the next image makes one GPU image and evicts one, off the main thread,
/// frees nothing on the main thread, and a pyramid publishes its levels in at most two main-queue turns.
final class PreparedNeighbourTests: XCTestCase {
    private var pool: PixelBufferPool!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        pool = PixelBufferPool(device: device)
    }

    private func image(_ w: Int, _ h: Int, shade: UInt8) -> DecodedImage {
        let pixels = pool.make(width: w, height: h, layout: .bgra8, alpha: .opaque, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
        memset(pixels.baseAddress, Int32(shade), pixels.bytesPerRow * h)
        return DecodedImage(pixels: pixels, tier: .screen, fullWidth: w * 2, fullHeight: h * 2, orientation: .up, isHDR: false,
                            decodeNanos: 0)
    }

    private func spin(_ seconds: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return condition()
    }

    private func renderer() -> Renderer {
        let r = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        r.setViewSize(CGSize(width: 320, height: 200), backingScale: 2)
        return r
    }

    /// As the viewer browses forwards: show image c, then prepare c+2, c−1 and c+1 (the likeliest last). Once the
    /// neighbours are in, every step makes one GPU image (c+2, off the main thread) and evicts one (c−2), keeps ±1 and
    /// +2 prepared, and frees no GPU image on the main thread.
    func testAForwardStepMakesOneGPUImageAndEvictsOne() {
        let r = renderer()
        let images = (0..<12).map { image(800, 500, shade: UInt8(20 * $0)) }
        let freedOnMain = GPUImage.freedOnMainThread
        for c in 1..<10 {
            let before = r.preparedStats
            r.setImage(images[c], key: c)
            _ = r.renderOffscreen(format: .bgra8Unorm)
            r.prepare([images[c + 2], images[c - 1], images[c + 1]])
            XCTAssertTrue(spin { [c - 1, c + 1, c + 2].allSatisfy { r.isPrepared(images[$0]) } }, "step \(c): neighbours")
            XCTAssertTrue(spin { r.isPyramidComplete(for: images[c + 2]) })
            guard c >= 3 else { continue }
            XCTAssertEqual(r.preparedStats.made - before.made, 1, "step \(c): one GPU image made")
            XCTAssertEqual(r.preparedStats.evicted - before.evicted, 1, "step \(c): one evicted")
            XCTAssertFalse(r.isPrepared(images[c - 2]), "step \(c): the image two back is the one evicted")
        }
        // Retired images are freed on the utility queue 20 ms after they were let go.
        _ = spin(0.4) { false }
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "a GPU image was freed on the main thread")
    }

    /// `Retire.now` frees what it is given off the main thread even while the caller still holds it for a while in the
    /// same turn (a local of the evicting loop, in a debug build or on a busy machine): the queue drops it only after
    /// that turn, so the caller's release is never the last one.
    func testRetireNowFreesOffTheMainThreadWhileTheCallerStillHoldsIt() {
        final class Probe {
            let freed: (Bool) -> Void
            init(_ freed: @escaping (Bool) -> Void) { self.freed = freed }
            deinit { freed(Thread.isMainThread) }
        }
        let lock = NSLock()
        var onMain: Bool?
        let done = expectation(description: "freed")
        do {
            let probe = Probe { main in
                lock.withLock { onMain = main }
                done.fulfill()
            }
            Retire.now(probe)
            usleep(20_000)   // the caller's reference outlives the call
            withExtendedLifetime(probe) {}
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(lock.withLock { onMain }, false, "freed on the main thread: the caller's release was the last one")
    }

    /// A key press that comes before the neighbour's GPU image lands makes it itself; the one made off the main thread
    /// is dropped when it lands (off the main thread too), and the image keeps the GPU image it is shown with.
    func testAShowBeforeThePreparedImageLandsMakesItsOwn() {
        let r = renderer()
        let a = image(800, 500, shade: 10), b = image(800, 500, shade: 200)
        r.setImage(a, key: "a")
        let freedOnMain = GPUImage.freedOnMainThread
        r.prepare([b])
        r.setImage(b, key: "b")   // in the same turn: before the made one can land
        let shown = r.gpuImageForTests(b)
        XCTAssertNotNil(shown)
        _ = spin(0.3) { false }
        XCTAssertTrue(r.gpuImageForTests(b) === shown, "the duplicate replaced the shown GPU image")
        XCTAssertEqual(r.preparedStats.made, 2, "a and b, made once each where they were shown")
        _ = spin(0.3) { false }
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0)
    }

    /// Images without a colour table share one buffer, and a pyramid hands its levels to the main thread once the level
    /// the view waits for is built and once at the end, not once per level.
    func testSharedEmptyTableAndBatchedLevelPublishes() throws {
        let r = renderer()
        let first = image(4096, 4096, shade: 90), second = image(2048, 1024, shade: 30)
        let turns = GPUImage.publishTurns
        r.setImage(first, key: "first")
        _ = r.renderOffscreen(format: .bgra8Unorm)   // the fit view waits for its level
        XCTAssertTrue(spin(10) { r.isPyramidComplete(for: first) })
        let g = try XCTUnwrap(r.gpuImageForTests(first))
        XCTAssertGreaterThanOrEqual(g.maxLevel - g.firstLevel, 5, "a pyramid of several levels")
        XCTAssertLessThan(g.wantedLevel(f: 1 / r.effectiveScale), g.maxLevel, "the view waits for a level below the last")
        // The level the view waits for comes first, in a turn of its own; the rest with the last level.
        XCTAssertEqual(GPUImage.publishTurns - turns, 2, "one turn per level, or the waited-for level came last")
        r.prepare(second)
        XCTAssertTrue(spin { r.isPrepared(second) })
        let h = try XCTUnwrap(r.gpuImageForTests(second))
        XCTAssertTrue(g.lut === h.lut, "each image made its own empty colour table")
    }
}
