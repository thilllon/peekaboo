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

    /// Red, green, blue and grey, from the top left to the bottom right; `clear`: nothing in place of the grey.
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
        if clear { context.clear(CGRect(x: w, y: 0, width: w, height: h)) }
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

    /// The sRGB colors in the middle of the quarters: top left, top right, bottom left, bottom right.
    private func colors(_ image: CGImage) throws -> [[Int]] {
        let (width, height) = (image.width, image.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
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
        let sizes: [(URL, String, [Int])] = [
            (wide, "size=full", [2400, 1600]), (wide, "size=1200", [1200, 800]), (wide, "size=1001", [1001, 667]),
            (wide, "size=300", [300, 200]), (wide, "size=2399", [2399, 1599]), (wide, "size=2400", [2400, 1600]),
            (wide, "size=5000", [2400, 1600]), (tall, "size=600", [400, 600]), (tall, "size=5000", [1000, 1500]),
        ]
        for (url, recipe, size) in sizes {
            let image = try read(export(url, recipe)).image
            XCTAssertEqual([image.width, image.height], size, "\(url.lastPathComponent) \(recipe)")
        }
    }

    /// Fine lines next to each other become an even grey when they get too small for the picture, with no pattern in it.
    func testFineLinesGetNoFalsePattern() throws {
        let width = 1800, height = 300
        var pixels = [UInt8](repeating: 0, count: width * height)
        for i in pixels.indices where i % width % 2 == 0 { pixels[i] = 255 }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let lines = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil,
                                          shouldInterpolate: false, intent: .defaultIntent))
        let image = try PhotoExporter(ExportRecipe("size=700"), device: device)
            .image(for: ExportPhoto(file: FileOperations.imageFile(at: write(lines, "lines.png", .png))))
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let row = (50..<650).map { Int(data[image.bytesPerRow * 50 + $0 * 4]) }
        let low = try XCTUnwrap(row.min()), high = try XCTUnwrap(row.max())
        XCTAssertLessThan(high - low, 24, "from \(low) to \(high)")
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

    func testTransparencyIsWhite() throws {
        let url = try write(quarters(600, 400, clear: true), "clear.png", .png)
        for recipe in ["size=full", "size=200"] {
            let image = try read(export(url, recipe)).image
            assertSame(try colors(image), [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]], recipe)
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

    func testAFileThatIsNoPhotoIsNotExported() throws {
        let url = directory.appendingPathComponent("text.jpg")
        try Data("not a photo".utf8).write(to: url)
        XCTAssertThrowsError(try export(url)) { XCTAssertTrue($0 is DecodeError, "\($0)") }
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
