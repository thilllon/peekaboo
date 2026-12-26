import CoreGraphics
import Foundation
import ImageIO

/// Every metadata field of a photo, for the metadata window (#121): its EXIF, TIFF, GPS, IPTC and maker-note
/// dictionaries and the other property dictionaries ImageIO reads, then its XMP and its XMP sidecars, each as a titled
/// section of named values, and where it was taken. Read from the file's properties and metadata (`read`), no pixels
/// decoded.
public struct MetadataReport: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        public var value: String

        public init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    public struct Section: Sendable, Equatable {
        /// The section's title, also the key its collapsed state is remembered by (`"EXIF"`, `"GPS"`, `"XMP"`).
        public var title: String
        public var fields: [Field]

        public init(_ title: String, _ fields: [Field]) {
            self.title = title
            self.fields = fields
        }
    }

    public var sections: [Section]
    /// Where the photo was taken (GPS latitude and longitude, signed: north and east positive); nil without one.
    public var location: Location?

    public struct Location: Sendable, Equatable {
        public var latitude: Double
        public var longitude: Double

        public init(latitude: Double, longitude: Double) {
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    public init(sections: [Section], location: Location? = nil) {
        self.sections = sections
        self.location = location
    }

    /// The title of the section of the image's own properties (pixel size, depth, colour model, profile, orientation).
    public static let imageSection = "Image"
    /// The title of the GPS section, where the map goes.
    public static let gpsSection = "GPS"

    /// The title of the section of an XMP sidecar (`IMG_0001.xmp`); a second sidecar's adds its file name.
    public static let sidecarSection = "XMP Sidecar"

    /// The metadata of `file`: `read(_:sidecars:)` with its XMP sidecars (`sidecars(of:)`). `place`: where a listed file is
    /// now, when a rename may have taken it elsewhere since (#125).
    public static func read(_ file: ImageFile, place: (URL) -> URL = { $0 }) -> MetadataReport? {
        read(place(file.url), sidecars: sidecars(of: file).map(place))
    }

    /// The metadata of the file at `url`: the properties of its first image (the primary one of a HEIF), as
    /// `CaptureMetadata.read` takes them (no embedded preview read), its XMP, then each of `sidecars` that is a readable
    /// XMP file (`XMPSidecar.maxSize` at most), every tag of it, as a section of its own. Nil when ImageIO cannot read
    /// the file. Thread-safe; never on the main thread.
    public static func read(_ url: URL, sidecars: [URL] = []) -> MetadataReport? {
        autoreleasepool { () -> MetadataReport? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions) else { return nil }
            let type = (CGImageSourceGetType(source) as String?) ?? ""
            let index = DecodeProbe.heifTypes.contains(type) ? CGImageSourceGetPrimaryImageIndex(source) : 0
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, DecodeProbe.sourceOptions)
                as? [String: Any] else { return nil }
            let metadata = CGImageSourceCopyMetadataAtIndex(source, index, DecodeProbe.sourceOptions)
            var report = MetadataReport(properties: properties, xmp: metadata.map { xmpFields($0) } ?? [])
            for sidecar in sidecars {
                guard let data = XMPSidecar.contents(of: sidecar),
                      let xmp = CGImageMetadataCreateFromXMPData(data as CFData) else { continue }
                let fields = xmpFields(xmp, skippingMirrors: false)
                guard !fields.isEmpty else { continue }
                let title = report.sections.contains { $0.title == sidecarSection }
                    ? "\(sidecarSection) (\(sidecar.lastPathComponent))" : sidecarSection
                report.sections.append(Section(title, fields))
            }
            return report
        }
    }

    /// The XMP sidecars of `file` (#107, #108): its `.xmp` companions (a camera RAW's, or the RAW's of the RAW+JPEG pair
    /// it stands for), and the sidecar of that RAW (`XMPSidecar.subject(of:)`) when the listing has not seen it yet (one
    /// Peekaboo wrote since). Empty for nearly every file: one extension test.
    public static func sidecars(of file: ImageFile) -> [URL] {
        var urls = file.companionURLs.filter { $0.pathExtension.lowercased() == "xmp" }
        if let subject = XMPSidecar.subject(of: file) {
            let own = XMPSidecar.url(for: subject)
            if !urls.contains(where: { $0.lastPathComponent.lowercased() == own.lastPathComponent.lowercased() }) {
                urls.insert(own, at: 0)
            }
        }
        return urls
    }

    /// The properties' sections in a fixed order (the image's own values first, then EXIF, its auxiliary values, TIFF,
    /// GPS, IPTC, then the others by name: maker notes, JFIF, PNG, HEIF…), then `xmp`'s. A section without a field is
    /// left out.
    init(properties: [String: Any], xmp: [Field]) {
        var own: [Field] = []
        var dictionaries: [(title: String, fields: [Field])] = []
        for (key, value) in properties {
            if let dictionary = value as? [String: Any] {
                dictionaries.append((Self.title(ofDictionary: key), Self.fields(dictionary, section: key)))
            } else if let text = Self.text(value, key: key) {
                own.append(Field(Self.name(key), text))
            }
        }
        let order = ["EXIF", "EXIF Aux", "TIFF", Self.gpsSection, "IPTC"]
        dictionaries.sort { a, b in
            let i = order.firstIndex(of: a.title) ?? order.count, j = order.firstIndex(of: b.title) ?? order.count
            return i != j ? i < j : a.title < b.title
        }
        var sections = [Section(Self.imageSection, own.sorted { $0.name < $1.name })]
        sections += dictionaries.map { Section($0.title, $0.fields) }
        sections.append(Section("XMP", xmp))
        self.init(sections: sections.filter { !$0.fields.isEmpty },
                  location: Self.location(properties[kCGImagePropertyGPSDictionary as String] as? [String: Any]))
    }

    // MARK: Names and values

    /// `{Exif}` → `EXIF`, `{MakerCanon}` → `Canon Maker Notes`, `{PNG}` → `PNG`.
    static func title(ofDictionary key: String) -> String {
        let bare = key.hasPrefix("{") && key.hasSuffix("}") ? String(key.dropFirst().dropLast()) : key
        switch bare {
        case "Exif": return "EXIF"
        case "ExifAux": return "EXIF Aux"
        case "8BIM": return "Photoshop"
        case "GIF", "PNG", "JFIF", "TIFF", "GPS", "IPTC", "DNG", "CIFF", "HEIC", "HEICS", "WebP", "AVIS", "TGA", "OpenEXR":
            return bare
        default:
            if bare.hasPrefix("Maker") { return "\(bare.dropFirst(5)) Maker Notes" }
            return name(bare)
        }
    }

    /// An ImageIO key as words: `ExposureTime` → `Exposure Time`, `ISOSpeedRatings` → `ISO Speed Ratings`,
    /// `FNumber` → `F Number`. Digits and keys of one word stay as they are.
    static func name(_ key: String) -> String {
        let chars = Array(key)
        var out = ""
        for (i, c) in chars.enumerated() {
            if i > 0, c.isUppercase {
                let previous = chars[i - 1]
                let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower) { out.append(" ") }
            }
            out.append(c)
        }
        return out
    }

    /// A dictionary's fields by name; a nested dictionary's as `Outer › Inner`.
    private static func fields(_ dictionary: [String: Any], section: String, prefix: String = "") -> [Field] {
        var fields: [Field] = []
        for (key, value) in dictionary {
            let name = prefix + Self.name(key)
            if let nested = value as? [String: Any] {
                fields += Self.fields(nested, section: section, prefix: name + " › ")
            } else if let text = text(value, key: key) {
                fields.append(Field(name, text))
            }
        }
        return prefix.isEmpty ? fields.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } : fields
    }

    /// At most this many characters of one value (a maker note's blob, a long list): the window shows a field, not a dump.
    static let maximumLength = 512

    /// A value as text: numbers as short as they are exact, lists comma-separated, data as its size. An exposure time
    /// shorter than a second also as the fraction cameras show (`1/250 s`).
    static func text(_ value: Any, key: String = "") -> String? {
        let text: String
        switch value {
        case let string as String:
            text = string.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        case let number as NSNumber:
            if key == (kCGImagePropertyExifExposureTime as String), number.doubleValue > 0, number.doubleValue < 1 {
                text = "1/\(format(1 / number.doubleValue)) s"
            } else {
                text = format(number)
            }
        case let array as [Any]:
            text = array.compactMap { self.text($0) }.joined(separator: ", ")
        case let data as Data:
            text = "\(data.count) bytes"
        default:
            text = String(describing: value)
        }
        guard !text.isEmpty else { return nil }
        return text.count > maximumLength ? String(text.prefix(maximumLength)) + "…" : text
    }

    private static func format(_ number: NSNumber) -> String {
        // A boolean or an integer as it is; a fraction with at most 6 significant digits.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "Yes" : "No" }
        if CFNumberIsFloatType(number) { return format(number.doubleValue) }
        return number.stringValue
    }

    private static func format(_ value: Double) -> String {
        guard value.isFinite else { return "\(value)" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(format: "%.6g", value)
    }

    // MARK: GPS

    /// The GPS dictionary's latitude and longitude, signed by their references (`S` and `W` negative). Nil without
    /// both, or with one out of range.
    static func location(_ gps: [String: Any]?) -> Location? {
        guard let gps, let latitude = (gps[kCGImagePropertyGPSLatitude as String] as? NSNumber)?.doubleValue,
              let longitude = (gps[kCGImagePropertyGPSLongitude as String] as? NSNumber)?.doubleValue,
              latitude.isFinite, longitude.isFinite else { return nil }
        let south = (gps[kCGImagePropertyGPSLatitudeRef as String] as? String)?.uppercased().hasPrefix("S") == true
        let west = (gps[kCGImagePropertyGPSLongitudeRef as String] as? String)?.uppercased().hasPrefix("W") == true
        let signedLatitude = south ? -abs(latitude) : latitude, signedLongitude = west ? -abs(longitude) : longitude
        guard abs(signedLatitude) <= 90, abs(signedLongitude) <= 180 else { return nil }
        return Location(latitude: signedLatitude, longitude: signedLongitude)
    }

    // MARK: XMP

    /// The XMP namespaces ImageIO fills from the EXIF and TIFF dictionaries, which have sections of their own.
    private static let mirroredPrefixes: Set<String> = ["exif", "exifEX", "tiff"]

    /// Every XMP tag of `metadata` (but those mirroring EXIF and TIFF, unless `skippingMirrors` is false: a sidecar's
    /// are its own), as `prefix:Name`, a structure's fields as `prefix:Name › field` and an array's items joined, sorted
    /// by name.
    static func xmpFields(_ metadata: CGImageMetadata, skippingMirrors: Bool = true) -> [Field] {
        var fields: [Field] = []
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { _, tag in
            let prefix = CGImageMetadataTagCopyPrefix(tag) as String? ?? ""
            guard !skippingMirrors || !mirroredPrefixes.contains(prefix) else { return true }
            fields += Self.fields(of: tag, name: Self.qualifiedName(tag))
            return true
        }
        return fields.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func qualifiedName(_ tag: CGImageMetadataTag) -> String {
        let prefix = CGImageMetadataTagCopyPrefix(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? "?"
        return prefix.isEmpty ? name : "\(prefix):\(name)"
    }

    private static func fields(of tag: CGImageMetadataTag, name: String, depth: Int = 0) -> [Field] {
        guard depth < 8, let value = CGImageMetadataTagCopyValue(tag) else { return [] }
        switch CGImageMetadataTagGetType(tag) {
        case .structure:
            guard let members = value as? [String: Any] else { return [] }
            return members.keys.sorted().flatMap { key -> [Field] in
                guard let member = members[key] else { return [] }
                if CFGetTypeID(member as CFTypeRef) == CGImageMetadataTagGetTypeID() {
                    return fields(of: member as! CGImageMetadataTag, name: "\(name) › \(key)", depth: depth + 1)
                }
                return text(member).map { [Field("\(name) › \(key)", $0)] } ?? []
            }
        case .arrayUnordered, .arrayOrdered, .alternateArray, .alternateText:
            guard let items = value as? [Any] else { return [] }
            let texts = items.compactMap { item -> String? in
                if CFGetTypeID(item as CFTypeRef) == CGImageMetadataTagGetTypeID() {
                    return fields(of: item as! CGImageMetadataTag, name: "", depth: depth + 1)
                        .map { $0.name.isEmpty ? $0.value : "\($0.name.dropFirst(3)): \($0.value)" }
                        .joined(separator: "; ")
                }
                return text(item)
            }.filter { !$0.isEmpty }
            let joined = texts.joined(separator: ", ")
            guard !joined.isEmpty else { return [] }
            return [Field(name, joined.count > maximumLength ? String(joined.prefix(maximumLength)) + "…" : joined)]
        default:
            return text(value).map { [Field(name, $0)] } ?? []
        }
    }
}
