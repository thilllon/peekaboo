import Foundation
import UniformTypeIdentifiers

/// What an export (#127) makes of a photo and where it puts that, as `file.export:<recipe>` says it: `setting=value`, separated
/// by spaces, in any order and each once (`size=2048 to=./Web`). What is left out has the value below.
public struct ExportRecipe: Equatable, Sendable {
    enum Format: String, Sendable {
        case jpeg, heic

        var type: UTType { self == .jpeg ? .jpeg : .heic }
        var ext: String { self == .jpeg ? "jpg" : "heic" }
    }

    enum Metadata: String, Sendable {
        case noLocation = "no-location", all, none
    }

    private(set) var format = Format.jpeg
    /// The long side in pixels; nil: as many as the photo has, which is never enlarged.
    private(set) var size: Int?
    private(set) var quality = 85
    /// The colors stay in the photo's own space; else they are converted to sRGB.
    private(set) var keepsColor = false
    private(set) var metadata = Metadata.noLocation
    /// Where it goes, as a copy's target says it (`FileOperations.destination(for:slots:imageURL:)`).
    public private(set) var folder = "./Export"
    /// A `RenameTemplate`: the name without its extension.
    private(set) var name = "{stem}"

    /// Why a recipe is refused, e.g. `format must be jpeg or heic, got png`.
    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { reason }
    }

    private static let settings = ["format", "size", "quality", "color", "metadata", "to", "name"]

    /// Every word with lower-case letters and a `=` in front begins a setting, so that a typo is no part of a folder's name. The
    /// words after one that names a folder or a file go on with it.
    public init(_ text: String) throws {
        var values: [(setting: String, value: String)] = []
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            let setting = word.prefix { ("a"..."z").contains($0) }
            if !setting.isEmpty, word.dropFirst(setting.count).first == "=" {
                values.append((String(setting), String(word.dropFirst(setting.count + 1))))
            } else if let last = values.last, last.setting == "to" || last.setting == "name" {
                values[values.count - 1].value += " " + word
            } else if !word.isEmpty {
                throw Self.unknown(String(word))
            }
        }
        var seen: Set<String> = []
        for (setting, text) in values {
            guard Self.settings.contains(setting) else { throw Self.unknown(setting) }
            guard seen.insert(setting).inserted else { throw Invalid(reason: "\(setting) is given twice") }
            let value = text.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { throw Invalid(reason: "\(setting) is empty") }
            func refused(_ what: String) -> Invalid { Invalid(reason: "\(setting) must be \(what), got \(value)") }
            switch setting {
            case "format":
                guard let known = Format(rawValue: value) else { throw refused("jpeg or heic") }
                format = known
            case "size":
                guard value != "full" else { continue }
                guard let pixels = Int(value), (16...65_535).contains(pixels) else {
                    throw refused("full or a number of pixels from 16 to 65535")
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

    /// The name that the export of `file` is to have. `capture`: what is known of its capture metadata, else read from it when the
    /// name asks for that. Off the main thread. Throws when it is no name a file can have.
    public func fileName(for file: ImageFile, capture: CaptureMetadata?) throws -> String {
        let template = try RenameTemplate(name), capture = template.readsCapture ? capture ?? CaptureMetadata.read(file.url) : nil
        return try template.name(for: file.url, index: 0, count: 1, capture: capture, modified: file.modified, ext: format.ext)
    }

    private static func unknown(_ word: String) -> Invalid {
        Invalid(reason: "unknown setting \(word) (\(settings.joined(separator: ", ")))")
    }
}
