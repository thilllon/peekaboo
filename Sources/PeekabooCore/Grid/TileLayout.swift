import CoreGraphics

/// Where the photos of the thumbnail grid and of the filmstrip are (#115): cells of one size in reading order, which
/// `TilePainter` paints a tile at a time. A tile is a row of the grid; the strip is one row, a tile a dozen photos of it.
/// Points, y down, from the page's top left corner.
///
/// Pure arithmetic, the same for 10 photos and 100,000 (`ranges(in:)`: one answer per row it is asked about;
/// `side(fitting:in:)` tries up to 417 sizes), and total: a view without a size yet, a scroll beyond the ends or a width
/// that is no number gets the nearest answer that makes sense, or none.
public struct TileLayout: Equatable, Sendable {
    /// The way the page scrolls.
    public enum Axis: Sendable { case vertical, horizontal }

    public let axis: Axis
    /// Photos on the page.
    public let count: Int
    /// Photos on a tile; the last one may hold fewer, and is as large as the others.
    public let perTile: Int
    public let cell: CGSize
    /// The page's left margin: whole points, so that the tiles are on whole pixels.
    public let inset: CGFloat
    private let width: CGFloat

    /// Square cells of `side` points, as many side by side as `width` holds, at least one. What is left of the width is
    /// margin on both sides: a page made wider or narrower with as many columns moves its tiles and paints none anew.
    /// `side` is a whole number, as every size of the grid is: else neighbours would share pixels.
    public static func grid(count: Int, side: CGFloat, width: CGFloat) -> TileLayout {
        // NaN is 0 here (`max(0, .nan)`), and no page is wider than a million points.
        let side = max(1, side), width = min(max(0, width), 1_000_000)
        let columns = max(1, Int(width / side))
        let left = (width - CGFloat(columns) * side) / 2
        return TileLayout(axis: .vertical, count: max(0, count), perTile: columns,
                          cell: CGSize(width: side, height: side), inset: max(0, left.rounded(.down)),
                          width: max(width, side))
    }

    /// One row of cells.
    public static func strip(count: Int, cell: CGSize, perTile: Int = 12) -> TileLayout {
        let count = max(0, count)
        return TileLayout(axis: .horizontal, count: count, perTile: max(1, perTile), cell: cell, inset: 0,
                          width: CGFloat(count) * cell.width)
    }

    public var tiles: Int { Self.parts(of: count, perTile) }

    /// Photos in a row, and rows.
    private var columns: Int { axis == .vertical ? perTile : max(1, count) }
    private var rows: Int { Self.parts(of: count, columns) }

    /// How many times `length` it takes to hold `count`.
    private static func parts(of count: Int, _ length: Int) -> Int { count / length + (count % length > 0 ? 1 : 0) }

    /// The page: every cell is on it.
    public var size: CGSize { CGSize(width: width, height: CGFloat(rows) * cell.height) }

    /// The photos on `tile`; none on one that is not there.
    public func photos(on tile: Int) -> Range<Int> {
        guard tile >= 0, tile < tiles else { return 0..<0 }
        let first = tile * perTile
        return first ..< first + min(perTile, count - first)
    }

    /// Where `tile` is, with room for `perTile` photos.
    public func frame(ofTile tile: Int) -> CGRect {
        let size = CGSize(width: CGFloat(perTile) * cell.width, height: cell.height)
        return CGRect(origin: axis == .vertical ? CGPoint(x: inset, y: CGFloat(tile) * size.height)
                        : CGPoint(x: CGFloat(tile) * size.width, y: 0), size: size)
    }

    /// Where `photo`'s cell is.
    public func frame(of photo: Int) -> CGRect {
        CGRect(x: inset + CGFloat(photo % columns) * cell.width, y: CGFloat(photo / columns) * cell.height,
               width: cell.width, height: cell.height)
    }

    /// The tiles between the edges of `rect` across the way the page scrolls; none for one beyond either end, where a
    /// rubber-banding scroll goes.
    public func tiles(in rect: CGRect) -> Range<Int> {
        axis == .vertical ? Self.touched(rect.minY, rect.maxY, length: cell.height, count: tiles)
            : Self.touched(rect.minX, rect.maxX, length: CGFloat(perTile) * cell.width, count: tiles)
    }

    /// The photo whose cell `point` is in; nil in the margins and after the last photo.
    public func index(at point: CGPoint) -> Int? { ranges(in: CGRect(origin: point, size: .zero)).first?.first }

    /// The photos whose cells `rect` touches, from the top, a range per row. A rectangle without width or height
    /// touches the cells it runs through.
    public func ranges(in rect: CGRect) -> [Range<Int>] {
        let across = Self.touched(rect.minX - inset, rect.maxX - inset, length: cell.width, count: columns)
        guard !across.isEmpty else { return [] }
        return Self.touched(rect.minY, rect.maxY, length: cell.height, count: rows).compactMap { row in
            // The last row may end inside the rectangle, or before it.
            let first = row * columns + across.lowerBound
            return first < count ? first ..< min(row * columns + across.upperBound, count) : nil
        }
    }

    /// Which of `count` lengths, one after the other from 0 on, `from...to` touches, as `CGRect.intersects` has it: not
    /// one it only shares an edge with, but a single point is in one of them.
    private static func touched(_ from: CGFloat, _ to: CGFloat, length: CGFloat, count: Int) -> Range<Int> {
        guard from <= to else { return 0..<0 }  // NaN
        func clamped(_ value: CGFloat) -> Int { value >= CGFloat(count) ? count : value > 0 ? Int(value) : 0 }
        let first = (from / length).rounded(.down)
        let end = from < to ? (to / length).rounded(.up) : first + 1
        return clamped(first) ..< max(clamped(first), clamped(end))
    }

    /// The photo `distance` rows below `photo` (negative: above), in its column or, in a last row that ends before it,
    /// the last photo; nil when there is no such row.
    public func moved(from photo: Int, rows distance: Int) -> Int? {
        guard photo >= 0, photo < count else { return nil }
        let row = photo / columns
        guard distance >= -row, distance < rows - row else { return nil }
        return min(photo + distance * columns, count - 1)
    }

    /// The largest cells, 96 to 512 whole points, with which all of `count` photos are in view in `size`; 96 when none
    /// are small enough.
    public static func side(fitting count: Int, in size: CGSize) -> CGFloat {
        stride(from: 512, through: 96, by: -1).first { side in
            let page = grid(count: count, side: side, width: size.width).size
            return page.width <= size.width && page.height <= size.height
        } ?? 96
    }
}
