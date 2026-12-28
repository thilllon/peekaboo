import CoreGraphics
import Foundation

/// How photos lie on the pages of a print (#133): one a page, in the middle of what the printer can print on.
public struct SheetLayout: Equatable, Sendable {
    /// Fill the page and cut off what does not fit.
    public var crops = false
    /// Turn a photo a quarter when that shows more of it.
    public var turns = false

    public init() {}

    public func pages(of count: Int) -> Int { max(1, count) }

    /// The photos on page `page` (from 0); none after the last page.
    public func photos(on page: Int, of count: Int) -> Range<Int> { min(page, count)..<min(page + 1, count) }

    /// Where the photos lie: the paper without what the printer cannot print on, as much on opposite sides; all of it on a
    /// borderless paper.
    public static func area(paper: CGSize, imageable: CGRect) -> CGRect {
        let full = CGRect(origin: .zero, size: paper), inside = imageable.intersection(full)
        return full.insetBy(dx: max(inside.minX, full.maxX - inside.maxX), dy: max(inside.minY, full.maxY - inside.maxY))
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

    /// How a photo lies in a cell, around the cell's centre: `picture` is in the middle of `box`, whole or covering it.
    /// `isTurned`: on paper all of it is turned a quarter to the left.
    struct Place {
        var isTurned: Bool
        var box: CGRect
        var picture: CGRect
    }

    /// The place of a photo of the shape `size` in a cell of `cell` points.
    func place(_ size: CGSize, in cell: CGSize) -> Place {
        func placed(_ width: CGFloat, _ height: CGFloat, isTurned: Bool) -> Place {
            let box = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
            let across = box.width / size.width, up = box.height / size.height
            let scale = crops ? max(across, up) : min(across, up)
            return Place(isTurned: isTurned, box: box, picture: CGRect(x: box.midX, y: box.midY, width: 0, height: 0)
                .insetBy(dx: -size.width * scale / 2, dy: -size.height * scale / 2))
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

    /// Draws `picture` in `cell` (y up); without one, a grey box of 3:2.
    public func draw(_ picture: CGImage?, in cell: CGRect, into context: CGContext) {
        let size = picture.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 3, height: 2)
        let place = place(size, in: cell.size)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: cell.midX, y: cell.midY)
        if place.isTurned { context.rotate(by: .pi / 2) }
        context.clip(to: place.box)
        if let picture {
            context.draw(picture, in: place.picture)
        } else {
            context.setFillColor(CGColor(gray: 0.9, alpha: 1))
            context.fill(place.picture)
        }
    }
}
