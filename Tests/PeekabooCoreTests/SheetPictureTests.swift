import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// A photo decoded for paper (#133).
final class SheetPictureTests: XCTestCase {
    private var directory: URL!
    private var pool: PixelBufferPool!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        pool = PixelBufferPool(device: device, maxRetainedBytes: 0)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-sheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    /// An image with a colour per quarter: top left red, top right green, bottom left blue, bottom right grey; `clear`: the
    /// bottom right one is transparent.
    private func quarters(_ width: Int, _ height: Int, clear: Bool = false) throws -> CGImage {
        let info = clear ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: info.rawValue))
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        let colours: [(x: CGFloat, y: CGFloat, rgb: [CGFloat])] = [(0, h, [1, 0, 0]), (w, h, [0, 1, 0]), (0, 0, [0, 0, 1]),
                                                                   (w, 0, [0.5, 0.5, 0.5])]
        for (x, y, rgb) in colours {
            context.setFillColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        if clear { context.clear(CGRect(x: w, y: 0, width: w, height: h)) }
        return try XCTUnwrap(context.makeImage())
    }

    private func write(_ image: CGImage, _ name: String, _ type: UTType = .jpeg, orientation: Int = 1) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
                                                        kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// The sRGB colours in the middle of the quarters of `image` on white: top left, top right, bottom left, bottom right.
    private func colours(_ image: CGImage) throws -> [[Int]] {
        let (width, height) = (image.width, image.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return [(1, 1), (3, 1), (1, 3), (3, 3)].map { x, y in
            let p = (height * y / 4 * width + width * x / 4) * 4
            return (0..<3).map { Int(bytes[p + $0]) }
        }
    }

    private func assertSame(_ a: [[Int]], _ b: [[Int]], _ message: String, line: UInt = #line) {
        for (one, other) in zip(a.joined(), b.joined()) where abs(one - other) > 12 {
            return XCTFail("\(message): \(a), not \(b)", line: line)
        }
    }

    private func picture(_ url: URL, _ turn: CGImagePropertyOrientation = .up, longSide: Int) throws -> CGImage {
        let picture = SheetPicture(SheetPhoto(url: url, name: SheetName(""), turn: turn), decoder: ImageIODecoder(), pool: pool) { _ in longSide }
        return try XCTUnwrap(picture?.image())
    }

    /// Exactly the pixels asked for, also when the decode gives more, and never more than the photo has. They are asked for
    /// with the photo's size.
    func testThePictureIsAsLargeAsThePaperNeeds() throws {
        let large = try write(quarters(2400, 1600), "large.jpg"), small = try write(quarters(300, 200), "small.jpg")
        for longSide in [1000, 1201, 2400] {
            let image = try picture(large, longSide: longSide)
            XCTAssertEqual(image.width, longSide)
            XCTAssertEqual(Double(image.height), Double(longSide) * 2 / 3, accuracy: 1)
        }
        let image = try picture(small, longSide: 3000)
        XCTAssertEqual([image.width, image.height], [300, 200], "enlarged")
        for (turn, size) in [(CGImagePropertyOrientation.up, CGSize(width: 2400, height: 1600)),
                             (.right, CGSize(width: 1600, height: 2400))] {
            var asked: [CGSize] = []
            _ = SheetPicture(SheetPhoto(url: large, name: SheetName(""), turn: turn), decoder: ImageIODecoder(), pool: pool) {
                asked.append($0)
                return 100
            }
            XCTAssertEqual(asked, [size])
        }
    }

    /// A photo with an orientation of its own, in each of the eight turns it can have on screen: as ImageIO shows a file with
    /// that orientation.
    func testThePictureIsTurnedAsOnScreen() throws {
        let stored = try quarters(600, 400)
        let url = try write(stored, "turned.jpg", orientation: 6)
        // As it is shown before the user turns it.
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary
        func shown(_ url: URL) throws -> CGImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
        }
        let upright = try shown(url)
        XCTAssertEqual([upright.width, upright.height], [400, 600])
        for raw in 1...8 {
            let turn = try XCTUnwrap(CGImagePropertyOrientation(rawValue: UInt32(raw)))
            let expected = try shown(write(upright, "\(raw).jpg", orientation: raw))
            let image = try picture(url, turn, longSide: 600)
            XCTAssertEqual([image.width, image.height], [expected.width, expected.height], "turn \(raw)")
            assertSame(try colours(image), try colours(expected), "turn \(raw)")
        }
    }

    func testATransparentPNGPrintsOnWhite() throws {
        let url = try write(quarters(400, 300, clear: true), "clear.png", .png)
        let image = try picture(url, longSide: 400)
        assertSame(try colours(XCTUnwrap(SheetPicture.jpeg(image))),
                   [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]], "the transparent quarter")
    }

    func testAFileThatIsNoPhotoGivesNoPicture() throws {
        let url = directory.appendingPathComponent("text.jpg")
        try Data("not a photo".utf8).write(to: url)
        for url in [url, directory.appendingPathComponent("gone.jpg")] {
            XCTAssertNil(SheetPicture(SheetPhoto(url: url, name: SheetName("")), decoder: ImageIODecoder(), pool: pool) { _ in 400 })
        }
    }

    /// The PDF holds the picture's JPEG, not its pixels unpacked: a tenth of the bytes.
    func testAPDFHoldsTheJPEGItself() throws {
        let jpeg = try XCTUnwrap(SheetPicture.jpeg(quarters(1200, 800)))
        let url = directory.appendingPathComponent("page.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        SheetLayout().draw(SheetPhoto(url: url, name: SheetName("")), jpeg, in: box, into: pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        let document = try XCTUnwrap(CGPDFDocument(url as CFURL)), page = try XCTUnwrap(document.page(at: 1)?.dictionary)
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(page, "Resources", &resources))
        XCTAssertTrue(try CGPDFDictionaryGetDictionary(XCTUnwrap(resources), "XObject", &objects))
        nonisolated(unsafe) var formats: [CGPDFDataFormat] = []
        CGPDFDictionaryApplyBlock(try XCTUnwrap(objects), { _, object, _ in
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream {
                var format = CGPDFDataFormat.raw
                _ = CGPDFStreamCopyData(stream, &format)
                formats.append(format)
            }
            return true
        }, nil)
        XCTAssertEqual(formats, [.jpegEncoded])
    }
}
