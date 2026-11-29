import AppKit
import CoreText
import Metal
import PeekabooRender
import QuartzCore

/// What a box of the HUD's info overlay shows (the info line, or full mode's details) and how it is laid out: the
/// widest it may be (points) and the backing scale.
struct HUDBoxKey: Hashable {
    enum Text: Hashable {
        case line(String)
        case details([HUDContent.Row])
    }

    let text: Text
    let maxWidth: CGFloat
    let scale: CGFloat
}

/// A box of the info overlay, drawn: its size in points and, in a texture of its size in pixels, the coverage of its
/// white text (colour alpha included, one byte per pixel), or with colour glyphs (an emoji in a name) the text itself,
/// premultiplied RGBA in Display P3. The frame composites it over a translucent black rounded box
/// (`Renderer.OverlayBox`).
final class HUDBox {
    let key: HUDBoxKey
    let size: CGSize
    let texture: MTLTexture
    /// The text's own width (points, as measured) and the widest the text could be at `key.maxWidth`: a box that fits
    /// is the same box at every width it fits in.
    let textWidth: CGFloat
    let limit: CGFloat
    /// `texture` holds colour (`hasColorGlyphs`), not coverage.
    let isColor: Bool

    init(key: HUDBoxKey, size: CGSize, texture: MTLTexture, textWidth: CGFloat, limit: CGFloat, isColor: Bool = false) {
        self.key = key
        self.size = size
        self.texture = texture
        self.textWidth = textWidth
        self.limit = limit
        self.isColor = isColor
    }

    /// This box is what `key` (the same text and scale) draws: a line that fits both widths, or one cut at the same
    /// width (the details, which may wrap, at the same width only).
    func fits(_ key: HUDBoxKey) -> Bool {
        guard key.text == self.key.text, key.scale == self.key.scale else { return false }
        let other = Self.limit(maxWidth: key.maxWidth)
        if case .details = key.text { return other == limit }
        return textWidth <= limit ? textWidth <= other : other == limit
    }

    /// The widest the text may be in a box at most `maxWidth` wide, inset by `paddingWidth` on each side.
    static func limit(maxWidth: CGFloat, paddingWidth: CGFloat = padding.width) -> CGFloat {
        max(maxWidth - 2 * paddingWidth, 40)
    }

    /// The box at `origin` (points, top-left), for a frame at backing scale `scale` (default: the box's own; another
    /// right after a scale change, the box then scaled until the one drawn for it lands).
    func overlay(at origin: CGPoint, scale: CGFloat? = nil) -> Renderer.OverlayBox {
        let s = scale ?? key.scale
        return Renderer.OverlayBox(text: texture, rect: CGRect(x: origin.x * s, y: origin.y * s, width: size.width * s,
                                                               height: size.height * s),
                                   cornerRadius: Self.cornerRadius * s, boxAlpha: Self.boxAlpha, isColor: isColor,
                                   textScale: Float(key.scale / s))
    }

    // MARK: Drawing (any thread)

    /// The box's geometry and look, as the Core Animation box it replaces had them: the text inset by `padding`, at most
    /// `maxWidth` wide, a black box of 0.55 opacity with 6-point corners.
    static let padding = CGSize(width: 9, height: 5)
    static let cornerRadius: CGFloat = 6
    static let boxAlpha: Float = 0.55
    static let lineFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    static let detailFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let detailLabelFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    static func attributed(_ text: HUDBoxKey.Text) -> NSAttributedString {
        switch text {
        case .line(let line):
            return NSAttributedString(string: line, attributes: [.font: lineFont, .foregroundColor: NSColor.white])
        case .details(let rows):
            let width = rows.map(\.label.count).max() ?? 0
            let text = NSMutableAttributedString()
            for (i, row) in rows.enumerated() {
                let label = row.label.padding(toLength: width + 2, withPad: " ", startingAt: 0)
                text.append(NSAttributedString(string: label, attributes: [
                    .font: detailLabelFont, .foregroundColor: NSColor(white: 1, alpha: 0.62),
                ]))
                text.append(NSAttributedString(string: row.value + (i + 1 < rows.count ? "\n" : ""), attributes: [
                    .font: detailFont, .foregroundColor: NSColor.white,
                ]))
            }
            return text
        }
    }

    /// The text's frame in a text box (points): its size as measured (one CTLine for a single line, else TextKit's
    /// bounding rect), at most `maxWidth` minus the padding (`paddingWidth` on each side), and its own width. The HUD's
    /// boxes and `TextBox` (the badge, the toast, the message) measure alike.
    static func textSize(_ string: NSAttributedString, maxWidth: CGFloat,
                         paddingWidth: CGFloat = padding.width) -> (size: CGSize, width: CGFloat, singleLine: Bool) {
        let singleLine = !string.string.contains("\n")
        let measured = measure(string, line: singleLine ? CTLineCreateWithAttributedString(string) : nil,
                               limit: limit(maxWidth: maxWidth, paddingWidth: paddingWidth))
        return (measured.size, measured.width, singleLine)
    }

    /// `textSize` of `string` with `line`, its CTLine when it is a single line (nil: several lines).
    private static func measure(_ string: NSAttributedString, line: CTLine?, limit: CGFloat) -> (size: CGSize, width: CGFloat) {
        let measured: CGSize
        if let line {
            // One CTLine is ~10x cheaper than a TextKit bounding rect.
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            measured = CGSize(width: width, height: ascent + descent + leading)
        } else {
            measured = string.boundingRect(with: CGSize(width: limit, height: 10_000),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        }
        let width = ceil(measured.width) + 2
        return (CGSize(width: min(width, limit), height: ceil(measured.height) + 1), width)
    }

    /// `line` (typeset) has glyphs of a colour font: Apple Color Emoji for an emoji in a file or folder name, or a star
    /// set as ⭐. CoreText draws them as colour bitmaps, which white text's coverage cannot hold.
    static func hasColorGlyphs(_ line: CTLine) -> Bool {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return false }
        return runs.contains { run in
            guard let value = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { return false }
            return CTFontGetSymbolicTraits(value as! CTFont).contains(.traitColorGlyphs)
        }
    }

    /// Draw `key` (off the main thread): the text as a `CATextLayer` of the text's frame drew it (top-aligned; a single
    /// line truncated at the end, several wrapped), into a premultiplied RGBA bitmap like that layer's backing store,
    /// whose coverage becomes the texture; with colour glyphs, the bitmap itself (in Display P3, the SDR drawable's).
    static func draw(_ key: HUDBoxKey, device: MTLDevice) -> HUDBox? {
        let string = attributed(key.text)
        let singleLine = !string.string.contains("\n")
        // Typeset once: measured, looked at for colour glyphs, drawn (a single line).
        let typeset = CTLineCreateWithAttributedString(string)
        let (text, textWidth) = measure(string, line: singleLine ? typeset : nil, limit: limit(maxWidth: key.maxWidth))
        let color = hasColorGlyphs(typeset)
        let size = CGSize(width: text.width + 2 * padding.width, height: text.height + 2 * padding.height)
        let scale = key.scale
        let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, width <= 16384, height <= 16384,
              let space = CGColorSpace(name: color ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        // As a transparent text layer draws: no font smoothing (it would thicken the glyphs), glyph positions not
        // quantised (`CALayer.allowsFontSubpixelQuantization` is off).
        context.setShouldSmoothFonts(false)
        context.setAllowsFontSmoothing(false)
        context.setAllowsFontSubpixelQuantization(false)
        context.setShouldSubpixelQuantizeFonts(false)
        context.scaleBy(x: scale, y: scale)
        // The text's frame, inset by the padding from the box's top-left corner (the bitmap's y goes up).
        context.translateBy(x: padding.width, y: size.height - padding.height - text.height)
        context.textMatrix = .identity
        drawText(string, line: singleLine ? typeset : nil, in: CGRect(origin: .zero, size: text), context: context)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color ? .rgba8Unorm : .r8Unorm,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let region = MTLRegionMake2D(0, 0, width, height)
        if color {
            texture.replace(region: region, mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        } else {
            // The coverage: the alpha of each pixel (white text: every channel is its alpha).
            let pixels = data.assumingMemoryBound(to: UInt8.self)
            var coverage = [UInt8](repeating: 0, count: width * height)
            coverage.withUnsafeMutableBufferPointer { out in
                for i in 0..<(width * height) { out[i] = pixels[i * 4 + 3] }
            }
            texture.replace(region: region, mipmapLevel: 0, withBytes: coverage, bytesPerRow: width)
        }
        return HUDBox(key: key, size: size, texture: texture, textWidth: textWidth, limit: limit(maxWidth: key.maxWidth),
                      isColor: color)
    }

    /// The text in `frame` (y up), top-aligned as the text layer of before drew it: a single line (`line`) with CoreText
    /// (the same pixels; cut with an ellipsis where it does not fit, which that layer drew as nothing at all, needing
    /// more height than the line's for it), several lines (`line` nil) by such a layer itself (its line placement is its
    /// own).
    private static func drawText(_ string: NSAttributedString, line typeset: CTLine?, in frame: CGRect, context: CGContext) {
        guard var line = typeset else {
            // A detached layer, drawn here and never committed (the explicit transaction keeps this thread from leaving
            // an implicit one open).
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let layer = CATextLayer()
            layer.contentsScale = context.ctm.a
            layer.isWrapped = true
            layer.truncationMode = .end
            layer.alignmentMode = .left
            layer.string = string
            layer.bounds = CGRect(origin: .zero, size: frame.size)
            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.minY)
            layer.render(in: context)
            context.restoreGState()
            CATransaction.commit()
            return
        }
        if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(frame.width) {
            let attributes = string.length > 0 ? string.attributes(at: string.length - 1, effectiveRange: nil) : [:]
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
            if let truncated = CTLineCreateTruncatedLine(line, Double(frame.width), .end, token) { line = truncated }
        }
        var ascent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, nil, nil)
        context.textPosition = CGPoint(x: frame.minX, y: frame.maxY - ascent)
        CTLineDraw(line, context)
    }
}
