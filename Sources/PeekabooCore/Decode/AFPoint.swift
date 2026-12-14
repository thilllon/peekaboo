import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// The AF point the camera focused with (#117), from the maker notes ImageIO does not read: Canon's `AFInfo2` (CR3,
/// CR2, JPEG), Nikon's `AFInfo2` of version 03xx (the Z 5, Z 6, Z 6II, Z 7, Z 7II, Z 50, Z fc and Z 30: NEF, JPEG) and
/// Sony's `FocusLocation` with `FocusFrameSize` (ARW, JPEG). EXIF's `SubjectArea` (iPhones) comes from the probe's
/// `CaptureMetadata` instead (`region(of:width:height:)`).
///
/// Every number is the file's, so untrusted: each read is bounded by the file, each count and offset checked before it is
/// used, and an area outside the image is no area. A read takes a handful of `pread`s of a few KB (a CR3: 9 KB), so a
/// key asks for it; never at launch, in the probe or on the main thread.
public enum AFPoint {
    /// The AF area of the file at `url`: a rectangle (zero-sized for a point) in fractions of the image as stored (before
    /// its EXIF orientation), origin top left, y down. Nil for a file of another maker, a format it does not know, an AF
    /// point the camera did not record (manual focus), or one that is not in the picture.
    public static func read(_ url: URL) -> CGRect? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return area(in: Reader(size: Int(st.st_size)) { offset, count in
            var data = [UInt8](repeating: 0, count: count)
            let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
            return n == count ? data : nil
        })
    }

    /// `read(_:)` of a file's bytes (tests).
    static func area(in bytes: [UInt8]) -> CGRect? {
        area(in: Reader(size: bytes.count) { Array(bytes[$0..<$0 + $1]) })
    }

    /// EXIF's subject area (`SubjectArea`, `SubjectLocation`) of an image of `width` × `height` stored pixels, as
    /// `read(_:)` gives an AF area; nil when it is not in the picture.
    public static func region(of area: SubjectArea, width: Int, height: Int) -> CGRect? {
        guard width > 0, height > 0, (0...width).contains(area.x), (0...height).contains(area.y),
              area.width >= 0, area.height >= 0 else { return nil }
        return clipped(CGRect(x: Double(area.x) - Double(area.width) / 2, y: Double(area.y) - Double(area.height) / 2,
                              width: Double(area.width), height: Double(area.height)),
                       width: Double(width), height: Double(height))
    }

    /// `rect`, in fractions of the image as stored, in fractions of the picture as shown with its EXIF `orientation`
    /// applied (what `Renderer.zoom(toRegion:)` takes).
    public static func oriented(_ rect: CGRect, _ orientation: CGImagePropertyOrientation) -> CGRect {
        func map(_ u: Double, _ v: Double) -> (Double, Double) {
            switch orientation {
            case .up: return (u, v)
            case .upMirrored: return (1 - u, v)
            case .down: return (1 - u, 1 - v)
            case .downMirrored: return (u, 1 - v)
            case .leftMirrored: return (v, u)
            case .right: return (1 - v, u)
            case .rightMirrored: return (1 - v, 1 - u)
            case .left: return (v, 1 - u)
            @unknown default: return (u, v)
            }
        }
        let a = map(rect.minX, rect.minY), b = map(rect.maxX, rect.maxY)
        return CGRect(x: min(a.0, b.0), y: min(a.1, b.1), width: abs(a.0 - b.0), height: abs(a.1 - b.1))
    }

    // MARK: - Containers

    /// The file's bytes, read on demand: every read within the file and at most `maximumRead` long.
    struct Reader {
        let size: Int
        let fetch: (_ offset: Int, _ count: Int) -> [UInt8]?

        /// The largest read: a Canon `AFInfo2` of 1,053 points (EOS R5 Mark II) is 8.8 KB.
        static let maximumRead = 256 << 10

        func bytes(_ offset: Int, _ count: Int) -> [UInt8]? {
            guard offset >= 0, count >= 0, count <= Self.maximumRead, offset <= size - count else { return nil }
            return count == 0 ? [] : fetch(offset, count)
        }
    }

    static func area(in reader: Reader) -> CGRect? {
        guard let head = reader.bytes(0, 12) else { return nil }
        if head[4..<12].elementsEqual("ftypcrx ".utf8) { return canonCR3(reader) }
        if head[0] == 0xFF, head[1] == 0xD8 { return jpeg(reader) }
        return TIFF(reader, base: 0).flatMap(exif)
    }

    /// A JPEG's EXIF: the TIFF in its `Exif` APP1 segment, among the segments before the image data.
    private static func jpeg(_ reader: Reader) -> CGRect? {
        var offset = 2
        for _ in 0..<64 {
            guard let marker = reader.bytes(offset, 4), marker[0] == 0xFF else { return nil }
            // Start of scan, end of image, or a marker without a length: no more metadata.
            guard marker[1] != 0xDA, marker[1] != 0xD9, !(0xD0...0xD8).contains(marker[1]) else { return nil }
            let length = Int(marker[2]) << 8 | Int(marker[3])
            guard length >= 2 else { return nil }
            if marker[1] == 0xE1, length >= 16, let id = reader.bytes(offset + 4, 6), id.elementsEqual("Exif\0\0".utf8) {
                return TIFF(reader, base: offset + 10).flatMap(exif)
            }
            offset += 2 + length
        }
        return nil
    }

    /// A CR3's EXIF, which Canon splits into TIFFs in boxes of the `moov` box's Canon `uuid` box: `CMT3` holds the maker
    /// notes as a TIFF of their own (offsets from its start).
    private static func canonCR3(_ reader: Reader) -> CGRect? {
        guard let moov = box("moov", in: reader, from: 0, to: reader.size) else { return nil }
        let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]
        guard let uuid = box("uuid", in: reader, from: moov.lowerBound, to: moov.upperBound, uuid: canonUUID),
              let cmt3 = box("CMT3", in: reader, from: uuid.lowerBound + 16, to: uuid.upperBound),
              let notes = TIFF(reader, base: cmt3.lowerBound), let entries = notes.entries(at: notes.firstIFD) else { return nil }
        return canon(notes, entries)
    }

    /// The payload of the first box of `type` among the boxes in `start..<end` (with `uuid`, the first `uuid` box of that
    /// user type: its payload after the type), as a range of the file.
    private static func box(_ type: String, in reader: Reader, from start: Int, to end: Int, uuid: [UInt8]? = nil) -> Range<Int>? {
        let fourCC = Array(type.utf8)
        var offset = start
        for _ in 0..<64 {
            guard end - offset >= 8, let head = reader.bytes(offset, 8) else { return nil }
            var size = be(head, 0, 4)
            var header = 8
            if size == 1 {
                guard end - offset >= 16, let large = reader.bytes(offset + 8, 8) else { return nil }
                size = be(large, 0, 8)
                header = 16
            } else if size == 0 {
                size = end - offset
            }
            // Compared without `offset + size`, which a 64-bit size could overflow.
            guard size >= header, size <= end - offset else { return nil }
            if head[4..<8].elementsEqual(fourCC) {
                guard let uuid else { return offset + header..<offset + size }
                if size - header >= 16, reader.bytes(offset + header, 16) == uuid { return offset + header..<offset + size }
            }
            offset += size
        }
        return nil
    }

    // MARK: - TIFF and maker notes

    /// A TIFF structure at `base` of the file: its byte order and IFDs, offsets counted from `base`.
    struct TIFF {
        let reader: Reader
        let base: Int
        let little: Bool
        let firstIFD: Int

        init?(_ reader: Reader, base: Int) {
            guard let head = reader.bytes(base, 8) else { return nil }
            if head[0] == 0x49, head[1] == 0x49, head[2] == 0x2A, head[3] == 0 {
                little = true
            } else if head[0] == 0x4D, head[1] == 0x4D, head[2] == 0, head[3] == 0x2A {
                little = false
            } else {
                return nil
            }
            self.reader = reader
            self.base = base
            firstIFD = little ? le(head, 4, 4) : be(head, 4, 4)
        }

        func number(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> Int {
            little ? le(bytes, offset, width) : be(bytes, offset, width)
        }

        struct Entry {
            let tag: Int
            let type: Int
            let count: Int
            /// The value's 4 bytes: the value itself when it fits, else its offset.
            let field: [UInt8]
        }

        /// The entries of the IFD at `offset`; nil when it is not in the file or claims more than 1,024 entries.
        func entries(at offset: Int) -> [Entry]? {
            guard let head = reader.bytes(base + offset, 2) else { return nil }
            let count = number(head, 0, 2)
            guard count <= 1024, let table = reader.bytes(base + offset + 2, 12 * count) else { return nil }
            return (0..<count).map { i in
                let at = 12 * i
                return Entry(tag: number(table, at, 2), type: number(table, at + 2, 2), count: number(table, at + 4, 4),
                             field: Array(table[at + 8..<at + 12]))
            }
        }

        /// The bytes of `entry`'s value; nil for an unknown type or one not in the file.
        func value(_ entry: Entry) -> [UInt8]? {
            let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]
            guard let size = sizes[entry.type], entry.count <= Reader.maximumRead / size else { return nil }
            let length = size * entry.count
            return length <= 4 ? Array(entry.field.prefix(length)) : reader.bytes(base + number(entry.field, 0, 4), length)
        }

        /// The unsigned 16-bit values of a SHORT entry.
        func shorts(_ entry: Entry) -> [Int]? {
            guard entry.type == 3, let bytes = value(entry) else { return nil }
            return (0..<entry.count).map { number(bytes, 2 * $0, 2) }
        }

        /// The offset of the IFD an entry points to (a LONG or an IFD).
        func pointer(_ entry: Entry) -> Int? {
            entry.type == 4 || entry.type == 13 ? number(entry.field, 0, 4) : nil
        }
    }

    /// The maker notes of a TIFF's EXIF IFD, by the camera's make.
    private static func exif(_ tiff: TIFF) -> CGRect? {
        guard let ifd0 = tiff.entries(at: tiff.firstIFD),
              let make = ifd0.first(where: { $0.tag == 0x010F && $0.type == 2 }).flatMap(tiff.value),
              let exifOffset = ifd0.first(where: { $0.tag == 0x8769 }).flatMap(tiff.pointer),
              let exif = tiff.entries(at: exifOffset),
              let notes = exif.first(where: { $0.tag == 0x927C && $0.count >= 16 }) else { return nil }
        let at = tiff.number(notes.field, 0, 4)
        guard let header = tiff.reader.bytes(tiff.base + at, 16) else { return nil }
        let name = String(decoding: make.prefix(16), as: UTF8.self).uppercased()
        switch ["CANON", "NIKON", "SONY"].first(where: name.hasPrefix) {
        case "CANON":
            // An IFD at once, its offsets from the TIFF's start.
            return tiff.entries(at: at).flatMap { canon(tiff, $0) }
        case "NIKON":
            // "Nikon\0", a version (2.x), then a TIFF of their own.
            guard header.starts(with: Array("Nikon\0".utf8)), header[6] == 2,
                  let notes = TIFF(tiff.reader, base: tiff.base + at + 10),
                  let entries = notes.entries(at: notes.firstIFD) else { return nil }
            return nikon(notes, entries)
        case "SONY":
            // An IFD, after "SONY DSC \0\0\0" in JPEGs and some ARWs; offsets from the TIFF's start.
            let skip = header.starts(with: Array("SONY ".utf8)) ? 12 : 0
            return tiff.entries(at: at + skip).flatMap { sony(tiff, $0) }
        default:
            return nil
        }
    }

    /// Canon's `AFInfo2` (0x0026): u16 size, area mode, point count n, valid points, image width and height, AF image
    /// width and height, then n widths, n heights, n x and n y (signed, from the centre, y up), and bit sets of the
    /// points in focus and of those selected. The points in focus, else those selected, as one rectangle.
    static func canon(_ tiff: TIFF, _ entries: [TIFF.Entry]) -> CGRect? {
        guard let info = entries.first(where: { $0.tag == 0x0026 }).flatMap(tiff.shorts), info.count >= 8 else { return nil }
        let n = info[2], words = (info[2] + 15) / 16
        var width = info[6], height = info[7]
        if width == 0 || height == 0 { (width, height) = (info[4], info[5]) }
        guard n > 0, width > 0, height > 0, info.count >= 8 + 4 * n + 2 * words else { return nil }
        func signed(_ v: Int) -> Int { v >= 0x8000 ? v - 0x10000 : v }
        func points(bits start: Int) -> [Int] {
            (0..<n).filter { info[start + $0 / 16] >> ($0 % 16) & 1 == 1 }
        }
        var chosen = points(bits: 8 + 4 * n)
        if chosen.isEmpty { chosen = points(bits: 8 + 4 * n + words) }
        var area: CGRect?
        for i in chosen {
            let w = Double(info[8 + i]), h = Double(info[8 + n + i])
            let x = Double(width) / 2 + Double(signed(info[8 + 2 * n + i]))
            let y = Double(height) / 2 - Double(signed(info[8 + 3 * n + i]))
            let point = CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
            area = area.map { $0.union(point) } ?? point
        }
        return area.flatMap { clipped($0, width: Double(width), height: Double(height)) }
    }

    /// Nikon's `AFInfo2` (0x00B7) of version 03xx (the Z 5, Z 6, Z 6II, Z 7, Z 7II, Z 50, Z fc and Z 30): u16 AF image
    /// width and height at 0x2A, the AF area's centre at 0x2E and its size at 0x32. Other versions (the DSLRs' AF point
    /// grids; the later 04xx of the Z 8, Z 9, Z f, Z 6III, Z 5II and Z 50II) are not read.
    static func nikon(_ tiff: TIFF, _ entries: [TIFF.Entry]) -> CGRect? {
        guard let entry = entries.first(where: { $0.tag == 0x00B7 && $0.type == 7 }), let info = tiff.value(entry),
              info.count >= 0x36, info[0] == 0x30, info[1] == 0x33 else { return nil }
        let width = tiff.number(info, 0x2A, 2), height = tiff.number(info, 0x2C, 2)
        let x = tiff.number(info, 0x2E, 2), y = tiff.number(info, 0x30, 2)
        let w = tiff.number(info, 0x32, 2), h = tiff.number(info, 0x34, 2)
        guard width > 0, height > 0, x <= width, y <= height, x > 0 || y > 0 else { return nil }
        return clipped(CGRect(x: Double(x) - Double(w) / 2, y: Double(y) - Double(h) / 2, width: Double(w), height: Double(h)),
                       width: Double(width), height: Double(height))
    }

    /// Sony's `FocusLocation` (0x2027): u16 image width, height, and the focus point's x and y in it; the frame's size
    /// from `FocusFrameSize` (0x2037: width, height, and 257 when they are valid).
    static func sony(_ tiff: TIFF, _ entries: [TIFF.Entry]) -> CGRect? {
        guard let location = entries.first(where: { $0.tag == 0x2027 }).flatMap(tiff.shorts), location.count >= 4 else {
            return nil
        }
        let (width, height, x, y) = (location[0], location[1], location[2], location[3])
        guard width > 0, height > 0, x <= width, y <= height, x > 0 || y > 0 else { return nil }
        var w = 0, h = 0
        if let frame = entries.first(where: { $0.tag == 0x2037 }).flatMap(tiff.shorts), frame.count >= 3, frame[2] == 257 {
            (w, h) = (frame[0], frame[1])
        }
        return clipped(CGRect(x: Double(x) - Double(w) / 2, y: Double(y) - Double(h) / 2, width: Double(w), height: Double(h)),
                       width: Double(width), height: Double(height))
    }

    /// `rect`, in pixels of a `width` × `height` image, within it and in fractions of it; nil when its centre is outside.
    private static func clipped(_ rect: CGRect, width: Double, height: Double) -> CGRect? {
        guard (0...width).contains(rect.midX), (0...height).contains(rect.midY) else { return nil }
        let inside = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let kept = inside.isNull ? CGRect(x: rect.midX, y: rect.midY, width: 0, height: 0) : inside
        return CGRect(x: kept.minX / width, y: kept.minY / height, width: kept.width / width, height: kept.height / height)
    }

    private static func be(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> Int {
        (0..<width).reduce(0) { $0 << 8 | Int(bytes[offset + $1]) }
    }

    private static func le(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> Int {
        (0..<width).reversed().reduce(0) { $0 << 8 | Int(bytes[offset + $1]) }
    }
}
