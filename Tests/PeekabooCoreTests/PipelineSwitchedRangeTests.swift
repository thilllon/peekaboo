import CoreGraphics
import ImageIO
import XCTest
@testable import PeekabooCore

/// `ImagePipeline.switchRange` (`view.hdr`, #130): the photo on screen decoded again in the other dynamic range than
/// `[decode] hdr` gives every photo. The choice travels with that photo's decodes and reaches no other one; leaving the
/// photo ends it and frees its pixels, and its usual tiers are still there.
final class PipelineSwitchedRangeTests: PipelineTestCase {
    /// Photos with a gain map: decoded as the setting says (`usual`), or in the range a decode asks for.
    private final class RangeDecoder: ImageDecoder, @unchecked Sendable {
        struct Call: Hashable {
            let name: String
            let tier: Tier
            /// The range asked for; nil: as the setting says.
            let hdr: Bool?
        }

        let calls = LockedValue<[Call]>([])
        /// What `[decode] hdr` stands at.
        let usual = LockedValue(false)
        /// The decodes that fail.
        let failing = LockedValue<Set<Call>>([])
        /// The pixels of a screen tier along its long side, of 4000 of the photo.
        let screenWidth = LockedValue(512)
        /// Runs on the decoding thread before a decode returns: a test holds it there.
        let hold = LockedValue<@Sendable (Call) -> Void>({ _ in })

        func asked(_ hdr: Bool) -> [Call] { calls.value.filter { $0.hdr == hdr } }

        func probe(_ url: URL) throws -> ImageInfo {
            ImageInfo(pixelWidth: 4000, pixelHeight: 3000, orientation: .up, typeIdentifier: "public.jpeg", hasAlpha: false,
                      hasGainMap: true, frameCount: 1, colorProfileName: nil,
                      exif: FileStamp.read(url).map { ["bytes": "\($0.size)"] } ?? [:])
        }

        func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { .hardware }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            try make(Call(name: url.lastPathComponent, tier: tier, hdr: nil), pool)
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, hdr: Bool) throws -> DecodedImage {
            try make(Call(name: url.lastPathComponent, tier: tier, hdr: hdr), pool)
        }

        private func make(_ call: Call, _ pool: PixelBufferPool) throws -> DecodedImage {
            calls.mutate { $0.append(call) }
            hold.value(call)
            if failing.value.contains(call) { throw DecodeError.unsupported("range") }
            let hdr = call.hdr ?? (usual.value && call.tier != .preview)
            let width = call.tier == .preview ? 64 : call.tier == .screen ? screenWidth.value : 1024
            let space = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)!
            guard let pixels = pool.make(width: width, height: width * 3 / 4, layout: hdr ? .rgba16f : .bgra8,
                                         alpha: .opaque, colorSpace: space) else { throw DecodeError.outOfMemory }
            return DecodedImage(pixels: pixels, tier: call.tier, fullWidth: 4000, fullHeight: 3000, orientation: .up,
                                isHDR: hdr, decodeNanos: 1000)
        }
    }

    private let decoder = RangeDecoder()

    /// A pipeline on photo 3 of `count`, which is sharp, and its neighbours too. No speculative full tiers.
    private func open(_ count: Int = 8, line: UInt = #line) -> (ImagePipeline, [ImageFile]) {
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1 }
        let files = makeFiles(count)
        pipeline.setFiles(files, index: 3)
        XCTAssertTrue(spin(timeout: 5) {
            (2...5).allSatisfy { self.has(pipeline, files[$0], .screen) } && pipeline.queuedDecodes == 0
        }, line: line)
        return (pipeline, files)
    }

    private func isHDR(_ pipeline: ImagePipeline, _ file: ImageFile) -> Bool? { pipeline.best(for: file)?.isHDR }

    /// A path for `writeFile`, removed with the test.
    private func makeURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-range-\(UUID().uuidString).jpg")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The file at `url` with `bytes` in it, as listed: written an hour ago (settled, no recheck is due) and renamed over the
    /// one there, as editors save.
    private func writeFile(_ bytes: Int, to url: URL) throws -> ImageFile {
        let saving = url.appendingPathExtension("saving")
        try Data(count: bytes).write(to: saving)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: saving.path)
        XCTAssertEqual(rename(saving.path, url.path), 0)
        return try listed(url)
    }

    /// The file at `url` as a listing has it now.
    private func listed(_ url: URL) throws -> ImageFile {
        let stamp = try XCTUnwrap(FileStamp.read(url))
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: 0, modified: 0, fileID: 0).restamped(stamp)
    }

    /// The app turns the file of a photo that is shown in the other range (#126): its pixels stay, turned, in that range and in
    /// the usual one it goes back to.
    func testAPhotoTurnedWhileItIsSwitchedStaysAsItIs() throws {
        let url = makeURL(), file = try writeFile(1000, to: url)
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1 }
        pipeline.setFiles([file], index: 0)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, file, .screen) })
        let usual = try XCTUnwrap(pipeline.best(for: file))
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin(timeout: 5) { self.isHDR(pipeline, file) == true })
        let hdr = try XCTUnwrap(pipeline.best(for: file)), calls = decoder.calls.value.count
        let turned = FileOperations.Turned(url: url, by: .left, was: try XCTUnwrap(FileStamp(file)),
                                           now: try XCTUnwrap(FileStamp(try writeFile(1036, to: url))))
        XCTAssertTrue(pipeline.take(turned))
        let now = pipeline.files[0]
        XCTAssertTrue(pipeline.best(for: now)?.pixels === hdr.pixels)
        XCTAssertEqual(pipeline.best(for: now)?.orientation, .left)
        XCTAssertEqual(pipeline.switchedToHDR, true)
        pipeline.navigate(to: 0, isRepeat: false)
        spin(for: 0.3)
        XCTAssertTrue(pipeline.best(for: now)?.pixels === hdr.pixels)
        pipeline.resetRange()
        XCTAssertTrue(pipeline.best(for: now)?.pixels === usual.pixels)
        XCTAssertEqual(pipeline.best(for: now)?.orientation, .left)
        XCTAssertEqual(decoder.calls.value.count, calls)
    }

    /// The pool keeps a buffer of an HDR screen tier's size, which no SDR tier has: it hands it out.
    private func poolHasHDRBuffer(_ pipeline: ImagePipeline) -> Bool {
        let bytes = pipeline.pool.pooledBytes
        let buffer = pipeline.pool.make(width: 512, height: 384, layout: .rgba16f, alpha: .opaque,
                                        colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
        return withExtendedLifetime(buffer) { pipeline.pool.pooledBytes < bytes }
    }

    /// Holds the decodes `matching` says until the returned closure runs.
    private func holdDecodes(_ matching: @escaping @Sendable (RangeDecoder.Call) -> Bool) -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        decoder.hold.value = { if matching($0) { gate.wait(); gate.signal() } }
        return { gate.signal() }
    }

    func testOnlyThePhotoOnScreenIsDecodedInHDR() {
        let (pipeline, files) = open()
        var delivered: [(String, Bool)] = []
        pipeline.onDecoded = { delivered.append(($0.name, $1.isHDR)) }
        XCTAssertNil(pipeline.switchedToHDR)
        let before = decoder.calls.value.count
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertEqual(pipeline.switchedToHDR, true)
        XCTAssertEqual(isHDR(pipeline, files[3]), false, "the SDR picture stays until the HDR one is ready")
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        XCTAssertTrue(pipeline.isSwitched(pipeline.best(for: files[3])))
        XCTAssertEqual(delivered.map(\.0), [files[3].name])
        XCTAssertEqual(delivered.map(\.1), [true])
        XCTAssertEqual(Array(decoder.calls.value.dropFirst(before)), [.init(name: files[3].name, tier: .screen, hdr: true)],
                       "one decode, of its screen tier")
        // The photos around it, and those the way forward brings: as the setting says.
        XCTAssertEqual(files.filter { self.isHDR(pipeline, $0) == true }, [files[3]])
        XCTAssertEqual(pipeline.tier(for: files[3], atLeast: 100)?.isHDR, false, "a thumbnail is drawn from its SDR tier")
        XCTAssertEqual(pipeline.faceTier(for: files[3])?.isHDR, false)
        pipeline.navigate(to: 4, isRepeat: false)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[6], .screen) })
        XCTAssertEqual(decoder.asked(true).count, 1)
        XCTAssertTrue(files.allSatisfy { self.isHDR(pipeline, $0) != true })
    }

    /// Decodes that run at the same moment as the photo's HDR one, its own SDR full tier among them, are not touched by it.
    func testADecodeRunningAtTheSameMomentIsNotTouched() {
        let (pipeline, files) = open()
        let release = holdDecodes { $0.hdr == true || $0.tier == .full || $0.name == "img0006.jpg" }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).count == 1 }, "the HDR decode runs")
        pipeline.requestFullResolution()
        pipeline.prefetchHints = { _ in [6] }
        XCTAssertTrue(spin(timeout: 5) {
            let calls = self.decoder.calls.value
            return calls.contains(.init(name: files[3].name, tier: .full, hdr: nil))
                && calls.contains(.init(name: files[3].name, tier: .full, hdr: true))
        }, "its SDR full tier and its HDR one are two decodes: \(decoder.calls.value)")
        release()
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .full) && self.isHDR(pipeline, files[3]) == true })
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[6], .screen) })
        XCTAssertEqual(isHDR(pipeline, files[6]), false)
        pipeline.resetRange()
        XCTAssertEqual(isHDR(pipeline, files[3]), false, "every tier of its slot is SDR")
    }

    /// The key again while the full tier in HDR decodes: the photo's own full tier does not wait for that one to land.
    func testThePhotosOwnFullTierDoesNotWaitForTheHDROne() {
        let (pipeline, files) = open()
        let release = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: true)
        XCTAssertTrue(spin { self.decoder.asked(true).map(\.tier) == [.full] })
        pipeline.resetRange()
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .full) }, "it waits")
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
        release()
    }

    /// HDR takes a core for most of a second and cannot be aborted: with the photo left meanwhile, the next ones still have
    /// every hardware engine (here the only one).
    func testAnHDRDecodeTakesNoHardwareEngineFromTheNextPhotos() {
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1; $0.hardwareLanes = 1 }
        let files = makeFiles(8)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[0], .screen) && pipeline.queuedDecodes == 0 })
        let release = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).count == 1 })
        pipeline.navigate(to: 6, isRepeat: false)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[6], .screen) }, "it waits for the HDR decode")
        release()
    }

    /// Leaving the photo ends it, as the key again does: its pixels are freed, to the system and not the pool, nothing counts
    /// them any more, and the way back shows the SDR tiers it had, without a decode.
    func testLeavingThePhotoFreesItsPixelsAndTheWayBackShowsSDR() {
        let (pipeline, files) = open()
        let sdr = pipeline.best(for: files[3])!.pixels
        spin(for: 0.1)
        let cached = pipeline.stats.cachedBytes
        weak var pixels: PixelBuffer?
        func switchToHDR() {
            pipeline.switchRange(toHDR: true, full: false)
            XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
            pixels = pipeline.best(for: files[3])!.pixels
            XCTAssertEqual(pipeline.stats.cachedBytes, cached + pixels!.allocatedBytes, "they count against the budgets")
        }
        // The key again, with nothing else decoding, which would take buffers from the pool or bring some back.
        switchToHDR()
        pipeline.resetRange()
        pipeline.waitForReleases()
        XCTAssertNil(pixels, "freed")
        XCTAssertFalse(poolHasHDRBuffer(pipeline), "not kept by the pool")
        XCTAssertEqual(pipeline.stats.cachedBytes, cached)

        switchToHDR()
        let decodes = decoder.calls.value.count
        pipeline.navigate(to: 4, isRepeat: false)
        XCTAssertNil(pipeline.switchedToHDR)
        pipeline.waitForReleases()
        XCTAssertNil(pixels, "freed")
        pipeline.navigate(to: 3, isRepeat: false)
        XCTAssertTrue(pipeline.best(for: files[3])?.pixels === sdr, "at once")
        XCTAssertTrue(spin(timeout: 5) { pipeline.queuedDecodes == 0 })
        XCTAssertFalse(decoder.calls.value.dropFirst(decodes).contains { $0.name == files[3].name }, "decoded again")
        XCTAssertEqual(pipeline.cachedBytes(for: .screen),
                       files.reduce(0) { $0 + (self.has(pipeline, $1, .screen) ? sdr.allocatedBytes : 0) })
        XCTAssertEqual(decoder.asked(true).count, 2)
    }

    /// The key again, before or after the HDR tier is there: the SDR one, and a decode that lands late is dropped.
    func testADecodeThatLandsAfterTheEndIsDropped() {
        let (pipeline, files) = open()
        var release = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).count == 1 })
        pipeline.navigate(to: 4, isRepeat: false)
        pipeline.navigate(to: 3, isRepeat: false)
        var delivered = 0
        pipeline.onDecoded = { if $1.isHDR || $0 == files[3] { delivered += 1 } }
        let wasted = pipeline.stats.wasted
        release()
        XCTAssertTrue(spin(timeout: 5) { pipeline.schedulerState.contains(" active=0 ") }, "it landed")
        XCTAssertGreaterThan(pipeline.stats.wasted, wasted)
        XCTAssertEqual(delivered, 0)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
        pipeline.waitForReleases()
        XCTAssertFalse(poolHasHDRBuffer(pipeline), "its pixels are kept by the pool")

        // Asked for again while its decode still runs: that one is taken.
        release = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).count == 2 })
        pipeline.resetRange()
        pipeline.switchRange(toHDR: true, full: false)
        release()
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        spin(for: 0.05)
        XCTAssertEqual(decoder.asked(true).count, 2)
        pipeline.resetRange()
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
    }

    /// `[decode] hdr` on: the same switch shows the photo in SDR.
    func testWithTheSettingOnThePhotoIsShownInSDR() {
        decoder.usual.value = true
        let (pipeline, files) = open()
        XCTAssertEqual(isHDR(pipeline, files[3]), true)
        pipeline.switchRange(toHDR: false, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == false })
        XCTAssertEqual(decoder.asked(false), [.init(name: files[3].name, tier: .screen, hdr: false)])
        XCTAssertEqual(isHDR(pipeline, files[4]), true)
        pipeline.navigate(to: 4, isRepeat: false)
        XCTAssertEqual(isHDR(pipeline, files[3]), true)
    }

    /// The key again while its decode is still queued: it never runs.
    func testAQueuedDecodeGoesWithTheKeyAgain() {
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1; $0.decodeLanes = 2 }
        let files = makeFiles(8)
        pipeline.setFiles(files, index: 0)
        func isSharp(_ i: Int) -> Bool { self.has(pipeline, files[i], .screen) && pipeline.queuedDecodes == 0 }
        XCTAssertTrue(spin(timeout: 5) { isSharp(0) && self.has(pipeline, files[2], .screen) })
        let release = holdDecodes { $0.hdr == true }
        for i in 0..<2 {  // both threads are held by those of photos left meanwhile
            pipeline.navigate(to: i, isRepeat: false)
            pipeline.switchRange(toHDR: true, full: false)
            XCTAssertTrue(spin(timeout: 5) { self.decoder.asked(true).count == i + 1 })
        }
        pipeline.navigate(to: 2, isRepeat: false)
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertGreaterThan(pipeline.queuedDecodes, 0)
        pipeline.resetRange()
        spin(for: 0.05)
        release()
        XCTAssertTrue(spin(timeout: 5) { pipeline.schedulerState.contains(" active=0 ") && pipeline.queuedDecodes == 0 })
        XCTAssertEqual(decoder.asked(true).map(\.name), [files[0].name, files[1].name])
    }

    /// A view that shows more than a screen tier holds gets the full tier alone; one that zooms in later gets it then, in
    /// place of the screen tier. The SDR full tier that lands meanwhile is for the way back.
    func testTheFullTierAtADeepZoom() {
        let (pipeline, files) = open()
        let release = holdDecodes { $0.hdr == nil && $0.tier == .full }
        pipeline.requestFullResolution()
        pipeline.switchRange(toHDR: true, full: true)
        XCTAssertTrue(spin(timeout: 5) { self.isHDR(pipeline, files[3]) == true })
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .full)
        XCTAssertEqual(decoder.asked(true).map(\.tier), [.full])
        var delivered: [Bool] = []
        pipeline.onDecoded = { if $0 == files[3] { delivered.append($1.isHDR && pipeline.isSwitched($1)) } }
        release()
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .full) }, "the SDR full tier landed")
        XCTAssertEqual(delivered, [false])
        XCTAssertEqual(isHDR(pipeline, files[3]), true, "what is on screen is the HDR one")
        pipeline.resetRange()
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .full)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)

        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .screen)
        weak let screen = pipeline.best(for: files[3])?.pixels
        delivered = []
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { pipeline.best(for: files[3])?.tier == .full })
        XCTAssertEqual(delivered, [true])
        XCTAssertEqual(decoder.asked(true).map(\.tier), [.full, .screen, .full])
        pipeline.requestFullResolution()
        spin(for: 0.05)
        pipeline.waitForReleases()
        XCTAssertNil(screen, "the full tier took its place")
        XCTAssertEqual(decoder.asked(true).count, 3, "once")
    }

    /// Zoomed in while the screen tier in HDR still decodes: it does not take the place of the photo's own full tier, which
    /// it would blur; the full one does. With no full tier of its own yet, the screen tier blurs nothing and comes at once.
    func testAScreenTierThatLandsInAZoomedInViewLeavesTheFullOne() {
        let (pipeline, files) = open()
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .full) })
        let landing = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).map(\.tier) == [.screen] })
        let release = holdDecodes { $0.hdr == true }
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.decoder.asked(true).map(\.tier) == [.screen, .full] })
        var delivered: [Tier] = []
        pipeline.onDecoded = { if $0 == files[3] { delivered.append($1.tier) } }
        let wasted = pipeline.stats.wasted
        landing()
        XCTAssertTrue(spin(timeout: 5) { pipeline.stats.wasted == wasted + 1 }, "the screen tier landed")
        XCTAssertEqual(delivered, [])
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .full)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
        release()
        XCTAssertTrue(spin(timeout: 5) { self.isHDR(pipeline, files[3]) == true })
        spin(for: 0.05)
        XCTAssertEqual(delivered, [.full])
        XCTAssertEqual(decoder.asked(true).count, 2)

        pipeline.navigate(to: 4, isRepeat: false)
        let releaseScreen = holdDecodes { $0.hdr == true }
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.decoder.asked(true).last == .init(name: files[4].name, tier: .screen, hdr: true) })
        let releaseFull = holdDecodes { $0.tier == .full }
        pipeline.requestFullResolution()
        releaseScreen()
        XCTAssertTrue(spin { self.isHDR(pipeline, files[4]) == true })
        XCTAssertEqual(pipeline.best(for: files[4])?.tier, .screen)
        releaseFull()
    }

    /// A photo below twice the screen's size has its whole image in its screen tier: that is its one decode in HDR, however
    /// the view is zoomed, and it is shown.
    func testAScreenTierThatIsTheWholeImageIsTheOneDecode() {
        decoder.screenWidth.value = 4000
        let (pipeline, files) = open()
        pipeline.switchRange(toHDR: true, full: true)
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 5) { self.isHDR(pipeline, files[3]) == true })
        pipeline.requestFullResolution()
        spin(for: 0.1)
        XCTAssertEqual(decoder.asked(true).map(\.tier), [.screen])
        XCTAssertEqual(isHDR(pipeline, files[3]), true)
    }

    /// The photo's own screen tier, decoded for a larger display that was unplugged since, is the whole image, and one for this
    /// display is not: the full tier in HDR comes all the same, zoomed in before the key or after it, and each is decoded once.
    func testAScreenTierDecodedForAnotherDisplayDoesNotStandForTheHDROne() {
        decoder.screenWidth.value = 4000
        let (pipeline, files) = open()
        decoder.screenWidth.value = 512
        pipeline.switchRange(toHDR: true, full: true)
        XCTAssertTrue(spin(timeout: 5) { pipeline.best(for: files[3]).map { $0.isHDR && $0.tier == .full } == true })
        spin(for: 0.1)
        XCTAssertEqual(decoder.asked(true).map(\.tier), [.screen, .full])

        pipeline.resetRange()
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .screen)
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 5) { pipeline.best(for: files[3]).map { $0.isHDR && $0.tier == .full } == true })
        spin(for: 0.1)
        XCTAssertEqual(decoder.asked(true).map(\.tier), [.screen, .full, .screen, .full])
    }

    /// Switched in a view at fit and zoomed in then: the photo's own full tier is decoded once the HDR one is there, so that
    /// the way back is as sharp.
    func testTheFullTierInHDRIsFollowedByThePhotosOwn() {
        let (pipeline, files) = open()
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        spin(for: 0.05)
        XCTAssertFalse(decoder.calls.value.contains { $0.tier == .full }, "nothing asks for one yet")
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .full) })
        XCTAssertEqual(decoder.calls.value.filter { $0.tier == .full }.map(\.hdr), [true, nil])
        XCTAssertEqual(isHDR(pipeline, files[3]), true)
        pipeline.resetRange()
        XCTAssertEqual(pipeline.best(for: files[3])?.tier, .full)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
    }

    /// The HDR decode waits for the photo's own sharp tier, which the way back shows.
    func testItWaitsForThePhotosOwnSharpTier() {
        let release = holdDecodes { $0.hdr == nil && $0.tier == .screen }
        let pipeline = makePipeline(decoder)
        let files = makeFiles(1)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .preview) })
        pipeline.switchRange(toHDR: true, full: false)
        spin(for: 0.1)
        XCTAssertEqual(decoder.asked(true), [])
        release()
        XCTAssertTrue(spin { self.isHDR(pipeline, files[0]) == true })
        XCTAssertTrue(has(pipeline, files[0], .screen))
    }

    /// No HDR picture after all: said once, and the photo is as before. So it is when the full tier fails once the view is
    /// zoomed in: a screen tier would stay blurred there.
    func testAFailedDecodeEndsIt() {
        let (pipeline, files) = open()
        var failures: [Error] = []
        pipeline.onFailed = { failures.append($1) }
        decoder.failing.value = [.init(name: files[3].name, tier: .screen, hdr: true)]
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { !failures.isEmpty })
        XCTAssertEqual((failures.first as? RangeUnavailable)?.hdr, true)
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
        XCTAssertFalse(pipeline.awaitsSharpTier(files[3]))

        decoder.failing.value = [.init(name: files[3].name, tier: .full, hdr: true)]
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { failures.count == 2 })
        XCTAssertEqual((failures.last as? RangeUnavailable)?.hdr, true)
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertEqual(isHDR(pipeline, files[3]), false)
        spin(for: 0.1)
        XCTAssertEqual(decoder.asked(true).filter { $0.tier == .full }.count, 1, "not tried again")
        XCTAssertEqual(failures.count, 2)
    }

    /// The set changes around the photo on screen (a filter, a listing, a rename of the app's): it stays in HDR, and its
    /// bytes stay counted. Another photo on screen, or none, ends it.
    func testItStaysWithThePhotoAsTheSetChanges() {
        let (pipeline, files) = open()
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        let hdr = pipeline.best(for: files[3])!.pixels
        func counted() -> Int {
            pipeline.files.reduce(hdr.allocatedBytes) { sum, file in
                sum + (self.has(pipeline, file, .screen) ? pipeline.tier(for: file, atLeast: 100)!.pixels.allocatedBytes : 0)
            }
        }
        pipeline.setFiles(files.filter { $0 != files[2] }, index: 2, settingAside: false)
        XCTAssertTrue(pipeline.best(for: files[3])?.pixels === hdr)
        XCTAssertEqual(pipeline.cachedBytes(for: .screen), counted())

        let to = URL(fileURLWithPath: "/peekaboo-test/renamed.jpg")
        let renamed = ImageFile(url: to, name: "renamed.jpg", byteSize: 1000, modified: 1, fileID: files[3].fileID)
        pipeline.setFiles(files.map { $0 == files[3] ? renamed : $0 }, index: 3, settingAside: false, renamed: [files[3].url: to])
        XCTAssertTrue(pipeline.best(for: renamed)?.pixels === hdr, "by its new name")
        XCTAssertEqual(pipeline.cachedBytes(for: .screen), counted())

        // It leaves the set.
        pipeline.setFiles(files.filter { $0 != files[3] }, index: 3, keepingDirection: true)
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertFalse(pipeline.isSwitched(DecodedImage(pixels: hdr, tier: .screen, fullWidth: 4000, fullHeight: 3000,
                                                        orientation: .up, isHDR: true, decodeNanos: 0)))
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin(timeout: 5) { pipeline.currentFile.flatMap { self.isHDR(pipeline, $0) } == true })
        pipeline.setFiles([], index: 0, settingAside: false)
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertEqual(pipeline.stats.cachedBytes, 0)
    }

    /// A change of the setting decodes every photo again, this one too: it is as every photo then.
    func testAChangeOfTheSettingEndsIt() {
        let (pipeline, files) = open()
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, files[3]) == true })
        pipeline.redecode { _, _ in false }
        XCTAssertEqual(pipeline.switchedToHDR, true, "a change that leaves its tiers alone leaves it too")
        decoder.usual.value = true
        pipeline.redecode { info, tier in info.hasHDRRendition && tier != .preview }
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[3], .screen) })
        XCTAssertEqual(isHDR(pipeline, files[3]), true)
        XCTAssertEqual(decoder.asked(true).count, 1)
    }

    /// The file on screen saved anew: its HDR tier is of the version before, and goes with its other tiers.
    func testAChangeOfTheFileEndsIt() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-range-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 1, count: 100).write(to: url)
        let stamp = try XCTUnwrap(FileStamp.read(url))
        let file = ImageFile(url: url, name: url.lastPathComponent, byteSize: 100, modified: 1, fileID: 0).restamped(stamp)
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1 }
        pipeline.setFiles([file], index: 0)
        XCTAssertTrue(spin { self.has(pipeline, file, .screen) })
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, file) == true })
        try Data(repeating: 2, count: 200).write(to: url)
        XCTAssertTrue(spin(timeout: 5) { pipeline.switchedToHDR == nil })
        XCTAssertTrue(spin(timeout: 5) { pipeline.files[0].byteSize == 200 && self.has(pipeline, file, .screen) })
        XCTAssertEqual(isHDR(pipeline, file), false)
    }

    /// Saved anew by a rename over it, as most editors do: the next listing has another version, whose tiers are decoded and
    /// shown. A listing of the version shown changes nothing, and the bytes stay counted either way.
    func testANewVersionInTheListingEndsIt() throws {
        let file = try writeFile(100, to: makeURL())
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1 }
        pipeline.setFiles([file], index: 0)
        XCTAssertTrue(spin { self.has(pipeline, file, .screen) })
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, file) == true })
        weak let hdr = pipeline.best(for: file)?.pixels
        let cached = pipeline.stats.cachedBytes
        pipeline.setFiles([try listed(file.url)], index: 0, keepingDirection: true)
        XCTAssertEqual(isHDR(pipeline, file), true, "the same version")
        XCTAssertEqual(pipeline.stats.cachedBytes, cached)

        let saved = try writeFile(200, to: file.url)
        var delivered: [Bool] = []
        pipeline.onDecoded = { delivered.append($1.isHDR) }
        pipeline.setFiles([saved], index: 0, keepingDirection: true)
        XCTAssertNil(pipeline.switchedToHDR)
        XCTAssertEqual(pipeline.stats.cachedBytes, 0)
        XCTAssertTrue(spin { self.has(pipeline, saved, .screen) })
        XCTAssertEqual(isHDR(pipeline, saved), false)
        XCTAssertFalse(delivered.isEmpty)
        pipeline.waitForReleases()
        XCTAssertNil(hdr, "the version before is freed")
        XCTAssertTrue(spin { pipeline.queuedDecodes == 0 && pipeline.schedulerState.contains(" active=0 ") })
        let screen = pipeline.tier(for: saved, atLeast: 100)!.pixels, preview = pipeline.tier(for: saved, atLeast: 1)!.pixels
        XCTAssertEqual(pipeline.stats.cachedBytes, screen.allocatedBytes + (preview === screen ? 0 : preview.allocatedBytes))
    }

    /// Written in place since it was decoded, which only the HDR decode sees: that decode is of the new version, and shows it.
    func testANewVersionTheHDRDecodeFindsIsShownInHDR() throws {
        let file = try writeFile(100, to: makeURL())
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = -1 }
        pipeline.setFiles([file], index: 0)
        XCTAssertTrue(spin { self.has(pipeline, file, .screen) })
        spin(for: 0.05)
        let handle = try FileHandle(forWritingTo: file.url)
        try handle.truncate(atOffset: 60)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1800)], ofItemAtPath: file.url.path)
        pipeline.switchRange(toHDR: true, full: false)
        XCTAssertTrue(spin { self.isHDR(pipeline, file) == true })
        XCTAssertEqual(pipeline.files[0].byteSize, 60)
        XCTAssertNotEqual(pipeline.info(for: file)?.exif["bytes"], "100", "of the version before")
        XCTAssertTrue(spin { self.has(pipeline, file, .screen) }, "its own tiers follow, for the way back")
        XCTAssertEqual(pipeline.info(for: file)?.exif["bytes"], "60")
        XCTAssertEqual(isHDR(pipeline, file), true)
        pipeline.setFiles([try listed(file.url)], index: 0, keepingDirection: true)
        XCTAssertEqual(pipeline.switchedToHDR, true, "listed as it is shown")
        pipeline.resetRange()
        XCTAssertEqual(isHDR(pipeline, file), false)
    }

    // MARK: The decoder

    /// `ImageIODecoder` decodes in the range asked for whatever `decodeHDR` says, and never changes it: decodes of one file
    /// both ways and as the setting says, at the same moment, each give theirs. A file without HDR gives none.
    func testTheDecoderTakesTheRangeAskedForWhateverTheSettingSays() throws {
        guard !ImageIODecoder.hdrForcedByEnvironment else { throw XCTSkip("PEEKABOO_HDR is set") }
        defer { ImageIODecoder.decodeHDR = false }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-range-\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: url) }
        let decoder = ImageIODecoder(), pool = PixelBufferPool(device: device)
        try writePQHEIC(url)
        guard try decoder.probe(url).hasHDRRendition else { throw XCTSkip("ImageIO wrote no BT.2100 transfer") }
        for setting in [false, true] {
            ImageIODecoder.decodeHDR = setting
            let wrong = LockedValue<[String]>([])
            DispatchQueue.concurrentPerform(iterations: 24) { i in
                let asked: Bool? = [nil, true, false][i % 3]
                let tier: Tier = i % 2 == 0 ? .screen : .full
                do {
                    let image = try asked.map { try decoder.decode(url, tier: tier, targetLongSide: 640, pool: pool, hdr: $0) }
                        ?? decoder.decode(url, tier: tier, targetLongSide: 640, pool: pool)
                    let expected = asked ?? setting
                    if image.isHDR != expected || (image.pixels.layout == .rgba16f) != expected || image.fullWidth != 640 {
                        wrong.mutate { $0.append("\(tier) asked \(String(describing: asked)): \(image.isHDR)") }
                    }
                } catch { wrong.mutate { $0.append("\(error)") } }
            }
            XCTAssertEqual(wrong.value, [], "decodeHDR \(setting)")
            XCTAssertEqual(ImageIODecoder.decodeHDR, setting)
        }
        let plain = url.deletingPathExtension().appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: plain) }
        try writePNG(plain)
        XCTAssertThrowsError(try decoder.decode(plain, tier: .screen, targetLongSide: 640, pool: pool, hdr: true))
        XCTAssertFalse(try decoder.decode(plain, tier: .screen, targetLongSide: 640, pool: pool, hdr: false).isHDR)
    }

    private func write(_ image: CGImage, _ type: String, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw XCTSkip("no \(type) encoder")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw XCTSkip("cannot encode \(type)") }
    }

    private func writePNG(_ url: URL) throws {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        try write(context.makeImage()!, "public.png", to: url)
    }

    /// A 640×480 BT.2100 PQ HEIC, like a camera's HDR HIF.
    private func writePQHEIC(_ url: URL) throws {
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
              let context = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 16, bytesPerRow: 0, space: space,
                                      bitmapInfo: info) else { throw XCTSkip("no 16-bit BT.2100 context") }
        context.setFillColor(CGColor(colorSpace: space, components: [0.6, 0.5, 0.4, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        try write(context.makeImage()!, "public.heic", to: url)
    }
}
