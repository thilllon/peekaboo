import XCTest
@testable import PeekabooCore

/// Where the grid's and the filmstrip's photos are (#115): the arithmetic against slow references that look at every
/// photo.
final class TileLayoutTests: XCTestCase {
    /// 23 photos in rows of ten, the last one of three, with a margin of 20 points; and in a strip of tiles of a dozen.
    private let grid = TileLayout.grid(count: 23, side: 100, width: 1040)
    private let strip = TileLayout.strip(count: 23, cell: CGSize(width: 96, height: 84))

    /// As many whole cells as fit, at least one, in the middle to the point, at every width.
    func testColumnsFillTheWidthAtEveryWidth() {
        for side in [96, 160, 512] as [CGFloat] {
            for tenth in stride(from: 1000, through: 60_000, by: 5) {
                let width = CGFloat(tenth) / 10
                var columns = 1
                while CGFloat(columns + 1) * side <= width { columns += 1 }
                let page = TileLayout.grid(count: 1000, side: side, width: width)
                guard page.perTile == columns else {
                    return XCTFail("\(page.perTile), not \(columns) cells of \(side) in \(width)")
                }
                let right = width - page.frame(of: columns - 1).maxX
                guard page.frame(of: 0).minX == page.inset, page.inset == page.inset.rounded(), page.inset >= 0,
                      width < side || (page.inset...page.inset + 2).contains(right) else {
                    return XCTFail("margins \(page.inset) and \(right) around \(columns) cells of \(side) in \(width)")
                }
            }
        }
    }

    /// A page made wider moves its tiles and changes none until one more cell fits.
    func testAWiderPageOfAsManyColumnsHasTheSameTiles() {
        let page = TileLayout.grid(count: 500, side: 160, width: 1600)
        let wider = TileLayout.grid(count: 500, side: 160, width: 1759)
        XCTAssertEqual(wider.inset, 79)
        XCTAssertEqual(wider.tiles, page.tiles)
        for tile in 0..<page.tiles {
            XCTAssertEqual(wider.photos(on: tile), page.photos(on: tile))
            XCTAssertEqual(wider.frame(ofTile: tile), page.frame(ofTile: tile).offsetBy(dx: 79, dy: 0))
        }
        XCTAssertEqual(TileLayout.grid(count: 500, side: 160, width: 1760).perTile, 11)
    }

    func testEveryPhotoIsOnOneTileAndInsideIt() {
        for count in [0, 1, 11, 12, 13, 24, 100_000] {
            let grid = TileLayout.grid(count: count, side: 160, width: 2000)
            let strip = TileLayout.strip(count: count, cell: TileStyle.strip.cell)
            // The page ends with the last row, a strip's with the last photo: scrolling stops there.
            XCTAssertEqual(grid.size, CGSize(width: 2000, height: (count + 11) / 12 * 160))
            XCTAssertEqual(strip.size, CGSize(width: count * 96, height: count > 0 ? 84 : 0))
            for page in [grid, strip] {
                XCTAssertEqual(page.tiles, (count + 11) / 12)
                var next = 0
                for tile in 0..<page.tiles {
                    let photos = page.photos(on: tile), frame = page.frame(ofTile: tile)
                    XCTAssertEqual(photos.lowerBound, next)
                    XCTAssertEqual(frame.size, CGSize(width: 12 * page.cell.width, height: page.cell.height))
                    // Side by side from the tile's left edge, which is where `TilePainter` paints them.
                    let inside = photos.enumerated().allSatisfy { place, photo in
                        let corner = CGPoint(x: frame.minX + CGFloat(place) * page.cell.width, y: frame.minY)
                        return page.frame(of: photo) == CGRect(origin: corner, size: page.cell)
                    }
                    XCTAssertTrue(inside, "tile \(tile) of \(count) photos")
                    next = photos.upperBound
                }
                XCTAssertEqual(next, count)
                XCTAssertTrue(page.photos(on: -1).isEmpty)
                XCTAssertTrue(page.photos(on: page.tiles).isEmpty)
                if count > 0 {
                    XCTAssertTrue(CGRect(origin: .zero, size: page.size).contains(page.frame(of: count - 1)))
                }
            }
        }
    }

    func testAPointFindsThePhotoWhoseCellItIsIn() {
        for page in [grid, strip, .grid(count: 23, side: 100, width: 80)] {
            for photo in 0..<23 {
                let frame = page.frame(of: photo)
                for share in [0, 0.5, 0.999] {
                    let point = CGPoint(x: frame.minX + share * frame.width, y: frame.minY + share * frame.height)
                    XCTAssertEqual(page.index(at: point), photo)
                }
            }
        }
        // The margins, above the first row, after the last photo and below the last row.
        for (x, y) in [(19.9, 50), (1020, 50), (50, -0.1), (320, 250), (50, 300)] {
            XCTAssertNil(grid.index(at: CGPoint(x: x, y: y)), "(\(x), \(y))")
        }
        XCTAssertNil(strip.index(at: CGPoint(x: 23 * 96, y: 10)))
        XCTAssertNil(strip.index(at: CGPoint(x: 10, y: 84)))
    }

    /// What a rubber band selects and what is in view: the same as asking every cell, rectangles beyond the ends, without
    /// a size and drawn to the left or upwards included.
    func testRangesAndTilesAreThoseEveryFrameWouldGive() {
        var random = SplitMix(state: 115)
        func number(_ range: ClosedRange<Int>) -> CGFloat { CGFloat(Int.random(in: range, using: &random)) / 4 }
        for round in 0..<2000 {
            let page = switch round % 4 {
            case 0: strip
            case 1: TileLayout.grid(count: Int.random(in: 0...60, using: &random), side: 100, width: number(0...4000))
            default: grid
            }
            var rect = CGRect(x: number(-1600...5600), y: number(-1600...2400),
                              width: number(-2400...4800), height: number(-1600...2400))
            if round % 5 == 0 {
                // From one cell's edge to another's, some to the same one.
                func edge(_ value: CGFloat, _ length: CGFloat) -> CGFloat { (value / length).rounded() * length }
                let (width, height) = (page.cell.width, page.cell.height)
                rect = CGRect(x: page.inset + edge(rect.origin.x, width), y: edge(rect.origin.y, height),
                              width: edge(rect.size.width, width), height: edge(rect.size.height, height))
            }
            let touched = (0..<page.count).filter { page.frame(of: $0).intersects(rect) }
            let ranges = page.ranges(in: rect)
            XCTAssertEqual(ranges.flatMap { Array($0) }, touched, "\(rect) in \(page)")
            for range in ranges {
                XCTAssertEqual(Set(range.map { page.frame(of: $0).minY }).count, 1, "a range is of one row")
            }
            // Tiles go by the way the page scrolls: margins do not matter.
            var band = rect.standardized
            if page.axis == .vertical {
                (band.origin.x, band.size.width) = (page.inset, 1)
            } else {
                (band.origin.y, band.size.height) = (0, 1)
            }
            let tiles = (0..<page.tiles).filter { page.frame(ofTile: $0).intersects(band) }
            XCTAssertEqual(Array(page.tiles(in: rect)), tiles, "\(rect) in \(page)")
        }
    }

    /// Up and down keep the column; a last row that ends before it gives its last photo.
    func testMovingByRowsKeepsTheColumnAndEndsAtTheLastPhoto() {
        XCTAssertEqual(grid.moved(from: 5, rows: 1), 15)
        XCTAssertEqual(grid.moved(from: 11, rows: 1), 21)
        XCTAssertEqual(grid.moved(from: 17, rows: 1), 22, "the last row has three photos")
        XCTAssertEqual(grid.moved(from: 7, rows: 2), 22)
        XCTAssertEqual(grid.moved(from: 22, rows: -1), 12)
        XCTAssertEqual(grid.moved(from: 22, rows: -2), 2, "up to the first row")
        XCTAssertEqual(grid.moved(from: 22, rows: 0), 22)
        XCTAssertNil(grid.moved(from: 5, rows: -1), "nothing is above the first row")
        XCTAssertNil(grid.moved(from: 21, rows: 1), "or below the last")
        XCTAssertNil(grid.moved(from: 5, rows: 3))
        for distance in [Int.min, .max] { XCTAssertNil(grid.moved(from: 11, rows: distance)) }
        for photo in [-1, 23] { XCTAssertNil(grid.moved(from: photo, rows: 0)) }
        XCTAssertNil(strip.moved(from: 5, rows: 1), "a strip is one row")
        XCTAssertEqual(strip.moved(from: 5, rows: 0), 5)
    }

    func testTheLargestCellsWithWhichAllPhotosAreInView() {
        let screen = CGSize(width: 1728, height: 1040)
        func fits(_ count: Int, _ side: CGFloat, _ size: CGSize) -> Bool {
            let page = TileLayout.grid(count: count, side: side, width: size.width).size
            return page.width <= size.width && page.height <= size.height
        }
        XCTAssertEqual(TileLayout.side(fitting: 40, in: screen), 208)
        XCTAssertFalse(fits(40, 209, screen))
        for (width, height) in [(1728, 1040), (900, 1400), (512, 512), (1000.5, 777.25), (300.5, 1000), (130, 2000)] {
            let size = CGSize(width: width, height: height)
            for count in [1, 2, 3, 7, 60, 150, 180] {
                let side = TileLayout.side(fitting: count, in: size)
                XCTAssertTrue(side == 96 || fits(count, side, size), "\(count) photos in \(size)")
                let larger = stride(from: side + 1, through: 512, by: 1).first { fits(count, $0, size) }
                XCTAssertNil(larger, "\(count) photos in \(size)")
            }
        }
        XCTAssertEqual(TileLayout.side(fitting: 1, in: screen), 512)
        XCTAssertEqual(TileLayout.side(fitting: 1, in: CGSize(width: 300.5, height: 1000)), 300, "no wider than the window")
        XCTAssertEqual(TileLayout.side(fitting: 100_000, in: screen), 96, "too many to be in view")
        XCTAssertEqual(TileLayout.side(fitting: 5, in: .zero), 96)
    }

    /// The same work for any number of photos: with a trillion of them, looking at each would never end.
    func testATrillionPhotosTakeNoLonger() {
        let count = 1 << 40
        let page = TileLayout.grid(count: count, side: 160, width: 1600)
        XCTAssertEqual(page.tiles, (count + 9) / 10)
        XCTAssertEqual(page.photos(on: page.tiles - 1), count - 6..<count)
        let end = page.frame(of: count - 1)
        XCTAssertEqual(page.index(at: CGPoint(x: end.midX, y: end.midY)), count - 1)
        XCTAssertEqual(page.tiles(in: end), page.tiles - 1..<page.tiles)
        XCTAssertEqual(page.ranges(in: end.insetBy(dx: -1, dy: -1)).map(\.count), [3, 2])
        XCTAssertEqual(page.moved(from: 5, rows: page.tiles - 1), count - 1)
        XCTAssertEqual(TileLayout.side(fitting: count, in: CGSize(width: 1728, height: 1040)), 96)
        XCTAssertEqual(TileLayout.strip(count: count, cell: CGSize(width: 96, height: 84)).tiles, (count + 11) / 12)
    }

    /// A window without a size yet, a scroll beyond the ends, numbers that are none: an answer, and never one beyond the
    /// photos there are.
    func testAnyNumberGivesAnAnswer() {
        let numbers: [CGFloat] = [0, -0.0, -5, 0.3, 95.999, 1e9, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
                                  .leastNonzeroMagnitude, .infinity, -.infinity, .nan]
        var pages = [grid, strip, .strip(count: -3, cell: .zero, perTile: 0)]
        for number in numbers {
            pages.append(.grid(count: 23, side: 160, width: number))
            pages.append(.grid(count: 23, side: number, width: 1000))
            pages.append(.strip(count: 23, cell: CGSize(width: number, height: number)))
            XCTAssertTrue((96...512).contains(TileLayout.side(fitting: 23, in: CGSize(width: number, height: number))))
        }
        pages.append(.grid(count: -1, side: 160, width: 1000))
        var rects: [CGRect] = [.null, .infinite, .zero]
        for x in numbers { for y in numbers { rects.append(CGRect(x: x, y: y, width: y, height: x)) } }
        for page in pages {
            XCTAssertGreaterThanOrEqual(page.perTile, 1)
            for rect in rects {
                let tiles = page.tiles(in: rect)
                XCTAssertTrue(tiles.isEmpty || tiles.lowerBound >= 0 && tiles.upperBound <= page.tiles)
                for photos in page.ranges(in: rect) {
                    XCTAssertTrue(!photos.isEmpty && photos.lowerBound >= 0 && photos.upperBound <= page.count)
                }
                _ = page.index(at: rect.origin)
            }
        }
        // A narrow window has one column, however little of it shows.
        for width in [0, -5, .nan, 12] as [CGFloat] {
            let page = TileLayout.grid(count: 3, side: 160, width: width)
            XCTAssertEqual(page.size, CGSize(width: 160, height: 480))
            XCTAssertEqual(page.frame(of: 2), CGRect(x: 0, y: 320, width: 160, height: 160))
        }
        for page in [TileLayout.grid(count: -1, side: 160, width: 1000), .strip(count: -3, cell: grid.cell)] {
            XCTAssertEqual(page.count, 0)
        }
        // Everything is touched by everything, and nothing by a rectangle that is nowhere.
        XCTAssertEqual(grid.ranges(in: .infinite).flatMap { Array($0) }, Array(0..<23))
        XCTAssertEqual(strip.tiles(in: .infinite), 0..<2)
        for (y, height) in [(CGFloat.nan, 5), (10, .nan)] as [(CGFloat, CGFloat)] {
            XCTAssertTrue(grid.ranges(in: CGRect(x: 30, y: y, width: 5, height: height)).isEmpty)
            XCTAssertTrue(grid.tiles(in: CGRect(x: 30, y: y, width: 5, height: height)).isEmpty)
        }
        XCTAssertTrue(grid.ranges(in: CGRect(x: CGFloat.nan, y: 10, width: 5, height: 5)).isEmpty)
        XCTAssertTrue(grid.ranges(in: .null).isEmpty)
    }
}

/// Random numbers that are the same in every run (SplitMix64).
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
