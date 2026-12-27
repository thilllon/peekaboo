import AppKit
import CoreText
import Metal
import PeekabooRender
import QuartzCore

/// The size of the HUD's text, `[hud] font_size` (#128), and what follows it in proportion: every font, the padding and
/// the corners of its boxes. The proportions are those of the design at 12 points, which is drawn exactly as designed.
struct HUDStyle: Hashable {
    /// Points of the info line.
    var fontSize: CGFloat = 12

    /// `points` of the design at this size.
    func scaled(_ points: CGFloat) -> CGFloat { points * fontSize / 12 }
    /// The same in whole points, for what sets a box's place or size: its edges stay on pixels.
    func whole(_ points: CGFloat) -> CGFloat { scaled(points).rounded() }

    var padding: CGSize { padding(HUDBox.padding) }
    func padding(_ design: CGSize) -> CGSize { CGSize(width: whole(design.width), height: whole(design.height)) }
    var lineFont: NSFont { .monospacedDigitSystemFont(ofSize: fontSize, weight: .medium) }
    var detailFont: NSFont { .monospacedSystemFont(ofSize: scaled(11), weight: .regular) }
    var detailLabelFont: NSFont { .monospacedSystemFont(ofSize: scaled(11), weight: .semibold) }
    var helpKeyFont: NSFont { .monospacedSystemFont(ofSize: scaled(11.5), weight: .medium) }
    var helpTitleFont: NSFont { .systemFont(ofSize: scaled(12), weight: .regular) }
    var helpHeadFont: NSFont { .systemFont(ofSize: scaled(12.5), weight: .bold) }

    /// Text smaller than this is no use to anyone: what does not fit even so is cut.
    static let smallest: CGFloat = 6
    /// The largest `[hud] font_size` there is.
    static let largest: CGFloat = 36

    /// The next smaller size to try for a text too large for its place: whole and half points whatever the setting, so that
    /// two settings that are both too large for a place end at the same size. nil at the smallest.
    var smaller: HUDStyle? {
        fontSize > Self.smallest ? HUDStyle(fontSize: max(((fontSize * 2).rounded(.up) - 1) / 2, Self.smallest)) : nil
    }
}

/// What a box of the HUD's info overlay shows (the info line, or full mode's details) and how it is laid out: the
/// widest and the tallest it may be (points), the backing scale and the text's size. Text too tall is drawn smaller.
struct HUDBoxKey: Hashable {
    enum Text: Hashable {
        case line(String)
        case details([HUDContent.Row])
    }

    let text: Text
    let maxWidth: CGFloat
    var maxHeight = CGFloat.infinity
    let scale: CGFloat
    var style = HUDStyle()
}

/// A box of the info overlay, drawn: its size in points and, in a texture of its size in pixels, the coverage of its
/// white text (colour alpha included, one byte per pixel), or with colour glyphs (an emoji in a name) the text itself,
/// premultiplied RGBA in Display P3. The frame composites it over a translucent black rounded box
/// (`Renderer.OverlayBox`).
final class HUDBox {
    let key: HUDBoxKey
    let size: CGSize
    let texture: MTLTexture
    /// The text's own width (points, as measured): a box that fits is the same box at every width it fits in.
    let textWidth: CGFloat
    /// The widest the text could be at `key.maxWidth`.
    var limit: CGFloat { Self.limit(maxWidth: key.maxWidth, paddingWidth: key.style.padding.width) }
    /// The size it is drawn at: the key's, or a smaller one that fits `key.maxHeight`.
    let style: HUDStyle
    /// `texture` holds colour (`hasColorGlyphs`), not coverage.
    let isColor: Bool

    private init(key: HUDBoxKey, size: CGSize, texture: MTLTexture, textWidth: CGFloat, style: HUDStyle, isColor: Bool) {
        self.key = key
        self.size = size
        self.texture = texture
        self.textWidth = textWidth
        self.style = style
        self.isColor = isColor
    }

    /// This box is what `key` (the same text, scale and text size) draws: a line that fits both widths, or one cut at
    /// the same width (the details, which may wrap, at the same width only), and as tall as both let it be, or drawn
    /// smaller for the same height.
    func fits(_ key: HUDBoxKey) -> Bool {
        guard key.text == self.key.text, key.scale == self.key.scale, key.style == self.key.style,
              key.maxHeight == self.key.maxHeight || style == key.style && size.height <= key.maxHeight else { return false }
        let limit = limit, other = Self.limit(maxWidth: key.maxWidth, paddingWidth: key.style.padding.width)
        if case .details = key.text { return other == limit }
        return textWidth <= limit ? textWidth <= other : other == limit
    }

    /// The widest the text may be in a box at most `maxWidth` wide, inset by `paddingWidth` on each side.
    static func limit(maxWidth: CGFloat, paddingWidth: CGFloat) -> CGFloat {
        max(maxWidth - 2 * paddingWidth, 40)
    }

    /// The box at `origin` (points, top-left), for a frame at backing scale `scale` (default: the box's own; another
    /// right after a scale change, the box then scaled until the one drawn for it lands).
    func overlay(at origin: CGPoint, scale: CGFloat? = nil) -> Renderer.OverlayBox {
        let s = scale ?? key.scale
        return Renderer.OverlayBox(text: texture, rect: CGRect(x: origin.x * s, y: origin.y * s, width: size.width * s,
                                                               height: size.height * s),
                                   cornerRadius: style.scaled(Self.cornerRadius) * s, boxAlpha: Self.boxAlpha, isColor: isColor,
                                   textScale: Float(key.scale / s))
    }

    // MARK: Drawing (any thread)

    /// The box's geometry and look at 12 points (`HUDStyle`), as the Core Animation box it replaces had them: the text
    /// inset by `padding`, at most `maxWidth` wide, a black box of 0.55 opacity with 6-point corners.
    static let padding = CGSize(width: 9, height: 5)
    static let cornerRadius: CGFloat = 6
    static let boxAlpha: Float = 0.55

    static func attributed(_ text: HUDBoxKey.Text, style: HUDStyle = HUDStyle()) -> NSAttributedString {
        switch text {
        case .line(let line):
            return NSAttributedString(string: line, attributes: [.font: style.lineFont, .foregroundColor: NSColor.white])
        case .details(let rows):
            let detailFont = style.detailFont, detailLabelFont = style.detailLabelFont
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

    /// The text's frame in a text box (points): its size as measured (one CTLine for a single line, else what its lines
    /// take, `measure`), at most `maxWidth` minus the padding (`paddingWidth` on each side). `TextBox` (the badge, the toast,
    /// the message) measures as the HUD's boxes do, but for a single line too long for it, which wraps. `text`: what a text
    /// layer of that size draws, `string` with the line breaks it was measured with.
    static func textSize(_ string: NSAttributedString, maxWidth: CGFloat, paddingWidth: CGFloat)
        -> (size: CGSize, singleLine: Bool, text: NSAttributedString) {
        let limit = limit(maxWidth: maxWidth, paddingWidth: paddingWidth)
        if !string.string.contains("\n") {
            let measured = measure(string, line: CTLineCreateWithAttributedString(string), limit: limit)
            if measured.width <= limit { return (measured.size, true, string) }
        }
        let measured = measure(string, line: nil, limit: limit)
        return (measured.size, false, measured.text)
    }

    /// `textSize` of `string` with `line`, its CTLine when it is a single line (nil: several lines).
    private static func measure(_ string: NSAttributedString, line: CTLine?, limit: CGFloat)
        -> (size: CGSize, width: CGFloat, text: NSAttributedString) {
        if let line {
            // One CTLine is ~10x cheaper than a TextKit bounding rect.
            let (width, height) = lineSize(line)
            return (CGSize(width: min(ceil(width) + 2, limit), height: ceil(height) + 1), ceil(width) + 2, string)
        }
        var measured = string.boundingRect(with: CGSize(width: limit, height: 10_000),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        // TextKit's lines are whole points apart; those of a text layer, which draws them, are as tall as the fonts that
        // draw them say, a fallback font's (Hangul, an emoji) taller than the text's own: most often that is more, and the
        // last line would be cut or left out.
        let (text, lines) = broken(string, width: limit)
        if lines.height.rounded(.up) > measured.height.rounded(.up) { measured.height = lines.height.rounded(.up) + 1 }
        measured.width = max(min(ceil(measured.width) + 2, limit), ceil(lines.width) + 2)
        return (CGSize(width: measured.width, height: ceil(measured.height) + 1), measured.width, text)
    }

    /// `line`'s width, and its height as a text layer sets it.
    static func lineSize(_ line: CTLine) -> (width: CGFloat, height: CGFloat) {
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (width, ascent + descent + leading)
    }

    /// `string` broken into lines of at most `width`, and what they take in a text layer. The breaks are put into the text:
    /// left to itself a text layer breaks some lines earlier than CoreText does (a word cut in two is wider than it was in
    /// one piece, by its kerning), and so may need a line more than was measured.
    private static func broken(_ string: NSAttributedString, width: CGFloat) -> (text: NSAttributedString, size: CGSize) {
        let typesetter = CTTypesetterCreateWithAttributedString(string), plain = string.string as NSString
        let text = NSMutableAttributedString()
        var size = CGSize.zero, start = 0
        while start < string.length {
            let part = string.attributedSubstring(from: NSRange(
                location: start, length: max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width - 1)), 1)))
            start += part.length
            text.append(part)
            let line = CTLineCreateWithAttributedString(part), (width, height) = lineSize(line)
            size.width = max(size.width, width - CTLineGetTrailingWhitespaceWidth(line))
            size.height += height
            guard start < string.length else { break }
            size.height += (part.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
            // (Not after a break of the text's own, the line separators a file's name may hold included.)
            if ![10, 13, 0x85, 0x2028, 0x2029].contains(plain.character(at: start - 1)) {
                text.append(NSAttributedString(string: "\n", attributes: string.attributes(at: start - 1, effectiveRange: nil)))
            }
        }
        return (text, size)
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
    /// whose coverage becomes the texture; with colour glyphs, the bitmap itself (in Display P3, the SDR drawable's). Text
    /// taller than `key.maxHeight` is drawn at the largest size that fits it.
    static func draw(_ key: HUDBoxKey, style: HUDStyle? = nil, device: MTLDevice) -> HUDBox? {
        let style = style ?? key.style
        let padding = style.padding
        let limit = limit(maxWidth: key.maxWidth, paddingWidth: padding.width)
        let string = attributed(key.text, style: style)
        let singleLine = !string.string.contains("\n")
        // Typeset once: measured, looked at for colour glyphs, drawn (a single line).
        let typeset = CTLineCreateWithAttributedString(string)
        let (text, textWidth, broken) = measure(string, line: singleLine ? typeset : nil, limit: limit)
        let size = CGSize(width: text.width + 2 * padding.width, height: text.height + 2 * padding.height)
        if size.height > key.maxHeight, let smaller = style.smaller { return draw(key, style: smaller, device: device) }
        let color = hasColorGlyphs(typeset)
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
        drawText(broken, line: singleLine ? typeset : nil, in: CGRect(origin: .zero, size: text), context: context)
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
        return HUDBox(key: key, size: size, texture: texture, textWidth: textWidth, style: style, isColor: color)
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
