import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// The AF point readers (#117): Canon's, Nikon's and Sony's maker notes in the files they come in, built here byte by byte
/// as the cameras lay them out, the corpus's real RAW files of each, EXIF's subject area, and the orientation that puts an
/// area where the picture shows it. The readers parse untrusted files: truncated, mutated and hostile files give no area
/// or one inside the picture, never a crash.
final class AFPointTests: XCTestCase {
    // MARK: Files as the cameras write them

    /// One IFD entry: tag, TIFF type, count and the value's bytes (laid out after the IFD when longer than 4).
    struct Field {
        let tag: Int
        let type: Int
        let count: Int
        let bytes: [UInt8]
    }

    static func u16(_ v: Int, _ little: Bool) -> [UInt8] {
        little ? [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] : [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    static func u32(_ v: Int, _ little: Bool) -> [UInt8] {
        let b = [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
        return little ? b.reversed() : b
    }

    static func shorts(_ tag: Int, _ values: [Int], _ little: Bool) -> Field {
        Field(tag: tag, type: 3, count: values.count, bytes: values.flatMap { u16($0 & 0xFFFF, little) })
    }

    static func ascii(_ tag: Int, _ text: String) -> Field {
        let bytes = Array(text.utf8) + [0]
        return Field(tag: tag, type: 2, count: bytes.count, bytes: bytes)
    }

    /// An IFD at `offset` (from the TIFF's start) and the values that do not fit in their entries after it.
    static func ifd(_ fields: [Field], at offset: Int, _ little: Bool) -> [UInt8] {
        var table = u16(fields.count, little), data: [UInt8] = []
        let dataStart = offset + 2 + 12 * fields.count + 4
        for field in fields {
            table += u16(field.tag, little) + u16(field.type, little) + u32(field.count, little)
            if field.bytes.count <= 4 {
                table += field.bytes + [UInt8](repeating: 0, count: 4 - field.bytes.count)
            } else {
                table += u32(dataStart + data.count, little)
                data += field.bytes + (field.bytes.count % 2 == 1 ? [0] : [])
            }
        }
        return table + u32(0, little) + data
    }

    static func header(_ little: Bool) -> [UInt8] { (little ? [0x49, 0x49, 0x2A, 0] : [0x4D, 0x4D, 0, 0x2A]) + u32(8, little) }

    /// A TIFF (a CR2, NEF or ARW, or a JPEG's EXIF) whose IFD0 names `make` and points to an EXIF IFD with maker notes,
    /// made by `notes` for the offset they start at.
    static func tiff(make: String, little: Bool, notes: (_ offset: Int) -> [UInt8]) -> [UInt8] {
        let probe = ifd([ascii(0x010F, make), Field(tag: 0x8769, type: 4, count: 1, bytes: u32(0, little))], at: 8, little)
        let exifAt = 8 + probe.count
        let ifd0 = ifd([ascii(0x010F, make), Field(tag: 0x8769, type: 4, count: 1, bytes: u32(exifAt, little))], at: 8, little)
        let notesAt = exifAt + 2 + 12 + 4
        let body = notes(notesAt)
        let exif = ifd([Field(tag: 0x927C, type: 7, count: body.count, bytes: [0, 0, 0, 0])], at: exifAt, little)
        // The maker notes' entry points at `notesAt`, right after the EXIF IFD.
        var exifIFD = Array(exif.prefix(2 + 12 + 4))
        exifIFD.replaceSubrange(10..<14, with: u32(notesAt, little))
        return header(little) + ifd0 + exifIFD + body
    }

    /// Canon's `AFInfo2` values for points (width, height, x, y from the centre, y up) on an AF image of `width` ×
    /// `height`, with the points in focus and those selected.
    static func canonAFInfo(width: Int, height: Int, points: [(Int, Int, Int, Int)], inFocus: Set<Int>,
                            selected: Set<Int> = []) -> [Int] {
        let n = points.count, words = (n + 15) / 16
        func bits(_ set: Set<Int>) -> [Int] { (0..<words).map { w in set.filter { $0 / 16 == w }.reduce(0) { $0 | 1 << ($1 % 16) } } }
        let values = [0, 2, n, n, width, height, width, height] + points.map(\.0) + points.map(\.1) + points.map(\.2)
            + points.map(\.3) + bits(inFocus) + bits(selected) + [0]
        return [values.count * 2] + values.dropFirst()
    }

    static func canonTIFF(_ info: [Int], little: Bool = true) -> [UInt8] {
        tiff(make: "Canon", little: little) { at in ifd([shorts(0x0026, info, little)], at: at, little) }
    }

    /// Nikon's `AFInfo2` of `version`: the AF image's size, the area's centre and size at 0x2A to 0x34.
    static func nikonAFInfo(version: String = "0300", width: Int, height: Int, x: Int, y: Int, w: Int, h: Int,
                            little: Bool) -> [UInt8] {
        var info = Array(version.utf8) + [2, 0xC1, 0, 1] + [UInt8](repeating: 0, count: 60 - 8)
        for (offset, value) in [(0x2A, width), (0x2C, height), (0x2E, x), (0x30, y), (0x32, w), (0x34, h)] {
            info.replaceSubrange(offset..<offset + 2, with: u16(value, little))
        }
        return info
    }

    /// A NEF: the maker notes are "Nikon\0", version 2.11 and a TIFF of their own (offsets from its start).
    static func nikonTIFF(_ info: [UInt8], little: Bool = true, notesLittle: Bool = true) -> [UInt8] {
        tiff(make: "NIKON CORPORATION", little: little) { _ in
            Array("Nikon\0".utf8) + [2, 0x11, 0, 0] + header(notesLittle)
                + ifd([Field(tag: 0x00B7, type: 7, count: info.count, bytes: info)], at: 8, notesLittle)
        }
    }

    /// An ARW: `FocusLocation` (width, height, x, y) and `FocusFrameSize`, after "SONY DSC \0\0\0" in a JPEG.
    static func sonyTIFF(location: [Int], frame: [Int]? = nil, prefixed: Bool = false, little: Bool = true) -> [UInt8] {
        tiff(make: "SONY", little: little) { at in
            let prefix: [UInt8] = prefixed ? Array("SONY DSC \0\0\0".utf8) : []
            var fields = [shorts(0x2027, location, little)]
            if let frame { fields.append(shorts(0x2037, frame, little)) }
            return prefix + ifd(fields, at: at + prefix.count, little)
        }
    }

    /// A JPEG with `tiff` as its EXIF: SOI, a JFIF APP0, the APP1, then the start of a scan.
    static func jpeg(exif tiff: [UInt8]) -> [UInt8] {
        let app0: [UInt8] = [0xFF, 0xE0, 0, 16] + Array("JFIF\0".utf8) + [1, 1, 0, 0, 1, 0, 1, 0, 0]
        let payload = Array("Exif\0\0".utf8) + tiff
        return [0xFF, 0xD8] + app0 + [0xFF, 0xE1] + u16(payload.count + 2, false) + payload
            + [0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 0x3F, 0] + [0x12, 0x34, 0xFF, 0xD9]
    }

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { u32(8 + payload.count, false) + Array(type.utf8) + payload }

    /// A CR3: `ftyp crx `, then `moov` with Canon's `uuid` box, whose `CMT1` and `CMT3` boxes are TIFFs (IFD0, the
    /// maker notes), then `mdat`.
    static func cr3(_ info: [Int]) -> [UInt8] {
        let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]
        let cmt1 = header(true) + ifd([ascii(0x010F, "Canon")], at: 8, true)
        let cmt3 = header(true) + ifd([shorts(0x0026, info, true)], at: 8, true)
        let uuid = box("uuid", canonUUID + box("CNCV", Array("CanonCR3_001/01.09.00/00.00.00".utf8)) + box("CMT1", cmt1)
            + box("CMT3", cmt3))
        return box("ftyp", Array("crx ".utf8) + u32(1, false) + Array("crx isom".utf8))
            + box("moov", box("uuid", [UInt8](repeating: 7, count: 16) + [1, 2]) + uuid) + box("mdat", [1, 2, 3, 4])
    }

    // MARK: Cameras

    private func assertArea(_ area: CGRect?, _ expected: CGRect, accuracy: Double = 1e-9, _ message: String = "",
                            line: UInt = #line) {
        guard let area else { return XCTFail("no area \(message)", line: line) }
        XCTAssertEqual(area.minX, expected.minX, accuracy: accuracy, message, line: line)
        XCTAssertEqual(area.minY, expected.minY, accuracy: accuracy, message, line: line)
        XCTAssertEqual(area.width, expected.width, accuracy: accuracy, message, line: line)
        XCTAssertEqual(area.height, expected.height, accuracy: accuracy, message, line: line)
    }

    /// Canon: the point in focus, from the centre with y up, in a CR2 (little-endian), a JPEG's EXIF (big-endian) and a
    /// CR3's `CMT3`; several in focus are one rectangle; none in focus, those selected; neither, nothing.
    func testCanonAFInfo2() {
        // Point 1 (of 3) in focus: 200 × 100 at 600 right of and 300 above the centre of 4000 × 3000.
        let points = [(80, 80, -1000, 0), (200, 100, 600, 300), (80, 80, 0, -900)]
        let info = Self.canonAFInfo(width: 4000, height: 3000, points: points, inFocus: [1])
        let expected = CGRect(x: 2500.0 / 4000, y: 1150.0 / 3000, width: 200.0 / 4000, height: 100.0 / 3000)
        assertArea(AFPoint.area(in: Self.canonTIFF(info)), expected, "CR2")
        assertArea(AFPoint.area(in: Self.jpeg(exif: Self.canonTIFF(info, little: false))), expected, "JPEG")
        assertArea(AFPoint.area(in: Self.cr3(info)), expected, "CR3")
        let both = Self.canonAFInfo(width: 4000, height: 3000, points: points, inFocus: [0, 2])
        assertArea(AFPoint.area(in: Self.canonTIFF(both)), CGRect(x: 960.0 / 4000, y: 1460.0 / 3000, width: 1080.0 / 4000,
                                                                     height: 980.0 / 3000), "two in focus")
        let selected = Self.canonAFInfo(width: 4000, height: 3000, points: points, inFocus: [], selected: [1])
        assertArea(AFPoint.area(in: Self.canonTIFF(selected)), expected, "selected")
        XCTAssertNil(AFPoint.area(in: Self.canonTIFF(Self.canonAFInfo(width: 4000, height: 3000, points: points, inFocus: []))))
        // More than 16 points: the bit sets take several words.
        let many = (0..<40).map { (50, 50, $0 * 20 - 400, 0) }
        assertArea(AFPoint.area(in: Self.canonTIFF(Self.canonAFInfo(width: 4000, height: 3000, points: many, inFocus: [37]))),
                   CGRect(x: 2315.0 / 4000, y: 1475.0 / 3000, width: 50.0 / 4000, height: 50.0 / 3000), "point 37")
        // Another maker's notes with the same tag are not Canon's.
        XCTAssertNil(AFPoint.area(in: Self.tiff(make: "OLYMPUS", little: true) { at in
            Self.ifd([Self.shorts(0x0026, info, true)], at: at, true)
        }))
    }

    /// Nikon's `AFInfo2` 0300 (Z bodies): the area at its centre in the AF image, in either byte order of the notes'
    /// own TIFF; other versions, an empty AF image and a centre outside it give nothing.
    func testNikonAFInfo2() {
        let expected = CGRect(x: (4908.0 - 146) / 8256, y: (2752.0 - 162) / 5504, width: 292.0 / 8256, height: 324.0 / 5504)
        for (little, notesLittle) in [(true, true), (false, false), (false, true)] {
            let info = Self.nikonAFInfo(width: 8256, height: 5504, x: 4908, y: 2752, w: 292, h: 324, little: notesLittle)
            assertArea(AFPoint.area(in: Self.nikonTIFF(info, little: little, notesLittle: notesLittle)), expected,
                       "\(little) \(notesLittle)")
        }
        let info = Self.nikonAFInfo(width: 8256, height: 5504, x: 4908, y: 2752, w: 292, h: 324, little: true)
        assertArea(AFPoint.area(in: Self.jpeg(exif: Self.nikonTIFF(info))), expected, "JPEG")
        XCTAssertNil(AFPoint.area(in: Self.nikonTIFF(Self.nikonAFInfo(version: "0400", width: 8256, height: 5504, x: 4908,
                                                                      y: 2752, w: 292, h: 324, little: true))))
        XCTAssertNil(AFPoint.area(in: Self.nikonTIFF(Self.nikonAFInfo(width: 0, height: 0, x: 0, y: 0, w: 0, h: 0, little: true))),
                     "manual focus")
        XCTAssertNil(AFPoint.area(in: Self.nikonTIFF(Self.nikonAFInfo(width: 8256, height: 5504, x: 9000, y: 2752, w: 292,
                                                                      h: 324, little: true))))
    }

    /// Sony's `FocusLocation`: a point, or the frame `FocusFrameSize` gives when it says it is valid (257), with or
    /// without the "SONY DSC" prefix; none recorded (0, 0) or outside the image gives nothing.
    func testSonyFocusLocation() {
        let point = CGRect(x: 2880.0 / 9504, y: 2125.0 / 6336, width: 0, height: 0)
        assertArea(AFPoint.area(in: Self.sonyTIFF(location: [9504, 6336, 2880, 2125])), point, "ARW")
        assertArea(AFPoint.area(in: Self.jpeg(exif: Self.sonyTIFF(location: [9504, 6336, 2880, 2125], prefixed: true,
                                                                  little: false))), point, "JPEG")
        assertArea(AFPoint.area(in: Self.sonyTIFF(location: [9504, 6336, 2880, 2125], frame: [400, 300, 257])),
                   CGRect(x: 2680.0 / 9504, y: 1975.0 / 6336, width: 400.0 / 9504, height: 300.0 / 6336), "frame")
        assertArea(AFPoint.area(in: Self.sonyTIFF(location: [9504, 6336, 2880, 2125], frame: [400, 300, 0])), point,
                   "an invalid frame")
        XCTAssertNil(AFPoint.area(in: Self.sonyTIFF(location: [9504, 6336, 0, 0])))
        XCTAssertNil(AFPoint.area(in: Self.sonyTIFF(location: [9504, 6336, 9600, 2125])))
        XCTAssertNil(AFPoint.area(in: Self.sonyTIFF(location: [0, 0, 10, 10])))
    }

    /// An area partly outside the image is cut to it; its centre outside, it is none.
    func testAreasStayInThePicture() {
        let edge = Self.canonAFInfo(width: 4000, height: 3000, points: [(400, 400, 1900, 0)], inFocus: [0])
        assertArea(AFPoint.area(in: Self.canonTIFF(edge)), CGRect(x: 3700.0 / 4000, y: 1300.0 / 3000, width: 0.075,
                                                                     height: 400.0 / 3000))
        let outside = Self.canonAFInfo(width: 4000, height: 3000, points: [(400, 400, 2100, 0)], inFocus: [0])
        XCTAssertNil(AFPoint.area(in: Self.canonTIFF(outside)))
    }

    /// EXIF's subject area (iPhones): a rectangle, a circle and a point around a centre in stored pixels; outside the
    /// image, none.
    func testSubjectArea() {
        assertArea(AFPoint.region(of: SubjectArea(x: 2009, y: 1506, width: 2318, height: 1390), width: 4032, height: 3024),
                   CGRect(x: 850.0 / 4032, y: 811.0 / 3024, width: 2318.0 / 4032, height: 1390.0 / 3024))
        assertArea(AFPoint.region(of: SubjectArea(x: 1000, y: 500, width: 200, height: 200), width: 4000, height: 3000),
                   CGRect(x: 0.225, y: 400.0 / 3000, width: 0.05, height: 200.0 / 3000))
        assertArea(AFPoint.region(of: SubjectArea(x: 1000, y: 500), width: 4000, height: 3000),
                   CGRect(x: 0.25, y: 500.0 / 3000, width: 0, height: 0))
        XCTAssertNil(AFPoint.region(of: SubjectArea(x: 5000, y: 500), width: 4000, height: 3000))
        XCTAssertNil(AFPoint.region(of: SubjectArea(x: 10, y: 10), width: 0, height: 0))
    }

    /// The area of every EXIF orientation lands where ImageIO shows the pixel: a white block in a black 40 × 20 TIFF,
    /// found again in ImageIO's oriented thumbnail.
    func testOrientationPutsTheAreaWhereThePictureShowsIt() throws {
        let width = 40, height = 20, block = CGRect(x: 6, y: 3, width: 4, height: 4)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: block.minX, y: Double(height) - block.maxY, width: block.width, height: block.height))
        let image = try XCTUnwrap(context.makeImage())
        let stored = CGRect(x: block.minX / Double(width), y: block.minY / Double(height), width: block.width / Double(width),
                            height: block.height / Double(height))
        for raw in UInt32(1)...8 {
            let orientation = try XCTUnwrap(CGImagePropertyOrientation(rawValue: raw))
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: raw] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
            let shown = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: width,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary))
            let found = try XCTUnwrap(brightBox(shown), "orientation \(raw)")
            assertArea(AFPoint.oriented(stored, orientation), found, accuracy: 1e-9, "orientation \(raw)")
        }
    }

    /// The bounding box of the pixels brighter than mid-grey, in fractions of `image`.
    private func brightBox(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var box: CGRect?
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4] > 128 {
                let pixel = CGRect(x: x, y: y, width: 1, height: 1)  // rows from the top: the bitmap's memory order
                box = box.map { $0.union(pixel) } ?? pixel
            }
        }
        return box.map { CGRect(x: $0.minX / Double(width), y: $0.minY / Double(height), width: $0.width / Double(width),
                                height: $0.height / Double(height)) }
    }

    // MARK: The corpus's cameras

    private func corpus(_ name: String) throws -> URL {
        let root = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? NSString(string: "~/Library/Caches/peekaboo-corpus").expandingTildeInPath
        let url = URL(fileURLWithPath: root).appendingPathComponent("raw/\(name)")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("corpus file missing: \(name) (mise run corpus)") }
        return url
    }

    /// The real files: the EOS R5 Mark II's point in focus is on the bottle's lettering, the one sharp thing in the
    /// frame at f/1.8 (288 px square, 84 px left of and 344 px above the centre of 8192 × 5464); the Z 7's area is on the
    /// colour checker it focused on; the α7R IV's point is on the poplar at the left. The iPhone's ProRAW DNG has no
    /// maker notes of these (its subject area comes from EXIF).
    func testCorpusRAWFiles() throws {
        assertArea(AFPoint.read(try corpus("raw_canon_eosr5m2_45mp.CR3")),
                   CGRect(x: (4096.0 - 84 - 144) / 8192, y: (2732.0 - 344 - 144) / 5464, width: 288.0 / 8192, height: 288.0 / 5464),
                   "CR3")
        assertArea(AFPoint.read(try corpus("raw_nikon_z7_46mp_lossless.NEF")),
                   CGRect(x: (4908.0 - 146) / 8256, y: (2752.0 - 162) / 5504, width: 292.0 / 8256, height: 324.0 / 5504), "NEF")
        assertArea(AFPoint.read(try corpus("raw_sony_ilce7rm4_61mp_compressed.ARW")),
                   CGRect(x: 2880.0 / 9504, y: 2125.0 / 6336, width: 0, height: 0), "ARW")
        XCTAssertNil(AFPoint.read(try corpus("raw_apple_iphone12pro_proraw.DNG")))
        XCTAssertNil(AFPoint.read(try corpus("raw_fuji_xt4_26mp_compressed.RAF")), "not a maker it reads")
    }

    // MARK: Hostile files

    /// The area of a hostile file: none, or one inside the picture.
    private func assertSane(_ bytes: [UInt8], _ label: @autoclosure () -> String, line: UInt = #line) {
        guard let area = AFPoint.area(in: bytes) else { return }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertTrue(area.minX.isFinite && area.minY.isFinite && area.width >= 0 && area.height >= 0
                      && unit.insetBy(dx: -1e-9, dy: -1e-9).contains(area), "\(label()): \(area)", line: line)
    }

    private var samples: [(String, [UInt8])] {
        let canon = Self.canonAFInfo(width: 4000, height: 3000, points: [(80, 80, -1000, 0), (200, 100, 600, 300)], inFocus: [1])
        let nikon = Self.nikonAFInfo(width: 8256, height: 5504, x: 4908, y: 2752, w: 292, h: 324, little: false)
        return [("CR2", Self.canonTIFF(canon)), ("CR3", Self.cr3(canon)), ("JPEG", Self.jpeg(exif: Self.canonTIFF(canon, little: false))),
                ("NEF", Self.nikonTIFF(nikon, little: false, notesLittle: false)),
                ("ARW", Self.jpeg(exif: Self.sonyTIFF(location: [9504, 6336, 2880, 2125], frame: [400, 300, 257], prefixed: true)))]
    }

    /// Every truncation of every sample, and every 32-bit word of it set to values that break offsets and counts
    /// (0, all ones, 2^31 − 1, 2^31, 1): no crash, no area outside the picture.
    func testTruncatedAndHostileFieldsAreBounded() {
        for (name, bytes) in samples {
            XCTAssertNotNil(AFPoint.area(in: bytes), name)
            for length in 0..<bytes.count { assertSane(Array(bytes.prefix(length)), "\(name) cut at \(length)") }
            for offset in 0..<bytes.count - 3 {
                for word: [UInt8] in [[0, 0, 0, 0], [0xFF, 0xFF, 0xFF, 0xFF], [0x7F, 0xFF, 0xFF, 0xFF], [0x80, 0, 0, 0], [0, 0, 0, 1],
                                      [1, 0, 0, 0]] {
                    var hostile = bytes
                    hostile.replaceSubrange(offset..<offset + 4, with: word)
                    assertSane(hostile, "\(name) \(word) at \(offset)")
                }
            }
        }
    }

    /// Random mutations (1 to 8 bytes each, 4,000 per sample, seeded) of the samples and of the corpus files' first 256 KB
    /// (where their maker notes are): no crash, no area outside the picture.
    func testMutatedFilesAreBounded() throws {
        var cases = samples
        for name in ["raw_canon_eosr5m2_45mp.CR3", "raw_nikon_z7_46mp_lossless.NEF", "raw_sony_ilce7rm4_61mp_compressed.ARW"] {
            guard let url = try? corpus(name), let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let head = Array(try XCTUnwrap(handle.read(upToCount: 256 << 10)))
            XCTAssertNotNil(AFPoint.area(in: head), "\(name): its maker notes are in its first 256 KB")
            cases.append((name, head))
        }
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state >> 1)
        }
        for (name, bytes) in cases {
            // The corpus heads are mostly image data: their metadata is in the first 64 KB.
            let span = min(bytes.count, 64 << 10)
            for round in 0..<4000 {
                var mutated = bytes
                for _ in 0...(next() % 8) {
                    mutated[next() % span] = UInt8(truncatingIfNeeded: next())
                }
                assertSane(mutated, "\(name) round \(round)")
            }
        }
    }

    /// A box or a TIFF that points at itself, or a CR3 box of a 64-bit size beyond the file, ends the walk.
    func testLoopsAndLargeSizesEndTheWalk() {
        var cr3 = Self.cr3(Self.canonAFInfo(width: 4000, height: 3000, points: [(10, 10, 0, 0)], inFocus: [0]))
        // moov's size 1 (after the 24-byte ftyp): a 64-bit size follows, here 2^63 − 1.
        cr3.replaceSubrange(24..<28, with: Self.u32(1, false))
        cr3.replaceSubrange(32..<40, with: [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertNil(AFPoint.area(in: cr3))
        // An EXIF IFD at IFD0's own offset: IFD0 has no maker notes.
        let looped = Self.header(true) + Self.ifd([Self.ascii(0x010F, "Canon"),
                                                   Field(tag: 0x8769, type: 4, count: 1, bytes: Self.u32(8, true))], at: 8, true)
        XCTAssertNil(AFPoint.area(in: looped))
    }
}
