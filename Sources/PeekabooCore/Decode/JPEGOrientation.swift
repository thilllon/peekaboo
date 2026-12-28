import Foundation
import ImageIO

/// Bytes of a file to put others in the place of. As long as the old ones they are written where they are; else what
/// follows them moves, and the file is written anew (`FileOperations.rewrite`).
public struct ByteEdit: Equatable, Sendable {
    /// In the file as it is before the edits it comes with, which are in order and apart from each other.
    let offset: Int
    let old: [UInt8]
    let new: [UInt8]
}

extension [ByteEdit] {
    /// What takes these back, in the file as they leave it.
    var reversed: [ByteEdit] {
        var shift = 0
        return map { edit in
            defer { shift += edit.new.count - edit.old.count }
            return ByteEdit(offset: edit.offset + shift, old: edit.new, new: edit.old)
        }
    }

    /// How much longer they make the file.
    var growth: Int { reduce(0) { $0 + $1.new.count - $1.old.count } }

    /// Where the last of them ends: what follows is the same before and after.
    var end: Int { last.map { $0.offset + $0.old.count } ?? 0 }

    /// `bytes`, the start of a file, with these edits; nil unless what they replace is there.
    func applied(to bytes: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = [], done = 0
        for edit in self {
            guard edit.offset >= done, edit.offset + edit.old.count <= bytes.count,
                  bytes[edit.offset..<edit.offset + edit.old.count].elementsEqual(edit.old) else { return nil }
            result += bytes[done..<edit.offset] + edit.new
            done = edit.offset + edit.old.count
        }
        return result + bytes[done...]
    }
}

/// How a JPEG says that it is turned, and what to write there to turn it without decoding it (#126): the EXIF Orientation of
/// its first IFD, and `tiff:Orientation` in its XMP when it has one, so that the two never disagree. Its bytes are not to be
/// trusted: every read is checked, and what ImageIO makes of the turned header decides whether it is written at all.
enum JPEGOrientation {
    /// Why a file cannot be turned, as the end of a sentence about it.
    struct Refusal: Error, Equatable {
        let reason: String
        static let format = Refusal(reason: "only a JPEG can keep one without being recompressed")
        static let damaged = Refusal(reason: "its header is damaged")
    }

    /// The longest header read: metadata and colour profile fill some hundred KB at most.
    static let longestHeader = 32 << 20

    /// The header of a JPEG, up to its first scan's data. `read` gives the first bytes of the file, as many as asked for or
    /// as it has.
    static func header(_ read: (_ count: Int) -> [UInt8]?) throws -> [UInt8] {
        var count = 1 << 17
        while let bytes = read(count) {
            guard bytes.starts(with: [0xFF, 0xD8]) else { throw Refusal.format }
            if let end = try segments(bytes)?.last?.body.upperBound { return Array(bytes[..<end]) }
            guard bytes.count == count, count < longestHeader else { break }
            count *= 4
        }
        throw Refusal.damaged
    }

    /// The orientation of the JPEG that begins with `header`, as every decode of it has it: none, and any that is none, is up.
    static func orientation(_ header: [UInt8]) -> CGImagePropertyOrientation? {
        guard let source = CGImageSourceCreateWithData(Data(header) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
    }

    /// What turns the JPEG that begins with `header` by `turn` more. A file without an orientation gets one, and grows.
    static func edits(turning header: [UInt8], by turn: CGImagePropertyOrientation) throws -> [ByteEdit] {
        guard let segments = try segments(header), let new = orientation(header)?.turned(by: turn) else { throw Refusal.damaged }
        let value = UInt8(new.rawValue)
        func isMetadata(_ segment: Segment, _ name: String) -> Bool {
            segment.marker == 0xE1 && header[segment.body].starts(with: name.utf8)
        }
        var edits: [ByteEdit]
        if let exif = segments.first(where: { isMetadata($0, "Exif") }) {
            edits = try Self.edits(exif: exif, of: header, value)
        } else {
            // First of all, but for a JFIF header, which wants to be there.
            let place = segments.first { $0.marker != 0xE0 }!.start
            let table = TIFFWriter(little: false).orientation(value)
            edits = [ByteEdit(offset: place, old: [], new: [0xFF, 0xE1, 0, 34] + Array("Exif\0\0MM\0\u{2A}\0\0\0\u{8}\0\u{1}".utf8)
                              + table + [0, 0, 0, 0])]
        }
        if edits.growth > 0 { edits += try Self.edits(index: segments, of: header, growing: edits) }
        let name = "http://ns.adobe.com/xap/1.0/\0", packets = segments.filter { isMetadata($0, name) }
        guard packets.count <= 4 else { throw Refusal.damaged }  // one, by the book: reading it takes a while
        for packet in packets { edits += try Self.edits(xmp: packet, after: name.utf8.count, of: header, value) }
        edits.sort { $0.offset < $1.offset }
        guard let turned = edits.applied(to: header), orientation(turned) == new else {
            throw Refusal(reason: "its header does not take one")
        }
        return edits
    }

    // MARK: Segments

    private struct Segment {
        let marker: UInt8
        /// Its first byte, 0xFF.
        let start: Int
        /// What follows its length.
        let body: Range<Int>
    }

    /// The segments of a JPEG up to and with the first scan's header; nil when `bytes` end before.
    private static func segments(_ bytes: [UInt8]) throws -> [Segment]? {
        var found: [Segment] = [], start = 2
        while true {
            var at = start
            while at < bytes.count, bytes[at] == 0xFF { at += 1 }  // a marker may have more than one
            guard at + 2 < bytes.count else { return nil }
            let marker = bytes[at], length = Int(bytes[at + 1]) << 8 | Int(bytes[at + 2])
            // Nothing else has a place in a header: no bytes between two segments, no marker without a length, no end.
            guard at > start, marker >= 0xC0, !(0xD0...0xD9).contains(marker), length >= 2 else { throw Refusal.damaged }
            let end = at + 1 + length
            guard end <= bytes.count else { return nil }
            found.append(Segment(marker: marker, start: start, body: at + 3..<end))
            if marker == 0xDA { return found }
            start = end
        }
    }

    // MARK: EXIF

    /// Numbers in the byte order of a TIFF structure.
    private struct TIFFWriter {
        let little: Bool
        func u16(_ value: Int) -> [UInt8] { bytes(value, 2) }
        func u32(_ value: Int) -> [UInt8] { bytes(value, 4) }
        private func bytes(_ value: Int, _ count: Int) -> [UInt8] {
            let bytes = (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
            return little ? bytes : bytes.reversed()
        }
        /// An IFD's entry of the orientation `value`.
        func orientation(_ value: UInt8) -> [UInt8] { u16(0x0112) + u16(3) + u32(1) + u16(Int(value)) + [0, 0] }
    }

    /// The orientation `value` in the EXIF `segment`: in place, or in a new first IFD at the segment's end when its first IFD
    /// has none, or none that is read as one. The old IFD's entries keep what they point to.
    private static func edits(exif segment: Segment, of header: [UInt8], _ value: UInt8) throws -> [ByteEdit] {
        let start = segment.body.lowerBound + 6
        guard header[segment.body].starts(with: Array("Exif\0\0".utf8)),
              let tiff = JPEGScan.TIFFReader(Array(header[start..<segment.body.upperBound])), tiff.u16(2) == 42,
              let ifd = tiff.u32(4), ifd >= 8, let count = tiff.u16(ifd), ifd + 2 + count * 12 <= tiff.bytes.count else {
            throw Refusal.damaged
        }
        let writer = TIFFWriter(little: tiff.little)
        let entries = (0..<count).map { ifd + 2 + $0 * 12 }
        // All of them, should there be two: readers differ in which one they take.
        let valid = entries.filter { tiff.u16($0) == 0x0112 && tiff.u16($0 + 2) == 3 && tiff.u32($0 + 4) == 1 }
        guard valid.isEmpty else {
            return valid.map {
                ByteEdit(offset: start + $0 + 8, old: Array(tiff.bytes[$0 + 8..<$0 + 10]), new: writer.u16(Int(value)))
            }
        }
        let others = entries.filter { tiff.u16($0) != 0x0112 }
        let before = others.prefix { tiff.u16($0)! < 0x0112 }
        func copied(_ entries: ArraySlice<Int>) -> [UInt8] { entries.flatMap { tiff.bytes[$0..<$0 + 12] } }
        let padding = tiff.bytes.count % 2  // an IFD begins at an even offset
        let table = [UInt8](repeating: 0, count: padding) + writer.u16(others.count + 1)
            + copied(before) + writer.orientation(value) + copied(others.dropFirst(before.count))
            + writer.u32(tiff.u32(ifd + 2 + count * 12) ?? 0)
        let length = 2 + segment.body.count + table.count
        guard length <= 0xFFFF else { throw Refusal(reason: "its EXIF has no room for one") }
        let lengthAt = segment.body.lowerBound - 2
        return [ByteEdit(offset: lengthAt, old: Array(header[lengthAt..<lengthAt + 2]),
                         new: [UInt8(length >> 8), UInt8(length & 0xFF)]),
                ByteEdit(offset: start + 4, old: Array(tiff.bytes[4..<8]), new: writer.u32(tiff.bytes.count + padding)),
                ByteEdit(offset: segment.body.upperBound, old: [], new: table)]
    }

    /// The index of a multi-picture file (MPF: previews, gain maps) after `edits`, which make the first picture longer: it says
    /// how long that one is. The places of the others count from the index itself, so it must not stay behind.
    private static func edits(index segments: [Segment], of header: [UInt8], growing edits: [ByteEdit]) throws -> [ByteEdit] {
        try segments.filter { $0.marker == 0xE2 && header[$0.body].starts(with: Array("MPF\0".utf8)) }.compactMap { segment in
            guard segment.start >= edits.end else { throw Refusal(reason: "the other pictures in it would be lost") }
            let start = segment.body.lowerBound + 4
            guard let index = JPEGScan.TIFFReader(Array(header[start..<segment.body.upperBound])), let ifd = index.u32(4),
                  let count = index.u16(ifd),
                  let list = (0..<count).map({ ifd + 2 + $0 * 12 }).first(where: { index.u16($0) == 0xB002 }),
                  let first = index.u32(list + 8), let size = index.u32(first + 4), index.u32(first + 8) == 0, size > 0 else {
                return nil
            }
            return ByteEdit(offset: start + first + 4, old: Array(index.bytes[first + 4..<first + 8]),
                            new: TIFFWriter(little: index.little).u32(size + edits.growth))
        }
    }

    // MARK: XMP

    /// `value` for the photo's own `tiff:Orientation` in the XMP packet that `segment` holds after `name` bytes; none when it has
    /// none or that one already. A packet can hold others (of the photos a panorama was made from, say): which is the photo's,
    /// only reading it again tells, in a JPEG, where ImageIO takes it in every form it takes from a file (alone it wants an
    /// `x:xmpmeta` around it, which old and some other writers leave out).
    private static func edits(xmp segment: Segment, after name: Int, of header: [UInt8], _ value: UInt8) throws -> [ByteEdit] {
        func metadata(_ segment: [UInt8]) -> CGImageMetadata? {
            CGImageSourceCreateWithData(Data([0xFF, 0xD8] + segment + onePixel) as CFData, nil)
                .flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
        }
        func read(_ segment: [UInt8]) -> String? {
            metadata(segment).flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, "tiff:Orientation" as CFString) as String? }
        }
        var bytes = Array(header[segment.start..<segment.body.upperBound])
        let own = read(bytes), digit = UInt8(ascii: "0") + value
        guard own != "\(value)" else { return [] }
        let places = digits(of: "tiff:Orientation", in: bytes)
        if own == nil {
            // It has none of its own; or ImageIO does not read it, which other readers may (a byte order mark before it, a prefix
            // that is not declared), or stops at a fault in the XML, where they may go on.
            let packet = header[segment.body].dropFirst(name).prefix { $0 != 0 }
            if !places.contains(where: { bytes[$0] != digit }) { return [] }
            let isRead = metadata(bytes).flatMap { CGImageMetadataCopyTags($0) }.map { CFArrayGetCount($0) > 0 } ?? false
            if isRead, XMLParser(data: Data(packet)).parse() { return [] }
        } else {
            for at in places.prefix(16) {
                let was = bytes[at]
                bytes[at] = digit
                if read(bytes) == "\(value)" { return [ByteEdit(offset: segment.start + at, old: [was], new: [digit])] }
                bytes[at] = was
            }
        }
        throw Refusal(reason: "its XMP has one that cannot be changed in place")
    }

    /// The rest of a JPEG of one pixel, up to its scan's data: ImageIO reads no segment of a file without a picture.
    private static let onePixel: [UInt8] = {
        func segment(_ marker: UInt8, _ body: [UInt8]) -> [UInt8] { [0xFF, marker, 0, UInt8(body.count + 2)] + body }
        let codes = [1] + [UInt8](repeating: 0, count: 16)
        return segment(0xDB, [0] + [UInt8](repeating: 1, count: 64)) + segment(0xC0, [8, 0, 1, 0, 1, 1, 1, 0x11, 0])
            + segment(0xC4, [0] + codes) + segment(0xC4, [0x10] + codes) + segment(0xDA, [1, 1, 0, 0, 63, 0])
    }()

    /// Where `name` has a value of one digit in `packet`: `name="6"`, or `<name>6</name>`.
    private static func digits(of name: String, in packet: [UInt8]) -> [Int] {
        let name = Array(name.utf8), blank: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var found: [Int] = [], from = 0
        while let match = packet[from...].firstRange(of: name) {
            from = match.upperBound
            var at = from
            func skipBlanks() { while at < packet.count, blank.contains(packet[at]) { at += 1 } }
            skipBlanks()
            guard at < packet.count else { break }
            var close = UInt8(ascii: "<")
            if packet[at] == UInt8(ascii: "=") {
                at += 1
                skipBlanks()
                guard at < packet.count, packet[at] == UInt8(ascii: "\"") || packet[at] == UInt8(ascii: "'") else { continue }
                close = packet[at]
            } else if packet[at] != UInt8(ascii: ">") {
                continue
            }
            at += 1
            skipBlanks()
            let digit = at
            at += 1
            skipBlanks()
            if at < packet.count, packet[at] == close, (0x30...0x39).contains(packet[digit]) { found.append(digit) }
        }
        return found
    }
}
