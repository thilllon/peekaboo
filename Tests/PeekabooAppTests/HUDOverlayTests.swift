import AppKit
import Metal
import QuartzCore
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The info line and the details are drawn in the Metal frame now (#147): pixel for pixel as Core Animation drew their
/// text boxes over the frame before (`TextBox`, composited by `CARenderer`, Core Animation's own compositor), at scale
/// 1 and 2, over an SDR and an HDR photo, for a line, a truncated line and full mode's details.
final class HUDOverlayTests: XCTestCase {
    private var device: MTLDevice!
    private var pool: PixelBufferPool!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        self.device = device
        pool = PixelBufferPool(device: device)
    }

    // MARK: Frames

    /// A photo-like image: colour gradients with fine detail; HDR: extended linear Display P3 with highlights up to 4×
    /// SDR white.
    private func photo(_ w: Int, _ h: Int, hdr: Bool) -> DecodedImage {
        if hdr {
            let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            let pixels = pool.make(width: w, height: h, layout: .rgba16f, alpha: .opaque, colorSpace: space)!
            let base = pixels.baseAddress.assumingMemoryBound(to: Float16.self)
            for y in 0..<h {
                for x in 0..<w {
                    let o = y * pixels.bytesPerRow / 2 + x * 4
                    let u = Float(x) / Float(w), v = Float(y) / Float(h)
                    base[o] = Float16(4 * u * u)
                    base[o + 1] = Float16(0.2 + 0.6 * v + 0.1 * Float((x ^ y) & 1))
                    base[o + 2] = Float16(1.5 * (1 - u) * v)
                    base[o + 3] = 1
                }
            }
            return DecodedImage(pixels: pixels, tier: .full, fullWidth: w, fullHeight: h, orientation: .up, isHDR: true,
                                decodeNanos: 0)
        }
        let pixels = pool.make(width: w, height: h, layout: .bgra8, alpha: .opaque, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
        let base = pixels.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                let o = y * pixels.bytesPerRow + x * 4
                base[o] = UInt8((x * 255) / max(w - 1, 1))
                base[o + 1] = UInt8(((y * 200) / max(h - 1, 1) + 40 * ((x ^ y) & 1)) % 256)
                base[o + 2] = UInt8(255 - (x * 200) / max(w - 1, 1))
                base[o + 3] = 255
            }
        }
        return DecodedImage(pixels: pixels, tier: .full, fullWidth: w, fullHeight: h, orientation: .up, isHDR: false, decodeNanos: 0)
    }

    private struct Frame {
        let width: Int, height: Int
        /// RGBA in the drawable's encoding (SDR: encoded Display P3 0...1; HDR: extended linear Display P3).
        let px: [SIMD4<Float>]
    }

    private func read(_ texture: MTLTexture) -> Frame {
        let w = texture.width, h = texture.height
        var px = [SIMD4<Float>](repeating: .zero, count: w * h)
        if texture.pixelFormat == .rgba16Float {
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            texture.getBytes(&raw, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            for i in 0..<(w * h) {
                px[i] = SIMD4(Float(Float16(bitPattern: raw[i * 4])), Float(Float16(bitPattern: raw[i * 4 + 1])),
                              Float(Float16(bitPattern: raw[i * 4 + 2])), Float(Float16(bitPattern: raw[i * 4 + 3])))
            }
        } else {
            var raw = [UInt8](repeating: 0, count: w * h * 4)
            texture.getBytes(&raw, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            for i in 0..<(w * h) {   // BGRA
                px[i] = SIMD4(Float(raw[i * 4 + 2]), Float(raw[i * 4 + 1]), Float(raw[i * 4]), Float(raw[i * 4 + 3])) / 255
            }
        }
        return Frame(width: w, height: h, px: px)
    }

    /// `texture` as an image in the drawable's colour space, for the reference's bottom layer.
    private func cgImage(_ texture: MTLTexture) -> CGImage {
        let w = texture.width, h = texture.height
        if texture.pixelFormat == .rgba16Float {
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            texture.getBytes(&raw, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            let provider = CGDataProvider(data: Data(bytes: raw, count: raw.count * 2) as CFData)!
            return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
                           space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                                    | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        }
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&raw, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let provider = CGDataProvider(data: Data(raw) as CFData)!
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.displayP3)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// Core Animation's rendering of `layers` (in points, top-left origin) over `frame` at `scale`, by `CARenderer` into a
    /// texture of the drawable's format and colour space (which it fills bottom row first).
    private func coreAnimation(over frame: MTLTexture, size: CGSize, scale: CGFloat, layers: [CALayer]) throws -> Frame {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: frame.pixelFormat, width: frame.width, height: frame.height,
                                                         mipmapped: false)
        d.usage = [.renderTarget, .shaderRead, .shaderWrite]
        d.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: d))
        let hdr = frame.pixelFormat == .rgba16Float
        let space = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3)!
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = CARenderer(mtlTexture: target, options: [kCARendererColorSpace: space, kCARendererMetalCommandQueue: queue])
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let root = CALayer()
        root.anchorPoint = .zero
        root.bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        root.position = .zero
        let content = CALayer()
        content.anchorPoint = .zero
        content.bounds = CGRect(origin: .zero, size: size)
        content.position = .zero
        content.transform = CATransform3DMakeScale(scale, scale, 1)
        content.isGeometryFlipped = true   // the HUD's layers use top-left coordinates
        root.addSublayer(content)
        let base = CALayer()
        base.frame = content.bounds
        base.contents = cgImage(frame)
        base.magnificationFilter = .nearest
        base.minificationFilter = .nearest
        content.addSublayer(base)
        for layer in layers { content.addSublayer(layer) }
        renderer.layer = root
        renderer.bounds = root.bounds
        CATransaction.commit()
        CATransaction.flush()
        // The text layers draw asynchronously (as the HUD's did): frames until their backing stores are in.
        for _ in 0..<4 {
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            _ = spin(0.03) { false }
        }
        let done = try XCTUnwrap(queue.makeCommandBuffer())
        done.commit()
        done.waitUntilCompleted()
        let rendered = read(target)
        var rows = rendered.px
        for y in 0..<rendered.height {
            for x in 0..<rendered.width { rows[y * rendered.width + x] = rendered.px[(rendered.height - 1 - y) * rendered.width + x] }
        }
        return Frame(width: rendered.width, height: rendered.height, px: rows)
    }

    /// The box `TextBox` made for `string` at most `maxWidth` wide, at `origin` (points).
    private func textBox(_ string: NSAttributedString, maxWidth: CGFloat, at origin: CGPoint, scale: CGFloat) -> CALayer {
        let box = TextBox()
        box.setScale(scale)
        box.set(string, maxWidth: maxWidth)
        box.box.frame.origin = origin
        box.box.isHidden = false
        // Drawn in the commit: `CARenderer` composites no backing store drawn asynchronously.
        box.text.drawsAsynchronously = false
        return box.box
    }

    private struct Difference {
        var max: Float = 0
        var count = 0
        var total = 0
        var maxAt = (0, 0)
    }

    /// Per-channel differences inside `rect` (drawable pixels), above `threshold`.
    private func difference(_ a: Frame, _ b: Frame, in rect: CGRect, threshold: Float) -> Difference {
        var d = Difference()
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let i = y * a.width + x
                let delta = a.px[i] - b.px[i]
                let m = Swift.max(Swift.abs(delta.x), Swift.abs(delta.y), Swift.abs(delta.z))
                d.total += 1
                if m > threshold { d.count += 1 }
                if m > d.max { d.max = m; d.maxAt = (x, y) }
            }
        }
        return d
    }

    // MARK: Tests

    /// For each scale and range: the frame with the overlay's boxes against Core Animation's text boxes over the same
    /// frame, for the info line (with the cull counter's and the tags' symbols) and full mode's details.
    func testTheOverlayLooksAsCoreAnimationDrewTheTextBoxes() throws {
        let line = "IMG_0042.HEIC  ·  42/120  ·  ★3+ 12  ·  ✗ 4  ·  6240×4160  ·  Zoom 18%  ·  ★★★ ⚑ Pick ● Red"
        let rows: [HUDContent.Row] = [
            .init(label: "Camera", value: "FUJIFILM X100V"), .init(label: "Lens", value: "23 mm f/2"),
            .init(label: "Exposure", value: "23 mm  f/5.6  1/500 s  ISO 160"), .init(label: "Date", value: "2026-11-24 14:03"),
            .init(label: "Format", value: "HEIC · HDR gain map"), .init(label: "Pixels", value: "6240×4160 (26.0 MP)"),
            .init(label: "Shown", value: "screen 3456×2304 HDR"),
        ]
        for hdr in [false, true] {
            for scale in [1.0, 2.0] as [CGFloat] {
                let range = "\(hdr ? "HDR" : "SDR") @\(Int(scale))x"
                let (r, plain, size) = try frame(hdr: hdr, scale: scale)
                let base = read(plain)
                // Sanity: Core Animation shows the frame itself as it is.
                let same = try coreAnimation(over: plain, size: size, scale: scale, layers: [])
                let all = CGRect(x: 0, y: 0, width: base.width, height: base.height)
                XCTAssertLessThanOrEqual(difference(same, base, in: all, threshold: 0).max, hdr ? 0.002 : 0.5 / 255,
                                         "CARenderer does not show the frame unchanged")
                for (name, text, maxWidth) in [("line", HUDBoxKey.Text.line(line), size.width - 24),
                                                ("details", .details(rows), min(size.width - 24, 560))] as [(String, HUDBoxKey.Text, CGFloat)] {
                    let box = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: text, maxWidth: maxWidth, scale: scale), device: device))
                    XCTAssertLessThanOrEqual(box.textWidth, box.limit, "\(name): fits its width")
                    let origin = CGPoint(x: 12, y: size.height - 12 - box.size.height)
                    r.overlay = [box.overlay(at: origin)]
                    let ours = read(try XCTUnwrap(r.renderOffscreen(format: plain.pixelFormat)))
                    r.overlay = []
                    let reference = textBox(HUDBox.attributed(text), maxWidth: maxWidth, at: origin, scale: scale)
                    XCTAssertEqual(reference.bounds.size, box.size, "\(name): the box's size")
                    let theirs = try coreAnimation(over: plain, size: size, scale: scale, layers: [reference])
                    let rect = CGRect(x: origin.x * scale, y: origin.y * scale, width: box.size.width * scale,
                                      height: box.size.height * scale).insetBy(dx: -2, dy: -2)
                    let tolerance: Float = hdr ? 0.004 : 1.01 / 255
                    let d = difference(ours, theirs, in: rect, threshold: tolerance)
                    // The rounded corners are antialiased differently (Core Animation's shape against a signed distance):
                    // a few pixels at each, by a few levels. Everywhere else the frames are the same.
                    let corner = (HUDBox.cornerRadius + 1) * scale + 2
                    let corners = [CGRect(x: rect.minX, y: rect.minY, width: corner, height: corner),
                                   CGRect(x: rect.maxX - corner, y: rect.minY, width: corner, height: corner),
                                   CGRect(x: rect.minX, y: rect.maxY - corner, width: corner, height: corner),
                                   CGRect(x: rect.maxX - corner, y: rect.maxY - corner, width: corner, height: corner)]
                    let atCorners = corners.map { difference(ours, theirs, in: $0, threshold: tolerance) }
                    let cornerCount = atCorners.map(\.count).reduce(0, +), cornerMax = atCorners.map(\.max).max() ?? 0
                    print(String(format: "HUD overlay vs Core Animation, %@ %@: %d of %d pixels differ by more than %.4f, "
                                 + "all at the corners: %@ (max %.4f there)", range, name, d.count, d.total, tolerance,
                                 cornerCount == d.count ? "yes" : "no", cornerMax))
                    XCTAssertEqual(d.count, cornerCount, "\(name) \(range): pixels that differ away from the corners")
                    XCTAssertLessThan(cornerMax, hdr ? 0.3 : 0.08, "\(name) \(range): at the corners")
                    // Outside the box nothing changes.
                    let below = CGRect(x: 0, y: rect.maxY + 1, width: CGFloat(base.width), height: CGFloat(base.height) - rect.maxY - 1)
                    XCTAssertEqual(difference(ours, base, in: below, threshold: 0).max, 0, "\(name): pixels outside the box")
                }
            }
        }
    }

    /// Colour glyphs (an emoji in a folder or file name, a star set as ⭐) are drawn in colour, not as white shapes: such
    /// a box holds the text itself, premultiplied in Display P3, where white text alone holds its coverage. SDR: as Core
    /// Animation's text box drew it, the emoji within a level; HDR: the same colours in linear light, which the extended
    /// linear drawable holds (Core Animation's offscreen renderer, the reference in SDR, draws colour glyphs into such a
    /// target otherwise). At scale 1 and 2.
    func testColourGlyphsAreDrawnInColour() throws {
        let line = "🏖 Beach › IMG_0001.jpg  ·  3/12  ·  ⭐⭐⭐"
        for hdr in [false, true] {
            for scale in [1.0, 2.0] as [CGFloat] {
                let range = "\(hdr ? "HDR" : "SDR") @\(Int(scale))x"
                let (r, plain, size) = try frame(hdr: hdr, scale: scale)
                let maxWidth = size.width - 24
                let box = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .line(line), maxWidth: maxWidth, scale: scale), device: device))
                XCTAssertTrue(box.isColor, "\(range): no colour glyphs found")
                XCTAssertEqual(box.texture.pixelFormat, .rgba8Unorm, range)
                let origin = CGPoint(x: 12, y: size.height - 12 - box.size.height)
                r.overlay = [box.overlay(at: origin)]
                let ours = read(try XCTUnwrap(r.renderOffscreen(format: plain.pixelFormat)))
                r.overlay = []
                // The first emoji's cell (after the padding).
                let cell = CGRect(x: (origin.x + 9) * scale, y: (origin.y + 5) * scale, width: 14 * scale,
                                  height: (box.size.height - 10) * scale)
                func coloured(_ f: Frame) -> Int {
                    var n = 0
                    for y in Int(cell.minY)..<Int(cell.maxY) {
                        for x in Int(cell.minX)..<Int(cell.maxX) {
                            let p = f.px[y * f.width + x]
                            if Swift.max(Swift.abs(p.x - p.y), Swift.abs(p.y - p.z), Swift.abs(p.x - p.z)) > 0.15 { n += 1 }
                        }
                    }
                    return n
                }
                XCTAssertGreaterThan(coloured(ours), Int(cell.width * cell.height) / 3, "\(range): the emoji is not in colour")
                if hdr {
                    // Where the emoji covers its pixel wholly, the frame shows its colour in linear light.
                    var texels = [UInt8](repeating: 0, count: box.texture.width * box.texture.height * 4)
                    box.texture.getBytes(&texels, bytesPerRow: box.texture.width * 4,
                                         from: MTLRegionMake2D(0, 0, box.texture.width, box.texture.height), mipmapLevel: 0)
                    func linear(_ v: UInt8) -> Float {
                        let e = Float(v) / 255
                        return e <= 0.04045 ? e / 12.92 : powf((e + 0.055) / 1.055, 2.4)
                    }
                    var opaque = 0, off = 0
                    for y in Int(cell.minY)..<Int(cell.maxY) {
                        for x in Int(cell.minX)..<Int(cell.maxX) {
                            let t = ((y - Int(origin.y * scale)) * box.texture.width + x - Int(origin.x * scale)) * 4
                            guard texels[t + 3] == 255 else { continue }
                            opaque += 1
                            let p = ours.px[y * ours.width + x]
                            let delta = Swift.max(Swift.abs(p.x - linear(texels[t])), Swift.abs(p.y - linear(texels[t + 1])),
                                                  Swift.abs(p.z - linear(texels[t + 2])))
                            if delta > 0.004 { off += 1 }
                        }
                    }
                    print("HUD colour glyphs, \(range): \(off) of the emoji's \(opaque) opaque pixels off its colour in linear light")
                    XCTAssertGreaterThan(opaque, Int(cell.width * cell.height) / 8, range)
                    XCTAssertEqual(off, 0, "\(range): the emoji's colours in linear light")
                    continue
                }
                let reference = textBox(HUDBox.attributed(.line(line)), maxWidth: maxWidth, at: origin, scale: scale)
                XCTAssertEqual(reference.bounds.size, box.size, "\(range): the box's size")
                let theirs = try coreAnimation(over: plain, size: size, scale: scale, layers: [reference])
                let rect = CGRect(x: origin.x * scale, y: origin.y * scale, width: box.size.width * scale,
                                  height: box.size.height * scale).insetBy(dx: -2, dy: -2)
                let all = difference(ours, theirs, in: rect, threshold: 1.01 / 255)
                let inCell = difference(ours, theirs, in: cell, threshold: 1.01 / 255)
                print(String(format: "HUD colour glyphs vs Core Animation, %@: coloured pixels in the emoji's cell %d against %d; "
                             + "%d of %d pixels of the box differ by more than a level, %d of the cell's %d", range,
                             coloured(ours), coloured(theirs), all.count, all.total, inCell.count, inCell.total))
                XCTAssertEqual(inCell.count, 0, "\(range): the emoji's pixels")
                // Elsewhere the rounded corners (as for white text), and at 2x a few edge pixels of the colour glyphs, whose
                // bitmaps Core Animation places a little differently.
                XCTAssertLessThan(all.count, all.total / 100, range)
            }
        }
    }

    /// Right after a scale change a box drawn at the old scale shows scaled to the new one (until its own lands): its text
    /// in its place, nothing drawn outside it.
    func testABoxOfTheScaleBeforeShowsScaled() throws {
        let line = "IMG_0042.HEIC  ·  42/120  ·  ★3+ 12  ·  Zoom 18%"
        let (r, plain, size) = try frame(hdr: false, scale: 1)
        let old = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .line(line), maxWidth: size.width - 24, scale: 2), device: device))
        let new = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .line(line), maxWidth: size.width - 24, scale: 1), device: device))
        XCTAssertEqual(old.size, new.size, "the same box in points")
        let origin = CGPoint(x: 12, y: size.height - 12 - old.size.height)
        let scaled = old.overlay(at: origin, scale: 1)
        XCTAssertEqual(scaled.rect, new.overlay(at: origin).rect)
        XCTAssertEqual(scaled.textScale, 2)
        r.overlay = [scaled]
        let ours = read(try XCTUnwrap(r.renderOffscreen(format: .bgra8Unorm)))
        r.overlay = [new.overlay(at: origin)]
        let own = read(try XCTUnwrap(r.renderOffscreen(format: .bgra8Unorm)))
        r.overlay = []
        let base = read(plain)
        let rect = scaled.rect
        let inside = CGRect(x: rect.minX + 9, y: rect.minY + 5, width: rect.width - 18, height: rect.height - 10)
        func text(_ f: Frame) -> Int { difference(f, base, in: inside, threshold: 0.5).count }
        XCTAssertGreaterThan(text(ours), text(own) / 2, "the text of the box of the scale before")
        XCTAssertLessThan(difference(ours, own, in: rect, threshold: 0.5).count, text(own), "another text than the line's")
        let below = CGRect(x: 0, y: rect.maxY + 1, width: CGFloat(base.width), height: CGFloat(base.height) - rect.maxY - 1)
        XCTAssertEqual(difference(ours, base, in: below, threshold: 0).max, 0, "pixels outside the box")
    }

    /// A line too long for the room it has is cut with an ellipsis: what fits is the uncut line's, pixel for pixel. (The
    /// `CATextLayer` of before drew nothing at all when it had to cut its line: it needs about 8 points more height
    /// than the line's to draw a truncated one, and its box had the line's height.)
    func testALineTooLongIsCutWithAnEllipsis() throws {
        let line = String(repeating: "IMG_0042.HEIC  ·  42/120  ·  ", count: 4)
        for scale in [1.0, 2.0] as [CGFloat] {
            let (r, plain, size) = try frame(hdr: false, scale: scale)
            let whole = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .line(line), maxWidth: 10_000, scale: scale), device: device))
            let cut = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .line(line), maxWidth: 300, scale: scale), device: device))
            XCTAssertGreaterThan(cut.textWidth, cut.limit, "cut")
            XCTAssertEqual(cut.size.width, 300, "as wide as it may be")
            XCTAssertEqual(cut.size.height, whole.size.height)
            let origin = CGPoint(x: 12, y: size.height - 12 - cut.size.height)
            r.overlay = [cut.overlay(at: origin)]
            let ours = read(try XCTUnwrap(r.renderOffscreen(format: .bgra8Unorm)))
            r.overlay = [whole.overlay(at: origin)]
            let uncut = read(try XCTUnwrap(r.renderOffscreen(format: .bgra8Unorm)))
            r.overlay = []
            // The first 200 points (well before the ellipsis) are the same; the ellipsis is drawn after them.
            let kept = CGRect(x: (origin.x + 9) * scale, y: origin.y * scale, width: 200 * scale, height: cut.size.height * scale)
            XCTAssertEqual(difference(ours, uncut, in: kept, threshold: 0).max, 0, "the kept text @\(Int(scale))x")
            let tail = CGRect(x: (origin.x + 300 - 9 - 20) * scale, y: (origin.y + 5) * scale, width: 18 * scale,
                              height: (cut.size.height - 10) * scale)
            let base = read(plain)
            XCTAssertGreaterThan(difference(ours, base, in: tail, threshold: 0.3).count, 0, "the ellipsis @\(Int(scale))x")
            let reference = textBox(HUDBox.attributed(.line(line)), maxWidth: 300, at: origin, scale: scale)
            XCTAssertEqual(reference.bounds.size, cut.size, "the box's size, as before")
        }
    }

    /// The HUD draws its boxes on a queue of its own: the same bytes as on the main thread (the details with a text
    /// layer made and drawn there, never committed).
    func testBoxesDrawnOffTheMainThreadAreTheSame() throws {
        let keys = [HUDBoxKey(text: .line("IMG_0042.HEIC  ·  42/120  ·  ★3+ 12  ·  Zoom 18%"), maxWidth: 600, scale: 2),
                    HUDBoxKey(text: .details([.init(label: "Camera", value: "X100V"), .init(label: "Lens", value: "23 mm")]),
                              maxWidth: 560, scale: 2)]
        func bytes(_ box: HUDBox) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: box.texture.width * box.texture.height)
            box.texture.getBytes(&out, bytesPerRow: box.texture.width, from: MTLRegionMake2D(0, 0, box.texture.width, box.texture.height),
                                 mipmapLevel: 0)
            return out
        }
        for key in keys {
            let main = try XCTUnwrap(HUDBox.draw(key, device: device))
            var drawn: HUDBox?
            let done = expectation(description: "drawn")
            let device = self.device!
            DispatchQueue.global(qos: .userInitiated).async {
                drawn = HUDBox.draw(key, device: device)
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            let other = try XCTUnwrap(drawn)
            XCTAssertEqual(other.size, main.size)
            XCTAssertEqual(bytes(other), bytes(main), "\(key.text)")
            XCTAssertGreaterThan(bytes(main).filter { $0 > 200 }.count, 50, "text drawn")
        }
    }

    /// A renderer showing a photo at `scale` in a 640×400-point view, and its frame (SDR: the drawable's 8-bit format;
    /// HDR: half floats).
    private func frame(hdr: Bool, scale: CGFloat) throws -> (Renderer, MTLTexture, CGSize) {
        let size = CGSize(width: 640, height: 400)
        let r = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        r.setViewSize(size, backingScale: scale)
        r.setImage(photo(1200, 800, hdr: hdr), key: "photo")
        XCTAssertTrue(spin { r.isPyramidComplete(for: r.image!) })
        return (r, try XCTUnwrap(r.renderOffscreen(format: hdr ? .rgba16Float : .bgra8Unorm)), size)
    }

    private func spin(_ seconds: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return condition()
    }
}
