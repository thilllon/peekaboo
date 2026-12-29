import Darwin
import Foundation
import ImageIO

/// The XMP sidecar of a camera RAW (#108, `[rating] xmp`): `<stem>.xmp` next to the photo (`IMG_0001.CR3` →
/// `IMG_0001.xmp`), the file Lightroom, Capture One and Bridge read a proprietary RAW's rating, colour label and flag
/// from, since they never rewrite the RAW itself. DNG, JPEG, HEIC and the other formats keep their XMP inside the file,
/// where Peekaboo writes no rating: they take no sidecar. A RAW+JPEG pair (#107), shown as its JPEG, takes its RAW's
/// (`subject(of:)`), which the listing folds into the pair's companions, so that it moves with the photo.
///
/// Reading takes the rating alone, from the bytes (`rating(in:)`: microseconds, where ImageIO's XMP parse costs
/// 0.1–0.3 ms a file). Writing changes only the properties an action set (`Edit`), through ImageIO's XMP parser and
/// serializer, so everything else the sidecar holds (develop settings, keywords) stays; a sidecar it cannot parse is left
/// as it is. Thread-safe; never on the main thread.
public enum XMPSidecar {
    /// What a write sets: nil leaves a property as the sidecar has it.
    public struct Edit: Equatable, Sendable {
        /// `xmp:Rating`, 0–5 (0: unrated, as Lightroom writes it); `.some(nil)` removes it (an undo, where the sidecar had
        /// none).
        public var rating: Int??
        /// `xmp:Label`: a colour's name (`"Red"`); `.some(nil)` removes it.
        public var label: String??
        /// `xmpDM:pick`: 1 picked, −1 rejected (Lightroom Classic 13.2 and later); `.some(nil)` removes it (unflagged).
        public var pick: Int??

        public init(rating: Int?? = nil, label: String?? = nil, pick: Int?? = nil) {
            self.rating = rating
            self.label = label
            self.pick = pick
        }

        public var isEmpty: Bool { rating == nil && label == nil && pick == nil }

        /// One of the properties.
        public enum Property: Sendable { case rating, label, pick }

        /// What changed from Finder tags `before` to `after` (a mark set, undone or redone), as the sidecar spells it:
        /// the rating, the colour label (Finder's label number, by its English name) and the flag; and `setting`, as
        /// `after` has it, whether it changed or not (the action's own: a sidecar's rating that differs from the Finder
        /// tag's, Lightroom's, is replaced).
        public init(from before: FileOperations.Tags, to after: FileOperations.Tags, star: String,
                    setting property: Property? = nil) {
            self.init()
            let stars = FileOperations.rating(of: after, star: star)
            if property == .rating || stars != FileOperations.rating(of: before, star: star) { rating = .some(stars) }
            if property == .label || after.label != before.label { label = .some(Self.labelName(after.label)) }
            let flag = Self.pick(of: after)
            if property == .pick || flag != Self.pick(of: before) { pick = .some(flag) }
        }

        /// Finder's label number 1–7 by its English colour name; nil for none. Lightroom's default label set (Red, Yellow,
        /// Green, Blue, Purple) has no Gray and no Orange: it shows those two as a custom label (docs/CONFIG.md).
        static func labelName(_ number: Int) -> String? {
            (1...7).contains(number) ? FileOperations.englishLabelNames[number] : nil
        }

        static func pick(of tags: FileOperations.Tags) -> Int? {
            if tags.names.contains(FileOperations.pickTag) { return 1 }
            if tags.names.contains(FileOperations.rejectTag) { return -1 }
            return nil
        }

        /// A sidecar that has `there` of the properties this sets says all of it. Lightroom writes an empty label and a pick of 0
        /// for none.
        func isSaid(by there: Edit) -> Bool {
            func text(_ label: String??) -> String { (label ?? nil) ?? "" }
            func number(_ pick: Int??) -> Int { (pick ?? nil) ?? 0 }
            return rating == there.rating && text(label) == text(there.label) && number(pick) == number(there.pick)
        }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        /// What is in the sidecar's place is none, or no longer one: another try finds the same.
        var isNoSidecar = false
    }

    /// Camera RAW formats whose metadata goes into a sidecar: every RAW but DNG (Adobe's own, edited in place).
    public static func takesSidecar(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext != "dng" && CostModel.rawExtensions.contains(ext)
    }

    /// The camera RAW whose sidecar holds the marks of `file`: the file itself, or the RAW of the RAW+JPEG pair it
    /// stands for (#107); nil when it takes none. One extension test for nearly every file.
    public static func subject(of file: ImageFile) -> URL? {
        if takesSidecar(file.url) { return file.url }
        guard let raw = file.pairedRAW, takesSidecar(raw) else { return nil }
        return raw
    }

    /// `<stem>.xmp` next to the photo at `image`.
    public static func url(for image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("xmp")
    }

    /// The rating the sidecar of the photo at `image` holds: 0–5 (a rejected −1 reads as 0), nil when the photo has no
    /// sidecar or it has no rating. One `open` for a photo without one.
    public static func rating(for image: URL) -> Int? {
        guard let data = contents(of: url(for: image)) else { return nil }
        return rating(in: data)
    }

    /// `xmp:Rating` (or its old prefix `xap:`) as an attribute (`xmp:Rating="3"`) or an element
    /// (`<xmp:Rating>3</xmp:Rating>`); nil when there is none.
    static func rating(in data: Data) -> Int? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
            let b = bytes.bindMemory(to: UInt8.self)
            let name = Array(":Rating".utf8)
            var i = 3
            while i + name.count < b.count {
                defer { i += 1 }
                guard b[i] == 0x3A else { continue }  // ':'
                guard b[i - 3] == 0x78, b[i - 1] == 0x70, b[i - 2] == 0x6D || b[i - 2] == 0x61 else { continue }  // xmp, xap
                guard i < 4 || !isNameByte(b[i - 4]) else { continue }
                var j = i
                var matches = true
                for unit in name {
                    guard j < b.count, b[j] == unit else { matches = false; break }
                    j += 1
                }
                guard matches else { continue }
                while j < b.count, b[j] == 0x20 || b[j] == 0x09 || b[j] == 0x0A || b[j] == 0x0D { j += 1 }
                guard j < b.count else { return nil }
                if b[j] == 0x3D {  // =
                    j += 1
                    while j < b.count, b[j] == 0x20 || b[j] == 0x09 || b[j] == 0x0A || b[j] == 0x0D { j += 1 }
                    guard j < b.count, b[j] == 0x22 || b[j] == 0x27 else { continue }
                    j += 1
                } else if b[j] == 0x3E {  // >
                    j += 1
                } else {
                    continue  // a longer name (xmp:RatingPercent) or a closing tag
                }
                var negative = false
                if j < b.count, b[j] == 0x2D { negative = true; j += 1 }
                guard j < b.count, b[j] >= 0x30, b[j] <= 0x39 else { continue }
                let value = Int(b[j] - 0x30)
                guard !negative else { return 0 }
                return min(value, 5)
            }
            return nil
        }
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x5F || byte == 0x2E
    }

    /// A sidecar is a few KB (Lightroom's develop settings: up to some 100 KB); one larger than this is not read.
    static let maxSize = 4 << 20

    /// The bytes of the regular file at `url` (not a symbolic link, at most `maxSize`), nil when there is none.
    static func contents(of url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= maxSize else { return nil }
        var data = Data(count: Int(st.st_size))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == Int(st.st_size) else { return nil }
        return data
    }

    static let dynamicMediaNamespace = "http://ns.adobe.com/xmp/1.0/DynamicMedia/"

    /// What `write` did.
    public struct Written: Sendable {
        public let sidecar: URL
        /// False: it said all of it already, or there is none and nothing to say (`write(_:for:unlessSaid:)`).
        public let isWritten: Bool
        /// There was no sidecar: this write made it.
        public let created: Bool
        /// The values the write replaced, of the properties it set: writing them back undoes it (a property the sidecar
        /// did not have is removed, but for the rating of a sidecar it made, which stays the photo's own).
        public let replaced: Edit
        /// The sidecar's rating now (0–5; nil: it has none).
        public let rating: Int?
    }

    /// Apply `edit` to the sidecar of the photo at `image`, made when it has none: written to a hidden file in the same
    /// folder, then renamed over the sidecar, so another app never reads half a file. A sidecar it makes always holds a
    /// rating, the edit's or else the one the photo carries (`CaptureMetadata.rating`, 0 for none), since Lightroom and
    /// Capture One read the sidecar instead of the photo; a photo that is gone (renamed or moved meanwhile) gets none. It has
    /// the photo's name letter for letter, and one that is there keeps its own (#216), but on a card (`StemIndex.spelled`).
    /// `unlessSaid`: a sidecar that says all of it already is left alone, and none is made for a rating the photo carries itself
    /// (none is 0), for no label or for no flag (`Written.isWritten`); called before anything is written, it may throw instead.
    @discardableResult
    public static func write(_ edit: Edit, for image: URL, unlessSaid check: (() throws -> Void)? = nil) throws -> Written {
        let sidecar = url(for: image)
        let name = sidecar.lastPathComponent
        var metadata: CGMutableImageMetadata
        var st = stat()
        let created: Bool
        if lstat(sidecar.path, &st) == 0 {
            let isFile = st.st_mode & S_IFMT == S_IFREG && st.st_size <= maxSize, data = isFile ? contents(of: sidecar) : nil
            guard let data, let parsed = CGImageMetadataCreateFromXMPData(data as CFData),
                  let copy = CGImageMetadataCreateMutableCopy(parsed) else {
                throw Failure(description: "Cannot read \(name): left as it is", isNoSidecar: !isFile || data != nil)
            }
            metadata = copy
            created = false
        } else {
            guard errno == ENOENT else { throw Failure(description: "Cannot read \(name): \(String(cString: strerror(errno)))") }
            guard FileOperations.itemExists(image) else {
                throw Failure(description: "Cannot write \(name): \(image.lastPathComponent) is no longer there")
            }
            metadata = CGImageMetadataCreateMutable()
            created = true
        }
        /// The rating the photo itself carries.
        func ownRating() -> Int { max(0, min(CaptureMetadata.read(image)?.rating ?? 0, 5)) }
        func written(_ isWritten: Bool, _ replaced: Edit) -> Written {
            Written(sidecar: sidecar, isWritten: isWritten, created: created && isWritten, replaced: replaced,
                    rating: string(metadata, "xmp:Rating").flatMap { Int($0) }.map { max(0, min($0, 5)) })
        }
        var edit = edit
        var replaced = Edit()
        if created {
            if check != nil, edit.isSaid(by: Edit()) { return written(false, Edit()) }  // before the photo is read
            let seed = ownRating()
            if edit.rating == nil { edit.rating = .some(seed) }
            replaced = Edit(rating: .some(seed), label: edit.label.map { _ in nil },
                            pick: edit.pick.map { _ in nil })
        } else {
            if edit.rating != nil { replaced.rating = .some(string(metadata, "xmp:Rating").flatMap { Int($0) }) }
            if edit.label != nil { replaced.label = .some(string(metadata, "xmp:Label")) }
            if edit.pick != nil { replaced.pick = .some(string(metadata, "xmpDM:pick").flatMap { Int($0) }) }
        }
        if let check {
            var said = replaced
            // A sidecar without a rating leaves the photo its own.
            if edit.rating == .some(0), said.rating == .some(nil), ownRating() == 0 { said.rating = .some(0) }
            guard !edit.isSaid(by: said) else { return written(false, Edit()) }
            try check()
        }
        if let rating = edit.rating {
            if let rating {
                CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, String(rating) as CFString)
            } else {
                CGImageMetadataRemoveTagWithPath(metadata, nil, "xmp:Rating" as CFString)
            }
        }
        if let label = edit.label {
            if let label {
                CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Label" as CFString, label as CFString)
            } else {
                CGImageMetadataRemoveTagWithPath(metadata, nil, "xmp:Label" as CFString)
            }
        }
        if let pick = edit.pick {
            if let pick {
                _ = CGImageMetadataRegisterNamespaceForPrefix(metadata, dynamicMediaNamespace as CFString, "xmpDM" as CFString, nil)
                CGImageMetadataSetValueWithPath(metadata, nil, "xmpDM:pick" as CFString, String(pick) as CFString)
            } else {
                CGImageMetadataRemoveTagWithPath(metadata, nil, "xmpDM:pick" as CFString)
            }
        }
        guard let data = CGImageMetadataCreateXMPData(metadata, nil) as Data? else {
            throw Failure(description: "Cannot write \(name)")
        }
        // A name no other writer uses (another window's, another process's), made with `O_EXCL`.
        let stem = (FileOperations.letters(of: image) as NSString).deletingPathExtension
        let folder = sidecar.deletingLastPathComponent(), own = FileOperations.storedName(of: sidecar) ?? stem + ".xmp"
        let target = FileOperations.StemIndex().item(own, in: folder)
        var temporary = target
        var fd: Int32 = -1
        for _ in 0..<4 where fd < 0 {
            temporary = FileOperations.Item(".\(name).peekaboo-\(getpid())-\(UInt32.random(in: 0...UInt32.max))", in: folder)
            fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
        }
        guard fd >= 0 else { throw Failure(description: "Cannot write \(name): \(String(cString: strerror(errno)))") }
        let wrote = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let closed = close(fd)
        guard wrote == data.count, closed == 0, rename(temporary.path, target.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(temporary.path)
            throw Failure(description: "Cannot write \(name): \(reason)")
        }
        return written(true, replaced)
    }

    /// The string value of `path` in `metadata`.
    private static func string(_ metadata: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?
    }
}
