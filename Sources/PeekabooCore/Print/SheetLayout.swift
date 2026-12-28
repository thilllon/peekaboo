import CoreGraphics
import Foundation

/// How photos lie on the pages of a print (#133): a grid of equal cells over what the printer can print on, each a photo
/// with its caption below. 1 × 1: one a page.
public struct SheetLayout: Codable, Equatable, Sendable {
    public var columns = 1, rows = 1
    /// What a caption says: the file's name; its rating, flag and labels.
    public var names = false, marks = false
    /// Fill the cell and cut off what does not fit.
    public var crops = false
    /// Turn a photo a quarter when that shows more of it.
    public var turns = false

    public init() {}

    /// The most columns, and the most rows.
    public static let most = 12

    /// What a print starts with: the layout of the last one of one photo, or of `several` (its JSON), else one photo alone on
    /// its page, several four by five with their names. What no print of these can have had (0 columns, one photo turned)
    /// counts as nothing.
    public init(remembered: Data?, several: Bool) {
        if let remembered, let last = try? JSONDecoder().decode(SheetLayout.self, from: remembered),
           (1...Self.most).contains(last.columns), (1...Self.most).contains(last.rows),
           several || last.columns * last.rows == 1 && !last.turns {
            self = last
        } else if several {
            (columns, rows, names) = (4, 5, true)
        }
    }

    public func pages(of count: Int) -> Int { max(1, (count + columns * rows - 1) / (columns * rows)) }

    /// The photos on page `page` (from 0), in the order of its cells; none after the last page.
    public func photos(on page: Int, of count: Int) -> Range<Int> {
        let first = min(page * columns * rows, count)
        return first..<min(first + columns * rows, count)
    }

    /// Where the photos lie: the paper without what the printer cannot print on, as much on opposite sides; all of it on a
    /// borderless paper.
    public static func area(paper: CGSize, imageable: CGRect) -> CGRect {
        let full = CGRect(origin: .zero, size: paper), inside = imageable.intersection(full)
        return full.insetBy(dx: max(inside.minX, full.maxX - inside.maxX), dy: max(inside.minY, full.maxY - inside.maxY))
    }

    /// Cell `k` of a page, in reading order from the top left (y up), 12 points from the next; less on label paper, where the
    /// cells would have no size. One photo a page has all of `area`.
    public func cell(_ k: Int, in area: CGRect) -> CGRect {
        let width = area.width / CGFloat(columns), height = area.height / CGFloat(rows)
        let gap = columns * rows > 1 ? min(6, width / 8, height / 8) : 0
        return CGRect(x: area.minX + CGFloat(k % columns) * width, y: area.maxY - CGFloat(k / columns + 1) * height,
                      width: width, height: height).insetBy(dx: gap, dy: gap)
    }

    /// The long side of the pixels of a photo of any shape in a cell of `size` points at `dpi`: half as much again where the
    /// cell cuts a 3:2 photo. For the panel's preview; paper takes the photo's own (below).
    public func pixels(in size: CGSize, dpi: CGFloat) -> Int {
        Int((max(size.width, size.height) / 72 * dpi * (crops ? 1.5 : 1)).rounded(.up))
    }

    /// The long side of the pixels that a photo of the shape `photo` has on paper, in a cell of `size` points at `dpi`: a
    /// landscape photo on a portrait page takes fewer than the page has, a panorama that covers it many more. 16,384 at most,
    /// which a JPEG and the memory hold.
    public func pixels(of photo: CGSize, in size: CGSize, dpi: CGFloat) -> Int {
        let picture = place(photo, in: size).picture
        return Int(min(16_384, max(picture.width, picture.height) / 72 * dpi).rounded(.up))
    }

    /// How a photo lies in a cell, around the cell's centre: `picture` is in the middle of `box`, whole or covering it, and
    /// the caption below, in letters of `font` points. `isTurned`: on paper all of it is turned a quarter to the left.
    struct Place {
        var isTurned: Bool
        var box: CGRect
        var picture: CGRect
        var font: CGFloat
    }

    /// The place of a photo of the shape `size` in a cell of `cell` points.
    func place(_ size: CGSize, in cell: CGSize) -> Place {
        func placed(_ width: CGFloat, _ height: CGFloat, isTurned: Bool) -> Place {
            // (On label paper less than 6, so that the photo keeps most of a cell.)
            let font = min(11, max(6, width / 14), height / 4), line = names || marks ? font * 1.7 : 0
            let box = CGRect(x: -width / 2, y: line - height / 2, width: width, height: height - line)
            let across = box.width / size.width, up = box.height / size.height
            let scale = crops ? max(across, up) : min(across, up)
            return Place(isTurned: isTurned, box: box, picture: CGRect(x: box.midX, y: box.midY, width: 0, height: 0)
                .insetBy(dx: -size.width * scale / 2, dy: -size.height * scale / 2), font: font)
        }
        let upright = placed(cell.width, cell.height, isTurned: false)
        guard turns else { return upright }
        let turned = placed(cell.height, cell.width, isTurned: true)
        // Whole, the larger one shows more; cut off, the smaller one does.
        return (turned.picture.width > upright.picture.width) != crops && turned.picture.width != upright.picture.width
            ? turned : upright
    }

    /// `picture` without what a cell of `size` points cuts off: a PDF would hold it, out of sight.
    public func cut(_ picture: CGImage, to size: CGSize) -> CGImage {
        guard crops else { return picture }
        let (width, height) = (CGFloat(picture.width), CGFloat(picture.height))
        let place = place(CGSize(width: width, height: height), in: size), scale = width / place.picture.width
        let seen = CGRect(x: width / 2, y: height / 2, width: 0, height: 0)
            .insetBy(dx: -place.box.width * scale / 2, dy: -place.box.height * scale / 2)
        return picture.cropping(to: seen.integral) ?? picture
    }

    /// Draws `photo` in `cell` (y up): its `picture`, without one a grey box of 3:2, and its caption.
    public func draw(_ photo: SheetPhoto, _ picture: CGImage?, in cell: CGRect, into context: CGContext) {
        let size = picture.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 3, height: 2)
        let place = place(size, in: cell.size)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: cell.midX, y: cell.midY)
        if place.isTurned { context.rotate(by: .pi / 2) }
        context.saveGState()
        context.clip(to: place.box)
        if let picture {
            context.draw(picture, in: place.picture)
        } else {
            context.setFillColor(CGColor(gray: 0.9, alpha: 1))
            context.fill(place.picture)
        }
        context.restoreGState()
        drawCaption(of: photo, below: place, into: context)
    }
}
