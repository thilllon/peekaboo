import CoreGraphics
import Foundation
import ImageIO
import Metal
import PeekabooCore
import QuartzCore
import simd

/// How the image is scaled into the view.
public enum ZoomMode: Equatable, Sendable {
    /// Whole image visible.
    case fit
    /// Whole image visible, never above 100 %: a larger image fits, a smaller one shows at 100 % (`view.fit = "shrink"`,
    /// #113). The renderer's `fit` names which of the two fits is in use.
    case shrinkToFit
    /// View completely covered.
    case fill
    /// Fixed magnification: device pixels per image pixel (1 = 100 %).
    case scale(Double)

    /// `.fit` or `.shrinkToFit`.
    public var isFit: Bool { self == .fit || self == .shrinkToFit }

    /// Device pixels per full-resolution image pixel of an image of `display` pixels (after rotation) in a view of
    /// `drawable` device pixels.
    static func scale(_ mode: ZoomMode, display: SIMD2<Double>, drawable: SIMD2<Double>) -> Double {
        guard display.x > 0, display.y > 0 else { return 1 }
        switch mode {
        case .fit: return min(drawable.x / display.x, drawable.y / display.y)
        case .shrinkToFit: return min(drawable.x / display.x, drawable.y / display.y, 1)
        case .fill: return max(drawable.x / display.x, drawable.y / display.y)
        case .scale(let s): return s
        }
    }
}

public enum Background: String, Sendable, CaseIterable {
    case black, gray, checker
}

/// The GPU parameters of a `ResampleFilter` (the shader's `kern`).
extension ResampleFilter {
    var id: Int32 { switch self { case .lanczos3: return 0; case .soft: return 1; case .crisp: return 2 } }
    var radius: Double { switch self { case .lanczos3: return 3; case .soft: return 2; case .crisp: return 2.5 } }
    var bc: (Float, Float) { self == .soft ? (1.0 / 3, 1.0 / 3) : (0, 0) }
}

public struct RenderSettings: Sendable, Equatable {
    public var background: Background = .black
    /// Kernel of the high-quality pass (`[view] resample_filter`).
    public var filter: ResampleFilter = .lanczos3
    /// −2…+2 (`[view] sharpness`); positive values sharpen (kernel blur = 1 − 0.05·sharpness).
    public var sharpness: Double = 0
    /// Delay of the high-quality re-rasterisation after a gesture settles (0: every frame is high quality).
    public var refineDelayMs: Double = 90
    /// Draw the texel grid at a zoom (`ZoomMode.scale`) of ≥ 800 % of the full-resolution tier (the present pass of
    /// the sharp path); never at `.fit` or `.fill`, which enlarge a small image that far without being asked. On by
    /// default, as the app's `[view] pixel_grid`, so that applying the default configuration changes nothing.
    public var pixelGrid: Bool = true
    /// Libplacebo-style anti-ringing (`[view] anti_ringing`): 0.5 when shrinking, 0.6 when enlarging.
    public var antiRinging: Bool = true
    /// The inspection overlays (#116), each turned on and off by a key for the session; all computed from the frame on
    /// screen (the displayed image at its zoom), never from the file, which never changes. `histogram`: R, G, B and luma
    /// of the image's pixels on screen in a box at the top right; `clipping`: pixels at the drawable's white red, at its
    /// black blue; `focusPeaking`: sharp edges green; `exposureBoost`: the image on screen brighter by `exposureStops`. While all
    /// are off a frame is drawn as without them: no pass, no texture, no buffer.
    public var histogram = false
    public var clipping = false
    public var focusPeaking = false
    public var exposureBoost = false
    /// Stops the exposure boost brightens the image on screen by (`[view] exposure_boost`).
    public var exposureStops: Double = 1
    /// Any inspection overlay is on.
    public var inspects: Bool { histogram || clipping || focusPeaking || exposureBoost }
    public init() {}
}

/// Process-wide GPU objects. `prewarm()` creates the device and compiles shaders on a
/// background thread at launch so the first window never waits for them (R6: fully hidden
/// behind AppKit initialisation).
public final class RenderContext: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let presentSDR: MTLRenderPipelineState
    let presentFloat: MTLRenderPipelineState
    /// The library the pipelines come from (the HUD overlay's are made from it later, `overlayPipelines`).
    private let library: MTLLibrary
    let axisWeights: MTLComputePipelineState
    let resampleHLevel: MTLComputePipelineState
    let resampleHFast: MTLComputePipelineState
    let resampleHFastSigmoid: MTLComputePipelineState
    let resampleHGeneral: MTLComputePipelineState
    let resampleVLinear: MTLComputePipelineState
    let resampleVSigmoid: MTLComputePipelineState
    let downHLevel: MTLComputePipelineState
    let downHSource: MTLComputePipelineState
    let downV: MTLComputePipelineState
    let convertLinear: MTLComputePipelineState
    /// 1×1 texture bound to unused slots.
    let dummy: MTLTexture
    /// The 16 tile slots without an image (every one the dummy).
    private let noTiles: [MTLTexture?]
    /// The colour table of every image without one (two entries; the shaders read none): one buffer, not one per image.
    let emptyLUT: MTLBuffer

    private static let lock = NSLock()
    private static var started = false
    private static var instance: RenderContext?
    private static let ready = DispatchSemaphore(value: 0)

    /// Start GPU initialisation on a background thread (idempotent). Call first thing in `main`.
    public static func prewarm() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        let thread = Thread {
            let context = RenderContext()
            lock.lock(); instance = context; lock.unlock()
            ready.signal()
            // Then the HUD overlay's, which no first frame needs (its box lands after it): on a cold shader cache their
            // compile took 10 ms, which the first photo waited for when made before `ready`.
            context.prepareOverlay()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// The shared context, waiting for `prewarm()` to finish if needed.
    public static var shared: RenderContext {
        prewarm()
        ready.wait()
        ready.signal()
        lock.lock(); defer { lock.unlock() }
        return instance!
    }

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fatalError("Peekaboo requires a Metal device")
        }
        self.device = device
        self.queue = queue
        let start = Trace.now()
        do {
            let library = try device.makeLibrary(source: Shaders.source, options: Self.compileOptions())
            self.library = library
            func compute(_ name: String) throws -> MTLComputePipelineState {
                try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
            }
            func present(_ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "fullscreenVS")
                descriptor.fragmentFunction = library.makeFunction(name: "presentFS")
                descriptor.colorAttachments[0].pixelFormat = format
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            presentSDR = try present(.bgra8Unorm)
            presentFloat = try present(.rgba16Float)
            axisWeights = try compute("axisWeights")
            resampleHLevel = try compute("resampleH_level")
            resampleHFast = try compute("resampleH_fast")
            resampleHFastSigmoid = try compute("resampleH_fastSigmoid")
            resampleHGeneral = try compute("resampleH_general")
            resampleVLinear = try compute("resampleV_linear")
            resampleVSigmoid = try compute("resampleV_sigmoid")
            downHLevel = try compute("downH_level")
            downHSource = try compute("downH_source")
            downV = try compute("downV")
            convertLinear = try compute("convertLinear")
        } catch {
            fatalError("shader compilation failed: \(error)")
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        dummy = device.makeTexture(descriptor: d)!
        noTiles = Array(repeating: dummy, count: 16)
        emptyLUT = device.makeBuffer(bytes: [Float](repeating: 0, count: 2), length: 8, options: .storageModeShared)!
        Trace.log("render context ready in \(String(format: "%.1f", Trace.ms(since: start))) ms")
    }

    /// Fast math, in the newest Metal language version the running system compiles (macOS 14: MSL 3.1).
    /// `mathMode` replaced `fastMathEnabled` in macOS 15.
    static func compileOptions() -> MTLCompileOptions {
        let options = MTLCompileOptions()
        if #available(macOS 15, *) { options.mathMode = .fast } else { options.fastMathEnabled = true }
        return options
    }

    func presentPipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState {
        format == .rgba16Float ? presentFloat : presentSDR
    }

    /// The HUD overlay's pipelines (blended premultiplied over), one per drawable format: for boxes of white text, whose
    /// texture holds its coverage, and for boxes with colour glyphs (`OverlayBox.isColor`).
    struct OverlayPipelines {
        let sdr: MTLRenderPipelineState
        let float: MTLRenderPipelineState
        func callAsFunction(_ format: MTLPixelFormat) -> MTLRenderPipelineState { format == .rgba16Float ? float : sdr }
    }

    /// Made after the context is ready (`prewarm`'s thread, or the HUD's queue before it draws its first box of each kind:
    /// `prepareOverlay`), so no first frame waits for them; any thread, once. Each kind has its own lock, held while it
    /// compiles (about 10 ms on a cold shader cache), so that a lookup of the white text's pipelines (the main thread's
    /// first frame with a line) never waits for the colour ones a neighbour's emoji has the HUD's queue make.
    let coverageLock = NSLock()
    let colorLock = NSLock()
    private var coverageOverlay: OverlayPipelines?
    private var colorOverlay: OverlayPipelines?

    /// Make the HUD overlay's pipelines if they are not made yet (`color`: also those of boxes with colour glyphs). The
    /// HUD calls it before it hands the renderer a box, so the main thread only looks them up.
    public func prepareOverlay(color: Bool = false) {
        _ = overlayPipelines(color: false)
        if color { _ = overlayPipelines(color: true) }
    }

    /// A context of its own, not the shared one, made as `prewarm` makes it up to `ready` (tests).
    static func makeForTests() -> RenderContext { RenderContext() }

    /// The overlay's pipelines of that kind are made (tests).
    func hasOverlayPipelines(color: Bool) -> Bool {
        color ? colorLock.withLock { colorOverlay != nil } : coverageLock.withLock { coverageOverlay != nil }
    }

    func overlayPipelines(color: Bool) -> OverlayPipelines {
        let lock = color ? colorLock : coverageLock
        lock.lock()
        defer { lock.unlock() }
        if let made = color ? colorOverlay : coverageOverlay { return made }
        func make(_ format: MTLPixelFormat, _ fragment: String) -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "overlayVS")
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = format
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            do {
                return try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                fatalError("shader compilation failed: \(error)")
            }
        }
        let start = Trace.now()
        let made = color ? OverlayPipelines(sdr: make(.bgra8Unorm, "overlayColorFS"), float: make(.rgba16Float, "overlayColorLinearFS"))
            : OverlayPipelines(sdr: make(.bgra8Unorm, "overlayFS"), float: make(.rgba16Float, "overlayFS"))
        if color { colorOverlay = made } else { coverageOverlay = made }
        Trace.log("overlay pipelines\(color ? " (colour)" : "") ready in \(String(format: "%.2f", Trace.ms(since: start))) ms")
        return made
    }

    /// The inspection overlays' pipelines (#116), from a library of their own (`InspectShaders`): the pass that draws the
    /// frame to the drawable with the overlays, the histogram's box (blended), one each per drawable format, and the
    /// histogram's two compute kernels.
    struct InspectPipelines {
        let frameSDR, frameFloat: MTLRenderPipelineState
        let histogramSDR, histogramFloat: MTLRenderPipelineState
        let count, scale: MTLComputePipelineState
        func frame(_ format: MTLPixelFormat) -> MTLRenderPipelineState { format == .rgba16Float ? frameFloat : frameSDR }
        func histogram(_ format: MTLPixelFormat) -> MTLRenderPipelineState {
            format == .rgba16Float ? histogramFloat : histogramSDR
        }
    }

    /// Made the first time an overlay is turned on, off the main thread (`prepareInspection`: the app's toggle, or the
    /// renderer's first frame that wants them, which draws without them until they are made): launch never compiles them.
    private let inspectLock = NSLock()
    private var inspect: InspectPipelines?
    private var inspectRequested = false
    /// Every renderer whose frame wanted the overlays before they were made (each pane and window), redrawn when they are.
    private var inspectWaiters: [ObjectIdentifier: () -> Void] = [:]

    /// Compile the inspection overlays' library and pipelines if they are not made yet (any thread but the main one: on a
    /// cold shader cache it takes tens of milliseconds). Idempotent.
    public func prepareInspection() { _ = inspectionPipelines() }

    /// The inspection pipelines if made, else nil, after asking a utility thread to make them (once) and calling the
    /// `ready` of every `owner` that asked meanwhile (the last one each) on the main queue when they are. Never waits.
    func inspectionPipelinesIfReady(for owner: AnyObject, ready: @escaping () -> Void) -> InspectPipelines? {
        inspectLock.lock()
        defer { inspectLock.unlock() }
        if let inspect { return inspect }
        inspectWaiters[ObjectIdentifier(owner)] = ready
        if !inspectRequested {
            inspectRequested = true
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                prepareInspection()
                DispatchQueue.main.async { [self] in
                    let waiters = inspectLock.withLock {
                        defer { inspectWaiters = [:] }
                        return inspectWaiters.values
                    }
                    for ready in waiters { ready() }
                }
            }
        }
        return nil
    }

    /// The inspection pipelines are made (tests).
    var hasInspectionPipelines: Bool { inspectLock.withLock { inspect != nil } }

    func inspectionPipelines() -> InspectPipelines {
        inspectLock.lock()
        if let inspect { inspectLock.unlock(); return inspect }
        inspectLock.unlock()
        let start = Trace.now()
        let made: InspectPipelines
        do {
            let library = try device.makeLibrary(source: InspectShaders.source, options: Self.compileOptions())
            func render(_ format: MTLPixelFormat, _ vertex: String, _ fragment: String, blended: Bool) throws -> MTLRenderPipelineState {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: vertex)
                descriptor.fragmentFunction = library.makeFunction(name: fragment)
                let attachment = descriptor.colorAttachments[0]!
                attachment.pixelFormat = format
                if blended {
                    attachment.isBlendingEnabled = true
                    attachment.sourceRGBBlendFactor = .one
                    attachment.sourceAlphaBlendFactor = .one
                    attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            func compute(_ name: String) throws -> MTLComputePipelineState {
                try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
            }
            made = InspectPipelines(
                frameSDR: try render(.bgra8Unorm, "inspectVS", "inspectFS", blended: false),
                frameFloat: try render(.rgba16Float, "inspectVS", "inspectFS", blended: false),
                histogramSDR: try render(.bgra8Unorm, "histogramVS", "histogramFS", blended: true),
                histogramFloat: try render(.rgba16Float, "histogramVS", "histogramFS", blended: true),
                count: try compute("histogramCount"), scale: try compute("histogramScale"))
        } catch {
            fatalError("shader compilation failed: \(error)")
        }
        inspectLock.lock()
        defer { inspectLock.unlock() }
        // Two threads may have compiled at once: the first one kept is the one every frame uses.
        if let inspect { return inspect }
        inspect = made
        Trace.log("inspection pipelines ready in \(String(format: "%.2f", Trace.ms(since: start))) ms")
        return made
    }

    /// Bind the level-0 tiles of `image` to compute texture slots 0..<16.
    func bindTiles(_ encoder: MTLComputeCommandEncoder, _ image: GPUImage?) {
        encoder.setTextures(tileArray(image), range: 0..<16)
    }

    /// The 16 tile slots of `image` (made with the image, not per frame).
    func tileArray(_ image: GPUImage?) -> [MTLTexture?] { image?.tileArray ?? noTiles }
}

// MARK: - Geometry helpers

/// A signed permutation matrix [[a, b], [c, d]] (the dihedral group of the square): EXIF orientations,
/// quarter turns and flips. Acts on centred coordinates.
struct Perm: Equatable {
    var a: Int, b: Int, c: Int, d: Int
    static let identity = Perm(a: 1, b: 0, c: 0, d: 1)
    static let clockwise = Perm(a: 0, b: -1, c: 1, d: 0)
    static let flipH = Perm(a: -1, b: 0, c: 0, d: 1)
    static let flipV = Perm(a: 1, b: 0, c: 0, d: -1)

    static func * (l: Perm, r: Perm) -> Perm {
        Perm(a: l.a * r.a + l.b * r.c, b: l.a * r.b + l.b * r.d, c: l.c * r.a + l.d * r.c, d: l.c * r.b + l.d * r.d)
    }
    var transposed: Perm { Perm(a: a, b: c, c: b, d: d) }
    func apply(_ v: SIMD2<Double>) -> SIMD2<Double> { SIMD2(Double(a) * v.x + Double(b) * v.y, Double(c) * v.x + Double(d) * v.y) }
    func apply(_ v: SIMD2<Int>) -> SIMD2<Int> { SIMD2(a * v.x + b * v.y, c * v.x + d * v.y) }

    /// Stored pixels -> displayed (oriented) pixels for an EXIF orientation.
    static func exif(_ o: CGImagePropertyOrientation) -> Perm {
        switch o {
        case .up: return .identity
        case .upMirrored: return Perm(a: -1, b: 0, c: 0, d: 1)
        case .down: return Perm(a: -1, b: 0, c: 0, d: -1)
        case .downMirrored: return Perm(a: 1, b: 0, c: 0, d: -1)
        case .leftMirrored: return Perm(a: 0, b: 1, c: 1, d: 0)
        case .right: return Perm(a: 0, b: -1, c: 1, d: 0)
        case .rightMirrored: return Perm(a: 0, b: -1, c: -1, d: 0)
        case .left: return Perm(a: 0, b: 1, c: -1, d: 0)
        @unknown default: return .identity
        }
    }
}

/// HQ canvas (linear Display P3, premultiplied, stored-axis orientation).
struct HQCanvas {
    let texture: MTLTexture
    let width: Int, height: Int
    var key: AnyHashable?
    let source: ObjectIdentifier
    let level: Int
    let f: Double
    let minv: Perm
    /// Stored-space position of canvas pixel (0,0)'s centre.
    let origin: SIMD2<Double>
    let drawable: SIMD2<Double>
}

// MSL mirrors: Swift only writes them and passes them with setBytes; the shaders read every field, padding
// included (periphery reports them as assign-only).
struct RP {
    var ox: Float = 0, oy: Float = 0, sx: Float = 1, sy: Float = 1, kx: Float = 1, ky: Float = 1
    var radius: Float = 3, antiring: Float = 0, B: Float = 0, C: Float = 0
    var filter: Int32 = 0, srcW: Int32 = 1, srcH: Int32 = 1, dstW: Int32 = 1, dstH: Int32 = 1
    var rowStart: Int32 = 0, dstRow0: Int32 = 0, light: Int32 = 0, fromLevel0: Int32 = 0, tmpRows: Int32 = 1
}

struct AW { var o: Float = 0, s: Float = 1, k: Float = 1, radius: Float = 3, B: Float = 0, C: Float = 0; var filter: Int32 = 0, n: Int32 = 0 }

struct OverlayP {
    var rect: SIMD4<Float>
    var viewport: SIMD2<Float>
    var radius: Float
    var boxAlpha: Float
    var texScale: Float
}

struct InspectP {
    var imageRect: SIMD4<Float>
    var peakLo: SIMD2<Float>, peakHi: SIMD2<Float>
    var gain: Float
    var clipping: Int32
    var peaking: Int32
    var encoded: Int32
    var ditherAmp: Float
    var peakThreshold: Float
    var white: Float
    var pad0: Float = 0
}

struct HistogramCountP {
    var rect: SIMD4<Int32>
    var white: Float
    var encoded: Int32
    var pad0: Float = 0, pad1: Float = 0
}

struct HistogramP {
    var rect: SIMD4<Float>
    var viewport: SIMD2<Float>
    var radius: Float
    var boxAlpha: Float
    var inset: Float
    var encode: Int32
    var pad0: Float = 0, pad1: Float = 0
}

struct PresentP {
    var imageRect = SIMD4<Float>(0, 0, 0, 0)
    var bg0 = SIMD4<Float>(0, 0, 0, 1), bg1 = SIMD4<Float>(0, 0, 0, 1)
    var m0 = SIMD2<Float>(1, 0), m1 = SIMD2<Float>(0, 1), off = SIMD2<Float>(0, 0)
    var p0 = SIMD2<Int32>(1, 0), p1 = SIMD2<Int32>(0, 1), t = SIMD2<Int32>(0, 0)
    var canvasSize = SIMD2<Int32>(1, 1)
    var checker: Float = 0
    var mode: Int32 = 0
    var encode: Int32 = 1
    var ditherAmp: Float = 1.0 / 255.0
    var zoom: Float = 1
    var gridAlpha: Float = 0
    var lod: Float = 0
    var levelA: Int32 = 0
    var levelB: Int32 = -1
    var pad0: Int32 = 0, pad1: Int32 = 0, pad2: Int32 = 0
}

/// Draws one image into a `CAMetalLayer` with zoom, pan, rotation and flips — PPR (Peekaboo Progressive Resampler).
///
/// Coordinates: view points, origin top-left, y down. Main-thread only.
///
/// Every stage draws in one image coordinate system (full-resolution stored pixels), so swapping in a better tier
/// never moves the picture: Stage 0 previews use a cubic B-spline; screen and full tiers use a linear-light Lanczos-3
/// pyramid plus a constant-cost residual Lanczos-3 pass (r ∈ [1, 2)) rendered into a canvas; 1:1 is an exact copy,
/// ≥ 400 % sharp-bilinear; gestures draw trilinear and re-rasterise `refineDelayMs` after they settle.
public final class Renderer {
    public static let drawableFormat: MTLPixelFormat = .bgra8Unorm

    public let layer: CAMetalLayer
    public var settings = RenderSettings() {
        didSet {
            guard settings != oldValue else { return }
            if settings.filter != oldValue.filter || settings.sharpness != oldValue.sharpness
                || settings.antiRinging != oldValue.antiRinging {
                canvas = nil
                invalidateFitCanvases()
            }
            if !settings.inspects {
                // Every overlay off: their texture and buffer go, so that nothing of them is held.
                inspectFrame = nil
                histogramBins = nil
            }
            requestDisplay()
        }
    }
    /// Keep zoom and pan when switching to another image: the zoom mode stays, and the same point of the picture
    /// relative to its size (the same pixel for images of the same size) stays at the view centre.
    public var keepZoom = false
    /// Asks the host to call `render()` soon (e.g. a refinement became available).
    public var onNeedsDisplay: (() -> Void)?

    public private(set) var zoomMode: ZoomMode = .fit
    /// The fit another file opens with and `zoom.fit` goes to: `.fit` or `.shrinkToFit` (`view.fit`, #113). The host
    /// sets the zoom on screen itself; the neighbours' prepared fit canvases are made again.
    public var fit: ZoomMode = .fit {
        didSet {
            assert(fit.isFit, "fit is .fit or .shrinkToFit")
            if fit != oldValue { invalidateFitCanvases() }
        }
    }
    public private(set) var image: DecodedImage?
    public private(set) var quarterTurns = 0
    public private(set) var flippedHorizontally = false
    public private(set) var flippedVertically = false
    /// The user has turned or flipped the photo since it came on screen, be it back to as it was (`imageTook`).
    public private(set) var isTurnedByUser = false
    /// GPU time of the last completed frame (ms), for tracing and the bench (written by the frame's completed handler,
    /// on Metal's thread: no main-queue turn per frame).
    public var lastFrameGPUms: Double { frameGPUTime.load() }
    private let frameGPUTime = GPUTime()
    /// Which path drew the last frame (tracing, tests).
    public var lastPath: String { frames == 0 ? "none" : "\(lastMode)" }
    /// Frames encoded (tests: a compare pane that has nothing new draws none).
    public private(set) var frames = 0
    /// The present pass's descriptor, the same for every frame but its target.
    private let passDescriptor: MTLRenderPassDescriptor = {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        return pass
    }()
    /// Present mode of the last frame: true = vsync-aligned (`displaySyncEnabled`), false = immediate. Traced too.
    public private(set) var lastFrameDisplaySync = false
    /// The last frame ran a resampling pass (HQ canvas or preview conversion); false = present only (tests, bench).
    public private(set) var lastFrameRasterised = false
    /// The next frames may not re-rasterise the canvas: one that would draws the gesture path instead and sets
    /// `deferredRaster`, so that a later frame makes it. Compare mode spreads its panes' settle frames this way
    /// (`canvasesPerFrame`, #104).
    public var defersRaster = false
    /// The last frame drew the gesture path in place of the canvas `defersRaster` held back.
    public private(set) var deferredRaster = false
    /// Canvases that compare mode's panes re-rasterise in one frame: the selected pane's first, then those held back
    /// before; the rest in the next frame (#104). Two of four panes are half the view, which re-rasterises within
    /// the single view's settle frame; two panes side by side never wait.
    public static let canvasesPerFrame = 2
    /// An animation drives frames (besides gestures between `beginInteraction()` and `endInteraction()`): present
    /// vsync-aligned while it runs so continuous motion never tears.
    public var isAnimating = false { didSet { updatePresentMode() } }

    /// A box of the HUD overlay, composited over every frame: `text` holds the coverage of its white text (one byte per
    /// pixel, `rect`'s size), over a black box of opacity `boxAlpha` with corners of `cornerRadius` (drawable pixels).
    /// `isColor`: the text has colour glyphs (emoji), and `text` holds it premultiplied, RGBA in encoded Display P3.
    /// `textScale`: texels of `text` per drawable pixel (1; a box drawn for the backing scale before a change shows
    /// scaled until its own lands).
    public struct OverlayBox {
        public let text: MTLTexture
        public let rect: CGRect
        public let cornerRadius: CGFloat
        public let boxAlpha: Float
        public let isColor: Bool
        public let textScale: Float

        public init(text: MTLTexture, rect: CGRect, cornerRadius: CGFloat, boxAlpha: Float, isColor: Bool = false,
                    textScale: Float = 1) {
            self.text = text
            self.rect = rect
            self.cornerRadius = cornerRadius
            self.boxAlpha = boxAlpha
            self.isColor = isColor
            self.textScale = textScale
        }
    }

    /// The HUD's info line and details (`HUD`): drawn in the frame, so they change with the image and no Core
    /// Animation layer is committed when they do (#147). The host renders a frame after changing them.
    public var overlay: [OverlayBox] = []
    /// The overlay's pipelines, looked up in the context (a lock) at the first frame that needs them, then kept.
    private var coverageOverlay: RenderContext.OverlayPipelines?
    private var colorOverlay: RenderContext.OverlayPipelines?

    private func overlayPipelines(color: Bool) -> RenderContext.OverlayPipelines {
        if let made = color ? colorOverlay : coverageOverlay { return made }
        let made = context.overlayPipelines(color: color)
        if color { colorOverlay = made } else { coverageOverlay = made }
        return made
    }
    /// EDR headroom (× SDR white) the drawables of HDR images are tagged with (`contentsHeadroom`): 3 stops, above
    /// what current gain-map photos use (≈ 2–3 stops); the compositor clamps to what the display can show.
    public static let hdrHeadroom: CGFloat = 8

    private let context: RenderContext
    private var gpu: GPUImage?
    private var imageKey: AnyHashable?
    private var viewSize = CGSize(width: 1, height: 1)
    private var backingScale: CGFloat = 2
    /// Image-space point (display orientation, full-resolution pixels) at the view centre.
    private var center = SIMD2<Double>(0, 0)
    /// `center` as a fraction of the last image's display size: the pan `keepZoom` carries to the next file (also
    /// across an image-less file, e.g. one that failed to decode), and the one a file's first pixels take.
    private var relativeCenter = SIMD2<Double>(0.5, 0.5)

    private typealias Canvas = HQCanvas
    /// The canvas of the view on screen; one dropped is freed off the main thread (`Retire`).
    private var canvas: Canvas? {
        didSet { if let old = oldValue?.texture, old !== canvas?.texture { Retire.later(old) } }
    }
    /// How the last frame was drawn (`.canvas`: `canvas` is on screen).
    private var lastMode = Mode.background
    private var offscreenTarget: MTLTexture? { didSet { if oldValue !== offscreenTarget { Retire.later(oldValue) } } }
    private var canvasTexture: MTLTexture? { didSet { if oldValue !== canvasTexture { Retire.later(oldValue) } } }
    private var tmpTexture: MTLTexture? { didSet { if oldValue !== tmpTexture { Retire.later(oldValue) } } }
    /// The frame the present pass draws while an inspection overlay is on (the drawable's format, at least its size), and the
    /// histogram's bins: made when first needed, dropped when every overlay is off.
    private var inspectFrame: MTLTexture? { didSet { if oldValue !== inspectFrame { Retire.later(oldValue) } } }
    private var histogramBins: MTLBuffer? { didSet { if oldValue !== histogramBins { Retire.later(oldValue) } } }
    private var tables: (fx: MTLBuffer, wx: MTLBuffer, fy: MTLBuffer, wy: MTLBuffer, capacity: Int)? {
        didSet { if let old = oldValue, old.fx !== tables?.fx { Retire.later([old.fx, old.wx, old.fy, old.wy]) } }
    }
    private static let tmpRowsCapacity = 2048
    private static let panMargin = 128

    // Interaction / refinement.
    private var interacting = false
    private var cheapUntil: UInt64 = 0
    private var lastFrameWasCheap = false
    private var refineWork: DispatchWorkItem?
    /// The last frame used a lower pyramid level than wanted: redraw when it becomes ready.
    private var waitingForLevel = false
    /// The previous tier of the same file, drawn while the new tier's pyramid level builds (freed off the main thread).
    private var previousTier: GPUImage? { didSet { if oldValue !== previousTier { Retire.later(oldValue) } } }

    // Prepared neighbours (GPU resources built ahead of time).
    /// The shown image and the prepared ones, least recently used first, at most `preparedLimit`.
    private var prepared: [(id: ObjectIdentifier, gpu: GPUImage)] = []
    /// GPU images kept, the shown one included: 4 (it and three neighbours); a pane of compare mode keeps 2 (the one it
    /// shows and the one a slide would bring into it, #104).
    public var preparedLimit = 4
    /// Images whose GPU image `prepare` is making off the main thread (by pixel buffer).
    private var preparing: Set<ObjectIdentifier> = []
    /// Bumped by `trim`: GPU images made before it are dropped when they land.
    private var prepareGeneration = 0
    private static let prepareQueue = DispatchQueue(label: "com.thilllon.peekaboo.prepare", qos: .userInitiated)
    /// GPU images made (on any thread) and evicted from the prepared ones (tests, the trace).
    public private(set) var preparedStats = (made: 0, evicted: 0)
    /// Pre-rendered fit canvases kept for images other than the shown one (≈ 60 MB each at 3456×2234): every prepared
    /// neighbour's, ±1 and +2. A forward step lands the new +2 last, so with two kept it dropped the one of the image just
    /// left: a step back then rasterised its first frame (~1.2 ms more GPU before it showed, #147).
    private static let fitCanvasLimit = 3
    private var refitWork: DispatchWorkItem?

    private var hdrActive = false
    private var pressureSource: DispatchSourceMemoryPressure?

    /// `monitorsMemoryPressure`: trim on the system's memory-pressure events (as `ImagePipeline` does; see `trim`).
    public convenience init(layer: CAMetalLayer, monitorsMemoryPressure: Bool = true) {
        self.init(layer: layer, monitorsMemoryPressure: monitorsMemoryPressure, context: .shared)
    }

    /// A renderer of `context` (tests: one made with `RenderContext.makeForTests`).
    init(layer: CAMetalLayer, monitorsMemoryPressure: Bool, context: RenderContext) {
        self.context = context
        self.layer = layer
        layer.device = context.device
        layer.pixelFormat = Self.drawableFormat
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        layer.maximumDrawableCount = 3
        updatePresentMode()
        if monitorsMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let event = source?.data else { return }
                self.handleMemoryPressure(event)
            }
            source.resume()
            pressureSource = source
        }
    }

    deinit {
        pressureSource?.cancel()
        // Lets go of its images: a pyramid hand-off or colour probe still to come hands them to `Retire`
        // (`GPUImage.retireIfLetGo`), and a pyramid still building stops.
        for entry in prepared { entry.gpu.cancel() }
        gpu?.cancel()
        previousTier?.cancel()
    }

    // MARK: Memory

    /// Give back GPU memory (memory pressure; the host's window closed). Lets go of everything held for images other
    /// than the shown one — the prepared neighbours with their pixels (which return to the pool or the system once the
    /// pipeline has evicted them too), pyramids and fit canvases — and of the previous tier, a canvas no longer on
    /// screen, the scratch textures, the weight tables and the drawable taken ahead (#188); all are rebuilt lazily, so the next navigation to a dropped
    /// neighbour rasterises instead of presenting. `critical` also frees the shown image's pyramid levels above the one
    /// its view reads (rebuilt when a view reads them). The view on screen stays present-only. A host that also trims
    /// its decode cache calls this first, so the pixel buffers released here reach its pool before it is drained.
    public func trim(critical: Bool) {
        var released = prepared.map(\.gpu).filter { $0 !== gpu }
        if let p = previousTier, !released.contains(where: { $0 === p }) { released.append(p) }
        for g in released {
            g.cancel()
            g.onLevelReady = nil   // a level or colour transform landing later must not render a fit canvas for it
            g.onColorReady = nil
        }
        prepared.removeAll { $0.gpu !== gpu }
        // GPU images still being made are dropped when they land.
        prepareGeneration &+= 1
        preparing.removeAll()
        Retire.later(released)
        previousTier = nil
        refitWork?.cancel()
        refitWork = nil
        gpu?.fitCanvas = nil
        if lastMode != .canvas || canvas?.source != gpu.map(ObjectIdentifier.init) { canvas = nil }
        if canvasTexture !== canvas?.texture { canvasTexture = nil }
        tmpTexture = nil
        tables = nil
        offscreenTarget = nil
        drawableAhead.invalidate()   // the next frame takes its drawable on the main thread, as the first one does
        if critical, let gpu { gpu.dropLevels(above: gpu.bestLevel(atMost: gpu.wantedLevel(f: 1 / effectiveScale))) }
        Trace.log("renderer trim\(critical ? " (critical)" : ""): \(released.count) images released")
    }

    /// The system's memory-pressure event (main queue): `.warning` trims, `.critical` trims the shown image too.
    func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        trim(critical: event.contains(.critical))
    }

    // MARK: Content

    /// Show `image`. A different `key` (another file) resets rotation and — unless `keepZoom` — the view;
    /// the same key with a better tier swaps pixels in place without moving anything. `kept` false: an image for as long as
    /// it is shown and no longer (the photo switched to HDR, #130), which takes no place among the prepared ones: they stay
    /// ready, the photo's own tier with them, and its memory goes when another image is shown.
    public func setImage(_ image: DecodedImage?, key: AnyHashable?, kept: Bool = true) {
        let isNewFile = key != imageKey
        let hadImage = self.image != nil
        if hadImage { relativeCenter = center / displaySize }
        self.image = image
        imageKey = key
        let previous = gpu
        gpu = image.map { gpuImage(for: $0, kept: kept) }
        if let previous, previous !== gpu, !prepared.contains(where: { $0.gpu === previous }) {
            previous.cancel()
            Retire.later(previous)   // its last reference may be this one
        }
        if isNewFile {
            previousTier = nil
        } else if let previous, previous !== gpu, previous.isUsable {
            previousTier = previous
        }
        if let gpu {
            attach(gpu)
            gpu.startPyramid(context: context)
        }
        if isNewFile {
            canvas = nil
            quarterTurns = 0
            flippedHorizontally = false
            flippedVertically = false
            isTurnedByUser = false
            if keepZoom {
                center = relativeCenter * displaySize
            } else {
                zoomMode = fit
                center = displaySize / 2
                relativeCenter = SIMD2(0.5, 0.5)
            }
        } else if !hadImage, image != nil {
            // The file's first pixels: the pan it had without any (`relativeCenter`: kept, or given by `follow`) at
            // their size, not the top-left corner a centre of an image-less view clamps to.
            center = relativeCenter * displaySize
        }
        updateDynamicRange()
        clampCenter()
    }

    /// The file shown was renamed: `key` is its key from now on, and all of what is on screen stays as it is.
    public func rename(key: AnyHashable) {
        imageKey = key
        canvas?.key = key
    }

    /// Show a frame of the animation on screen: same file, same geometry (zoom, pan, rotation and flips stay). Frames
    /// bypass the prepared-neighbour cache, so playback never evicts the next image's prepared textures.
    ///
    /// While `playing`, frames build no pyramid: a view that needs a pyramid level (the frame shown below half size)
    /// draws bilinear from level 0, every other view takes its usual path (a level-0 HQ canvas, 1:1 copy, sharp
    /// bilinear). Measured on M4 Pro at 3456×2234 / 1440×900: the pyramid of a 3840×2160 frame costs 4.1 ms GPU
    /// (9 ms wall) per frame, the level-0 canvas 0.4–1.6 ms, bilinear 0.1–0.7 ms. Not playing (paused, stepped,
    /// finished): the full-quality path, pyramid included. The same frame again only switches that.
    public func setFrame(_ frame: DecodedImage, playing: Bool) {
        if let current = gpu, current.image.pixels === frame.pixels {
            current.defersPyramid = playing
            if !playing { current.startPyramid(context: context) }
            return
        }
        let made = GPUImage(image: frame, context: context)
        made.defersPyramid = playing
        if let previous = gpu, !prepared.contains(where: { $0.gpu === previous }) {
            previous.cancel()
            Retire.later(previous)
        }
        image = frame
        gpu = made
        previousTier = nil
        // The canvas shows the previous frame (it would be kept while a pyramid level builds, see `encodeFrame`).
        canvas = nil
        attach(made)
        made.startPyramid(context: context)
        configureDynamicRange(hdr: frame.isHDR)
        clampCenter()
    }

    /// Build GPU resources (textures, colour transform, pyramid) for an image that will probably be shown next,
    /// off the critical path (`prepare(_:)` with several).
    public func prepare(_ image: DecodedImage) { prepare([image]) }

    /// Build GPU resources (textures, colour transform, pyramid) for images that will probably be shown next, the
    /// likeliest last. Those already prepared become the most recently used entries first, in that order, so that
    /// making a missing one evicts none of them: a step to the next image makes one and evicts one (#147). The missing
    /// ones are made off the main thread and join in a later turn, which only inserts them, attaches their callbacks
    /// and starts their pyramid; `setImage` before that makes its image itself, as without preparation.
    ///
    /// Also pre-renders the HQ canvas of the fit view the image opens with at the current drawable size (once its
    /// pyramid level is ready), so `setImage` + `render` of a neighbour is a present-only frame (≈ 0.3 ms GPU instead
    /// of a residual pass). Invalidated by resizes and filter changes; at most `fitCanvasLimit` are kept.
    public func prepare(_ images: [DecodedImage]) {
        var missing: [DecodedImage] = []
        for image in images {
            if let known = touch(image) { start(known) } else { missing.append(image) }
        }
        for image in missing { make(image) }
    }

    /// The image is shown or prepared (tests, the trace).
    public func isPrepared(_ image: DecodedImage) -> Bool { knownGPUImage(image) != nil }

    /// The GPU image of `image` if it is shown or prepared; a prepared one becomes the most recently used entry.
    private func touch(_ image: DecodedImage) -> GPUImage? {
        let id = ObjectIdentifier(image.pixels)
        let known: GPUImage
        if let current = gpu, ObjectIdentifier(current.image.pixels) == id {
            known = current
        } else {
            guard let index = prepared.firstIndex(where: { $0.id == id }) else { return nil }
            let hit = prepared.remove(at: index)
            prepared.append(hit)
            known = hit.gpu
        }
        if known.image.orientation != image.orientation { known.turn(as: image) }
        return known
    }

    /// Callbacks, pyramid, and for a neighbour its fit canvas.
    private func start(_ g: GPUImage) {
        attach(g)
        g.startPyramid(context: context)
        guard g !== gpu else { return }
        g.wantsFitCanvas = true
        renderFitCanvas(g)
    }

    /// Make the GPU image of `image` on the prepare queue (Metal objects can be made on any thread); the main thread
    /// takes it in a later turn unless it has one by then (`setImage` made it) or `trim` ran meanwhile.
    private func make(_ image: DecodedImage) {
        let id = ObjectIdentifier(image.pixels)
        guard preparing.insert(id).inserted else { return }
        let generation = prepareGeneration
        let context = self.context
        Self.prepareQueue.async { [weak self] in
            let made = GPUImage(image: image, context: context)
            DispatchQueue.main.async {
                // Not taken: cancelled like every image the renderer lets go of (see `GPUImage.retireIfLetGo`).
                guard let self else { made.cancel(); return Retire.later(made) }
                if generation == self.prepareGeneration { self.preparing.remove(id) }
                guard generation == self.prepareGeneration, self.knownGPUImage(image) == nil else {
                    made.cancel()
                    return Retire.later(made)
                }
                self.preparedStats.made += 1
                self.insert(made)
                self.start(made)
            }
        }
    }

    /// Main-thread callbacks of `g` (shown or prepared); once (an eviction or a trim clears them).
    private func attach(_ g: GPUImage) {
        guard g.onLevelReady == nil else { return }
        g.onLevelReady = { [weak self, weak g] _ in
            guard let self, let g else { return }
            if g === self.gpu, self.waitingForLevel { self.requestDisplay() }
            // An HDR screen tier is not drawn again once the full one's pyramid is there, and nothing else keeps it (#130): no
            // frame may come for a while that lets go of it.
            if g === self.gpu, g.readyLevel >= g.maxLevel, self.previousTier?.image.isHDR == true { self.previousTier = nil }
            if g.wantsFitCanvas, g.fitCanvas == nil { self.renderFitCanvas(g) }
        }
        g.onColorReady = { [weak self, weak g] in
            guard let self, let g else { return }
            // Frames drawn with the fallback transform are stale now.
            if let c = self.canvas, c.source == ObjectIdentifier(g) { self.canvas = nil }
            if g === self.gpu { self.requestDisplay() }
            if g.wantsFitCanvas { self.renderFitCanvas(g) }
        }
    }

    /// The GPU image of `image`: the shown or a prepared one, else made now (a navigation to an image not prepared).
    private func gpuImage(for image: DecodedImage, kept: Bool) -> GPUImage {
        if let known = touch(image) { return known }
        let made = GPUImage(image: image, context: context)
        preparedStats.made += 1
        if kept { insert(made) }
        return made
    }

    /// `made` becomes the most recently used entry; the least recently used beyond the limit are evicted (the shown
    /// image stays), their pyramids stopped and their memory freed off the main thread.
    private func insert(_ made: GPUImage) {
        prepared.append((ObjectIdentifier(made.image.pixels), made))
        while prepared.count > preparedLimit {
            let evicted = prepared.removeFirst().gpu
            guard evicted !== gpu else { continue }
            evicted.cancel()
            // A level or colour transform landing later must not render a fit canvas for it.
            evicted.onLevelReady = nil
            evicted.onColorReady = nil
            preparedStats.evicted += 1
            Retire.now(evicted)   // the last reference here: freed before the next image's pyramid is built
        }
    }

    /// The range the next frame is drawn in: the shown image's, but HDR as long as the HDR image an SDR one took the place of
    /// is drawn (`drawsPreviousTier`): in an SDR layer it would be cut off at white, and far too bright.
    private func updateDynamicRange() {
        let drawsHDR = previousTier?.image.isHDR == true && drawsPreviousTier(drawable: drawableSize)
        configureDynamicRange(hdr: image?.isHDR == true || drawsHDR)
    }

    /// EDR for HDR images (macOS 26 API: `preferredDynamicRange` + `contentsHeadroom` tag the drawables, so the
    /// compositor neither tone-maps them to SDR nor spends EDR power on SDR images; macOS 14–15:
    /// `wantsExtendedDynamicRangeContent`, values above 1.0 clamped to the screen's current headroom). Free when the
    /// range does not change (every SDR → SDR swap).
    private func configureDynamicRange(hdr: Bool) {
        guard hdr != hdrActive else { return }
        hdrActive = hdr
        canvas = nil
        drawableAhead.invalidate()
        if hdr {
            layer.pixelFormat = .rgba16Float
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        } else {
            layer.pixelFormat = Self.drawableFormat
            layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        }
        if #available(macOS 26, *) {
            layer.contentsHeadroom = hdr ? Self.hdrHeadroom : 0
            layer.preferredDynamicRange = hdr ? .high : .standard
        } else {
            layer.wantsExtendedDynamicRangeContent = hdr
        }
    }

    // MARK: Present mode

    /// Discrete updates (image swaps, single zoom / rotate steps, refine passes, pyramid-level arrivals) present
    /// immediately (`displaySyncEnabled = false`): on the built-in 120 Hz panel at a random present phase the median
    /// present latency measured 13.6 ms (p90 16.1) with display sync and 5.9 ms (p90 8.6) without (2 drawables with
    /// sync: 12.5 ms; `presentsWithTransaction`: 23.3 ms, never used). Gestures (between `beginInteraction()` and
    /// `endInteraction()`, which also covers the app's display-link pan and momentum) and `isAnimating` keep display
    /// sync so continuous motion never tears. `maximumDrawableCount` stays 3: 2 drawables gained only 1.1 ms with
    /// sync (12.5 ms) and risk `nextDrawable` stalls during motion.
    private func updatePresentMode() {
        let sync = interacting || isAnimating
        if layer.displaySyncEnabled != sync { layer.displaySyncEnabled = sync }
    }

    // MARK: Geometry

    /// View size in points and the backing scale factor (device pixels per point).
    public func setViewSize(_ size: CGSize, backingScale scale: CGFloat) {
        let before = drawableSize
        viewSize = CGSize(width: max(size.width, 1), height: max(size.height, 1))
        backingScale = max(scale, 1)
        layer.contentsScale = backingScale
        layer.drawableSize = CGSize(width: viewSize.width * backingScale, height: viewSize.height * backingScale)
        clampCenter()
        if drawableSize != before {
            drawableAhead.invalidate()
            invalidateFitCanvases()
        }
    }

    /// Device pixels per full-resolution image pixel right now.
    public var effectiveScale: Double { ZoomMode.scale(zoomMode, display: displaySize, drawable: drawableSize) }

    /// The `effectiveScale` `image` opens with as another file (`setImage` with a new key): `fit`, or with `keepZoom`
    /// the zoom mode on screen; no rotation. The HUD's line of a neighbour is drawn ahead with it.
    public func openingScale(of image: DecodedImage) -> Double {
        ZoomMode.scale(keepZoom ? zoomMode : fit, display: SIMD2(Double(image.fullWidth), Double(image.fullHeight)),
                       drawable: drawableSize)
    }

    /// Where `zoom.toggle` (a double click, a smart magnify) goes: from a fit to 100 %, from anything else to `fit`.
    /// When that leaves the scale as it is (a photo smaller than the window, under the shrink-only fit), to the fit
    /// that enlarges it instead, so the toggle always does something.
    public var toggledZoom: ZoomMode {
        let target: ZoomMode = zoomMode.isFit ? .scale(1) : fit
        let display = displaySize, drawable = drawableSize
        guard fit == .shrinkToFit,
              ZoomMode.scale(target, display: display, drawable: drawable) == effectiveScale else { return target }
        return .fit
    }

    /// True when the view shows more detail than the current tier holds (ask the pipeline for `.full`).
    public var wantsFullResolution: Bool {
        guard let image, image.tier != .full else { return false }
        let tierLong = Double(max(image.pixels.width, image.pixels.height))
        let fullLong = Double(max(image.fullWidth, image.fullHeight))
        return effectiveScale * fullLong / max(tierLong, 1) > 1.01
    }

    /// True when the image is larger than the view (panning is meaningful).
    public var isZoomedBeyondFit: Bool {
        let display = displaySize * effectiveScale
        return display.x > drawableSize.x + 0.5 || display.y > drawableSize.y + 0.5
    }

    public func setZoom(_ mode: ZoomMode, anchor: CGPoint? = nil) {
        let before = effectiveScale
        let anchorImage = anchor.map(imagePoint(atView:))
        zoomMode = mode
        if let anchor, let anchorImage {
            keep(anchorImage, at: anchor)
        } else if mode.isFit || mode == .fill {
            center = displaySize / 2
        }
        clampCenter()
        if effectiveScale != before { zoomDidChange() }
    }

    /// The zoom and pan on screen, to go back to with `restore(_:)` (a held `zoom.hold`, #110).
    public struct ViewState: Equatable, Sendable {
        public let zoomMode: ZoomMode
        fileprivate let center: SIMD2<Double>
    }

    public var viewState: ViewState { ViewState(zoomMode: zoomMode, center: center) }

    /// Show the image as `state` had it (of this image: a rotation since moves it into the view).
    public func restore(_ state: ViewState) {
        let before = effectiveScale
        zoomMode = state.zoomMode
        center = state.center
        clampCenter()
        if effectiveScale != before { zoomDidChange() }
    }

    /// Zoom in on `region`, in fractions of the picture as oriented (origin top left, y down; before the user's rotation
    /// and flips), at the view centre as far as the image's edges allow: at 100 %, or at the zoom that shows it twice
    /// over when it is too large for that (a face filling a close-up), never below `fit` (the shrink-only fit: 100 % for
    /// a photo smaller than the view) (#105).
    public func zoom(toRegion region: CGRect) {
        guard let image else { return }
        let before = effectiveScale
        let turn = userTurn
        let size = SIMD2(Double(image.fullWidth), Double(image.fullHeight))
        let middle = SIMD2(Double(region.midX), Double(region.midY))
        let extent = abs(turn.apply(SIMD2(Double(region.width), Double(region.height)) * size))
        let display = displaySize, drawable = drawableSize
        let fit = ZoomMode.scale(self.fit, display: display, drawable: drawable)
        let showsTwice = min(drawable.x / max(2 * extent.x, 1), drawable.y / max(2 * extent.y, 1))
        zoomMode = .scale(max(min(1, showsTwice), fit))
        center = turn.apply((middle - 0.5) * size) + display / 2
        clampCenter()
        if effectiveScale != before { zoomDidChange() }
    }

    /// The picture's point at the view centre, in fractions of the picture as oriented (`zoom(toRegion:)`'s space; tests).
    var centerInPicture: CGPoint {
        guard let image else { return CGPoint(x: 0.5, y: 0.5) }
        let turn = userTurn
        let size = SIMD2(Double(image.fullWidth), Double(image.fullHeight))
        let point = turn.transposed.apply(center - displaySize / 2) / size + 0.5
        return CGPoint(x: point.x, y: point.y)
    }

    /// The zoom, and the pan as the point of the picture at the view centre relative to its size: what the panes of
    /// compare mode share (#104, `follow`).
    public struct SharedView: Equatable, Sendable {
        public let zoomMode: ZoomMode
        /// The point at the view centre as a fraction of the image's size (after rotation).
        public let relativeCenter: SIMD2<Double>

        /// The same zoom mode and, within `tolerance`, the same relative point.
        public func matches(_ other: SharedView, tolerance: Double = 1e-9) -> Bool {
            zoomMode == other.zoomMode && abs(relativeCenter.x - other.relativeCenter.x) <= tolerance
                && abs(relativeCenter.y - other.relativeCenter.y) <= tolerance
        }
    }

    public var sharedView: SharedView {
        SharedView(zoomMode: zoomMode, relativeCenter: image == nil ? relativeCenter : center / displaySize)
    }

    /// Show the image as another pane shows its own (#104): the same zoom mode, and the same point of the picture
    /// relative to its size at the view centre (the same pixel for images of the same size), as far as this image lets
    /// it be there. Its rotation and flips stay. `interacting`: that pane's gesture is in progress, so this one draws its
    /// frames on the gesture path too and refines them when it ends. A few assignments when nothing changed.
    public func follow(_ view: SharedView, interacting: Bool) {
        let before = effectiveScale
        zoomMode = view.zoomMode
        relativeCenter = view.relativeCenter
        if image != nil { center = view.relativeCenter * displaySize }
        clampCenter()
        if interacting != self.interacting {
            if interacting { beginInteraction() } else { endInteraction() }
        } else if effectiveScale != before {
            zoomDidChange()
        }
    }

    /// Multiply the magnification, keeping the image point under `anchor` fixed.
    public func zoom(by factor: Double, anchor: CGPoint) {
        let target = min(max(effectiveScale * factor, minimumScale), 64)
        setZoom(.scale(target), anchor: anchor)
    }

    /// Move the image by `delta` view points (positive x moves the image right).
    public func pan(by delta: CGVector) {
        let s = effectiveScale
        center.x -= Double(delta.dx) * Double(backingScale) / s
        center.y -= Double(delta.dy) * Double(backingScale) / s
        clampCenter()
    }

    public func rotate(clockwise: Bool) {
        isTurnedByUser = true
        quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        center = displaySize / 2
        clampCenter()
    }

    public func flip(horizontal: Bool) {
        isTurnedByUser = true
        if horizontal { flippedHorizontally.toggle() } else { flippedVertically.toggle() }
    }

    /// The user's rotation and flips, as another renderer showing the same photo has them (compare mode's switch
    /// between the single view and a pane, #104). The view centres, as after `rotate`, but for when they are the same.
    public func setOrientation(quarterTurns: Int, flippedHorizontally: Bool, flippedVertically: Bool, byUser: Bool = true) {
        isTurnedByUser = byUser
        let turns = (quarterTurns % 4 + 4) % 4
        guard turns != self.quarterTurns || flippedHorizontally != self.flippedHorizontally
                || flippedVertically != self.flippedVertically else { return }
        self.quarterTurns = turns
        self.flippedHorizontally = flippedHorizontally
        self.flippedVertically = flippedVertically
        center = displaySize / 2
        relativeCenter = SIMD2(0.5, 0.5)
        clampCenter()
    }

    /// The file of the image shown took `turn`, which the user had turned it by (#126: a saved rotation), or gave it back: the
    /// image is turned by it from now on, and the user's rotation is what is left. No pixel on screen moves, and the canvas
    /// stays. Not so with a pair's RAW on screen, which is as it was; nor with a photo the user has not turned since it came on
    /// screen, having left it before its file was written: that one is shown as its file has it. The picture turns then, about
    /// its middle as by `rotate`, and wants a frame: true.
    @discardableResult
    public func imageTook(_ turn: CGImagePropertyOrientation) -> Bool {
        guard let image else { return false }
        let shown = image.orientation.turned(by: userOrientation)
        let left = (isTurnedByUser ? turn.inverse.turned(by: userOrientation) : .up).steps, turned = image.turned(by: turn)
        self.image = turned
        for tier in [gpu, previousTier] { if let tier { tier.turn(as: tier.image.turned(by: turn)) } }
        // Mirrored first, then turned, is turned the other way first.
        quarterTurns = left.isMirrored ? (4 - left.turns) % 4 : left.turns
        flippedHorizontally = left.isMirrored
        flippedVertically = false
        guard turned.orientation.turned(by: userOrientation) != shown else { return false }
        center = displaySize / 2
        clampCenter()
        return true
    }

    /// Gestures (pinch, scroll, drag) in progress: the renderer uses its cheap path while the zoom changes and
    /// re-rasterises at full quality `refineDelayMs` after the zoom settles or `endInteraction()`.
    public func beginInteraction() {
        interacting = true
        updatePresentMode()
    }

    /// A gesture is in progress (between `beginInteraction()` and `endInteraction()`): its events draw the frames.
    public var isInteracting: Bool { interacting }

    /// The last frame drew a lower pyramid level than its view wants: another frame follows once that level is built.
    public var isWaitingForLevel: Bool { waitingForLevel }

    public func endInteraction() {
        interacting = false
        updatePresentMode()
        if lastFrameWasCheap { scheduleRefine() } else { requestDisplay() }
    }

    private func zoomDidChange() {
        guard interacting, settings.refineDelayMs > 0 else { return }
        scheduleRefine()
    }

    private func scheduleRefine() {
        let delay = max(0, settings.refineDelayMs) / 1000
        cheapUntil = Trace.now() + UInt64(delay * 1e9)
        refineWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refineWork = nil
            self.cheapUntil = 0
            if self.lastFrameWasCheap || self.canvas == nil { self.requestDisplay() }
        }
        refineWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Drawing

    /// Encode and present a frame now.
    public func render() {
        if hdrActive, image?.isHDR != true { updateDynamicRange() }   // the SDR image's pyramid level may be there now
        let drawable: CAMetalDrawable?
        switch drawableAhead.take() {
        case .taken(let taken): drawable = taken
        case .none: drawable = layer.nextDrawable()
        case .skip: return   // asked again once a drawable comes (`DrawableAhead.onArrival`)
        }
        guard let drawable, let commands = context.queue.makeCommandBuffer() else { return }
        commands.label = "frame"
        encodeFrame(commands, target: drawable.texture)
        onPresent?(drawable)
        commands.present(drawable)
        commands.commit()
        drawableAhead.prefetch()
    }

    /// Called on the main thread with each drawable right before it is presented (the app's frame tracking).
    public var onPresent: ((CAMetalDrawable) -> Void)?

    /// The drawable of the next frame, taken off the main thread as soon as a frame is presented (#188): taken on the
    /// main thread within a refresh of the frame before (a zoom pressed as a photo lands, every frame of a pan or pinch),
    /// `nextDrawable` waited there until the compositor gave one back, 8–9 ms headless, while the one taken ahead is
    /// there by then. A frame asked for while it is still being taken waits for it (at most the rest of that take's wait,
    /// never a second one); when none came (a throttled layer: none within a second), the frame is skipped and drawn
    /// once one comes. It is held until the next frame however long that takes: one let go of after an idle 0.1 s
    /// left the step after a pause without a third drawable, and its zoom waited 9 ms again. A trim (memory pressure,
    /// the window closed) lets go of it. The first two frames of a size and format (the first frames, a live resize, a
    /// switch of dynamic range, after a trim) take theirs on the main thread as before.
    private lazy var drawableAhead: DrawableAhead = {
        let ahead = DrawableAhead(layer: layer)
        ahead.onArrival = { [weak self] in self?.requestDisplay() }
        return ahead
    }()

    /// Render the current view into a new texture (tests and `peekaboo-bench`). `rgba16Float` returns linear
    /// Display P3 without dither; `bgra8Unorm` matches the SDR drawable. Waits for the GPU.
    /// `reuseTarget` renders into the texture returned by the previous call when size and format match (bench).
    public func renderOffscreen(size: CGSize? = nil, format: MTLPixelFormat = .rgba16Float, reuseTarget: Bool = false) -> MTLTexture? {
        let px = size ?? CGSize(width: drawableSize.x, height: drawableSize.y)
        let w = max(1, Int(px.width)), h = max(1, Int(px.height))
        var target: MTLTexture? = nil
        if reuseTarget, let t = offscreenTarget, t.width == w, t.height == h, t.pixelFormat == format { target = t }
        if target == nil {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            target = context.device.makeTexture(descriptor: d)
            if reuseTarget { offscreenTarget = target }
        }
        guard let target, let commands = context.queue.makeCommandBuffer() else { return nil }
        encodeFrame(commands, target: target)
        commands.commit()
        commands.waitUntilCompleted()
        frameGPUTime.store((commands.gpuEndTime - commands.gpuStartTime) * 1000)
        return target
    }

    /// Whether the pyramid of `image` (shown or prepared) is complete — for the bench and tests.
    public func isPyramidComplete(for image: DecodedImage) -> Bool {
        guard let g = knownGPUImage(image) else { return false }
        return g.maxLevel < g.firstLevel || g.readyLevel >= g.maxLevel
    }

    /// Whether the colour transform of `image` (shown or prepared) is resolved: false while an uncommon ICC profile
    /// is still being probed off the main thread (frames use the sRGB / Display P3 fallback meanwhile).
    public func isColorReady(for image: DecodedImage) -> Bool {
        knownGPUImage(image)?.colorReady ?? false
    }

    /// Wall and GPU time of the finished pyramid build of `image` (bench).
    public func pyramidBuildTime(for image: DecodedImage) -> (wallMs: Double, gpuMs: Double)? {
        knownGPUImage(image)?.pyramidStats
    }

    /// Drop the cached high-quality canvas so the next frame re-rasterises (bench, tests).
    public func discardCanvas() {
        canvas = nil
        gpu?.fitCanvas = nil
    }

    /// The GPU image of `image` if it is shown or prepared (tests).
    func gpuImageForTests(_ image: DecodedImage) -> GPUImage? { knownGPUImage(image) }

    private func knownGPUImage(_ image: DecodedImage) -> GPUImage? {
        let id = ObjectIdentifier(image.pixels)
        if let gpu, ObjectIdentifier(gpu.image.pixels) == id { return gpu }
        return prepared.first(where: { $0.id == id })?.gpu
    }

    private enum Mode: Int32 { case background = 0, canvas = 1, exact = 2, bspline = 3, sharp = 4, trilinear = 5 }

    private func encodeFrame(_ commands: MTLCommandBuffer, target: MTLTexture) {
        let start = Trace.now()
        let isFloat = target.pixelFormat == .rgba16Float
        var q = PresentP()
        q.encode = isFloat ? 0 : 1
        q.ditherAmp = isFloat ? 0 : 1.0 / 255.0
        applyBackground(&q)
        let D = SIMD2(Double(target.width), Double(target.height))
        var canvasTex: MTLTexture?
        var levelA: MTLTexture?, levelB: MTLTexture?
        var mode = Mode.background
        var g = gpu?.isUsable == true ? gpu : nil
        lastFrameWasCheap = false
        lastFrameRasterised = false
        deferredRaster = false
        lastFrameDisplaySync = layer.displaySyncEnabled
        waitingForLevel = false
        // A new tier whose pyramid level is still building: keep drawing the previous tier of the same file
        // (same geometry) instead of an aliased frame; redraw when the level is ready.
        if let current = g {
            if current.readyLevel >= current.maxLevel { previousTier = nil }
            // Levels a critical `trim` freed, once read again.
            current.rebuildLevels(for: 1 / effectiveScaleFor(drawable: D), context: context)
            if drawsPreviousTier(drawable: D) {
                g = previousTier
                waitingForLevel = true
            } else if previousTier?.image.isHDR == true, !current.image.isHDR {
                previousTier = nil   // back in SDR: twice the memory of another tier, and not drawn again
            }
        }

        if let g {
            let image = g.image
            // Geometry: stored (pre-orientation) full-resolution pixels -> display -> drawable.
            let s = effectiveScaleFor(drawable: D)
            let f = 1 / s
            let m = orientationPerm(image)
            let minv = m.transposed
            let disp = displaySize
            let stored = SIMD2(g.storedWidth, g.storedHeight)
            let c0 = minv.apply(center - disp / 2) + stored / 2
            let ts = SIMD2(g.scaleX, g.scaleY)
            let x0 = (0 - center.x) * s + D.x / 2, y0 = (0 - center.y) * s + D.y / 2
            let x1 = (disp.x - center.x) * s + D.x / 2, y1 = (disp.y - center.y) * s + D.y / 2
            q.imageRect = SIMD4(Float(x0), Float(y0), Float(x1), Float(y1))
            // drawable pixel centre -> tier texel: pos = At·q + bt
            let r0 = minv.apply(SIMD2<Double>(1, 0)), r1 = minv.apply(SIMD2<Double>(0, 1))  // columns of minv
            let At = (SIMD2(f * ts.x * r0.x, f * ts.x * r1.x), SIMD2(f * ts.y * r0.y, f * ts.y * r1.y))
            let bt = ts * (c0 - f * minv.apply(D / 2))
            q.m0 = SIMD2(Float(At.0.x), Float(At.0.y))
            q.m1 = SIMD2(Float(At.1.x), Float(At.1.y))
            q.off = SIMD2(Float(bt.x), Float(bt.y))
            q.p0 = SIMD2(Int32(minv.a), Int32(minv.b))
            q.p1 = SIMD2(Int32(minv.c), Int32(minv.d))
            let fT = f * max(ts.x, ts.y)
            let zoomT = 1 / fT
            q.zoom = Float(zoomT)
            let vis = (max(0, Int(floor(x0))), max(0, Int(floor(y0))), min(Int(D.x), Int(ceil(x1))), min(Int(D.y), Int(ceil(y1))))
            let visible = vis.0 < vis.2 && vis.1 < vis.3
            let wanted = fT > 1 + 1e-9 ? min(Int(floor(log2(fT) + 1e-9)), g.maxLevel) : 0
            let exactScale = abs(f * ts.x - 1) < 1e-6 && abs(f * ts.y - 1) < 1e-6
            let tReal = SIMD2(At.0.x * 0.5 + At.0.y * 0.5, At.1.x * 0.5 + At.1.y * 0.5) + bt - 0.5
            let tRound = SIMD2(tReal.x.rounded(), tReal.y.rounded())
            // 100 % of the full-resolution image snaps to whole device pixels: a zoom of 100 %, and a fit at 100 % (the
            // shrink-only fit of a photo smaller than the view, #113), whose centred odd-sized image sits half a pixel off.
            let snapAllowed = g.isFullResolution && (zoomMode == .scale(1) || zoomMode.isFit)
            let integral = abs(tReal.x - tRound.x) < 0.01 && abs(tReal.y - tRound.y) < 0.01

            if !visible {
                mode = .background
            } else if exactScale && (integral || snapAllowed) {
                mode = .exact
                q.t = SIMD2(Int32(tRound.x), Int32(tRound.y))
                // The edges move with the snapped texels, so that the copy has whole pixels at its edges too, not a
                // half-covered texel outside the image at each side.
                let shift = m.apply(tReal - tRound)
                q.imageRect += SIMD4(Float(shift.x), Float(shift.y), Float(shift.x), Float(shift.y))
            } else if g.isFullResolution && s >= 4 {
                mode = .sharp
                // Only at a zoom the user set: fit and fill also enlarge a small image (an icon, a sprite) this far.
                if settings.pixelGrid, case .scale = zoomMode, s >= 8 { q.gridAlpha = 0.35 }
            } else if image.tier == .preview && fT <= 1 + 1e-9 {
                mode = .bspline
                levelA = linearPreview(g, commands)
            } else {
                let sameView: (Canvas) -> Bool = { c in c.f == f && c.minv == minv && c.drawable == D }
                let reusable: Canvas? = {
                    if let c = canvas, sameView(c) {
                        if c.source == ObjectIdentifier(g) {
                            if c.level >= g.bestLevel(atMost: wanted) { return c }
                        } else if c.key == imageKey, g.bestLevel(atMost: wanted) < wanted {
                            // Same file, previous tier: keep showing it until the new tier's level is ready.
                            return c
                        }
                    }
                    // Fit canvas pre-rendered by `prepare` (next / previous image): a present-only first frame.
                    if let c = g.fitCanvas, sameView(c), c.level >= g.bestLevel(atMost: wanted) { return c }
                    return nil
                }()
                let canvasT: (Canvas) -> (SIMD2<Int>, Bool) = { c in
                    let tr = (c0 - c.origin) / f + minv.apply(SIMD2(0.5, 0.5) - D / 2)
                    let t = SIMD2(Int(tr.x.rounded()), Int(tr.y.rounded()))
                    let corners = [SIMD2(vis.0, vis.1), SIMD2(vis.2 - 1, vis.1), SIMD2(vis.0, vis.3 - 1), SIMD2(vis.2 - 1, vis.3 - 1)]
                    let inside = corners.allSatisfy { p in
                        let u = minv.apply(p) &+ t
                        return u.x >= 0 && u.y >= 0 && u.x < c.width && u.y < c.height
                    }
                    return (t, inside)
                }
                if let c = reusable, case let (t, inside) = canvasT(c), inside {
                    mode = .canvas
                    if c.texture !== canvas?.texture {
                        var adopted = c
                        adopted.key = imageKey
                        canvas = adopted
                    }
                    canvasTex = c.texture
                    q.t = SIMD2(Int32(t.x), Int32(t.y))
                    q.canvasSize = SIMD2(Int32(c.width), Int32(c.height))
                    if c.source != ObjectIdentifier(g) || c.level < wanted { waitingForLevel = true }
                } else if case let cheap = Trace.now() < cheapUntil
                            || g.bestLevel(atMost: wanted) < wanted && image.tier != .preview && wanted > 0,
                          cheap || defersRaster {
                    // Gesture path (or the wanted level is still building, or the canvas waits for a later frame):
                    // trilinear over the pyramid.
                    mode = .trilinear
                    lastFrameWasCheap = true
                    if !cheap { deferredRaster = true }
                    let lod = max(0, log2(fT))
                    q.lod = Float(lod)
                    let la = g.bestLevel(atMost: Int(floor(lod)))
                    q.levelA = Int32(la)
                    levelA = la > 0 ? g.levels[la] : nil
                    if la == Int(floor(lod)), lod > 0, la + 1 <= g.maxLevel, let next = g.levels[la + 1], g.readyLevel >= la + 1 {
                        q.levelB = Int32(la + 1); levelB = next
                    } else {
                        q.levelB = -1
                    }
                    if la < Int(floor(lod)) { waitingForLevel = true }
                } else {
                    // HQ: pyramid level + residual Lanczos-3 into the canvas.
                    let L = g.bestLevel(atMost: wanted)
                    if L < wanted { waitingForLevel = true }
                    let zoomedIn = (x1 - x0) > D.x + 0.5 || (y1 - y0) > D.y + 0.5
                    let e = Self.canvasExtent(rect: (x0, y0, x1, y1), visible: vis, margin: zoomedIn ? Self.panMargin : 0,
                                              minv: minv, c0: c0, f: f, drawable: D)
                    if let tex = encodeHQ(commands, g, level: L, f: f, origin: e.origin, width: e.width, height: e.height, image: image) {
                        canvas = Canvas(texture: tex, width: e.width, height: e.height, key: imageKey, source: ObjectIdentifier(g),
                                        level: L, f: f, minv: minv, origin: e.origin, drawable: D)
                        mode = .canvas
                        canvasTex = tex
                        lastFrameRasterised = true
                        q.t = SIMD2(Int32(e.t.x), Int32(e.t.y))
                        q.canvasSize = SIMD2(Int32(e.width), Int32(e.height))
                    }
                }
            }
        }
        lastMode = mode
        frames &+= 1
        q.mode = mode.rawValue
        // The pyramid job hands its levels over once the one this view waits for is built.
        if waitingForLevel, let g = gpu { g.requestLevel(g.wantedLevel(f: 1 / effectiveScaleFor(drawable: D))) }

        // An inspection overlay on with an image shown (#116): the present pass draws the frame it would draw into a
        // texture of the drawable's format (SDR: its 8 bits, encoded and dithered, as on screen; float: linear), which the
        // inspection pass then draws to the drawable with the overlays. All off: the frame as before.
        let inspect = settings.inspects && mode != .background
            ? context.inspectionPipelinesIfReady(for: self) { [weak self] in self?.requestDisplay() } : nil
        let frameTexture = inspect != nil ? inspectionFrame(width: target.width, height: target.height, format: target.pixelFormat) : nil
        let presentTarget = frameTexture ?? target

        // One descriptor for every frame (the encoder copies it).
        let pass = passDescriptor
        pass.colorAttachments[0].texture = presentTarget
        defer { pass.colorAttachments[0].texture = nil }
        guard var encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let frameTexture {
            // The frame may be larger than the drawable (it only grows): draw into the drawable's rectangle of it.
            if frameTexture.width != target.width || frameTexture.height != target.height {
                encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: D.x, height: D.y, znear: 0, zfar: 1))
            }
        }
        encoder.setRenderPipelineState(context.presentPipeline(for: presentTarget.pixelFormat))
        encoder.setFragmentBytes(&q, length: MemoryLayout<PresentP>.stride, index: 0)
        var info = g?.src ?? SrcInfo()
        encoder.setFragmentBytes(&info, length: MemoryLayout<SrcInfo>.stride, index: 1)
        encoder.setFragmentBuffer(g?.lut, offset: 0, index: 2)
        encoder.setFragmentTexture(canvasTex ?? context.dummy, index: 0)
        encoder.setFragmentTexture(levelA ?? context.dummy, index: 1)
        encoder.setFragmentTexture(levelB ?? context.dummy, index: 2)
        encoder.setFragmentTextures(context.tileArray(g), range: 3..<19)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        var bins: MTLBuffer?
        if let inspect, let frameTexture {
            encoder.endEncoding()
            bins = settings.histogram
                ? countHistogram(commands, inspect, frame: frameTexture, size: (target.width, target.height), imageRect: q.imageRect)
                : nil
            pass.colorAttachments[0].texture = target
            guard let next = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
            encoder = next
            drawInspection(encoder, inspect, frame: frameTexture, target: target, imageRect: q.imageRect, bins: bins)
        }
        let overlay = self.overlay
        if !overlay.isEmpty {
            var bound: MTLRenderPipelineState?
            for box in overlay {
                let pipeline = overlayPipelines(color: box.isColor)(target.pixelFormat)
                if pipeline !== bound {
                    encoder.setRenderPipelineState(pipeline)
                    bound = pipeline
                }
                var o = OverlayP(rect: SIMD4(Float(box.rect.minX), Float(box.rect.minY), Float(box.rect.maxX), Float(box.rect.maxY)),
                                 viewport: SIMD2(Float(D.x), Float(D.y)), radius: Float(box.cornerRadius), boxAlpha: box.boxAlpha,
                                 texScale: box.textScale)
                encoder.setVertexBytes(&o, length: MemoryLayout<OverlayP>.stride, index: 0)
                encoder.setFragmentBytes(&o, length: MemoryLayout<OverlayP>.stride, index: 0)
                encoder.setFragmentTexture(box.text, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
        encoder.endEncoding()
        let retained = (g, canvasTex, levelA, levelB, overlay, frameTexture, bins)
        let gpuTime = frameGPUTime
        commands.addCompletedHandler { cb in
            _ = retained
            gpuTime.store((cb.gpuEndTime - cb.gpuStartTime) * 1000)
        }
        if Trace.enabled {
            let cpu = Trace.ms(since: start)
            Trace.log("render \(mode)\(lastFrameRasterised ? "" : " present-only") cpu=\(String(format: "%.3f", cpu)) ms "
                      + "sync=\(lastFrameDisplaySync ? "vsync" : "immediate")")
        }
    }

    // MARK: Inspection overlays (#116)

    /// The frame the present pass draws into while an overlay is on, at least the drawable's size, kept while overlays
    /// stay on. It only grows, in steps of 256 pixels, like the canvas: a live resize makes a new one only now and then
    /// as the window grows, and none as it shrinks.
    private func inspectionFrame(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        let old = inspectFrame?.pixelFormat == format ? inspectFrame : nil
        if let t = old, t.width >= width, t.height >= height { return t }
        func grown(_ n: Int, _ had: Int?) -> Int { max((n + 255) / 256 * 256, had ?? 0) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: grown(width, old?.width),
                                                         height: grown(height, old?.height), mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        inspectFrame = context.device.makeTexture(descriptor: d)
        return inspectFrame
    }

    /// The exposure boost of an 8-bit encoded value, for each of the 256 (the drawable's sRGB curve, in linear light):
    /// made when the gain changes, 512 bytes.
    private var boostTables: (gain: Float, table: [Float16])?
    private func boostTable(gain: Float) -> [Float16] {
        if let t = boostTables, t.gain == gain { return t.table }
        func dec(_ e: Float) -> Float { e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4) }
        func enc(_ l: Float) -> Float { l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055 }
        let table = (0..<256).map { Float16(enc(min(dec(Float($0) / 255) * gain, 1))) }
        boostTables = (gain, table)
        return table
    }

    /// The overlays' frame (tests).
    var inspectionFrameForTests: MTLTexture? { inspectFrame }

    /// The overlays' frame or histogram buffer is held (tests: nothing while every overlay is off).
    var holdsInspectionResources: Bool { inspectFrame != nil || histogramBins != nil }

    /// The histogram's bins, the stride of the shader's: R, G, B and luma of 256 each, then the full-height count.
    static let histogramBinCount = 4 * 256 + 1

    /// Clear the bins and count the frame's pixels inside the image (`imageRect`, drawable pixels: a pixel whose centre
    /// is inside, as the overlays have it; one of every 4 × 4), then the height they are drawn to: three GPU commands,
    /// nothing on the CPU.
    private func countHistogram(_ commands: MTLCommandBuffer, _ p: RenderContext.InspectPipelines, frame: MTLTexture,
                                size: (width: Int, height: Int), imageRect r: SIMD4<Float>) -> MTLBuffer? {
        if histogramBins == nil {
            histogramBins = context.device.makeBuffer(length: Self.histogramBinCount * 4, options: .storageModePrivate)
        }
        guard let bins = histogramBins, let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.fill(buffer: bins, range: 0..<bins.length, value: 0)
        blit.endEncoding()
        guard let compute = commands.makeComputeCommandEncoder() else { return nil }
        let x0 = max(0, Int((r.x - 0.5).rounded(.down)) + 1), y0 = max(0, Int((r.y - 0.5).rounded(.down)) + 1)
        let x1 = min(size.width, Int((r.z - 0.5).rounded(.up))), y1 = min(size.height, Int((r.w - 0.5).rounded(.up)))
        if x0 < x1 && y0 < y1 {
            var cp = HistogramCountP(rect: SIMD4(Int32(x0), Int32(y0), Int32(x1), Int32(y1)), white: inspectionWhite,
                                     encoded: frame.pixelFormat == .rgba16Float ? 0 : 1)
            compute.setComputePipelineState(p.count)
            compute.setTexture(frame, index: 0)
            compute.setBuffer(bins, offset: 0, index: 0)
            compute.setBytes(&cp, length: MemoryLayout<HistogramCountP>.stride, index: 1)
            let block = InspectShaders.histogramBlock
            compute.dispatchThreadgroups(MTLSize(width: (x1 - x0 + block - 1) / block, height: (y1 - y0 + block - 1) / block, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        compute.setComputePipelineState(p.scale)
        compute.setBuffer(bins, offset: 0, index: 0)
        compute.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        compute.endEncoding()
        return bins
    }

    /// The lightness step per pixel (a Sobel gradient / 4, of the luma of encoded values, or the square
    /// root of a linear frame's luminance) from which focus peaking
    /// paints an edge.
    static let peakThreshold: Float = 0.3

    /// The white the overlays measure against, in the frame's linear light: SDR white, or with an HDR image in EDR the
    /// headroom its drawables are tagged with (`hdrHeadroom`), so that a highlight above SDR white is neither clipped
    /// nor piled into the histogram's top bin unless it reaches the frame's top.
    private var inspectionWhite: Float { hdrActive ? Float(Self.hdrHeadroom) : 1 }

    /// The histogram's box in drawable pixels: 256 × 96 points at the top right, 12 points from the right edge and 40
    /// from the top (below the title bar, beside the toasts), narrower in a narrow view; in a view under 860 points
    /// wide, where a toast (centred, 40 points from the top) would reach it, 44 points lower. Nil when the view is too
    /// small.
    func histogramRect(drawable D: SIMD2<Double>) -> CGRect? {
        let s = Double(backingScale)
        let margin = 12 * s, top = (D.x < 860 * s ? 84 : 40) * s
        let width = min(256 * s, D.x - 2 * margin), height = min(96 * s, D.y - top - margin)
        guard width >= 64 * s, height >= 32 * s else { return nil }
        return CGRect(x: D.x - margin - width, y: top, width: width, height: height)
    }

    /// The frame to `target` with the overlays, then the histogram's box (the HUD's boxes go over both).
    private func drawInspection(_ encoder: MTLRenderCommandEncoder, _ p: RenderContext.InspectPipelines, frame: MTLTexture,
                                target: MTLTexture, imageRect: SIMD4<Float>, bins: MTLBuffer?) {
        let isFloat = target.pixelFormat == .rgba16Float
        // The centres of the image's first and last pixels on screen (a pixel whose centre is inside, as the overlays
        // have it), within the drawable.
        let r = imageRect
        let lo = SIMD2((r.x - 0.5).rounded(.down) + 1.5, (r.y - 0.5).rounded(.down) + 1.5)
        let hi = SIMD2(min((r.z - 0.5).rounded(.up), Float(target.width)) - 0.5, min((r.w - 0.5).rounded(.up), Float(target.height)) - 0.5)
        var ip = InspectP(imageRect: imageRect, peakLo: lo, peakHi: hi,
                          gain: settings.exposureBoost ? Float(pow(2, settings.exposureStops)) : 1,
                          clipping: settings.clipping ? 1 : 0, peaking: settings.focusPeaking ? 1 : 0,
                          encoded: isFloat ? 0 : 1, ditherAmp: isFloat ? 0 : 1.0 / 255.0, peakThreshold: Self.peakThreshold,
                          white: inspectionWhite)
        encoder.setRenderPipelineState(p.frame(target.pixelFormat))
        encoder.setFragmentBytes(&ip, length: MemoryLayout<InspectP>.stride, index: 0)
        if !isFloat && ip.gain != 1 {
            let table = boostTable(gain: ip.gain)
            table.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        }
        encoder.setFragmentTexture(frame, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        guard let bins, let box = histogramRect(drawable: SIMD2(Double(target.width), Double(target.height))) else { return }
        let s = Float(backingScale)
        var hp = HistogramP(rect: SIMD4(Float(box.minX), Float(box.minY), Float(box.maxX), Float(box.maxY)),
                            viewport: SIMD2(Float(target.width), Float(target.height)), radius: 6 * s, boxAlpha: 0.55,
                            inset: 6 * s, encode: isFloat ? 0 : 1)
        encoder.setRenderPipelineState(p.histogram(target.pixelFormat))
        encoder.setVertexBytes(&hp, length: MemoryLayout<HistogramP>.stride, index: 0)
        encoder.setFragmentBytes(&hp, length: MemoryLayout<HistogramP>.stride, index: 0)
        encoder.setFragmentBuffer(bins, offset: 0, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func applyBackground(_ q: inout PresentP) {
        func lin(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        switch settings.background {
        case .black: q.bg0 = SIMD4(0, 0, 0, 1)
        case .gray: q.bg0 = SIMD4(lin(0.5), lin(0.5), lin(0.5), 1)
        case .checker:
            q.bg0 = SIMD4(lin(0.55), lin(0.55), lin(0.55), 1)
            q.bg1 = SIMD4(lin(0.75), lin(0.75), lin(0.75), 1)
            q.checker = Float(8 * backingScale)
        }
        if settings.background != .checker { q.bg1 = q.bg0 }
    }

    /// Linear float copy of a preview tier (made once, in this frame's command buffer).
    private func linearPreview(_ g: GPUImage, _ commands: MTLCommandBuffer) -> MTLTexture? {
        if let t = g.linearPreview { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: g.width, height: g.height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let tex = context.device.makeTexture(descriptor: d), let e = commands.makeComputeCommandEncoder() else { return nil }
        lastFrameRasterised = true
        e.setComputePipelineState(context.convertLinear)
        context.bindTiles(e, g)
        e.setTexture(tex, index: 17)
        var info = g.src
        e.setBytes(&info, length: MemoryLayout<SrcInfo>.stride, index: 4)
        e.setBuffer(g.lut, offset: 0, index: 5)
        e.dispatchThreads(MTLSize(width: g.width, height: g.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        e.endEncoding()
        g.linearPreview = tex
        return tex
    }

    /// The PPR residual pass: level `L` of `g` resampled into a `width`×`height` canvas whose pixel (u, v) centre is
    /// at stored position `origin + f·(u, v)`.
    private func encodeHQ(_ commands: MTLCommandBuffer, _ g: GPUImage, level L: Int, f: Double, origin: SIMD2<Double>,
                          width cw: Int, height ch: Int, image: DecodedImage, into target: MTLTexture? = nil) -> MTLTexture? {
        guard cw > 0, ch > 0, cw <= GPUImage.maxTextureSide, ch <= GPUImage.maxTextureSide else { return nil }
        // Canvas texture (reused while large enough).
        if target == nil, canvasTexture == nil || canvasTexture!.width < cw || canvasTexture!.height < ch {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: max(cw, canvasTexture?.width ?? 0),
                                                             height: max(ch, canvasTexture?.height ?? 0), mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            canvasTexture = context.device.makeTexture(descriptor: d)
        }
        if tmpTexture == nil || tmpTexture!.width < cw {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: max(cw, 64),
                                                             height: Self.tmpRowsCapacity, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            tmpTexture = context.device.makeTexture(descriptor: d)
        }
        let n = max(cw, ch)
        if tables == nil || tables!.capacity < n {
            let cap = max(n, 4096)
            let dev = context.device
            guard let fx = dev.makeBuffer(length: cap * 4, options: .storageModePrivate),
                  let wx = dev.makeBuffer(length: cap * 24 * 4, options: .storageModePrivate),
                  let fy = dev.makeBuffer(length: cap * 4, options: .storageModePrivate),
                  let wy = dev.makeBuffer(length: cap * 24 * 4, options: .storageModePrivate) else { return nil }
            tables = (fx, wx, fy, wy, cap)
        }
        guard let canvasTex = target ?? canvasTexture, let tmp = tmpTexture, let tables else { return nil }

        let (lw, lh) = g.levelSize(L)
        let scale = Double(1 << L)
        let sc = SIMD2(f * g.scaleX / scale, f * g.scaleY / scale)
        let corner = origin - 0.5 * f   // stored position of canvas pixel (0,0)'s top-left corner
        let blur = 1 - 0.05 * min(max(settings.sharpness, -2), 2)
        // Enlarging only happens at level 0 (any reduction picks a level with residual r ∈ [1, 2)).
        let enlarging = L == 0 && max(sc.x, sc.y) < 1 - 1e-9
        let reducing = !enlarging
        let filter = settings.filter
        var rp = RP()
        rp.ox = Float(corner.x * g.scaleX / scale); rp.oy = Float(corner.y * g.scaleY / scale)
        rp.sx = Float(sc.x); rp.sy = Float(sc.y)
        rp.kx = Float(max(1, sc.x) * blur); rp.ky = Float(max(1, sc.y) * blur)
        rp.radius = Float(filter.radius)
        rp.B = filter.bc.0; rp.C = filter.bc.1
        rp.filter = filter.id
        rp.antiring = settings.antiRinging ? (reducing ? -0.5 : 0.6) : 0
        rp.light = (enlarging && !g.hasAlpha && !image.isHDR) ? 1 : 0
        rp.srcW = Int32(lw); rp.srcH = Int32(lh)
        rp.dstW = Int32(cw); rp.dstH = Int32(ch)
        rp.fromLevel0 = L == 0 ? 1 : 0
        let levelTex = L == 0 ? context.dummy : (g.levels[L] ?? context.dummy)
        let ntapsX = min(24, Int(ceil(2 * Double(rp.radius * rp.kx))) + 1)
        let ntapsY = min(24, Int(ceil(2 * Double(rp.radius * rp.ky))) + 1)

        let fastSource = g.src.tileCount == 1 && g.src.trc == 0 && g.src.alpha != 2
        let hPipeline: MTLComputePipelineState
        if L > 0 { hPipeline = context.resampleHLevel }
        else if fastSource { hPipeline = rp.light == 1 ? context.resampleHFastSigmoid : context.resampleHFast }
        else { hPipeline = context.resampleHGeneral }
        guard let e = commands.makeComputeCommandEncoder() else { return nil }
        e.label = "PPR residual L\(L)"
        e.setComputePipelineState(context.axisWeights)
        for axis in 0..<2 {
            var a = AW(o: axis == 0 ? rp.ox : rp.oy, s: axis == 0 ? rp.sx : rp.sy, k: axis == 0 ? rp.kx : rp.ky,
                       radius: rp.radius, B: rp.B, C: rp.C, filter: rp.filter, n: Int32(axis == 0 ? cw : ch))
            e.setBytes(&a, length: MemoryLayout<AW>.stride, index: 0)
            e.setBuffer(axis == 0 ? tables.fx : tables.fy, offset: 0, index: 1)
            e.setBuffer(axis == 0 ? tables.wx : tables.wy, offset: 0, index: 2)
            e.dispatchThreads(MTLSize(width: axis == 0 ? cw : ch, height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        e.memoryBarrier(scope: .buffers)
        // Bands of canvas rows so that the intermediate stays ≤ tmpRowsCapacity rows.
        let ry = Double(rp.radius * rp.ky)
        let rowsPerBand = max(1, min(ch, Int(Double(Self.tmpRowsCapacity - ntapsY - 4) / max(Double(rp.sy), 1e-6))))
        var b0 = 0
        var tx = Int32(ntapsX), ty = Int32(ntapsY)
        var info = g.src
        let tiles = context.tileArray(g)
        while b0 < ch {
            let b1 = min(ch, b0 + rowsPerBand)
            let py0 = Double(rp.oy) + (Double(b0) + 0.5) * Double(rp.sy) - 0.5
            let py1 = Double(rp.oy) + (Double(b1 - 1) + 0.5) * Double(rp.sy) - 0.5
            let rowStart = max(0, Int(ceil(py0 - ry)) - 1)
            let rowEnd = min(lh - 1, Int(ceil(py1 - ry)) + ntapsY)
            let tmpRows = max(1, min(Self.tmpRowsCapacity, rowEnd - rowStart + 1))
            rp.rowStart = Int32(rowStart); rp.dstRow0 = Int32(b0); rp.tmpRows = Int32(tmpRows)
            e.setComputePipelineState(hPipeline)
            e.setTextures(tiles, range: 0..<16)
            e.setTexture(levelTex, index: 16)
            e.setTexture(tmp, index: 17)
            e.setBytes(&rp, length: MemoryLayout<RP>.stride, index: 0)
            e.setBuffer(tables.fx, offset: 0, index: 1)
            e.setBuffer(tables.wx, offset: 0, index: 2)
            e.setBytes(&tx, length: 4, index: 3)
            e.setBytes(&info, length: MemoryLayout<SrcInfo>.stride, index: 4)
            e.setBuffer(g.lut, offset: 0, index: 5)
            e.dispatchThreads(MTLSize(width: cw, height: tmpRows, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            e.memoryBarrier(scope: .textures)
            e.setComputePipelineState(rp.light == 1 ? context.resampleVSigmoid : context.resampleVLinear)
            e.setTexture(tmp, index: 0)
            e.setTexture(canvasTex, index: 1)
            e.setBytes(&rp, length: MemoryLayout<RP>.stride, index: 0)
            e.setBuffer(tables.fy, offset: 0, index: 1)
            e.setBuffer(tables.wy, offset: 0, index: 2)
            e.setBytes(&ty, length: 4, index: 3)
            e.dispatchThreads(MTLSize(width: cw, height: b1 - b0, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            e.memoryBarrier(scope: .textures)
            b0 = b1
        }
        e.endEncoding()
        if Trace.enabled {
            Trace.log("HQ L\(L) canvas \(cw)x\(ch) taps \(ntapsX)x\(ntapsY) r=\(String(format: "%.3f", rp.sx)) light=\(rp.light) bands=\((ch + rowsPerBand - 1) / rowsPerBand) h=\(L > 0 ? "level" : fastSource ? "fast" : "general")")
        }
        return canvasTex
    }

    /// Canvas covering the image rectangle `rect` (drawable pixels) clipped to `visible` grown by `margin`: the
    /// drawable -> canvas offset `t`, its size, and the stored position of canvas pixel (0,0)'s centre.
    private static func canvasExtent(rect: (Double, Double, Double, Double), visible vis: (Int, Int, Int, Int), margin: Int,
                                     minv: Perm, c0: SIMD2<Double>, f: Double, drawable D: SIMD2<Double>)
        -> (t: SIMD2<Int>, width: Int, height: Int, origin: SIMD2<Double>) {
        let ex0 = max(Int(floor(rect.0)), vis.0 - margin), ey0 = max(Int(floor(rect.1)), vis.1 - margin)
        let ex1 = min(Int(ceil(rect.2)), vis.2 + margin), ey1 = min(Int(ceil(rect.3)), vis.3 + margin)
        let corners = [SIMD2(ex0, ey0), SIMD2(ex1 - 1, ey0), SIMD2(ex0, ey1 - 1), SIMD2(ex1 - 1, ey1 - 1)].map { minv.apply($0) }
        let umin = SIMD2(corners.map(\.x).min()!, corners.map(\.y).min()!)
        let umax = SIMD2(corners.map(\.x).max()!, corners.map(\.y).max()!)
        let t = SIMD2(-umin.x, -umin.y)
        let origin = c0 - f * SIMD2(Double(t.x), Double(t.y)) + f * minv.apply(SIMD2(0.5, 0.5) - D / 2)
        return (t, umax.x - umin.x + 1, umax.y - umin.y + 1, origin)
    }

    // MARK: Prepared fit canvases

    /// Render the HQ canvas of the view `g` opens with (a fit, no user rotation or flip) at the current drawable size,
    /// in its own command buffer, so that showing `g` next is a present-only frame. Waits (via `onLevelReady` /
    /// `onColorReady`) for the pyramid level and the colour transform it needs.
    private func renderFitCanvas(_ g: GPUImage) {
        let opening = keepZoom ? zoomMode : fit
        guard g.wantsFitCanvas, g.fitCanvas == nil, g !== gpu, g.isUsable, g.colorReady, opening.isFit else { return }
        let D = drawableSize
        let image = g.image
        let disp = SIMD2(Double(image.fullWidth), Double(image.fullHeight))
        guard disp.x > 0, disp.y > 0 else { return }
        let s = ZoomMode.scale(opening, display: disp, drawable: D)   // `effectiveScaleFor` at that fit, quarterTurns 0
        let f = 1 / s
        let ts = SIMD2(g.scaleX, g.scaleY)
        let fT = f * max(ts.x, ts.y)
        // Views the frame does not draw from a canvas (1:1 copy, sharp bilinear, Stage-0 B-spline).
        if abs(f * ts.x - 1) < 1e-6 && abs(f * ts.y - 1) < 1e-6 || g.isFullResolution && s >= 4
            || image.tier == .preview && fT <= 1 + 1e-9 { return }
        let wanted = fT > 1 + 1e-9 ? min(Int(floor(log2(fT) + 1e-9)), g.maxLevel) : 0
        guard g.bestLevel(atMost: wanted) >= wanted else {
            g.requestLevel(wanted)   // retried when the level lands
            return
        }
        let minv = Perm.exif(image.orientation).transposed
        let center = disp / 2
        let c0 = minv.apply(center - disp / 2) + SIMD2(g.storedWidth, g.storedHeight) / 2
        let x0 = -center.x * s + D.x / 2, y0 = -center.y * s + D.y / 2
        let x1 = (disp.x - center.x) * s + D.x / 2, y1 = (disp.y - center.y) * s + D.y / 2
        let vis = (max(0, Int(floor(x0))), max(0, Int(floor(y0))), min(Int(D.x), Int(ceil(x1))), min(Int(D.y), Int(ceil(y1))))
        guard vis.0 < vis.2, vis.1 < vis.3 else { return }
        let e = Self.canvasExtent(rect: (x0, y0, x1, y1), visible: vis, margin: 0, minv: minv, c0: c0, f: f, drawable: D)
        guard e.width <= GPUImage.maxTextureSide, e.height <= GPUImage.maxTextureSide else { return }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: e.width, height: e.height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let tex = context.device.makeTexture(descriptor: d), let commands = context.queue.makeCommandBuffer() else { return }
        commands.label = "prepared fit canvas"
        guard encodeHQ(commands, g, level: wanted, f: f, origin: e.origin, width: e.width, height: e.height,
                       image: image, into: tex) != nil else { return }
        let retained = g
        commands.addCompletedHandler { _ in _ = retained }
        commands.commit()
        g.fitCanvas = Canvas(texture: tex, width: e.width, height: e.height, key: nil, source: ObjectIdentifier(g),
                             level: wanted, f: f, minv: minv, origin: e.origin, drawable: D)
        // Keep the newest `fitCanvasLimit` (the shown image's adopted canvas is not counted).
        let holders = prepared.map(\.gpu).filter { $0 !== gpu && $0.fitCanvas != nil }
        for old in holders.dropLast(Self.fitCanvasLimit) { old.fitCanvas = nil; old.wantsFitCanvas = false }
    }

    /// Drop every pre-rendered fit canvas (the drawable size or the filter changed) and re-render them once the
    /// change settles.
    private func invalidateFitCanvases() {
        var any = false
        for entry in prepared where entry.gpu.fitCanvas != nil || entry.gpu.wantsFitCanvas {
            entry.gpu.fitCanvas = nil
            any = true
        }
        guard any else { return }
        refitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refitWork = nil
            for entry in self.prepared where entry.gpu.wantsFitCanvas { self.renderFitCanvas(entry.gpu) }
        }
        refitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // MARK: Internals

    private func requestDisplay() { onNeedsDisplay?() }

    private var drawableSize: SIMD2<Double> {
        SIMD2(Double(viewSize.width * backingScale), Double(viewSize.height * backingScale))
    }

    /// A frame of size `D` draws the previous tier of the file: the level it reads of the shown one is not built yet.
    private func drawsPreviousTier(drawable D: SIMD2<Double>) -> Bool {
        guard let prev = previousTier, prev.isUsable, let current = gpu, current.isUsable else { return false }
        let f = 1 / effectiveScaleFor(drawable: D)
        return levelMissing(current, f: f) && (!levelMissing(prev, f: f) || prev.image.tier == .preview)
    }

    /// The HQ pass of `g` at reduction `f` (full-resolution pixels per device pixel) needs a level not built yet.
    private func levelMissing(_ g: GPUImage, f: Double) -> Bool {
        let fT = f * max(g.scaleX, g.scaleY)
        guard fT > 2 - 1e-9 else { return false }
        let wanted = min(Int(floor(log2(fT) + 1e-9)), g.maxLevel)
        return wanted > 0 && g.bestLevel(atMost: wanted) < wanted
    }

    private func effectiveScaleFor(drawable: SIMD2<Double>) -> Double {
        ZoomMode.scale(zoomMode, display: displaySize, drawable: drawable)
    }

    /// Stored pixels -> display: EXIF orientation, then the user's quarter turns, then flips (in display space).
    private func orientationPerm(_ image: DecodedImage) -> Perm { userTurn * Perm.exif(image.orientation) }

    /// The user's rotation and flips: the picture as oriented -> as displayed.
    private var userTurn: Perm {
        var m = Perm.identity
        for _ in 0..<quarterTurns { m = Perm.clockwise * m }
        if flippedHorizontally { m = Perm.flipH * m }
        if flippedVertically { m = Perm.flipV * m }
        return m
    }

    /// The user's rotation and flips as an EXIF orientation: what a print of the photo on screen (#133) is turned by, and what is
    /// saved in its file (#126).
    public var userOrientation: CGImagePropertyOrientation {
        (1...8).lazy.compactMap(CGImagePropertyOrientation.init(rawValue:)).first { Perm.exif($0) == userTurn } ?? .up
    }

    /// Full-resolution image size after the user's rotation.
    private var displaySize: SIMD2<Double> {
        guard let image else { return SIMD2(1, 1) }
        let w = Double(image.fullWidth), h = Double(image.fullHeight)
        return quarterTurns % 2 == 0 ? SIMD2(w, h) : SIMD2(h, w)
    }

    private var minimumScale: Double {
        let display = displaySize, drawable = drawableSize
        return min(min(drawable.x / display.x, drawable.y / display.y), 1) / 4
    }

    private func imagePoint(atView point: CGPoint) -> SIMD2<Double> {
        let p = SIMD2(Double(point.x), Double(point.y)) * Double(backingScale)
        return (p - drawableSize / 2) / effectiveScale + center
    }

    private func keep(_ imagePoint: SIMD2<Double>, at viewPoint: CGPoint) {
        let p = SIMD2(Double(viewPoint.x), Double(viewPoint.y)) * Double(backingScale)
        center = imagePoint - (p - drawableSize / 2) / effectiveScale
    }

    private func clampCenter() {
        let s = effectiveScale, display = displaySize, drawable = drawableSize
        for axis in 0..<2 {
            let half = drawable[axis] / (2 * s)
            if display[axis] <= 2 * half {
                center[axis] = display[axis] / 2
            } else {
                center[axis] = min(max(center[axis], half), display[axis] - half)
            }
        }
    }
}

/// The drawable taken ahead for a renderer's next frame (`Renderer.drawableAhead`): taken on a queue of the renderer's
/// own (compare mode's panes never wait for each other's), handed to the main thread. Every call but the queue's is on
/// the main thread.
private final class DrawableAhead: @unchecked Sendable {
    enum Taken {
        /// The drawable taken ahead.
        case taken(CAMetalDrawable)
        /// None held or being taken for the current size and format: take one now.
        case none
        /// None came (a throttled layer): skip the frame; `onArrival` asks for it once one comes.
        case skip
    }

    /// Called on the main thread when a drawable comes for a frame that was skipped.
    var onArrival: (() -> Void)?

    private let layer: CAMetalLayer
    private let queue = DispatchQueue(label: "com.thilllon.peekaboo.drawable", qos: .userInteractive)
    private let condition = NSCondition()
    private var drawable: CAMetalDrawable?
    /// Bumped when the drawables' size or format changes or the held one is let go of: a take started before lets go
    /// of what it gets.
    private var generation = 0
    /// The generation of the take on the queue (nil: none).
    private var taking: Int?
    /// The last take of this generation got none.
    private var noneCame = false
    /// A frame was skipped: takes are retried until one comes, which asks for the frame.
    private var skipped = false
    /// Frames presented since the size or format last changed: takes ahead start from the second (a live resize, each
    /// frame of which has a new size, takes every drawable on the main thread as before, none on the queue).
    private var presented = 0

    init(layer: CAMetalLayer) { self.layer = layer }

    /// A frame was presented: takes the next drawable on the queue, unless one is held or being taken, or this was the
    /// first frame of its size and format.
    func prefetch() {
        condition.lock()
        defer { condition.unlock() }
        presented += 1
        if presented >= 2 { startTake() }
    }

    /// The drawable taken ahead, waiting for the take on its way (at most the rest of its wait); `.none` when there is
    /// none for this size and format (a take for another is not waited for), `.skip` when none came.
    func take() -> Taken {
        condition.lock()
        defer { condition.unlock() }
        if skipped { return .skip }   // still retrying: no frame waits for it
        while taking == generation { condition.wait() }
        if let taken = drawable {
            drawable = nil
            return .taken(taken)
        }
        guard noneCame else { return .none }
        skipped = true
        startTake()
        return .skip
    }

    /// Lets go of the drawable held and of the one being taken (when it comes).
    func invalidate() {
        condition.lock()
        defer { condition.unlock() }
        generation &+= 1
        drawable = nil
        noneCame = false
        skipped = false
        presented = 0
    }

    /// Under the lock.
    private func startTake() {
        guard taking != generation, drawable == nil else { return }
        let wanted = generation
        taking = wanted
        queue.async { [self] in
            let taken = layer.nextDrawable()   // nil: none came within a second
            condition.lock()
            if taking == wanted { taking = nil }
            var arrived = false
            if wanted == generation {
                if let taken {
                    drawable = taken
                    noneCame = false
                    arrived = skipped
                    skipped = false
                } else {
                    noneCame = true
                    if skipped { startTake() }
                }
            }
            condition.broadcast()
            condition.unlock()
            if arrived { DispatchQueue.main.async { [self] in onArrival?() } }
        }
    }
}

/// The GPU time of the last completed frame, written on Metal's completion thread and read on the main thread. The
/// lock is every renderer's (a static, made once) and the first value is written under it: the completion thread
/// reads nothing written without it, so the Thread Sanitizer sees the order, which a commit and its completion carry
/// through Metal unseen.
private final class GPUTime: @unchecked Sendable {
    private static let lock = NSLock()
    private var ms = 0.0

    init() { Self.lock.withLock { ms = 0 } }

    func store(_ value: Double) { Self.lock.withLock { ms = value } }
    func load() -> Double { Self.lock.withLock { ms } }
}
