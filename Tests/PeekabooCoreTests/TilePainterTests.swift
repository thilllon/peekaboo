import CoreText
import IOSurface
import Metal
import QuartzCore
import XCTest
@testable import PeekabooCore

/// What `TilePainter` puts into a tile (#115), read from its surface: colours, places in whole pixels at 1x and 2x, marks
/// and names that keep to their room, the same from many threads at once; and what Core Animation makes of it.
final class TilePainterTests: XCTestCase {
    private let ground = Color(18, 18, 18)
    private let selected = Color(80, 80, 80)
    /// What files are called: Hangul as typed and as other systems store it, too long, emoji, right to left and forced to
    /// be, control characters, the widest character there is, a pile of accents, nothing visible.
    private let names = [
        "IMG_0001.JPG", "결혼식_본식_1001.JPG", "결혼식_본식_1001.JPG".decomposedStringWithCanonicalMapping,
        String(repeating: "a very long name ", count: 18), String(repeating: "가", count: 300),
        "🎂 birthday 👨‍👩‍👧‍👦🏳️‍🌈.HEIC", "صورة_العائلة_0042.JPG", "תמונה 12 של המשפחה בחוף הים.JPG",
        "\u{202E}GPJ.1000_GMI", "one\ntwo\rthree\tfour\u{0}\u{7}\u{1B}[31m\u{FFFF}.JPG", "\u{FDFD}\u{FDFD}\u{FDFD}",
        "Z" + String(repeating: "\u{0316}\u{0301}", count: 40) + ".JPG", "f" + String(repeating: "\u{200D}", count: 200) + "f",
    ]

    // MARK: Pictures

    /// Each photo's picture is in its own cell, the first at the left, right side up, in its own Display P3 numbers.
    func testEachPictureIsInItsCellInItsColours() throws {
        let colors = [Color(255, 0, 0), Color(0, 255, 0), Color(37, 99, 201), Color(250, 250, 250)]
        for scale in [1, 2] {
            let tile = try paint(colors.map {
                TileCell(name: "", picture: picture(148 * scale, 99 * scale, $0, topLeft: Color(9, 8, 7)))
            }, scale: scale)
            for (column, color) in colors.enumerated() {
                let left = 160 * column * scale
                XCTAssertEqual(tile[left + 80 * scale, 70 * scale], color, "centre of cell \(column) at \(scale)x")
                XCTAssertEqual(tile[left + 7 * scale, 21 * scale], Color(9, 8, 7), "its upper left corner")
                XCTAssertEqual(tile[left + 7 * scale, 118 * scale], color, "its lower left corner")
                XCTAssertEqual(tile[left + 3 * scale, 70 * scale], ground, "between the cells")
            }
        }
    }

    /// A picture that has the size of its place is copied pixel for pixel, in the middle of the box to the half pixel.
    func testAPictureOfTheSizeOfItsPlaceIsCopied() throws {
        let shapes = [(6000, 4000), (4000, 6000), (4032, 3024), (100, 100), (9000, 1000), (90, 1000), (1, 100_000)]
        for (side, scale) in [(96, 1), (97, 1), (97, 2), (160, 1), (160, 2), (211, 1)] {
            let style = TileStyle.grid(side: CGFloat(side)), cell = CGRect(origin: .zero, size: style.cell)
            let waiting = try paint([TileCell(name: "")], style: style, scale: scale)
            for (width, height) in shapes {
                let place = style.picture(CGSize(width: width, height: height), in: cell)
                XCTAssertTrue(style.box.insetBy(dx: -0.001, dy: -0.001).contains(place))
                let columns = max(1, Int((place.width * CGFloat(scale)).rounded()))
                let rows = max(1, Int((place.height * CGFloat(scale)).rounded()))
                let source = noise(columns, rows), box = pixels(style.box, scale)
                let tile = try paint([TileCell(name: "", picture: source)], style: style, scale: scale)
                let x = Int((box.midX - CGFloat(columns) / 2).rounded(.down))
                let y = Int((box.midY - CGFloat(rows) / 2).rounded(.down))
                XCTAssertEqual(tile.part(x, y, columns, rows), values(source), "\(width)x\(height), \(side) pt, \(scale)x")
                // And nothing else changes but the box that stood in for it.
                let around = pixels(style.picture(.zero, in: cell), scale).insetBy(dx: -1, dy: -1)
                    .union(CGRect(x: x, y: y, width: columns, height: rows))
                XCTAssertTrue(around.contains(tile.changes(from: waiting)))
            }
        }
    }

    /// Any other size fills the same place, scaled: a small preview is where the sharp picture will be.
    func testAPictureOfAnotherSizeIsScaledToItsPlace() throws {
        let color = Color(200, 40, 60), exact = try paint([TileCell(name: "", picture: picture(296, 197, color))])
        for (width, height) in [(30, 20), (120, 80), (1200, 800)] {
            let scaled = try paint([TileCell(name: "", picture: picture(width, height, color))])
            let corners = [(14, 44), (305, 44), (14, 235), (305, 235), (160, 140)]
            XCTAssertTrue(corners.allSatisfy { scaled[$0.0, $0.1] == color }, "\(width)x\(height)")
            XCTAssertTrue(CGRect(x: 12, y: 41, width: 296, height: 197).contains(scaled.changes(from: exact)))
        }
        // Its colours run into each other, instead of standing beside each other in blocks.
        let small = picture(6, 4, Color(0, 0, 0), topLeft: Color(255, 255, 255))
        XCTAssertGreaterThan(Set(try paint([TileCell(name: "", picture: small)]).part(12, 60, 296, 1)).count, 4)
    }

    /// Roughly painted, a picture of another size than its place is there in its own colours alone, each pixel the nearest one of
    /// its, and the painter says so. All others are as they always are: one of the size of its place, and one that is not as a
    /// thumbnail is.
    func testAScaledPictureIsPaintedRoughlyIfAsked() throws {
        let style = TileStyle.grid(side: 160), painter = TilePainter(style: style, scale: 2)
        func paint(_ picture: CGImage?, roughly: Bool) throws -> (pixels: Pixels, isRough: Bool) {
            let surface = try XCTUnwrap(TilePainter.surface(width: 640, height: 320))
            let isRough = painter.paint([TileCell(name: "IMG_1.JPG"), TileCell(name: "IMG_2.JPG", picture: picture)], into: surface,
                                        roughly: roughly)
            return (Pixels(surface), isRough)
        }
        let place = CGRect(x: 332, y: 41, width: 296, height: 197)
        for (width, height) in [(6, 4), (240, 160), (450, 300)] {
            let scaled = noise(width, height), rough = try paint(scaled, roughly: true), smooth = try paint(scaled, roughly: false)
            XCTAssertTrue(rough.isRough, "\(width)x\(height)")
            XCTAssertFalse(smooth.isRough)
            let own = values(scaled)
            XCTAssertEqual(rough.pixels.part(332, 41, 296, 197), (0..<197 * 296).map { n in
                own[(2 * (n / 296) + 1) * height / 394 * width + (2 * (n % 296) + 1) * width / 592]
            })
            XCTAssertTrue(place.contains(rough.pixels.changes(from: smooth.pixels)), "\(width)x\(height)")
        }
        let black = Color(0, 0, 0), white = Color(255, 255, 255)
        for picture in [nil, noise(296, 197), picture(30, 20, black, topLeft: white, space: CGColorSpace.sRGB)] {
            let rough = try paint(picture, roughly: true)
            XCTAssertFalse(rough.isRough)
            XCTAssertTrue(rough.pixels.changes(from: try paint(picture, roughly: false).pixels).isEmpty)
        }
        // The ground shows through a picture that is transparent.
        let clear = context(30, 20, CGColorSpace.displayP3)
        clear.setFillColor(CGColor(colorSpace: clear.colorSpace!, components: [1, 1, 1, 0.5])!)
        clear.fill(CGRect(x: 0, y: 0, width: 15, height: 20))
        let through = try paint(clear.makeImage(), roughly: true)
        XCTAssertTrue(through.isRough)
        XCTAssertEqual(through.pixels[600, 140], ground)
        XCTAssertEqual(through.pixels[360, 140], Color(137, 137, 137))
    }

    /// A picture in another colour space keeps its colours, not its numbers.
    func testAPictureIsConvertedToDisplayP3() throws {
        let red = picture(148, 99, Color(255, 66, 69), space: CGColorSpace.sRGB)
        assertClose(try paint([TileCell(name: "", picture: red)], scale: 1)[80, 70], Color(235, 83, 78), within: 1)
    }

    func testAPhotoWithoutAPictureHasABoxAndAnUnreadableOneIsCrossedOut() throws {
        let waiting = try paint([TileCell(name: "")]), unreadable = try paint([TileCell(name: "", isUnreadable: true)])
        XCTAssertEqual(waiting[160, 140], Color(37, 37, 37))
        XCTAssertEqual(waiting[160, 30], ground, "a box of 3:2")
        XCTAssertEqual(unreadable[160, 60], Color(37, 37, 37))
        for x in stride(from: 32, through: 288, by: 32) {
            // On the lines from corner to corner.
            let down = (Double(x) - 11.5) * 197 / 296
            XCTAssertGreaterThan(unreadable[x, Int(41 + down)].red, 60, "at \(x)")
            XCTAssertGreaterThan(unreadable[x, Int(238 - down)].red, 60, "at \(x)")
        }
        XCTAssertEqual(try paint([TileCell(name: "", isSelected: true)])[160, 140], Color(94, 94, 94))
        // The lines end in the box's corners and leave nothing beside it.
        for (side, scale) in [(96, 1), (160, 2), (512, 2)] {
            func tile(_ cells: [TileCell]) throws -> Pixels {
                try paint(cells, style: .grid(side: CGFloat(side)), scale: scale, columns: 1)
            }
            let waiting = try tile([TileCell(name: "")]), box = waiting.changes(from: try tile([]))
            XCTAssertEqual(try tile([TileCell(name: "", isUnreadable: true)]).changes(from: waiting), box, "\(side) pt")
        }
    }

    func testASelectedCellIsOnALighterGroundAndNoOtherIs() throws {
        var cells = (0..<4).map { TileCell(name: "IMG_\($0).JPG", picture: picture(148, 99, Color(5, 90, 200))) }
        let before = try paint(cells, scale: 1)
        cells[1].isSelected = true
        let after = try paint(cells, scale: 1)
        XCTAssertEqual(after[163, 3], selected)
        XCTAssertEqual(after[317, 157], selected)
        XCTAssertEqual(after[240, 70], Color(5, 90, 200), "the picture is as it was")
        XCTAssertEqual(after.changes(from: before), CGRect(x: 161, y: 1, width: 158, height: 158), "neighbours stay apart")
    }

    /// 35 % of a reject's picture, the rest what is behind it. A pick is as it is.
    func testARejectIsDimmed() throws {
        let color = Color(240, 120, 20)
        for (isSelected, behind) in [(false, ground), (true, selected)] {
            func mix(_ value: Int, _ behind: Int) -> Int { Int((0.35 * Double(value) + 0.65 * Double(behind)).rounded()) }
            let dimmed = Color(mix(240, behind.red), mix(120, behind.green), mix(20, behind.blue))
            let tile = try paint([CullMarks(), CullMarks(reject: true), CullMarks(pick: true)].map {
                TileCell(name: "", picture: picture(296, 197, color), marks: $0, isSelected: isSelected)
            })
            for (x, y) in [(12, 41), (307, 237), (160, 140)] {
                XCTAssertEqual(tile[x, y], color)
                assertClose(tile[320 + x, y], dimmed, within: 1)
                XCTAssertEqual(tile[640 + x, y], color)
            }
            for (x, y) in [(160, 40), (160, 238), (11, 140), (308, 140)] {
                XCTAssertEqual(tile[320 + x, y], behind, "beside the picture")
            }
        }
    }

    // MARK: Marks and tags

    /// The Finder's label colours, which are sRGB, are converted: from left to right in its order.
    func testLabelsAreDotsInTheFindersColours() throws {
        let labels = [(6, Color(235, 83, 78)), (7, Color(240, 151, 72)), (5, Color(248, 216, 73)), (2, Color(104, 206, 103)),
                      (4, Color(63, 143, 247)), (3, Color(202, 67, 234)), (1, Color(152, 152, 157))]
        for scale in [1, 2] {
            for (number, color) in labels {
                let marks = CullMarks(labels: ColorLabels(number: number))
                let tile = try paint([TileCell(name: "", marks: marks)], scale: scale)
                assertClose(tile[150 * scale, 144 * scale], color, within: 1)
            }
            let all = try paint([TileCell(name: "", marks: CullMarks(labels: ColorLabels(rawValue: 0xFE)))], scale: scale)
            for (n, (_, color)) in labels.enumerated() {
                assertClose(all[(96 + 9 * n) * scale, 144 * scale], color, within: 1)
            }
        }
    }

    /// Each mark shows, and none for another. A photo that carries both tags, which another app can give it, has the flag
    /// and the cross, as in the HUD.
    func testEveryMarkIsDrawnAsItself() throws {
        func tile(_ marks: CullMarks) throws -> Pixels { try paint([TileCell(name: "", marks: marks)]) }
        let none = try tile(CullMarks()), pick = try tile(CullMarks(pick: true)), reject = try tile(CullMarks(reject: true))
        let flag = pick.changes(from: none), cross = reject.changes(from: none)
        XCTAssertEqual(flag.size, CGSize(width: 14, height: 18))
        XCTAssertEqual(cross.size, CGSize(width: 16, height: 16))
        XCTAssertNotEqual(pick, reject)
        let both = try tile(CullMarks(pick: true, reject: true)), second = both.changes(from: reject)
        XCTAssertEqual(second.size, flag.size, "the flag beside the cross")
        XCTAssertLessThan(second.maxX, cross.minX)
        for count in 1...5 {
            let stars = try tile(CullMarks(rating: count))
            XCTAssertEqual(stars.changes(from: none).width, CGFloat(20 * count - 2), accuracy: 1, "\(count) stars")
            XCTAssertEqual(try tile(CullMarks(fileRating: Int8(count))), stars, "the rating the file itself carries")
        }
        let label = try tile(CullMarks(labels: ColorLabels(number: 4)))
        XCTAssertEqual(label.changes(from: none).size, CGSize(width: 16, height: 16))
    }

    /// The flag or the cross, the stars and the labels stand in the caption from the right, clear of each other. What has
    /// no room is left out: nothing touches the picture or another cell.
    func testMarksKeepToTheCaption() throws {
        let all = ColorLabels(rawValue: 0xFE)
        for (style, scale) in [(TileStyle.grid(side: 96), 1), (.grid(side: 160), 2), (.strip, 2), (.grid(side: 50), 1)] {
            let plain = try paint([TileCell(name: ""), TileCell(name: "")], style: style, scale: scale)
            for marks in [CullMarks(pick: true), CullMarks(reject: true), CullMarks(rating: 1), CullMarks(rating: 5),
                          CullMarks(fileRating: 3), CullMarks(pick: true, rating: 5, labels: all),
                          CullMarks(reject: true, rating: 4, labels: all), CullMarks(labels: all)] {
                let tile = try paint([TileCell(name: "", marks: marks), TileCell(name: "")], style: style, scale: scale)
                XCTAssertTrue(pixels(style.caption, scale).contains(tile.changes(from: plain)), "\(marks) in \(style.cell)")
            }
        }
        // Each further mark leaves those at its right alone.
        func tile(_ marks: CullMarks) throws -> Pixels { try paint([TileCell(name: "", marks: marks)]) }
        let none = try tile(CullMarks()), flag = try tile(CullMarks(pick: true))
        let stars = try tile(CullMarks(pick: true, rating: 2))
        let label = try tile(CullMarks(pick: true, rating: 2, labels: [ColorLabels(number: 4)]))
        XCTAssertEqual(flag[298, 280], Color(250, 222, 145), "the image list's gold")
        XCTAssertEqual(flag.changes(from: none).maxX, 308, "at the caption's right end")
        XCTAssertLessThan(stars.changes(from: flag).maxX, flag.changes(from: none).minX)
        XCTAssertLessThan(label.changes(from: stars).maxX, stars.changes(from: flag).minX)
        XCTAssertEqual(stars.changes(from: flag).width, 38, accuracy: 1, "two stars")
        XCTAssertEqual(try tile(CullMarks(rating: 99)), try tile(CullMarks(rating: 5)), "there are no more than five")
    }

    /// `RAW` or `R+J` is in the picture's upper right corner and the burst in the left one. They stay in the box and apart
    /// from each other on a picture that is too small for them.
    func testBadgeAndBurstAreInThePicturesUpperCorners() throws {
        let burst = TileCell.Burst(number: 12, count: 34)
        for (style, scale) in [(TileStyle.grid(side: 160), 2), (.grid(side: 96), 1), (.strip, 2)] {
            for (width, height) in [(300, 200), (200, 300), (600, 40), (30, 600)] {
                let image = picture(width, height, Color(200, 60, 50))
                func tile(_ badge: TileCell.Badge, _ burst: TileCell.Burst?) throws -> Pixels {
                    try paint([TileCell(name: "", picture: image, badge: badge, burst: burst)], style: style, scale: scale)
                }
                let none = try tile(.none, nil), both = try tile(.raw, burst)
                let left = try tile(.none, burst).changes(from: none), right = try tile(.raw, nil).changes(from: none)
                for tag in [left, right, both.changes(from: none)] {
                    XCTAssertTrue(pixels(style.box, scale).contains(tag), "\(width)x\(height)")
                    XCTAssertEqual(tag.height, CGFloat(13 * scale))
                }
                // From left to right there are two boxes, and pixels nothing has touched between them.
                let y = Int(right.midY), row = none.part(0, y, none.width, 1), painted = both.part(0, y, none.width, 1)
                let touched = zip(row, painted).map { $0 != $1 }
                XCTAssertEqual(zip([false] + touched, touched).filter { !$0 && $1 }.count, 2, "\(width)x\(height)")
                let pair = try tile(.rawAndJPEG, nil).changes(from: none)
                XCTAssertGreaterThan(right.width, pair.width, "RAW is wider than R+J")
                if (width, height) == (300, 200) {
                    let place = style.picture(CGSize(width: 300, height: 200), in: .zero)
                    let corner = pixels(place.insetBy(dx: 4, dy: 4), scale)
                    XCTAssertEqual(right.maxX, corner.maxX, accuracy: 1)
                    XCTAssertEqual(left.minX, corner.minX, accuracy: 1)
                    XCTAssertEqual(right.minY, corner.minY, accuracy: 1)
                }
            }
        }
    }

    /// Letters of this size need 4.5 to 1 (WCAG). No picture is lighter behind them than a white one.
    func testBadgeAndBurstReadOnAWhitePicture() throws {
        func luminance(_ level: UInt32) -> Double {
            let value = Double(level) / 255
            return value > 0.04045 ? pow((value + 0.055) / 1.055, 2.4) : value / 12.92
        }
        for scale in [1, 2] {
            var cell = TileCell(name: "", picture: picture(148 * scale, 99 * scale, Color(255, 255, 255)))
            let white = try paint([cell], scale: scale)
            for (badge, burst) in [(.raw, nil), (.rawAndJPEG, nil), (.none, .init(number: 3, count: 7))]
                as [(TileCell.Badge, TileCell.Burst?)] {
                (cell.badge, cell.burst) = (badge, burst)
                let tag = zip(try paint([cell], scale: scale).values, white.values).filter { $0 != $1 }.map { $0.0 & 255 }
                let box = luminance(try XCTUnwrap(tag.min())), letters = luminance(try XCTUnwrap(tag.max()))
                XCTAssertGreaterThan((letters + 0.05) / (box + 0.05), 4.5, "\(badge) at \(scale)x")
            }
        }
    }

    func testABurstOfOneAndOneTooLongForTheCellAreNotShown() throws {
        func tile(_ burst: TileCell.Burst?) throws -> Pixels {
            try paint([TileCell(name: "", badge: .raw, burst: burst)], style: .grid(side: 96))
        }
        let plain = try tile(nil)
        for (number, count) in [(1, 1), (0, 0), (1_234_567, Int.max)] {
            XCTAssertEqual(try tile(.init(number: number, count: count)), plain)
        }
        XCTAssertNotEqual(try tile(.init(number: 1, count: 2)), plain)
    }

    // MARK: Names

    /// Whatever a file is called, its name stays in the caption and off the marks, and is left out where they leave less
    /// than 40 points.
    func testANameStaysInItsRoom() throws {
        let several = CullMarks(pick: true, rating: 3), many = CullMarks(pick: true, rating: 5)
        for (side, marks) in [(160, CullMarks()), (160, several), (96, several), (96, many), (512, several)] {
            let style = TileStyle.grid(side: CGFloat(side)), scale = side == 160 ? 2 : 1
            func tile(_ name: String, _ marks: CullMarks) throws -> Pixels {
                try paint([TileCell(name: name, marks: marks), TileCell(name: "")], style: style, scale: scale)
            }
            let unnamed = try tile("", marks), marked = unnamed.changes(from: try tile("", CullMarks()))
            var room = pixels(style.caption, scale)
            if !marked.isNull { room.size.width = marked.minX - room.minX - CGFloat(3 * scale) }
            for name in names {
                let changed = try tile(name, marks).changes(from: unnamed)
                if room.width < CGFloat(40 * scale) {
                    XCTAssertTrue(changed.isNull, "\(name) at \(side) pt")
                } else {
                    XCTAssertFalse(changed.isNull, "\(name) at \(side) pt")
                    XCTAssertTrue(room.insetBy(dx: CGFloat(-scale), dy: 0).contains(changed), "\(name): \(changed) in \(room)")
                }
            }
            XCTAssertEqual(try tile("   ", marks), unnamed)
        }
        XCTAssertEqual(try paint([TileCell(name: "IMG_0001.JPG")], style: .strip),
                       try paint([TileCell(name: "")], style: .strip), "the strip shows none")
    }

    /// Letters, marks and badge grow alike, and the caption with them, up to a quarter of the cell.
    func testTextFollowsItsSize() throws {
        let marks = CullMarks(pick: true, rating: 3)
        func parts(_ text: CGFloat) throws -> (name: CGRect, marks: CGRect, badge: CGRect) {
            let style = TileStyle.grid(side: 160, text: text)
            func tile(_ cell: TileCell) throws -> Pixels { try paint([cell], style: style) }
            let empty = try tile(TileCell(name: ""))
            return (try tile(TileCell(name: "IMG.JPG")).changes(from: empty),
                    try tile(TileCell(name: "", marks: marks)).changes(from: empty),
                    try tile(TileCell(name: "", badge: .raw)).changes(from: empty))
        }
        let designed = try parts(1), large = try parts(1.5), most = try parts(2)
        for (small, big) in [(designed.name, large.name), (designed.marks, large.marks), (designed.badge, large.badge)] {
            XCTAssertEqual(big.width / small.width, 1.5, accuracy: 0.08)
            XCTAssertEqual(big.height / small.height, 1.5, accuracy: 0.12)
        }
        // The caption takes a quarter of the cell at most, whatever the setting.
        XCTAssertEqual(TileStyle.grid(side: 160, text: 9), .grid(side: 160, text: 2))
        XCTAssertGreaterThan(most.name.height, large.name.height)
        XCTAssertEqual(TileStyle.grid(side: 160, text: 9).box.height, 108)
    }

    /// Both ends of a name that is too long show: here they are dark with letters, and what was between them is not. The
    /// capitals are level with the marks.
    func testALongNameIsCutInTheMiddle() throws {
        let tile = try paint([TileCell(name: "MMMM" + String(repeating: ".", count: 200) + "MMMM")])
        func letters(_ x: Int) -> Int { tile.part(x, 268, 40, 40).filter { $0 & 255 > 110 }.count }
        XCTAssertGreaterThan(letters(12), 5 * letters(140))
        XCTAssertGreaterThan(letters(262), 5 * letters(140))
        XCTAssertEqual(tile.changes(from: try paint([TileCell(name: "")])).midY, 288, accuracy: 1)
    }

    /// What tells the photos of a shoot apart is the number, and in a camera's names it is in the middle: photos in a row
    /// all have captions of their own in the 71, 73 and 84 points there are here, wherever their names have it.
    func testANameThatIsCutKeepsThePhotosNumber() throws {
        let shoots: [(Int) -> String] = [
            { "DSC_\(8100 + $0).NEF" }, { "_DSC\(4200 + $0).ARW" }, { "IMG_\(4200 + $0)-2.jpg" }, { "4H2A\(1000 + $0).CR3" },
            { "결혼식_본식_\(1000 + $0).JPG" }, { "2026-10-17 \(1000 + $0).JPG" }, { "\(1000 + $0) Smith wedding.CR3" },
            { "IMG_\(4200 + $0)-Edit.tif" }, { "DSC_\(8100 + $0)_Smith_wedding.jpg" },
        ]
        for (side, marks) in [(96, CullMarks(rating: 1)), (96, CullMarks(pick: true)), (160, CullMarks(pick: true, rating: 5))] {
            for name in shoots {
                let tile = try paint((0..<50).map { TileCell(name: name($0), marks: marks) }, style: .grid(side: CGFloat(side)),
                                     scale: 1)
                let captions = Set((0..<50).map { tile.part($0 * side, side - 26, side, 20) })
                XCTAssertEqual(captions.count, 50, "\(name(0)) at \(side) pt")
            }
        }
        // The end that goes changes with the middle of the name: with its number there the start stays, and goes with the
        // number one character further on.
        func start(_ name: String) throws -> [UInt32] { try paint([TileCell(name: name)]).part(12, 268, 60, 40) }
        func letters(_ count: Int) -> String { String(repeating: "M", count: count) }
        XCTAssertEqual(try start(letters(20) + "1" + letters(16) + ".JPG"), try start(letters(5)))
        XCTAssertNotEqual(try start(letters(21) + "1" + letters(15) + ".JPG"), try start(letters(5)))
    }

    /// Letters are as thin as the font has them, and an I is a rectangle: smoothing, which Core Graphics does unless told
    /// otherwise, makes it 40 % bolder.
    func testLettersAreNotSmoothed() throws {
        let tile = try paint([TileCell(name: "IIIIIIII")]), font = CTFontCreateUIFontForLanguage(.system, 11, nil)!
        let ink = tile.part(12, 268, 296, 40).reduce(0) { $0 + Double($1 & 255) - 18 } / (0.8 * 237)
        var letter = CTFontGetGlyphWithName(font, "I" as CFString)
        let stem = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &letter, nil, 1)
        XCTAssertEqual(ink / (8 * 4 * stem.width * stem.height), 1, accuracy: 0.1)
    }

    // MARK: The surface, equality, threads

    func testTheSurfaceSaysItIsDisplayP3() throws {
        let surface = try XCTUnwrap(TilePainter.surface(width: 321, height: 17))
        XCTAssertEqual(surface.width, 321)
        XCTAssertEqual(surface.height, 17)
        XCTAssertEqual(surface.attachment(forKey: kIOSurfaceColorSpace as String) as? String, CGColorSpace.displayP3 as String)
        for (width, height) in [(0, 10), (10, 0), (-1, 10)] { XCTAssertNil(TilePainter.surface(width: width, height: height)) }
    }

    /// The last row has fewer cells than its surface has room for, and the surface has shown other photos: none of them
    /// are left. Each painting moves the surface's seed, which says that it was written to.
    func testASurfaceIsPaintedAgainForFewerCells() throws {
        let style = TileStyle.grid(side: 96), painter = TilePainter(style: style, scale: 1)
        let surface = try XCTUnwrap(TilePainter.surface(width: 192, height: 96))
        let cells = (0..<2).map { TileCell(name: "IMG_\($0).JPG", picture: noise(84, 56), isSelected: true) }
        for count in [2, 1, 0] {
            let seed = surface.seed
            painter.paint(Array(cells.prefix(count)), into: surface)
            XCTAssertNotEqual(surface.seed, seed)
            XCTAssertEqual(Pixels(surface), try paint(Array(cells.prefix(count)), style: style, scale: 1, columns: 2))
        }
        // A scale no screen has is taken for 1.
        TilePainter(style: style, scale: 0).paint(cells, into: surface)
        XCTAssertEqual(Pixels(surface), try paint(cells, style: style, scale: 1))
    }

    /// Equal cells are not painted again, so a cell differs from another in whatever it shows; pictures by identity.
    func testCellsAreEqualOnlyIfNothingWouldChange() {
        let one = picture(3, 2, Color(1, 2, 3)), alike = picture(3, 2, Color(1, 2, 3))
        let cell = TileCell(name: "a", picture: one, burst: .init(number: 1, count: 2))
        XCTAssertEqual(cell, TileCell(name: "a", picture: one, burst: .init(number: 1, count: 2)))
        let changes: [(inout TileCell) -> Void] = [
            { $0.picture = alike }, { $0.picture = nil }, { $0.name = "b" }, { $0.isUnreadable = true }, { $0.badge = .raw },
            { $0.marks.pick = true }, { $0.marks.rating = 1 }, { $0.marks.labels = [ColorLabels(number: 1)] },
            { $0.burst?.number = 2 }, { $0.burst?.count = 3 }, { $0.burst = nil }, { $0.isSelected = true },
        ]
        for (n, change) in changes.enumerated() {
            var changed = cell
            change(&changed)
            XCTAssertNotEqual(changed, cell, "change \(n)")
        }
    }

    /// One painter on many threads at once, each with a tile of its own, paints what it paints one after the other.
    func testManyThreadsPaintWhatOnePaints() throws {
        let style = TileStyle.grid(side: 96), painter = TilePainter(style: style, scale: 1)
        let images = (0..<8).map { noise(84, 56, seed: UInt64($0 + 1)) }
        let tiles = (0..<48).map { tile in
            (tile * 6..<tile * 6 + 6).map { n in
                TileCell(name: n % 5 == 0 ? "사진 \(n) 긴 이름의 파일.JPG" : "IMG_\(n)_edited.JPG",
                         picture: n % 7 == 0 ? nil : images[n % 8], isUnreadable: n % 14 == 0, badge: n % 3 == 0 ? .raw : .none,
                         marks: CullMarks(pick: n % 4 == 0, reject: n % 4 == 1, rating: n % 6,
                                          labels: ColorLabels(rawValue: n % 9 == 0 ? UInt8(n % 128) << 1 : 0)),
                         burst: n % 2 == 0 ? .init(number: n, count: 999) : nil, isSelected: n % 3 == 1)
            }
        }
        let surfaces = try tiles.map { _ in try XCTUnwrap(TilePainter.surface(width: 6 * 96, height: 96)) }
        let alone = try tiles.map { try paint($0, style: style, scale: 1) }
        for _ in 0..<5 {
            DispatchQueue.concurrentPerform(iterations: tiles.count) { painter.paint(tiles[$0], into: surfaces[$0]) }
            for (tile, surface) in surfaces.enumerated() { XCTAssertTrue(Pixels(surface) == alone[tile], "tile \(tile)") }
        }
    }

    /// Many threads paint one tile, each some columns of it, beside each other in any order: it is as if one had painted it all, the
    /// ground after the last photo too. Painted roughly, only those with a picture of another size say so.
    func testManyThreadsPaintTheColumnsOfOneTile() throws {
        for (side, scale) in [(96, 1), (113, 1), (113, 2), (160, 2)] as [(Int, Int)] {
            let style = TileStyle.grid(side: CGFloat(side)), painter = TilePainter(style: style, scale: CGFloat(scale))
            let place = style.picture(CGSize(width: 3, height: 2), in: .zero).size
            let exact = noise(Int((place.width * CGFloat(scale)).rounded()), Int((place.height * CGFloat(scale)).rounded())), other = noise(70, 40)
            for count in [0, 1, 7, 12] {
                let cells = (0..<count).map { n in
                    TileCell(name: names[n % names.count], picture: n % 4 == 3 ? nil : n % 4 == 1 ? other : exact,
                             badge: n % 3 == 0 ? .raw : .none, marks: CullMarks(pick: n % 2 == 0, reject: n % 5 == 1, rating: n % 6),
                             burst: .init(number: n + 1, count: 12), isSelected: n % 3 != 1)
                }
                for roughly in [false, true] {
                    let whole = try XCTUnwrap(TilePainter.surface(width: 12 * side * scale, height: side * scale))
                    XCTAssertEqual(painter.paint(cells, into: whole, roughly: roughly), roughly && count > 1)
                    for share in [1, 5, 40] {
                        let surface = try XCTUnwrap(TilePainter.surface(width: 12 * side * scale, height: side * scale))
                        let parts = stride(from: 0, to: max(1, count), by: share).map { $0 ..< $0 + share }
                        let rough = LockedValue<Set<Int>>([])
                        DispatchQueue.concurrentPerform(iterations: parts.count) { part in
                            if painter.paint(cells, columns: parts[part], into: surface, roughly: roughly) { rough.mutate { _ = $0.insert(part) } }
                        }
                        XCTAssertTrue(Pixels(surface) == Pixels(whole), "\(count) of \(side) pt by \(share) at \(scale)x")
                        XCTAssertEqual(rough.value, !roughly ? [] : Set(parts.indices.filter { part in cells.indices.contains { $0 % 4 == 1 && parts[part].contains($0) } }))
                    }
                }
            }
        }
    }

    /// Core Text autoreleases a kilobyte and a half a cell for some names, and a worker thread may not drain its pool for
    /// long. So the painter does: a pool around many paintings has nothing left to free.
    func testNothingIsLeftInTheThreadsPool() throws {
        let painter = TilePainter(style: .grid(side: 96), scale: 1), cells = names.map { TileCell(name: $0) }
        let surface = try XCTUnwrap(TilePainter.surface(width: 96 * cells.count, height: 96))
        func heap() -> Int {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            return Int(statistics.size_in_use)
        }
        // Other threads may free something at the same moment, but not each time.
        let freed = (0..<5).map { _ in
            var full = 0
            autoreleasepool {
                for _ in 0..<50 { painter.paint(cells, into: surface) }
                full = heap()
            }
            return full - heap()
        }
        XCTAssertLessThan(try XCTUnwrap(freed.min()), 50_000)
    }

    /// Cells the surface has no room for leave no trace, neither where the rows go on in memory nor after the last one. A
    /// cell at its edge is cut there: the first surface ends in the picture and the second in the cross.
    func testCellsBeyondTheSurfaceAreNotPainted() throws {
        let cell = TileCell(name: "IMG_1.JPG", picture: picture(296, 197, Color(200, 100, 50)), badge: .raw,
                            marks: CullMarks(reject: true, rating: 5), burst: .init(number: 2, count: 3))
        let whole = try paint([cell, cell])
        for (width, height) in [(330, 200), (620, 290)] {
            let surface = try XCTUnwrap(TilePainter.surface(width: width, height: height))
            /// The surface's memory that holds no pixels.
            func rest() -> [UInt8] {
                surface.lock(options: .readOnly, seed: nil)
                defer { surface.unlock(options: .readOnly, seed: nil) }
                let memory = UnsafeRawBufferPointer(start: surface.baseAddress, count: surface.allocationSize)
                let stride = surface.bytesPerRow
                let ends = (0..<height).flatMap { memory[$0 * stride + 4 * width ..< ($0 + 1) * stride] }
                return ends + memory[height * stride ..< memory.count]
            }
            let before = rest()
            TilePainter(style: .grid(side: 160), scale: 2).paint([cell, cell, cell], into: surface)
            XCTAssertEqual(Pixels(surface).values, whole.part(0, 0, width, height), "\(width) by \(height)")
            XCTAssertEqual(rest(), before, "\(width) by \(height)")
        }
    }

    /// Core Animation shows a surface's first row on top in the layers of a flipped view, as the grid's will be, and takes
    /// its numbers for Display P3: a screen of another colour space gets them converted.
    func testCoreAnimationShowsATileUprightInItsColours() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("no Metal device")
        }
        let colors = [Color(200, 60, 50), Color(60, 180, 90)], corner = Color(120, 120, 120)
        let surface = try XCTUnwrap(TilePainter.surface(width: 192, height: 84))
        TilePainter(style: .strip, scale: 1).paint(colors.map {
            TileCell(name: "", picture: picture(90, 60, $0, topLeft: corner))
        }, into: surface)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 192, height: 100,
                                                                  mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let renderer = CARenderer(mtlTexture: target, options: [
            kCARendererColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, kCARendererMetalCommandQueue: queue,
        ])
        let screen = CALayer(), view = CALayer(), tile = CALayer()
        screen.frame = CGRect(x: 0, y: 0, width: 192, height: 100)
        view.frame = screen.frame
        view.isGeometryFlipped = true
        tile.frame = CGRect(x: 0, y: 0, width: 192, height: 84)
        tile.contents = surface
        view.addSublayer(tile)
        screen.addSublayer(view)
        renderer.layer = screen
        renderer.bounds = screen.bounds
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(screen.bounds)
        renderer.render()
        renderer.endFrame()
        let done = try XCTUnwrap(queue.makeCommandBuffer())
        done.commit()
        done.waitUntilCompleted()
        var values = [UInt32](repeating: 0, count: 192 * 100)
        target.getBytes(&values, bytesPerRow: 192 * 4, from: MTLRegionMake2D(0, 0, 192, 100), mipmapLevel: 0)
        /// The renderer fills its target from the bottom row up.
        func shown(_ x: Int, _ y: Int) -> Color { Color(values[(99 - y) * 192 + x]) }
        for (column, color) in colors.enumerated() {
            let sRGB = try XCTUnwrap(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, components: color.parts)?
                .converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .relativeColorimetric, options: nil)?.components)
                .map { Int(($0 * 255).rounded()) }
            let converted = Color(sRGB[0], sRGB[1], sRGB[2])
            XCTAssertGreaterThan(converted.distance(to: color), 8, "a colour that tells the two spaces apart")
            assertClose(shown(96 * column + 60, 50), converted, within: 2)
            assertClose(shown(96 * column + 6, 8), corner, within: 2)
            assertClose(shown(96 * column + 6, 60), converted, within: 2)
        }
        XCTAssertEqual(shown(50, 95), Color(0, 0, 0), "nothing is below the tile")
    }

    /// The parts of a cell are in it and apart from each other at every size.
    func testThePartsOfACellAreInIt() {
        let grids = (96...512).flatMap { side in
            [0.7, 1, 1.4, 2, 5].map { TileStyle.grid(side: CGFloat(side), text: $0) }
        }
        for style in grids + [.strip] {
            let cell = CGRect(origin: .zero, size: style.cell)
            XCTAssertTrue(cell.contains(style.box) && cell.contains(style.caption) && !style.box.intersects(style.caption))
        }
        let cell = CGRect(x: 320, y: 160, width: 160, height: 160)
        let place = TileStyle.grid(side: 160).picture(CGSize(width: 6000, height: 4000), in: cell)
        XCTAssertEqual(place.midX, 400)
        XCTAssertEqual(place.midY, 230)
        XCTAssertEqual(place.width, 148)
        XCTAssertEqual(place.height, 148 / 1.5, accuracy: 1e-9)
    }

    // MARK: Helpers

    /// `cells` in a tile that is as wide as they are, or has room for `columns`; every pixel of it opaque.
    private func paint(_ cells: [TileCell], style: TileStyle = .grid(side: 160), scale: Int = 2,
                       columns: Int? = nil) throws -> Pixels {
        let surface = try XCTUnwrap(TilePainter.surface(width: Int(style.cell.width) * (columns ?? cells.count) * scale,
                                                        height: Int(style.cell.height) * scale))
        TilePainter(style: style, scale: CGFloat(scale)).paint(cells, into: surface)
        let pixels = Pixels(surface)
        XCTAssertTrue(pixels.isOpaque)
        return pixels
    }

    private func pixels(_ rect: CGRect, _ scale: Int) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
    }

    /// A picture of one colour, its upper left quarter of another.
    private func picture(_ width: Int, _ height: Int, _ color: Color, topLeft: Color? = nil,
                         space: CFString = CGColorSpace.displayP3) -> CGImage {
        let context = context(width, height, space), whole = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(colorSpace: context.colorSpace!, components: color.parts)!)
        context.fill(whole)
        if let topLeft {
            context.setFillColor(CGColor(colorSpace: context.colorSpace!, components: topLeft.parts)!)
            context.fill(CGRect(x: 0, y: height - height / 2, width: width / 2, height: height / 2))
        }
        return context.makeImage()!
    }

    private func noise(_ width: Int, _ height: Int, seed: UInt64 = 7) -> CGImage {
        let context = context(width, height, CGColorSpace.displayP3)
        let values = context.data!.assumingMemoryBound(to: UInt32.self)
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        for n in 0..<width * height {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            values[n] = UInt32(truncatingIfNeeded: state) | 0xFF00_0000
        }
        return context.makeImage()!
    }

    private func values(_ image: CGImage) -> [UInt32] {
        (image.dataProvider!.data! as Data).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
    }

    private func context(_ width: Int, _ height: Int, _ space: CFString) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: space)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    }

    private func assertClose(_ a: Color, _ b: Color, within tolerance: Int, line: UInt = #line) {
        XCTAssertLessThanOrEqual(a.distance(to: b), tolerance, "\(a) is not \(b)", line: line)
    }
}

private struct Color: Equatable, CustomStringConvertible {
    let red: Int, green: Int, blue: Int

    init(_ red: Int, _ green: Int, _ blue: Int) { (self.red, self.green, self.blue) = (red, green, blue) }
    init(_ value: UInt32) { self.init(Int(value >> 16 & 255), Int(value >> 8 & 255), Int(value & 255)) }

    /// 0xAARRGGBB.
    var value: UInt32 { 0xFF00_0000 | UInt32(red << 16 | green << 8 | blue) }
    var parts: [CGFloat] { [CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, 1] }
    var description: String { "(\(red), \(green), \(blue))" }

    /// The most a channel differs.
    func distance(to other: Color) -> Int { max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue)) }
}

/// A surface's pixels from the top left one on.
private struct Pixels: Equatable {
    let width: Int, height: Int
    let values: [UInt32]

    init(_ surface: IOSurface) {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        (width, height) = (surface.width, surface.height)
        var values: [UInt32] = []
        for y in 0..<height {
            let row = (surface.baseAddress + y * surface.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            values.append(contentsOf: UnsafeBufferPointer(start: row, count: width))
        }
        self.values = values
    }

    subscript(x: Int, y: Int) -> Color { Color(values[y * width + x]) }

    func part(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> [UInt32] {
        (y..<y + height).flatMap { values[$0 * self.width + x ..< $0 * self.width + x + width] }
    }

    var isOpaque: Bool {
        values.withUnsafeBufferPointer { values in
            var all = UInt32.max
            for n in 0..<values.count { all &= values[n] }
            return all >> 24 == 255
        }
    }

    /// The smallest rectangle around all pixels that are not as in `other`; null if there are none.
    func changes(from other: Pixels) -> CGRect {
        var box = CGRect.null
        values.withUnsafeBufferPointer { a in
            other.values.withUnsafeBufferPointer { b in
                for y in 0..<height where memcmp(a.baseAddress! + y * width, b.baseAddress! + y * width, width * 4) != 0 {
                    var first = y * width, last = first + width - 1
                    while a[first] == b[first] { first += 1 }
                    while a[last] == b[last] { last -= 1 }
                    box = box.union(CGRect(x: first - y * width, y: y, width: last - first + 1, height: 1))
                }
            }
        }
        return box
    }
}
