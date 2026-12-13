import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// The metadata window's report (#121): every EXIF, TIFF, GPS, IPTC and XMP field of a file, in sections, and where it
/// was taken.
final class MetadataReportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// A small JPEG with EXIF, TIFF, GPS (south and west) and IPTC properties, then XMP merged in.
    static func writePhoto(_ url: URL, latitude: Double? = 33.8568, longitude: Double = 151.2153) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        var properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8,
                                             kCGImagePropertyExifISOSpeedRatings: [200],
                                             kCGImagePropertyExifDateTimeOriginal: "2026:05:01 10:11:12",
                                             kCGImagePropertyExifLensModel: "RF 50mm F1.2"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "EOS R5"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["harbour", "bridge"],
                                             kCGImagePropertyIPTCCity: "Sydney"],
        ]
        if let latitude {
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: latitude,
                                                         kCGImagePropertyGPSLatitudeRef: "S",
                                                         kCGImagePropertyGPSLongitude: longitude,
                                                         kCGImagePropertyGPSLongitudeRef: "W"]
        }
        let plain = url.deletingLastPathComponent().appendingPathComponent("plain-" + url.lastPathComponent)
        let first = try XCTUnwrap(CGImageDestinationCreateWithURL(plain as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(first, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(first))
        // Then XMP: a creator, a structure and a namespace of its own.
        let xmp = CGImageMetadataCreateMutable()
        XCTAssertTrue(CGImageMetadataSetValueWithPath(xmp, nil, "xmp:CreatorTool" as CFString, "Peekaboo Tests" as CFString))
        XCTAssertTrue(CGImageMetadataSetValueWithPath(xmp, nil, "photoshop:Headline" as CFString, "Opera House" as CFString))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(plain as CFURL, nil))
        let second = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        var error: Unmanaged<CFError>?
        let options = [kCGImageDestinationMetadata: xmp, kCGImageDestinationMergeMetadata: true] as CFDictionary
        XCTAssertTrue(CGImageDestinationCopyImageSource(second, source, options, &error), "\(String(describing: error))")
        try FileManager.default.removeItem(at: plain)
    }

    private func value(_ report: MetadataReport, _ section: String, _ name: String) -> String? {
        report.sections.first { $0.title == section }?.fields.first { $0.name == name }?.value
    }

    func testEveryDictionaryAndTheXMPAreSectionsInOrder() throws {
        let url = directory.appendingPathComponent("photo.jpg")
        try Self.writePhoto(url)
        let report = try XCTUnwrap(MetadataReport.read(url))
        let titles = report.sections.map(\.title)
        XCTAssertEqual(Array(titles.prefix(6)), ["Image", "EXIF", "TIFF", "GPS", "IPTC", "JFIF"], "\(titles)")
        XCTAssertEqual(titles.last, "XMP")
        XCTAssertEqual(value(report, "Image", "Pixel Width"), "64")
        XCTAssertEqual(value(report, "EXIF", "Exposure Time"), "1/250 s")
        XCTAssertEqual(value(report, "EXIF", "F Number"), "2.8")
        XCTAssertEqual(value(report, "EXIF", "ISO Speed Ratings"), "200")
        XCTAssertEqual(value(report, "EXIF", "Lens Model"), "RF 50mm F1.2")
        XCTAssertEqual(value(report, "EXIF", "Date Time Original"), "2026:05:01 10:11:12")
        XCTAssertEqual(value(report, "TIFF", "Model"), "EOS R5")
        XCTAssertEqual(value(report, "IPTC", "Keywords"), "harbour, bridge")
        XCTAssertEqual(value(report, "IPTC", "City"), "Sydney")
        XCTAssertEqual(value(report, "XMP", "xmp:CreatorTool"), "Peekaboo Tests")
        XCTAssertEqual(value(report, "XMP", "photoshop:Headline"), "Opera House")
        // The XMP namespaces ImageIO fills from EXIF and TIFF are their sections' already.
        let xmp = try XCTUnwrap(report.sections.last?.fields.map(\.name))
        XCTAssertFalse(xmp.contains { $0.hasPrefix("exif:") || $0.hasPrefix("tiff:") }, "\(xmp)")
        for section in report.sections {
            XCTAssertFalse(section.fields.isEmpty, section.title)
            XCTAssertEqual(section.fields.map(\.name),
                           section.fields.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                           "\(section.title): by name")
        }
    }

    func testTheGPSReferencesSignTheLocation() throws {
        let url = directory.appendingPathComponent("photo.jpg")
        try Self.writePhoto(url)
        let location = try XCTUnwrap(MetadataReport.read(url)?.location)
        XCTAssertEqual(location.latitude, -33.8568, accuracy: 1e-4)
        XCTAssertEqual(location.longitude, -151.2153, accuracy: 1e-4)
        XCTAssertEqual(MetadataReport.location(["Latitude": 48.85, "LatitudeRef": "N", "Longitude": 2.35, "LongitudeRef": "E"]),
                       .init(latitude: 48.85, longitude: 2.35))
        XCTAssertNil(MetadataReport.location(["Latitude": 48.85, "LatitudeRef": "N"]), "no longitude")
        XCTAssertNil(MetadataReport.location(["Latitude": 148.0, "Longitude": 2.0]), "out of range")
        XCTAssertNil(MetadataReport.location(nil))

        let none = directory.appendingPathComponent("none.jpg")
        try Self.writePhoto(none, latitude: nil)
        let report = try XCTUnwrap(MetadataReport.read(none))
        XCTAssertNil(report.location)
        XCTAssertFalse(report.sections.contains { $0.title == "GPS" })
    }

    func testNamesAndValuesRead() {
        XCTAssertEqual(MetadataReport.name("ExposureTime"), "Exposure Time")
        XCTAssertEqual(MetadataReport.name("ISOSpeedRatings"), "ISO Speed Ratings")
        XCTAssertEqual(MetadataReport.name("PixelXDimension"), "Pixel X Dimension")
        XCTAssertEqual(MetadataReport.name("Model"), "Model")
        XCTAssertEqual(MetadataReport.title(ofDictionary: "{MakerCanon}"), "Canon Maker Notes")
        XCTAssertEqual(MetadataReport.title(ofDictionary: "{ExifAux}"), "EXIF Aux")
        XCTAssertEqual(MetadataReport.title(ofDictionary: "{PNG}"), "PNG")
        XCTAssertEqual(MetadataReport.text(NSNumber(value: 0.5), key: "ExposureTime"), "1/2 s")
        XCTAssertEqual(MetadataReport.text(NSNumber(value: 2.0), key: "ExposureTime"), "2")
        XCTAssertEqual(MetadataReport.text(NSNumber(value: 1.0 / 3)), "0.333333")
        XCTAssertEqual(MetadataReport.text(kCFBooleanTrue as Any), "Yes")
        XCTAssertEqual(MetadataReport.text(Data(count: 12)), "12 bytes")
        XCTAssertNil(MetadataReport.text("  "), "an empty value is no field")
        let long = MetadataReport.text(String(repeating: "x", count: 2000))
        XCTAssertEqual(long?.count, MetadataReport.maximumLength + 1)
    }

    func testAFileImageIOCannotReadHasNoReport() throws {
        let url = directory.appendingPathComponent("text.jpg")
        try Data("not an image".utf8).write(to: url)
        XCTAssertNil(MetadataReport.read(url))
        XCTAssertNil(MetadataReport.read(directory.appendingPathComponent("missing.jpg")))
    }
}
