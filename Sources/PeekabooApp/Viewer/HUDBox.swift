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
/// white text (colour alpha included, one byte per pixel). The frame composites it over a translucent black rounded box
/// (`Renderer.OverlayBox`).
final class HUDBox {
    let key: HUDBoxKey
    let size: CGSize
    let texture: MTLTexture
    /// The text's own width (points, as measured) and the widest the text could be at `key.maxWidth`: a box that fits
    /// is the same box at every width it fits in.
    let textWidth: CGFloat
    let limit: CGFloat

    init(key: HUDBoxKey, size: CGSize, texture: MTLTexture, textWidth: CGFloat, limit: CGFloat) {
        self.key = key
        self.size = size
        self.texture = texture
        self.textWidth = textWidth
        self.limit = limit
    }

    /// This box is what `key` (the same text and scale) draws: a line that fits both widths, or one cut at the same
    /// width (the details, which may wrap, at the same width only).
    func fits(_ key: HUDBoxKey) -> Bool {
        guard key.text == self.key.text, key.scale == self.key.scale else { return false }
        let other = Self.limit(maxWidth: key.maxWidth)
        if case .details = key.text { return other == limit }
        return textWidth <= limit ? textWidth <= other : other == limit
    }

    /// The widest the text may be in a box at most `maxWidth` wide.
    static func limit(maxWidth: CGFloat) -> CGFloat { max(maxWidth - 2 * padding.width, 40) }

    /// The box at `origin` (points, top-left), for the frame.
    func overlay(at origin: CGPoint) -> Renderer.OverlayBox {
        let s = key.scale
        return Renderer.OverlayBox(text: texture, rect: CGRect(x: origin.x * s, y: origin.y * s, width: size.width * s,
                                                               height: size.height * s),
                                   cornerRadius: Self.cornerRadius * s, boxAlpha: Self.boxAlpha)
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

    /// The text's frame in the box (points): its size as the text box measured it (one CTLine for a single line, else
    /// TextKit's bounding rect), at most `maxWidth` minus the padding; and its own width.
    static func textSize(_ string: NSAttributedString, maxWidth: CGFloat) -> (size: CGSize, width: CGFloat, singleLine: Bool) {
        let limit = limit(maxWidth: maxWidth)
        let measured: CGSize
        let singleLine = !string.string.contains("\n")
        if singleLine {
            let line = CTLineCreateWithAttributedString(string)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            measured = CGSize(width: width, height: ascent + descent + leading)
        } else {
            measured = string.boundingRect(with: CGSize(width: limit, height: 10_000),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        }
        let width = ceil(measured.width) + 2
        return (CGSize(width: min(width, limit), height: ceil(measured.height) + 1), width, singleLine)
    }

    /// Draw `key` (off the main thread): the text as a `CATextLayer` of the text's frame drew it (top-aligned; a single
    /// line truncated at the end, several wrapped), into a premultiplied RGBA bitmap like that layer's backing store,
    /// whose coverage becomes the texture.
    static func draw(_ key: HUDBoxKey, device: MTLDevice) -> HUDBox? {
        let string = attributed(key.text)
        let (text, textWidth, singleLine) = textSize(string, maxWidth: key.maxWidth)
        let size = CGSize(width: text.width + 2 * padding.width, height: text.height + 2 * padding.height)
        let scale = key.scale
        let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, width <= 16384, height <= 16384,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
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
        drawText(string, in: CGRect(origin: .zero, size: text), singleLine: singleLine, context: context)
        // The coverage: the alpha of each pixel (white text: every channel is its alpha).
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var coverage = [UInt8](repeating: 0, count: width * height)
        coverage.withUnsafeMutableBufferPointer { out in
            for i in 0..<(width * height) { out[i] = pixels[i * 4 + 3] }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: coverage, bytesPerRow: width)
        return HUDBox(key: key, size: size, texture: texture, textWidth: textWidth, limit: limit(maxWidth: key.maxWidth))
    }

    /// The text in `frame` (y up), top-aligned as the text layer of before drew it: a single line with CoreText (the
    /// same pixels; cut with an ellipsis where it does not fit, which that layer drew as nothing at all, needing more
    /// height than the line's for it), several lines by such a layer itself (its line placement is its own).
    private static func drawText(_ string: NSAttributedString, in frame: CGRect, singleLine: Bool, context: CGContext) {
        guard singleLine else {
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
        var line = CTLineCreateWithAttributedString(string)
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
