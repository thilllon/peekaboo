import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// The file that an export makes of a photo (#127): its pixels, its colors and what it says of itself.
final class PhotoExporterTests: XCTestCase {
    private var directory: URL!
    private var device: MTLDevice!

    override func setUpWithError() throws {
        device = try XCTUnwrap(MTLCreateSystemDefaultDevice() ?? { throw XCTSkip("no Metal device") }())
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        ImageIODecoder.decodeHDR = ImageIODecoder.hdrForcedByEnvironment
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    // MARK: Photos

    /// Red, green, blue and grey, from the top left to the bottom right; `clear`: a grey that half covers in place of the blue,
    /// and nothing in place of the grey.
    private func quarters(_ width: Int, _ height: Int, _ space: CFString = CGColorSpace.sRGB, clear: Bool = false,
                          bits: Int = 8) throws -> CGImage {
        let alpha = clear ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast
        let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        let space = try XCTUnwrap(CGColorSpace(name: space))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
                                              space: space, bitmapInfo: alpha.rawValue | order))
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        let colors: [(x: CGFloat, y: CGFloat, rgb: [CGFloat])] = [(0, h, [1, 0, 0]), (w, h, [0, 1, 0]), (0, 0, [0, 0, 1]),
                                                                  (w, 0, [0.5, 0.5, 0.5])]
        for (x, y, rgb) in colors {
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: rgb + [1])))
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        if clear {
            context.clear(CGRect(x: 0, y: 0, width: 2 * w, height: h))
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0.5, 0.5, 0.5, 0.5])))
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// Four greys, from a dark one to white, in a gray `space`; `clear`: the second and the third half cover.
    private func grays(_ width: Int, _ height: Int, _ space: CFString, bits: Int = 8, clear: Bool = false) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: space))
        let info = (clear ? CGImageAlphaInfo.premultipliedLast : .none).rawValue
            | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
                                              space: space, bitmapInfo: info))
        let w = width / 2, h = height / 2
        for (i, gray) in [0.2, 0.4, 0.6, 1].enumerated() {
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [gray, clear && [1, 2].contains(i) ? 0.5 : 1])))
            context.fill(CGRect(x: i % 2 * w, y: (1 - i / 2) * h, width: w, height: h))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// Noise, which makes a large file.
    private func noise(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: TurboJPEG.sRGB,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let words = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt32.self)
        var word: UInt32 = 1
        for i in 0..<width * height {
            word = word &* 1_664_525 &+ 1_013_904_223
            words[i] = word ^ word >> 16
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func write(_ image: CGImage, _ name: String, _ type: UTType = .jpeg, _ properties: [CFString: Any] = [:]) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        let all = properties.merging([kCGImageDestinationLossyCompressionQuality: 0.95]) { one, _ in one }
        CGImageDestinationAddImage(destination, image, all as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func corpus(_ name: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"], !path.isEmpty else {
            throw XCTSkip("PEEKABOO_CORPUS is not set")
        }
        let url = URL(fileURLWithPath: path).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no \(name) in the corpus") }
        return url
    }

    // MARK: Exports

    private func export(_ url: URL, _ recipe: String = "size=full", turn: CGImagePropertyOrientation = .up,
                        fromRAW: Bool = false) throws -> Data {
        let photo = ExportPhoto(file: FileOperations.imageFile(at: url), fromRAW: fromRAW, turn: turn)
        return try PhotoExporter(ExportRecipe(recipe), device: device).data(for: photo)
    }

    /// The picture as it is stored, and what the file says of it.
    private func read(_ data: Data) throws -> (image: CGImage, properties: [CFString: Any]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 1, "one picture and no other")
        return (try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)),
                try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]))
    }

    /// The sRGB colors in the middle of the quarters: top left, top right, bottom left, bottom right. On black, or on `paper`.
    private func colors(_ image: CGImage, paper: Bool = false) throws -> [[Int]] {
        let (width, height) = (image.width, image.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if paper {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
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

    // MARK: Pixels

    func testTheLongSideIsTheSizeAndNothingIsEnlarged() throws {
        let wide = try write(quarters(2400, 1600), "wide.jpg"), tall = try write(quarters(1000, 1500), "tall.png", .png)
        // Its short side is 199.4 then. It is decoded at half of its size, 687 × 401, of which it would be 199.6.
        let odd = try write(quarters(1374, 801), "odd.jpg")
        let sizes: [(URL, String, [Int])] = [
            (odd, "size=342", [342, 199]),
            (wide, "size=full", [2400, 1600]), (wide, "size=1200", [1200, 800]), (wide, "size=1001", [1001, 667]),
            (wide, "size=300", [300, 200]), (wide, "size=2399", [2399, 1599]), (wide, "size=2400", [2400, 1600]),
            (wide, "size=5000", [2400, 1600]), (tall, "size=600", [400, 600]), (tall, "size=5000", [1000, 1500]),
        ]
        for (url, recipe, size) in sizes {
            let image = try read(export(url, recipe)).image
            XCTAssertEqual([image.width, image.height], size, "\(url.lastPathComponent) \(recipe)")
        }
    }

    /// What is too fine for the smaller picture becomes an even grey, and not a pattern that the photo has not: in a JPEG of rings
    /// that get finer with every pixel from its middle, where the export cannot hold them. (Decoded for the size alone, half of
    /// their contrast stays.)
    func testFineRingsGetNoFalsePattern() throws {
        let width = 1200, height = 800
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let rings = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let (dx, dy) = (x - width / 2, y - height / 2)
                rings[y * width + x] = UInt8(127.5 + 120 * cos(Double.pi * Double(dx * dx + dy * dy) / Double(width)))
            }
        }
        let url = try write(XCTUnwrap(context.makeImage()), "rings.jpg", .jpeg, [kCGImageDestinationLossyCompressionQuality: 0.98])
        for size in [300, 550] {
            let image = try PhotoExporter(ExportRecipe("size=\(size)"), device: device)
                .image(for: ExportPhoto(file: FileOperations.imageFile(at: url)))
            let data = try XCTUnwrap(image.dataProvider?.data) as Data
            // A pixel at `x` of the photo is in a ring `width / x` wide; the export holds none under two of its own pixels.
            let from = Int(1.2 * Double(size * size) / Double(2 * width)) + size / 2
            var values: [UInt8] = []
            for y in 4..<image.height - 4 {
                for x in from..<size - 4 { values.append(data[y * image.bytesPerRow + x * 4 + 1]) }
            }
            let low = try XCTUnwrap(values.min()), high = try XCTUnwrap(values.max())
            XCTAssertLessThan(high - low, 70, "\(size) pixels: from \(low) to \(high) of 7 to 247")
        }
    }

    /// Of a photo with an orientation of its own, in each of the eight turns it can have on screen: as ImageIO shows a file with
    /// that orientation. It is in the pixels alone.
    func testEveryOrientationAndTurnIsInThePixels() throws {
        let url = try write(quarters(600, 400), "turned.jpg", .jpeg, [kCGImagePropertyOrientation: 6])
        func shown(_ url: URL) throws -> CGImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary
            return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
        }
        let upright = try shown(url)
        for raw in 1...8 {
            let turn = try XCTUnwrap(CGImagePropertyOrientation(rawValue: UInt32(raw)))
            let expected = try shown(write(upright, "\(raw).jpg", .jpeg, [kCGImagePropertyOrientation: raw]))
            for recipe in ["size=full", "size=300"] {
                let (image, properties) = try read(export(url, recipe, turn: turn))
                let k = recipe == "size=full" ? 1 : 2
                XCTAssertEqual([image.width * k, image.height * k], [expected.width, expected.height], "turn \(raw)")
                assertSame(try colors(image), try colors(expected), "turn \(raw)")
                XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1, "turned twice")
            }
        }
    }

    func testColorsAreConvertedAndTagged() throws {
        let photo = try quarters(600, 400, CGColorSpace.displayP3), expected = try colors(photo)
        for (url, bits) in try [(write(photo, "p3.jpg"), 8), (write(quarters(600, 400, CGColorSpace.displayP3, bits: 16), "p3.png", .png), 16)] {
            for recipe in ["size=full", "size=200"] {
                let srgb = try read(export(url, recipe)), own = try read(export(url, recipe + " color=original"))
                XCTAssertEqual((srgb.properties[kCGImagePropertyProfileName] as? String)?.hasPrefix("sRGB"), true)
                XCTAssertEqual(own.properties[kCGImagePropertyProfileName] as? String, "Display P3")
                XCTAssertEqual([srgb.image.bitsPerComponent, own.image.bitsPerComponent], [8, 8])
                assertSame(try colors(srgb.image), expected, "\(bits) bits, sRGB, \(recipe)")
                assertSame(try colors(own.image), expected, "\(bits) bits, its own colors, \(recipe)")
            }
        }
    }

    /// Those with a curve of their own too, which the fast decoders do not convert; and white is white, not green, in a HEIC
    /// of 10 bits.
    func testGrayPhotosHaveTheirTones() throws {
        let pool = PixelBufferPool(device: device)
        for (name, space) in [("1.8", "kCGColorSpaceGenericGray" as CFString), ("2.2", CGColorSpace.genericGrayGamma2_2),
                              ("linear", CGColorSpace.linearGray)] {
            let photo = try grays(1200, 800, space)
            let progressive = [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]]
            let first = try write(photo, "\(name) progressive.jpg", .jpeg, progressive)
            var files = [(first, photo), (try write(photo, "\(name).jpg"), photo), (try write(photo, "\(name).png", .png), photo)]
            if Self.formats.contains("heic") {
                let deep = try grays(1200, 800, space, bits: 16), clear = try grays(1200, 800, space, clear: true)
                files += [(try write(photo, "\(name).heic", .heic), photo), (try write(deep, "\(name) deep.heic", .heic), deep),
                          (try write(clear, "\(name) clear.heic", .heic), clear)]
            }
            for (url, photo) in files {
                for recipe in ["size=full", "size=full color=original", "size=700", "size=200"] {
                    assertSame(try colors(read(export(url, recipe)).image), try colors(photo, paper: true),
                               "\(url.lastPathComponent) \(recipe)")
                }
                // As the viewer shows them.
                for tier in [Tier.preview, .screen, .full] {
                    let decoded = try ImageIODecoder().decode(url, tier: tier, targetLongSide: 700, pool: pool)
                    assertSame(try colors(picture(decoded.pixels)), try colors(photo), "\(url.lastPathComponent) \(tier)")
                }
            }
            // The first picture of a progressive JPEG, while the others are made.
            let delivered = expectation(description: "the first passes"), url = first, bytes = try Data(contentsOf: url)
            var early: DecodedImage?
            let sink = PartialSink(wanted: { true }, deliver: { early = $0; delivered.fulfill() })
            let probe = try DecodeProbe(url: url)
            EarlyRendition(sink: sink, url: url, tier: .screen, start: Trace.now())
                .start(bytes, target: 1200, info: probe.info, tones: probe.hasGrayCurve ? try GrayTones(probe) : nil, pool: pool)
            wait(for: [delivered], timeout: 60)
            assertSame(try colors(picture(XCTUnwrap(early).pixels)), try colors(photo), "\(name), the first passes")
        }
    }

    private func picture(_ pixels: PixelBuffer) throws -> CGImage {
        let info = try XCTUnwrap(Thumbnail.bitmapInfo(pixels.layout, pixels.alpha))
        return try XCTUnwrap(Thumbnail.image(over: pixels, bitmapInfo: info))
    }

    /// What half covers the paper takes half of its white: whatever way a file keeps such pixels.
    func testTransparencyIsWhite() throws {
        let photo = try quarters(600, 400, clear: true), deep = try quarters(600, 400, clear: true, bits: 16)
        var urls = [try write(photo, "clear.png", .png), try write(photo, "clear.tiff", .tiff), try write(deep, "deep.png", .png),
                    try write(deep, "deep.tiff", .tiff)]
        if Self.formats.contains("heic") { urls.append(try write(photo, "clear.heic", .heic)) }
        for url in urls {
            for recipe in ["size=full", "size=200"] {
                let image = try read(export(url, recipe)).image
                assertSame(try colors(image), [[255, 0, 0], [0, 255, 0], [191, 191, 191], [255, 255, 255]],
                           "\(url.lastPathComponent) \(recipe)")
            }
        }
    }

    /// With HDR on in the viewer too, the export is the photo's SDR picture.
    func testHDRIsExportedInSDRWhateverTheSetting() throws {
        let url = try write(quarters(600, 400, CGColorSpace.itur_2100_PQ, bits: 16), "pq.png", .png)
        XCTAssertTrue(try ImageIODecoder().probe(url).hasHDRRendition)
        for recipe in ["size=full", "size=200"] {
            ImageIODecoder.decodeHDR = false
            let sdr = try export(url, recipe)
            ImageIODecoder.decodeHDR = true
            XCTAssertEqual(try export(url, recipe), sdr, recipe)
            let (image, properties) = try read(sdr)
            XCTAssertEqual(image.bitsPerComponent, 8)
            XCTAssertEqual((properties[kCGImagePropertyProfileName] as? String)?.hasPrefix("sRGB"), true)
        }
    }

    func testTheSameExportHasTheSameBytes() throws {
        let url = try write(quarters(2400, 1600), "same.jpg", .jpeg, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8]])
        for recipe in ["size=full", "size=500", "size=500 metadata=all quality=40"] {
            XCTAssertEqual(try export(url, recipe), try export(url, recipe), recipe)
        }
        XCTAssertLessThan(try export(url, "quality=30").count, try export(url, "quality=95").count)
    }

    /// In another process too, where a Swift dictionary has its keys in another order, as one of another capacity has here.
    func testWhatAFileSaysOfItselfHasOneOrder() {
        let names = (0..<40).map { "Key\($0)" as CFString }
        func keys(_ capacity: Int) -> (stored: [String], ordered: [String], inner: [String]) {
            var values = [CFString: Any](minimumCapacity: capacity)
            for name in names { values[name] = 1 }
            let outer = PhotoExporter.ordered(["outer" as CFString: values])
            return (values.keys.map { $0 as String }, PhotoExporter.ordered(values).allKeys.compactMap { $0 as? String },
                    (outer["outer"] as? NSDictionary)?.allKeys.compactMap { $0 as? String } ?? [])
        }
        let (few, many) = (keys(40), keys(4000))
        XCTAssertNotEqual(few.stored, many.stored)
        XCTAssertEqual(few.ordered, many.ordered)
        XCTAssertEqual(few.inner, many.inner)
        XCTAssertEqual(few.inner.count, 40)
    }

    /// Core Graphics keeps its converted copies of the last 32 images that it drew: 24 MB for each of these, if drawn whole.
    func testExportsInARowKeepNoPictures() throws {
        func inUse() -> Int {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            return statistics.size_in_use
        }
        let small = try write(quarters(60, 40, CGColorSpace.displayP3), "small.png", .png)
        let large = try write(quarters(3000, 2000, CGColorSpace.displayP3), "large.png", .png)
        // One to load what an export needs, then small ones, so that the copies of the tests before this are gone.
        for url in [large] + Array(repeating: small, count: 32) { _ = try export(url) }
        let before = inUse()
        for _ in 0..<6 { _ = try export(large) }
        XCTAssertLessThan(inUse() - before, 24 << 20, "bytes more after six exports")
    }

    func testAFileThatIsNoPhotoIsNotExported() throws {
        let url = directory.appendingPathComponent("text.jpg")
        try Data("not a photo".utf8).write(to: url)
        XCTAssertThrowsError(try export(url)) { XCTAssertTrue($0 is DecodeError, "\($0)") }
    }

    /// A HEIC cut short, as one still being copied is, has its sides and no picture, of which Core Graphics makes a black one
    /// without a word.
    func testAHEICCutShortIsNotExportedAsABlackPicture() throws {
        guard Self.formats.contains("heic") else { throw XCTSkip("no HEIC encoder") }
        let url = try write(noise(1200, 800), "cut.heic", .heic), whole = try Data(contentsOf: url)
        XCTAssertGreaterThan(whole.count, 200_000)
        XCTAssertEqual(try read(export(url)).image.width, 1200)
        try whole.prefix(whole.count / 2).write(to: url)
        XCTAssertEqual(try ImageIODecoder().probe(url).pixelWidth, 1200, "its header is whole")
        for recipe in ["size=full", "size=300"] {
            XCTAssertThrowsError(try export(url, recipe), recipe) {
                guard case DecodeError.unreadable? = $0 as? DecodeError else { return XCTFail("\($0)") }
            }
        }
        // Nor does the viewer show one.
        let pool = PixelBufferPool(device: device)
        for tier in [Tier.screen, .full] {
            XCTAssertThrowsError(try ImageIODecoder().decode(url, tier: tier, targetLongSide: 1200, pool: pool), "\(tier)")
        }
    }

    /// A photo that is all black, or all clear, is one.
    func testABlackPhotoIsExported() throws {
        for alpha in [CGImageAlphaInfo.noneSkipLast, .premultipliedLast] {
            for bits in [8, 16] {
                let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
                let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: bits, bytesPerRow: 0,
                                                      space: TurboJPEG.sRGB, bitmapInfo: alpha.rawValue | order))
                let photo = try XCTUnwrap(context.makeImage()), paper = alpha == .noneSkipLast ? 0 : 255
                for (name, type) in [("a.png", UTType.png), ("a.tiff", .tiff), ("a.heic", .heic), ("a.jpg", .jpeg)] {
                    if type == .heic, !Self.formats.contains("heic") { continue }
                    assertSame(try colors(read(export(write(photo, name, type))).image),
                               Array(repeating: [paper, paper, paper], count: 4), "\(bits) bits, \(name)")
                }
            }
        }
    }

    /// A RAW is decoded once more when nothing came of it, and is not exported when nothing does then either.
    func testABlankRAWIsDecodedOnceMore() throws {
        let pool = PixelBufferPool(device: device)
        func picture(_ byte: Int32) throws -> DecodedImage {
            let pixels = try XCTUnwrap(pool.make(width: 60, height: 40, layout: .rgba8, alpha: .opaque,
                                                 colorSpace: TurboJPEG.sRGB))
            memset(pixels.baseAddress, byte, pixels.byteCount)
            return DecodedImage(pixels: pixels, tier: .full, fullWidth: 60, fullHeight: 40, orientation: .up, isHDR: false,
                                decodeNanos: 0)
        }
        func made(_ bytes: [Int32?]) -> (first: UInt8?, count: Int) {
            var count = 0
            let decoded = try? PhotoExporter.notBlank {
                count += 1
                guard let byte = bytes[count - 1] else { throw DecodeError.unreadable("") }
                return try picture(byte)
            }
            return (decoded?.pixels.baseAddress.load(as: UInt8.self), count)
        }
        for (bytes, first, count) in [([7], 7, 1), ([0, 7], 7, 2), ([nil, 7], 7, 2), ([0, 0], nil, 2), ([0, nil], nil, 2)]
            as [([Int32?], UInt8?, Int)] {
            XCTAssertEqual(made(bytes).first, first, "\(bytes)")
            XCTAssertEqual(made(bytes).count, count, "\(bytes)")
        }
    }

    /// In the corpus: the JPEG that the camera put into the RAW, where it has the pixels asked for, and the RAW data where it has
    /// not, or where these are on screen.
    func testARAWExportsItsJPEGWhenItCoversTheSize() throws {
        let raf = try corpus("raw/raw_fuji_xt4_26mp_compressed.RAF"), nef = try corpus("raw/raw_nikon_z7_46mp_lossless.NEF")
        let decoder = ImageIODecoder()
        XCTAssertEqual(try decoder.cameraPicture(raf), 4416)
        XCTAssertEqual(try decoder.cameraPicture(nef), 8256)
        XCTAssertEqual(try decoder.cameraPicture(write(quarters(60, 40), "plain.jpg")), 0)
        for (url, fromRAW, recipe, size) in [(nef, false, "size=full", 8256), (nef, true, "size=4000", 4000),
                                             (raf, false, "size=4416", 4416), (raf, false, "size=full", 6240)] {
            let image = try read(export(url, recipe, fromRAW: fromRAW)).image
            XCTAssertEqual(max(image.width, image.height), size, "\(url.lastPathComponent) \(recipe)")
        }
        XCTAssertNotEqual(try export(nef, "size=1000"), try export(nef, "size=1000", fromRAW: true))
    }

    // MARK: Metadata

    private static let places = ["SEOUL-CITY", "JONGNO-STATE", "KOREA-COUNTRY", "PALACE-SUBLOCATION", "PLACE-IN-A-COMMENT", "37.5"]

    /// A photo with its place in each way that a file says it (EXIF, IPTC, XMP), and with what a photographer says in one.
    private func photoWithAPlace() throws -> URL {
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://example.com/tracker/" as CFString, "tracker" as CFString, nil)
        for (path, value) in [
            ("exif:GPSLatitude", "37,33.9960N"), ("exif:GPSLongitude", "126,58.6780E"), ("exif:GPSAltitude", "38/1"),
            ("photoshop:City", "SEOUL-CITY"), ("photoshop:State", "JONGNO-STATE"), ("photoshop:Country", "KOREA-COUNTRY"),
            ("Iptc4xmpCore:Location", "PALACE-SUBLOCATION"), ("exif:UserComment[x-default]", "PLACE-IN-A-COMMENT"),
            ("tracker:Position", "37.5, 126.9"), ("dc:creator[0]", "Jane Example"), ("dc:rights[x-default]", "Rights Example"),
            ("dc:description[x-default]", "A caption"), ("dc:subject[0]", "keyword-one"), ("exif:FNumber", "28/10"),
            ("tiff:Make", "Example Camera"), ("tiff:Orientation", "6"),
        ] {
            XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString), path)
        }
        let url = directory.appendingPathComponent("place.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(destination, try quarters(600, 400), metadata,
                                              [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// What of `words` is in the bytes, however it is written there.
    private func found(_ words: [String], in data: Data) -> [String] {
        words.filter { word in [.utf8, .utf16LittleEndian, .utf16BigEndian].contains { data.range(of: word.data(using: $0)!) != nil } }
    }

    func testTheLocationIsLeftOut() throws {
        let url = try photoWithAPlace(), stored = try read(Data(contentsOf: url)).properties
        XCTAssertNotNil(stored[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(found(Self.places, in: try Data(contentsOf: url)), Self.places)
        for format in Self.formats {
            for recipe in ["size=300", "size=full", "size=300 metadata=none"] {
                let data = try export(url, "format=\(format) \(recipe)"), (_, properties) = try read(data)
                XCTAssertNil(properties[kCGImagePropertyGPSDictionary], "\(format) \(recipe)")
                XCTAssertEqual(found(Self.places + ["GPS"], in: data), [], "\(format) \(recipe)")
            }
        }
    }

    private static let formats = (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains("public.heic") == true
        ? ["jpeg", "heic"] : ["jpeg"]

    /// Without the place, what says who made the photo and how stays; `none` leaves nothing of that, `all` leaves the place too.
    func testWhatIsKept() throws {
        let url = try photoWithAPlace()
        let who = ["Jane Example", "Rights Example", "A caption", "keyword-one", "Example Camera"]
        let kept = try export(url), all = try export(url, "metadata=all"), none = try export(url, "metadata=none")
        XCTAssertEqual(found(who, in: kept), who)
        XCTAssertEqual((try read(kept).properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifFNumber]
            as? Double ?? 0, 2.8, accuracy: 0.001)
        let gps = try XCTUnwrap(try read(all).properties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
        XCTAssertEqual(gps[kCGImagePropertyGPSLatitude] as? Double ?? 0, 37.5666, accuracy: 0.001)
        XCTAssertEqual(found(who + ["SEOUL-CITY", "PLACE-IN-A-COMMENT"], in: all), who + ["SEOUL-CITY", "PLACE-IN-A-COMMENT"])
        XCTAssertEqual(found(who, in: none), [])
        XCTAssertNil((try read(none).properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifFNumber])
        // Nothing that was true of the photo's pixels alone.
        XCTAssertNil(try read(all).properties[kCGImagePropertyOrientation])
    }

    /// Other programs look for the ISO by its old name, by which ImageIO does not list that of some cameras' RAW files.
    func testTheISOIsThereByItsOldName() throws {
        let new: [CFString: Any] = [kCGImagePropertyExifSensitivityType: 2, kCGImagePropertyExifRecommendedExposureIndex: 640]
        let both = new.merging([kCGImagePropertyExifISOSpeedRatings: [200]]) { one, _ in one }
        let cases: [([CFString: Any], [Int]?)] = [(new, [640]), (both, [200]), ([:], nil),
                                                  ([kCGImagePropertyExifRecommendedExposureIndex: 102_400], nil)]
        for (exif, expected) in cases {
            let url = try write(quarters(600, 400), "iso.jpg", .jpeg, [kCGImagePropertyExifDictionary: exif])
            for recipe in ["size=full", "metadata=all"] {
                let kept = try read(export(url, recipe)).properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
                XCTAssertEqual(kept?[kCGImagePropertyExifISOSpeedRatings] as? [Int], expected, "\(recipe), \(exif)")
            }
        }
        let cr3 = try corpus("raw/raw_canon_eosr5m2_45mp.CR3")
        let kept = try read(export(cr3, "size=300")).properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNotNil(kept?[kCGImagePropertyExifISOSpeedRatings])
    }

    /// ImageIO reads IPTC's lists of structures (where the photo was made, what it shows) and writes them empty.
    func testNoEmptyListsAreWritten() throws {
        let metadata = CGImageMetadataCreateMutable()
        for (path, value) in [("Iptc4xmpExt:LocationCreated[0].Iptc4xmpExt:City", "CREATED-CITY"),
                              ("Iptc4xmpExt:LocationShown[0].Iptc4xmpExt:City", "SHOWN-CITY"),
                              ("Iptc4xmpExt:PersonInImage[0]", "A PERSON"),
                              ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", "jane@example.com")] {
            XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString), path)
        }
        let url = directory.appendingPathComponent("lists.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(destination, try quarters(600, 400), metadata, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let created = ["LocationCreated", "CREATED-CITY"]
        XCTAssertEqual(found(created, in: try Data(contentsOf: url)), created)
        for format in Self.formats {
            let all = try export(url, "metadata=all format=\(format)")
            XCTAssertEqual(found(["LocationCreated", "LocationShown", "A PERSON", "jane@example.com"], in: all),
                           ["A PERSON", "jane@example.com"], format)
        }
    }

    /// In the corpus: photos of phones, with their place, maker notes, a gain map and previews.
    func testThePlaceOfAPhoneIsLeftOut() throws {
        for name in ["hdr/jpeg_apple_gainmap_new_small.jpg", "raw/raw_apple_iphone12pro_proraw.DNG"] {
            let url = try corpus(name), data = try export(url, "size=1000"), properties = try read(data).properties
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary], name)
            XCTAssertNil(properties[kCGImagePropertyMakerAppleDictionary], name)
            XCTAssertEqual(found(["GPS", "Apple iOS", "hdrgm", "HDRGainMap", "MPF"], in: data), [], name)
            XCTAssertNotNil(try read(export(url, "size=1000 metadata=all")).properties[kCGImagePropertyGPSDictionary], name)
        }
    }
}
