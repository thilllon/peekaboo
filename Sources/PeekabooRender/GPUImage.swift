import CoreGraphics
import Foundation
import IOSurface
import Metal
import PeekabooCore
import simd

// Swift mirrors of the MSL structs (all members 4-byte scalars or SIMD4 → identical layout). Swift only writes
// them and passes them with setBytes; the shaders read every field (periphery reports them as assign-only).
struct SrcInfo {
    var m0 = SIMD4<Float>(1, 0, 0, 0), m1 = SIMD4<Float>(0, 1, 0, 0), m2 = SIMD4<Float>(0, 0, 1, 0)
    var width: Int32 = 1, height: Int32 = 1
    var tileShift: Int32 = 14, tileCols: Int32 = 1
    var tileCount: Int32 = 1, trc: Int32 = 0
    var alpha: Int32 = 0, lutSize: Int32 = 2
}

struct DP {
    var taps: Int32 = 0, baseOff: Int32 = 0, factor: Int32 = 2, srcW: Int32 = 0, srcH: Int32 = 0, dstW: Int32 = 0
    var dstH: Int32 = 0, rowStart: Int32 = 0, dstRow0: Int32 = 0, tmpRows: Int32 = 0, fromLevel0: Int32 = 0, pad: Int32 = 0
}

/// Frees what the main thread lets go of on a utility queue: the last reference to an evicted image's pyramid and
/// fit canvas (tens of MB of textures) or a dropped canvas costs the main thread up to milliseconds to free (#147).
/// Held 20 ms, so that the main thread's own references (locals of the turn that let go) are gone first and the
/// last release happens on the queue, and no longer: while skimming every step lets go of an image, whose pixels it may
/// hold last. Command buffers in flight keep what they read alive by themselves.
enum Retire {
    private static let queue = DispatchQueue(label: "com.thilllon.peekaboo.retire", qos: .utility)
    private static let delay = 0.02

    static func later(_ object: AnyObject?) {
        guard let object else { return }
        let box = RetiredObject(object)
        queue.asyncAfter(deadline: .now() + delay) { box.drop() }
    }

    static func later(_ objects: [AnyObject]) {
        guard !objects.isEmpty else { return }
        let box = RetiredObject(objects as AnyObject)
        queue.asyncAfter(deadline: .now() + delay) { box.drop() }
    }

    /// Free `object` on the queue as soon as the caller's turn of the main thread is over: for an object the caller
    /// holds no other reference to once that turn ends (an image evicted from the prepared ones), so that its memory is
    /// gone before the next image's pyramid takes as much (held 20 ms it was still there, a peak 20–30 MB higher). The
    /// hop through the main queue lets the caller's own references go first: dropped on the queue at once, a local of
    /// the caller still holding it (a debug build, a busy machine) made the main thread's release the last one.
    static func now(_ object: AnyObject) {
        let box = RetiredObject(object)
        DispatchQueue.main.async { queue.async { box.drop() } }
    }
}

/// The one reference `Retire` keeps, dropped on its queue.
private final class RetiredObject: @unchecked Sendable {
    private var object: AnyObject?
    init(_ object: AnyObject) { self.object = object }
    func drop() { object = nil }
}

/// One decoded tier on the GPU: zero-copy level-0 tiles over the decoder's buffer, the colour transform,
/// and a linear-light Lanczos-3 pyramid (levels ≥ 1, `rgba16Float`) built asynchronously in ≤ 2 ms chunks.
///
/// Made on any thread (a neighbour's off the main thread, `Renderer.prepare`), then used on the main thread only.
/// Main-thread state: `levels`, `readyLevel`, `linearPreview`. The builder works on its own queue and
/// publishes finished levels to the main queue.
final class GPUImage {
    static let maxTextureSide = 16384
    static let tileShift = 14   // 16384-px tiles (Apple9 limit); reads pick the tile, so no apron is needed

    private(set) var image: DecodedImage
    let width: Int, height: Int
    private(set) var tiles: [MTLTexture] { didSet { tileArray = Self.slots(tiles, dummy: dummy) } }
    /// `tiles` in the 16 texture slots the shaders read, the unused ones bound to the 1×1 dummy (made once, not per
    /// frame).
    private(set) var tileArray: [MTLTexture?]
    private let dummy: MTLTexture
    var src: SrcInfo
    private(set) var lut: MTLBuffer
    /// False while an uncommon ICC profile is probed off the main thread: frames use the sRGB / Display P3
    /// fallback meanwhile and the pyramid (which bakes the transform into its levels) waits for the real one.
    private(set) var colorReady: Bool
    /// Main thread: the real colour transform replaced the fallback (redraw anything drawn with it).
    var onColorReady: (() -> Void)?
    /// Pre-rendered HQ canvas of the fit view a new file opens with (see `Renderer.prepare`), and whether one is wanted.
    /// One dropped is freed off the main thread.
    var fitCanvas: HQCanvas? {
        didSet { if let old = oldValue?.texture, old !== fitCanvas?.texture { Retire.later(old) } }
    }
    var wantsFitCanvas = false
    /// Full-resolution stored (pre-orientation) size.
    let storedWidth: Double, storedHeight: Double
    /// Tier texels per full-resolution stored pixel.
    let scaleX: Double, scaleY: Double
    let hasAlpha: Bool
    /// Pyramid levels (index = level; 0 is the tier texture itself, accessed through `tiles`).
    private(set) var levels: [MTLTexture?]
    /// Highest level L such that every level in 1...L is built (0: none yet).
    private(set) var readyLevel = 0
    /// The first level the pyramid builds (1, or more for images whose half size still exceeds the texture limit).
    let firstLevel: Int
    let maxLevel: Int
    /// Stage-0 linear float copy (previews only), for the hardware-bilinear B-spline.
    var linearPreview: MTLTexture?
    var onLevelReady: ((Int) -> Void)?
    /// Wall and summed GPU time of the finished pyramid build (main thread; nil until done).
    var pyramidStats: (wallMs: Double, gpuMs: Double)?
    private let cancelLock = NSLock()
    private var cancelledFlag = false
    /// The level a view or a fit canvas waits for (`requestLevel`, under `cancelLock`): the pyramid job hands its
    /// levels to the main thread in one turn once that one is built, and the rest in one more at the end.
    private var requestedLevel = 0
    private var buildStarted = false
    private var pendingPyramid: RenderContext?
    /// A frame of a playing animation: no pyramid until playback pauses on it (`Renderer.setFrame`).
    var defersPyramid = false
    /// Retains the bytesNoCopy wrapper of an IOSurface that the tiles of a tiled surface view (never read).
    private var surfaceBuffer: MTLBuffer?

    var isUsable: Bool { !tiles.isEmpty }
    var isFullResolution: Bool { abs(scaleX - 1) < 1e-9 && abs(scaleY - 1) < 1e-9 }

    /// GPU images freed on the main thread (tests): none should be, `Retire` frees them.
    nonisolated(unsafe) static var freedOnMainThread = 0
    /// Main-queue turns that published pyramid levels (tests; main thread only).
    nonisolated(unsafe) static var publishTurns = 0

    deinit { if Thread.isMainThread { Self.freedOnMainThread += 1 } }

    init(image: DecodedImage, context: RenderContext) {
        let device = context.device
        self.image = image
        dummy = context.dummy
        let px = image.pixels
        width = px.width
        height = px.height
        let swaps = image.orientation.rawValue >= 5 && image.orientation.rawValue <= 8
        storedWidth = Double(swaps ? image.fullHeight : image.fullWidth)
        storedHeight = Double(swaps ? image.fullWidth : image.fullHeight)
        scaleX = storedWidth > 0 ? Double(width) / storedWidth : 1
        scaleY = storedHeight > 0 ? Double(height) / storedHeight : 1
        hasAlpha = px.alpha != .opaque

        // Uncommon profiles are probed on a background queue (1–3 ms of CoreGraphics work that used to run here,
        // on the main thread). Until the real transform lands the textures are plain unorm views and the fallback
        // applies the sRGB curve in the shader; `applyColor` swaps in `_srgb` views if the profile has the sRGB curve.
        let space = px.colorSpace
        let cachedTransform = ColorTransform.cached(space)
        let transform = cachedTransform ?? ColorTransform.fallback(for: space)
        colorReady = cachedTransform != nil
        let srgbFormat = cachedTransform != nil && Self.usesSRGBViews(transform, px)
        var info = SrcInfo()
        info.m0 = SIMD4(transform.rows.0, 0); info.m1 = SIMD4(transform.rows.1, 0); info.m2 = SIMD4(transform.rows.2, 0)
        info.width = Int32(width); info.height = Int32(height)
        info.trc = srgbFormat ? 0 : transform.curve.rawValue
        info.alpha = px.alpha == .opaque ? 0 : (px.alpha == .premultiplied ? 1 : 2)
        // Without a table the shaders read none: every such image shares one two-entry buffer.
        (lut, info.lutSize) = Self.lut(transform, context: context)

        // Level-0 tiles: views into the decoder's memory, no copies.
        let cols = (width + Self.maxTextureSide - 1) / Self.maxTextureSide
        let rows = (height + Self.maxTextureSide - 1) / Self.maxTextureSide
        info.tileCols = Int32(cols)
        info.tileCount = Int32(cols * rows)
        info.tileShift = Int32(Self.tileShift)
        (tiles, surfaceBuffer) = Self.makeTiles(px, srgbViews: srgbFormat, device: device)
        tileArray = Self.slots(tiles, dummy: context.dummy)
        src = info

        // Pyramid geometry. Levels whose size would exceed the texture limit are skipped: the first built level is
        // decimated straight from level 0 by 2^firstLevel.
        var first = 1
        while (width >> first) > Self.maxTextureSide || (height >> first) > Self.maxTextureSide { first += 1 }
        firstLevel = min(first, 3)
        let longSide = max(width, height)
        var top = 0
        while (longSide >> (top + 1)) >= 8 { top += 1 }
        maxLevel = (width >> firstLevel) > Self.maxTextureSide || (height >> firstLevel) > Self.maxTextureSide ? 0 : max(0, top)
        levels = Array(repeating: nil, count: maxLevel + 1)

        if !colorReady {
            ColorTransform.probeQueue.async { [weak self] in
                let resolved = ColorTransform.forSpace(space)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.applyColor(resolved, context: context)
                    self.retireIfLetGo()
                }
            }
        }
    }

    /// Main thread, at the end of a main-queue block that took this image from a weak reference (a pyramid hand-off,
    /// the colour probe). Once the renderer has let go of the image, which it cancels in the same turn, the pyramid job
    /// and `Retire` drop their references on their own queues meanwhile, so the block's reference could be the last one
    /// and free the image on the main thread (#174: the hand-off of what a job built before it saw its image evicted).
    /// `Retire` takes it then. Otherwise someone other than the block still holds it: the renderer, or the landing turn
    /// of `Renderer.make`, which holds the image it made until it runs.
    fileprivate func retireIfLetGo() {
        if isCancelled { Retire.now(self) }
    }

    /// The transform's table, or the shared empty one, and its length.
    private static func lut(_ t: ColorTransform, context: RenderContext) -> (MTLBuffer, Int32) {
        guard !t.lut.isEmpty else { return (context.emptyLUT, 2) }
        return (context.device.makeBuffer(bytes: t.lut, length: t.lut.count * 4, options: .storageModeShared)!, Int32(t.lut.count))
    }

    private static func slots(_ tiles: [MTLTexture], dummy: MTLTexture) -> [MTLTexture?] {
        var list: [MTLTexture?] = Array(repeating: dummy, count: 16)
        for (i, t) in tiles.prefix(16).enumerated() { list[i] = t }
        return list
    }

    private static func usesSRGBViews(_ t: ColorTransform, _ px: PixelBuffer) -> Bool {
        t.usesSRGBCurve && px.alpha == .opaque && (px.layout == .rgba8 || px.layout == .bgra8)
    }

    /// Level-0 tiles: views into the decoder's memory, no copies (`_srgb` views decode the curve for free).
    private static func makeTiles(_ px: PixelBuffer, srgbViews: Bool, device: MTLDevice) -> ([MTLTexture], MTLBuffer?) {
        let width = px.width, height = px.height
        let cols = (width + maxTextureSide - 1) / maxTextureSide
        let rows = (height + maxTextureSide - 1) / maxTextureSide
        guard cols * rows <= 16 else { return ([], nil) }
        var made: [MTLTexture] = []
        var wrapper: MTLBuffer?
        let format: MTLPixelFormat = srgbViews ? (px.layout == .bgra8 ? .bgra8Unorm_srgb : .rgba8Unorm_srgb) : px.layout.metalFormat
        var buffer: MTLBuffer?
        switch px.storage {
        case .metal(let b): buffer = b
        case .surface(let surface):
            if cols * rows > 1 {
                let length = IOSurfaceGetAllocSize(surface)
                wrapper = device.makeBuffer(bytesNoCopy: IOSurfaceGetBaseAddress(surface), length: length,
                                            options: .storageModeShared, deallocator: nil)
                buffer = wrapper
            }
        }
        for ty in 0..<rows {
            for tx in 0..<cols {
                let x0 = tx * maxTextureSide, y0 = ty * maxTextureSide
                let w = min(maxTextureSide, width - x0), h = min(maxTextureSide, height - y0)
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
                d.usage = [.shaderRead]
                d.swizzle = px.layout.metalSwizzle
                d.storageMode = .shared
                var tex: MTLTexture?
                if let buffer {
                    let offset = y0 * px.bytesPerRow + x0 * px.layout.bytesPerPixel
                    tex = buffer.makeTexture(descriptor: d, offset: offset, bytesPerRow: px.bytesPerRow)
                } else if case .surface(let surface) = px.storage {
                    tex = device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
                }
                if let tex { made.append(tex) }
            }
        }
        return made.count == cols * rows ? (made, wrapper) : ([], nil)
    }

    /// Main thread: install the probed colour transform.
    private func applyColor(_ t: ColorTransform, context: RenderContext) {
        guard !colorReady else { return }
        src.m0 = SIMD4(t.rows.0, 0); src.m1 = SIMD4(t.rows.1, 0); src.m2 = SIMD4(t.rows.2, 0)
        src.trc = t.curve.rawValue
        // An embedded sRGB / Display P3 profile: swap in `_srgb` views so the HQ pass and the pyramid take their
        // fast paths (texture views only; frames in flight keep the old ones alive).
        if Self.usesSRGBViews(t, image.pixels) {
            let (views, wrapper) = Self.makeTiles(image.pixels, srgbViews: true, device: context.device)
            if views.count == tiles.count {
                tiles = views
                surfaceBuffer = wrapper
                src.trc = 0
            }
        }
        (lut, src.lutSize) = Self.lut(t, context: context)
        if let preview = linearPreview { Retire.later(preview) }
        linearPreview = nil
        fitCanvas = nil
        colorReady = true
        if let context = pendingPyramid {
            pendingPyramid = nil
            startPyramid(context: context)
        }
        onColorReady?()
    }

    /// The same pixels in another orientation (#126: their file was turned). Textures and pyramid are of the stored image and
    /// stay; the canvas drawn ahead is of the view it opened with.
    func turn(as image: DecodedImage) {
        self.image = image
        fitCanvas = nil
    }

    func levelSize(_ L: Int) -> (Int, Int) { (max(1, width >> L), max(1, height >> L)) }

    func cancel() { cancelLock.lock(); cancelledFlag = true; cancelLock.unlock() }
    var isCancelled: Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelledFlag }

    /// A view or a fit canvas waits for level `L` (main thread): the pyramid job publishes once it is built.
    func requestLevel(_ L: Int) {
        cancelLock.lock(); requestedLevel = L; cancelLock.unlock()
    }

    fileprivate var levelRequested: Int { cancelLock.lock(); defer { cancelLock.unlock() }; return requestedLevel }

    /// Main thread: record finished levels (one turn for all of them, the stats of a finished build with the last).
    fileprivate func publish(_ built: [(level: Int, texture: MTLTexture)], stats: (wallMs: Double, gpuMs: Double)?) {
        guard let last = built.last?.level else { return }
        Self.publishTurns += 1
        for (L, texture) in built { levels[L] = texture }
        var r = 0
        if last >= firstLevel {
            r = firstLevel - 1
            while r + 1 <= maxLevel, levels[r + 1] != nil { r += 1 }
            if r < firstLevel { r = 0 }
        }
        readyLevel = max(readyLevel, r)
        if let stats { pyramidStats = stats }
        onLevelReady?(last)
    }

    /// Highest built level ≤ `wanted` (0 = level 0).
    func bestLevel(atMost wanted: Int) -> Int {
        guard wanted >= firstLevel, readyLevel >= firstLevel else { return 0 }
        return min(wanted, readyLevel)
    }

    /// The level the HQ pass reads at reduction `f` (full-resolution stored pixels per device pixel), if built.
    func wantedLevel(f: Double) -> Int {
        let fT = f * max(scaleX, scaleY)
        return fT > 1 + 1e-9 ? min(Int(floor(log2(fT) + 1e-9)), maxLevel) : 0
    }

    /// Start building the pyramid on the background queue (idempotent). After `dropLevels` it continues from the
    /// highest level kept.
    func startPyramid(context: RenderContext) {
        guard !defersPyramid, !buildStarted, isUsable, maxLevel >= firstLevel, readyLevel < maxLevel else { return }
        guard colorReady else { pendingPyramid = context; return }
        buildStarted = true
        let start = readyLevel >= firstLevel ? readyLevel + 1 : firstLevel
        let job = PyramidJob(image: self, context: context, start: start, source: start > firstLevel ? levels[start - 1] : nil)
        PyramidJob.queue.async { job.run() }
    }

    /// Main thread: free the levels above `keep` (memory pressure, off the main thread); `startPyramid` rebuilds them.
    /// Only a finished build is trimmed, so no running job publishes into the gap.
    func dropLevels(above keep: Int) {
        guard maxLevel >= firstLevel, readyLevel >= maxLevel, keep < maxLevel else { return }
        let kept = keep >= firstLevel ? keep : 0
        Retire.later(levels[(kept + 1)...].compactMap { $0 })
        for L in (kept + 1)...maxLevel { levels[L] = nil }
        readyLevel = kept
        buildStarted = false
    }

    /// Main thread: rebuild levels `dropLevels` freed once a view at reduction `f` reads one of them again.
    func rebuildLevels(for f: Double, context: RenderContext) {
        let wanted = wantedLevel(f: f)
        if wanted >= firstLevel, wanted > readyLevel { startPyramid(context: context) }
    }
}

/// 2^m decimation taps: Lanczos-3 stretched by `factor`, centred on the output texel.
func decimationWeights(factor d: Int) -> (weights: [Float], baseOff: Int) {
    let centre = Double(d - 1) / 2
    let radius = 3.0 * Double(d)
    let lo = Int(ceil(centre - radius)), hi = Int(floor(centre + radius))
    var w: [Double] = []
    for i in lo...hi { w.append(lanczos3(Double(i) - centre, stretch: Double(d))) }
    let s = w.reduce(0, +)
    return (w.map { Float($0 / s) }, lo)
}

@inline(__always) func lanczos3(_ x: Double, stretch: Double = 1) -> Double {
    let v = abs(x / stretch)
    guard v < 3 else { return 0 }
    if v < 1e-12 { return 1 }
    let a = Double.pi * v
    return 3 * sin(a) * sin(a / 3) / (a * a)
}

/// Builds the pyramid of one `GPUImage` in command buffers of ≈ 1–2 ms GPU time each, committing the next only
/// after the previous one completed so frames never queue behind more than one chunk.
private final class PyramidJob: @unchecked Sendable {
    static let queue = DispatchQueue(label: "com.thilllon.peekaboo.pyramid", qos: .userInitiated)
    /// Output texels per command buffer (≈ 0.3 ns per texel-pass on M4 Pro → ~1.2 ms).
    static let texelBudget = 4_000_000

    let image: GPUImage
    let context: RenderContext
    /// First level to build, and the built level below it that it decimates (nil: `firstLevel`, from level 0).
    let first: Int
    let source: MTLTexture?
    init(image: GPUImage, context: RenderContext, start: Int, source: MTLTexture?) {
        self.image = image
        self.context = context
        first = start
        self.source = source
    }

    func run() {
        let start = Trace.now()
        let device = context.device
        let img = image
        var previous = source
        let (w2, _) = img.levelSize(first)
        let maxBandTmpRows = 2 * 256 * (1 << (img.firstLevel - 1)) + 64 * (1 << img.firstLevel)
        let tmpDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: max(1, w2),
                                                               height: maxBandTmpRows, mipmapped: false)
        tmpDesc.usage = [.shaderRead, .shaderWrite]
        tmpDesc.storageMode = .private
        guard let tmp = device.makeTexture(descriptor: tmpDesc) else { return }
        // Level 0 is read in place (zero copy): a private, GPU-tiled copy measured no faster (5.17 vs 5.25 ms
        // per 3456×2234 settle frame) and would cost 4 bytes per pixel.
        let levelZero = img.tileArray
        // Built levels not handed to the main thread yet: one main-queue turn when the level a view or a fit canvas
        // waits for is built, one at the end (not one per level, #147). The image is held weakly there, and one let go
        // of meanwhile goes to `Retire` (`retireIfLetGo`), so its last release never happens on the main thread; levels
        // it no longer takes are freed off it.
        var unpublished: [(level: Int, texture: MTLTexture)] = []
        var publishedUpTo = first - 1
        func hand(stats: (wallMs: Double, gpuMs: Double)?) {
            let built = unpublished
            unpublished = []
            DispatchQueue.main.async { [weak img] in
                guard let img else { return Retire.later(built.map(\.texture)) }
                img.publish(built, stats: stats)
                img.retireIfLetGo()
            }
        }
        var cb: MTLCommandBuffer?
        var encoder: MTLComputeCommandEncoder?
        var pending = 0
        var gpuSeconds = 0.0
        var chunks = 0
        func flush() {
            encoder?.endEncoding(); encoder = nil
            if let c = cb {
                c.commit(); c.waitUntilCompleted()
                gpuSeconds += c.gpuEndTime - c.gpuStartTime
                chunks += 1
            }
            cb = nil; pending = 0
        }
        /// Stopped early: what is built still goes to the image, as each level did when it was built.
        func stop() {
            flush()
            if !unpublished.isEmpty { hand(stats: nil) }
        }
        for L in first...img.maxLevel {
            if img.isCancelled { return stop() }
            let factor = L == img.firstLevel ? (1 << img.firstLevel) : 2
            let (sw, sh) = L == img.firstLevel ? (img.width, img.height) : img.levelSize(L - 1)
            let (dw, dh) = img.levelSize(L)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: dw, height: dh, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            guard let dst = device.makeTexture(descriptor: desc) else { return stop() }
            let (weights, baseOff) = decimationWeights(factor: factor)
            let taps = weights.count
            // Band height so that the H-pass rows fit the tmp texture.
            let bandRows = max(1, min(dh, (maxBandTmpRows - taps - 2) / factor))
            var r0 = 0
            while r0 < dh {
                let r1 = min(dh, r0 + bandRows)
                let hr0 = max(0, r0 * factor + baseOff)
                let hr1 = min(sh - 1, (r1 - 1) * factor + baseOff + taps - 1)
                let tmpRows = max(1, hr1 - hr0 + 1)
                if cb == nil {
                    cb = context.queue.makeCommandBuffer()
                    cb?.label = "pyramid"
                    encoder = cb?.makeComputeCommandEncoder()
                }
                guard let e = encoder else { return stop() }
                var d = DP(taps: Int32(taps), baseOff: Int32(baseOff), factor: Int32(factor), srcW: Int32(sw), srcH: Int32(sh),
                           dstW: Int32(dw), dstH: Int32(dh), rowStart: Int32(hr0), dstRow0: Int32(r0), tmpRows: Int32(tmpRows),
                           fromLevel0: L == img.firstLevel ? 1 : 0, pad: 0)
                e.setComputePipelineState(L == img.firstLevel ? context.downHSource : context.downHLevel)
                e.setTextures(levelZero, range: 0..<16)
                e.setTexture(previous ?? context.dummy, index: 16)
                e.setTexture(tmp, index: 17)
                e.setBytes(&d, length: MemoryLayout<DP>.stride, index: 0)
                weights.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: 1) }
                var info = img.src
                e.setBytes(&info, length: MemoryLayout<SrcInfo>.stride, index: 4)
                e.setBuffer(img.lut, offset: 0, index: 5)
                e.dispatchThreads(MTLSize(width: dw, height: tmpRows, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                e.memoryBarrier(scope: .textures)
                e.setComputePipelineState(context.downV)
                e.setTexture(tmp, index: 0)
                e.setTexture(dst, index: 1)
                e.dispatchThreads(MTLSize(width: dw, height: r1 - r0, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                e.memoryBarrier(scope: .textures)
                pending += dw * tmpRows * (factor == 2 ? 1 : factor / 2) + dw * (r1 - r0)
                if pending >= Self.texelBudget { flush() }
                r0 = r1
            }
            flush()
            previous = dst
            unpublished.append((L, dst))
            let wanted = img.levelRequested
            if L < img.maxLevel, wanted >= img.firstLevel, L >= wanted, publishedUpTo < wanted {
                publishedUpTo = L
                hand(stats: nil)
            }
        }
        let ms = Trace.ms(since: start)
        let gpuMs = gpuSeconds * 1000
        hand(stats: (ms, gpuMs))
        Trace.log("pyramid \(img.width)x\(img.height) levels \(first)...\(img.maxLevel): \(chunks) chunks, "
                  + "GPU \(String(format: "%.2f", gpuMs)) ms, wall \(String(format: "%.2f", ms)) ms")
    }
}
