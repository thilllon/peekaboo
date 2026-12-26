import CoreGraphics
import ImageIO
import IOSurface
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// The pictures of lists and grids of photos (`Thumbnail`): from a rendition in the file where there is one, exactly as large
/// as their box holds, turned like the photo, in the layout Core Animation and the grid's tiles show as it is.
final class ThumbnailTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// A `width`×`height` image: one colour per quarter (top left red, top right green, bottom left blue, bottom right
    /// white), so a turn or a mirror shows.
    private func quarters(_ width: Int, _ height: Int, alpha: Bool = false) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: info)!
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        // CoreGraphics' origin is the bottom left: the top row is y = height.
        for (rect, rgb) in [(CGRect(x: 0, y: h, width: w, height: h), [1.0, 0, 0]), (CGRect(x: w, y: h, width: w, height: h), [0, 1.0, 0]),
                            (CGRect(x: 0, y: 0, width: w, height: h), [0, 0, 1.0]), (CGRect(x: w, y: 0, width: w, height: h), [1.0, 1, 1])] {
            context.setFillColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            context.fill(rect)
        }
        if alpha { context.clear(CGRect(x: 0, y: 0, width: 1, height: 1)) }
        return context.makeImage()!
    }

    @discardableResult
    private func write(_ image: CGImage, _ name: String, type: UTType = .jpeg, orientation: Int = 1,
                       embedThumbnail: Bool = false) -> URL {
        let url = directory.appendingPathComponent(name)
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        if type == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        if embedThumbnail { properties[kCGImageDestinationEmbedThumbnail] = true }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// The colour (r, g, b) of the shown pixel at fractions (`x`, `y`) of `image`, from the top left.
    private func colour(_ image: CGImage, _ x: Double, _ y: Double) -> [Int] {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let px = min(Int(x * Double(image.width)), image.width - 1), row = min(Int(y * Double(image.height)), image.height - 1)
        let p = (row * image.width + px) * 4
        return [Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2])]
    }

    /// Which quarter colour the pixel is closest to.
    private func quarter(_ image: CGImage, _ x: Double, _ y: Double) -> String {
        let c = colour(image, x, y)
        let names: [(String, [Int])] = [("red", [255, 0, 0]), ("green", [0, 255, 0]), ("blue", [0, 0, 255]), ("white", [255, 255, 255])]
        return names.min { a, b in
            zip(a.1, c).map { abs($0 - $1) }.reduce(0, +) < zip(b.1, c).map { abs($0 - $1) }.reduce(0, +)
        }!.0
    }

    private let list = PictureBox(width: 96, height: 96)
    /// A cell of the grid at 160 pt and 2x.
    private let cell = PictureBox(width: 296, height: 256)

    private func pool() throws -> PixelBufferPool {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        return PixelBufferPool(device: device)
    }

    /// The picture of `url` from its image, decoded.
    private func decode(_ url: URL, _ box: PictureBox) throws -> CGImage? {
        Thumbnail.decode(url, in: box, decoder: ImageIODecoder(), pool: try pool())
    }

    /// The picture of `url` from a rendition in the file, and whether it is sharp; nil when it has none.
    private func embedded(_ url: URL, _ box: PictureBox, sharp: Bool = false) -> (image: CGImage, isSharp: Bool)? {
        guard case .picture(let image, let isSharp) = Thumbnail.embedded(url, in: box, sharp: sharp) else { return nil }
        return (image, isSharp)
    }

    private func needsDecode(_ url: URL, _ box: PictureBox, sharp: Bool = false) -> Bool {
        if case .needsDecode = Thumbnail.embedded(url, in: box, sharp: sharp) { return true }
        return false
    }

    /// Every way there is to make the picture of a file: from a rendition in it, else from its image.
    private func picture(_ url: URL, _ box: PictureBox) throws -> CGImage? { try embedded(url, box)?.image ?? decode(url, box) }

    private func assertLayout(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(image.bitsPerComponent, 8, file: file, line: line)
        XCTAssertEqual(image.bitsPerPixel, 32, file: file, line: line)
        XCTAssertEqual(image.alphaInfo, .premultipliedFirst, file: file, line: line)
        XCTAssertEqual(image.bitmapInfo.intersection(.byteOrderMask), .byteOrder32Little, file: file, line: line)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3, file: file, line: line)
    }

    /// A picture has the photo's shape and all the pixels its box holds, small photos scaled up.
    func testPicturesFillTheirBoxInThePhotosShape() {
        for (box, photo, expected) in [(list, (6000, 4000), (96, 64)), (list, (4000, 6000), (64, 96)), (cell, (6000, 4000), (296, 197)),
                                       (cell, (4000, 6000), (171, 256)), (cell, (40, 20), (296, 148)), (list, (1, 1), (96, 96)),
                                       (list, (22705, 3184), (96, 13)), (list, (100_000, 1), (96, 1)), (list, (1, 100_000), (1, 96))] {
            let size = box.fit(photo.0, photo.1)
            XCTAssertEqual([size.width, size.height], [expected.0, expected.1], "\(photo) in \(box)")
        }
        // What a file or a view says is never a crash.
        XCTAssertEqual(PictureBox(width: 0, height: -5), PictureBox(width: 1, height: 1))
        XCTAssertEqual(list.fit(0, 0).width, 96)
    }

    func testAJPEGWithAnEmbeddedThumbnailUsesIt() throws {
        let url = write(quarters(3000, 2000), "embedded.jpg", embedThumbnail: true)
        let made = try XCTUnwrap(embedded(url, list))
        XCTAssertTrue(made.isSharp)
        XCTAssertEqual([made.image.width, made.image.height], [96, 64])
        assertLayout(made.image)
        XCTAssertEqual(quarter(made.image, 0.1, 0.1), "red")
        XCTAssertEqual(quarter(made.image, 0.9, 0.9), "white")
        // In a larger box it is a first picture, of the size the sharp one will have, and there is no sharp one in the file.
        let blurred = try XCTUnwrap(embedded(url, cell))
        XCTAssertFalse(blurred.isSharp)
        XCTAssertEqual([blurred.image.width, blurred.image.height], [296, 197])
        XCTAssertTrue(needsDecode(url, cell, sharp: true))
        let sharp = try XCTUnwrap(decode(url, cell))
        XCTAssertEqual([sharp.width, sharp.height], [296, 197])
    }

    /// A HEIC's thumbnail item is its embedded preview; without one the image is decoded.
    func testAHEICUsesItsThumbnailItem() throws {
        guard (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(UTType.heic.identifier) else {
            throw XCTSkip("no HEIC encoder")
        }
        for embed in [true, false] {
            let url = write(quarters(1200, 800), "photo-\(embed).heic", type: .heic, embedThumbnail: embed)
            XCTAssertEqual(needsDecode(url, list), !embed)
            let made = try XCTUnwrap(picture(url, list))
            XCTAssertEqual([made.width, made.height], [96, 64])
            assertLayout(made)
            XCTAssertEqual(quarter(made, 0.9, 0.1), "green")
            // The item has too few pixels for a large box, and there is no other.
            let large = PictureBox(width: 1000, height: 1000)
            if embed { XCTAssertEqual(try XCTUnwrap(embedded(url, large)).isSharp, false) }
            XCTAssertTrue(needsDecode(url, large, sharp: true))
        }
    }

    /// A file with nothing embedded, whatever its format, layout and size, is decoded; small images and those of one pixel are
    /// scaled up to the box. The first picture of an animation. Garbage and a missing file give none.
    func testAnImageWithoutAThumbnailIsMadeFromTheImage() throws {
        for (name, type) in [("plain.jpg", UTType.jpeg), ("plain.png", .png), ("plain.tiff", .tiff), ("plain.gif", .gif), ("plain.bmp", .bmp)] {
            let url = write(quarters(1200, 800), name, type: type)
            XCTAssertTrue(needsDecode(url, list), name)
            for (box, expected) in [(list, [96, 64]), (cell, [296, 197])] {
                let made = try XCTUnwrap(decode(url, box), name)
                XCTAssertEqual([made.width, made.height], expected, name)
                assertLayout(made)
                XCTAssertEqual(quarter(made, 0.1, 0.9), "blue", name)
                XCTAssertEqual(quarter(made, 0.9, 0.1), "green", name)
            }
        }
        for (name, image, expected) in [("small.png", quarters(40, 20, alpha: true), [96, 48]), ("dot.png", quarters(1, 1), [96, 96]),
                                        ("dot.jpg", quarters(1, 1), [96, 96]), ("line.png", quarters(3000, 2), [96, 1])] {
            let url = write(image, name, type: name.hasSuffix("png") ? .png : .jpeg)
            let made = try XCTUnwrap(decode(url, list), name)
            XCTAssertEqual([made.width, made.height], expected, name)
            assertLayout(made)
        }
        let animation = directory.appendingPathComponent("moving.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(animation as CFURL, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(destination, quarters(300, 200), nil)
        CGImageDestinationAddImage(destination, quarters(300, 200).cropping(to: CGRect(x: 0, y: 0, width: 150, height: 100))!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let first = try XCTUnwrap(decode(animation, list))
        XCTAssertEqual([first.width, first.height], [96, 64])
        XCTAssertEqual(quarter(first, 0.9, 0.9), "white", "not the animation's first picture")

        let garbage = directory.appendingPathComponent("garbage.jpg")
        try Data("not an image".utf8).write(to: garbage)
        for url in [directory.appendingPathComponent("missing.jpg"), garbage] {
            guard case .unreadable = Thumbnail.embedded(url, in: list) else { return XCTFail("\(url.lastPathComponent) was readable") }
            XCTAssertNil(try decode(url, list))
        }
    }

    /// A picture in 32-bit floats (float TIFF, OpenEXR) has no layout the renderer reads and an extended-range colour space, which
    /// has no 8-bit bitmap: it is converted, for the thumbnail and for the viewer's tiers.
    func testA32BitFloatImageGivesAPicture() throws {
        let spaces = [CGColorSpace.sRGB, CGColorSpace.extendedLinearSRGB, CGColorSpace.linearDisplayP3, CGColorSpace.extendedLinearITUR_2020]
        for (type, name) in [("public.tiff", "tiff"), ("com.ilm.openexr-image", "exr")] {
            guard (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(type) else { continue }
            for (i, space) in spaces.enumerated() {
                let context = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 32, bytesPerRow: 0,
                                                      space: CGColorSpace(name: space)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                                                        | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                context.draw(quarters(1200, 800), in: CGRect(x: 0, y: 0, width: 1200, height: 800))
                let url = write(try XCTUnwrap(context.makeImage()), "float\(i).\(name)", type: try XCTUnwrap(UTType(type)))
                XCTAssertTrue(needsDecode(url, list))
                let made = try XCTUnwrap(decode(url, list), "\(name) in \(space)")
                XCTAssertEqual([made.width, made.height], [96, 64])
                assertLayout(made)
                for (x, y, expected) in [(0.2, 0.2, [255, 0, 0]), (0.8, 0.2, [0, 255, 0]), (0.2, 0.8, [0, 0, 255]), (0.8, 0.8, [255, 255, 255])] {
                    for (channel, value) in zip(colour(made, x, y), expected) {
                        XCTAssertLessThanOrEqual(abs(channel - value), 6, "\(name) in \(space) at \(x), \(y)")
                    }
                }
                for tier in [Tier.preview, .screen] {
                    let decoded = try ImageIODecoder().decode(url, tier: tier, targetLongSide: 512, pool: pool())
                    XCTAssertEqual(quarter(try XCTUnwrap(Thumbnail.make(from: decoded, in: list)), 0.8, 0.2), "green", "\(name) \(tier)")
                }
            }
        }
    }

    /// The pixels a file cut short (one that is still being copied) does not have are black, in its thumbnail and in the viewer's
    /// tiers: never those of the photo decoded before it, whose buffer it takes from the pool.
    func testAFileCutShortShowsNothingOfAnotherPhoto() throws {
        func plain(_ gray: Bool, _ rgb: [CGFloat]) -> CGImage {
            let space = gray ? CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)! : CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(data: nil, width: 1800, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
            // Noise, so that the bytes are spread over the picture's rows.
            var random = SplitMix(state: 7)
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self), pixel = gray ? 1 : 4
            for y in 0..<1200 {
                for x in 0..<1800 {
                    for c in 0..<min(pixel, 3) {
                        bytes[y * context.bytesPerRow + x * pixel + c] = UInt8(rgb[c] * 200) + UInt8(random.next() & 31)
                    }
                }
            }
            return context.makeImage()!
        }
        var types: [(name: String, type: UTType, gray: Bool)] = [("colour.png", .png, false), ("gray.png", .png, true)]
        if (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(UTType.heic.identifier) { types.append(("photo.heic", .heic, false)) }
        for (name, type, gray) in types {
            let whole = write(plain(gray, [1, 0, 0]), "whole-" + name, type: type)  // red, or white
            let other = write(plain(gray, [0, 0, 1]), "other-" + name, type: type)  // blue, or black
            let bytes = try Data(contentsOf: other)
            let cut = try write(bytes.prefix(bytes.count * 6 / 10), "cut-" + name)
            let pool = try pool(), decoder = ImageIODecoder()
            func brightest(_ image: CGImage) -> Int {
                (0..<20).map { y in (0..<20).map { x in colour(image, Double(x) / 20 + 0.02, Double(y) / 20 + 0.02)[0] }.max()! }.max()!
            }
            for box in [list, PictureBox(width: 600, height: 600)] {
                let first = try XCTUnwrap(Thumbnail.decode(whole, in: box, decoder: decoder, pool: pool))
                XCTAssertGreaterThan(brightest(first), 180, name)
                guard let picture = Thumbnail.decode(cut, in: box, decoder: decoder, pool: pool) else { continue }
                XCTAssertLessThan(brightest(picture), 60, "\(name) in \(box): the photo before it shows")
            }
            for tier in [Tier.preview, .screen, .full] {
                _ = try decoder.decode(whole, tier: tier, targetLongSide: 1000, pool: pool)
                guard let decoded = try? decoder.decode(cut, tier: tier, targetLongSide: 1000, pool: pool),
                      let picture = Thumbnail.make(from: decoded, in: cell) else { continue }
                XCTAssertLessThan(brightest(picture), 60, "\(name), \(tier): the photo before it shows")
            }
        }
    }

    /// Turned like the photo (EXIF orientation 6: shown rotated a quarter turn clockwise, and 7: that mirrored), from the
    /// embedded thumbnail and from the image alike.
    func testTheThumbnailIsTurnedLikeThePhoto() throws {
        for embed in [true, false] {
            for (orientation, topLeft) in [(6, "blue"), (7, "white")] {
                let url = write(quarters(1200, 800), "turned-\(embed)-\(orientation).jpg", orientation: orientation, embedThumbnail: embed)
                XCTAssertEqual(needsDecode(url, list), !embed)
                let made = try XCTUnwrap(picture(url, list))
                XCTAssertEqual([made.width, made.height], [64, 96], "not turned (embedded: \(embed))")
                XCTAssertEqual(quarter(made, 0.1, 0.1), topLeft, "embedded: \(embed), orientation \(orientation)")
                XCTAssertEqual(quarter(made, 0.9, 0.9), topLeft == "blue" ? "green" : "red", "embedded: \(embed), orientation \(orientation)")
            }
        }
    }

    /// `draw` turns pixels for each of the 8 EXIF orientations exactly as ImageIO's own transform does (it turns the
    /// renditions of a CR3, which carry no orientation of their own).
    func testDrawTurnsLikeImageIOForEveryOrientation() throws {
        let image = quarters(60, 40)
        for orientation in 1...8 {
            let url = write(image, "o\(orientation).tiff", type: .tiff, orientation: orientation)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 60]
            let reference = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
            let stored = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let turned = try XCTUnwrap(Thumbnail.draw(stored, size: (reference.width, reference.height),
                                                      orientation: CGImagePropertyOrientation(rawValue: UInt32(orientation))!))
            XCTAssertEqual([turned.width, turned.height], [reference.width, reference.height], "orientation \(orientation)")
            for (x, y) in [(0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)] {
                XCTAssertEqual(quarter(turned, x, y), quarter(reference, x, y), "orientation \(orientation) at \(x), \(y)")
            }
        }
    }

    /// Cameras letterbox the 160×120 EXIF thumbnail of a 3:2 photo with black bars: the middle is kept, at the photo's
    /// aspect ratio (turned photos too).
    func testALetterboxedEXIFThumbnailIsTrimmed() throws {
        // ImageIO hands over the thumbnail turned like the photo: 120×160 for a photo shown upright.
        for (orientation, bars, expected) in [(1, quarters(160, 120), [160, 107]), (6, quarters(120, 160), [107, 160])] {
            let photo = write(quarters(300, 200), "photo-\(orientation).jpg", orientation: orientation)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(photo as CFURL, nil))
            let trimmed = Thumbnail.trimmed(bars, to: try XCTUnwrap(Thumbnail.Photo(source, 0)))
            XCTAssertEqual([trimmed.width, trimmed.height], expected, "orientation \(orientation)")
        }
        // A thumbnail of the photo's own shape is kept as it is.
        let photo = write(quarters(300, 200), "fits.jpg")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(photo as CFURL, nil))
        let fitting = quarters(150, 100)
        XCTAssertTrue(Thumbnail.trimmed(fitting, to: try XCTUnwrap(Thumbnail.Photo(source, 0))) === fitting)
    }

    // MARK: Previews appended to a JPEG

    /// A JPEG of one colour.
    private func flat(_ width: Int, _ height: Int, _ rgb: [CGFloat], space: CFString = CGColorSpace.sRGB, orientation: Int = 1,
                      embedThumbnail: Bool = false) throws -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: space)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: CGColorSpace(name: space)!, components: rgb + [1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try Data(contentsOf: write(context.makeImage()!, "flat.jpg", orientation: orientation, embedThumbnail: embedThumbnail))
    }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// Cameras append 640–1,920 px previews to a JPEG (MPF): the smallest of the photo's shape and with enough pixels gives the
    /// sharp picture, where the EXIF thumbnail, which gives the first one, has too few; without that thumbnail the smallest of
    /// them all gives the first one. One of another shape (a letterboxed one) is not used.
    func testAPreviewAppendedToAJPEGGivesTheSharpPicture() throws {
        let previews: [(type: UInt32, jpeg: Data)] = [(0x010002, try flat(1920, 1280, [0, 0, 1])), (0x010001, try flat(150, 100, [1, 1, 1])),
                                                      (0x010001, try flat(640, 480, [0, 0, 0])), (0x010001, try flat(720, 480, [0, 1, 0]))]
        let url = try write(DecodePreviewTests.mpfFile(primary: flat(3000, 2000, [1, 0, 0], embedThumbnail: true), secondaries: previews),
                            "camera.jpg")
        let first = try XCTUnwrap(embedded(url, cell)), sharp = try XCTUnwrap(embedded(url, cell, sharp: true))
        XCTAssertFalse(first.isSharp)
        XCTAssertTrue(sharp.isSharp)
        XCTAssertEqual(quarter(first.image, 0.5, 0.5), "red", "the first picture is not the EXIF thumbnail's")
        XCTAssertEqual(quarter(sharp.image, 0.5, 0.5), "green", "not the smallest preview that is large enough and of the photo's shape")
        for made in [first, sharp] {
            XCTAssertEqual([made.image.width, made.image.height], [296, 197])
            assertLayout(made.image)
        }
        let huge = PictureBox(width: 1500, height: 1500)
        XCTAssertEqual(try quarter(XCTUnwrap(embedded(url, huge, sharp: true)).image, 0.5, 0.5), "blue")
        XCTAssertTrue(needsDecode(url, PictureBox(width: 2900, height: 2900), sharp: true))

        let bare = try write(DecodePreviewTests.mpfFile(primary: flat(3000, 2000, [1, 0, 0]), secondaries: Array(previews.dropFirst())),
                             "bare.jpg")
        let small = try XCTUnwrap(embedded(bare, cell))
        XCTAssertEqual(quarter(small.image, 0.1, 0.1), "white")
        XCTAssertFalse(small.isSharp)
        let other = try write(DecodePreviewTests.mpfFile(primary: flat(3000, 2000, [1, 0, 0]), secondaries: [previews[2]]), "other.jpg")
        XCTAssertTrue(needsDecode(other, cell), "a preview of another shape was used")
    }

    /// An appended preview carries neither the photo's orientation nor its colour space: the photo's apply.
    func testAnAppendedPreviewIsTurnedAndColouredLikeThePhoto() throws {
        let preview = try Data(contentsOf: write(quarters(960, 640), "preview.jpg"))
        let turned = try write(DecodePreviewTests.mpfFile(primary: flat(3000, 2000, [1, 0, 0], orientation: 7),
                                                          secondaries: [(0x010001, preview)]), "turned.jpg")
        let made = try XCTUnwrap(embedded(turned, cell, sharp: true)).image
        XCTAssertEqual([made.width, made.height], [171, 256])
        XCTAssertEqual(quarter(made, 0.1, 0.1), "white")
        XCTAssertEqual(quarter(made, 0.9, 0.9), "red")

        let vivid = try write(DecodePreviewTests.mpfFile(primary: flat(3000, 2000, [0, 1, 0], space: CGColorSpace.displayP3),
                                                         secondaries: [(0x010001, try flat(960, 640, [0, 1, 0]))]), "vivid.jpg")
        let green = try XCTUnwrap(embedded(vivid, cell, sharp: true)).image
        // Display P3's green as stored in the picture; sRGB's would be (117, 251, 76).
        let bytes = try XCTUnwrap(green.dataProvider?.data as Data?), p = green.bytesPerRow * 100 + 4 * 100
        XCTAssertEqual(Double(bytes[p + 2]), 0, accuracy: 12, "not in the photo's colours")
        XCTAssertEqual(Double(bytes[p + 1]), 255, accuracy: 6)
    }

    /// Where a preview lies, how long and how large it is, is what the file says: an index that points past the end, into the
    /// photo or at nothing, or a file cut short, asks for a decode, and no mutation of a file makes a picture that is not of its box.
    func testALyingOrCutIndexIsNotTrusted() throws {
        let preview = try flat(960, 640, [0, 1, 0])
        let good = try [UInt8](DecodePreviewTests.mpfFile(primary: flat(1200, 800, [1, 0, 0]), secondaries: [(0x010001, preview)]))
        XCTAssertNotNil(embedded(try write(Data(good), "good.jpg"), cell, sharp: true))
        // The second entry of the index: its size at +4, its offset at +8.
        let mark = try XCTUnwrap(good.indices.first { good[$0...].starts(with: Array("MPF\0".utf8)) })
        let entry = mark + 4 + 8 + 2 + 3 * 12 + 4 + 16
        XCTAssertEqual(Int(good[entry + 6]) << 8 | Int(good[entry + 7]), preview.count & 0xFFFF)
        func lying(_ name: String, size: UInt32? = nil, offset: UInt32? = nil, keep: Int? = nil) throws -> URL {
            var bytes = good
            func put(_ value: UInt32, at place: Int) { for i in 0..<4 { bytes[place + i] = UInt8(value >> (24 - 8 * i) & 0xFF) } }
            if let size { put(size, at: entry + 4) }
            if let offset { put(offset, at: entry + 8) }
            return try write(Data(bytes.prefix(keep ?? bytes.count)), name)
        }
        // One with a thumbnail in its own metadata, whose end-of-image marker is not the preview's.
        let nested = try flat(960, 640, [0, 1, 0], embedThumbnail: true)
        func appended(_ bytes: Data, _ name: String) throws -> URL {
            try write(DecodePreviewTests.mpfFile(primary: flat(1200, 800, [1, 0, 0]), secondaries: [(0x010001, bytes)]), name)
        }
        func zeroed(_ bytes: Data, from start: Int) -> Data { bytes.prefix(start) + Data(count: bytes.count - start) }
        let scans = try XCTUnwrap(nested.withUnsafeBytes { JPEGScan.scan(bytes: $0) }).headerLength
        XCTAssertNotNil(nested.prefix(scans).range(of: Data([0xFF, 0xD9])), "no thumbnail in the preview's metadata")
        for (name, whole) in [("padded with zeros", nested + Data(count: 5000)), ("padded with ones", nested + Data(repeating: 0xFF, count: 7))] {
            XCTAssertNotNil(embedded(try appended(whole, "padded.jpg"), cell, sharp: true), name)
        }
        for (name, url) in [("too short", try lying("j.jpg", size: UInt32(preview.count - 3))),
                            ("half as long", try appended(nested.prefix((scans + nested.count) / 2), "k.jpg")),
                            ("not written to its end", try appended(zeroed(nested, from: (3 * scans + nested.count) / 4), "l.jpg")),
                            ("past the end", try lying("a.jpg", offset: UInt32(good.count))), ("far past the end", try lying("b.jpg", offset: .max)),
                            ("nothing", try lying("c.jpg", size: 0)), ("too long", try lying("d.jpg", size: .max)),
                            ("longer than the file", try lying("e.jpg", size: UInt32(good.count))),
                            ("into the photo", try lying("f.jpg", offset: 700)), ("overflowing", try lying("g.jpg", size: .max, offset: .max)),
                            ("cut inside the preview", try lying("h.jpg", keep: good.count - preview.count / 2)),
                            ("cut at the preview", try lying("i.jpg", keep: good.count - preview.count))] {
            XCTAssertTrue(needsDecode(url, cell, sharp: true), "\(name): a preview was made")
            // Nor is it the viewer's: its first tier is then made of the photo.
            let tier = try ImageIODecoder().decode(url, tier: .preview, targetLongSide: 1024, pool: pool())
            XCTAssertEqual(quarter(try XCTUnwrap(Thumbnail.make(from: tier, in: cell)), 0.5, 0.9), "red", "\(name): the viewer shows the preview")
        }

        var random = SplitMix(state: 115)
        var made = 0
        for round in 0..<600 {
            var bytes = good
            // In the segments before the photo, where every offset, count and size is, or at the preview's own header.
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                let header = Bool.random(using: &random) ? entry + 16 : good.count - preview.count + 600
                let place = max(2, header - Int.random(in: 1...(header < 1000 ? header - 2 : 600), using: &random))
                bytes[place] = [0, 1, 0x7F, 0x80, 0xFF, UInt8.random(in: 0...255, using: &random)].randomElement(using: &random)!
            }
            if round % 5 == 0 { bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &random))) }
            let url = try write(Data(bytes), "mutated.jpg")
            for sharp in [false, true] {
                guard let picture = embedded(url, cell, sharp: sharp) else { continue }
                made += 1
                XCTAssertTrue((1...296).contains(picture.image.width) && (1...256).contains(picture.image.height), "round \(round)")
            }
        }
        XCTAssertGreaterThan(made, 100, "the mutations break every file: they test nothing")
    }

    /// `reduced` decodes no more than the picture needs: a progressive JPEG's DC scan alone where an eighth is enough (the other
    /// scans cost seven times as much), a TIFF at the size asked for.
    func testADecodeForAThumbnailIsAsSmallAsItMayBe() throws {
        let pool = try pool(), decoder = ImageIODecoder()
        let progressive = directory.appendingPathComponent("progressive.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(progressive as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let context = CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 12000,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(quarters(3000, 2000), in: CGRect(x: 0, y: 0, width: 3000, height: 2000))
        // Noise, which is in the other scans.
        var random = SplitMix(state: 1)
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: 12000 * 2000, by: 4) { bytes[i + 1] = bytes[i + 1] / 2 + UInt8(random.next() & 63) }
        CGImageDestinationAddImage(destination, context.makeImage()!, [
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertEqual(try XCTUnwrap(JPEGScan.scan(url: progressive)).coding, .progressive)
        // Reduced by ImageIO, whose thumbnail reads that scan alone too; larger, by the viewer's decoder.
        for (longSide, expected) in [(96, 96), (375, 375), (376, 750)] {
            let decoded = try decoder.reduced(progressive, longSide: longSide, pool: pool)
            XCTAssertEqual(decoded.pixels.width, expected, "for \(longSide) px")
            XCTAssertEqual([decoded.fullWidth, decoded.fullHeight], [3000, 2000])
        }
        XCTAssertEqual(quarter(try XCTUnwrap(decode(progressive, cell)), 0.1, 0.9), "blue")
        func cpu(_ body: () throws -> DecodedImage) rethrows -> Double {
            try (0..<3).map { _ in
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                _ = try body()
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e6
            }.min()!
        }
        let all = try cpu { try decoder.decode(progressive, tier: .screen, targetLongSide: 96, pool: pool) }
        let first = try cpu { try decoder.reduced(progressive, longSide: 96, pool: pool) }
        print(String(format: "progressive JPEG at an eighth: %.1f ms CPU from every scan, %.1f ms from the first", all, first))
        XCTAssertLessThan(first, all / 2, "every scan was decoded")
    }

    /// The whole file is asked of the disk before it is decoded: read page by page, a file the thumbnail thread needs waits for
    /// everything else that reads.
    func testTheFileIsReadAheadOfItsDecode() throws {
        /// Reads nothing of the file, and records whether it comes into the page cache all the same.
        final class Waiting: ImageDecoder, @unchecked Sendable {
            var resident = 0.0
            func probe(_ url: URL) throws -> ImageInfo { throw DecodeError.unreadable("") }
            func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { .cpu }
            func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
                let end = Date().addingTimeInterval(5)
                while resident < 1, Date() < end { resident = ThumbnailTests.resident(url) }
                throw DecodeError.unreadable("")
            }
        }
        var random = SplitMix(state: 3)
        let bytes = Data((0..<(3 << 17)).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } })
        let original = try write(bytes, "original.tiff"), url = directory.appendingPathComponent("photo.tiff")
        // A clone is not in the page cache.
        guard clonefile(original.path, url.path, 0) == 0, Self.resident(url) == 0 else { throw XCTSkip("no file that is not cached") }
        let decoder = Waiting()
        XCTAssertNil(Thumbnail.decode(url, in: list, decoder: decoder, pool: try pool()))
        XCTAssertEqual(decoder.resident, 1, "the file was not read ahead")
    }

    /// The share of the file's pages in the page cache.
    private static func resident(_ url: URL) -> Double {
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_size > 0,
              let map = mmap(nil, Int(info.st_size), PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return -1 }
        defer { munmap(map, Int(info.st_size)) }
        var pages = [CChar](repeating: 0, count: (Int(info.st_size) + Int(getpagesize()) - 1) / Int(getpagesize()))
        guard mincore(map, Int(info.st_size), &pages) == 0 else { return -1 }
        return Double(pages.filter { $0 & CChar(MINCORE_INCORE) != 0 }.count) / Double(pages.count)
    }

    /// A file the viewer's paths would decode twice, the first time for nothing, or on the CPU at a larger size, is reduced by
    /// ImageIO to the size asked for: gray and interlaced PNGs, CMYK and gray progressive JPEGs, TIFFs. The own PNG decoder and
    /// the hardware's JPEG engines do the rest, at the power of two that covers it.
    func testOnlyWhatTheViewersDecoderReadsAtOnceGoesThroughIt() throws {
        let pool = try pool(), decoder = ImageIODecoder()
        func drawn(_ space: CFString, _ info: UInt32, bits: Int = 8) -> CGImage {
            let context = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: bits, bytesPerRow: 0,
                                    space: CGColorSpace(name: space)!, bitmapInfo: info)!
            context.draw(quarters(1200, 800), in: CGRect(x: 0, y: 0, width: 1200, height: 800))
            return context.makeImage()!
        }
        let gray = drawn(CGColorSpace.genericGrayGamma2_2, CGImageAlphaInfo.none.rawValue)
        let deep = drawn(CGColorSpace.genericGrayGamma2_2, CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue, bits: 16)
        let cmyk = drawn(CGColorSpace.genericCMYK, CGImageAlphaInfo.none.rawValue)
        func file(_ image: CGImage, _ name: String, _ type: UTType, _ properties: [CFString: Any]) -> URL {
            let url = directory.appendingPathComponent(name)
            let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return url
        }
        let progressive = [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]]
        let interlaced = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]]
        for (url, expected) in [(file(gray, "gray.png", .png, [:]), 96), (file(deep, "deep.png", .png, [:]), 96),
                                (file(quarters(1200, 800), "interlaced.png", .png, interlaced), 96),
                                (file(cmyk, "cmyk.jpg", .jpeg, [:]), 96), (file(gray, "progressive.jpg", .jpeg, progressive), 96),
                                (file(quarters(1200, 800), "photo.tiff", .tiff, [:]), 96),
                                (file(quarters(1200, 800), "photo.png", .png, [:]), 150), (file(gray, "gray.jpg", .jpeg, [:]), 300),
                                (file(quarters(1200, 800), "photo.jpg", .jpeg, [:]), 300)] {
            XCTAssertEqual(try decoder.reduced(url, longSide: 96, pool: pool).pixels.width, expected, url.lastPathComponent)
            XCTAssertNotNil(Thumbnail.decode(url, in: list, decoder: decoder, pool: pool), url.lastPathComponent)
        }
        func scan(_ components: Int = 3, _ lumaH: Int = 2, _ lumaV: Int = 2, precision: Int = 8, adobe: Int? = nil,
                  coding: JPEGScan.Coding = .baseline) -> JPEGScan {
            JPEGScan(coding: coding, width: 6000, height: 4000, components: components, precision: precision, lumaH: lumaH, lumaV: lumaV,
                     adobeTransform: adobe)
        }
        for scan in [scan(), scan(3, 2, 1), scan(3, 1, 1), scan(3, 1, 1, adobe: 1), scan(1, 1, 1)] {
            XCTAssertTrue(ImageIODecoder.hasHardwareDecode(scan), scan.formatName)
        }
        for scan in [scan(3, 1, 2), scan(3, 4, 1), scan(3, 1, 1, adobe: 0), scan(3, 2, 2, precision: 12), scan(4, 1, 1),
                     scan(coding: .progressive), scan(coding: .arithmetic)] {
            XCTAssertFalse(ImageIODecoder.hasHardwareDecode(scan), scan.formatName)
        }
    }

    /// The viewer's preview of a file (a `PixelBuffer`, in each 8- and 16-bit layout the decoders hand over) makes the
    /// thumbnail without the file, turned by its orientation; the padding byte of an opaque buffer is ignored. HDR
    /// pixels make none (the file then does).
    func testThePreviewOfTheViewerMakesTheThumbnail() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let image = quarters(64, 40)
        for layout in [PixelLayout.rgba8, .bgra8, .argb8, .rgba16] {
            let pixels = try XCTUnwrap(pool.make(width: 64, height: 40, layout: layout, alpha: .opaque, colorSpace: space))
            let context = try XCTUnwrap(pixels.makeContext(), "\(layout)")
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 40))
            // Opaque: whatever the fourth component holds is padding.
            let base = pixels.baseAddress.assumingMemoryBound(to: UInt8.self)
            for y in 0..<40 {
                for x in 0..<64 {
                    let p = y * pixels.bytesPerRow + x * layout.bytesPerPixel
                    switch layout {
                    case .argb8: base[p] = 0
                    case .rgba16: base[p + 6] = 0; base[p + 7] = 0
                    default: base[p + 3] = 0
                    }
                }
            }
            for orientation in [CGImagePropertyOrientation.up, .right] {
                let turned = orientation == .right
                let decoded = DecodedImage(pixels: pixels, tier: .preview, fullWidth: turned ? 40 : 64, fullHeight: turned ? 64 : 40,
                                           orientation: orientation, isHDR: false, decodeNanos: 0)
                XCTAssertTrue(Thumbnail.canMake(from: decoded), "\(layout)")
                let made = try XCTUnwrap(Thumbnail.make(from: decoded, in: list), "\(layout)")
                assertLayout(made)
                XCTAssertEqual([made.width, made.height], turned ? [60, 96] : [96, 60], "\(layout)")
                XCTAssertEqual(quarter(made, turned ? 0.8 : 0.2, 0.2), "red", "\(layout) \(orientation)")
                XCTAssertEqual(quarter(made, turned ? 0.2 : 0.8, 0.8), "white", "\(layout) \(orientation)")
            }
        }
        // HDR, and half floats even when not HDR: none, and `canMake` says so (the list then asks the file).
        let hdr = try XCTUnwrap(pool.make(width: 8, height: 8, layout: .rgba16f, alpha: .opaque,
                                          colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!))
        for isHDR in [true, false] {
            let decoded = DecodedImage(pixels: hdr, tier: .preview, fullWidth: 8, fullHeight: 8, orientation: .up,
                                       isHDR: isHDR, decodeNanos: 0)
            XCTAssertFalse(Thumbnail.canMake(from: decoded), "HDR \(isHDR)")
            XCTAssertNil(Thumbnail.make(from: decoded, in: list), "HDR \(isHDR)")
        }
        let sdr = try XCTUnwrap(pool.make(width: 8, height: 8, layout: .bgra8, alpha: .opaque, colorSpace: space))
        XCTAssertFalse(Thumbnail.canMake(from: DecodedImage(pixels: sdr, tier: .screen, fullWidth: 8, fullHeight: 8,
                                                            orientation: .up, isHDR: true, decodeNanos: 0)))
    }

    /// A large tier (a screen tier: here 3000×1800) is reduced by sampling before CoreGraphics finishes it, in every layout
    /// the decoders hand over, turned by its orientation; a pattern finer than the samples' spacing averages to its mean
    /// instead of aliasing to one of its colours.
    func testALargeTierIsSampledInEveryLayout() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let image = quarters(3000, 1800)
        for layout in [PixelLayout.rgba8, .bgra8, .argb8, .rgba16, .bgr10a2] {
            let pixels = try XCTUnwrap(pool.make(width: 3000, height: 1800, layout: layout, alpha: .opaque, colorSpace: space))
            if layout == .bgr10a2 {
                // Quarters packed by hand (CoreGraphics draws no 10-bit context): top left red, top right green, bottom
                // left blue, bottom right white.
                for y in 0..<1800 {
                    for x in 0..<3000 {
                        let (r, g, b): (UInt32, UInt32, UInt32) = switch (x < 1500, y < 900) {
                        case (true, true): (1023, 0, 0)
                        case (false, true): (0, 1023, 0)
                        case (true, false): (0, 0, 1023)
                        case (false, false): (1023, 1023, 1023)
                        }
                        pixels.baseAddress.storeBytes(of: (r << 20 | g << 10 | b).littleEndian,
                                                      toByteOffset: y * pixels.bytesPerRow + x * 4, as: UInt32.self)
                    }
                }
            } else {
                try XCTUnwrap(pixels.makeContext(), "\(layout)").draw(image, in: CGRect(x: 0, y: 0, width: 3000, height: 1800))
            }
            for orientation in [CGImagePropertyOrientation.up, .right] {
                let turned = orientation == .right
                let decoded = DecodedImage(pixels: pixels, tier: .screen, fullWidth: turned ? 3600 : 6000,
                                           fullHeight: turned ? 6000 : 3600, orientation: orientation, isHDR: false, decodeNanos: 0)
                let made = try XCTUnwrap(Thumbnail.make(from: decoded, in: list), "\(layout)")
                assertLayout(made)
                XCTAssertEqual([made.width, made.height], turned ? [58, 96] : [96, 58], "\(layout) \(orientation)")
                XCTAssertEqual(quarter(made, turned ? 0.8 : 0.2, 0.2), "red", "\(layout) \(orientation)")
                XCTAssertEqual(quarter(made, turned ? 0.8 : 0.2, 0.8), turned ? "green" : "blue", "\(layout) \(orientation)")
                XCTAssertEqual(quarter(made, turned ? 0.2 : 0.8, 0.8), "white", "\(layout) \(orientation)")
            }
        }
        // One-pixel stripes of black and white: a thumbnail of mid grey, not of either.
        let stripes = try XCTUnwrap(pool.make(width: 2000, height: 1200, layout: .bgra8, alpha: .opaque, colorSpace: space))
        for y in 0..<1200 {
            for x in 0..<2000 {
                let v: UInt32 = x % 2 == 0 ? 0 : 255
                stripes.baseAddress.storeBytes(of: (v | v << 8 | v << 16 | 255 << 24).littleEndian,
                                               toByteOffset: y * stripes.bytesPerRow + x * 4, as: UInt32.self)
            }
        }
        let striped = try XCTUnwrap(Thumbnail.make(from: DecodedImage(pixels: stripes, tier: .screen, fullWidth: 2000,
                                                                      fullHeight: 1200, orientation: .up, isHDR: false,
                                                                      decodeNanos: 0), in: list))
        for (x, y) in [(0.25, 0.25), (0.5, 0.5), (0.75, 0.75)] {
            for channel in colour(striped, x, y) { XCTAssertEqual(Double(channel), 128, accuracy: 40, "stripes alias at \(x), \(y)") }
        }
    }

    /// The tiers of 10-bit HEIFs and AVIFs (`.bgr10a2`, packed by `YCbCrConverter`) and those ImageIO decoded into an
    /// IOSurface (read while it is locked) make thumbnails too.
    func testTenBitAndSurfaceTiersMakeTheThumbnail() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // Quarters as in `quarters`: top left red, top right green, bottom left blue, bottom right white (top row first).
        func rgb(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> (Double, Double, Double) {
            switch (x < width / 2, y < height / 2) {
            case (true, true): return (1, 0, 0)
            case (false, true): return (0, 1, 0)
            case (true, false): return (0, 0, 1)
            case (false, false): return (1, 1, 1)
            }
        }
        let deep = try XCTUnwrap(pool.make(width: 64, height: 40, layout: .bgr10a2, alpha: .opaque, colorSpace: space))
        let words = deep.baseAddress
        for y in 0..<40 {
            for x in 0..<64 {
                let (r, g, b) = rgb(x, y, 64, 40)
                let packed = UInt32(r * 1023) << 20 | UInt32(g * 1023) << 10 | UInt32(b * 1023)
                words.storeBytes(of: packed.littleEndian, toByteOffset: y * deep.bytesPerRow + x * 4, as: UInt32.self)
            }
        }
        let properties: [CFString: Any] = [kIOSurfaceWidth: 64, kIOSurfaceHeight: 40, kIOSurfaceBytesPerElement: 4,
                                           kIOSurfacePixelFormat: 0x4247_5241]  // 'BGRA'
        let surface = try XCTUnwrap(IOSurfaceCreate(properties as CFDictionary))
        IOSurfaceLock(surface, [], nil)
        let base = IOSurfaceGetBaseAddress(surface), rowBytes = IOSurfaceGetBytesPerRow(surface)
        for y in 0..<40 {
            for x in 0..<64 {
                let (r, g, b) = rgb(x, y, 64, 40)
                let p = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                (p[0], p[1], p[2], p[3]) = (UInt8(b * 255), UInt8(g * 255), UInt8(r * 255), 255)
            }
        }
        IOSurfaceUnlock(surface, [], nil)
        let surfacePixels = PixelBuffer(width: 64, height: 40, bytesPerRow: rowBytes, layout: .bgra8, alpha: .opaque,
                                        colorSpace: space, storage: .surface(surface))
        for (label, pixels) in [("10-bit", deep), ("IOSurface", surfacePixels)] {
            let decoded = DecodedImage(pixels: pixels, tier: .screen, fullWidth: 640, fullHeight: 400, orientation: .up,
                                       isHDR: false, decodeNanos: 0)
            let made = try XCTUnwrap(Thumbnail.make(from: decoded, in: list), label)
            assertLayout(made)
            XCTAssertEqual([made.width, made.height], [96, 60], label)
            XCTAssertEqual(quarter(made, 0.2, 0.2), "red", label)
            XCTAssertEqual(quarter(made, 0.8, 0.2), "green", label)
            XCTAssertEqual(quarter(made, 0.2, 0.8), "blue", label)
            XCTAssertEqual(quarter(made, 0.8, 0.8), "white", label)
        }
    }

    /// A CR3 has no preview ImageIO exposes: its container's rendition is used (the corpus CR3, when it is there).
    func testACR3UsesItsContainerRendition() throws {
        let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/peekaboo-corpus").path
        let raw = URL(fileURLWithPath: corpus).appendingPathComponent("raw")
        guard let name = (try? FileManager.default.contentsOfDirectory(atPath: raw.path))?.first(where: { $0.lowercased().hasSuffix(".cr3") })
        else { throw XCTSkip("no CR3 in the corpus (mise run corpus)") }
        let started = Trace.now()
        let made = try XCTUnwrap(embedded(raw.appendingPathComponent(name), list))
        print(String(format: "CR3 thumbnail: %dx%d in %.1f ms", made.image.width, made.image.height, Trace.ms(since: started)))
        XCTAssertTrue(made.isSharp)
        XCTAssertEqual(max(made.image.width, made.image.height), 96)
        assertLayout(made.image)
    }
}
