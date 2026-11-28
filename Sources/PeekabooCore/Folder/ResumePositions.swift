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

    /// Where the photo is in `files`, a listing of its folder: the file of its name with its size and modification
    /// time, else (renamed since) the file with its file ID, size and modification time. nil when the photo is gone or
    /// is not the same photo any more: another file under its name (the folder emptied and filled with another shoot, a
    /// card of another camera at the same mount point), an edit. Such a folder opens at its first photo, as before.
    /// One pass over the listing, no file-system access: two numbers per file (the files are read in place, never
    /// copied), a name only for a file of the photo's size and time.
    public func index(in files: [ImageFile]) -> Int? {
        var renamed: Int?
        for i in files.indices where files[i].byteSize == byteSize && files[i].modified == modified {
            if files[i].name == name { return i }
            if renamed == nil, fileID != 0, files[i].fileID == fileID { renamed = i }
        }
        return renamed
    }
}

/// Where browsing stopped in each folder: at most `capacity` folders, the one left last first, by the folder's path.
///
/// Kept as one compact `Data` value (`data`): stored as property-list objects, 100 folders would add ~40 µs to the
/// launch's first read of the app's defaults, which comes before the first frame; one value adds 0.2 µs. A folder opened
/// at launch is looked up in that value as it is (`position(for:in:)`, no decoding of the rest).
public struct ResumePositions: Sendable, Equatable {
    public static let capacity = 100

    public struct Entry: Sendable, Equatable {
        /// `key(_:)` of the folder.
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

    /// The key of a folder: its path, with `.` and `..` resolved as text. Never `standardizedFileURL`, which asks the
    /// file system about a path in /private (50 µs). A folder renamed or moved since has another key, so it opens at its
    /// first photo; so does another folder now at the old path, as none of its files is the photo remembered
    /// (`ResumePosition.index(in:)`).
    public static func key(_ folder: URL) -> String {
        let path = folder.path
        guard path.contains("/.") else { return path }  // Finder's paths have no `.` or `..` to resolve
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    public func position(for folder: String) -> ResumePosition? { entries.first { $0.folder == folder }?.position }

    /// Remember `position` for `folder`, as the folder left last; nil forgets the folder. Returns whether anything
    /// changed.
    @discardableResult
    public mutating func set(_ position: ResumePosition?, for folder: String) -> Bool {
        let index = entries.firstIndex { $0.folder == folder }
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
