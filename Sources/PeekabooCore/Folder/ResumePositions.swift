import Foundation

/// The photo a folder was left on (#100), to start there when the folder opens again: the photo as it was then, its
/// name, file ID, size and modification time.
public struct ResumePosition: Sendable, Equatable {
    public let name: String
    public let fileID: UInt64
    public let byteSize: Int64
    public let modified: Double

    public init(name: String, fileID: UInt64, byteSize: Int64, modified: Double) {
        self.name = name
        self.fileID = fileID
        self.byteSize = byteSize
        self.modified = modified
    }

    public init(_ file: ImageFile) {
        self.init(name: file.name, fileID: file.fileID, byteSize: file.byteSize, modified: file.modified)
    }

    /// The photo `file` of a folder opened with its subfolders (#120; `root`: that folder's path): its name is its path
    /// under the folder (`Ceremony/IMG_0042.jpg`), and the folder's own photos keep theirs, as when it was opened alone.
    public init(_ file: ImageFile, under root: String) {
        self.init(name: Self.name(of: file, under: root), fileID: file.fileID, byteSize: file.byteSize,
                  modified: file.modified)
    }

    /// Where the photo is in `files`, a listing of its folder: the file with its size, modification time and file ID, under
    /// its name or (renamed since) another; else that of its name with its size and modification time (copied back, say).
    /// nil when the photo is gone or is not the same photo any more: another file under its name (the folder emptied and
    /// filled with another shoot, a card of another camera at the same mount point), an edit. Such a folder opens at its
    /// first photo, as before.
    /// One pass over the listing, no file-system access: two numbers per file (the files are read in place, never
    /// copied), a name only for a file of the photo's size and time. `root`: the listing is a folder's with its
    /// subfolders (#120), whose photos are named by their path under it.
    public func index(in files: [ImageFile], under root: String? = nil) -> Int? {
        var renamed: Int?, named: Int?
        for i in files.indices where files[i].byteSize == byteSize && files[i].modified == modified {
            let isSame = fileID != 0 && files[i].fileID == fileID
            if (root.map { Self.name(of: files[i], under: $0) } ?? files[i].name) == name {
                if isSame || fileID == 0 || files[i].fileID == 0 { return i }
                named = i
            } else if isSame, renamed == nil {
                renamed = i
            }
        }
        return renamed ?? named
    }

    /// The photo is in a subfolder of the folder whose position it is (#120): its name is a path (`Ceremony/IMG.jpg`).
    public var isInSubfolder: Bool { name.contains("/") }

    /// The name of `file` under the folder at `root`: its path under it (`Ceremony/IMG_0042.jpg`), or its name.
    static func name(of file: ImageFile, under root: String) -> String {
        let path = file.url.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix) else { return file.name }
        return String(path.dropFirst(prefix.count))
    }
}

/// Where browsing stopped in each folder: at most `capacity` folders, the one left last first, by the folder's key (its
/// path, after its volume's identity in /Volumes: `key(_:volume:)`).
///
/// Kept as one compact `Data` value (`data`): the launch's first read of the app's defaults, which comes before the
/// first frame, decodes their property list, and as a binary property list 100 folders as dictionaries take 51 µs to
/// decode, one `Data` value 1.0 µs (0.4 µs for none). A folder opened at launch is looked up in that value as it is
/// (`position(for:in:)`, no decoding of the rest).
public struct ResumePositions: Sendable, Equatable {
    public static let capacity = 100

    public struct Entry: Sendable, Equatable {
        /// `key(_:volume:)` of the folder.
        public let folder: String
        public let position: ResumePosition
    }

    /// The one left last first.
    public private(set) var entries: [Entry] = []

    public init() {}

    /// `data` decoded; anything that is not a whole valid encoding gives no positions (every folder then opens at its
    /// first photo, as before).
    public init(data: Data?) {
        guard let data else { return }
        var entries: [Entry] = []
        let valid = Self.scan(data) { folder, name, fileID, byteSize, modified in
            entries.append(Entry(folder: String(decoding: folder, as: UTF8.self), position: ResumePosition(
                name: String(decoding: name, as: UTF8.self), fileID: fileID, byteSize: byteSize, modified: modified)))
            return true
        }
        if valid { self.entries = Array(entries.prefix(Self.capacity)) }
    }

    /// The key of a folder: `volume` (the identity of the volume it is on, `volumeIdentity(of:)`; nil: none), then its
    /// path, with `.` and `..` resolved as text and in one Unicode form. Never `standardizedFileURL`, which asks the
    /// file system about a path in /private (50 µs). One form, because the same folder comes spelled two ways when a
    /// name is stored composed (copied from Windows or a NAS): `URL(fileURLWithPath:)` decomposes it (`Peekaboo
    /// <folder>`, `peekaboo`), while a URL from Finder may keep it as stored. The key is decomposed, as
    /// `URL(fileURLWithPath:)` spells it (0.8 µs); an ASCII path stays as it is. A folder renamed or moved since has
    /// another key, so it opens at its first photo; so does another folder now at the old path, as none of its files is
    /// the photo remembered (`ResumePosition.index(in:)`).
    public static func key(_ folder: URL, volume: String? = nil) -> String {
        var path = folder.path
        if path.contains("/.") {  // Finder's paths have no `.` or `..` to resolve
            var parts: [Substring] = []
            for part in path.split(separator: "/") where part != "." {
                if part == ".." { _ = parts.popLast() } else { parts.append(part) }
            }
            path = "/" + parts.joined(separator: "/")
        }
        if path.utf8.contains(where: { $0 >= 0x80 }) { path = path.decomposedStringWithCanonicalMapping }
        guard let volume else { return path }
        return volume + path  // a path starts with `/`, which no identity holds
    }

    /// The identity of the volume `folder` is on, for a folder in /Volumes (a card, a drive, a disk image, a share):
    /// the volume's UUID, which a card gets when it is formatted. Two cards a camera names alike, mounted in turn at the
    /// same path, then keep their own positions. nil for the startup disk's folders, which need none, and for a volume
    /// that has no UUID (some shares). One `getattrlist` (2 µs), answered from what the volume keeps in memory; called
    /// where the folder is listed, so never on the main thread but in the launch's listing.
    public static func volumeIdentity(of folder: URL) -> String? {
        let path = folder.path
        guard path.hasPrefix("/Volumes/") else { return nil }
        return uuid(ofVolumeAt: path)
    }

    /// The UUID of the volume that the item at `path` is on; nil when it has none.
    public static func uuid(ofVolumeAt path: String) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        // The length of what is returned (UInt32), then the UUID.
        var buffer = [UInt8](repeating: 0, count: 4 + MemoryLayout<uuid_t>.size)
        let status = buffer.withUnsafeMutableBytes { getattrlist(path, &request, $0.baseAddress, $0.count, 0) }
        guard status == 0 else { return nil }
        let uuid = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self) }
        guard withUnsafeBytes(of: uuid, { $0.contains { $0 != 0 } }) else { return nil }
        return UUID(uuid: uuid).uuidString
    }

    public func position(for folder: String) -> ResumePosition? {
        entries.first { Self.same($0.folder, folder) }?.position
    }

    /// Remember `position` for `folder`, as the folder left last; nil forgets the folder. Returns whether anything
    /// changed.
    @discardableResult
    public mutating func set(_ position: ResumePosition?, for folder: String) -> Bool {
        let index = entries.firstIndex { Self.same($0.folder, folder) }
        guard let position else {
            guard let index else { return false }
            entries.remove(at: index)
            return true
        }
        if index == 0, entries[0].position == position { return false }
        if let index { entries.remove(at: index) }
        entries.insert(Entry(folder: folder, position: position), at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
        return true
    }

    /// Keys are compared as bytes, as `position(for:in:)` compares them in the stored value: Swift's `==` would match
    /// another Unicode form of a name too, so a lookup of the decoded value would find, and forget, an entry that the
    /// launch's lookup misses.
    private static func same(_ a: String, _ b: String) -> Bool {
        a.utf8.count == b.utf8.count && a.utf8.elementsEqual(b.utf8)
    }

    // MARK: Encoding

    /// `PKR1`, the number of entries (UInt16), then per entry: file ID (UInt64), size (Int64), modification time (the
    /// Double's bits, UInt64), the folder's and the name's UTF-8 lengths (UInt16 each) and bytes. Little endian.
    private static let magic: [UInt8] = Array("PKR1".utf8)

    public var data: Data {
        var bytes = Self.magic
        bytes.reserveCapacity(6 + entries.reduce(0) { $0 + 28 + $1.folder.utf8.count + $1.position.name.utf8.count })
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        // An entry whose lengths do not fit is left out (no path or name of a file system comes near 64 KB).
        let kept = entries.filter { $0.folder.utf8.count <= Int(UInt16.max) && $0.position.name.utf8.count <= Int(UInt16.max) }
        append(UInt16(kept.count))  // at most `capacity`
        for entry in kept {
            let position = entry.position
            append(position.fileID)
            append(position.byteSize)
            append(position.modified.bitPattern)
            append(UInt16(entry.folder.utf8.count))
            append(UInt16(position.name.utf8.count))
            bytes.append(contentsOf: entry.folder.utf8)
            bytes.append(contentsOf: position.name.utf8)
        }
        return Data(bytes)
    }

    /// The position of `folder` in `data` (the encoding `data` writes), found without decoding the other entries: their
    /// folders are compared as bytes. nil when the folder has none or `data` is not valid up to its entry.
    public static func position(for folder: String, in data: Data) -> ResumePosition? {
        var found: ResumePosition?
        let key = Array(folder.utf8)
        key.withUnsafeBytes { key in
            _ = scan(data) { folderBytes, name, fileID, byteSize, modified in
                guard folderBytes.count == key.count,
                      key.isEmpty || memcmp(folderBytes.baseAddress!, key.baseAddress!, key.count) == 0 else { return true }
                found = ResumePosition(name: String(decoding: name, as: UTF8.self), fileID: fileID, byteSize: byteSize,
                                       modified: modified)
                return false
            }
        }
        return found
    }

    /// Call `body` with each entry of `data` in order, while it returns true. Every length is checked against the bytes
    /// left. Returns whether `data` is valid up to where the scan stopped (to its end when `body` never stopped it).
    private static func scan(_ data: Data, _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer, UInt64, Int64, Double)
        -> Bool) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            var offset = 0
            func read<T: FixedWidthInteger>(_: T.Type) -> T? {
                let size = MemoryLayout<T>.size
                guard raw.count - offset >= size else { return nil }
                defer { offset += size }
                return T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: T.self))
            }
            func bytes(_ count: Int) -> UnsafeRawBufferPointer? {
                guard raw.count - offset >= count else { return nil }
                defer { offset += count }
                return UnsafeRawBufferPointer(rebasing: raw[offset..<offset + count])
            }
            guard let head = bytes(magic.count), head.elementsEqual(magic), let count = read(UInt16.self) else { return false }
            for _ in 0..<count {
                guard let fileID = read(UInt64.self), let byteSize = read(Int64.self), let bits = read(UInt64.self),
                      let folderLength = read(UInt16.self), let nameLength = read(UInt16.self),
                      let folder = bytes(Int(folderLength)), let name = bytes(Int(nameLength)) else { return false }
                if !body(folder, name, fileID, byteSize, Double(bitPattern: bits)) { return true }
            }
            return offset == raw.count
        }
    }
}
