import Foundation
import UniformTypeIdentifiers

/// What an export (#127) makes of a photo and where it puts that, as `file.export:<recipe>` says it: `setting=value`, separated
/// by spaces, in any order and each once (`size=2048 to=./Web`). What is left out has the value below.
public struct ExportRecipe: Equatable, Sendable {
    public enum Format: String, Sendable {
        case jpeg, heic

        var type: UTType { self == .jpeg ? .jpeg : .heic }
        var ext: String { self == .jpeg ? "jpg" : "heic" }
    }

    public enum Metadata: String, Sendable {
        case noLocation = "no-location", all, none
    }

    public var format = Format.jpeg
    public static let sizes = 16...65_535
    /// The long side in pixels; nil: as many as the photo has, which is never enlarged.
    public var size: Int?
    public var quality = 85
    /// The colors stay in the photo's own space; else they are converted to sRGB.
    public var keepsColor = false
    public var metadata = Metadata.noLocation
    /// Where it goes, as a copy's target says it (`FileOperations.destination(for:slots:imageURL:)`).
    public var folder = "./Export"
    /// A `RenameTemplate`: the name without its extension.
    public var name = "{stem}"

    /// Why a recipe is refused, e.g. `format must be jpeg or heic, got png`.
    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { reason }
    }

    /// Each with a value it may have.
    private static let settings: KeyValuePairs = ["format": "heic", "size": "2048", "quality": "85", "color": "original",
                                                  "metadata": "all", "to": "./Web", "name": "{stem}"]

    /// The recipe that leaves everything out.
    public init() {}

    /// Every word with lower-case letters and a `=` in front begins a setting, so that a typo is no part of a folder's name. The
    /// words after one that names a folder or a file go on with it.
    public init(_ text: String) throws {
        var values: [(setting: String, value: String)] = [], before = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            let setting = word.prefix { ("a"..."z").contains($0) }
            if !setting.isEmpty, word.dropFirst(setting.count).first == "=" {
                values.append((String(setting), String(word.dropFirst(setting.count + 1))))
            } else if word.first == "=", let spaced = Self.spaced(before) {
                throw spaced
            } else if let last = values.last, last.setting == "to" || last.setting == "name" {
                values[values.count - 1].value += " " + word
            } else if !word.isEmpty {
                throw Self.spaced(String(word)) ?? (values.last?.value.isEmpty == true ? Self.spaced(values.last!.setting) : nil)
                    ?? Self.unknown(String(word))
            }
            if !word.isEmpty { before = String(word) }
        }
        var seen: Set<String> = []
        for (setting, text) in values {
            guard Self.settings.contains(where: { $0.key == setting }) else { throw Self.unknown(setting) }
            guard seen.insert(setting).inserted else { throw Invalid(reason: "\(setting) is given twice") }
            let value = text.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { throw Invalid(reason: "\(setting) is empty") }
            if value.count > 1, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                throw Invalid(reason: "\(setting) takes no quotes: \(setting)=\(value.dropFirst().dropLast())")
            }
            func refused(_ what: String) -> Invalid { Invalid(reason: "\(setting) must be \(what), got \(value)") }
            switch setting {
            case "format":
                guard let known = Format(rawValue: value) else { throw refused("jpeg or heic") }
                format = known
            case "size":
                guard value != "full" else { continue }
                guard let pixels = Int(value), Self.sizes.contains(pixels) else {
                    throw refused("full or a number of pixels from \(Self.sizes.lowerBound) to \(Self.sizes.upperBound)")
                }
                size = pixels
            case "quality":
                guard let number = Int(value), (1...100).contains(number) else { throw refused("a number from 1 to 100") }
                quality = number
            case "color":
                guard value == "srgb" || value == "original" else { throw refused("srgb or original") }
                keepsColor = value == "original"
            case "metadata":
                guard let known = Metadata(rawValue: value) else { throw refused("no-location, all or none") }
                metadata = known
            case "to": folder = value
            default:
                do { _ = try RenameTemplate(value) } catch { throw Invalid(reason: "\(error)") }
                name = value
            }
        }
    }

    /// The recipe as `init(_:)` reads it back, with the format and what differs from the values above. A folder or a name that no
    /// recipe can say (`./size=big ones`) comes back as something else, or not at all.
    public var text: String {
        let usual = ExportRecipe()
        var text = "format=\(format.rawValue)"
        if let size { text += " size=\(size)" }
        if quality != usual.quality { text += " quality=\(quality)" }
        if keepsColor { text += " color=original" }
        if metadata != usual.metadata { text += " metadata=\(metadata.rawValue)" }
        if folder != usual.folder { text += " to=\(folder)" }
        if name != usual.name { text += " name=\(name)" }
        return text
    }

    /// The name that the export of `file` is to have, the `index`-th (0-based) of `count` exported together. `capture`: what is
    /// known of its capture metadata, else read from it when the name asks for that. Off the main thread. Throws when it is no
    /// name a file can have.
    public func fileName(for file: ImageFile, index: Int, count: Int, capture: CaptureMetadata?) throws -> String {
        let template = try RenameTemplate(name), capture = template.readsCapture ? capture ?? CaptureMetadata.read(file.url) : nil
        return try template.name(for: file.url, index: index, count: count, capture: capture, modified: file.modified, ext: format.ext)
    }

    /// The names count the photos of a batch: their order matters.
    public var numbers: Bool { (try? RenameTemplate(name))?.numbers == true }

    private static func unknown(_ word: String) -> Invalid {
        Invalid(reason: "unknown setting \(word) (\(settings.map(\.key).joined(separator: ", ")))")
    }

    /// Of `size = 2048` and the like, when `word` is a setting.
    private static func spaced(_ word: String) -> Invalid? {
        guard let (setting, value) = settings.first(where: { $0.key == word }) else { return nil }
        return Invalid(reason: "\(setting) needs its value without spaces: \(setting)=\(value)")
    }
}
