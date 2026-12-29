import CoreGraphics
import ImageIO
import Metal
import QuartzCore
import XCTest
@testable import PeekabooCore
@testable import PeekabooRender

// Offscreen tests of the PPR renderer. Synthetic images only (no corpus needed).

/// When a wait of `seconds` for a condition gives up. One of a second or more is for something that must happen: it ends when
/// that has happened, and its limit only ends a test that fails, so it is half a minute at least (a thread of a busy Mac may
/// get nothing done for seconds). A shorter one says how long something must not happen, and is taken as it is.
func giveUp(after seconds: TimeInterval) -> Date { Date().addingTimeInterval(seconds < 1 ? seconds : max(seconds, 30)) }

private func srgbToLinear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
private func linearToSrgb(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }
private func linearToSRGB(_ v: Double) -> Double {
    let x = min(max(v, 0), 1)
    return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
}

/// RGBA float image (linear or encoded, as documented at each use).
private struct Img {
    var width: Int, height: Int
    var px: [SIMD4<Double>]
    subscript(x x: Int, y y: Int) -> SIMD4<Double> { px[y * width + x] }
}

final class PeekabooRenderTests: XCTestCase {
    var pool: PixelBufferPool!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        pool = PixelBufferPool(device: device)
    }

    // MARK: Helpers

    /// An sRGB 8-bit image in `layout`; `fill` returns encoded RGBA in 0...255 (straight alpha).
    private func makeImage(width: Int, height: Int, layout: PixelLayout = .bgra8, alpha: AlphaMode = .opaque,
                           space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
                           tier: Tier = .full, fullWidth: Int? = nil, fullHeight: Int? = nil,
                           orientation: CGImagePropertyOrientation = .up,
                           fill: (Int, Int) -> SIMD4<UInt8>) -> DecodedImage {
        let pixels = pool.make(width: width, height: height, layout: layout, alpha: alpha, colorSpace: space)!
        let base = pixels.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                var c = fill(x, y)
                if alpha == .premultiplied {
                    let a = Double(c.w) / 255
                    c = SIMD4(UInt8((Double(c.x) * a).rounded()), UInt8((Double(c.y) * a).rounded()), UInt8((Double(c.z) * a).rounded()), c.w)
                }
                let o = y * pixels.bytesPerRow + x * 4
                switch layout {
                case .bgra8: base[o] = c.z; base[o + 1] = c.y; base[o + 2] = c.x; base[o + 3] = c.w
                case .rgba8: base[o] = c.x; base[o + 1] = c.y; base[o + 2] = c.z; base[o + 3] = c.w
                case .argb8: base[o] = c.w; base[o + 1] = c.x; base[o + 2] = c.y; base[o + 3] = c.z
                default: XCTFail("unsupported test layout")
                }
            }
        }
        let swaps = orientation.rawValue >= 5
        return DecodedImage(pixels: pixels, tier: tier,
                            fullWidth: fullWidth ?? (swaps ? height : width), fullHeight: fullHeight ?? (swaps ? width : height),
                            orientation: orientation, isHDR: false, decodeNanos: 0)
    }

    /// Memory pressure on the test machine must not trim mid-test.
    private func makeRenderer(width: Int, height: Int) -> Renderer {
        let layer = CAMetalLayer()
        let r = Renderer(layer: layer, monitorsMemoryPressure: false)
        r.setViewSize(CGSize(width: width, height: height), backingScale: 1)
        return r
    }

    /// Spin the main run loop until the pyramid of `image` is complete (it publishes on the main queue).
    private func waitForPyramid(_ r: Renderer, _ image: DecodedImage, timeout: TimeInterval = 10) {
        let deadline = giveUp(after: timeout)
        while !r.isPyramidComplete(for: image) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertTrue(r.isPyramidComplete(for: image), "pyramid did not finish")
    }

    /// Linear float RGBA readback of an `rgba16Float` texture.
    private func read(_ texture: MTLTexture) -> Img {
        let w = texture.width, h = texture.height
        var halfs = [Float16](repeating: 0, count: w * h * 4)
        halfs.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        var px = [SIMD4<Double>](repeating: .zero, count: w * h)
        for i in 0..<(w * h) {
            px[i] = SIMD4(Double(halfs[i * 4]), Double(halfs[i * 4 + 1]), Double(halfs[i * 4 + 2]), Double(halfs[i * 4 + 3]))
        }
        return Img(width: w, height: h, px: px)
    }

    private func render(_ r: Renderer) -> Img {
        guard let tex = r.renderOffscreen(format: .rgba16Float) else { XCTFail("render failed"); return Img(width: 0, height: 0, px: []) }
        return read(tex)
    }

    /// Deterministic photo-like test pattern (encoded sRGB 0...255): smooth gradients, sinusoids, edges, noise.
    private func pattern(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
        var seed = UInt64(x &* 73856093 ^ y &* 19349663) &* 0x9E3779B97F4A7C15
        seed ^= seed >> 29
        let noise = Double(seed % 1000) / 1000 - 0.5
        let fx = Double(x), fy = Double(y)
        let r = 0.5 + 0.35 * sin(fx * 0.11) * cos(fy * 0.07) + 0.08 * noise
        let g = ((x / 23 + y / 17) % 2 == 0 ? 0.75 : 0.25) + 0.05 * noise
        let b = 0.5 + 0.4 * sin((fx + fy) * 0.045) + 0.1 * noise
        func q(_ v: Double) -> UInt8 { UInt8(min(max(v, 0), 1) * 255 + 0.5) }
        return SIMD4(q(r), q(g), q(b), 255)
    }

    // MARK: Basic

    func testSolidColourIsColourManaged() {
        let image = makeImage(width: 64, height: 48) { _, _ in SIMD4(200, 100, 50, 255) }
        let r = makeRenderer(width: 64, height: 48)
        r.setImage(image, key: "solid")
        let out = render(r)
        let lin = SIMD3(srgbToLinear(200 / 255), srgbToLinear(100 / 255), srgbToLinear(50 / 255))
        // sRGB -> Display P3 (linear)
        let p3 = SIMD3(0.8224621 * lin.x + 0.1775380 * lin.y,
                       0.0331941 * lin.x + 0.9668058 * lin.y,
                       0.0170827 * lin.x + 0.0723974 * lin.y + 0.9105199 * lin.z)
        let c = out[x: 32, y: 24]
        XCTAssertEqual(c.x, p3.x, accuracy: 2e-3)
        XCTAssertEqual(c.y, p3.y, accuracy: 2e-3)
        XCTAssertEqual(c.z, p3.z, accuracy: 2e-3)
    }

    // MARK: Exactness

    func testExactCopyAtOneToOne() {
        let w = 160, h = 120
        let image = makeImage(width: w, height: h, space: CGColorSpace(name: CGColorSpace.displayP3)!, fill: pattern)
        let r = makeRenderer(width: w, height: h)
        r.setImage(image, key: "exact")
        r.setZoom(.scale(1))
        let out = render(r)
        XCTAssertEqual(r.lastPath, "exact")
        var maxErr = 0.0
        var worst = ""
        for y in 0..<h {
            for x in 0..<w {
                let e = pattern(x, y)
                let want = SIMD3(srgbToLinear(Double(e.x) / 255), srgbToLinear(Double(e.y) / 255), srgbToLinear(Double(e.z) / 255))
                let got = out[x: x, y: y]
                for c in 0..<3 {
                    // Exactness in 8-bit levels: the copy must reproduce the source bytes.
                    let err: Double = abs(linearToSRGB(got[c]) * 255 - Double(e[c]))
                    if err > maxErr { maxErr = err; worst = "(\(x),\(y)) c\(c) enc \(e[c]) want \(want[c]) got \(got[c])" }
                }
            }
        }
        XCTAssertLessThan(maxErr, 0.5, "1:1 must reproduce the source bytes (round trip): \(worst)")
    }

    // MARK: Geometry

    /// Every EXIF orientation shows the same picture as a pre-rotated `.up` image, at 1:1 and when resampled.
    func testAllEightOrientations() {
        let ow = 48, oh = 32   // oriented size
        // Oriented (displayed) picture: asymmetric so every orientation is distinguishable.
        func oriented(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
            SIMD4(UInt8(x * 255 / (ow - 1)), UInt8(y * 255 / (oh - 1)), (x < 10 && y < 6) ? 255 : 40, 255)
        }
        let orientations: [CGImagePropertyOrientation] = [.up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left]
        let reference = makeImage(width: ow, height: oh, fill: oriented)
        for scale in [1.0, 0.7, 1.6] {
            let rr = makeRenderer(width: 80, height: 60)
            rr.setImage(reference, key: "ref")
            rr.setZoom(.scale(scale))
            let want = render(rr)
            for o in orientations {
                let swaps = o.rawValue >= 5
                let sw = swaps ? oh : ow, sh = swaps ? ow : oh
                // stored pixel (x, y) -> oriented pixel
                func toOriented(_ x: Int, _ y: Int) -> (Int, Int) {
                    switch o {
                    case .up: return (x, y)
                    case .upMirrored: return (sw - 1 - x, y)
                    case .down: return (sw - 1 - x, sh - 1 - y)
                    case .downMirrored: return (x, sh - 1 - y)
                    case .leftMirrored: return (y, x)
                    case .right: return (sh - 1 - y, x)
                    case .rightMirrored: return (sh - 1 - y, sw - 1 - x)
                    case .left: return (y, sw - 1 - x)
                    @unknown default: return (x, y)
                    }
                }
                let stored = makeImage(width: sw, height: sh, fullWidth: ow, fullHeight: oh, orientation: o) { x, y in
                    let (u, v) = toOriented(x, y)
                    return oriented(u, v)
                }
                let r = makeRenderer(width: 80, height: 60)
                r.setImage(stored, key: "o\(o.rawValue)")
                r.setZoom(.scale(scale))
                let got = render(r)
                var maxErr = 0.0
                for i in 0..<got.px.count { maxErr = max(maxErr, abs(got.px[i].x - want.px[i].x), abs(got.px[i].y - want.px[i].y), abs(got.px[i].z - want.px[i].z)) }
                XCTAssertLessThan(maxErr, 4e-3, "orientation \(o.rawValue) at scale \(scale): max error \(maxErr)")
            }
        }
    }

    /// User rotation + flips compose with EXIF orientation (rotating a `.right` image back counter-clockwise
    /// equals the stored picture).
    func testUserRotationComposesWithOrientation() {
        let sw = 40, sh = 24
        let stored = makeImage(width: sw, height: sh, orientation: .right, fill: pattern)
        let plain = makeImage(width: sw, height: sh, fill: pattern)
        let a = makeRenderer(width: 64, height: 64), b = makeRenderer(width: 64, height: 64)
        a.setImage(stored, key: "a"); a.rotate(clockwise: false); a.setZoom(.scale(1))
        b.setImage(plain, key: "b"); b.setZoom(.scale(1))
        let ga = render(a), gb = render(b)
        var maxErr = 0.0
        for i in 0..<ga.px.count { maxErr = max(maxErr, abs(ga.px[i].x - gb.px[i].x)) }
        XCTAssertLessThan(maxErr, 2e-3)
    }

    /// The user's turns and flips as an EXIF orientation (a print is turned by it, #133): a photo stored with it looks the same.
    func testUserOrientationIsWhatIsOnScreen() {
        let stored = makeImage(width: 40, height: 24, fill: pattern)
        var seen: Set<UInt32> = []
        for turns in 0..<4 {
            for flips in [false, true] {
                let a = makeRenderer(width: 64, height: 64), b = makeRenderer(width: 64, height: 64)
                a.setImage(stored, key: "a"); a.setZoom(.scale(1))
                for _ in 0..<turns { a.rotate(clockwise: true) }
                if flips { a.flip(horizontal: true) }
                let turned = makeImage(width: 40, height: 24, orientation: a.userOrientation, fill: pattern)
                b.setImage(turned, key: "b"); b.setZoom(.scale(1))
                let ga = render(a), gb = render(b)
                var maxErr = 0.0
                for i in 0..<ga.px.count { maxErr = max(maxErr, abs(ga.px[i].x - gb.px[i].x)) }
                XCTAssertLessThan(maxErr, 2e-3, "\(turns) turns, flipped \(flips)")
                seen.insert(a.userOrientation.rawValue)
            }
        }
        XCTAssertEqual(seen, Set(1...8))
    }

    // MARK: Tier swap

    /// A lower tier maps onto the same full-resolution coordinates: swapping tiers never shifts the picture,
    /// and the same key keeps zoom and pan.
    func testTierSwapDoesNotShift() {
        let fw = 400, fh = 300
        // A bright square at a known place on a dark background.
        func square(_ x: Double, _ y: Double) -> Bool { x >= 148 && x < 228 && y >= 88 && y < 168 }
        let full = makeImage(width: fw, height: fh, tier: .full) { x, y in
            square(Double(x) + 0.5, Double(y) + 0.5) ? SIMD4(255, 255, 255, 255) : SIMD4(20, 20, 20, 255)
        }
        let screen = makeImage(width: fw / 2, height: fh / 2, tier: .screen, fullWidth: fw, fullHeight: fh) { x, y in
            square(Double(x) * 2 + 1, Double(y) * 2 + 1) ? SIMD4(255, 255, 255, 255) : SIMD4(20, 20, 20, 255)
        }
        let preview = makeImage(width: fw / 4, height: fh / 4, tier: .preview, fullWidth: fw, fullHeight: fh) { x, y in
            square(Double(x) * 4 + 2, Double(y) * 4 + 2) ? SIMD4(255, 255, 255, 255) : SIMD4(20, 20, 20, 255)
        }
        let r = makeRenderer(width: 300, height: 240)
        func centroid(_ img: Img) -> SIMD2<Double> {
            var s = 0.0, cx = 0.0, cy = 0.0
            for y in 0..<img.height { for x in 0..<img.width {
                let v = max(0, img[x: x, y: y].y - 0.05)
                s += v; cx += v * (Double(x) + 0.5); cy += v * (Double(y) + 0.5)
            } }
            return SIMD2(cx / s, cy / s)
        }
        r.setImage(preview, key: "file")
        r.setZoom(.scale(1.3), anchor: CGPoint(x: 120, y: 100))
        r.pan(by: CGVector(dx: 7.25, dy: -3.5))
        let scale = r.effectiveScale
        let a = centroid(render(r))
        r.setImage(screen, key: "file")
        XCTAssertEqual(r.effectiveScale, scale, "same key keeps the zoom")
        let b = centroid(render(r))
        r.setImage(full, key: "file")
        let c = centroid(render(r))
        XCTAssertEqual(a.x, c.x, accuracy: 0.35); XCTAssertEqual(a.y, c.y, accuracy: 0.35)
        XCTAssertEqual(b.x, c.x, accuracy: 0.2); XCTAssertEqual(b.y, c.y, accuracy: 0.2)
        // A new key resets the view.
        r.setImage(full, key: "other")
        XCTAssertEqual(r.zoomMode, .fit)
    }

    /// Display P3 (no matrix), so a 1:1 copy returns the bytes: R, G = low bytes of x, y; B = their high nibbles.
    private func coordinateImage(width: Int, height: Int) -> DecodedImage {
        makeImage(width: width, height: height, space: CGColorSpace(name: CGColorSpace.displayP3)!) { x, y in
            SIMD4(UInt8(x & 255), UInt8(y & 255), UInt8((x >> 8) << 4 | (y >> 8)), 255)
        }
    }

    /// The source pixel of a `coordinateImage` drawn at view pixel (x, y).
    private func sourcePixel(_ img: Img, x: Int, y: Int) -> SIMD2<Int> {
        let c = img[x: x, y: y]
        let b = SIMD3((0..<3).map { Int((linearToSRGB(c[$0]) * 255).rounded()) })
        return SIMD2(b.x + (b.z >> 4) << 8, b.y + (b.z & 15) << 8)
    }

    /// `keepZoom` keeps the pan as well as the zoom: the next image opens with the same point of the picture (relative
    /// to its size) at the view centre, also across a file that failed to decode; off, a new file opens at fit.
    func testKeepZoomKeepsThePan() {
        let r = makeRenderer(width: 200, height: 150)
        let centre = (x: 100, y: 75)
        r.setImage(coordinateImage(width: 800, height: 600), key: "a")
        r.setZoom(.scale(1))
        r.pan(by: CGVector(dx: 1e6, dy: 1e6))       // top-left corner: image point (100, 75) at the centre
        r.pan(by: CGVector(dx: -150, dy: -100))     // then 150 px right, 100 px down
        XCTAssertEqual(sourcePixel(render(r), x: centre.x, y: centre.y), SIMD2(250, 175))
        XCTAssertEqual(r.lastPath, "exact")

        r.keepZoom = true
        r.setImage(coordinateImage(width: 800, height: 600), key: "b")       // a burst frame of the same size
        XCTAssertEqual(r.zoomMode, .scale(1))
        XCTAssertEqual(sourcePixel(render(r), x: centre.x, y: centre.y), SIMD2(250, 175), "same size: same pixel")

        r.setImage(coordinateImage(width: 1600, height: 1200), key: "c")     // twice the size: same relative point
        XCTAssertEqual(sourcePixel(render(r), x: centre.x, y: centre.y), SIMD2(500, 350))

        r.setImage(nil, key: "broken")                                        // a file that failed to decode
        _ = render(r)
        r.setImage(coordinateImage(width: 800, height: 600), key: "d")
        XCTAssertEqual(sourcePixel(render(r), x: centre.x, y: centre.y), SIMD2(250, 175), "kept across a failed file")

        r.keepZoom = false
        r.setImage(coordinateImage(width: 800, height: 600), key: "e")
        XCTAssertEqual(r.zoomMode, .fit)
    }

    // MARK: Zoom to a region

    /// `zoom(toRegion:)` (the face zoom, #105): the region, in fractions of the picture as shown, lands at the view centre
    /// at 100 %, whatever the photo's EXIF orientation and the user's turns and flips (the frame's centre pixel is the
    /// red block the region names); a region too large for 100 % is shown twice over, and the zoom is never below fit.
    func testZoomToRegionCentresItAsShown() {
        let r = makeRenderer(width: 100, height: 100)
        // 400 × 300 as shown, gray with a red block at x 40–79, y 180–209: fractions 0.1–0.2 and 0.6–0.7.
        let region = CGRect(x: 0.1, y: 0.6, width: 0.1, height: 0.1)
        func shown(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
            (40..<80).contains(x) && (180..<210).contains(y) ? SIMD4(255, 0, 0, 255) : SIMD4(128, 128, 128, 255)
        }
        // Stored upright, and stored for EXIF orientation 6 (shown turned clockwise: stored (x, y) shows at (399 - y, x)).
        let images = [makeImage(width: 400, height: 300, fill: shown),
                      makeImage(width: 300, height: 400, orientation: .right) { x, y in shown(399 - y, x) }]
        for (i, image) in images.enumerated() {
            for turns in 0..<4 {
                for (flipH, flipV) in [(false, false), (true, false), (false, true)] {
                    let label = "image \(i), \(turns) turns, flips \(flipH) \(flipV)"
                    r.setImage(image, key: label)
                    for _ in 0..<turns { r.rotate(clockwise: true) }
                    if flipH { r.flip(horizontal: true) }
                    if flipV { r.flip(horizontal: false) }
                    r.zoom(toRegion: region)
                    XCTAssertEqual(r.zoomMode, .scale(1), label)
                    XCTAssertEqual(r.centerInPicture.x, region.midX, accuracy: 1e-9, label)
                    XCTAssertEqual(r.centerInPicture.y, region.midY, accuracy: 1e-9, label)
                    let centre = render(r)[x: 50, y: 50]
                    XCTAssertTrue(centre.x > 0.5 && centre.y < 0.05 && centre.z < 0.05, "\(label): \(centre)")
                }
            }
        }
        // 160 × 180 pixels at 100 %: shown twice over in the 100 × 100 view (100 / 360), above fit (100 / 400).
        r.setImage(images[0], key: "large")
        r.zoom(toRegion: CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.6))
        XCTAssertEqual(r.effectiveScale, 100.0 / 360, accuracy: 1e-9)
        r.zoom(toRegion: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(r.effectiveScale, 0.25, accuracy: 1e-9, "below fit")
        // A picture smaller than the view stays at its fit: above 100 % under the enlarging fit, at 100 % under the
        // shrink-only fit, which is never enlarged.
        r.setImage(makeImage(width: 40, height: 30) { _, _ in SIMD4(128, 128, 128, 255) }, key: "small")
        r.zoom(toRegion: region)
        XCTAssertEqual(r.effectiveScale, 2.5, accuracy: 1e-9)
        XCTAssertFalse(r.isZoomedBeyondFit)
        r.fit = .shrinkToFit
        r.setZoom(.shrinkToFit)
        r.zoom(toRegion: region)
        XCTAssertEqual(r.effectiveScale, 1, accuracy: 1e-9, "the shrink-only fit enlarged it")
        XCTAssertFalse(r.isZoomedBeyondFit)
        // A large one is still shown at 100 % on the region under that fit.
        r.setImage(images[0], key: "large, shrink")
        r.zoom(toRegion: region)
        XCTAssertEqual(r.zoomMode, .scale(1))
        XCTAssertTrue(r.isZoomedBeyondFit)
    }

    /// Compare mode's panes (#104): a renderer that follows another's `sharedView` shows its image at the same zoom mode
    /// with the same point of the picture, relative to its size, at the centre (the same pixel for an image of the same
    /// size), keeps its own rotation, and takes the other's gesture (its present mode, then the refine).
    func testFollowShowsTheSamePointAtTheSameZoom() {
        let a = makeRenderer(width: 200, height: 150), b = makeRenderer(width: 200, height: 150)
        let centre = (x: 100, y: 75)
        a.setImage(coordinateImage(width: 800, height: 600), key: "a")
        b.setImage(coordinateImage(width: 800, height: 600), key: "b")
        a.setZoom(.scale(1))
        a.pan(by: CGVector(dx: 1e6, dy: 1e6))
        a.pan(by: CGVector(dx: -150, dy: -100))
        b.follow(a.sharedView, interacting: false)
        XCTAssertEqual(b.zoomMode, .scale(1))
        XCTAssertTrue(b.sharedView.matches(a.sharedView))
        XCTAssertEqual(sourcePixel(render(b), x: centre.x, y: centre.y), SIMD2(250, 175), "same size: same pixel")
        let big = makeRenderer(width: 200, height: 150)
        big.setImage(coordinateImage(width: 1600, height: 1200), key: "c")
        big.follow(a.sharedView, interacting: false)
        XCTAssertEqual(sourcePixel(render(big), x: centre.x, y: centre.y), SIMD2(500, 350), "twice the size: same relative point")
        // Its own rotation stays; following a fit fits its own image.
        b.rotate(clockwise: true)
        a.setZoom(.fit)
        b.follow(a.sharedView, interacting: false)
        XCTAssertEqual(b.quarterTurns, 1)
        XCTAssertEqual(b.zoomMode, .fit)
        // A gesture of the other: this one presents vsync-aligned too, and discretely again when it ends.
        a.beginInteraction()
        b.follow(a.sharedView, interacting: a.isInteracting)
        XCTAssertTrue(b.isInteracting)
        XCTAssertTrue(b.layer.displaySyncEnabled)
        a.endInteraction()
        b.follow(a.sharedView, interacting: a.isInteracting)
        XCTAssertFalse(b.isInteracting)
        XCTAssertFalse(b.layer.displaySyncEnabled)
    }

    /// A pane whose photo has no pixels yet follows the shared view meanwhile; when its first pixels land under the
    /// same key, it shows them at that view (#104), not at the top-left corner a view without an image clamps to.
    func testFirstPixelsOfAFileKeepTheViewFollowedMeanwhile() {
        let a = makeRenderer(width: 200, height: 150), b = makeRenderer(width: 200, height: 150)
        a.setImage(coordinateImage(width: 800, height: 600), key: "a")
        a.setZoom(.scale(1))
        a.pan(by: CGVector(dx: -50, dy: 0))
        let view = a.sharedView
        XCTAssertNotEqual(view.relativeCenter.x, 0.5, accuracy: 0.01)
        b.setImage(nil, key: "b")
        b.follow(view, interacting: false)
        b.setImage(coordinateImage(width: 800, height: 600), key: "b")
        XCTAssertTrue(b.sharedView.matches(view, tolerance: 1e-9), "\(b.sharedView) after \(view)")
        // Without keepZoom, an image-less new file then its pixels: the picture at fit, centred.
        let c = makeRenderer(width: 200, height: 150)
        c.setImage(coordinateImage(width: 800, height: 600), key: "a")
        c.setZoom(.scale(1))
        c.pan(by: CGVector(dx: 1e6, dy: 1e6))
        c.setImage(nil, key: "b")
        c.setImage(coordinateImage(width: 800, height: 600), key: "b")
        XCTAssertEqual(c.zoomMode, .fit)
        XCTAssertEqual(c.sharedView.relativeCenter, SIMD2(0.5, 0.5))
    }

    /// `setOrientation` takes another renderer's rotation and flips, centring the view as a turn does.
    func testSetOrientationTakesTheTurnsAndFlips() {
        let r = makeRenderer(width: 200, height: 150)
        r.setImage(coordinateImage(width: 800, height: 600), key: "a")
        r.setOrientation(quarterTurns: 5, flippedHorizontally: true, flippedVertically: false)
        XCTAssertEqual(r.quarterTurns, 1)
        XCTAssertTrue(r.flippedHorizontally)
        XCTAssertFalse(r.flippedVertically)
        XCTAssertEqual(r.sharedView.relativeCenter, SIMD2(0.5, 0.5))
        r.setOrientation(quarterTurns: -1, flippedHorizontally: false, flippedVertically: true)
        XCTAssertEqual(r.quarterTurns, 3)
        XCTAssertTrue(r.flippedVertically && !r.flippedHorizontally)
    }

    /// A renderer with `preparedLimit` 1 keeps only the image it shows: the one before is let go of
    /// when another is shown.
    func testAPreparedLimitOfOneKeepsTheShownImageOnly() {
        let r = makeRenderer(width: 64, height: 48)
        r.preparedLimit = 1
        let first = makeImage(width: 64, height: 48, fill: pattern), second = makeImage(width: 64, height: 48, fill: pattern)
        r.setImage(first, key: "1")
        r.setImage(second, key: "2")
        XCTAssertTrue(r.isPrepared(second))
        XCTAssertFalse(r.isPrepared(first))
        r.preparedLimit = 4
        r.setImage(first, key: "1")
        XCTAssertTrue(r.isPrepared(first) && r.isPrepared(second), "the default keeps neighbours")
    }

    // MARK: Pixel grid

    /// The pixel grid (`settings.pixelGrid`, the app's `[view] pixel_grid`, #112) is drawn by the sharp path's present
    /// pass from a zoom of 800 % of the full-resolution image only: below it (400 % to 799 %) the frame is the same
    /// with it on and off, and so is a lower tier blown up as far (its texels are not the image's pixels). From 800 %
    /// the device pixels within one pixel of a texel edge are mixed 35 % towards mid-gray, and every other pixel is as
    /// without it. Fit and fill never draw it (`testThePixelGridIsNotDrawnAtFitOrFill`).
    func testThePixelGridDrawsFrom800PercentOnly() {
        let r = makeRenderer(width: 320, height: 240)
        let light: (Int, Int) -> SIMD4<UInt8> = { _, _ in SIMD4(230, 230, 230, 255) }
        r.setImage(makeImage(width: 40, height: 30, fill: light), key: "full")
        func frames(_ scale: Double) -> (off: Img, on: Img) {
            r.setZoom(.scale(scale))
            r.settings.pixelGrid = false
            let off = render(r)
            r.settings.pixelGrid = true
            return (off, render(r))
        }
        func differing(_ a: Img, _ b: Img) -> Int { zip(a.px, b.px).filter { $0 != $1 }.count }
        for scale in [4.0, 6.0, 7.99] {
            let (off, on) = frames(scale)
            XCTAssertEqual(r.lastPath, "sharp", "\(scale)")
            XCTAssertEqual(differing(on, off), 0, "a grid at \(scale * 100) %")
        }
        for scale in [8.0, 16.0] {
            let (off, on) = frames(scale)
            XCTAssertEqual(r.lastPath, "sharp", "\(scale)")
            // The image is centred: its top-left corner in device pixels, and the grid's weight at a pixel from its
            // distance to the nearest texel edge, as the shader has it.
            let corner = (x: 160 - 20 * scale, y: 120 - 15 * scale)
            func weight(_ p: Int, _ origin: Double) -> Double {
                let g = ((Double(p) + 0.5 - origin) / scale).truncatingRemainder(dividingBy: 1)
                return 1 - min(max(min(g, 1 - g) * scale - 0.5, 0), 1)
            }
            var lines = 0, wrong: [String] = []
            for y in 0..<240 {
                for x in 0..<320 {
                    let line = max(weight(x, corner.x), weight(y, corner.y))
                    let a = off[x: x, y: y], b = on[x: x, y: y]
                    if line > 0 { lines += 1 }
                    let expected = (0..<3).map { a[$0] + (0.5 - a[$0]) * 0.35 * line }
                    if (0..<3).contains(where: { abs(b[$0] - expected[$0]) > 2e-3 }) || b.w != a.w {
                        wrong.append("(\(x), \(y)) line \(line): \(a) -> \(b)")
                    }
                }
            }
            XCTAssertGreaterThan(lines, 320 * 240 / 5, "\(scale)")
            XCTAssertLessThan(lines, 320 * 240 / 2, "\(scale)")
            XCTAssertEqual(wrong.count, 0, "\(scale): \(wrong.prefix(5))")
        }
        let screen = makeImage(width: 20, height: 15, tier: .screen, fullWidth: 40, fullHeight: 30, fill: light)
        r.setImage(screen, key: "screen")
        let (off, on) = frames(8)
        XCTAssertNotEqual(r.lastPath, "sharp")
        XCTAssertEqual(differing(on, off), 0, "a grid on the screen tier")
    }

    /// Fit and fill enlarge a small image (an icon, an emoji, a sprite) to 800 % and beyond without being asked: there
    /// the sharp path draws the same frame with the grid on and off, while the same scale set as a zoom has the grid.
    func testThePixelGridIsNotDrawnAtFitOrFill() {
        let r = makeRenderer(width: 320, height: 240)
        let light: (Int, Int) -> SIMD4<UInt8> = { _, _ in SIMD4(230, 230, 230, 255) }
        r.setImage(makeImage(width: 30, height: 20, fill: light), key: "icon")
        func differing(_ mode: ZoomMode) -> Int {
            r.setZoom(mode)
            r.settings.pixelGrid = false
            let off = render(r)
            r.settings.pixelGrid = true
            let on = render(r)
            XCTAssertEqual(r.lastPath, "sharp", "\(mode)")
            return zip(on.px, off.px).filter { $0 != $1 }.count
        }
        let fit = 320.0 / 30, fill = 240.0 / 20   // 1067 % and 1200 %
        XCTAssertEqual(differing(.fit), 0, "a grid at fit")
        XCTAssertEqual(r.effectiveScale, fit, accuracy: 1e-9)
        XCTAssertEqual(differing(.fill), 0, "a grid at fill")
        XCTAssertEqual(r.effectiveScale, fill, accuracy: 1e-9)
        XCTAssertGreaterThan(differing(.scale(fit)), 320 * 240 / 5, "no grid at the fit scale set as a zoom")
        XCTAssertGreaterThan(differing(.scale(fill)), 320 * 240 / 5, "no grid at the fill scale set as a zoom")
        XCTAssertEqual(differing(.fit), 0, "a grid at fit after a zoom")
    }

    /// The shrink-only fit (`view.fit = "shrink"`, #113): a photo larger than the view fits it, a smaller one opens at
    /// 100 % (a 1:1 copy, centred) where `.fit` enlarges it; `zoom.toggle` from there goes to the enlarging fit, and the
    /// opening scale of a neighbour (its HUD line) is the one it opens at.
    func testShrinkToFitNeverEnlarges() {
        let r = makeRenderer(width: 200, height: 150)
        let small = coordinateImage(width: 40, height: 30), large = coordinateImage(width: 800, height: 600)
        r.setImage(small, key: "small")
        XCTAssertEqual(r.effectiveScale, 5, "the default fit enlarges")
        XCTAssertEqual(r.toggledZoom, .scale(1))

        r.fit = .shrinkToFit
        XCTAssertEqual(r.openingScale(of: small), 1)
        XCTAssertEqual(r.openingScale(of: large), 0.25)
        r.setImage(coordinateImage(width: 40, height: 30), key: "small 2")
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        XCTAssertEqual(r.effectiveScale, 1)
        XCTAssertFalse(r.isZoomedBeyondFit)
        let out = render(r)
        XCTAssertEqual(r.lastPath, "exact")
        XCTAssertEqual(sourcePixel(out, x: 80, y: 60), SIMD2(0, 0), "centred at 100 %")
        XCTAssertEqual(sourcePixel(out, x: 119, y: 89), SIMD2(39, 29))
        XCTAssertEqual(r.toggledZoom, .fit, "100 % again would change nothing: the toggle enlarges")
        r.setZoom(.fit)
        XCTAssertEqual(r.effectiveScale, 5)
        XCTAssertEqual(r.toggledZoom, .scale(1))
        r.setZoom(.scale(1))
        XCTAssertEqual(r.toggledZoom, .fit)

        r.setImage(large, key: "large")
        XCTAssertEqual(r.zoomMode, .shrinkToFit)
        XCTAssertEqual(r.effectiveScale, 0.25, "a larger photo still fits")
        XCTAssertEqual(r.toggledZoom, .scale(1))
        r.setZoom(.scale(1))
        XCTAssertEqual(r.toggledZoom, .shrinkToFit)

        // Odd and even sizes in each axis: centred, an image whose size differs in parity from the view's sits half a
        // pixel off; it is still the exact 1:1 copy, snapped to whole pixels with its edges, the same frame as a zoom of
        // 100 %, and needs no canvas.
        for (w, h) in [(41, 31), (41, 30), (40, 31)] {
            r.setImage(coordinateImage(width: w, height: h), key: "\(w)x\(h)")
            XCTAssertEqual(r.zoomMode, .shrinkToFit)
            let shrunk = render(r)
            XCTAssertEqual(r.lastPath, "exact", "\(w)×\(h)")
            let corner = SIMD2(Int((100 - Double(w) / 2).rounded()), Int((75 - Double(h) / 2).rounded()))
            XCTAssertEqual(sourcePixel(shrunk, x: corner.x, y: corner.y), SIMD2(0, 0), "\(w)×\(h)")
            XCTAssertEqual(sourcePixel(shrunk, x: corner.x + w - 1, y: corner.y + h - 1), SIMD2(w - 1, h - 1), "\(w)×\(h)")
            // Whole pixels at the edges: the background right outside, no half-covered texel.
            let background = shrunk[x: 0, y: 0]
            for (x, y) in [(corner.x - 1, corner.y + 5), (corner.x + w, corner.y + 5), (corner.x + 5, corner.y - 1),
                           (corner.x + 5, corner.y + h)] {
                XCTAssertEqual(shrunk[x: x, y: y], background, "\(w)×\(h) at (\(x), \(y))")
            }
            r.setZoom(.scale(1))
            let actual = render(r)
            XCTAssertEqual(r.lastPath, "exact")
            XCTAssertEqual(shrunk.px, actual.px, "\(w)×\(h): the frame of 100 %")
        }
    }

    // MARK: Alpha

    func testAlphaCompositingOverBackground() {
        for alpha in [AlphaMode.premultiplied, .straight] {
            for layout in [PixelLayout.bgra8, .rgba8, .argb8] {
                let image = makeImage(width: 32, height: 32, layout: layout, alpha: alpha) { _, _ in SIMD4(255, 0, 0, 128) }
                let r = makeRenderer(width: 32, height: 32)
                r.settings.background = .gray
                r.setImage(image, key: "a")
                let c = render(r)[x: 16, y: 16]
                let a = 128.0 / 255
                let bg = srgbToLinear(0.5)
                // straight red in sRGB -> linear P3 red channel 0.8224621, green 0.0331941, blue 0.0170827
                XCTAssertEqual(c.x, 0.8224621 * a + bg * (1 - a), accuracy: 6e-3, "\(alpha) \(layout)")
                XCTAssertEqual(c.y, 0.0331941 * a + bg * (1 - a), accuracy: 6e-3, "\(alpha) \(layout)")
                XCTAssertEqual(c.z, 0.0170827 * a + bg * (1 - a), accuracy: 6e-3, "\(alpha) \(layout)")
            }
        }
    }

    func testOpaqueIgnoresGarbageAlpha() {
        let image = makeImage(width: 16, height: 16, alpha: .opaque) { _, _ in SIMD4(0, 255, 0, 0) }
        let r = makeRenderer(width: 16, height: 16)
        r.settings.background = .gray
        r.setImage(image, key: "g")
        let c = render(r)[x: 8, y: 8]
        XCTAssertEqual(c.y, 0.9668058, accuracy: 3e-3)
    }

    // MARK: Quality

    /// A kernel of the high-quality pass in float64 (the shader's `kern`).
    private func kernel(_ filter: ResampleFilter, _ x: Double) -> Double {
        let x = abs(x)
        switch filter {
        case .lanczos3: return lanczos3(x)
        case .crisp:   // Magic Kernel Sharp 2013
            if x <= 0.5 { return 17.0 / 16 - 1.75 * x * x }
            if x <= 1.5 { return (1 - x) * (1.75 - x) }
            if x <= 2.5 { return -0.125 * (2.5 - x) * (2.5 - x) }
            return 0
        case .soft:    // Mitchell–Netravali, B = C = 1/3
            let b = 1.0 / 3, c = 1.0 / 3
            if x < 1 { return ((12 - 9 * b - 6 * c) * x * x * x + (-18 + 12 * b + 6 * c) * x * x + (6 - 2 * b)) / 6 }
            if x < 2 { return ((-b - 6 * c) * x * x * x + (6 * b + 30 * c) * x * x + (-12 * b - 48 * c) * x + (8 * b + 24 * c)) / 6 }
            return 0
        }
    }

    /// CPU float64 direct resample with `filter` (default Lanczos-3; kernel stretched by 1/s when reducing and by the
    /// sharpness's blur `1 − 0.05·sharpness`; sigmoidal light when enlarging).
    private func reference(_ src: Img, scale s: Double, drawable: (Int, Int), crop: (Int, Int, Int, Int),
                           filter: ResampleFilter = .lanczos3, sharpness: Double = 0) -> Img {
        let f = 1 / s, k = max(1, f) * (1 - 0.05 * sharpness), R = filter.radius * k
        let cx = Double(src.width) / 2, cy = Double(src.height) / 2
        let sigmoid = s > 1
        func sigFwd(_ x: Double) -> Double {
            let c = 0.75, sl = 6.5
            let s0 = 1 / (1 + exp(sl * c)), s1 = 1 / (1 + exp(sl * (c - 1)))
            return c - log(1 / (min(max(x, 0), 1) * (s1 - s0) + s0) - 1) / sl
        }
        func sigInv(_ y: Double) -> Double {
            let c = 0.75, sl = 6.5
            let s0 = 1 / (1 + exp(sl * c)), s1 = 1 / (1 + exp(sl * (c - 1)))
            return (1 / (1 + exp(sl * (c - y))) - s0) / (s1 - s0)
        }
        func taps(_ out: Int, _ centre: Double, _ d: Int, _ n: Int) -> (Int, [Double]) {
            let p = centre + (Double(out) + 0.5 - Double(d) / 2) * f - 0.5
            let i0 = Int(ceil(p - R)), i1 = Int(floor(p + R))
            var w = (i0...i1).map { kernel(filter, (Double($0) - p) / k) }
            let sum = w.reduce(0, +); w = w.map { $0 / sum }
            return (i0, w)
        }
        let (x0, y0, cw, ch) = crop
        var out = Img(width: cw, height: ch, px: Array(repeating: .zero, count: cw * ch))
        let tx = (0..<cw).map { taps(x0 + $0, cx, drawable.0, src.width) }
        let ty = (0..<ch).map { taps(y0 + $0, cy, drawable.1, src.height) }
        func light(_ v: SIMD4<Double>) -> SIMD4<Double> { sigmoid ? SIMD4(sigFwd(v.x), sigFwd(v.y), sigFwd(v.z), v.w) : v }
        for j in 0..<ch {
            let (r0, wy) = ty[j]
            for i in 0..<cw {
                let (c0, wx) = tx[i]
                var a = SIMD4<Double>.zero
                for (dy, wv) in wy.enumerated() {
                    let yy = min(max(r0 + dy, 0), src.height - 1)
                    var row = SIMD4<Double>.zero
                    for (dx, wh) in wx.enumerated() {
                        let xx = min(max(c0 + dx, 0), src.width - 1)
                        row += wh * light(src[x: xx, y: yy])
                    }
                    a += wv * row
                }
                if sigmoid { a = SIMD4(sigInv(a.x), sigInv(a.y), sigInv(a.z), a.w) }
                out.px[j * cw + i] = a
            }
        }
        return out
    }

    private func psnr(_ a: Img, _ b: Img) -> Double {
        var mse = 0.0
        for i in 0..<a.px.count {
            for c in 0..<3 {
                let d = linearToSRGB(a.px[i][c]) - linearToSRGB(b.px[i][c])
                mse += d * d
            }
        }
        mse /= Double(a.px.count * 3)
        return 10 * log10(1 / max(mse, 1e-12))
    }

    /// The test pattern in Display P3 (the working space, so no matrix), and as linear light for the CPU references.
    private func patternImage(width w: Int, height h: Int) -> (DecodedImage, Img) {
        let image = makeImage(width: w, height: h, space: CGColorSpace(name: CGColorSpace.displayP3)!, fill: pattern)
        var src = Img(width: w, height: h, px: Array(repeating: .zero, count: w * h))
        for y in 0..<h { for x in 0..<w {
            let e = pattern(x, y)
            src.px[y * w + x] = SIMD4(srgbToLinear(Double(e.x) / 255), srgbToLinear(Double(e.y) / 255), srgbToLinear(Double(e.z) / 255), 1)
        } }
        return (image, src)
    }

    func testPSNRAgainstCPULanczos3() {
        let w = 640, h = 480
        let (image, src) = patternImage(width: w, height: h)
        let dw = 256, dh = 200
        for scale in [0.3, 0.5, 0.73, 2.5] {
            let r = makeRenderer(width: dw, height: dh)
            r.settings.antiRinging = false
            r.setImage(image, key: "q")
            waitForPyramid(r, image)
            r.setZoom(.scale(scale))
            let out = render(r)
            XCTAssertEqual(r.lastPath, "canvas", "scale \(scale) must use the HQ path")
            let crop = (dw / 2 - 24, dh / 2 - 24, 48, 48)
            let ref = reference(src, scale: scale, drawable: (dw, dh), crop: crop)
            var got = Img(width: crop.2, height: crop.3, px: [])
            for y in 0..<crop.3 { for x in 0..<crop.2 { got.px.append(out[x: crop.0 + x, y: crop.1 + y]) } }
            let p = psnr(got, ref)
            print("PPR vs CPU Lanczos-3 at \(scale): \(String(format: "%.2f", p)) dB")
            XCTAssertGreaterThan(p, 40, "scale \(scale)")
        }
    }

    /// Every kernel `[view] resample_filter` offers (#114), at sharpness 0, −2 and +2, matches a direct float64 resample
    /// with that kernel when shrinking at level 0 (r = 1.37 and 1.82), from level 1 (0.3×: the Lanczos-3 half-size level,
    /// then the kernel at r = 1.67) and when enlarging (2.5×), and is told apart from the others: a change of kernel or
    /// sharpness re-renders the canvas of the same renderer.
    func testEveryKernelMatchesItsCPUResample() {
        let w = 640, h = 480
        let (image, src) = patternImage(width: w, height: h)
        let dw = 256, dh = 200
        let r = makeRenderer(width: dw, height: dh)
        r.settings.antiRinging = false
        r.setImage(image, key: "k")
        waitForPyramid(r, image)
        let crop = (dw / 2 - 24, dh / 2 - 24, 48, 48)
        for scale in [0.73, 0.55, 0.3, 2.5] {
            r.setZoom(.scale(scale))
            for sharpness in [0.0, -2, 2] {
                let refs = ResampleFilter.allCases.map {
                    reference(src, scale: scale, drawable: (dw, dh), crop: crop, filter: $0, sharpness: sharpness)
                }
                for (i, filter) in ResampleFilter.allCases.enumerated() {
                    r.settings.filter = filter
                    r.settings.sharpness = sharpness
                    let out = render(r)
                    let label = "\(filter) at \(scale), sharpness \(sharpness)"
                    XCTAssertEqual(r.lastPath, "canvas", label)
                    var got = Img(width: crop.2, height: crop.3, px: [])
                    for y in 0..<crop.3 { for x in 0..<crop.2 { got.px.append(out[x: crop.0 + x, y: crop.1 + y]) } }
                    let own = psnr(got, refs[i])
                    print("PPR \(label) vs its CPU resample: \(String(format: "%.2f", own)) dB")
                    XCTAssertGreaterThan(own, 40, label)
                    for (j, other) in ResampleFilter.allCases.enumerated() where j != i {
                        XCTAssertGreaterThan(own, psnr(got, refs[j]) + 3, "\(label) looks like \(other)")
                    }
                    if sharpness != 0 {
                        let plain = reference(src, scale: scale, drawable: (dw, dh), crop: crop, filter: filter)
                        XCTAssertGreaterThan(own, psnr(got, plain) + 1, "\(label) looks like sharpness 0")
                    }
                }
            }
        }
    }

    /// Anti-ringing (`[view] anti_ringing`, #114) keeps every kernel's halos at a hard edge within the neighbouring
    /// pixels, shrinking and enlarging: on, the overshoot beyond the two levels of a 0.2 / 0.8 step is a fraction of what
    /// it is off.
    func testAntiRingingTamesEveryKernelsHalos() {
        let w = 400, h = 64
        let image = makeImage(width: w, height: h) { x, _ in x < w / 2 + 3 ? SIMD4(51, 51, 51, 255) : SIMD4(204, 204, 204, 255) }
        let lo = srgbToLinear(0.2), hi = srgbToLinear(0.8)
        let r = makeRenderer(width: 200, height: 40)
        r.setImage(image, key: "edge")
        waitForPyramid(r, image)
        func overshoot() -> Double {
            let out = render(r)
            var worst = 0.0
            for x in 0..<out.width {
                let v = out[x: x, y: out.height / 2].y
                worst = max(worst, lo - v, v - hi)
            }
            return worst
        }
        for scale in [0.73, 2.5] {
            r.setZoom(.scale(scale))
            for filter in ResampleFilter.allCases {
                r.settings.filter = filter
                r.settings.antiRinging = false
                let off = overshoot()
                r.settings.antiRinging = true
                let on = overshoot()
                let label = "\(filter) at \(scale): overshoot \(off) off, \(on) on"
                print(label)
                XCTAssertEqual(r.lastPath, "canvas", label)
                XCTAssertGreaterThan(off, 0.002, label)
                XCTAssertLessThan(on, off * 0.6, label)
            }
        }
    }

    // MARK: HDR

    /// Extended-range half-float pixels keep values above 1.0 through the HQ path into the EDR (float) output,
    /// and the layer switches to the EDR configuration.
    func testHDRKeepsExtendedRange() {
        let w = 64, h = 48
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let pixels = pool.make(width: w, height: h, layout: .rgba16f, alpha: .opaque, colorSpace: space)!
        let base = pixels.baseAddress.assumingMemoryBound(to: Float16.self)
        for y in 0..<h { for x in 0..<w {
            let o = y * pixels.bytesPerRow / 2 + x * 4
            base[o] = 3.0; base[o + 1] = 0.5; base[o + 2] = 0.25; base[o + 3] = 1
        } }
        let image = DecodedImage(pixels: pixels, tier: .full, fullWidth: w, fullHeight: h, orientation: .up, isHDR: true, decodeNanos: 0)
        let layer = CAMetalLayer()
        let r = Renderer(layer: layer)
        r.setViewSize(CGSize(width: 50, height: 40), backingScale: 1)
        r.setImage(image, key: "hdr")
        XCTAssertEqual(layer.pixelFormat, .rgba16Float)
        if #available(macOS 26, *) {
            XCTAssertEqual(layer.preferredDynamicRange, .high)
            XCTAssertEqual(layer.contentsHeadroom, Renderer.hdrHeadroom)
            XCTAssertGreaterThan(layer.contentsHeadroom, 1)
            XCTAssertFalse(layer.wantsExtendedDynamicRangeContent, "macOS 26 tags the drawables instead")
        } else {
            XCTAssertTrue(layer.wantsExtendedDynamicRangeContent)
        }
        let c = render(r)[x: 25, y: 20]
        XCTAssertEqual(c.x, 3.0, accuracy: 0.01)
        XCTAssertEqual(c.y, 0.5, accuracy: 0.01)
        XCTAssertEqual(r.lastPath, "canvas")
        // Back to SDR for an SDR image.
        r.setImage(makeImage(width: 8, height: 8) { _, _ in SIMD4(1, 2, 3, 255) }, key: "sdr")
        XCTAssertEqual(layer.pixelFormat, .bgra8Unorm)
        if #available(macOS 26, *) {
            XCTAssertEqual(layer.preferredDynamicRange, .standard)
            XCTAssertEqual(layer.contentsHeadroom, 0)
        } else {
            XCTAssertFalse(layer.wantsExtendedDynamicRangeContent)
        }
    }

    // MARK: Inspection overlays (#116)

    /// A renderer of 320 × 240 showing a 200 × 160 image (a black border around it) with the inspection pipelines made,
    /// as the app's toggle makes them before the first frame that draws an overlay.
    private func inspectionRenderer(_ fill: @escaping (Int, Int) -> SIMD4<UInt8>) -> Renderer {
        RenderContext.shared.prepareInspection()
        let r = makeRenderer(width: 320, height: 240)
        r.setImage(makeImage(width: 200, height: 160, fill: fill), key: "inspect")
        r.setZoom(.scale(1))
        return r
    }

    /// Every overlay off draws the frame as without them and holds nothing of them; turned on and off again, the frame is
    /// the same as before and their texture and buffer are gone.
    func testInspectionOffDrawsTheSameFrameAndHoldsNothing() {
        let r = inspectionRenderer(pattern)
        let before = render(r)
        XCTAssertFalse(r.settings.inspects)
        XCTAssertFalse(r.holdsInspectionResources)
        r.settings.histogram = true
        r.settings.clipping = true
        r.settings.focusPeaking = true
        r.settings.exposureBoost = true
        let on = render(r)
        XCTAssertTrue(r.holdsInspectionResources)
        XCTAssertNotEqual(on.px, before.px)
        r.settings.histogram = false
        r.settings.clipping = false
        r.settings.focusPeaking = false
        r.settings.exposureBoost = false
        XCTAssertFalse(r.holdsInspectionResources, "held while every overlay is off")
        XCTAssertEqual(render(r).px, before.px)
        XCTAssertFalse(r.holdsInspectionResources)
    }

    /// The exposure boost multiplies the image's linear light on screen by 2^stops (`exposureStops`, the app's `[view]
    /// exposure_boost`), not the background around it; the image itself is untouched (the next frame without it is as
    /// before).
    func testTheExposureBoostBrightensTheViewByItsStops() {
        let r = inspectionRenderer { _, _ in SIMD4(60, 90, 120, 255) }
        r.settings.background = .gray
        let off = render(r)
        for stops in [1.0, 2.5] {
            r.settings.exposureStops = stops
            r.settings.exposureBoost = true
            let on = render(r)
            let gain = pow(2, stops)
            for (x, y) in [(160, 120), (70, 50), (250, 190)] {
                for c in 0..<3 {
                    XCTAssertEqual(on[x: x, y: y][c], off[x: x, y: y][c] * gain, accuracy: off[x: x, y: y][c] * gain * 2e-3 + 1e-4,
                                   "(\(x), \(y)) channel \(c) at \(stops) stops")
                }
            }
            XCTAssertEqual(on[x: 20, y: 20], off[x: 20, y: 20], "the background is not the photo's")
            XCTAssertEqual(on[x: 300, y: 220], off[x: 300, y: 220])
            r.settings.exposureBoost = false
        }
        XCTAssertEqual(render(r).px, off.px)
    }

    /// Clipping paints the image's pixels at the drawable's white (a channel at 255) red and those at its black (every
    /// channel 0) blue, before the boost; the rest of the image, and the black border around it, are as without it.
    func testClippingPaintsHighlightsRedAndShadowsBlue() {
        let r = inspectionRenderer { x, _ in
            x < 60 ? SIMD4(255, 255, 255, 255) : x < 140 ? SIMD4(128, 128, 128, 255) : SIMD4(0, 0, 0, 255)
        }
        let off = render(r)
        r.settings.clipping = true
        let on = render(r)
        // The image spans x 60..<260, y 40..<200.
        XCTAssertEqual(on[x: 100, y: 120], SIMD4(1, 0, 0, 1), "a channel at white")
        XCTAssertEqual(on[x: 230, y: 120], SIMD4(0, 0, 1, 1), "black")
        XCTAssertEqual(on[x: 160, y: 120], off[x: 160, y: 120], "mid gray")
        XCTAssertEqual(on[x: 30, y: 120], off[x: 30, y: 120], "the border, black too, is not the photo's")
        XCTAssertEqual(on[x: 160, y: 20], off[x: 160, y: 20])
        // The boost brightens the gray, not the marks.
        r.settings.exposureBoost = true
        let boosted = render(r)
        XCTAssertEqual(boosted[x: 100, y: 120], SIMD4(1, 0, 0, 1))
        XCTAssertGreaterThan(boosted[x: 160, y: 120].x, on[x: 160, y: 120].x * 1.9)
    }

    /// Focus peaking paints the pixels at sharp edges of the frame green, and none of a soft edge or a flat area.
    func testFocusPeakingPaintsSharpEdgesOnly() {
        // A hard step at image x 50 (frame 110), then a soft ramp back down over 60 pixels from image x 120 (frame 180 to
        // 240).
        let r = inspectionRenderer { x, _ in
            let v = x < 50 ? 40.0 : x < 120 ? 200.0 : max(40, 200 - 160 * Double(x - 120) / 60)
            return SIMD4(UInt8(v), UInt8(v), UInt8(v), 255)
        }
        let off = render(r)
        r.settings.focusPeaking = true
        let on = render(r)
        let green = SIMD4<Double>(0, 1, 0, 1)
        func painted(_ xs: Range<Int>) -> Int { xs.filter { on[x: $0, y: 120] == green }.count }
        XCTAssertEqual(painted(108..<112), 2, "the hard edge: the pixels on either side of it")
        XCTAssertEqual(painted(61..<106), 0, "flat")
        XCTAssertEqual(painted(114..<178), 0, "flat")
        XCTAssertEqual(painted(178..<242), 0, "the soft edge")
        XCTAssertEqual(painted(242..<320), 0, "flat, the image's own edge against the border, and the border")
        XCTAssertEqual(painted(0..<61), 0)
        XCTAssertEqual(on[x: 150, y: 120], off[x: 150, y: 120])
    }

    /// The histogram counts the image's pixels on screen, never the border around them: a mid-gray image draws one
    /// column at bin 128 to the box's full height (R, G and B together, light gray), and nothing at bin 0 although the
    /// border is black. The rest of the frame is as without it.
    func testTheHistogramCountsTheImageOnScreen() throws {
        let r = inspectionRenderer { _, _ in SIMD4(128, 128, 128, 255) }
        let off = render(r)
        r.settings.histogram = true
        let on = render(r)
        let box = try XCTUnwrap(r.histogramRect(drawable: SIMD2(320, 240)))
        let inset = 6.0, plot = (x: box.minX + inset, w: box.width - 2 * inset)
        func column(_ bin: Int) -> Int { Int(plot.x + (Double(bin) + 0.5) * plot.w / 256) }
        let bottom = Int(box.maxY - inset - 2), top = Int(box.minY + inset + 2)
        // A filled column: R, G and B each 0.85 in the drawable's encoding.
        let filled = 0.85 <= 0.04045 ? 0.85 / 12.92 : pow((0.85 + 0.055) / 1.055, 2.4)
        for y in [bottom, top] {
            XCTAssertEqual(on[x: column(128), y: y].x, filled, accuracy: 2e-3, "bin 128 at y \(y)")
            XCTAssertEqual(on[x: column(128), y: y].y, filled, accuracy: 2e-3)
        }
        for bin in [0, 64, 200, 255] {
            let p = on[x: column(bin), y: bottom], under = off[x: column(bin), y: bottom]
            XCTAssertLessThan(p.x, max(under.x, 0.05), "bin \(bin) has pixels")
        }
        XCTAssertEqual(on[x: 160, y: 200], off[x: 160, y: 200], "outside the box")
        XCTAssertEqual(on[x: 20, y: 20], off[x: 20, y: 20])
    }

    // The SDR drawable's path (`bgra8Unorm`): the present pass draws the frame as it would draw the drawable (8 bits,
    // encoded and dithered), and the inspection pass copies every pixel no overlay changes.

    /// 8-bit readback of a `bgra8Unorm` texture, as RGBA in 0...255.
    private func read8(_ texture: MTLTexture) -> Img {
        let w = texture.width, h = texture.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        let px = (0..<(w * h)).map { i in
            SIMD4(Double(bytes[i * 4 + 2]), Double(bytes[i * 4 + 1]), Double(bytes[i * 4]), Double(bytes[i * 4 + 3]))
        }
        return Img(width: w, height: h, px: px)
    }

    private func render8(_ r: Renderer) -> Img {
        guard let tex = r.renderOffscreen(format: .bgra8Unorm) else { XCTFail("render failed"); return Img(width: 0, height: 0, px: []) }
        return read8(tex)
    }

    private func maxDiff(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> Double {
        (0..<4).map { Swift.abs(a[$0] - b[$0]) }.max()!
    }

    /// Every pixel of `a` within `lsb` of `b`'s (8-bit steps); `where` limits it to a rectangle.
    private func assertClose(_ a: Img, _ b: Img, lsb: Double, in rect: (x: Range<Int>, y: Range<Int>)? = nil, _ message: String,
                             line: UInt = #line) {
        var worst = 0.0, at = (0, 0)
        for y in rect?.y ?? 0..<a.height { for x in rect?.x ?? 0..<a.width {
            let d = maxDiff(a[x: x, y: y], b[x: x, y: y])
            if d > worst { worst = d; at = (x, y) }
        } }
        XCTAssertLessThanOrEqual(worst, lsb, "\(message): \(worst) LSB at \(at)", line: line)
    }

    /// At 8 bits, too: every overlay off draws the frame byte for byte as without them, before and after a round trip.
    func testInspectionOffDrawsTheSameFrameAt8Bits() {
        let r = inspectionRenderer(pattern)
        let before = render8(r)
        r.settings.histogram = true
        r.settings.clipping = true
        r.settings.focusPeaking = true
        r.settings.exposureBoost = true
        XCTAssertNotEqual(render8(r).px, before.px)
        XCTAssertTrue(r.holdsInspectionResources)
        r.settings = RenderSettings()
        XCTAssertEqual(render8(r).px, before.px)
    }

    /// At 8 bits each overlay leaves the pixels it does not change byte for byte as the frame without it shows them:
    /// clipping over a photo-like pattern with nothing clipped, the histogram outside its box, the background around a
    /// boosted image, the pixels peaking and clipping do not mark; the marks are their colours, and the boost is the
    /// encoded value of 2^stops × the linear frame within the precision of the 8 bits it starts from.
    func testTheOverlaysAt8Bits() {
        let r = inspectionRenderer(pattern)
        let off = render8(r), offLinear = render(r)
        let image = (x: 61..<259, y: 41..<199)
        r.settings.clipping = true
        assertClose(render8(r), off, lsb: 0, "clipping over a pattern with nothing clipped")
        r.settings.clipping = false
        r.settings.exposureBoost = true
        r.settings.exposureStops = 1
        let boosted = render8(r)
        var worst = 0.0, sum = 0.0, n = 0.0
        for y in image.y { for x in image.x {
            let lin = offLinear[x: x, y: y]
            for c in 0..<3 {
                let error = boosted[x: x, y: y][c] - linearToSrgb(min(lin[c] * 2, 1)) * 255
                worst = max(worst, abs(error))
                sum += error
                n += 1
            }
        } }
        // The 8-bit frame's own dither and rounding (under 1.5 LSB) times the boost's slope on the encoded curve (1.33 at
        // one stop, up to 2 in the linear toe), then the boost's dither and rounding (under 1.5): at most 4.5 LSB, and no
        // bias.
        XCTAssertLessThanOrEqual(worst, 4.5, "boost at 8 bits: the encoded 2 × linear")
        XCTAssertLessThan(abs(sum / n), 0.25, "boost at 8 bits: biased")
        assertClose(boosted, off, lsb: 0, in: (x: 0..<60, y: 0..<240), "the background left of the image")
        r.settings.exposureBoost = false

        // Image x 0..<50 white, 50..<100 dark gray, 100..<150 light gray, 150..<200 black (frame x 60, 110, 160, 210, 260).
        let edges = inspectionRenderer { x, _ in
            x < 50 ? SIMD4(255, 255, 255, 255) : x < 100 ? SIMD4(40, 40, 40, 255) : x < 150 ? SIMD4(200, 200, 200, 255) : SIMD4(0, 0, 0, 255)
        }
        let edgesOff = render8(edges)
        edges.settings.clipping = true
        edges.settings.focusPeaking = true
        let on = render8(edges)
        func near(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> Bool { maxDiff(a, b) <= 1 }
        XCTAssertTrue(near(on[x: 80, y: 120], SIMD4(255, 0, 0, 255)), "white: red, \(on[x: 80, y: 120])")
        XCTAssertEqual(on[x: 135, y: 120], edgesOff[x: 135, y: 120], "dark gray, unmarked")
        XCTAssertTrue(near(on[x: 160, y: 120], SIMD4(0, 255, 0, 255)), "the 40 → 200 step: green, \(on[x: 160, y: 120])")
        XCTAssertEqual(on[x: 185, y: 120], edgesOff[x: 185, y: 120], "light gray, unmarked")
        XCTAssertTrue(near(on[x: 240, y: 120], SIMD4(0, 0, 255, 255)), "black: blue, \(on[x: 240, y: 120])")
        XCTAssertEqual(on[x: 30, y: 120], edgesOff[x: 30, y: 120], "the border")

        let gray = inspectionRenderer { _, _ in SIMD4(128, 128, 128, 255) }
        let grayOff = render8(gray)
        gray.settings.histogram = true
        let withBox = render8(gray)
        // The box spans y 84..<180 in a view this narrow (under the toasts).
        assertClose(withBox, grayOff, lsb: 0, in: (x: 0..<320, y: 0..<83), "histogram alone: above its box")
        assertClose(withBox, grayOff, lsb: 0, in: (x: 0..<320, y: 181..<240), "histogram alone: below its box")
    }

    /// With an HDR image in EDR, clipping and the histogram measure against the frame's headroom, not SDR white: a
    /// highlight at 3 × SDR white is not clipped, one at the headroom is.
    func testClippingMeasuresAnHDRFrameAgainstItsHeadroom() {
        RenderContext.shared.prepareInspection()
        let w = 64, h = 48
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let pixels = pool.make(width: w, height: h, layout: .rgba16f, alpha: .opaque, colorSpace: space)!
        let base = pixels.baseAddress.assumingMemoryBound(to: Float16.self)
        let headroom = Float16(Renderer.hdrHeadroom)
        for y in 0..<h { for x in 0..<w {
            let o = y * pixels.bytesPerRow / 2 + x * 4
            let v: Float16 = x < 32 ? 3 : headroom
            base[o] = v; base[o + 1] = v * 0.5; base[o + 2] = v * 0.25; base[o + 3] = 1
        } }
        let image = DecodedImage(pixels: pixels, tier: .full, fullWidth: w, fullHeight: h, orientation: .up, isHDR: true, decodeNanos: 0)
        let r = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        r.setViewSize(CGSize(width: w, height: h), backingScale: 1)
        r.setImage(image, key: "hdr-clip")
        r.setZoom(.scale(1))
        let off = render(r)
        r.settings.clipping = true
        let on = render(r)
        XCTAssertEqual(on[x: 16, y: 24], off[x: 16, y: 24], "3 × SDR white is below the headroom")
        XCTAssertEqual(on[x: 48, y: 24], SIMD4(1, 0, 0, 1), "at the headroom: clipped")
    }

    /// The overlays' frame only grows (a live resize allocates now and then, never per frame), and a smaller drawable
    /// draws into its corner of it exactly as into a frame of its size.
    func testTheInspectionFrameOnlyGrows() {
        let r = inspectionRenderer(pattern)
        r.settings.focusPeaking = true
        r.settings.histogram = true
        _ = render8(r)
        let first = r.inspectionFrameForTests
        XCTAssertNotNil(first)
        r.setViewSize(CGSize(width: 300, height: 230), backingScale: 1)
        let smaller = render8(r)
        XCTAssertTrue(r.inspectionFrameForTests === first, "a shrink made a new frame")
        r.setViewSize(CGSize(width: 330, height: 250), backingScale: 1)
        _ = render8(r)
        XCTAssertTrue(r.inspectionFrameForTests === first, "within its 256-pixel step: the same frame")
        // The same view in a fresh renderer, whose frame is made at its size.
        let fresh = inspectionRenderer(pattern)
        fresh.settings = r.settings
        fresh.setViewSize(CGSize(width: 300, height: 230), backingScale: 1)
        XCTAssertEqual(render8(fresh).px, smaller.px)
    }

    /// Every renderer whose frame wanted the overlays before their pipelines were made is redrawn when they are (compare's
    /// panes, other windows), not only the first one that asked; until then they draw without them.
    func testEveryRendererWaitingForTheInspectionPipelinesIsRedrawn() {
        func spin(until done: () -> Bool) {
            let deadline = giveUp(after: 10)
            while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        // Two owners ask before the pipelines are made (microseconds apart; a compile takes milliseconds); one asks twice.
        let context = RenderContext.makeForTests()
        let owners = [NSObject(), NSObject()]
        var ready = [0, 0]
        for (i, owner) in owners.enumerated() {
            XCTAssertNil(context.inspectionPipelinesIfReady(for: owner) { ready[i] += 1 })
        }
        _ = context.inspectionPipelinesIfReady(for: owners[0]) { ready[0] += 1 }
        spin { !ready.contains(0) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(ready, [1, 1], "each owner that waited is called once")
        XCTAssertNotNil(context.inspectionPipelinesIfReady(for: owners[1]) { XCTFail("called again") })

        // A renderer's first frame with an overlay on a fresh context draws without it, then the renderer is redrawn.
        let fresh = RenderContext.makeForTests()
        let r = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false, context: fresh)
        r.setViewSize(CGSize(width: 64, height: 48), backingScale: 1)
        r.setImage(makeImage(width: 32, height: 24) { _, _ in SIMD4(255, 255, 255, 255) }, key: "pane")
        r.settings.clipping = true
        var redrawn = 0
        r.onNeedsDisplay = { redrawn += 1 }
        _ = r.renderOffscreen()
        XCTAssertFalse(r.holdsInspectionResources, "drew the overlays before their pipelines were made")
        spin { redrawn > 0 }
        XCTAssertEqual(redrawn, 1)
        _ = r.renderOffscreen()
        XCTAssertTrue(r.holdsInspectionResources)
    }

    /// The histogram's box sits at the top right, 40 points from the top, and in a view under 860 points wide (where a
    /// toast, centred 40 points from the top, would reach it) 44 points lower; none in a view too small for it.
    func testTheHistogramBoxStaysClearOfTheToasts() throws {
        let r = makeRenderer(width: 320, height: 240)
        r.setViewSize(CGSize(width: 1200, height: 800), backingScale: 2)
        let wide = try XCTUnwrap(r.histogramRect(drawable: SIMD2(2400, 1600)))
        XCTAssertEqual(wide, CGRect(x: 2400 - 24 - 512, y: 80, width: 512, height: 192))
        let narrow = try XCTUnwrap(r.histogramRect(drawable: SIMD2(1600, 1600)))
        XCTAssertEqual(narrow.minY, 168)
        XCTAssertEqual(narrow.maxX, 1600 - 24)
        XCTAssertNil(r.histogramRect(drawable: SIMD2(150, 400)))
    }

    /// The inspection pipelines come from a library of their own, which a context does not compile until an overlay asks
    /// for them (`prepareInspection`): launch compiles what it compiled before.
    func testTheInspectionPipelinesAreMadeOnlyWhenAsked() {
        let context = RenderContext.makeForTests()
        XCTAssertFalse(context.hasInspectionPipelines)
        context.prepareInspection()
        XCTAssertTrue(context.hasInspectionPipelines)
        let p = context.inspectionPipelines()
        XCTAssertFalse(p.frame(.bgra8Unorm) === p.frame(.rgba16Float))
        XCTAssertFalse(p.histogram(.bgra8Unorm) === p.histogram(.rgba16Float))
    }

    // MARK: Oldest supported system

    /// The shaders compile at runtime in the newest Metal language version of the running system, so the source
    /// must stay within what the oldest supported macOS compiles: macOS 14 has MSL 3.1. Every runtime-compiled source,
    /// with the options it is compiled with: the renderer's and the YCbCr converter's (HEIF / AVIF decode lanes).
    func testShadersCompileAsMetal31ForMacOS14() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let sources: [(name: String, source: String, options: () -> MTLCompileOptions?)] = [
            ("renderer", Shaders.source, RenderContext.compileOptions),
            ("YCbCr converter", YCbCrConverter.shaderSource, { nil }),
            ("YCbCr converter of gray images", YCbCrConverter.shaderSource, { YCbCrConverter.grayOptions }),
            ("inspection overlays", InspectShaders.source, RenderContext.compileOptions),
        ]
        for (name, source, runtimeOptions) in sources {
            let options = runtimeOptions() ?? MTLCompileOptions()
            options.languageVersion = .version3_1
            let oldest = try device.makeLibrary(source: source, options: options)
            let current = try device.makeLibrary(source: source, options: runtimeOptions())
            XCTAssertFalse(oldest.functionNames.isEmpty, name)
            XCTAssertEqual(Set(oldest.functionNames), Set(current.functionNames), name)
        }
    }

    /// The context is ready without the HUD overlay's pipelines, which no first frame needs (the line's box lands after
    /// it) and whose compile took a cold-cache launch 10 ms before its first photo: they are made after (`prepareOverlay`,
    /// which `prewarm`'s thread and the HUD's queue call), those of colour glyphs only when such a box is drawn.
    func testTheOverlayPipelinesAreMadeAfterTheContextIsReady() {
        let context = RenderContext.makeForTests()
        XCTAssertFalse(context.hasOverlayPipelines(color: false), "made before the context was ready")
        XCTAssertFalse(context.hasOverlayPipelines(color: true))
        context.prepareOverlay()
        XCTAssertTrue(context.hasOverlayPipelines(color: false))
        XCTAssertFalse(context.hasOverlayPipelines(color: true), "the colour glyphs' made with them")
        context.prepareOverlay(color: true)
        XCTAssertTrue(context.hasOverlayPipelines(color: true))
        // Each kind for both drawable formats.
        for color in [false, true] {
            let pipelines = context.overlayPipelines(color: color)
            XCTAssertFalse(pipelines(.bgra8Unorm) === pipelines(.rgba16Float))
        }
    }

    /// A lookup of the white text's pipelines never waits for a compile of the colour glyphs' ones (held here: about
    /// 10 ms on a cold shader cache, which the HUD's queue spends when a neighbour's name has an emoji, while the main
    /// thread's first frame with a line looks the white ones up), nor the other way round.
    func testAnOverlayLookupNeverWaitsForTheOtherKindsCompile() {
        let context = RenderContext.makeForTests()
        context.prepareOverlay(color: true)
        for (held, color) in [(context.colorLock, false), (context.coverageLock, true)] {
            held.lock()
            let looked = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = context.overlayPipelines(color: color)
                looked.signal()
            }
            let result = looked.wait(timeout: .now() + 2)
            held.unlock()
            XCTAssertEqual(result, .success, "the \(color ? "colour" : "white text")'s lookup waited for the other kind's lock")
            // Not to leave the lookup running past the test when it failed: it goes on once the lock is let go.
            if result == .timedOut { _ = looked.wait(timeout: .now() + 2) }
        }
    }

    // MARK: Present latency

    /// Discrete updates present immediately (13.6 → 5.9 ms median present latency); gestures and animations keep
    /// display sync so continuous motion does not tear.
    func testPresentModeFollowsInteraction() {
        let layer = CAMetalLayer()
        let r = Renderer(layer: layer)
        r.setViewSize(CGSize(width: 64, height: 48), backingScale: 1)
        r.setImage(makeImage(width: 64, height: 48, fill: pattern), key: "p")
        XCTAssertFalse(layer.displaySyncEnabled, "image swaps present immediately")
        _ = render(r)
        XCTAssertFalse(r.lastFrameDisplaySync)
        r.beginInteraction()
        XCTAssertTrue(layer.displaySyncEnabled, "gestures are vsync-aligned")
        r.zoom(by: 1.2, anchor: CGPoint(x: 32, y: 24))
        _ = render(r)
        XCTAssertTrue(r.lastFrameDisplaySync)
        r.endInteraction()
        XCTAssertFalse(layer.displaySyncEnabled, "the refine pass after a gesture is discrete")
        r.isAnimating = true
        XCTAssertTrue(layer.displaySyncEnabled)
        r.isAnimating = false
        XCTAssertFalse(layer.displaySyncEnabled)
        r.rotate(clockwise: true)
        _ = render(r)
        XCTAssertFalse(r.lastFrameDisplaySync, "a single rotate step is discrete")
        XCTAssertEqual(layer.maximumDrawableCount, 3)
    }

    // MARK: Prepared neighbours

    /// `prepare` pre-renders the fit canvas: showing the image is a present-only frame with the same pixels as a
    /// freshly rasterised one; a resize invalidates it.
    func testPreparedFitCanvasIsPresentOnly() {
        let r = makeRenderer(width: 300, height: 200)
        let first = makeImage(width: 900, height: 600, fill: pattern)
        r.setImage(first, key: "first")
        _ = render(r)
        let next = makeImage(width: 1000, height: 700) { x, y in self.pattern(y, x) }
        r.prepare(next)
        waitForPyramid(r, next)
        r.setImage(next, key: "next")
        let prepared = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
        XCTAssertFalse(r.lastFrameRasterised, "the prepared fit canvas is presented as is")
        r.discardCanvas()
        let fresh = render(r)
        XCTAssertTrue(r.lastFrameRasterised)
        var maxDiff = 0.0
        for i in 0..<fresh.px.count { let a = fresh.px[i], b = prepared.px[i]; let d = SIMD4<Double>(a.x - b.x, a.y - b.y, a.z - b.z, a.w - b.w); maxDiff = max(maxDiff, abs(d.x), abs(d.y), abs(d.z), abs(d.w)) }
        XCTAssertLessThan(maxDiff, 1e-3, "prepared and fresh fit canvases match")

        // Going back to the first image (prepared again) and a resize in between: the stale canvas is not used.
        r.prepare(first)
        waitForPyramid(r, first)
        r.setViewSize(CGSize(width: 320, height: 200), backingScale: 1)
        r.setImage(first, key: "first")
        let resized = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
        XCTAssertTrue(r.lastFrameRasterised, "a resize invalidates prepared canvases")
        XCTAssertEqual(resized.width, 320)
    }

    /// A change of kernel or sharpness (`[view] resample_filter`, `sharpness`, #114) drops the neighbours' prepared fit
    /// canvases and pre-renders them again with the new kernel once it settles: the next image is still a present-only
    /// frame, with the pixels of a fresh rasterisation with the new kernel, not those of the old one. The neighbour is
    /// shrunk to 0.29× at fit, so this is the level 1 pass (Lanczos-3 half-size level, then the kernel at r = 1.75).
    func testAKernelChangePreparesTheFitCanvasesAgain() {
        let r = makeRenderer(width: 300, height: 200)
        let first = makeImage(width: 900, height: 600, fill: pattern)
        r.setImage(first, key: "first")
        _ = render(r)
        let next = makeImage(width: 1000, height: 700) { x, y in self.pattern(y, x) }
        func maxDiff(_ a: Img, _ b: Img) -> Double {
            var worst = 0.0
            for i in 0..<a.px.count { let d = a.px[i] - b.px[i]; worst = max(worst, abs(d.x), abs(d.y), abs(d.z)) }
            return worst
        }
        for (filter, sharpness) in [(ResampleFilter.soft, -2.0), (.crisp, 2), (.lanczos3, 0)] {
            // As the viewer does: the shown image, then its neighbour prepared, with its fit canvas in the old kernel.
            r.setImage(first, key: "first")
            _ = render(r)
            r.prepare(next)
            waitForPyramid(r, next)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            r.settings.filter = filter
            r.settings.sharpness = sharpness
            _ = render(r)   // the shown image re-rendered; the neighbour's canvas again 0.2 s after the change
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            r.setImage(next, key: "next")
            let prepared = render(r)
            let label = "\(filter), sharpness \(sharpness)"
            XCTAssertEqual(r.lastPath, "canvas", label)
            XCTAssertFalse(r.lastFrameRasterised, "\(label): the fit canvas was not prepared again")
            r.discardCanvas()
            let fresh = render(r)
            XCTAssertTrue(r.lastFrameRasterised, label)
            XCTAssertLessThan(maxDiff(fresh, prepared), 1e-3, "\(label): the prepared canvas has another kernel's pixels")
            // Told apart: the default kernel's pixels differ from the others'.
            if filter != .lanczos3 {
                var plain = r.settings
                plain.filter = .lanczos3
                plain.sharpness = 0
                let chosen = r.settings
                r.settings = plain
                let lanczos = render(r)
                r.settings = chosen
                XCTAssertGreaterThan(maxDiff(lanczos, prepared), 5e-3, "\(label) looks like Lanczos-3")
            }
        }
    }

    // MARK: Memory

    /// Spin the main run loop until `condition` holds (GPU completion handlers and pyramid jobs release on their own).
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = giveUp(after: timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return condition()
    }

    /// `trim` (memory pressure, window closed) lets go of every image but the shown one: the prepared neighbours'
    /// pixels (pooled or freed once the pipeline evicted them too), pyramids and fit canvases. The shown view stays
    /// present-only, and preparing and showing a neighbour afterwards (scratch textures rebuilt lazily) still matches
    /// a fresh rasterisation.
    func testTrimReleasesPreparedNeighbours() {
        let r = makeRenderer(width: 300, height: 200)
        let shown = makeImage(width: 900, height: 600, fill: pattern)
        r.setImage(shown, key: "shown")
        waitForPyramid(r, shown)
        let before = render(r)
        // Three neighbours (the app's ±1 and next-but-one; with the shown image the renderer's LRU of 4), held only by
        // the renderer: the test keeps weak references. The last one is trimmed while its pyramid still builds.
        var neighbours: [() -> PixelBuffer?] = []
        for i in 0..<3 {
            let n = i < 2 ? makeImage(width: 1000 + 40 * i, height: 700) { x, y in self.pattern(y, x) }
                          : makeImage(width: 2000, height: 1400, fill: pattern)
            r.prepare(n)
            if i < 2 { waitForPyramid(r, n) }
            weak var pixels = n.pixels
            neighbours.append { pixels }
        }
        XCTAssertEqual(neighbours.filter { $0() != nil }.count, 3, "prepared neighbours are held by the renderer")

        r.trim(critical: false)
        XCTAssertTrue(waitUntil { neighbours.allSatisfy { $0() == nil } }, "trim releases the prepared neighbours")
        XCTAssertTrue(r.isPyramidComplete(for: shown), "a non-critical trim keeps the shown image's pyramid")
        let after = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
        XCTAssertFalse(r.lastFrameRasterised, "the shown view keeps its canvas")
        XCTAssertEqual(after.px, before.px)

        let next = makeImage(width: 1000, height: 700) { x, y in self.pattern(y, x) }
        r.prepare(next)
        waitForPyramid(r, next)
        r.setImage(next, key: "next")
        let prepared = render(r)
        XCTAssertFalse(r.lastFrameRasterised, "a neighbour prepared after a trim is present-only again")
        r.discardCanvas()
        let fresh = render(r)
        XCTAssertTrue(r.lastFrameRasterised)
        var maxDiff = 0.0
        for i in 0..<fresh.px.count { maxDiff = max(maxDiff, abs(fresh.px[i].x - prepared.px[i].x), abs(fresh.px[i].z - prepared.px[i].z)) }
        XCTAssertLessThan(maxDiff, 1e-3, "prepared and fresh canvases match after a trim")
    }

    /// A critical trim also frees the shown image's pyramid levels its view does not read (all of them at 1:1, the
    /// coarser ones at fit). They stay freed while no view needs them, and a view that does rebuilds them with
    /// the same pixels. Memory-pressure events map `.warning` to a normal and `.critical` to a critical trim.
    func testCriticalTrimFreesPyramidLevelsTheViewDoesNotRead() {
        let r = makeRenderer(width: 200, height: 150)
        let image = makeImage(width: 1600, height: 1200, fill: pattern)
        r.setImage(image, key: "big")
        waitForPyramid(r, image)
        let fit = render(r)                 // f = 8: level 3
        r.setZoom(.scale(1))
        let actual = render(r)              // exact copy of level 0
        r.handleMemoryPressure(.warning)
        XCTAssertTrue(r.isPyramidComplete(for: image), "a warning keeps the shown image's pyramid")
        r.handleMemoryPressure(.critical)
        XCTAssertFalse(r.isPyramidComplete(for: image), "critical frees the levels the 1:1 view does not read")
        XCTAssertEqual(render(r).px, actual.px)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(r.isPyramidComplete(for: image), "nothing rebuilds them while no view reads them")

        r.setZoom(.fit)
        _ = render(r)                       // reads level 3: rebuilds the pyramid
        waitForPyramid(r, image)
        let rebuilt = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
        XCTAssertEqual(rebuilt.px, fit.px, "rebuilt levels render the same pixels")

        // At fit level 3 is read: a critical trim frees levels 4... only, and the fit view needs no rebuild.
        r.trim(critical: true)
        XCTAssertFalse(r.isPyramidComplete(for: image))
        r.discardCanvas()
        XCTAssertEqual(render(r).px, fit.px, "the level the view reads survives a critical trim")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(r.isPyramidComplete(for: image), "levels 4... are rebuilt only when a view reads them")
        r.setZoom(.scale(1.0 / 32))         // level 5: rebuilt from the kept level 3
        _ = render(r)
        waitForPyramid(r, image)
        let reference = makeRenderer(width: 200, height: 150)
        reference.setImage(image, key: "big")
        waitForPyramid(reference, image)
        reference.setZoom(.scale(1.0 / 32))
        XCTAssertEqual(render(r).px, render(reference).px, "a partial rebuild matches a pyramid built from scratch")
    }

    // MARK: Colour management off the main thread

    /// An uncommon ICC profile is probed on a background queue: `setImage` returns at once (fallback colours), and
    /// the frame after the probe lands is colour managed exactly like the synchronous probe.
    func testUncommonProfileIsProbedOffTheMainThread() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.adobeRGB1998))
        let image = makeImage(width: 64, height: 48, space: space) { _, _ in SIMD4(40, 180, 90, 255) }
        let r = makeRenderer(width: 64, height: 48)
        let start = Trace.now()
        r.setImage(image, key: "adobe")
        let setMs = Trace.ms(since: start)
        _ = render(r)   // drawn with the fallback until the probe lands
        let deadline = giveUp(after: 5)
        while !r.isColorReady(for: image) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        XCTAssertTrue(r.isColorReady(for: image), "probe finished")
        let c = render(r)[x: 32, y: 24]
        let probeStart = Trace.now()
        let expected = try XCTUnwrap(ColorTransform.probe(space))
        let probeMs = Trace.ms(since: probeStart)
        func dec(_ v: UInt8) -> Float {
            let i = min(Int((Float(v) / 255 * Float(expected.lut.count - 1)).rounded()), expected.lut.count - 1)
            return expected.curve == .table ? expected.lut[i] : Float(v) / 255
        }
        let lin = SIMD3<Float>(dec(40), dec(180), dec(90))
        let p3 = SIMD3((expected.rows.0 * lin).sum(), (expected.rows.1 * lin).sum(), (expected.rows.2 * lin).sum())
        XCTAssertEqual(c.x, Double(p3.x), accuracy: 3e-3)
        XCTAssertEqual(c.y, Double(p3.y), accuracy: 3e-3)
        XCTAssertEqual(c.z, Double(p3.z), accuracy: 3e-3)
        print(String(format: "setImage with an unprobed profile: %.3f ms on the main thread (the synchronous probe it "
                     + "replaces: %.3f ms)", setMs, probeMs))
    }

    /// Embedded sRGB and Display P3 profiles (unnamed ICC spaces, as decoded from most photos) are recognised as the
    /// sRGB curve with snapped primaries, so 8-bit tiers use `_srgb` views and the fast HQ path; Adobe RGB is not.
    func testEmbeddedSRGBProfilesUseTheSRGBCurve() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let data = try XCTUnwrap(CGColorSpace(name: name)?.copyICCData())
            let embedded = try XCTUnwrap(CGColorSpace(iccData: data))
            let t = try XCTUnwrap(ColorTransform.probe(embedded))
            XCTAssertEqual(t.curve, .srgb, "\(name)")
            let expected = name == CGColorSpace.sRGB ? ColorTransform.srgbToP3Rows : ColorTransform.identityRows
            XCTAssertEqual(t.rows.0, expected.0)
            XCTAssertEqual(t.rows.1, expected.1)
            XCTAssertEqual(t.rows.2, expected.2)
        }
        let adobe = try XCTUnwrap(ColorTransform.probe(XCTUnwrap(CGColorSpace(name: CGColorSpace.adobeRGB1998))))
        XCTAssertNotEqual(adobe.curve, .srgb)
        // Gamma 2.2 is close to, but not, the sRGB curve.
        var gamma = [Float](repeating: 0, count: 1024)
        for i in 0..<1024 { gamma[i] = Float(pow(Double(i) / 1023, 2.2)) }
        XCTAssertFalse(ColorTransform.matchesSRGBCurve(gamma))
    }

    /// The first image with an embedded sRGB profile (probed off the main thread) ends up on the `_srgb` fast path
    /// with the same pixels as a named sRGB image.
    func testFirstSightEmbeddedSRGBMatchesNamedSRGB() throws {
        // No other test shows an embedded sRGB profile, so this is its first sight in the process.
        let data = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData())
        let embedded = try XCTUnwrap(CGColorSpace(iccData: data))
        let image = makeImage(width: 400, height: 300, space: embedded, fill: pattern)
        let reference = makeImage(width: 400, height: 300, fill: pattern)
        let r = makeRenderer(width: 230, height: 170)
        r.setImage(image, key: "embedded")
        let deadline = giveUp(after: 5)
        while !r.isColorReady(for: image) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        XCTAssertTrue(r.isColorReady(for: image))
        waitForPyramid(r, image)
        let a = render(r)
        r.setImage(reference, key: "named")
        waitForPyramid(r, reference)
        let b = render(r)
        var maxDiff = 0.0
        for i in 0..<a.px.count {
            let p = a.px[i], q = b.px[i]
            maxDiff = max(maxDiff, abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z))
        }
        XCTAssertLessThan(maxDiff, 2e-3, "embedded sRGB renders like named sRGB")
    }

    // MARK: Robustness

    func testHugeImageDoesNotCrash() {
        let w = 20000, h = 600
        let image = makeImage(width: w, height: h) { x, _ in x < 10000 ? SIMD4(255, 0, 0, 255) : SIMD4(0, 0, 255, 255) }
        let r = makeRenderer(width: 1000, height: 300)
        r.setImage(image, key: "huge")
        _ = render(r)                       // before the pyramid exists
        waitForPyramid(r, image)
        let out = render(r)                 // fit: pyramid level 4
        XCTAssertGreaterThan(out[x: 250, y: 150].x, 0.5)
        XCTAssertGreaterThan(out[x: 750, y: 150].z, 0.5)
        r.setZoom(.scale(1), anchor: CGPoint(x: 500, y: 150))   // level 0 across the tile seam at x = 16384
        let near = render(r)
        XCTAssertEqual(r.lastPath, "exact")
        XCTAssertGreaterThan(near[x: 500, y: 150].x + near[x: 500, y: 150].z, 0.5)
        r.setZoom(.scale(0.8))
        _ = render(r)                       // L = 0 residual pass over tiles
        r.setZoom(.scale(5))
        _ = render(r)                       // sharp bilinear
    }

    func testGestureThenRefine() {
        let image = makeImage(width: 800, height: 600, fill: pattern)
        let r = makeRenderer(width: 200, height: 150)
        r.settings.refineDelayMs = 30
        r.setImage(image, key: "g")
        waitForPyramid(r, image)
        var refined = false
        r.onNeedsDisplay = { refined = true }
        r.beginInteraction()
        r.zoom(by: 1.1, anchor: CGPoint(x: 100, y: 75))
        _ = render(r)
        XCTAssertEqual(r.lastPath, "trilinear")
        r.endInteraction()
        let deadline = giveUp(after: 2)
        while !refined && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(refined, "refinement requested after the delay")
        _ = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
        // Panning at a fixed zoom reuses the canvas.
        r.setZoom(.scale(1.5))
        _ = render(r)
        r.pan(by: CGVector(dx: 3, dy: 2))
        _ = render(r)
        XCTAssertEqual(r.lastPath, "canvas")
    }
}
