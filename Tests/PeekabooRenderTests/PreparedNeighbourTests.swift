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
        let deadline = giveUp(after: seconds)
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

    /// An image not `kept` (the photo on screen in HDR, #130) takes no place among the prepared ones: none is evicted for it,
    /// the photo's own tier included, which is shown again without another GPU image, at the same zoom and pan. Its pixels
    /// are freed then, off the main thread.
    func testAnImageNotKeptEvictsNoneAndIsFreedOnceAnotherIsShown() {
        let r = renderer()
        let own = image(800, 500, shade: 40)
        let neighbours = (0..<3).map { image(800, 500, shade: UInt8(60 + 20 * $0)) }
        r.setImage(own, key: 1)
        r.setZoom(.scale(1), anchor: CGPoint(x: 40, y: 150))
        _ = r.renderOffscreen()
        r.prepare(neighbours)
        XCTAssertTrue(spin { neighbours.allSatisfy { r.isPyramidComplete(for: $0) } && r.isPyramidComplete(for: own) })
        let before = r.preparedStats, view = r.sharedView, freedOnMain = GPUImage.freedOnMainThread
        weak var pixels: PixelBuffer?
        for full in [false, true] {
            let hdr = autoreleasepool { () -> DecodedImage in
                let half = pool.make(width: full ? 1600 : 800, height: full ? 1000 : 500, layout: .rgba16f, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)!
                memset(half.baseAddress, 0, half.byteCount)
                return DecodedImage(pixels: half, tier: full ? .full : .screen, fullWidth: 1600, fullHeight: 1000,
                                    orientation: .up, isHDR: true, decodeNanos: 0)
            }
            pixels = hdr.pixels
            r.setImage(hdr, key: 1, kept: false)
            _ = r.renderOffscreen()
            XCTAssertEqual(r.sharedView, view)
            XCTAssertTrue(spin { r.isPyramidComplete(for: hdr) })
        }
        XCTAssertEqual(r.preparedStats.evicted, before.evicted)
        XCTAssertEqual(r.preparedStats.made, before.made + 2)
        XCTAssertTrue((neighbours + [own]).allSatisfy { r.isPrepared($0) })
        r.setImage(own, key: 1)
        _ = r.renderOffscreen()
        XCTAssertEqual(r.preparedStats.made, before.made + 2, "its own tier's GPU image was still there")
        XCTAssertEqual(r.sharedView, view)
        XCTAssertTrue(spin { pixels == nil }, "its pixels were not freed")
        XCTAssertEqual(GPUImage.freedOnMainThread, freedOnMain)
    }

    /// Back from HDR to an SDR tier that was not prepared (one that landed just now): the HDR image is drawn until the pyramid
    /// level the view reads is built, in the range it was made for, not cut off at white in an SDR layer; then the SDR one is
    /// drawn, and the HDR one is freed with that frame, although the rest of the pyramid may still be building.
    func testTheHDRImageIsDrawnInHDRUntilTheSDROneIsReady() throws {
        let r = renderer(), layer = r.layer
        func filled(_ w: Int, _ h: Int, _ tier: Tier, half: Float16?) -> DecodedImage {
            let space = CGColorSpace(name: half == nil ? CGColorSpace.sRGB : CGColorSpace.extendedLinearDisplayP3)!
            let pixels = pool.make(width: w, height: h, layout: half == nil ? .bgra8 : .rgba16f, alpha: .opaque, colorSpace: space)!
            if let half {
                let count = pixels.byteCount / 2
                pixels.baseAddress.assumingMemoryBound(to: Float16.self).update(repeating: half, count: count)
            } else {
                memset(pixels.baseAddress, 128, pixels.byteCount)
            }
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: 4800, fullHeight: 3000, orientation: .up, isHDR: half != nil,
                                decodeNanos: 0)
        }
        /// The middle of a frame in the layer's format, linear or as encoded.
        func middle() throws -> Float {
            let t = try XCTUnwrap(r.renderOffscreen(format: layer.pixelFormat))
            let region = MTLRegionMake2D(t.width / 2, t.height / 2, 1, 1)
            if t.pixelFormat == .rgba16Float {
                var texel = [Float16](repeating: 0, count: 4)
                t.getBytes(&texel, bytesPerRow: t.width * 8, from: region, mipmapLevel: 0)
                return Float(texel[1])
            }
            var texel = [UInt8](repeating: 0, count: 4)
            t.getBytes(&texel, bytesPerRow: t.width * 4, from: region, mipmapLevel: 0)
            return Float(texel[1])
        }
        r.setImage(filled(2400, 1500, .screen, half: nil), key: 1)
        weak var pixels: PixelBuffer?
        try autoreleasepool {
            let hdr = filled(2400, 1500, .screen, half: 4)
            pixels = hdr.pixels
            r.setImage(hdr, key: 1, kept: false)
            XCTAssertTrue(spin { r.isPyramidComplete(for: hdr) })
            XCTAssertEqual(layer.pixelFormat, .rgba16Float)
            XCTAssertEqual(try middle(), 4, accuracy: 0.05)
        }

        let full = filled(4800, 3000, .full, half: nil)
        r.setImage(full, key: 1)
        XCTAssertEqual(layer.pixelFormat, .rgba16Float)
        XCTAssertEqual(try middle(), 4, accuracy: 0.05, "the HDR picture, as it was")
        XCTAssertTrue(r.isWaitingForLevel)
        var asked = false
        r.onNeedsDisplay = { asked = true }
        XCTAssertTrue(spin { asked }, "the level is there")
        r.render()
        XCTAssertEqual(layer.pixelFormat, .bgra8Unorm)
        XCTAssertEqual(try middle(), 128, accuracy: 2)
        XCTAssertFalse(r.isWaitingForLevel)
        XCTAssertTrue(spin { pixels == nil }, "its pixels were not freed")
    }

    /// Zoomed in on a photo in HDR: its screen tier is freed once the full one can stand for it, though no frame is drawn then.
    func testAnHDRScreenTierIsFreedOnceTheFullOneIsReady() {
        let r = renderer()
        weak var pixels: PixelBuffer?
        for full in [false, true] {
            autoreleasepool {
                let half = pool.make(width: full ? 4800 : 2400, height: full ? 3000 : 1500, layout: .rgba16f, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)!
                memset(half.baseAddress, 0, half.byteCount)
                if !full { pixels = half }
                r.setImage(DecodedImage(pixels: half, tier: full ? .full : .screen, fullWidth: 4800, fullHeight: 3000,
                                        orientation: .up, isHDR: true, decodeNanos: 0), key: 1, kept: false)
                r.setZoom(.scale(1), anchor: .zero)
                _ = r.renderOffscreen()
            }
        }
        XCTAssertNotNil(pixels, "the full one's pyramid is still building")
        XCTAssertTrue(spin { pixels == nil }, "it stayed until the next frame")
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
