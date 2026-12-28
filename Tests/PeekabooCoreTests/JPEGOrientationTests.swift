import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// JPEGs put together segment by segment.
enum JPEGBytes {
    /// SOI, and the rest of a 64×48 JPEG without any metadata.
    static let soi: [UInt8] = [0xFF, 0xD8]
    static let rest: [UInt8] = {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        let bytes = [UInt8](data as Data)
        var at = 2, rest: [UInt8] = []
        while bytes[at + 1] != 0xDA {
            let next = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if !(0xE0...0xEF).contains(bytes[at + 1]) { rest += bytes[at..<next] }
            at = next
        }
        return rest + bytes[at...]
    }()

    static func file(_ segments: [UInt8]...) -> [UInt8] { soi + segments.flatMap { $0 } + rest }

    static func segment(_ marker: UInt8, _ body: [UInt8]) -> [UInt8] {
        [0xFF, marker, UInt8((body.count + 2) >> 8), UInt8((body.count + 2) & 0xFF)] + body
    }

    static let jfif = segment(0xE0, Array("JFIF\0".utf8) + [1, 1, 0, 0, 1, 0, 1, 0, 0])

    static func number(_ value: Int, _ count: Int, little: Bool) -> [UInt8] {
        let bytes = (0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }
        return little ? bytes : bytes.reversed()
    }

    /// An EXIF segment whose first IFD has `entries` (tag, type, count, value), with `tail` after it, linked to as IFD1.
    static func exif(_ entries: [(Int, Int, Int, Int)], little: Bool = false, tail: [UInt8] = []) -> [UInt8] {
        func n(_ value: Int, _ count: Int) -> [UInt8] { number(value, count, little: little) }
        var tiff = Array((little ? "II" : "MM").utf8) + n(42, 2) + n(8, 4) + n(entries.count, 2)
        for (tag, type, count, value) in entries { tiff += n(tag, 2) + n(type, 2) + n(count, 4) + (type == 3 ? n(value, 2) + [0, 0] : n(value, 4)) }
        tiff += n(tail.isEmpty ? 0 : tiff.count + 4, 4)
        return segment(0xE1, Array("Exif\0\0".utf8) + tiff + tail)
    }

    static func exif(_ orientation: Int, little: Bool = false) -> [UInt8] { exif([(0x0112, 3, 1, orientation)], little: little) }

    /// `wrapper`: the element around the RDF; "" for none.
    static func xmp(_ rdf: String, wrapper: String = "xmpmeta") -> [UInt8] {
        segment(0xE1, Array(("http://ns.adobe.com/xap/1.0/\0<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"
            + (wrapper.isEmpty ? "" : "<x:\(wrapper) xmlns:x=\"adobe:ns:meta/\">")
            + "<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
            + "<rdf:Description rdf:about=\"\" xmlns:tiff=\"http://ns.adobe.com/tiff/1.0/\" xmlns:xmpMM=\"http://ns.adobe.com/xap/1.0/mm/\""
            + rdf + "</rdf:RDF>" + (wrapper.isEmpty ? "" : "</x:\(wrapper)>") + "<?xpacket end=\"w\"?>").utf8))
    }

    /// An MPF index of the first picture, `size` bytes long, and one more `offset` bytes from the index.
    static func mpf(size: Int, offset: Int, little: Bool = false) -> [UInt8] {
        func n(_ value: Int, _ count: Int) -> [UInt8] { number(value, count, little: little) }
        let index = Array((little ? "II" : "MM").utf8) + n(42, 2) + n(8, 4) + n(1, 2) + n(0xB002, 2) + n(7, 2) + n(32, 4) + n(26, 4) + n(0, 4)
        return segment(0xE2, Array("MPF\0".utf8) + index + n(0x030000, 4) + n(size, 4) + n(0, 4) + n(0, 4)
            + n(0, 4) + n(100, 4) + n(offset, 4) + n(0, 4))
    }
}

/// Where a JPEG's orientation is, and what turns it (#126): the bytes only.
final class JPEGOrientationTests: XCTestCase {
    private func orientation(_ bytes: [UInt8]) -> Int? {
        guard let source = CGImageSourceCreateWithData(Data(bytes) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
    }

    private func edits(_ bytes: [UInt8], by turn: Int) throws -> [ByteEdit] {
        let header = try JPEGOrientation.header { Array(bytes.prefix($0)) }
        return try JPEGOrientation.edits(turning: header, by: CGImagePropertyOrientation(rawValue: UInt32(turn))!)
    }

    /// `bytes` turned clockwise by a quarter; checks that taking it back gives the very bytes.
    private func turned(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws -> [UInt8] {
        let edits = try edits(bytes, by: 6), turned = try XCTUnwrap(edits.applied(to: bytes), file: file, line: line)
        XCTAssertEqual(edits.reversed.applied(to: turned), bytes, file: file, line: line)
        XCTAssertEqual(turned.count, bytes.count + edits.growth, file: file, line: line)
        return turned
    }

    private func refusal(_ bytes: [UInt8]) -> String? {
        do { _ = try edits(bytes, by: 6) } catch { return (error as? JPEGOrientation.Refusal)?.reason ?? "\(error)" }
        return nil
    }

    // MARK: The eight orientations

    /// A turn after another is what `AFPoint.oriented`, which maps a region of the stored image, makes of it in two steps.
    func testTurnsCompose() {
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.15)
        let all = (1...8).map { CGImagePropertyOrientation(rawValue: $0)! }
        for first in all {
            XCTAssertEqual(first.turned(by: first.inverse), .up)
            XCTAssertEqual(CGImagePropertyOrientation(turns: first.steps.turns, isMirrored: first.steps.isMirrored), first)
            for then in all {
                let twice = AFPoint.oriented(AFPoint.oriented(region, first), then), once = AFPoint.oriented(region, first.turned(by: then))
                for (a, b) in [(twice.minX, once.minX), (twice.minY, once.minY), (twice.width, once.width)] {
                    XCTAssertEqual(a, b, accuracy: 1e-9, "\(first.rawValue) by \(then.rawValue)")
                }
            }
        }
    }

    /// Two bytes in place, whatever the file's orientation, its byte order and the turn.
    func testAnOrientationIsPatchedInPlace() throws {
        for little in [false, true] {
            for was in 1...8 {
                let bytes = JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.exif([(0x010F, 2, 4, 0x41424300), (0x0112, 3, 1, was), (0x0128, 3, 1, 2)], little: little))
                for turn in 2...8 {
                    let edits = try edits(bytes, by: turn), new = try XCTUnwrap(edits.applied(to: bytes))
                    let wanted = CGImagePropertyOrientation(rawValue: UInt32(was))!.turned(by: CGImagePropertyOrientation(rawValue: UInt32(turn))!)
                    XCTAssertEqual(orientation(new), Int(wanted.rawValue), "\(was) by \(turn)")
                    XCTAssertEqual(new.count, bytes.count)
                    XCTAssertEqual(zip(new, bytes).filter { $0 != $1 }.count, 1, "\(was) by \(turn): one byte differs")
                    XCTAssertEqual(edits.reversed.applied(to: new), bytes)
                }
            }
        }
    }

    /// An orientation that is none counts as up, as it is shown; of two in one IFD both are written.
    func testAnInvalidAndADoubleOrientation() throws {
        for was in [0, 9, 0x0600] {
            XCTAssertEqual(orientation(try turned(JPEGBytes.file(JPEGBytes.exif(was)))), 6)
        }
        let double = JPEGBytes.file(JPEGBytes.exif([(0x0112, 3, 1, 1), (0x0112, 3, 1, 3)]))
        XCTAssertEqual(try edits(double, by: 6).map(\.new), [[0, 8], [0, 8]], "shown by the last one, 3")
    }

    // MARK: XMP

    /// The photo's own `tiff:Orientation` says the same, in each way to write it. That of another photo named in the packet stays.
    func testTheXMPFollows() throws {
        let pantry = "><xmpMM:Pantry><rdf:Bag><rdf:li rdf:parseType=\"Resource\"><tiff:Orientation>3</tiff:Orientation>"
            + "</rdf:li></rdf:Bag></xmpMM:Pantry>"
        for (name, old, new) in [
            ("attribute", " tiff:Orientation=\"3\"/>", " tiff:Orientation=\"8\"/>"),
            ("quotes and blanks", " tiff:Orientation = '3'/>", " tiff:Orientation = '8'/>"),
            ("element", "><tiff:Orientation>3</tiff:Orientation></rdf:Description>",
             "><tiff:Orientation>8</tiff:Orientation></rdf:Description>"),
            ("after another's", pantry + "<tiff:Orientation>3</tiff:Orientation></rdf:Description>",
             pantry + "<tiff:Orientation>8</tiff:Orientation></rdf:Description>"),
            ("none but another's", pantry + "</rdf:Description>", pantry + "</rdf:Description>"),
        ] {
            // The RDF alone and the wrapper that old writers put around it are read from a file as well.
            for wrapper in ["xmpmeta", "xapmeta", ""] {
                let before = JPEGBytes.xmp(old, wrapper: wrapper), after = JPEGBytes.xmp(new, wrapper: wrapper), name = name + " " + wrapper
                XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(3), before)), JPEGBytes.file(JPEGBytes.exif(8), after), name)
                XCTAssertEqual(try turned(JPEGBytes.file(before, JPEGBytes.exif(3))), JPEGBytes.file(after, JPEGBytes.exif(8)), name)
                // Without EXIF it is what the photo is shown by; the EXIF it gets says the same.
                let was = name.hasPrefix("none but another's") ? 1 : 3
                XCTAssertEqual(orientation(JPEGBytes.file(before)), was, name)
                XCTAssertEqual(try turned(JPEGBytes.file(before)), JPEGBytes.file(JPEGBytes.exif(was == 3 ? 8 : 6), after), name)
            }
        }
        // One that disagrees with the EXIF, which counts, is put right; one that says so already stays.
        XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(3), JPEGBytes.xmp(" tiff:Orientation=\"1\"/>"))),
                       JPEGBytes.file(JPEGBytes.exif(8), JPEGBytes.xmp(" tiff:Orientation=\"8\"/>")))
        XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(3), JPEGBytes.xmp(" tiff:Orientation=\"8\"/>"))),
                       JPEGBytes.file(JPEGBytes.exif(8), JPEGBytes.xmp(" tiff:Orientation=\"8\"/>")))
    }

    /// ImageIO stops at a fault in the XML, where another reader may go on to the orientation after it: the two would disagree.
    func testAnXMPThatCannotBeReadIsNotLeftBehind() throws {
        func faulty(_ orientation: String) -> [UInt8] { JPEGBytes.xmp("><xmpMM:Name>a & b</xmpMM:Name>\(orientation)</rdf:Description>") }
        let three = JPEGBytes.file(JPEGBytes.exif(3), faulty("<tiff:Orientation>3</tiff:Orientation>"))
        XCTAssertEqual(refusal(three), "its XMP has one that cannot be changed in place")
        // One that says what the photo gets, or that has none, is no obstacle; nor are the zeros some writers fill a packet with.
        let right = faulty("<tiff:Orientation>8</tiff:Orientation>"), none = faulty("")
        for packet in [right, none] {
            XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(3), packet)), JPEGBytes.file(JPEGBytes.exif(8), packet))
        }
        // Nor one that it does not read at all: with a byte order mark before the packet, or a prefix that is not declared.
        let packet = JPEGBytes.xmp(" tiff:Orientation=\"3\"/>"), name = 4 + "http://ns.adobe.com/xap/1.0/".utf8.count + 1
        let marked = JPEGBytes.segment(0xE1, Array(packet[4..<name]) + [0xEF, 0xBB, 0xBF] + packet[name...])
        let undeclared = JPEGBytes.segment(0xE1, Array(String(decoding: packet[4...], as: UTF8.self)
            .replacingOccurrences(of: "xmlns:tiff=", with: "xmlns:toff=").utf8))
        XCTAssertNotEqual(undeclared, packet)
        for packet in [marked, undeclared] {
            XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.exif(3), packet)), "its XMP has one that cannot be changed in place")
        }
        let another = "><xmpMM:Pantry><rdf:Bag><rdf:li rdf:parseType=\"Resource\"><tiff:Orientation>3</tiff:Orientation></rdf:li></rdf:Bag>"
            + "</xmpMM:Pantry></rdf:Description>"
        let filled = JPEGBytes.segment(0xE1, Array(JPEGBytes.xmp(another)[4...]) + [0, 0, 0])
        XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(3), filled)), JPEGBytes.file(JPEGBytes.exif(8), filled))
    }

    // MARK: Files without an orientation

    func testAFileWithoutEXIFGetsOne() throws {
        XCTAssertEqual(try turned(JPEGBytes.file()), JPEGBytes.file(JPEGBytes.exif(6)))
        XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.jfif)), JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.exif(6)))
        XCTAssertEqual(orientation(JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.exif(6))), 6)
    }

    /// A new first IFD at the end of the segment, with the old one's entries in order, which keep what they point to, and its
    /// link to the thumbnail's.
    func testEXIFWithoutAnOrientationGetsOne() throws {
        for little in [false, true] {
            for (name, entries, padding) in [
                ("none", [(0x010F, 2, 7, 0), (0x0128, 3, 1, 2)], 0), ("none, odd", [(0x010F, 2, 7, 0), (0x0128, 3, 1, 2)], 1),
                ("of another type", [(0x010F, 2, 7, 0), (0x0112, 4, 1, 3), (0x0128, 3, 1, 2)], 0),
            ] {
                // The maker's name, where the first entry points, after an empty IFD1.
                let place = 8 + 2 + entries.count * 12 + 4 + 6
                var entries = entries
                entries[0].3 = place
                let tail = [UInt8](repeating: 0, count: 6) + Array("Camera\0".utf8) + [UInt8](repeating: 0, count: 1 + padding)
                let exif = JPEGBytes.exif(entries, little: little, tail: tail), bytes = JPEGBytes.file(exif, JPEGBytes.jfif)
                XCTAssertEqual(orientation(bytes), 1, name)
                let new = try turned(bytes)
                XCTAssertEqual(orientation(new), 6, name)
                XCTAssertEqual(new.count - bytes.count, padding + 2 + 3 * 12 + 4, name)
                let source = CGImageSourceCreateWithData(Data(new) as CFData, nil)!
                let tiff = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake] as? String, "Camera", name)
                XCTAssertEqual(tiff?[kCGImagePropertyTIFFResolutionUnit] as? Int, 2, name)
                let reader = JPEGScan.TIFFReader(Array(new[12...]))!, ifd = reader.u32(4)!
                XCTAssertEqual(ifd % 2, 0, name)
                XCTAssertEqual((0..<3).map { reader.u16(ifd + 2 + $0 * 12) }, [0x010F, 0x0112, 0x0128], name)
                XCTAssertEqual(reader.u32(ifd + 2 + 3 * 12), place - 6, name)
                // Everything else is where it was: what was added is the end of the segment.
                XCTAssertEqual(Array(new[(2 + exif.count + new.count - bytes.count)...]), Array(bytes[(2 + exif.count)...]), name)
                XCTAssertEqual(Array(new[20..<2 + exif.count]), Array(bytes[20..<2 + exif.count]), name)
            }
        }
    }

    /// The index of a multi-picture file knows how long the first one is.
    func testTheIndexOfOtherPicturesFollows() throws {
        for little in [false, true] {
            let before = JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.mpf(size: 5000, offset: 700, little: little))
            XCTAssertEqual(try turned(before),
                           JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.exif(6), JPEGBytes.mpf(size: 5036, offset: 700, little: little)))
            // In place nothing grows.
            XCTAssertEqual(try turned(JPEGBytes.file(JPEGBytes.exif(1), JPEGBytes.mpf(size: 5000, offset: 700, little: little))),
                           JPEGBytes.file(JPEGBytes.exif(6), JPEGBytes.mpf(size: 5000, offset: 700, little: little)))
        }
        let resolution = [(0x0128, 3, 1, 2)]
        XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.mpf(size: 5000, offset: 700), JPEGBytes.exif(resolution))),
                       "the other pictures in it would be lost")
    }

    // MARK: Refusals

    func testWhatCannotBeTurnedSaysWhy() throws {
        XCTAssertEqual(refusal([]), "only a JPEG can keep one without being recompressed")
        XCTAssertEqual(refusal(Array("\u{89}PNG".utf8)), "only a JPEG can keep one without being recompressed")
        let damaged = "its header is damaged", whole = JPEGBytes.file(JPEGBytes.exif(1))
        XCTAssertEqual(refusal(JPEGBytes.soi), damaged)
        XCTAssertEqual(refusal(Array(whole.prefix(60))), damaged)
        XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.exif(1), [0, 1, 2])), damaged)
        XCTAssertEqual(refusal(JPEGBytes.file([0xFF, 0xD9])), damaged)
        XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.segment(0xE1, Array("Exif\0\0II*\0".utf8) + [0xFF, 0xFF, 0, 0]))), damaged)
        XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.segment(0xE1, Array("Exif\0\0MM\0*\0\0\0\u{4}".utf8)))), damaged)
        // A segment has 65,535 bytes at most, and the new IFD takes 30.
        func exif(_ tail: Int) -> [UInt8] {
            JPEGBytes.file(JPEGBytes.exif([(0x0128, 3, 1, 2)], tail: [UInt8](repeating: 0, count: tail)))
        }
        XCTAssertNil(refusal(exif(65_470)))
        XCTAssertEqual(refusal(exif(65_472)), "its EXIF has no room for one")
        XCTAssertEqual(refusal(JPEGBytes.file(JPEGBytes.exif(1), JPEGBytes.xmp(" tiff:Orientation=\"&#51;\"/>"))),
                       "its XMP has one that cannot be changed in place")
    }

    /// A header longer than the first read (colour profiles, extended XMP), and one that never ends.
    func testALongHeader() throws {
        let filler = Array(repeating: JPEGBytes.segment(0xE2, [UInt8](repeating: 7, count: 60_000)), count: 12).flatMap { $0 }
        XCTAssertEqual(try turned(JPEGBytes.file(filler, JPEGBytes.exif(1))), JPEGBytes.file(filler, JPEGBytes.exif(6)))
        var asked = 0
        let fill = [UInt8](repeating: 0xFF, count: JPEGOrientation.longestHeader)
        XCTAssertThrowsError(try JPEGOrientation.header { asked = max(asked, $0); return [0xFF, 0xD8] + fill.prefix($0 - 2) })
        XCTAssertEqual(asked, JPEGOrientation.longestHeader)
    }

    /// Thousands of damaged headers: none crashes, and one that is turned all the same is turned as asked, whole, and can be
    /// turned back.
    func testMutatedFilesNeverCrash() throws {
        let seeds: [[UInt8]] = [
            JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.exif([(0x010F, 2, 4, 0x41424300), (0x0112, 3, 1, 3), (0x0128, 3, 1, 2)], little: true),
                           JPEGBytes.xmp(" tiff:Orientation=\"3\"/>"), JPEGBytes.mpf(size: 5000, offset: 700)),
            JPEGBytes.file(JPEGBytes.exif([(0x010F, 2, 4, 0x41424300), (0x0128, 3, 1, 2)]), JPEGBytes.mpf(size: 5000, offset: 700, little: true)),
            JPEGBytes.file(JPEGBytes.jfif, JPEGBytes.xmp("><tiff:Orientation>6</tiff:Orientation></rdf:Description>"), JPEGBytes.mpf(size: 1, offset: 2)),
        ]
        var state: UInt64 = 42
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 33) % max(bound, 1)
        }
        var inPlace = 0, grown = 0, refused = 0
        for _ in 0..<6000 {
            var bytes = seeds[next(seeds.count)]
            let metadata = bytes.count - JPEGBytes.rest.count + 40
            for _ in 0..<(1 + next(4)) { bytes[2 + next(metadata)] = [UInt8(next(256)), 0, 0xFF][next(3)] }
            if next(8) == 0 { bytes = Array(bytes.prefix(next(bytes.count))) }
            guard let header = try? JPEGOrientation.header({ Array(bytes.prefix($0)) }),
                  let edits = try? JPEGOrientation.edits(turning: header, by: .right) else { refused += 1; continue }
            let new = try XCTUnwrap(edits.applied(to: bytes))
            XCTAssertEqual(edits.reversed.applied(to: new), bytes)
            XCTAssertEqual(JPEGOrientation.orientation(Array(new.prefix(header.count + edits.growth))),
                           JPEGOrientation.orientation(header)?.turned(by: .right))
            XCTAssertEqual(Array(new[(header.count + edits.growth)...]), Array(bytes[header.count...]))
            if edits.growth == 0 { inPlace += 1 } else { grown += 1 }
        }
        XCTAssertGreaterThan(min(inPlace, grown, refused), 200, "\(inPlace) in place, \(grown) grown, \(refused) refused")
    }
}
