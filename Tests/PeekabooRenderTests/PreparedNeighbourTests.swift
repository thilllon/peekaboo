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

    private func image(_ w: Int, _ h: Int, shade: UInt8, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) -> DecodedImage {
        let pixels = pool.make(width: w, height: h, layout: .bgra8, alpha: .opaque, colorSpace: space)!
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
    /// +2 prepared, and frees no GPU image on the main thread: every evicted one is freed, off it.
    func testAForwardStepMakesOneGPUImageAndEvictsOne() {
        let r = renderer()
        // The test lets go of each image once it is evicted: only its GPU image holds its pixels then, until it is freed.
        var images: [DecodedImage?] = (0..<12).map { image(800, 500, shade: UInt8(20 * $0)) }
        func at(_ i: Int) -> DecodedImage { images[i]! }
        var evicted: [() -> PixelBuffer?] = []
        let freedOnMain = GPUImage.freedOnMainThread
        for c in 1..<10 {
            let before = r.preparedStats
            r.setImage(at(c), key: c)
            _ = r.renderOffscreen(format: .bgra8Unorm)
            r.prepare([at(c + 2), at(c - 1), at(c + 1)])
            XCTAssertTrue(spin { [c - 1, c + 1, c + 2].allSatisfy { r.isPrepared(at($0)) } }, "step \(c): neighbours")
            XCTAssertTrue(spin { r.isPyramidComplete(for: at(c + 2)) })
            guard c >= 2 else { continue }
            XCTAssertFalse(r.isPrepared(at(c - 2)), "step \(c): the image two back is the one evicted")
            weak let pixels = images[c - 2]?.pixels
            evicted.append { pixels }
            images[c - 2] = nil
            guard c >= 3 else { continue }
            XCTAssertEqual(r.preparedStats.made - before.made, 1, "step \(c): one GPU image made")
            XCTAssertEqual(r.preparedStats.evicted - before.evicted, 1, "step \(c): one evicted")
        }
        // Evicted images are freed on the utility queue once the turn that let them go is over; image 0, whose pyramid may
        // still be building when step 2 evicts it, once the pyramid's last hand-off to the main thread has run.
        XCTAssertTrue(spin { evicted.allSatisfy { $0() == nil } }, "an evicted GPU image was not freed")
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

    /// A pyramid that hands its levels to the main thread after its image was let go of (evicted while it built: the job
    /// stops at the next level and hands over what it built) takes the image there from a weak reference while the job
    /// and `Retire` drop theirs, so the hand-off's release could be the last one (#174). The order a loaded machine
    /// produced, made certain: the GPU holds the job in its first level until the image was let go of, and `Retire`
    /// drops its reference only while the hand-off runs (its queue waits behind a sentinel until then).
    func testAHandOffAfterTheImageWasLetGoFreesItOffTheMainThread() throws {
        let context = RenderContext.shared
        let event = try XCTUnwrap(context.device.makeSharedEvent())
        let gpuGate = try XCTUnwrap(context.queue.makeCommandBuffer())
        let freedOnMain = GPUImage.freedOnMainThread
        let landing = DispatchSemaphore(value: 0), dropped = DispatchSemaphore(value: 0)
        Retire.now(Sentinel { landing.wait() })
        weak var pixels: PixelBuffer?
        var handedOver = false
        do {
            let decoded = image(4096, 4096, shade: 70)
            pixels = decoded.pixels
            let g = GPUImage(image: decoded, context: context)
            g.onLevelReady = { _ in
                landing.signal()
                XCTAssertEqual(dropped.wait(timeout: .now() + 5), .success, "Retire did not drop the image")
                usleep(20_000)   // the job, which returned right after handing this over, lets go of the image too
                handedOver = true
            }
            gpuGate.encodeWaitForEvent(event, value: 1)
            gpuGate.commit()
            g.startPyramid(context: context)
            _ = spin(0.05) { false }   // meanwhile the job passes its first cancel check and waits for the GPU
            // Let go of, as an eviction does.
            Retire.now(g)
            Retire.now(Sentinel { dropped.signal() })   // dropped after `g`, on the same serial queue
            g.cancel()
        }
        event.signaledValue = 1
        guard spin(10, until: { handedOver }) else {
            landing.signal()   // never leave the queue waiting
            throw XCTSkip("the job saw the cancel before it built a level")
        }
        XCTAssertTrue(spin(10) { pixels == nil }, "the image was not freed")
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "the hand-off freed the image on the main thread")
    }

    /// A renderer freed while the pyramid of its image builds (its window closed, the end of a test) lets go of the
    /// image as an eviction does: it cancels it, so the job stops at its next level and a hand-off that still finds the
    /// image gives it to `Retire` instead of dropping the last reference on the main thread. The GPU holds the job in
    /// its first level until the renderer is gone, so the renderer's release is not the last one either.
    func testARendererFreedWhileItsPyramidBuildsLetsGoOfTheImageOffTheMainThread() throws {
        let context = RenderContext.shared
        let event = try XCTUnwrap(context.device.makeSharedEvent())
        let gpuGate = try XCTUnwrap(context.queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }   // never leave the GPU waiting
        let freedOnMain = GPUImage.freedOnMainThread
        weak var pixels: PixelBuffer?
        do {
            var r: Renderer? = renderer()
            let decoded = image(4096, 4096, shade: 70)
            pixels = decoded.pixels
            gpuGate.encodeWaitForEvent(event, value: 1)
            gpuGate.commit()
            r?.setImage(decoded, key: 0)
            let g = try XCTUnwrap(r?.gpuImageForTests(decoded))
            _ = spin(0.05) { false }   // meanwhile the job passes its first cancel check and waits for the GPU
            r = nil
            XCTAssertTrue(g.isCancelled, "the freed renderer did not let go of its image")
            // The test lets go of its reference off the main thread too: a job that starts only now ends at once.
            Retire.now(g)
        }
        event.signaledValue = 1
        XCTAssertTrue(spin(10) { pixels == nil }, "the image was not freed")
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "a GPU image was freed on the main thread")
    }

    /// The colour probe takes its GPU image from a weak reference on the main thread too, so one that lands after the
    /// image was let go of (evicted before its uncommon profile was probed) must not drop the last reference there either.
    /// The probe waits until the image was let go of, and `Retire` drops its reference only while the probe's block runs.
    func testAColourProbeAfterTheImageWasLetGoFreesItOffTheMainThread() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.rommrgb))   // a profile no other test probes
        try XCTSkipIf(ColorTransform.cached(space) != nil, "the profile was probed before in this process")
        let freedOnMain = GPUImage.freedOnMainThread
        let letGo = DispatchSemaphore(value: 0), landing = DispatchSemaphore(value: 0), dropped = DispatchSemaphore(value: 0)
        ColorTransform.probeQueue.async { letGo.wait() }
        Retire.now(Sentinel { landing.wait() })
        weak var pixels: PixelBuffer?
        var landed = false
        do {
            let decoded = image(800, 500, shade: 50, space: space)
            pixels = decoded.pixels
            let g = GPUImage(image: decoded, context: .shared)
            g.onColorReady = {
                landing.signal()
                XCTAssertEqual(dropped.wait(timeout: .now() + 5), .success, "Retire did not drop the image")
                landed = true
            }
            // Let go of, as an eviction does.
            Retire.now(g)
            Retire.now(Sentinel { dropped.signal() })   // dropped after `g`, on the same serial queue
            g.cancel()
        }
        letGo.signal()
        guard spin(10, until: { landed }) else {
            landing.signal()   // never leave the queue waiting
            return XCTFail("the probe did not land")
        }
        XCTAssertTrue(spin(10) { pixels == nil }, "the image was not freed")
        XCTAssertEqual(GPUImage.freedOnMainThread - freedOnMain, 0, "the colour probe freed the image on the main thread")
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

/// Runs `freed` where it is freed. Given to `Retire`, whose queue drops in order, it holds the queue back (a `freed` that
/// waits) or tells when the queue has dropped what it was given before.
private final class Sentinel {
    let freed: () -> Void
    init(_ freed: @escaping () -> Void) { self.freed = freed }
    deinit { freed() }
}
