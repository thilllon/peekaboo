import Foundation

/// The new name of a renamed photo (#125): a template of the name without its extension, which the photo keeps. Text and
/// placeholders: `{name}` `{stem}` `{ext}` (the name as it is now), `{index}` `{count}` (its place among the photos renamed
/// together, 1-based, and their number; `{index:3}` pads to three digits), and from the photo's capture metadata (#168)
/// `{date}` (`2024-08-20`), `{time}` (`121558`), `{year}` `{month}` `{day}` `{hour}` `{minute}` `{second}` and `{camera}`
/// (make and model, without the body's serial number). A photo without a capture time takes its modification time, in
/// this Mac's time zone; one that names no camera, an empty `{camera}`. A plain name is a template without placeholders;
/// `{{` and `}}` stand for the braces of a name that has some (`escaped`).
///
/// The result is one file name: a `/` or a `:` becomes `-`, white space around it goes, and a name that would be empty,
/// hidden (a leading `.`, which the folder listing skips) or longer than a file name may be is refused.
public struct RenameTemplate: Equatable, Sendable {
    private let parts: [Part]

    enum Part: Equatable, Sendable {
        case literal(String)
        case name, stem, ext, count
        /// `{index}`, zero-padded to `width` digits (`{index:3}`; 0: none).
        case index(width: Int)
        case date, time, year, month, day, hour, minute, second, camera

        /// The placeholder reads the capture metadata.
        var readsCapture: Bool {
            switch self {
            case .date, .time, .year, .month, .day, .hour, .minute, .second, .camera: return true
            default: return false
            }
        }
    }

    /// Why a template or a name is refused, e.g. `unknown placeholder {foo}`.
    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { reason }
    }

    private static let placeholders: [String: Part] = [
        "name": .name, "stem": .stem, "ext": .ext, "count": .count, "index": .index(width: 0), "date": .date,
        "time": .time, "year": .year, "month": .month, "day": .day, "hour": .hour, "minute": .minute, "second": .second,
        "camera": .camera,
    ]

    /// Every placeholder, as the rename sheet and docs/CONFIG.md list them.
    public static let placeholderList = "{stem} {name} {ext} {index} {index:3} {count} {date} {time} {year} {month} {day} "
        + "{hour} {minute} {second} {camera}"

    /// `name` as a template that gives it back: its braces doubled.
    public static func escaped(_ name: String) -> String {
        name.replacingOccurrences(of: "{", with: "{{").replacingOccurrences(of: "}", with: "}}")
    }

    /// Parse `text`. Throws `Invalid` for an unknown placeholder (`{foo}`), an `{index:N}` whose N is not 1–9, or an
    /// unclosed `{`. `{{` is a `{` and `}}` a `}`; a lone `}` is itself. `allowed`: the placeholders of a template that is not
    /// for a photo's name (`ImportFolder`), and what each stands for; only these then.
    public init(_ text: String) throws { try self.init(text, allowed: nil) }

    init(_ text: String, allowed: [String: Part]?) throws {
        var parts: [Part] = []
        var literal = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            literal += rest[..<open]
            let after = rest.index(after: open)
            if rest[open] == "}" || (after < rest.endIndex && rest[after] == "{") {
                literal.append(rest[open])
                rest = rest[after...]
                if rest.first == literal.last { rest = rest.dropFirst() }
                continue
            }
            guard let close = rest[open...].firstIndex(of: "}") else {
                throw Invalid(reason: "a { without its } in \(text)")
            }
            let inner = rest[rest.index(after: open)..<close]
            let part: Part
            if let known = (allowed ?? Self.placeholders)[String(inner)] {
                part = known
            } else if let allowed {
                guard Self.placeholders[String(inner.prefix { $0 != ":" })] == nil else { throw Invalid(reason: "{\(inner)} cannot be used here") }
                let list = allowed.keys.sorted().map { "{\($0)}" }.joined(separator: " ")
                throw Invalid(reason: "unknown placeholder {\(inner)} (\(list); {{ and }} for braces)")
            } else if inner.hasPrefix("index:"), let width = Int(inner.dropFirst(6)), (1...9).contains(width) {
                part = .index(width: width)
            } else {
                throw Invalid(reason: "unknown placeholder {\(inner)} (\(Self.placeholderList); {{ and }} for braces)")
            }
            if !literal.isEmpty { parts.append(.literal(literal)) }
            literal = ""
            parts.append(part)
            rest = rest[rest.index(after: close)...]
        }
        literal += rest
        if !literal.isEmpty { parts.append(.literal(literal)) }
        self.parts = parts
    }

    /// The template reads the capture metadata: a batch reads what the metadata sweep has not read yet.
    public var readsCapture: Bool { parts.contains(where: \.readsCapture) }

    /// The template gives every photo of a batch a name of its own whatever they hold: it has `{index}`.
    public var numbers: Bool { parts.contains { if case .index = $0 { return true } else { return false } } }

    /// The new name of `url` (its extension kept), the `index`-th (0-based) of `count` renamed together. `capture`: its
    /// capture metadata (nil: none known); `modified`: its modification time (seconds since 1970), for a photo without a
    /// capture time. What it takes from the old name keeps its letters (#216). `newExt`: the extension of another file made from
    /// it (an export's, #127), whose name this is. Throws `Invalid` when the result is no name a file can have.
    public func name(for url: URL, index: Int, count: Int, capture: CaptureMetadata?, modified: Double,
                     ext newExt: String? = nil) throws -> String {
        let name = FileOperations.letters(of: url)
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var clock: Clock?
        func wall() -> Clock {
            if let clock { return clock }
            let made: Clock
            if let local = capture?.time?.local {
                made = Clock(local)
            } else {
                let date = Date(timeIntervalSince1970: modified)
                made = Clock(modified + Double(TimeZone.current.secondsFromGMT(for: date)))
            }
            clock = made
            return made
        }
        var out = ""
        for part in parts {
            switch part {
            case .literal(let text): out += text
            case .name: out += name
            case .stem: out += stem
            case .ext: out += ext
            case .count: out += String(count)
            case .index(let width): out += Self.padded(index + 1, width)
            case .date: let c = wall(); out += "\(Self.padded(c.year, 4))-\(Self.padded(c.month, 2))-\(Self.padded(c.day, 2))"
            case .time: let c = wall(); out += Self.padded(c.hour, 2) + Self.padded(c.minute, 2) + Self.padded(c.second, 2)
            case .year: out += Self.padded(wall().year, 4)
            case .month: out += Self.padded(wall().month, 2)
            case .day: out += Self.padded(wall().day, 2)
            case .hour: out += Self.padded(wall().hour, 2)
            case .minute: out += Self.padded(wall().minute, 2)
            case .second: out += Self.padded(wall().second, 2)
            case .camera: out += Self.camera(capture?.camera)
            }
        }
        return try Self.fileName(stem: out, ext: newExt ?? ext)
    }

    /// The renames of `files` (in their order: `{index}` counts among them) with their companions. The capture metadata
    /// comes from `captures` (the metadata sweep's, #168), else from the file (`CaptureMetadata.read`: ~1–3 ms), and only
    /// when the template reads it. Throws `Invalid` naming the first file whose name it refuses. `stop` is asked before each
    /// file: nil once it says so. Off the main thread.
    public func renames(of files: [ImageFile], captures: CaptureIndex, stop: () -> Bool = { false }) throws -> [FileOperations.Rename]? {
        let reads = readsCapture
        var renames: [FileOperations.Rename] = []
        renames.reserveCapacity(files.count)
        for (i, file) in files.enumerated() {
            if stop() { return nil }
            let capture = reads ? captures.metadata(of: file) ?? CaptureMetadata.read(file.url) : nil
            do {
                let name = try name(for: file.url, index: i, count: files.count, capture: capture, modified: file.modified)
                renames.append(FileOperations.Rename(url: file.url, name: name, companions: file.companionURLs))
            } catch let invalid as Invalid {
                throw Invalid(reason: "\(file.name): \(invalid.reason)")
            }
        }
        return renames
    }

    /// `stem` with `ext` as a file name: `/` and `:` (which Finder shows as `/`) become `-`, white space around the stem
    /// goes. Throws when that is empty, hidden (starts with `.`) or longer than a name may be (`FileOperations.isTooLong`).
    public static func fileName(stem: String, ext: String) throws -> String {
        let cleaned = stem.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw Invalid(reason: "the new name is empty") }
        guard !cleaned.hasPrefix(".") else { throw Invalid(reason: "a name that starts with . would hide the photo") }
        let name = ext.isEmpty ? cleaned : cleaned + "." + ext
        guard !FileOperations.isTooLong(name), !name.contains("\0") else {
            throw Invalid(reason: "\(String(name.prefix(32)))… is longer than a file name may be")
        }
        return name
    }

    /// The camera's make and model, without the serial number `CaptureMetadata.camera` adds (` #032021001234`).
    private static func camera(_ camera: String?) -> String {
        guard let camera else { return "" }
        guard let hash = camera.range(of: " #", options: .backwards) else { return camera.hasPrefix("#") ? "" : camera }
        return String(camera[..<hash.lowerBound])
    }

    private static func padded(_ n: Int, _ width: Int) -> String {
        let digits = String(n)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    /// A wall-clock time from seconds since 1970-01-01 00:00:00 of it (H. Hinnant's `civil_from_days`).
    private struct Clock {
        let year, month, day, hour, minute, second: Int

        init(_ seconds: Double) {
            let total = Int(seconds.rounded(.down))
            let days = Int((Double(total) / 86_400).rounded(.down))
            let inDay = total - days * 86_400
            hour = inDay / 3_600
            minute = inDay % 3_600 / 60
            second = inDay % 60
            let z = days + 719_468
            let era = (z >= 0 ? z : z - 146_096) / 146_097
            let dayOfEra = z - era * 146_097
            let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
            let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
            let mp = (5 * dayOfYear + 2) / 153
            day = dayOfYear - (153 * mp + 2) / 5 + 1
            month = mp < 10 ? mp + 3 : mp - 9
            year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        }
    }
}
