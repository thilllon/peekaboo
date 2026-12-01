import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// What the metadata sweep reads from a file's properties (#168): capture time, rating, subject area and camera, every
/// value checked as the untrusted data it is.
final class CaptureMetadataTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// EXIF dates count wall-clock seconds from 1970 as the calendar does, and only real dates of that form count.
    func testExifDatesAreWallClockSeconds() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        for (text, parts) in [("2024:08:20 12:15:58", (2024, 8, 20, 12, 15, 58)), ("1970:01:01 00:00:00", (1970, 1, 1, 0, 0, 0)),
                              ("2000:02:29 23:59:59", (2000, 2, 29, 23, 59, 59)), ("1969:12:31 23:00:00", (1969, 12, 31, 23, 0, 0)),
                              ("2024-08-20T12:15:58", (2024, 8, 20, 12, 15, 58))] {
            let date = calendar.date(from: DateComponents(year: parts.0, month: parts.1, day: parts.2, hour: parts.3,
                                                          minute: parts.4, second: parts.5))!
            XCTAssertEqual(CaptureMetadata.seconds(exifDate: text), date.timeIntervalSince1970, text)
        }
        XCTAssertEqual(CaptureMetadata.seconds(exifDate: "2024:08:20 12:15:58\0"), CaptureMetadata.seconds(exifDate: "2024:08:20 12:15:58"),
                       "a NUL after the 19 characters is the field's end")
        for text in ["0000:00:00 00:00:00", "    :  :     :  :  ", "2023:02:29 10:00:00", "2024:13:01 00:00:00",
                     "2024:04:31 00:00:00", "2024:08:20 24:00:00", "2024:08:20 12:60:00", "2024:08:20", "2024:08-20 12:15:58",
                     "2024:08:20 12:15", "２０２４:08:20 12:15:58", "", "2024:08:20_12:15:58"] {
            XCTAssertNil(CaptureMetadata.seconds(exifDate: text), text)
        }
    }

    /// `SubSecTimeOriginal` holds the digits of a fraction; `OffsetTimeOriginal` an offset from UTC.
    func testFractionsAndOffsets() {
        XCTAssertEqual(CaptureMetadata.fraction(subsec: "48"), 0.48, accuracy: 1e-12)
        XCTAssertEqual(CaptureMetadata.fraction(subsec: "048"), 0.048, accuracy: 1e-12)
        XCTAssertEqual(CaptureMetadata.fraction(subsec: "862878"), 0.862878, accuracy: 1e-12)
        XCTAssertEqual(CaptureMetadata.fraction(subsec: " 7  "), 0.7, accuracy: 1e-12)
        XCTAssertEqual(CaptureMetadata.fraction(subsec: NSNumber(value: 5)), 0.5, accuracy: 1e-12)
        XCTAssertEqual(CaptureMetadata.fraction(subsec: "1234567890123"), 0.123456789, accuracy: 1e-12, "nanoseconds at most")
        for value: Any? in [nil, "", "   ", "x5", NSNull()] { XCTAssertEqual(CaptureMetadata.fraction(subsec: value), 0) }
        XCTAssertEqual(CaptureMetadata.minutes(offset: "+02:00"), 120)
        XCTAssertEqual(CaptureMetadata.minutes(offset: "-05:30"), -330)
        XCTAssertEqual(CaptureMetadata.minutes(offset: "+0545"), 345)
        XCTAssertEqual(CaptureMetadata.minutes(offset: "+00:00"), 0)
        for text in ["", "Z", "02:00", "+2:00", "+19:00", "+02:60", "   :  ", "+02:", "-0"] {
            XCTAssertNil(CaptureMetadata.minutes(offset: text), text)
        }
    }

    /// From the property dictionaries: every field, values out of range or of another type left out.
    func testPropertiesGiveTimeRatingSubjectAreaAndCamera() {
        let full = CaptureMetadata(properties: [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:08:20 12:15:58",
                                             kCGImagePropertyExifSubsecTimeOriginal: "25",
                                             kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
                                             kCGImagePropertyExifSubjectArea: [2009, 1506, 2318, 1390],
                                             kCGImagePropertyExifBodySerialNumber: " 032021001234 "] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R5m2"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCStarRating: 4],
        ])
        let local = CaptureMetadata.seconds(exifDate: "2024:08:20 12:15:58")! + 0.25
        XCTAssertEqual(full.time, CaptureTime(local: local, offsetMinutes: 120))
        XCTAssertEqual(full.time?.utc, local - 7200)
        XCTAssertEqual(full.rating, 4)
        XCTAssertEqual(full.subjectArea, SubjectArea(x: 2009, y: 1506, width: 2318, height: 1390))
        XCTAssertEqual(full.camera, "Canon EOS R5m2 #032021001234")

        // A circle, a point; the aux serial when the body has none; rejected and unrated.
        func metadata(_ exif: [CFString: Any], tiff: [CFString: Any] = [:], aux: [CFString: Any] = [:],
                      iptc: [CFString: Any] = [:]) -> CaptureMetadata {
            CaptureMetadata(exif: exif, tiff: tiff, aux: aux, iptc: iptc)
        }
        XCTAssertEqual(metadata([kCGImagePropertyExifSubjectArea: [10, 20, 30]]).subjectArea,
                       SubjectArea(x: 10, y: 20, width: 30, height: 30))
        XCTAssertEqual(metadata([kCGImagePropertyExifSubjectArea: [10, 20]]).subjectArea, SubjectArea(x: 10, y: 20))
        XCTAssertEqual(metadata([kCGImagePropertyExifSubjectLocation: [11, 22]]).subjectArea, SubjectArea(x: 11, y: 22))
        XCTAssertEqual(metadata([:], tiff: [kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: "NIKON Z 7"],
                                aux: [kCGImagePropertyExifAuxSerialNumber: "6012345"]).camera, "NIKON Z 7 #6012345")
        XCTAssertEqual(metadata([kCGImagePropertyExifBodySerialNumber: "42"]).camera, "#42")
        XCTAssertEqual(metadata([:], iptc: [kCGImagePropertyIPTCStarRating: -1]).rating, -1)
        XCTAssertEqual(metadata([:], iptc: [kCGImagePropertyIPTCStarRating: "0"]).rating, 0)
        // No time without a date; a subsec or an offset alone is nothing.
        XCTAssertNil(metadata([kCGImagePropertyExifSubsecTimeOriginal: "5", kCGImagePropertyExifOffsetTimeOriginal: "+01:00"]).time)
        XCTAssertEqual(metadata([kCGImagePropertyExifDateTimeOriginal: "2024:08:20 12:15:58",
                                 kCGImagePropertyExifOffsetTimeOriginal: "garbage"]).time?.offsetMinutes, nil)

        // Out of range, of another type, or crafted: left out.
        for rating: Any in [6, -2, 2.5, "x", Double.nan, [3]] {
            XCTAssertNil(metadata([:], iptc: [kCGImagePropertyIPTCStarRating: rating]).rating, "\(rating)")
        }
        for area: Any in [[1], [1, 2, 3, 4, 5], [-1, 5], [1, 1 << 21], [1.5, 2], ["1", "2"], "1 2", [Double.infinity, 1]] {
            XCTAssertNil(metadata([kCGImagePropertyExifSubjectArea: area]).subjectArea, "\(area)")
        }
        XCTAssertEqual(metadata([kCGImagePropertyExifDateTimeOriginal: 20240820]).time, nil)
        XCTAssertEqual(metadata([:], tiff: [kCGImagePropertyTIFFModel: String(repeating: "M", count: 10_000)],
                                aux: [kCGImagePropertyExifAuxSerialNumber: String(repeating: "7", count: 200)]).camera?.count,
                       64 + 2 + 64, "the name and the serial are cut to 64 characters each")
        XCTAssertEqual(CaptureMetadata(properties: [:]), CaptureMetadata())
    }

    /// Written by ImageIO into a JPEG, a HEIC and a PNG, read back from the file (`read`) and by the decoder's probe,
    /// which hands the same to the sweep (`ImageInfo.capture`).
    func testReadFromFilesAndTheProbeAgree() throws {
        let expected = CaptureMetadata(time: CaptureTime(local: CaptureMetadata.seconds(exifDate: "2026:11:28 09:30:15")! + 0.125,
                                                         offsetMinutes: -300),
                                       rating: 2, subjectArea: SubjectArea(x: 30, y: 20, width: 10, height: 8),
                                       camera: "Canon EOS R5 #032021001234")
        for type in [UTType.jpeg, .heic, .png] {
            let url = directory.appendingPathComponent("photo.\(type.preferredFilenameExtension!)")
            let written = Self.writeImage(url, type: type, date: "2026:11:28 09:30:15", subsec: "125", offset: "-05:00",
                                          rating: 2, area: [30, 20, 10, 8], make: "Canon", model: "Canon EOS R5",
                                          serial: "032021001234")
            if type == .heic, !written { continue }  // no HEVC encoder (a virtual machine)
            XCTAssertTrue(written, type.identifier)
            XCTAssertEqual(CaptureMetadata.read(url), expected, type.identifier)
            XCTAssertEqual(try ImageIODecoder().probe(url).capture, expected, type.identifier)
        }
        let plain = directory.appendingPathComponent("plain.jpg")
        XCTAssertTrue(Self.writeImage(plain, type: .jpeg))
        XCTAssertEqual(CaptureMetadata.read(plain), CaptureMetadata(), "a file without such metadata is read as empty")
        let text = directory.appendingPathComponent("notes.jpg")
        try Data("not an image".utf8).write(to: text)
        XCTAssertNil(CaptureMetadata.read(text))
        XCTAssertNil(CaptureMetadata.read(directory.appendingPathComponent("missing.jpg")))
    }

    /// A RAW file's properties, read through the first image: never its embedded previews, which asking for the primary
    /// image reads (a fresh copy of each corpus RAW file, not in the page cache: what of it the read brought in).
    func testRAWFilesAreReadWithoutTheirPreviews() throws {
        let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? (NSHomeDirectory() + "/Library/Caches/peekaboo-corpus")
        let raw = URL(fileURLWithPath: corpus).appendingPathComponent("raw", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { throw XCTSkip("no corpus RAW files") }
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let copy = directory.appendingPathComponent("copy-\(file.lastPathComponent)")
            guard copyfile(file.path, copy.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE | COPYFILE_DATA)) == 0 else {
                throw XCTSkip("the volume cannot clone files")
            }
            let metadata = CaptureMetadata.read(copy)
            XCTAssertNotNil(metadata?.time, file.lastPathComponent)
            XCTAssertNotNil(metadata?.camera, file.lastPathComponent)
            let resident = Self.residentBytes(copy)
            XCTAssertLessThan(resident, 2 << 20, "\(file.lastPathComponent): \(resident >> 10) KB read for its properties")
        }
    }

    // MARK: Helpers

    /// A small image of `type` with the given capture metadata (each written only when given); false when ImageIO cannot
    /// write that type here.
    @discardableResult
    static func writeImage(_ url: URL, type: UTType, date: String? = nil, subsec: String? = nil, offset: String? = nil,
                           rating: Int? = nil, area: [Int]? = nil, make: String? = nil, model: String? = nil,
                           serial: String? = nil, width: Int = 64, height: Int = 48) -> Bool {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [0.3, 0.5, 0.7, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var exif: [CFString: Any] = [:]
        exif[kCGImagePropertyExifDateTimeOriginal] = date
        exif[kCGImagePropertyExifSubsecTimeOriginal] = subsec
        exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        exif[kCGImagePropertyExifSubjectArea] = area
        exif[kCGImagePropertyExifBodySerialNumber] = serial
        var tiff: [CFString: Any] = [:]
        tiff[kCGImagePropertyTIFFMake] = make
        tiff[kCGImagePropertyTIFFModel] = model
        var properties: [CFString: Any] = [:]
        if !exif.isEmpty { properties[kCGImagePropertyExifDictionary] = exif }
        if !tiff.isEmpty { properties[kCGImagePropertyTIFFDictionary] = tiff }
        if let rating { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCStarRating: rating] }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    /// Bytes of the file at `url` in the page cache (`mincore` over a mapping of it).
    static func residentBytes(_ url: URL) -> Int {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return 0 }
        let size = Int(info.st_size)
        guard let base = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), base != MAP_FAILED else { return 0 }
        defer { munmap(base, size) }
        let page = Int(getpagesize())
        var pages = [CChar](repeating: 0, count: (size + page - 1) / page)
        guard mincore(base, size, &pages) == 0 else { return 0 }
        return pages.reduce(0) { $0 + Int($1 & 1) } * page
    }
}
