import CryptoKit
import Darwin
import Foundation

/// What was imported before (#131): which files once got their names in which folder. So a photo that was trashed, moved, renamed or
/// edited there since does not come back from a card that was not emptied. It says nothing of where a photo is now, or whether it is
/// anywhere.
///
/// A file of 16 bytes for each copy (`Entry`), hashes alone: no names, no paths and no times. It is only ever appended to. What is
/// damaged, cannot be read or is a later version's knows nothing, and nothing in it can match a photo by mistake: at worst a photo
/// is copied once more, never left out.
public final class ImportRecord: @unchecked Sendable {
    /// A file from a card and the folder it went to.
    struct Entry: Hashable, Sendable {
        /// Of the folder (`place`) and of the file's name, size and time (`key`).
        let file: UInt64
        /// Of what the file holds (`Sample`).
        let content: UInt64
    }

    private let url: URL
    /// What was read of a file on a card, nil when it could not be, and as which one: another can come to its place.
    private struct Content {
        let size: Int64, time: Double, id: UInt64, content: UInt64?

        func isOf(_ file: ImageFile) -> Bool { (size, time, id) == (file.byteSize, file.modified, file.fileID) }
    }
    /// On the thread that plans only.
    private var contents: [URL: Content] = [:]
    /// For tests: a file on a card is about to be read.
    var willRead: ((URL) -> Void)?

    public init(_ url: URL) { self.url = url }

    /// `~/Library/Application Support/com.thilllon.Peekaboo/imported`. Made by the first import; deleting it forgets everything.
    public static var standard: ImportRecord {
        ImportRecord(URL.applicationSupportDirectory.appendingPathComponent(CodeSignature.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("imported", isDirectory: false))
    }

    // MARK: Entries

    /// What tells the folder of `st` from every other one, also when it was renamed or moved on its disk: the volume's own number,
    /// the folder's there and when it was made (as in `key`). A disk that takes the place of another, and a folder that takes that of
    /// another, are other places. nil where the volume has no number, or no such time (some servers): then nothing is known.
    static func place(volume: String?, _ st: stat) -> UInt64? {
        guard var volume, st.st_birthtimespec.tv_sec > 0 else { return nil }
        var hash = SHA256()
        let folder = (UInt64(st.st_ino), Int64(st.st_birthtimespec.tv_sec % 900), Int64(st.st_birthtimespec.tv_nsec))
        withUnsafeBytes(of: folder) { hash.update(bufferPointer: $0) }
        volume.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return half(hash)
    }

    /// The name, size and time of `file` on the card, and where it goes. The time without its whole quarters of an hour, by which that
    /// of a FAT disk moves with the Mac's time zone.
    static func key(_ file: ImageFile, in place: UInt64) -> UInt64 {
        var hash = SHA256(), name = file.name
        withUnsafeBytes(of: (place, file.byteSize, file.modified.truncatingRemainder(dividingBy: 900))) { hash.update(bufferPointer: $0) }
        name.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return half(hash)
    }

    private static func half(_ hash: SHA256) -> UInt64 { hash.finalize().withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) } }

    /// What of a file is compared: the first 64 KB of a RAW, a JPEG and a HEIF, which hold when it was taken, by which camera, or its
    /// small picture. A TIFF, a video and a sound can begin like another one: of every other kind it is the first, the middle and the
    /// last 64 KB, which is all of a sidecar.
    struct Sample {
        let parts: [Range<Int64>]
        private var hash = SHA256()

        init(of file: ImageFile) {
            let size = file.byteSize, part: Int64 = 64 << 10
            if [.raw, .jpeg, .heic].contains(CostModel.family(of: file.url)) {
                parts = [0..<min(size, part)]
            } else {
                parts = size <= 3 * part ? [0..<size] : [0..<part, (size - part) / 2..<(size + part) / 2, size - part..<size]
            }
        }

        /// The bytes of the file from `offset` on: any of it, in order.
        mutating func add(_ bytes: UnsafeRawBufferPointer, at offset: Int64) {
            let given = offset..<offset + Int64(bytes.count)
            for part in parts {
                let part = part.clamped(to: given)
                guard !part.isEmpty else { continue }
                hash.update(bufferPointer: UnsafeRawBufferPointer(
                    rebasing: bytes[Int(part.lowerBound - offset)..<Int(part.upperBound - offset)]))
            }
        }

        var content: UInt64 { half(hash) }
    }

    /// What is known of the content of a file on a card.
    enum Reading: Equatable { case content(UInt64), cannotBeRead, notYet }

    /// What the card gives of `file`, read once, also when it cannot be read: a bad file can take seconds. But a file that is not there at
    /// all went with its card or its drive, which can come back. `notYet` only without `reads`.
    func content(of file: ImageFile, reads: Bool) -> Reading {
        func reading(_ content: UInt64?) -> Reading { content.map(Reading.content) ?? .cannotBeRead }
        if let known = contents[file.url], known.isOf(file) { return reading(known.content) }
        guard reads else { return .notYet }
        let path = FileOperations.Item(file.url, name: file.name).path, content = read(file, at: path)
        var st = stat()
        guard content != nil || lstat(path, &st) == 0 else { return .cannotBeRead }
        contents[file.url] = Content(size: file.byteSize, time: file.modified, id: file.fileID, content: content)
        return reading(content)
    }

    private func read(_ file: ImageFile, at path: String) -> UInt64? {
        willRead?(file.url)
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_NOCACHE, 1)  // (The page cache stays the viewer's.)
        var sample = Sample(of: file)
        for part in sample.parts where !part.isEmpty {
            let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: part.count, alignment: 16 << 10)
            defer { memory.deallocate() }
            guard pread(descriptor, memory.baseAddress, part.count, off_t(part.lowerBound)) == part.count else { return nil }
            sample.add(UnsafeRawBufferPointer(memory), at: part.lowerBound)
        }
        return sample.content
    }

    /// Another card may have come to the place of one that was read, with files that all these numbers fit: those that `isGone` says.
    public func forget(_ isGone: (URL) -> Bool = { _ in true }) { contents = contents.filter { !isGone($0.key) } }

    // MARK: The file

    /// How it begins, as long as an entry; that of a later version ends in another digit.
    private static let start = Array("PeekabooImport 1".utf8)
    private static func isLater(_ start: [UInt8]) -> Bool {
        start.dropLast() == Self.start.dropLast() && (UInt8(ascii: "2")...UInt8(ascii: "9")).contains(start[Self.start.count - 1])
    }

    /// What it knows, to be looked up.
    struct Known {
        private let entries: [Entry]
        /// From the slot that the low bits of a key say on, up to the next 0: which entries have it, counted from 1.
        private var slots: [UInt32]

        fileprivate init(_ entries: [Entry] = []) {
            self.entries = entries
            var count = 16
            while count < entries.count * 2 { count *= 2 }
            slots = Array(repeating: 0, count: count)
            slots.withUnsafeMutableBufferPointer { slots in
                for (n, entry) in entries.enumerated() {
                    var slot = Int(truncatingIfNeeded: entry.file) & (count - 1)
                    // (Each once: a crash can leave thousands of zeros, which would all look for a place one after another.)
                    while slots[slot] != 0, entries[Int(slots[slot]) - 1] != entry { slot = (slot + 1) & (count - 1) }
                    slots[slot] = UInt32(n + 1)
                }
            }
        }

        /// The file of `key` with `content` (nil: the first of `key`, whatever it held), when it is known.
        func entry(_ key: UInt64, _ content: UInt64? = nil) -> Entry? {
            var slot = Int(truncatingIfNeeded: key) & (slots.count - 1)
            while slots[slot] != 0 {
                let entry = entries[Int(slots[slot]) - 1]
                if entry.file == key, content == nil || entry.content == content { return entry }
                slot = (slot + 1) & (slots.count - 1)
            }
            return nil
        }
    }

    /// Reads all of it: 1.6 MB for 100,000 files. Never on the main thread.
    func read() -> Known {
        let file = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return Known() }
        defer { close(file) }
        var st = stat()
        guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= Self.start.count else { return Known() }
        let size = MemoryLayout<Entry>.size
        var entries = [Entry](unsafeUninitializedCapacity: Int(st.st_size) / size) { memory, count in
            var got = 0
            while got < memory.count * size {
                let more = Darwin.read(file, UnsafeMutableRawPointer(memory.baseAddress!) + got, memory.count * size - got)
                guard more > 0 else { break }
                got += more
            }
            count = got / size  // (Half an entry at the end is none.)
        }
        guard entries.first.map({ withUnsafeBytes(of: $0) { $0.elementsEqual(Self.start) } }) == true else { return Known() }
        entries.removeFirst()
        return Known(entries)
    }

    /// Remembers files that have their names and that their disk keeps, from any thread. When that fails (a full startup disk) they
    /// are not known, and nothing else.
    func add(_ entries: [Entry]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let file = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { return Trace.log("import record: \(String(cString: strerror(errno)))") }
        defer { close(file) }
        flock(file, LOCK_EX)  // another Peekaboo may write (a server may know no locks)
        var st = stat(), start = [UInt8](repeating: 0, count: Self.start.count)
        let got = pread(file, &start, start.count, 0)
        guard got >= 0, fstat(file, &st) == 0 else { return Trace.log("import record: \(String(cString: strerror(errno)))") }
        let isWhole = got == start.count, isOwn = isWhole && start == Self.start
        guard !isWhole || !Self.isLater(start) else { return Trace.log("import record: of a later version") }
        // Half an entry, of a crash or a full disk, goes; what is no record is begun anew.
        let end = isOwn ? st.st_size - st.st_size % off_t(start.count) : 0
        if end != st.st_size { ftruncate(file, end) }
        let isWritten = ((isOwn ? [] : Self.start) + entries.withUnsafeBytes(Array.init)).withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = pwrite(file, bytes.baseAddress! + done, bytes.count - done, end + off_t(done))
                guard count > 0 else { return false }
                done += count
            }
            return true
        }
        guard !isWritten else { return }
        Trace.log("import record: \(String(cString: strerror(errno)))")
        ftruncate(file, end)
    }
}
