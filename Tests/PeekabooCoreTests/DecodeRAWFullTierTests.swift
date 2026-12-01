import CoreGraphics
import Foundation
import ImageIO
import Metal
import XCTest
@testable import PeekabooCore

/// A camera RAW's full tier (#97): the full-size JPEG the camera embedded, found in the file's properties (or a CR3's
/// container, `DecodeCR3Tests`) without decoding anything, unless the RAW decode is asked for (`fromRAW`); every RAW tier
/// says what it was made from (`RAWSource`). With `$PEEKABOO_CORPUS`, the corpus RAWs of each family.
final class DecodeRAWFullTierTests: XCTestCase {
    private func info(_ width: Int, _ height: Int) -> ImageInfo {
        ImageInfo(pixelWidth: width, pixelHeight: height, orientation: .up, typeIdentifier: "com.nikon.raw-image",
                  hasAlpha: false, hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
    }

    /// Full size: the RAW's aspect ratio and long side within 1 %, in either orientation.
    func testAFullSizeJPEGHasTheAspectAndTheLongSideOfTheRAW() {
        let nef = info(8256, 5504)
        XCTAssertTrue(ImageIODecoder.isFullSize(8256, 5504, of: nef))
        XCTAssertTrue(ImageIODecoder.isFullSize(5504, 8256, of: nef), "either orientation (a DNG's preview)")
        XCTAssertTrue(ImageIODecoder.isFullSize(8200, 5467, of: nef), "a few pixels of the crop left out")
        XCTAssertFalse(ImageIODecoder.isFullSize(8000, 5333, of: nef), "3 % smaller")
        XCTAssertFalse(ImageIODecoder.isFullSize(1620, 1080, of: nef))
        XCTAssertFalse(ImageIODecoder.isFullSize(8256, 6192, of: nef), "another aspect ratio")
        XCTAssertFalse(ImageIODecoder.isFullSize(1616, 1080, of: info(9504, 6336)), "Sony ARW")
        XCTAssertFalse(ImageIODecoder.isFullSize(4416, 2944, of: info(6240, 4160)), "Fujifilm RAF")
        XCTAssertFalse(ImageIODecoder.isFullSize(0, 0, of: nef), "a rendition listed without a size")
        XCTAssertFalse(ImageIODecoder.isFullSize(8256, 5504, of: info(0, 0)))
    }

    /// The JPEGs come from the file properties ImageIO reads with the metadata: its `{raw}` list and the file contents'
    /// thumbnail images. An entry without a size, or with a value of another type, is left out, and so is anything else.
    func testTheEmbeddedJPEGsComeFromTheFileProperties() {
        let nef: [String: Any] = ["{raw}": ["Thumbnails": [
            ["Width": 8256, "Height": 5504, "JPEGOffset": 5_317_632, "JPEGLength": 3_667_715],
            ["Width": 0, "Height": 0, "JPEGOffset": 40304, "JPEGLength": 14_090_239],  // as a CR3's HEVC is listed
            ["Width": "8256", "Height": 5504],
            ["Width": -1, "Height": 5504],
            ["Height": 1080],
            ["Width": 1620, "Height": 1080],
        ]]]
        XCTAssertEqual(ImageIODecoder.embeddedJPEGSizes(nef).map { "\($0.width)x\($0.height)" }, ["8256x5504", "1620x1080"])
        let dng: [String: Any] = [kCGImagePropertyFileContentsDictionary as String: [kCGImagePropertyImages as String: [[
            kCGImagePropertyWidth as String: 4032, kCGImagePropertyHeight as String: 3024,
            kCGImagePropertyThumbnailImages as String: [[kCGImagePropertyWidth as String: 4032,
                                                         kCGImagePropertyHeight as String: 3024]],
        ]]]]
        XCTAssertEqual(ImageIODecoder.embeddedJPEGSizes(dng).map { "\($0.width)x\($0.height)" }, ["4032x3024"])
        let none: [[String: Any]] = [
            [:], ["{raw}": "x"], ["{raw}": ["Thumbnails": 3]], ["{raw}": ["Thumbnails": [7]]],
            [kCGImagePropertyRawDictionary as String: ["Thumbnails": [["Width": 10, "Height": 10]]]],
            [kCGImagePropertyFileContentsDictionary as String: [kCGImagePropertyImages as String: "x"]],
        ]
        for properties in none { XCTAssertTrue(ImageIODecoder.embeddedJPEGSizes(properties).isEmpty, "\(properties)") }
    }

    /// The corpus RAWs at the full tier: the Nikon NEF and the ProRAW DNG show their full-size JPEG (the NEF its RAW
    /// decode when asked for), the Sony ARW, the Fujifilm RAF and the HDR PQ Canon CR3 (an HEVC track 1) their RAW
    /// decode. Full size every time, in the lower tiers' geometry; a RAW decode is 16-bit.
    func testTheCorpusRAWsAtTheFullTier() throws {
        guard let path = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"], !path.isEmpty else {
            throw XCTSkip("PEEKABOO_CORPUS is not set")
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        let decoder = ImageIODecoder()
        let cases: [(name: String, fromRAW: Bool, source: RAWSource, screen: RAWSource?)] = [
            ("raw_nikon_z7_46mp_lossless.NEF", false, .jpeg, .jpeg),
            ("raw_nikon_z7_46mp_lossless.NEF", true, .raw, .jpeg),
            ("raw_apple_iphone12pro_proraw.DNG", false, .jpeg, .jpeg),
            ("raw_sony_ilce7rm4_61mp_compressed.ARW", false, .rawOnly, .rawOnly),
            ("raw_fuji_xt4_26mp_compressed.RAF", false, .rawOnly, .jpeg),
            ("raw_canon_eosr5m2_45mp.CR3", false, .rawOnly, nil),
        ]
        var decoded = 0
        for test in cases {
            let url = URL(fileURLWithPath: path).appendingPathComponent("raw/" + test.name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let label = "\(test.name) fromRAW \(test.fromRAW)"
            let info = try decoder.probe(url)
            try autoreleasepool {
                let full = try decoder.decode(url, tier: .full, targetLongSide: 0, pool: pool, partial: nil, fromRAW: test.fromRAW)
                XCTAssertEqual(full.rawSource, test.source, label)
                let swaps = full.orientation.rawValue >= 5
                XCTAssertEqual(swaps ? full.pixels.height : full.pixels.width, info.orientedWidth, label)
                XCTAssertEqual(swaps ? full.pixels.width : full.pixels.height, info.orientedHeight, label)
                XCTAssertEqual(full.pixels.layout == .rgba16, test.source != .jpeg, label)
                let screen = try decoder.decode(url, tier: .screen, targetLongSide: 3456, pool: pool)
                XCTAssertEqual(screen.rawSource, test.screen, label)
            }
            decoded += 1
        }
        if decoded == 0 { throw XCTSkip("no RAW in the corpus") }
    }
}
