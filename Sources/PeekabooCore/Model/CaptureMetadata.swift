import CoreGraphics
import Foundation
import ImageIO

/// What a photo's own metadata says about how it was taken, read from its properties without decoding pixels: when, the
/// rating the camera or an editor stored, where the camera found the subject, and which camera. The metadata sweep reads
/// it for the whole browsing set (`ImagePipeline.sweepMetadata(of:)`, #168), the decoder's probe for every file it
/// decodes (`ImageInfo.capture`); bursts by capture-time gaps (#106), in-camera and XMP ratings (#108), the AF point
/// (#117) and the capture-time order with a clock offset per camera (#119) build on it.
public struct CaptureMetadata: Sendable, Equatable {
    /// `DateTimeOriginal` with `SubSecTimeOriginal` and `OffsetTimeOriginal`. Nil without a capture time (a screenshot,
    /// an export without EXIF, a camera whose clock was never set).
    public var time: CaptureTime?
    /// The rating stored in the file: `xmp:Rating`, which ImageIO reports as IPTC `StarRating` (the in-camera ratings of
    /// Canon, Nikon and Sony bodies too). 1–5 stars, 0 unrated, −1 rejected; nil when the file has none.
    public var rating: Int?
    /// Where the camera found the subject (`SubjectArea`, else `SubjectLocation`): what ImageIO exposes of the AF point.
    /// iPhones write it; Canon, Nikon and Sony keep their AF points in maker notes ImageIO does not read (#117).
    public var subjectArea: SubjectArea?
    /// The body that took it, as far as the file names it: the HUD's camera name (make and model) and its serial number,
    /// `"Canon EOS R5m2 #032021001234"`. Two bodies of one model differ by it (#119: a clock offset per camera).
    public var camera: String?

    public init(time: CaptureTime? = nil, rating: Int? = nil, subjectArea: SubjectArea? = nil, camera: String? = nil) {
        self.time = time
        self.rating = rating
        self.subjectArea = subjectArea
        self.camera = camera
    }
}

/// When a photo was taken, as the camera's clock said.
public struct CaptureTime: Sendable, Equatable {
    /// Seconds since 1970-01-01 00:00:00 on the camera's clock: the local time it wrote (`DateTimeOriginal`, with
    /// `SubSecTimeOriginal`'s fraction), read as if it were UTC. The photos of one camera compare by it whatever its time
    /// zone; a burst is a run of them a fraction of a second apart.
    public var local: Double
    /// `OffsetTimeOriginal`: the camera's offset from UTC in minutes (east positive); nil when the file does not say.
    public var offsetMinutes: Int?

    public init(local: Double, offsetMinutes: Int? = nil) {
        self.local = local
        self.offsetMinutes = offsetMinutes
    }

    /// The moment in seconds since 1970 UTC, when the file gives its offset.
    public var utc: Double? { offsetMinutes.map { local - Double($0 * 60) } }
}

/// EXIF's subject area: a point, a circle or a rectangle in the image as stored.
public struct SubjectArea: Sendable, Equatable {
    /// The centre, in pixels from the top left of the image as stored (before its EXIF orientation).
    public var x: Int
    public var y: Int
    /// A rectangle's width and height, a circle's diameter twice, 0 × 0 for a point.
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int = 0, height: Int = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

extension CaptureMetadata {
    /// The metadata of the file at `url`, from its properties: ImageIO's metadata parse, no pixels decoded, nothing
    /// cached. The first image's properties, the primary image's for HEIF: asking a RAW file for its primary image makes
    /// ImageIO read its embedded previews, 0.5–14 MB of a cold file (a CR3 14 MB, a DNG 5.4 MB, a NEF 4.5 MB) where its
    /// properties take 48–750 KB. Nil when ImageIO cannot read the file. Thread-safe; never on the main thread.
    public static func read(_ url: URL) -> CaptureMetadata? {
        autoreleasepool { () -> CaptureMetadata? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions) else { return nil }
            let type = (CGImageSourceGetType(source) as String?) ?? ""
            let index = DecodeProbe.heifTypes.contains(type) ? CGImageSourceGetPrimaryImageIndex(source) : 0
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, DecodeProbe.sourceOptions)
                as? [CFString: Any] else { return nil }
            return CaptureMetadata(properties: properties)
        }
    }

    /// From an image's properties (`CGImageSourceCopyPropertiesAtIndex`).
    init(properties: [CFString: Any]) {
        self.init(exif: properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:],
                  tiff: properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:],
                  aux: properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:],
                  iptc: properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:])
    }

    /// From the property dictionaries the decoder's probe has taken apart already. Every value is the file's, so
    /// untrusted: a value out of range or of another type is left out.
    init(exif: [CFString: Any], tiff: [CFString: Any], aux: [CFString: Any], iptc: [CFString: Any]) {
        self.init()
        if let original = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
           let seconds = Self.seconds(exifDate: original) {
            time = CaptureTime(local: seconds + Self.fraction(subsec: exif[kCGImagePropertyExifSubsecTimeOriginal]),
                               offsetMinutes: (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
                                   .flatMap(Self.minutes(offset:)))
        }
        if let stars = Self.integer(iptc[kCGImagePropertyIPTCStarRating]), (-1...5).contains(stars) { rating = stars }
        if let area = Self.integers(exif[kCGImagePropertyExifSubjectArea]) {
            switch area.count {
            case 2: subjectArea = SubjectArea(x: area[0], y: area[1])
            case 3: subjectArea = SubjectArea(x: area[0], y: area[1], width: area[2], height: area[2])
            case 4: subjectArea = SubjectArea(x: area[0], y: area[1], width: area[2], height: area[3])
            default: break
            }
        }
        if subjectArea == nil, let location = Self.integers(exif[kCGImagePropertyExifSubjectLocation]), location.count == 2 {
            subjectArea = SubjectArea(x: location[0], y: location[1])
        }
        let name = DecodeProbe.cameraName(make: tiff[kCGImagePropertyTIFFMake] as? String,
                                          model: tiff[kCGImagePropertyTIFFModel] as? String).map { String($0.prefix(64)) }
        let serial = Self.text(exif[kCGImagePropertyExifBodySerialNumber]) ?? Self.text(aux[kCGImagePropertyExifAuxSerialNumber])
        if let name {
            camera = serial.map { "\(name) #\($0)" } ?? name
        } else if let serial {
            camera = "#\(serial)"
        }
    }

    /// EXIF's `"2024:08:20 12:15:58"` (also with dashes in the date, or a `T` before the time) as seconds since
    /// 1970-01-01 00:00:00 of that wall-clock time. Nil for anything else, a date of zeros included (a camera whose
    /// clock was never set) and days a month does not have.
    static func seconds(exifDate text: String) -> Double? {
        let u = Array(text.utf8.prefix(19))
        guard u.count == 19, u[4] == u[7], u[4] == 0x3A || u[4] == 0x2D, u[10] == 0x20 || u[10] == 0x54,
              u[13] == 0x3A, u[16] == 0x3A else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for i in range {
                guard u[i] >= 0x30, u[i] <= 0x39 else { return nil }
                value = value * 10 + Int(u[i] - 0x30)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), let hour = number(11..<13),
              let minute = number(14..<16), let second = number(17..<19), year >= 1, (1...12).contains(month),
              day >= 1, day <= daysIn(month: month, year: year), hour <= 23, minute <= 59, second <= 60 else { return nil }
        return Double(daysSince1970(year: year, month: month, day: day) * 86_400 + hour * 3_600 + minute * 60 + second)
    }

    /// `SubSecTimeOriginal`: digits of a fraction of a second (`"48"` is 0.48 s; up to nanoseconds); 0 when absent.
    static func fraction(subsec value: Any?) -> Double {
        let text: String
        if let string = value as? String { text = string } else if let number = value as? NSNumber { text = number.stringValue } else { return 0 }
        var digits = 0, numerator = 0
        for unit in text.utf8.drop(while: { $0 == 0x20 }) {
            guard unit >= 0x30, unit <= 0x39, digits < 9 else { break }
            numerator = numerator * 10 + Int(unit - 0x30)
            digits += 1
        }
        guard digits > 0 else { return 0 }
        var denominator = 1
        for _ in 0..<digits { denominator *= 10 }
        return Double(numerator) / Double(denominator)
    }

    /// `OffsetTimeOriginal`: `"+02:00"`, `"-05:30"` (or without the colon) as minutes east of UTC; nil for anything else.
    static func minutes(offset text: String) -> Int? {
        let u = Array(text.utf8.prefix(6))
        guard u.count >= 5, u[0] == 0x2B || u[0] == 0x2D else { return nil }
        let colon = u[3] == 0x3A ? 1 : 0
        guard u.count >= 5 + colon else { return nil }
        func digits(_ i: Int) -> Int? {
            guard u[i] >= 0x30, u[i] <= 0x39, u[i + 1] >= 0x30, u[i + 1] <= 0x39 else { return nil }
            return Int(u[i] - 0x30) * 10 + Int(u[i + 1] - 0x30)
        }
        guard let hours = digits(1), let minutes = digits(3 + colon), hours <= 18, minutes <= 59 else { return nil }
        return (u[0] == 0x2D ? -1 : 1) * (hours * 60 + minutes)
    }

    /// Days from 1970-01-01 to a date of the proleptic Gregorian calendar (H. Hinnant's `days_from_civil`).
    private static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// A whole number (an `NSNumber` without a fraction, or the digits of a string) of at most a million in magnitude.
    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return whole(number) }
        if let string = value as? String, let parsed = Int(string.trimmingCharacters(in: .whitespaces)),
           abs(parsed) <= 1_000_000 { return parsed }
        return nil
    }

    private static func whole(_ number: NSNumber) -> Int? {
        let double = number.doubleValue
        guard double.isFinite, abs(double) <= 1_000_000, double.rounded() == double else { return nil }
        return Int(double)
    }

    /// An array of 2–4 numbers, each a whole number of pixels from 0 to 2^20 (beyond any sensor).
    private static func integers(_ value: Any?) -> [Int]? {
        guard let values = value as? [Any], (2...4).contains(values.count) else { return nil }
        var result: [Int] = []
        for value in values {
            guard let number = value as? NSNumber, let n = whole(number), n >= 0, n <= 1 << 20 else { return nil }
            result.append(n)
        }
        return result
    }

    /// A string value trimmed of spaces, at most 64 characters; nil when empty.
    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: trimmedCharacters)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(64))
    }

    /// Made once: building the union per call cost each serial number ~9 µs of the probe.
    private static let trimmedCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
}
