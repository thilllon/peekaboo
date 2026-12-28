import CoreGraphics
import XCTest
@testable import PeekabooCore

/// Where photos lie on the pages of a print (#133).
final class SheetLayoutTests: XCTestCase {
    private let a4 = CGSize(width: 595, height: 842)

    /// The layout of `crops` and `turns`.
    private func layout(crops: Bool = false, turns: Bool = false) -> SheetLayout {
        var layout = SheetLayout()
        (layout.crops, layout.turns) = (crops, turns)
        return layout
    }

    func testEveryPhotoIsOnAPageOfItsOwn() {
        let layout = SheetLayout()
        XCTAssertEqual(layout.pages(of: 7), 7)
        XCTAssertEqual((0..<8).map { layout.photos(on: $0, of: 7) }, [0..<1, 1..<2, 2..<3, 3..<4, 4..<5, 5..<6, 6..<7, 7..<7])
    }

    /// As much is left out on opposite sides, however uneven the printer's own margins are, so that a photo is in the middle of
    /// the paper; a borderless paper is used whole, also one whose printable part is larger than it.
    func testTheAreaLeavesOutWhatThePrinterCannotPrint() {
        let uneven = CGRect(x: 18, y: 36, width: 595 - 18 - 12, height: 842 - 36 - 9)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: uneven), CGRect(x: 18, y: 36, width: 559, height: 770))
        let whole = CGRect(origin: .zero, size: a4)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: whole), whole)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: whole.insetBy(dx: -8, dy: -8)), whole)
    }

    /// The photo keeps its shape, in the middle of the cell: as large as fits in it, or as small as covers it.
    func testAPhotoIsWholeOrCoversItsCell() {
        for size in [CGSize(width: 3000, height: 2000), CGSize(width: 2000, height: 3000), CGSize(width: 900, height: 100)] {
            for crops in [false, true] {
                let place = layout(crops: crops).place(size, in: a4), picture = place.picture
                XCTAssertFalse(place.isTurned)
                XCTAssertEqual(place.box, CGRect(x: -297.5, y: -421, width: 595, height: 842))
                XCTAssertEqual(picture.width / picture.height, size.width / size.height, accuracy: 1e-6)
                XCTAssertEqual(picture.midX, 0, accuracy: 1e-6)
                XCTAssertEqual(picture.midY, 0, accuracy: 1e-6)
                let across = picture.width / place.box.width, up = picture.height / place.box.height
                XCTAssertEqual(crops ? min(across, up) : max(across, up), 1, accuracy: 1e-6, "\(size), crops \(crops)")
            }
        }
    }

    func testAPhotoIsTurnedOnlyWhenThatShowsMoreOfIt() {
        let landscape = CGSize(width: 3000, height: 2000), portrait = CGSize(width: 2000, height: 3000)
        let square = CGSize(width: 1000, height: 1000)
        for crops in [false, true] {
            let layout = layout(crops: crops, turns: true)
            XCTAssertTrue(layout.place(landscape, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(portrait, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(square, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(landscape, in: square).isTurned, "crops \(crops)")
            XCTAssertTrue(layout.place(portrait, in: CGSize(width: 842, height: 595)).isTurned, "crops \(crops)")
        }
        // Turned, the photo is in a cell on its side.
        let turned = layout(turns: true).place(landscape, in: a4)
        XCTAssertEqual(turned.box, CGRect(x: -421, y: -297.5, width: 842, height: 595))
        XCTAssertEqual(turned.picture.width, 842, accuracy: 1e-6)
    }

    /// Those of the preview suit a photo of any shape; those on paper are its own: a landscape photo on a portrait page has
    /// fewer than the page, on its side as many, a panorama that covers it more.
    func testThePixelsAreThoseOnPaper() {
        let landscape = CGSize(width: 3000, height: 2000)
        XCTAssertEqual(layout().pixels(in: a4, dpi: 300), 3509)
        XCTAssertEqual(layout(crops: true).pixels(in: a4, dpi: 300), 5263)
        XCTAssertEqual(layout().pixels(of: landscape, in: a4, dpi: 300), 2480)
        XCTAssertEqual(layout(turns: true).pixels(of: landscape, in: a4, dpi: 300), 3509)
        XCTAssertEqual(layout(crops: true).pixels(of: landscape, in: a4, dpi: 72), 1263)
        XCTAssertEqual(layout(crops: true).pixels(of: CGSize(width: 7000, height: 1000), in: a4, dpi: 72), 5894)
        XCTAssertEqual(layout(crops: true).pixels(of: CGSize(width: 90_000, height: 100), in: a4, dpi: 300), 16_384)
    }

    /// Without its picture a photo is a grey box of 3:2; a picture is cut at its cell's edge, and lies on its left side when it
    /// is turned.
    func testAPageIsDrawn() throws {
        /// A page of 60 × 90 points, 1 pixel each, white.
        func page(_ layout: SheetLayout, _ picture: CGImage?, in cell: CGRect) throws -> (Int, Int) -> [UInt8] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 90, bitsPerComponent: 8, bytesPerRow: 240,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 90))
            layout.draw(picture, in: cell, into: context)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            let pixels = Array(UnsafeBufferPointer(start: bytes, count: 240 * 90))
            return { x, y in Array(pixels[(y * 240 + x * 4)..<(y * 240 + x * 4 + 3)]) }  // y down
        }
        let white: [UInt8] = [255, 255, 255]
        let grey = try page(layout(), nil, in: CGRect(x: 0, y: 0, width: 60, height: 90))
        XCTAssertEqual(grey(30, 45), [235, 235, 235], "0.9 of Core Graphics' gray")
        XCTAssertEqual(grey(30, 20), white)
        XCTAssertEqual(grey(30, 70), white)
        // Left half red, right half blue.
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 150, height: 200))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 150, y: 0, width: 150, height: 200))
        let picture = try XCTUnwrap(context.makeImage())
        let cell = CGRect(x: 0, y: 0, width: 60, height: 60)  // the lower part of the page
        let cropped = try page(layout(crops: true), picture, in: cell)
        XCTAssertEqual(cropped(1, 60), [255, 0, 0])
        XCTAssertEqual(cropped(58, 60), [0, 0, 255])
        XCTAssertEqual(cropped(30, 28), white, "past the cell")
        // What is cut off is not in the picture, which is drawn as before.
        XCTAssertTrue(layout().cut(picture, to: cell.size) === picture)
        for (turns, shape) in [(false, [134, 200]), (true, [300, 200])] {
            let layout = layout(crops: true, turns: turns), size = CGSize(width: 60, height: 90)
            let cut = layout.cut(picture, to: size), page = try page(layout, cut, in: CGRect(origin: .zero, size: size))
            XCTAssertEqual([cut.width, cut.height], shape, "turns \(turns)")
            XCTAssertEqual(turns ? page(30, 88) : page(1, 45), [255, 0, 0], "turns \(turns)")
            XCTAssertEqual(turns ? page(30, 2) : page(58, 45), [0, 0, 255], "turns \(turns)")
        }
        let turned = try page(layout(turns: true), picture, in: CGRect(x: 0, y: 0, width: 60, height: 90))
        XCTAssertEqual(turned(30, 88), [255, 0, 0], "its left side is at the bottom")
        XCTAssertEqual(turned(30, 2), [0, 0, 255])
    }
}
