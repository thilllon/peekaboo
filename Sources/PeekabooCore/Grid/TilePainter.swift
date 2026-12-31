import CoreGraphics
import CoreText
import Foundation
import IOSurface

/// Where things are in a cell of the thumbnail grid or of the filmstrip: points, y down, from the cell's top left corner.
public struct TileStyle: Equatable, Sendable {
    public let cell: CGSize
    /// The picture is in the middle of it.
    public let box: CGRect
    /// The line below: the name from the left, the marks from the right.
    public let caption: CGRect
    public let showsName: Bool
    /// The size of the letters and the marks, 1 as designed.
    public let text: CGFloat

    /// The grid's square cells. `text` follows `[hud] font_size` (#128), as far as the caption then takes a quarter of the
    /// cell: the picture keeps the rest.
    public static func grid(side: CGFloat, text: CGFloat = 1) -> TileStyle {
        let text = min(text, max(1, side / 80)), caption = (20 * text).rounded()
        let width = max(0, side - 12), height = max(0, side - 12 - caption)
        return TileStyle(cell: CGSize(width: side, height: side), box: CGRect(x: 6, y: 6, width: width, height: height),
                         caption: CGRect(x: 6, y: 6 + height, width: width, height: caption), showsName: true, text: text)
    }

    /// The filmstrip's.
    public static let strip = TileStyle(
        cell: CGSize(width: 96, height: 84), box: CGRect(x: 3, y: 4, width: 90, height: 60),
        caption: CGRect(x: 3, y: 67, width: 90, height: 14), showsName: false, text: 1)

    /// Where a picture of `pixels` is in the cell at `cell`: as large as the box holds, so that a small preview is where
    /// the sharp picture will be. Without a size, while there is no picture, it is a box of 3:2, as most photos are.
    public func picture(_ pixels: CGSize, in cell: CGRect) -> CGRect {
        let shape = pixels.width > 0 && pixels.height > 0 ? pixels : CGSize(width: 3, height: 2)
        let fit = min(box.width / shape.width, box.height / shape.height)
        let size = CGSize(width: shape.width * fit, height: shape.height * fit)
        return CGRect(x: cell.minX + box.midX - size.width / 2, y: cell.minY + box.midY - size.height / 2,
                      width: size.width, height: size.height)
    }
}

/// What a cell shows of its photo.
public struct TileCell: Equatable, Sendable {
    public enum Badge: Sendable { case none, raw, rawAndJPEG }

    /// The photo's number in its burst, from 1, of `count`. Shown for two or more.
    public struct Burst: Equatable, Sendable {
        public var number: Int, count: Int

        public init(number: Int, count: Int) {
            self.number = number
            self.count = count
        }

        /// Of the photo at `position` of the set `bursts` were made for; nil for one in no burst, or alone in its own.
        public init?(_ position: Int, in bursts: Bursts) {
            guard position < bursts.fileCount else { return nil }
            let place = bursts.number(of: position)
            guard place.count > 1 else { return nil }
            self.init(number: place.number, count: place.count)
        }
    }

    public var name: String
    /// Copied if it is as its place is: of its size in pixels (`TileStyle.picture` times the scale, rounded), Display P3 and
    /// BGRA. The whole cell takes four times as long with another size or byte order, and ten times in sRGB.
    /// nil: none yet, or none at all (`isUnreadable`).
    public var picture: CGImage?
    public var isUnreadable: Bool
    public var badge: Badge
    public var marks: CullMarks
    public var burst: Burst?
    public var isSelected: Bool

    public init(name: String, picture: CGImage? = nil, isUnreadable: Bool = false, badge: Badge = .none,
                marks: CullMarks = CullMarks(), burst: Burst? = nil, isSelected: Bool = false) {
        self.name = name
        self.picture = picture
        self.isUnreadable = isUnreadable
        self.badge = badge
        self.marks = marks
        self.burst = burst
        self.isSelected = isSelected
    }

    /// Whether painting one over the other would change nothing. A picture is the same only if it is the same object: its
    /// pixels are not looked at.
    public static func == (a: TileCell, b: TileCell) -> Bool {
        a.picture === b.picture && a.isSelected == b.isSelected && a.marks == b.marks && a.burst == b.burst
            && a.badge == b.badge && a.isUnreadable == b.isUnreadable && a.name == b.name
    }
}

/// Paints the cells of a tile, one row of them, into the surface a layer shows (#115).
///
/// One painter serves every tile, on as many threads at a time as there are. What the paintings share never changes: the
/// marks' pixels, colours and their space, which Core Graphics declares `Sendable`, and fonts, which Core Text allows on
/// several threads at a time. It does not allow that for a line of text, so each painting makes its own lines, as it
/// makes its own context.
public final class TilePainter: Sendable {
    private let style: TileStyle
    private let scale: CGFloat
    /// Pixels a point of the letters and the marks.
    private let unit: CGFloat
    /// The marks, drawn once.
    private let flag: Mark, cross: Mark
    /// One star to five.
    private let stars: [Mark]
    /// In the Finder's order.
    private let dots: [(label: ColorLabels, mark: Mark)]

    /// `scale`: pixels a point, the screen's.
    public init(style: TileStyle, scale: CGFloat) {
        let scale = max(1, scale), unit = scale * style.text
        self.style = style
        self.scale = scale
        self.unit = unit

        /// A mark of so many points.
        func mark(_ width: CGFloat, _ height: CGFloat, _ color: CGColor, _ draw: (CGContext) -> Void) -> Mark {
            let columns = Int((width * unit).rounded(.up)), rows = Int((height * unit).rounded(.up))
            var pixels = [UInt32](repeating: 0, count: columns * rows)
            pixels.withUnsafeMutableBytes { bytes in
                let context = CGContext(
                    data: bytes.baseAddress, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4,
                    space: Self.displayP3,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                context.scaleBy(x: unit, y: unit)
                context.setFillColor(color)
                context.setStrokeColor(color)
                draw(context)
            }
            return Mark(width: columns, height: rows, pixels: pixels)
        }
        // The ⚑, ✗ and ★ of the image list and the HUD, as shapes: to find a font with the first takes Core Text 6 ms.
        flag = mark(7, 9, CGColor(red: 1, green: 0.84, blue: 0.45, alpha: 1)) { context in
            context.addRect(CGRect(x: 0, y: 0, width: 1, height: 9))
            context.addLines(between: [(1, 9), (7, 9), (5.5, 6.5), (7, 4), (1, 4)].map { CGPoint(x: $0.0, y: $0.1) })
            context.fillPath()
        }
        cross = mark(8, 8, Self.text) { context in
            context.setLineWidth(1.75)
            context.setLineCap(.round)
            context.strokeLineSegments(between: [(1, 1), (7, 7), (1, 7), (7, 1)].map { CGPoint(x: $0.0, y: $0.1) })
        }
        stars = (1...5).map { count in
            mark(CGFloat(count) * 10 - 1, 9, Self.text) { context in
                for star in 0..<count {
                    context.addLines(between: (0..<10).map { corner in
                        let angle = CGFloat(corner) * .pi / 5, radius: CGFloat = corner % 2 == 0 ? 4.7 : 2.2
                        return CGPoint(x: CGFloat(star) * 10 + 4.5 + radius * sin(angle), y: 4.1 + radius * cos(angle))
                    })
                }
                context.fillPath()
            }
        }
        dots = ColorLabels.paint.map { label, color in
            (label, mark(8, 8, color) { $0.fillEllipse(in: CGRect(x: 0, y: 0, width: 8, height: 8)) })
        }
    }

    /// A surface for a tile of so many pixels (`TileLayout.frame(ofTile:)`): BGRA, and tagged as Display P3, without
    /// which Core Animation would take the numbers for the screen's own. nil without a size or without memory.
    public static func surface(width: Int, height: Int) -> IOSurface? {
        guard width > 0, height > 0, let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: 0x4247_5241 as UInt32,  // 'BGRA'
        ]) else { return nil }
        surface.setAttachment(CGColorSpace.displayP3, forKey: kIOSurfaceColorSpace as String)
        return surface
    }

    /// Paints `cells` side by side, the first one at the left, and the ground behind and after them. On any thread; the
    /// surface must not be on screen. `columns`: these cells alone, the last one with the ground after it: several threads can
    /// paint one surface that way. `roughly`: pictures of another size than their places are drawn with hard edges, for a tenth
    /// of the time. Returns whether there were any, to be painted again.
    @discardableResult
    public func paint(_ cells: [TileCell], columns: Range<Int>? = nil, into surface: IOSurface, roughly: Bool = false) -> Bool {
        let columns = columns?.clamped(to: cells.indices) ?? cells.indices, side = style.cell.width * scale
        /// Whole pixels, as the cells are.
        func left(_ column: Int) -> Int { min(Int((CGFloat(column) * side).rounded()), surface.width) }
        let first = left(columns.lowerBound), end = columns.upperBound < cells.count ? left(columns.upperBound) : surface.width
        var isRough = false
        // Core Text autoreleases kilobytes for some names, and a worker thread may not drain its own pool for long.
        autoreleasepool {
            surface.lock(options: [], seed: nil)
            defer { surface.unlock(options: [], seed: nil) }
            // A context of these columns alone: Core Graphics may write what it read of the pixels beside those it changes.
            guard end > first, let context = CGContext(
                data: surface.baseAddress + first * 4, width: end - first, height: surface.height, bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: Self.displayP3,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            // As the HUD's text: smoothing makes it bolder.
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
            context.interpolationQuality = .none  // (an emoji in a name is a picture too: the same whatever is painted before it)
            context.setFillColor(Ground.plain.color)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            var ellipsis: CTLine?
            for column in columns {
                if paint(cells[column], at: CGFloat(column) * side - CGFloat(first), in: context, roughly, &ellipsis) { isRough = true }
            }
        }
        return isRough
    }

    /// The cell whose left edge is at `left`. From here on: whole pixels, y up, as Core Graphics has it. Returns whether its
    /// picture is a rough one.
    private func paint(_ cell: TileCell, at left: CGFloat, in context: CGContext, _ roughly: Bool,
                       _ ellipsis: inout CTLine?) -> Bool {
        let top = CGFloat(context.height), ground = cell.isSelected ? Ground.selected : .plain
        if cell.isSelected {
            context.setFillColor(ground.color)
            context.fill(CGRect(x: left, y: top - style.cell.height * scale, width: style.cell.width * scale,
                                height: style.cell.height * scale).insetBy(dx: scale, dy: scale))
        }
        let pixels = cell.picture.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        let fit = style.picture(pixels, in: .zero).size
        let size = CGSize(width: max(1, (fit.width * scale).rounded()), height: max(1, (fit.height * scale).rounded()))
        let place = CGRect(x: left + (style.box.midX * scale - size.width / 2).rounded(.down),
                           y: top - (style.box.midY * scale + size.height / 2).rounded(.down),
                           width: size.width, height: size.height)
        var isRough = false
        if let picture = cell.picture {
            isRough = roughly && size != pixels && drawRoughly(picture, in: place, of: context)
            if !isRough {
                context.interpolationQuality = size == pixels ? .none : .medium
                context.draw(picture, in: place)
                context.interpolationQuality = .none
            }
            // As if drawn at 35 %.
            if cell.marks.reject { blend(place, into: ground.level, keeping: 90, in: context) }
        } else {
            context.setFillColor(ground.box)
            context.fill(place)
            if cell.isUnreadable {
                context.saveGState()
                context.clip(to: place)  // the lines' ends stick out at the corners
                context.setStrokeColor(ground.line)
                context.setLineWidth(scale)
                context.strokeLineSegments(between: [
                    CGPoint(x: place.minX, y: place.minY), CGPoint(x: place.maxX, y: place.maxY),
                    CGPoint(x: place.minX, y: place.maxY), CGPoint(x: place.maxX, y: place.minY),
                ])
                context.restoreGState()
            }
        }
        paintTags(of: cell, on: place, in: context)
        let right = paintMarks(cell.marks, at: left, in: context)
        if style.showsName { paintName(cell.name, at: left, to: right, in: context, &ellipsis) }
        return isRough
    }

    /// Each pixel of `place` is the nearest one of the picture: what `interpolationQuality` `.none` gives, for a third of the
    /// time or less. False for a picture whose pixels are not as a thumbnail's: nothing is drawn.
    private func drawRoughly(_ picture: CGImage, in place: CGRect, of context: CGContext) -> Bool {
        let (width, height) = (Int(place.width), Int(place.height))
        guard picture.bitsPerPixel == 32, picture.byteOrderInfo == .order32Little, picture.alphaInfo == .premultipliedFirst,
              picture.colorSpace == Self.displayP3, let (columns, rows) = pixels(in: place, of: context),
              columns.count == width, rows.count == height, let data = context.data, let copied = picture.dataProvider?.data,
              CFDataGetLength(copied) >= (picture.height - 1) * picture.bytesPerRow + picture.width * 4,
              let source = CFDataGetBytePtr(copied) else { return false }
        let from = (0..<width).map { (2 * $0 + 1) * picture.width / (2 * width) }
        var above = -1
        for (y, row) in rows.enumerated() {
            let to = data + row * context.bytesPerRow + columns.lowerBound * 4, line = (2 * y + 1) * picture.height / (2 * height)
            if line == above {
                memcpy(to, to - context.bytesPerRow, width * 4)
                continue
            }
            above = line
            let pixels = UnsafeRawPointer(source + line * picture.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            let ground = to.assumingMemoryBound(to: UInt32.self)
            for x in 0..<width { ground[x] = Self.pixel(pixels[from[x]], over: ground[x]) }
        }
        return true
    }

    /// Premultiplied: two channels at a time, divided by 255 and rounded.
    @inline(__always)
    private static func pixel(_ pixel: UInt32, over under: UInt32) -> UInt32 {
        let kept = 255 - (pixel >> 24)
        guard kept > 0 else { return pixel }
        let redBlue = (under & 0xFF_00FF) &* kept &+ 0x80_0080
        let alphaGreen = ((under >> 8) & 0xFF_00FF) &* kept &+ 0x80_0080
        return pixel &+ (((redBlue &+ ((redBlue >> 8) & 0xFF_00FF)) >> 8) & 0xFF_00FF)
            &+ ((alphaGreen &+ ((alphaGreen >> 8) & 0xFF_00FF)) & 0xFF00_FF00)
    }

    /// The burst in the picture's upper left corner, the badge in the right one. On a picture too small for them they
    /// are in its middle, side by side.
    private func paintTags(of cell: TileCell, on picture: CGRect, in context: CGContext) {
        let badge = cell.badge == .none ? nil : cell.badge == .raw ? Tag.raw : .rawAndJPEG
        var burst = cell.burst.flatMap { $0.count > 1 ? Tag("\($0.number)/\($0.count)") : nil }
        let badgeWidth = badge?.width ?? 0
        if (badgeWidth + 2 + (burst?.width ?? 0)) * style.text > style.box.width { burst = nil }
        let needed = badgeWidth + (badge != nil && burst != nil ? 2 : 0) + (burst?.width ?? 0)
        let width = max(picture.width - 8 * scale, needed * unit), left = (picture.midX - width / 2).rounded(.down)
        let height = (Tag.height * unit).rounded()
        let bottom = picture.maxY - height - min(4 * scale, ((picture.height - height) / 2).rounded(.down))
        if let burst { paint(burst, at: CGPoint(x: left, y: bottom), in: context) }
        if let badge {
            paint(badge, at: CGPoint(x: (left + width - badgeWidth * unit).rounded(.down), y: bottom), in: context)
        }
    }

    /// Light letters on a dark box: a contrast of 4.7 to 1 on white, and more on any other picture.
    private func paint(_ tag: Tag, at corner: CGPoint, in context: CGContext) {
        blend(CGRect(x: corner.x, y: corner.y, width: tag.width * unit, height: Tag.height * unit), into: 0,
              keeping: 96, radius: 2.5 * unit, in: context)
        context.saveGState()
        context.translateBy(x: corner.x, y: corner.y)
        context.scaleBy(x: unit, y: unit)
        context.textMatrix = .identity
        context.setFillColor(Self.text)
        CTFontDrawGlyphs(Tag.font, tag.glyphs, tag.positions, tag.glyphs.count, context)
        context.restoreGState()
    }

    /// The cross or the flag (both, if the file has both tags), the stars and the labels, from the caption's right end.
    /// Labels overlap where there is little room, and what has none is left out. Returns where the room for the name ends.
    private func paintMarks(_ marks: CullMarks, at left: CGFloat, in context: CGContext) -> CGFloat {
        let start = left + style.caption.minX * scale, middle = CGFloat(context.height) - style.caption.midY * scale
        var right = left + style.caption.maxX * scale
        /// The next mark's right end is `step` further left, or clear of this one.
        func add(_ mark: Mark, step: CGFloat? = nil) {
            let width = CGFloat(mark.width)
            guard right - width >= start else { return }
            paint(mark, at: CGPoint(x: right - width, y: (middle - CGFloat(mark.height) / 2).rounded()), in: context)
            right -= step ?? width + 4 * unit
        }
        if marks.reject { add(cross) }
        if marks.pick { add(flag) }
        if marks.stars > 0 { add(stars[min(marks.stars, stars.count) - 1]) }
        if !marks.labels.isEmpty {
            let shown = dots.filter { marks.labels.contains($0.label) }, width = 8 * unit
            let room = ((right - start - width) / CGFloat(max(1, shown.count - 1))).rounded(.down)
            for (n, dot) in shown.enumerated().reversed() {
                add(dot.mark, step: n > 0 ? max(0, min(room, width + unit)) : nil)
            }
        }
        return right
    }

    private func paintName(_ name: String, at left: CGFloat, to right: CGFloat, in context: CGContext,
                           _ ellipsis: inout CTLine?) {
        let start = left + style.caption.minX * scale, room = (right - start) / unit
        guard room >= 40 else { return }
        var line = Self.line(name)
        if CTLineGetTypographicBounds(line, nil, nil, nil) > room {
            let token = ellipsis ?? Self.line("…")
            ellipsis = token
            guard let cut = CTLineCreateTruncatedLine(line, room, Self.cut(name), token) else { return }
            line = cut
        }
        let top = CGFloat(context.height)
        let baseline = style.caption.midY * scale + CTFontGetCapHeight(Self.nameFont) / 2 * unit
        context.saveGState()
        // Stacked accents and wide glyphs stay in the caption and off the marks.
        context.clip(to: CGRect(x: start - scale, y: top - style.caption.maxY * scale, width: right - start + scale,
                                height: style.caption.height * scale))
        context.translateBy(x: start, y: top - baseline.rounded())
        context.scaleBy(x: unit, y: unit)
        context.textMatrix = .identity
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// The mark over what is there, its lower left corner at `corner`. Core Graphics makes the same pixels of an image, but
    /// there paintings on several threads wait for each other: a page with many marks took four times as long.
    private func paint(_ mark: Mark, at corner: CGPoint, in context: CGContext) {
        let place = CGRect(origin: corner, size: CGSize(width: mark.width, height: mark.height))
        guard let (columns, rows) = pixels(in: place, of: context), let data = context.data else { return }
        let left = Int(corner.x), top = context.height - Int(corner.y) - mark.height
        mark.pixels.withUnsafeBufferPointer { pixels in
            for y in rows {
                let row = (data + y * context.bytesPerRow).assumingMemoryBound(to: UInt32.self)
                for x in columns { row[x] = Self.pixel(pixels[(y - top) * mark.width + x - left], over: row[x]) }
            }
        }
    }

    /// Keeps `kept` 256ths of the colour of the pixels in `rect` and makes the rest the grey `level`: what a fill or a
    /// picture with an opacity does, for a tenth of what Core Graphics takes or less. Corners are round in whole pixels.
    private func blend(_ rect: CGRect, into level: UInt32, keeping kept: UInt32, radius: CGFloat = 0,
                       in context: CGContext) {
        guard let (columns, rows) = pixels(in: rect, of: context), let data = context.data else { return }
        // Two channels at a time, rounded; the fourth stays 255.
        let redBlue = (level << 16 | level) * (256 - kept) + 0x80_0080
        let alphaGreen = (255 << 16 | level) * (256 - kept) + 0x80_0080
        for y in rows {
            let up = radius - 0.5 - CGFloat(min(y - rows.lowerBound, rows.upperBound - 1 - y))
            let cut = up > 0 ? Int((radius - (radius * radius - up * up).squareRoot()).rounded()) : 0
            guard columns.lowerBound + cut < columns.upperBound - cut else { continue }
            let row = (data + y * context.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in columns.lowerBound + cut ..< columns.upperBound - cut {
                let pixel = row[x]
                row[x] = (((pixel & 0xFF_00FF) &* kept &+ redBlue) >> 8) & 0xFF_00FF
                    | (((pixel >> 8) & 0xFF_00FF) &* kept &+ alphaGreen) & 0xFF00_FF00
            }
        }
    }

    /// The surface's pixels in `rect`, rows from the top. What is written directly is never beyond them, whatever the cells
    /// and the style.
    private func pixels(in rect: CGRect, of context: CGContext) -> (columns: Range<Int>, rows: Range<Int>)? {
        let rect = rect.intersection(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard !rect.isEmpty else { return nil }
        return (Int(rect.minX) ..< Int(rect.maxX), context.height - Int(rect.maxY) ..< context.height - Int(rect.minY))
    }

    // MARK: - Colours and text

    /// What is behind the cells, for the page around the tiles.
    public static let ground = Ground.plain.color

    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    /// Of letters, stars and the cross.
    private static let text = white(1, alpha: 0.8)

    /// Between black and white, in the surface's colour space: nothing is converted to draw it.
    private static func white(_ value: CGFloat, alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: displayP3, components: [value, value, value, alpha])!
    }

    /// What is behind a cell: the image list's ground, or a lighter one when the cell is selected.
    private struct Ground {
        let level: UInt32
        let color: CGColor
        /// Where there is no picture, and the lines across it if there will be none.
        let box: CGColor, line: CGColor

        init(level: UInt32) {
            func lighter(by share: CGFloat) -> CGColor { white(1 - (1 - CGFloat(level) / 255) * (1 - share)) }
            self.level = level
            color = lighter(by: 0)
            box = lighter(by: 0.08)
            line = lighter(by: 0.3)
        }

        static let plain = Ground(level: 18), selected = Ground(level: 80)
    }

    /// Pixels from the top left one on, as the surface has them but premultiplied.
    private struct Mark {
        let width: Int, height: Int
        let pixels: [UInt32]
    }

    /// `RAW`, `3/7`: glyphs and where they are in a box of `width` by `height` points.
    private struct Tag {
        static let raw = Tag("RAW"), rawAndJPEG = Tag("R+J")
        static let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 9, nil)!
        static let height: CGFloat = 13
        let glyphs: [CGGlyph], positions: [CGPoint], width: CGFloat

        init(_ text: String) {
            let characters = Array(text.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            var advances = [CGSize](repeating: .zero, count: characters.count)
            CTFontGetGlyphsForCharacters(Self.font, characters, &glyphs, characters.count)
            CTFontGetAdvancesForGlyphs(Self.font, .horizontal, glyphs, &advances, characters.count)
            var x: CGFloat = 3.5
            positions = advances.map { advance in
                defer { x += advance.width + 0.25 }
                return CGPoint(x: x, y: 3.25)
            }
            self.glyphs = glyphs
            width = (x + 3.25).rounded(.up)
        }
    }

    /// Where a name that is too long is cut: at the end that its last number is farther from, or in the middle without one.
    /// The number tells the photos of a shoot apart, and in `DSC_8124.NEF` it is the middle.
    private static func cut(_ name: String) -> CTLineTruncationType {
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        guard let number = FolderScanner.stem(name).utf8.lastIndex(where: digits.contains) else { return .middle }
        return name.utf8[number...].count > name.utf8.count / 2 ? .end : .start
    }

    private static let nameFont = CTFontCreateUIFontForLanguage(.system, 11, nil)!

    private static func line(_ name: String) -> CTLine {
        CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, name as CFString, [
            kCTFontAttributeName: nameFont, kCTForegroundColorAttributeName: text,
        ] as CFDictionary))
    }
}
