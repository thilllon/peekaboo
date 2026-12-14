import CoreGraphics
import Foundation
import ImageIO
import Metal
import PeekabooCore
import PeekabooRender
import QuartzCore

/// `peekaboo-bench render [image] [--frames N] [--size WxH] [--no-ar] [--png DIR]`
///
/// GPU time per frame of the PPR renderer at fit / 0.5 / 1.0 / 2.5 / 5 / 8× (settle frame = pyramid level + residual
/// Lanczos-3 into the canvas + present; canvas reuse = present only; gesture = trilinear; 5× and 8× = sharp bilinear,
/// present only), the pixel grid at 8× off and on, the inspection overlays (#116) off, each alone and all four at fit, 1.0×
/// and 8×, compare mode's 2 and 4 panes (#104), plus the pyramid build and the
/// memory `Renderer.trim` gives back.
/// The default image is `$PEEKABOO_CORPUS/jpeg/jpeg_24mp_5947x3964.jpg`.
func runRenderBench(_ args: ArraySlice<String>) throws {
    var path: String?
    var frames = 20
    var noAR = false
    var pngDir: String?
    var rgba = false
    var size = (3456, 2234)
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--frames": frames = Int(it.next() ?? "") ?? frames
        case "--no-ar": noAR = true
        case "--png": pngDir = it.next()
        case "--rgba": rgba = true
        case "--size":
            let parts = (it.next() ?? "").split(separator: "x").compactMap { Int($0) }
            if parts.count == 2 { size = (parts[0], parts[1]) }
        default: path = a
        }
    }
    if path == nil, let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"] {
        path = corpus + "/jpeg/jpeg_24mp_5947x3964.jpg"
    }
    guard let path else {
        print("usage: peekaboo-bench render <image> [--frames N] [--size WxH]  (or set PEEKABOO_CORPUS)")
        return
    }
    let contextStart = Trace.now()
    let context = RenderContext.shared
    let contextMs = Trace.ms(since: contextStart)
    let pool = PixelBufferPool(device: context.device)
    let decodeStart = Trace.now()
    var image = try ImageIODecoder().decode(URL(fileURLWithPath: path), tier: .full, targetLongSide: 0, pool: pool)
    let decodeMs = Trace.ms(since: decodeStart)
    if rgba, image.pixels.layout == .bgra8, case .metal(let buffer) = image.pixels.storage {
        // Experiment: the same pixels as RGBA bytes.
        let px = image.pixels
        let p = px.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<px.height { for x in 0..<px.width { let o = y * px.bytesPerRow + x * 4; let b = p[o]; p[o] = p[o + 2]; p[o + 2] = b } }
        let swapped = PixelBuffer(width: px.width, height: px.height, bytesPerRow: px.bytesPerRow, layout: .rgba8, alpha: px.alpha,
                                  colorSpace: px.colorSpace, storage: .metal(buffer))
        image = DecodedImage(pixels: swapped, tier: .full, fullWidth: image.fullWidth, fullHeight: image.fullHeight,
                             orientation: image.orientation, isHDR: false, decodeNanos: 0)
    }
    print("image: \(URL(fileURLWithPath: path).lastPathComponent) \(image.pixels.width)x\(image.pixels.height) "
          + "(decode \(String(format: "%.1f", decodeMs)) ms, shader/pipeline init \(String(format: "%.1f", contextMs)) ms)")
    print("frame: \(size.0)x\(size.1) device px into bgra8Unorm, median of \(frames) frames, GPU time (gpuEnd - gpuStart)")

    // Pyramid build: best of 3 fresh builds.
    var builds: [(wallMs: Double, gpuMs: Double)] = []
    for _ in 0..<3 {
        let copy = DecodedImage(pixels: image.pixels, tier: .full, fullWidth: image.fullWidth, fullHeight: image.fullHeight,
                                orientation: image.orientation, isHDR: false, decodeNanos: 0)
        let probe = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        probe.setViewSize(CGSize(width: size.0, height: size.1), backingScale: 1)
        probe.setImage(copy, key: "rebuild")
        let until = Date().addingTimeInterval(10)
        while probe.pyramidBuildTime(for: copy) == nil && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
        if let t = probe.pyramidBuildTime(for: copy) { builds.append(t) }
    }
    if let best = builds.min(by: { $0.gpuMs < $1.gpuMs }) {
        print(String(format: "pyramid build (Lanczos-3, rgba16Float, ≤ 2 ms chunks), best of %d: GPU %.2f ms, wall %.2f ms",
                     builds.count, best.gpuMs, best.wallMs))
    }

    let renderer = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
    renderer.setViewSize(CGSize(width: size.0, height: size.1), backingScale: 1)
    renderer.settings.antiRinging = !noAR
    renderer.setImage(image, key: "bench")
    let deadline = Date().addingTimeInterval(10)
    while !renderer.isPyramidComplete(for: image) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
    }

    func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? .nan : s[s.count / 2] }
    func measure(_ body: () -> Void) -> Double {
        var times: [Double] = []
        for _ in 0..<frames {
            body()
            _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
            times.append(renderer.lastFrameGPUms)
        }
        return median(times)
    }
    // Warm up (GPU clocks ramp with load).
    for _ in 0..<30 { renderer.discardCanvas(); _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true) }
    let zooms: [(String, ZoomMode)] = [("fit", .fit), ("0.5x", .scale(0.5)), ("1.0x", .scale(1)), ("2.5x", .scale(2.5)),
                                       ("5x", .scale(5)), ("8x", .scale(8))]
    print("zoom   | settle frame ms | path       | next frame ms | path")
    for (name, mode) in zooms {
        renderer.setZoom(mode)
        let settle = measure { renderer.discardCanvas() }
        let settlePath = renderer.lastPath
        let reuse = measure {}
        let reusePath = renderer.lastPath
        if let pngDir, let frame = renderer.renderOffscreen(format: .bgra8Unorm) {
            savePNG(frame, to: "\(pngDir)/render-\(name).png")
        }
        print(name.padding(toLength: 6, withPad: " ", startingAt: 0)
              + String(format: " | %15.3f | ", settle) + settlePath.padding(toLength: 10, withPad: " ", startingAt: 0)
              + String(format: " | %13.3f | ", reuse) + reusePath)
    }
    // The pixel grid (`[view] pixel_grid`): the sharp path's present pass draws it at a zoom of 8× and beyond, never
    // below and never at fit or fill. Frames alternate off and on, so that a change of the GPU clock hits both alike.
    renderer.setZoom(.scale(8))
    let grid = renderer.settings.pixelGrid
    var gridOff: [Double] = [], gridOn: [Double] = []
    for _ in 0..<frames {
        for on in [false, true] {
            renderer.settings.pixelGrid = on
            _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
            if on { gridOn.append(renderer.lastFrameGPUms) } else { gridOff.append(renderer.lastFrameGPUms) }
        }
    }
    print(String(format: "pixel grid at 8x: off %.3f ms, on %.3f ms (%@)", median(gridOff), median(gridOn), renderer.lastPath))
    if let pngDir {
        for on in [false, true] {
            renderer.settings.pixelGrid = on
            if let frame = renderer.renderOffscreen(format: .bgra8Unorm) {
                savePNG(frame, to: "\(pngDir)/render-8x-grid-\(on ? "on" : "off").png")
            }
        }
    }
    renderer.settings.pixelGrid = grid
    // The inspection overlays (#116): GPU time of a frame with each on alone and all four, against all off (the frame as
    // without them), at fit (canvas reused: present only), 1.0x (exact copy) and 8x (sharp bilinear). The pipelines are
    // made first, as the app's first frame with an overlay waits for nothing either. Frames interleave the variants; as
    // turning every overlay off releases their frame, an unrecorded frame with them on follows each one with them off, so
    // that the recorded ones find the frame made, as they do while overlays stay on.
    RenderContext.shared.prepareInspection()
    let plain = renderer.settings
    let overlays: [(String, (inout RenderSettings) -> Void)] = [
        ("off", { _ in }), ("histogram", { $0.histogram = true }), ("clipping", { $0.clipping = true }),
        ("focus peaking", { $0.focusPeaking = true }), ("exposure boost", { $0.exposureBoost = true }),
        ("all four", { $0.histogram = true; $0.clipping = true; $0.focusPeaking = true; $0.exposureBoost = true }),
    ]
    let overlayZooms: [(String, ZoomMode)] = [("fit", .fit), ("1.0x", .scale(1)), ("8x", .scale(8))]
    var overlayTimes = [[Double]](repeating: [], count: overlays.count * overlayZooms.count)
    for (z, (_, mode)) in overlayZooms.enumerated() {
        renderer.setZoom(mode)
        _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)   // settle the canvas
        for _ in 0..<frames {
            for (v, overlay) in overlays.enumerated() {
                var s = plain
                overlay.1(&s)
                renderer.settings = s
                _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
                overlayTimes[v * overlayZooms.count + z].append(renderer.lastFrameGPUms)
                if v == 0 {
                    overlays[overlays.count - 1].1(&s)
                    renderer.settings = s
                    _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
                }
            }
        }
        if let pngDir {
            for (name, overlay) in overlays {
                var s = plain
                overlay(&s)
                renderer.settings = s
                if let frame = renderer.renderOffscreen(format: .bgra8Unorm) {
                    savePNG(frame, to: "\(pngDir)/render-\(overlayZooms[z].0)-\(name.replacingOccurrences(of: " ", with: "-")).png")
                }
            }
        }
    }
    // The settle frame at fit (the high-quality canvas rendered again) with all four on, against off.
    renderer.setZoom(.fit)
    var settleOff: [Double] = [], settleAll: [Double] = []
    for _ in 0..<frames {
        for all in [false, true] {
            var s = plain
            if all {
                overlays[overlays.count - 1].1(&s)
                renderer.settings = s
                _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
            }
            renderer.settings = s
            renderer.discardCanvas()
            _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
            if all { settleAll.append(renderer.lastFrameGPUms) } else { settleOff.append(renderer.lastFrameGPUms) }
        }
    }
    renderer.settings = plain
    print(String(format: "overlays at fit, settle frame: off %.3f ms, all four %.3f ms", median(settleOff), median(settleAll)))
    print("overlay        | " + overlayZooms.map { ($0.0 + " ms").padding(toLength: 9, withPad: " ", startingAt: 0) }
        .joined(separator: " | "))
    for (v, overlay) in overlays.enumerated() {
        print(overlay.0.padding(toLength: 14, withPad: " ", startingAt: 0) + " | "
              + overlayZooms.indices.map { String(format: "%9.3f", median(overlayTimes[v * overlayZooms.count + $0])) }
              .joined(separator: " | "))
    }
    // The high-quality pass's kernels (`[view] resample_filter`, #114): the settle frame (residual pass + present) of
    // every kernel at sharpness 0, −2 (widest: most taps) and +2, at fit, at 0.51× (residual r ≈ 1.96 at level 0: the
    // most taps per pixel) and at 2.5× (enlarging). Frames interleave the variants, so that a GPU clock change hits all
    // alike; medians.
    let base = renderer.settings
    let variants = ResampleFilter.allCases.flatMap { filter in
        [0.0, -2, 2].map { sharpness -> (String, RenderSettings) in
            var s = base
            s.filter = filter
            s.sharpness = sharpness
            return (filter.rawValue + (sharpness == 0 ? "" : String(format: " %+.0f", sharpness)), s)
        }
    }
    let kernelZooms: [(String, ZoomMode)] = [("fit", .fit), ("0.51x", .scale(0.51)), ("2.5x", .scale(2.5))]
    var kernelTimes = [[Double]](repeating: [], count: variants.count * kernelZooms.count)
    for (z, (_, mode)) in kernelZooms.enumerated() {
        renderer.setZoom(mode)
        for _ in 0..<frames {
            for (v, variant) in variants.enumerated() {
                renderer.settings = variant.1
                renderer.discardCanvas()
                _ = renderer.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
                kernelTimes[v * kernelZooms.count + z].append(renderer.lastFrameGPUms)
            }
        }
    }
    renderer.settings = base
    print("kernel (sharpness) | " + kernelZooms.map { ($0.0 + " ms").padding(toLength: 9, withPad: " ", startingAt: 0) }
        .joined(separator: " | "))
    for (v, variant) in variants.enumerated() {
        print(variant.0.padding(toLength: 18, withPad: " ", startingAt: 0) + " | "
              + kernelZooms.indices.map { String(format: "%9.3f", median(kernelTimes[v * kernelZooms.count + $0])) }
              .joined(separator: " | "))
    }
    // Gesture path: interaction in progress and the zoom just changed.
    renderer.settings.refineDelayMs = 1_000_000
    for (name, mode) in [("fit", ZoomMode.fit), ("0.5x", .scale(0.5)), ("2.5x", .scale(2.5))] {
        renderer.setZoom(mode)
        renderer.beginInteraction()
        let t = measure { renderer.zoom(by: 1.0001, anchor: CGPoint(x: size.0 / 2, y: size.1 / 2)) }
        print(String(format: "gesture %@: %.3f ms (%@)", name, t, renderer.lastPath))
        renderer.endInteraction()
    }
    // The usual fit view: the screen tier (decoded to cover the screen), treated as pyramid level k.
    let screen = try ImageIODecoder().decode(URL(fileURLWithPath: path), tier: .screen, targetLongSide: max(size.0, size.1), pool: pool)
    let tiered = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
    tiered.setViewSize(CGSize(width: size.0, height: size.1), backingScale: 1)
    tiered.setImage(screen, key: "screen")
    let until = Date().addingTimeInterval(10)
    while !tiered.isPyramidComplete(for: screen) && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
    var times: [Double] = []
    for _ in 0..<frames {
        tiered.discardCanvas()
        _ = tiered.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
        times.append(tiered.lastFrameGPUms)
    }
    print(String(format: "fit, screen tier %dx%d: settle frame %.3f ms (%@)", screen.pixels.width, screen.pixels.height,
                 median(times), tiered.lastPath))

    // Next / previous image: `prepare` pre-renders the fit canvas, so the first frame after `setImage` only presents.
    var firstFrames: [Double] = [], rasterised = 0
    for i in 0..<frames {
        let next = DecodedImage(pixels: image.pixels, tier: .full, fullWidth: image.fullWidth, fullHeight: image.fullHeight,
                                orientation: image.orientation, isHDR: false, decodeNanos: 0)
        tiered.prepare(next)
        let until = Date().addingTimeInterval(10)
        while !tiered.isPyramidComplete(for: next) && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
        tiered.setImage(next, key: "next-\(i)")
        _ = tiered.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
        firstFrames.append(tiered.lastFrameGPUms)
        if tiered.lastFrameRasterised { rasterised += 1 }
    }
    print(String(format: "next image after prepare(): first frame %.3f ms (%@, %d/%d rasterised)", median(firstFrames),
                 tiered.lastPath, rasterised, frames))

    // Compare mode (#104): 2 panes side by side and 4 in two rows, each a renderer of its own at its pane's size (the
    // frame split in halves; the app's 2-pt gaps aside), each with a GPU image of its own. GPU time of one frame of
    // every pane together, against the 3.5 ms budget: a settle (every canvas made again) as the app spreads it, at most
    // `Renderer.canvasesPerFrame` canvases a frame (the others draw the gesture path, then theirs in the next frame:
    // the larger of the two frames), the same with every canvas in one frame, and a present-only frame.
    print("compare | zoom | settle frame ms (spread) | settle frame ms (all at once) | next frame ms | path")
    for count in [2, 4] {
        let pane = CGSize(width: size.0 / 2, height: count == 2 ? size.1 : size.1 / 2)
        let panes: [Renderer] = (0..<count).map { k in
            let r = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
            r.preparedLimit = 1
            r.setViewSize(pane, backingScale: 1)
            r.settings.antiRinging = !noAR
            let copy = DecodedImage(pixels: image.pixels, tier: .full, fullWidth: image.fullWidth, fullHeight: image.fullHeight,
                                    orientation: image.orientation, isHDR: false, decodeNanos: 0)
            r.setImage(copy, key: "pane-\(k)")
            let until = Date().addingTimeInterval(10)
            while !r.isPyramidComplete(for: copy) && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
            return r
        }
        /// One frame of every pane (the app's order: what was held back first), at most `limit` canvases made in it.
        func paneFrame(limit: Int) -> Double {
            var sum = 0.0, rasterised = 0
            for r in panes.filter(\.deferredRaster) + panes.filter({ !$0.deferredRaster }) {
                r.defersRaster = rasterised >= limit
                _ = r.renderOffscreen(format: .bgra8Unorm, reuseTarget: true)
                r.defersRaster = false
                if r.lastFrameRasterised { rasterised += 1 }
                sum += r.lastFrameGPUms
            }
            return sum
        }
        /// The median over `frames` settles (or present-only frames) of the largest frame until every canvas is made.
        func frame(discard: Bool, limit: Int = .max) -> Double {
            var times: [Double] = []
            for _ in 0..<frames {
                if discard { for r in panes { r.discardCanvas() } }
                var worst = paneFrame(limit: limit)
                for _ in 0..<count where panes.contains(where: \.deferredRaster) { worst = max(worst, paneFrame(limit: limit)) }
                times.append(worst)
            }
            return median(times)
        }
        for (name, mode) in [("fit", ZoomMode.fit), ("1.0x", .scale(1)), ("2.5x", .scale(2.5))] {
            for r in panes { r.setZoom(mode) }
            let spread = frame(discard: true, limit: Renderer.canvasesPerFrame)
            let settle = frame(discard: true)
            let reuse = frame(discard: false)
            print("\(count) panes".padding(toLength: 7, withPad: " ", startingAt: 0) + " | " + name.padding(toLength: 4, withPad: " ", startingAt: 0)
                  + String(format: " | %23.3f | %29.3f | %13.3f | ", spread, settle, reuse) + panes[0].lastPath)
        }
    }

    // Memory pressure / window closed: what `trim` gives back. The shown screen tier plus 3 prepared neighbours that
    // only the renderer still references (as after the pipeline evicted them), each trim followed by the pool drain
    // the pipeline's memory-pressure handler does.
    let holder = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
    holder.setViewSize(CGSize(width: size.0, height: size.1), backingScale: 1)
    holder.setImage(screen, key: "shown")
    func settle(_ image: DecodedImage) {
        let until = Date().addingTimeInterval(10)
        while !holder.isPyramidComplete(for: image) && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
    }
    settle(screen)
    _ = holder.renderOffscreen(format: .bgra8Unorm)
    for _ in 0..<3 {
        let neighbour = try ImageIODecoder().decode(URL(fileURLWithPath: path), tier: .screen, targetLongSide: max(size.0, size.1), pool: pool)
        holder.prepare(neighbour)
        settle(neighbour)
    }
    func memory() -> (footprint: Double, metal: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))   // GPU completion handlers release their resources
        pool.drain()
        // Freed GPU memory leaves the footprint with a delay: wait (≤ 2 s) until it holds still for 0.25 s.
        var footprint = footprintMB(), still = 0, polls = 0
        while still < 5 && polls < 40 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let now = footprintMB()
            still = abs(now - footprint) < 1 ? still + 1 : 0
            footprint = now
            polls += 1
        }
        return (footprint, Double(context.device.currentAllocatedSize) / 1_048_576)
    }
    let held = memory()
    holder.trim(critical: false)
    let trimmed = memory()
    holder.setZoom(.scale(1))
    _ = holder.renderOffscreen(format: .bgra8Unorm)
    holder.trim(critical: true)
    let critical = memory()
    print(String(format: "trim, shown %dx%d + 3 prepared: footprint %.0f -> %.0f MB (trim) -> %.0f MB (critical, 1:1 view); "
                 + "Metal allocations %.0f -> %.0f -> %.0f MB", screen.pixels.width, screen.pixels.height,
                 held.footprint, trimmed.footprint, critical.footprint, held.metal, trimmed.metal, critical.metal))

    // Main-thread cost of `setImage` for an uncommon ICC profile (first sight: the probe used to run here).
    if let adobe = CGColorSpace(name: CGColorSpace.adobeRGB1998) {
        let px = image.pixels
        let pixels = PixelBuffer(width: px.width, height: px.height, bytesPerRow: px.bytesPerRow, layout: px.layout, alpha: px.alpha,
                                 colorSpace: adobe, storage: px.storage)
        let probeImage = DecodedImage(pixels: pixels, tier: .full, fullWidth: image.fullWidth, fullHeight: image.fullHeight,
                                      orientation: image.orientation, isHDR: false, decodeNanos: 0)
        let viewer = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        viewer.setViewSize(CGSize(width: size.0, height: size.1), backingScale: 1)
        let t0 = Trace.now()
        viewer.setImage(probeImage, key: "adobe")
        let setMs = Trace.ms(since: t0)
        print(String(format: "setImage, Adobe RGB (1998) first sight: main thread %.3f ms (ICC probe runs off the main thread)", setMs))
    }
}

/// Physical footprint of the process (Activity Monitor's "Memory"), MB.
private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
}

/// Write a `bgra8Unorm` frame (Display P3 encoded) as PNG, for eyeballing the renderer's output.
private func savePNG(_ texture: MTLTexture, to path: String) {
    let w = texture.width, h = texture.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: info,
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}
