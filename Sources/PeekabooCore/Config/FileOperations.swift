import Foundation
import ImageIO
import os

/// The file-system half of the file actions, free of AppKit so it can be tested on temp dirs:
/// trash / move / copy / Finder tags with a session-long undo stack, destination resolution
/// (slots, `~`, paths relative to the image's folder, "name 2.ext" on collisions) and `exec:`
/// templates. The app's `FileActions` adds the pasteboard, Finder and other-app parts.
///
/// Safety rules: an existing item is never replaced (a taken name becomes "name 2.ext", decided
/// atomically by an exclusive rename); a symbolic link is moved, copied or trashed as the link, never
/// its target; undo and redo refuse to touch a file that was replaced or edited since the action (a renamed one
/// may be edited: a name put back loses nothing); and failure messages name files, not their full paths. The one operation
/// that changes what is in a file, a saved rotation (`turn`, #126), has rules of its own (`rewrite`).
///
/// Not thread-safe: use it from one thread (the main thread in the app). Every operation is a
/// rename, a copy or one `setxattr`, so it returns quickly on the same volume; what copies across
/// volumes, or waits for the disk (`turn`), runs elsewhere through `transfer` + `record`, and `takeSlowUndo`/`takeSlowRedo` +
/// `perform` + `finish`. So do the operations on many files (`trashAll`, `moveAll`, `copyAll`, `tagAll`), which are one change on
/// the stack: one undo puts every file back, off the owning thread too.
public final class FileOperations {
    /// One undoable change.
    public enum Change: Equatable, Sendable {
        case trashed(original: URL, trashed: URL)
        case moved(from: URL, to: URL)
        case copied(from: URL, to: URL)
        case tagged(URL, before: Tags, after: Tags)
        /// What the marks of its photo set in an XMP sidecar (`[rating] xmp`), and what they replaced there. Only ever with the
        /// photo's own change, as one of its companions (`tagAll`).
        case sidecar(raw: URL, wrote: XMPSidecar.Edit, replaced: XMPSidecar.Edit)
        /// Renamed in its folder (#125): never over another item, so undo and redo refuse a name taken meanwhile. A photo
        /// and its companions go together or not at all, either way.
        case renamed(from: URL, to: URL)
        /// A JPEG turned as it is shown by what its header says, and nothing else of it (#126).
        case turned(URL, by: CGImagePropertyOrientation, edits: [ByteEdit])
        /// A new file made from a photo (an export, #127). Its undo puts it in the Trash, where it is `trashed` then, and its redo
        /// takes it back from there.
        case created(URL, trashed: URL?)
        /// Many files trashed, moved, copied or marked by one action (every reject, every pick), in order: one undo puts them
        /// all back and one redo does it again, each file with the checks of its own change.
        case batch([Change])

        public var isBatch: Bool {
            if case .batch = self { return true }
            return false
        }
    }

    /// Finder tag names plus the colour label number (0 none, 1 gray, 2 green, 3 purple, 4 blue,
    /// 5 yellow, 6 red, 7 orange).
    public struct Tags: Equatable, Sendable {
        public var names: [String]
        public var label: Int
        /// Finder colour (label number) of the tags that have one, e.g. `["Red": 6]`.
        public var colors: [String: Int]
        public init(names: [String] = [], label: Int = 0, colors: [String: Int] = [:]) {
            self.names = names
            self.label = label
            self.colors = colors
        }

        /// The same tags, in whatever order: setting a mark puts it last.
        func isSame(as other: Tags) -> Bool {
            label == other.label && names.count == other.names.count && Set(names) == Set(other.names) && colors == other.colors
        }
    }

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let message: String
        /// Trying again cannot succeed (the file is gone, or was replaced or edited): undo and redo drop the change.
        let permanent: Bool
        /// The file got where it was to go all the same, and is in both places now: that its disk is gone changes nothing.
        let isInBoth: Bool
        public init(_ message: String) { self.init(message, permanent: false) }
        init(_ message: String, permanent: Bool, isInBoth: Bool = false) {
            self.message = message
            self.permanent = permanent
            self.isInBoth = isInBoth
        }
        public var description: String { message }
    }

    /// Changes that can be undone, oldest first (not those still being made, `begin`).
    public var undoStack: [Change] { undoEntries.filter { $0.pending == nil }.map(\.change) }
    /// Undone changes that can be redone now, the one undone first first.
    public var redoStack: [Change] { redoEntries.filter { $0.serial > making.last ?? 0 }.map(\.change) }
    /// Undoing a copy moves the copy to the Trash, as Finder does; false deletes it (tests).
    public var trashesUndoneCopies = true
    /// How undo puts a copy in the Trash (tests stand in a volume without one).
    var trashCopy: (URL) throws -> Void = { url in
        let copy = try FileOperations.requireItem(url)
        if FileOperations.trashFolder != nil {
            _ = try FileOperations.performTrash(copy)
        } else {
            _ = try FileOperations.trashItem(copy)
        }
    }
    /// Tests: runs right after a move across volumes copied `source`, before the original is checked and
    /// removed (stands in for another app saving the file meanwhile).
    nonisolated(unsafe) static var afterCopyingForMove: ((_ source: URL) -> Void)?
    /// Tests: runs right after the bytes of `source` were copied, before the copy is taken for whole (stands in for what
    /// happens to a photo while a slow card is being copied).
    nonisolated(unsafe) static var whileCopying: ((_ source: URL) -> Void)?
    /// Tests: every move, undo and redo included, copies and then deletes, as across volumes.
    nonisolated(unsafe) static var movesByCopying = false
    /// Tests: trashing moves the item into this folder instead of the Trash (under a free name, as the Trash keeps it),
    /// so that no test fills the user's Trash.
    nonisolated(unsafe) static var trashFolder: URL?
    /// Tests: what macOS's own Trash fails with instead of being asked (stands in for a card it refuses, #259).
    nonisolated(unsafe) static var trashRefusal: Error?
    /// Tests: runs right after a file went into `trashFolder` (only then), on the trashing thread (stands in for a slow
    /// Trash, so that a test can stop a batch between two files).
    nonisolated(unsafe) static var afterTrashing: ((_ original: URL) -> Void)?
    /// Tests: runs right before each file of a rename gets its new name, after every check, on the renaming thread (stands
    /// in for another app that takes a name, or for a slow card).
    nonisolated(unsafe) static var beforeRenaming: ((_ url: URL, _ name: String) -> Void)?
    /// Tests: runs right after each file of a rename got its new name, before anyone is told of it, on the renaming thread
    /// (stands in for a read of the file by its old name that comes in between).
    nonisolated(unsafe) static var afterRenaming: ((_ url: URL, _ name: String) -> Void)?
    /// Tests: runs right before the tags of a file are written, and again before its label (stands in for a rename that comes
    /// in between).
    nonisolated(unsafe) static var beforeTagging: ((_ url: URL) -> Void)?
    /// Tests: runs right before the export of a photo is made, on the exporting thread (so that a test can hold a batch between
    /// two photos).
    nonisolated(unsafe) static var beforeExporting: ((_ url: URL) -> Void)?
    /// Tests: the folder below which other disks are mounted, for a disk image of a test's own (`Disks`).
    nonisolated(unsafe) static var mounts = "/Volumes/"
    /// Tests: when the disks of a change that has not noted them itself are (`Disks(of:)`): `soon` after it, on another thread;
    /// `late`, when they are asked for and not before, as on a busy Mac (#281); `atOnce`, before anything else happens.
    nonisolated(unsafe) static var disksAreNoted = DiskNotes.soon
    enum DiskNotes { case soon, late, atOnce }
    /// Tests: false renames as on a volume without exclusive renames.
    nonisolated(unsafe) static var renamesExclusively = true

    /// How an undo puts a copy away (`trashesUndoneCopies`, `trashCopy`), taken along by an undo that runs elsewhere.
    fileprivate struct CopyRemoval: @unchecked Sendable {
        let trashes: Bool
        let trash: (URL) throws -> Void
    }

    private var copyRemoval: CopyRemoval { CopyRemoval(trashes: trashesUndoneCopies, trash: trashCopy) }

    /// A change plus the identity of the item that its undo (or redo) acts on, so that neither touches a
    /// file that was replaced or edited since. A batch holds one such entry per file.
    fileprivate struct Entry: Equatable, Sendable {
        private(set) var change: Change
        private(set) var stamp: Stamp?
        /// What its file was before the change (nil: the same, only elsewhere): a move to another volume makes it a new file
        /// there. Undone (redone), the change gives that file back as a new one again (`NewFiles`).
        let was: Stamp?
        /// The name that undoing the change gives its file, letter for letter: the URLs of `change` hold it decomposed (#216).
        /// Once undone, the name that a redo goes by: a rename's new one, else the file's own as it was at first, which a card
        /// does not keep (`StemIndex.letters`, #236). nil: as they have it, for a change made elsewhere (`record(_:)`).
        let name: String?
        /// A batch's changes, each with its stamp (`change` is `.batch` of theirs).
        private(set) var parts: [Entry] = []
        /// What the change did to the file's companions (#107: a pair's RAW, the `.xmp` sidecars): undone and redone with
        /// it, each with its own checks.
        var companions: [Entry] = []
        /// A rename's (#125): the other files that were around the photo where it was (`StemIndex.files(around:)`: the RAW of
        /// a JPEG browsed apart, say), name to file ID. On its way back there it meets them again; any other file is told.
        /// Else (#215): the sidecars that were there when the photo came, by a move or an undo, or that a copy left out (the
        /// photo was opened on its own, say). They are not its own: the undo of the move, or the redo, leaves them.
        var beside: [String: UInt64] = [:]
        /// A rename's that failed halfway and could not be taken back whole (`Split`): these files kept the new name. Its
        /// undo puts them back with the rest of their photo, and there is nothing to redo then. A batch's: all of its parts'.
        var rejoins = false
        /// A batch's: all of its parts are marks, and none has a sidecar, so that no listing shows a trace of them.
        private(set) var isTagsAlone = false
        /// A rest's (`Work.rest`), and its undo's: where the photo that it goes with is back.
        var photo: URL?
        /// The disks it was made on and the letters of its folders, when there is anything to note: one for the whole change, on
        /// its stack.
        var disks: Disks?
        /// When it began, or was redone; on the redo stack when it was undone (`recordedCount`). Each stack is in this order.
        var serial = 0
        /// This entry only holds the place of a change that is still being made (`begin`).
        var pending: Pending?

        init(change: Change, stamp: Stamp?, was: Stamp? = nil, name: String? = nil) {
            self.change = change
            self.stamp = stamp
            self.was = was
            self.name = name
        }

        init(holding place: Place) {
            self.init(batch: [])
            serial = place.serial
            pending = place.holder
        }

        init(batch parts: [Entry]) {
            change = .batch(parts.map(\.change))
            stamp = nil
            was = nil
            name = nil
            self.parts = parts
            rejoins = !parts.isEmpty && parts.allSatisfy(\.rejoins)
            isTagsAlone = !parts.isEmpty && parts.allSatisfy { $0.isTagged && $0.companions.isEmpty }
        }

        var isBatch: Bool { change.isBatch }
        var isTagged: Bool {
            if case .tagged = change { return true }
            return false
        }
        var isRename: Bool { renamed(back: false) != nil }

        /// The URL that the file of a trash, a move, a copy or a rename had.
        var origin: URL? {
            switch change {
            case .trashed(let url, _), .moved(let url, _), .copied(let url, _), .renamed(let url, _): return url
            case .tagged, .sidecar, .turned, .created, .batch: return nil
            }
        }

        /// The URL that the file of a move or a copy got.
        var destination: URL? {
            switch change {
            case .moved(_, let url), .copied(_, let url): return url
            case .trashed, .tagged, .sidecar, .renamed, .turned, .created, .batch: return nil
            }
        }

        /// What its undo, or its redo, looks up and where it puts it. None for a batch: its parts have them.
        func places(undo: Bool) -> [URL] {
            switch change {
            case .trashed(let url, _), .tagged(let url, _, _), .sidecar(let url, _, _), .turned(let url, _, _),
                 .created(let url, _):
                return [url]
            case .moved(let from, let to), .renamed(let from, let to): return undo ? [to, from] : [from, to]
            case .copied(let from, let to): return undo ? [to] : [from, to]
            case .batch: return []
            }
        }

        /// One of its files is, or was before it, where `isAbout` says. Asked of thousands (a batch): it makes nothing.
        func concerns(_ isAbout: (URL) -> Bool) -> Bool {
            switch change {
            case .trashed(let url, _), .tagged(let url, _, _), .sidecar(let url, _, _), .turned(let url, _, _),
                 .created(let url, _):
                if isAbout(url) { return true }
            case .moved(let from, let to), .copied(let from, let to), .renamed(let from, let to):
                if isAbout(from) || isAbout(to) { return true }
            case .batch: break
            }
            return companions.contains { $0.concerns(isAbout) } || parts.contains { $0.concerns(isAbout) }
        }

        /// Everywhere that its files are, or were before it.
        func addPlaces(to places: inout Set<URL>) {
            _ = concerns {
                places.insert($0)
                return false
            }
        }

        /// A rename's file: the URL it leaves and the one it gets (`back`: undone).
        func renamed(back: Bool) -> (from: URL, to: URL)? {
            guard case .renamed(let from, let to) = change else { return nil }
            return back ? (to, from) : (from, to)
        }

        /// A renamed photo's files as `renamed(back:)`, the photo first.
        func files(back: Bool) -> [(from: URL, to: URL)] { ([self] + companions).compactMap { $0.renamed(back: back) } }

        /// What a rename (#125) did to the files of this entry, old URL to new, companions included (`back`: its undo).
        func addRenames(back: Bool, to renames: inout [URL: URL]) {
            for done in files(back: back) { renames[done.from] = done.to }
            for part in parts { part.addRenames(back: back, to: &renames) }
        }

        /// What it did to a photo's orientation (#126; `back`: its undo).
        func turned(back: Bool) -> Turned? {
            guard case .turned(let url, let turn, _) = change, let was, let stamp else { return nil }
            return Turned(url: url, by: back ? turn.inverse : turn, was: FileStamp(was), now: FileStamp(stamp))
        }

        /// This entry for files renamed since it was made (old URL to new): a mark set, or a copy made, while a batch
        /// renamed them.
        func following(_ renames: [URL: URL]) -> Entry {
            var entry = isBatch ? Entry(batch: parts.map { $0.following(renames) }) : self
            (entry.disks, entry.serial) = (disks, serial)
            switch change {
            case .tagged(let url, let before, let after):
                entry.change = .tagged(renames[url] ?? url, before: before, after: after)
            case .sidecar(let raw, let wrote, let replaced):
                entry.change = .sidecar(raw: renames[raw] ?? raw, wrote: wrote, replaced: replaced)
            case .turned(let url, let turn, let edits): entry.change = .turned(renames[url] ?? url, by: turn, edits: edits)
            case .copied(let from, let to): entry.change = .copied(from: renames[from] ?? from, to: to)
            case .trashed, .moved, .renamed, .created, .batch: break
            }
            entry.companions = companions.map { $0.following(renames) }
            return entry
        }

        /// Take in `rest`, files of the photo that is back at `photo`, as if they had come back with it; false when this change put
        /// none back there.
        mutating func take(_ rest: Entry, of photo: URL) -> Bool {
            guard !isBatch else { return parts.firstIndex { $0.origin == photo }.map { parts[$0].take(rest, of: photo) } ?? false }
            guard origin == photo else { return false }
            var file = rest
            (file.companions, file.beside, file.photo) = ([], [:], nil)
            companions += [file] + rest.companions
            return true
        }

        /// It goes by what its files are now, those of `files` among them: they are the files they were.
        mutating func follow(_ files: NewFiles) {
            if let stamp {
                for (name, id) in beside { if let now = files.now(id, on: stamp.device) { beside[name] = now } }
                if let now = files.now(stamp, renamed: isRename) { self.stamp = now }
            }
            for i in companions.indices { companions[i].follow(files) }
            for i in parts.indices { parts[i].follow(files) }
        }
    }

    /// What an entry that holds the place of a change being made (`begin`) knows of it. Owning thread.
    fileprivate final class Pending: Equatable, @unchecked Sendable {
        /// Whether it is about the file at a URL.
        let isAbout: (URL) -> Bool
        /// It is being undone, and leaves the undo stack.
        let isUndo: Bool
        /// An undo goes on to the changes before it (`passOver`).
        var isPassedOver = false

        init(isUndo: Bool = false, _ isAbout: @escaping (URL) -> Bool) { (self.isUndo, self.isAbout) = (isUndo, isAbout) }

        /// Of the undo or the redo of `entry`.
        convenience init(of entry: Entry, isUndo: Bool) {
            lazy var places: Set<URL> = {  // thousands for a batch: only an undo that goes past it asks
                var places: Set<URL> = []
                entry.addPlaces(to: &places)
                return places
            }()
            self.init(isUndo: isUndo) { places.contains($0) }
        }

        static func == (a: Pending, b: Pending) -> Bool { a === b }
    }

    /// Files that an undo or a redo gave back as new ones, with another ID: copied back from another volume, or copied once
    /// more. What each was, by the ID it had, and what it is now, for the other changes on the stacks that name it.
    struct NewFiles: Sendable {
        private var files: [UInt64: [(was: Stamp, now: Stamp)]] = [:]
        var isEmpty: Bool { files.isEmpty }

        mutating func add(_ was: Stamp?, _ now: Stamp?) {
            guard let was, let now, now != was else { return }
            files[was.inode, default: []].append((was, now))
        }

        /// The file of `stamp` now, when it is one of these as its change would know it (`renamed`: a rename's, #125, which
        /// may have been edited since); nil for any other, one that replaced it included. On its volume only: a photo's copy on
        /// another one has its size and date, and may have its ID. (So a card put in again since, under another number, is
        /// another one here. And two photos of one size that had one ID in turn are one, for their renames: a nearly full card
        /// gives the ID of a photo that was moved away to the next one that comes back. An undo is refused then, for good.)
        func now(_ stamp: Stamp, renamed: Bool) -> Stamp? {
            files[stamp.inode]?.first {
                stamp.isSameItem(as: $0.was) && (renamed ? stamp.isSameFile(as: $0.was) : stamp == $0.was)
            }?.now
        }

        func now(_ id: UInt64, on device: Int64) -> UInt64? { files[id]?.first { $0.was.device == device }?.now.inode }

        var versions: [(was: FileStamp, now: FileStamp)] {
            files.values.joined().map { (FileStamp($0.was), FileStamp($0.now)) }
        }
    }

    /// The disks that the files of a change are on, by where each is really mounted (a share can be some folders below
    /// `/Volumes`, and that can hold plain folders and links too), and the identity (UUID) of each: a card can be out when the
    /// change is undone, or another one be in its place, with the same photos under the same file IDs and the same device
    /// number (#216). And the letters of those folders, for the undo or the redo that makes one anew (#228). Read once for a
    /// change, off the thread that records it: soon after it, or as a batch goes through its files and before the companions of a
    /// photo are done, since the card can be out before the change has ended (#283).
    fileprivate final class Disks: Equatable, Sendable {
        private struct Found {
            /// Until they are read.
            var entry: Entry?
            /// By folder of the change, where its disk is mounted.
            var folders: [String: String] = [:]
            var identities: [String: String?] = [:]
            /// The folders of the change that were gone by then, their disk too: which one that was is not known (#281).
            var gone: [String] = []
            /// By folder of the change, its URL with the letters it has (`folderURL`).
            var spelled: [String: URL] = [:]
            /// The folders looked at, by their bytes, as thousands of files share one and comparing letters costs ten times as
            /// much.
            private var seen: Set<[UInt8]> = []

            init(_ entry: Entry? = nil) { self.entry = entry }

            mutating func note(_ places: [URL]) {
                for place in places {
                    let path = place.path.utf8
                    guard seen.insert(Array(path[..<(path.lastIndex(of: UInt8(ascii: "/")) ?? path.endIndex)])).inserted,
                          Disks.isNoted(place) else { continue }
                    let url = place.deletingLastPathComponent(), folder = url.path
                    spelled[folder] = FileOperations.asStored(url)
                    guard folder.hasPrefix(FileOperations.mounts) else { continue }
                    // A card can be out by now, and the folder with it.
                    guard let disk = FileOperations.mountPoint(of: folder) ?? Disks.disk(above: folder) else {
                        gone.append(folder)
                        continue
                    }
                    folders[folder] = disk
                    if identities[disk] == nil { identities[disk] = .some(ResumePositions.uuid(ofVolumeAt: disk)) }
                }
            }
        }

        /// The main thread may wait for it (an undo right after the change): a lock that lends its priority.
        private let found: OSAllocatedUnfairLock<Found>

        /// nil when there is nothing to note.
        init?(of entry: Entry) {
            guard entry.isBatch || entry.places(undo: false).contains(where: Self.isNoted) else { return nil }
            found = OSAllocatedUnfairLock(initialState: Found(entry))
            switch FileOperations.disksAreNoted {
            case .soon: DispatchQueue.global(qos: .utility).async { _ = self.read() }
            case .late: break
            case .atOnce: _ = read()
            }
        }

        /// Of a change that notes them itself, on its own thread.
        init() { found = OSAllocatedUnfairLock(initialState: Found()) }

        /// The disks of the files at `places`, while these are there.
        func note(_ places: [URL]) { found.withLock { $0.note(places) } }

        private func read() -> Found {
            found.withLock { found in
                guard let entry = found.entry else { return found }
                found.entry = nil
                for part in entry.isBatch ? entry.parts : [entry] { found.note(part.places(undo: false)) }
                return found
            }
        }

        /// Why the disk of each folder of the change is not there now, for those of which it is not: one look at each disk, for
        /// a change of thousands of files too, and at each folder that was gone by the time the disks were noted.
        func missing() -> [String: String] {
            let found = read()
            var missing: [String: String] = [:]
            for (disk, identity) in found.identities {
                let name = (disk as NSString).lastPathComponent
                if FileOperations.mountPoint(of: disk) != disk {
                    missing[disk] = "the disk \(name) is not connected"
                } else if let identity, ResumePositions.uuid(ofVolumeAt: disk) != identity {
                    missing[disk] = "the disk \(name) that is connected is another one"
                }
            }
            var away = missing.isEmpty ? missing : found.folders.compactMapValues { missing[$0] }
            for folder in found.gone where FileOperations.mountPoint(of: folder) == nil && Self.disk(above: folder) == nil {
                let name = folder.utf8.dropFirst(FileOperations.mounts.utf8.count).prefix { $0 != UInt8(ascii: "/") }
                away[folder] = "the disk \(String(decoding: name, as: UTF8.self)) is not connected"
            }
            return away
        }

        /// Where the disk is mounted that `folder`, which is not there, would be on: that of the nearest folder above it that is
        /// there. nil when nothing is mounted there below `/Volumes`; a link there can lead to the startup disk, which is.
        private static func disk(above folder: String) -> String? {
            let mounts = FileOperations.mounts
            var path = folder[...]
            while let end = path.utf8.lastIndex(of: UInt8(ascii: "/")),
                  path.utf8.distance(from: path.startIndex, to: end) >= mounts.utf8.count {
                path = path[..<end]
                guard let disk = FileOperations.mountPoint(of: String(path)) else { continue }
                guard disk == FileOperations.mountPoint(of: mounts) else { return disk }
                guard let real = realPath(String(path)), let top = realPath(mounts) else { return nil }
                return (real + "/").hasPrefix(top + "/") ? nil : disk
            }
            return nil
        }

        private static func realPath(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { Darwin.free(real) }
            return String(cString: real)
        }

        /// `folder`, a folder of the change, with the letters it had then.
        func spelled(_ folder: URL) -> URL { read().spelled[folder.path] ?? folder }

        /// The item at `url` is below `/Volumes` (on another disk than the startup one, most likely), or in a folder whose name
        /// can be stored in two ways.
        private static func isNoted(_ url: URL) -> Bool {
            let path = url.path
            return path.hasPrefix(FileOperations.mounts)
                || path.utf8.reversed().drop { $0 != UInt8(ascii: "/") }.contains { $0 >= 0x80 }
        }

        static func == (a: Disks, b: Disks) -> Bool { a === b }
    }

    /// Where the disk that the item at `path` is on is mounted (`/Volumes/EOS_DIGITAL`); nil when nothing is there. One
    /// `getattrlist`, answered from memory.
    private static func mountPoint(of path: String) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_MOUNTPOINT)
        // The length of what is returned (UInt32), where the path is, then the path.
        return withUnsafeTemporaryAllocation(byteCount: 12 + Int(PATH_MAX), alignment: 4) { buffer in
            let start = buffer.baseAddress!
            guard getattrlist(path, &request, start, buffer.count, 0) == 0 else { return nil }
            let offset = 4 + Int(start.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self).attr_dataoffset)
            return String(cString: (start + offset).assumingMemoryBound(to: CChar.self))
        }
    }

    private var undoEntries: [Entry] = []
    /// What was undone, those that cannot be redone while a change is being made (`making`) included.
    private var redoEntries: [Entry] = []
    /// Goes up as a change begins, is undone or is redone: `Entry.serial`.
    private var recordedCount = 0
    /// The serials of the changes being made (`begin`): what was undone before one of them cannot be redone, until nothing comes
    /// of it.
    private var making: [Int] = []
    /// The highest serial of a change that was made: what was undone before it is never redone.
    private var newest = 0
    /// How many of those being made an undo passes over.
    private var passedOver = 0
    /// Undos wait in line (the viewer's), pressed since what was passed over was (`passOver`): that keeps holding its place when
    /// it ends, as if it still ran, so that each of them is for the change it was pressed for. What came of it goes on the stacks
    /// once none waits.
    public var undosWait = false {
        didSet {
            guard !undosWait else { return }
            let ended = ended
            self.ended = []
            for settle in ended { settle(self) }
        }
    }
    /// What puts on the stacks what came of each that ended meanwhile, in the order they ended.
    private var ended: [(FileOperations) -> Void] = []
    /// There is one: the undos go past a change that is over.
    public var keepsEnded: Bool { !ended.isEmpty }

    public init() {}

    // MARK: Operations

    /// Move to the Trash (undo moves it back). A symbolic link is trashed itself, never its target.
    @discardableResult
    public func trash(_ url: URL) throws -> Change {
        let trashed = try Self.performTrash(Self.requireItem(url))
        push(trashed)
        return trashed.change
    }

    /// Move into `folder` (created if missing); a name collision becomes "name 2.ext".
    @discardableResult
    public func move(_ url: URL, toFolder folder: URL) throws -> Change {
        let moved = try Self.transfer(url, companions: [], toFolder: folder, copy: false)
        record(moved)
        return moved.change
    }

    /// Copy into `folder` (created if missing); a name collision becomes "name 2.ext".
    @discardableResult
    public func copy(_ url: URL, toFolder folder: URL) throws -> Change {
        let copied = try Self.transfer(url, companions: [], toFolder: folder, copy: true)
        record(copied)
        return copied.change
    }

    /// Replace the Finder tags and colour label. `before`: those just read, which its undo writes back (nil: read here).
    @discardableResult
    public func setTags(_ tags: Tags, of url: URL, before: Tags? = nil) throws -> Change {
        let before = before ?? Self.tags(of: url)
        try Self.write(tags, to: url, label: before.label != tags.label)
        let change = Change.tagged(url, before: before, after: tags)
        record(change)
        return change
    }

    /// Undo the most recent change. Returns the change as it now sits on the redo stack, with the
    /// restored location (a "name 2.ext" if the old name was taken meanwhile); nil when there is nothing
    /// to undo, or it is still being made (`undoAwaits`). Throws when it cannot: a change whose item is gone
    /// (e.g. the Trash was emptied) or was replaced or edited since the action is dropped, so that the next undo
    /// reaches the older changes; any other failure (a card that is out, a read-only folder, a full disk) keeps it for another try. A batch is undone
    /// here too, file after file, as is what `takeSlowUndo` would run off the owning thread: each file follows those rules,
    /// and the batch throws only when it put none back (`SlowResult.failures` says why for each file).
    public func undo() throws -> Change? {
        guard let i = nextUndo.index else { return nil }
        return try settleNow(slow(undoEntries.remove(at: i), undo: true))
    }

    /// Redo the most recently undone change; returns the change as redone, nil when there is none, or it has to wait
    /// (`redoAwaits`). Throws when it cannot, dropping the change when its file is gone or was replaced or edited since it was put
    /// back (as `undo()` does).
    public func redo() throws -> Change? {
        guard canRedo, redoAwaits == nil, let entry = redoEntries.popLast() else { return nil }
        return try settleNow(slow(entry, undo: false))
    }

    /// A change taken off its stack, undone or redone on this thread.
    private func settleNow(_ slow: SlowChange) throws -> Change {
        let result = Self.perform(slow)
        let change = try finish(slow, with: result)
        if case .batch(let done) = change, done.isEmpty, let first = result.failures.first { throw Failure(first) }
        return change
    }

    /// The file work of one undo or redo (`perform`): what it goes by, and what comes of it besides the entries for the other
    /// stack.
    private struct Work {
        let isUndo: Bool
        let removal: CopyRemoval
        let disks: Disks?
        /// Listed for the sidecars written since.
        let folders = StemIndex()
        /// The files it gave back as new ones.
        var files = NewFiles()
        /// Why each companion that could not follow its photo failed (#107).
        var failures: [String] = []
        /// The companions that an undo could not put back beside their photo as their disk went meanwhile: a change of their own,
        /// for when it is there again. Or a photo whose marks were undone, or redone, but for its sidecar (`marked`).
        var rest: Entry?

        init(_ slow: SlowChange) {
            isUndo = slow.isUndo
            removal = slow.removal
            disks = slow.entry.disks
        }

        /// Why `entry` waits: a disk that it needs is not there now, or was `missing` as they were looked at.
        func away(_ entry: Entry, _ missing: [String: String]? = nil) -> Failure? {
            let missing = missing ?? disks?.missing() ?? [:]
            guard !missing.isEmpty else { return nil }
            let places = entry.places(undo: isUndo)
            let why = places.lazy.compactMap { missing[$0.deletingLastPathComponent().path] }.first
            return why.map { Failure("\(places[0].lastPathComponent): \($0)") }
        }

        /// The same once it failed: its disk may have gone since they were looked at, and what failed for that may pass.
        func away(_ entry: Entry, after error: Error) -> Failure? {
            (error as? Failure)?.isInBoth == false ? away(entry) : nil
        }

        /// `folder`, one of the change's, as `makeFolder` makes it anew when it is gone: with the letters it had.
        func spelled(_ folder: URL) -> URL {
            guard let disks, !FileOperations.itemExists(folder) else { return folder }
            return disks.spelled(folder)
        }

        /// The undo of `companion`, one of the files of `entry`, failed.
        mutating func failed(_ companion: Entry, of entry: Entry, _ error: Error) {
            guard let away = away(companion, after: error) else { return failures.append("\(error)") }
            failures.append("\(away)")
            guard rest == nil else { return rest!.companions.append(companion) }
            rest = companion
            rest!.beside = entry.beside
        }

        /// `done`, the undo of `entry`, and the rest that is left of it, with the photo they go with: none for a rest that came
        /// back under another name than its photo's.
        mutating func linked(_ done: Entry, of entry: Entry) -> Entry {
            var done = done
            if let photo = entry.photo, done.origin == entry.origin { done.photo = photo }
            rest?.photo = done.photo ?? done.origin
            return done
        }
    }

    /// The file work of undoing one change (thread-safe: no stacks): the entry of its redo, with the identity of the item
    /// the redo acts on.
    private static func undone(_ entry: Entry, _ work: inout Work) throws -> Entry {
        var done: Entry
        switch entry.change {
        case .trashed, .moved:
            return try putBack(entry, &work)
        case .copied(_, let to):
            // The copies go, each on its own: no file gets a name, and a sidecar made beside them since is no copy.
            // One that is not there (moved on by another change, say) may be elsewhere: the copy that a redo makes is not it.
            let removed = try removeCopy(to, stamp: entry.stamp, work.removal, work.folders)
            if !removed, let away = work.away(entry) { throw away }
            done = Entry(change: entry.change, stamp: nil, was: removed ? entry.stamp : nil, name: entry.name)
            done.beside = entry.beside
        case .tagged(let url, let before, let after):
            return try marked(entry, url, before, isChange: before != after, &work)
        case .sidecar(let raw, _, let replaced):
            try XMPSidecar.write(replaced, for: raw)
            return entry
        case .turned(let url, _, let edits):
            return try turned(entry, url, edits.reversed, back: true, &work)
        case .created(let url, _):
            // One edited since stays.
            let gone = try performTrash(check(entry.stamp, at: url, missing: "is no longer there", since: "exported"))
            guard case .trashed(_, let trashed) = gone.change else { throw Failure("Cannot undo this change here") }
            return Entry(change: .created(url, trashed: trashed), stamp: gone.stamp, was: entry.stamp, name: entry.name)
        case .renamed, .batch:
            throw Failure("Cannot undo this change here")
        }
        for companion in entry.companions {
            do {
                done.companions.append(try undone(companion, &work))
            } catch {
                work.failed(companion, of: entry, error)
            }
        }
        return done
    }

    /// Put the photo that `entry` trashed or moved back in its folder, and its companions with it (#107), under one name stem
    /// that is free for all of them there, as the change took one (#215): the photo's own, unless another file has one of
    /// their names now. The sidecars it got where it was moved to come along, and each as it is now. A companion that
    /// cannot follow (gone from the Trash, edited since) stays where it is, and `work.failures` says why.
    private static func putBack(_ entry: Entry, _ work: inout Work) throws -> Entry {
        guard let original = entry.origin else { throw Failure("Cannot undo this change here") }
        let folder = original.deletingLastPathComponent()
        let (photo, isSame) = try item(of: entry), own = entry.name ?? original.lastPathComponent
        var others: [(file: Item, name: String, entry: Entry?)] = [], copies: [Entry] = []
        /// The sidecars written since: they go along, but the changes before this one know them as they were.
        var written: Set<URL> = isSame ? [] : [photo.url]
        for companion in entry.companions {
            // One that changed while it was moved to another volume was copied, and is where it was.
            if case .copied = companion.change {
                copies.append(companion)
                continue
            }
            do {
                let (file, isSame) = try item(of: companion)
                others.append((file, companion.name ?? companion.origin!.lastPathComponent, companion))
                if !isSame { written.insert(file.url) }
            } catch {
                work.failures.append("\(error)")
            }
        }
        // Never those that were there before it; of a change made elsewhere (`record(_:)`), nothing says which were.
        if case .moved(_, let to) = entry.change, entry.name != nil {
            let known = Set(entry.companions.compactMap { $0.destination?.lastPathComponent }).union(entry.beside.keys)
            for sidecar in sidecars(of: [photo] + others.map(\.file), besides: known, in: to.deletingLastPathComponent(), work.folders) {
                others.append((sidecar, follow(sidecar.name, photo.name, to: own), nil))
            }
        }
        /// The change that took `file` from `place`.
        func change(_ file: Item, from place: Item) -> Change {
            if case .trashed = entry.change { return .trashed(original: place.url, trashed: file.url) }
            return .moved(from: place.url, to: file.url)
        }
        func back(_ file: Item, as name: String, _ companion: Entry?) throws -> Entry {
            // To the changes before this one a file that was written to stays another one, through every redo and undo of this.
            let isSame = !written.contains(file.url), was = isSame ? companion?.stamp : Stamp(file.path)
            let there = try restore(file, in: folder, as: name, work.folders) { work.away(entry) == nil ? work.spelled(folder) : nil }
            // Its letters, whatever a card makes of them, with the number that it may have got.
            let letters = there.name == name ? name : stem(name) + there.name.dropFirst(stem(name).count)
            let done = Entry(change: change(file, from: there), stamp: Stamp(there.path), was: was, name: letters)
            if isSame { work.files.add(companion?.was ?? companion?.stamp, done.stamp) }
            return done
        }
        var done = try back(photo, as: freeName(for: own, companions: others.map(\.name), in: folder, work.folders) ?? own, entry)
        let names = [done.name!] + others.map { follow($0.name, own, to: done.name!) }
        done.beside = sidecars(beside: names.map { work.folders.spelled($0, in: folder) }, in: folder)
        for (file, name, companion) in others {
            let name = follow(name, own, to: done.name!)
            do {
                done.companions.append(try back(file, as: name, companion))
            } catch {
                work.failed(Entry(change: change(file, from: Item(name, in: folder)), stamp: companion?.stamp, was: companion?.was,
                                  name: name), of: entry, error)
            }
        }
        for copy in copies {
            do {
                done.companions.append(try undone(copy, &work))
            } catch {
                work.failed(copy, of: entry, error)
            }
        }
        return done
    }

    /// The file that `entry` trashed or moved, where it put it; throws unless it is still that file, or a moved sidecar that was
    /// written since (`companion`).
    private static func item(of entry: Entry) throws -> (file: Item, isSame: Bool) {
        switch entry.change {
        case .trashed(let original, let trashed):
            return (try check(entry.stamp, at: trashed, from: original, missing: "is no longer in the Trash", since: "trashed"), true)
        case .moved(_, let to):
            return try companion(entry.stamp, at: to, missing: "is no longer in \(to.deletingLastPathComponent().lastPathComponent)",
                                 since: "moved")
        default: throw Failure("Cannot undo this change here")
        }
    }

    /// The file of a change at `url`, as `check` finds it. A sidecar that a rating or another app has written since is the
    /// photo's all the same (`isSame` false), under its very stem (`sidecar(_:in:)`).
    private static func companion(_ stamp: Stamp?, at url: URL, missing: String, since verb: String) throws -> (file: Item, isSame: Bool) {
        guard isSidecar(url.lastPathComponent) else { return (try check(stamp, at: url, missing: missing, since: verb), true) }
        let file = try check(nil, at: url, missing: missing, since: verb)
        if let stamp, Stamp(file.path) == stamp { return (file, true) }
        guard stem(file.name) == stem(url.lastPathComponent) else {
            throw Failure("\(url.lastPathComponent) \(missing)", permanent: true)
        }
        return (file, stamp == nil)
    }

    /// The file work of redoing one change (thread-safe: no stacks): the entry of its undo. A trash, a move and a copy are
    /// done as the first time (#215), with the companions that came back and the sidecars written since.
    private static func redone(_ entry: Entry, _ work: inout Work) throws -> Entry {
        let done: Grouped
        /// The sidecars written since, as in `putBack`.
        var written: Set<URL> = []
        /// The companions that go along with `photo`: each only if it is the file it was, but for a sidecar.
        func companions(of photo: Item, since verb: String) -> [URL] {
            var there = [photo]
            for companion in entry.companions {
                guard let url = companion.origin else { continue }
                do {
                    let (file, isSame) = try Self.companion(companion.stamp, at: url, missing: "is no longer there", since: verb)
                    there.append(file)
                    if !isSame { written.insert(url) }
                } catch {
                    work.failures.append("\(error)")
                }
            }
            let known = Set(entry.companions.compactMap { $0.origin?.lastPathComponent }).union(entry.beside.keys)
            there += sidecars(of: there, besides: known, in: photo.url.deletingLastPathComponent(), work.folders)
            return there.dropFirst().map(\.url)
        }
        work.folders.letters = ([entry] + entry.companions).compactMap(\.name)
        switch entry.change {
        case .trashed(let original, _):
            let photo = try check(entry.stamp, at: original, missing: "is no longer there", since: "put back")
            done = try trash(original, companions: companions(of: photo, since: "put back"))
        case .moved(let from, let to):
            let photo = try check(entry.stamp, at: from, missing: "is no longer there", since: "moved back")
            done = try transfer(from, companions: companions(of: photo, since: "moved back"),
                                toFolder: work.spelled(to.deletingLastPathComponent()), copy: false, in: work.folders)
        case .copied(let from, let to):
            done = try transfer(from, companions: companions(of: requireItem(from), since: "copied"),
                                toFolder: work.spelled(to.deletingLastPathComponent()), copy: true, in: work.folders)
        case .tagged(let url, let before, let after):
            return try marked(entry, url, after, isChange: before != after, &work)
        case .sidecar(let raw, let wrote, _):
            // Another app may have written it since: that is what the next undo puts back.
            let replaced = try XMPSidecar.write(wrote, for: raw).replaced
            return Entry(change: .sidecar(raw: raw, wrote: wrote, replaced: replaced), stamp: nil)
        case .turned(let url, _, let edits):
            return try turned(entry, url, edits, back: false, &work)
        case .created(let url, let trashed):
            let export = try check(entry.stamp, at: trashed ?? url, from: url, missing: "is no longer in the Trash",
                                   since: "trashed"), folder = url.deletingLastPathComponent()
            var name = entry.name ?? url.lastPathComponent
            if itemExists(folder) { name = try freeExportName(name, in: folder, work.folders) }
            let there = try restore(export, in: folder, as: name, work.folders) {
                work.away(entry) == nil ? work.spelled(folder) : nil
            }
            let again = Entry(change: .created(there.url, trashed: nil), stamp: Stamp(there.path), name: there.name)
            work.files.add(entry.was, again.stamp)
            return again
        case .renamed, .batch:
            throw Failure("Cannot redo this change here")
        }
        work.failures += done.failures
        for file in [entry] + entry.companions where file.origin.map(written.contains) != true {
            work.files.add(file.was ?? file.stamp, ([done.entry] + done.entry.companions).first { $0.origin == file.origin }?.stamp)
        }
        var again = done.entry
        again.disks = nil  // those of the whole change stay (`place`)
        return again
    }

    /// The undo, or the redo, of the marks of the photo at `url`: `tags`, then its sidecar (`tagAll`). Marks that changed the
    /// sidecar alone (`isChange` false) write no tags: it may have others by now, or be locked. A sidecar that cannot be written
    /// (locked, or in a folder that is) is told, and is all that is left of the change, for another try.
    private static func marked(_ entry: Entry, _ url: URL, _ tags: Tags, isChange: Bool, _ work: inout Work) throws -> Entry {
        _ = try requireItem(url)
        if isChange { try write(tags, to: url) }
        var done = Entry(change: entry.change, stamp: nil)
        for sidecar in entry.companions {
            do {
                done.companions.append(work.isUndo ? try undone(sidecar, &work) : try redone(sidecar, &work))
            } catch {
                // No other try brings back a RAW that is gone, but for one whose disk is out, nor what another app wrote over.
                let isGone = !sidecar.places(undo: work.isUndo).allSatisfy(itemExists)
                    || (error as? XMPSidecar.Failure)?.isNoSidecar == true
                let failure = work.away(sidecar) ?? Failure("\(error)", permanent: isGone)
                guard isChange else { throw failure }
                work.failures.append("\(failure)")
                guard !failure.permanent else { continue }
                var rest = Entry(change: .tagged(url, before: tags, after: tags), stamp: nil)
                rest.companions = [sidecar]
                work.rest = rest
            }
        }
        return done
    }

    /// The `.xmp` sidecars in `folder` that belong to the photo of `files` now (its images, the sidecars it has), but for
    /// `known` ones: another app or a rating wrote them since. The folder is listed only when there may be one. None when
    /// it cannot be: they stay.
    private static func sidecars(of files: [Item], besides known: Set<String>, in folder: URL, _ folders: StemIndex) -> [Item] {
        let images = Set(files.map(\.name).filter { !isSidecar($0) })
        guard !sidecarsThere(of: images, in: folder).isEmpty,
              let found = try? sidecars(of: images, in: folder, folders) else { return [] }
        let known = Set((known.union(files.map(\.name))).map(folded))
        return found.filter { !known.contains(folded($0)) }.compactMap { sidecar($0, in: folder) }
    }

    /// The items in `folder` that a sidecar of one of `images` would be: `<stem>.xmp` and `<image>.xmp`. A lookup each.
    private static func sidecarsThere(of images: Set<String>, in folder: URL) -> [Item] {
        let path = folder.path + "/"
        return Set(images.flatMap { [stem($0) + ".xmp", $0 + ".xmp"] }).filter { itemExists(path + $0) }.compactMap {
            sidecar($0, in: folder)
        }
    }

    /// The sidecar `name` in `folder`, whose stem on disk must be this very one: a volume that ignores letter case finds another
    /// shot's `img_1.xmp` for `IMG_1.xmp` too.
    private static func sidecar(_ name: String, in folder: URL) -> Item? {
        Item(folder.appendingPathComponent(name, isDirectory: false)).flatMap { stem($0.name) == stem(name) ? $0 : nil }
    }

    /// Those of the images among `names`, name to file ID (`Entry.beside`).
    private static func sidecars(beside names: [String], in folder: URL) -> [String: UInt64] {
        var beside: [String: UInt64] = [:]
        for sidecar in sidecarsThere(of: Set(names.filter { !isSidecar($0) }), in: folder) {
            beside[sidecar.name] = Stamp(sidecar.path)?.inode
        }
        return beside
    }

    /// The photo at `url` may have a sidecar: undoing or redoing its move changes several files.
    private static func hasSidecar(_ url: URL) -> Bool {
        !sidecarsThere(of: [url.lastPathComponent], in: url.deletingLastPathComponent()).isEmpty
    }

    /// Push a change made elsewhere (e.g. a cross-volume move finished on a background queue) onto the
    /// undo stack. Call it right after the change: it notes the identity of the file the undo will touch.
    public func record(_ change: Change) {
        if case .batch(let changes) = change {
            // Each file's identity is noted here, one `lstat` each: `trashAll`, `moveAll` and `copyAll` note them as they
            // go, off the owning thread (`record(_: Batch)`).
            return push(Entry(batch: changes.map { Entry(change: $0, stamp: Self.stamp(undoing: $0)) }))
        }
        push(Entry(change: change, stamp: Self.stamp(undoing: change)))
    }

    /// The changes that begin from now on have a higher serial (`Place`).
    public var recordedChanges: Int { recordedCount }

    /// The place on the undo stack of a change that is made elsewhere (#229).
    public struct Place: Equatable, Sendable {
        /// `recordedChanges` as it began: what was recorded since has a higher number, and is above it.
        public let serial: Int
        /// What holds it until the change is made; nil for one that is made at once.
        fileprivate let holder: Pending?
    }

    /// A change begins that is made off the owning thread: a copy, a move to another volume, a photo with its companions, a
    /// batch. It takes its place on the undo stack now, until `record(_:at:)` puts there what came of it, or `drop(_:)`
    /// nothing. What is recorded meanwhile came after it and is undone first, whichever is done first; an undo that comes to
    /// it finds nothing yet (`undoAwaits`). `isAbout`: whether it is about the file at a URL.
    public func begin(_ isAbout: @escaping (URL) -> Bool = { _ in false }) -> Place {
        recordedCount += 1
        let place = Place(serial: recordedCount, holder: Pending(isAbout))
        undoEntries.append(Entry(holding: place))
        making.append(recordedCount)
        return place
    }

    /// Nothing came of the change that has `place`: the undo stack is as if it had never begun, and what could be redone
    /// before it can be again, unless another change came after it.
    public func drop(_ place: Place) { ends(place) { $0.leave(place) } }

    /// The change that the next undo would take back is still being made (`begin`): its place. One flag, for a change that is
    /// done.
    public var undoAwaits: Place? { undoEntries.last?.pending == nil ? nil : nextUndo.awaits }

    /// The change that was passed over and is about the files of the next redo: its place. That redo would take a photo apart
    /// which is still on its way, so it waits until that is over. One flag when nothing is passed over.
    public var redoAwaits: Place? {
        guard passedOver > 0, canRedo, let next = redoEntries.last else { return nil }
        let entry = undoEntries.last { $0.pending.map { $0.isPassedOver && next.concerns($0.isAbout) } == true }
        return entry.map { Place(serial: $0.serial, holder: $0.pending) }
    }

    /// What came after a change that is being made: `undos` undos would take back what was done since, and `redos` redos do again
    /// what was undone since, that by an undo which still runs included. One more undo is for the change itself, and one more
    /// redo for what was undone before it.
    public struct Since: Equatable, Sendable {
        public let undos: Int, redos: Int
        /// No undo comes to it, nor a redo to what was undone before it: it was passed over.
        public static let beyond = Since(undos: .max, redos: .max)
    }

    /// nil when the change that has `place` was passed over, or has ended.
    public func since(_ place: Place) -> Since? {
        var walk = Walk(), undos = 0, redos = redoEntries.reversed().prefix { $0.serial > place.serial }.count
        for entry in undoEntries.reversed() {
            let isIt = entry.pending != nil && entry.pending === place.holder
            if walk.goesPast(entry) {
                if isIt { return nil }
            } else if isIt {
                return Since(undos: undos, redos: redos)
            } else if entry.pending?.isUndo == true {
                redos += 1
            } else {
                undos += 1
            }
        }
        return nil
    }

    /// The change that has `place` may never be done (a share that does not answer): the undos go past it from now on, to the
    /// newest change before it that is not about its files. It keeps its place, and is undone as any other once it is done and
    /// no undo waits (`undosWait`).
    /// Until then a redo about its files waits (`redoAwaits`), and every other one and every undo runs off the owning thread
    /// (`takeSlowUndo`), as it may be on the same disk.
    public func passOver(_ place: Place) {
        guard let holder = place.holder, !holder.isPassedOver,
              undoEntries.contains(where: { $0.pending === holder }) else { return }
        holder.isPassedOver = true
        passedOver += 1
    }

    /// The undos' way down their stack, past what is passed over.
    private struct Walk {
        private var isAbout: [(URL) -> Bool] = []
        /// Everywhere that the files of the changes left where they are have been.
        private var places: Set<URL> = []

        /// Whether an undo goes past `entry`: it is passed over, or about the files of one that is. By the names they have, and
        /// by those they had: the mark of a photo that was moved, then copied from there to a share that hangs, names the first.
        mutating func goesPast(_ entry: Entry) -> Bool {
            if let pending = entry.pending {
                if pending.isPassedOver { isAbout.append(pending.isAbout) }
                return pending.isPassedOver
            }
            guard !isAbout.isEmpty, entry.concerns({ url in places.contains(url) || isAbout.contains { $0(url) } }) else {
                return false
            }
            entry.addPlaces(to: &places)
            return true
        }
    }

    /// The change that the next undo takes back: the newest one, unless it is still being made.
    private var nextUndo: (index: Int?, awaits: Place?) {
        var walk = Walk()
        for i in undoEntries.indices.reversed() where !walk.goesPast(undoEntries[i]) {
            return undoEntries[i].pending.map { (nil, Place(serial: undoEntries[i].serial, holder: $0)) } ?? (i, nil)
        }
        return (nil, nil)
    }

    /// The last change that was undone can be redone: no change has been made since, nor is one being made.
    private var canRedo: Bool { redoEntries.last.map { $0.serial > making.last ?? 0 } ?? false }

    /// The change that has `place` keeps it when it ends: undos in line went past it.
    private func keeps(_ place: Place) -> Bool { undosWait && place.holder?.isPassedOver == true }

    /// The change that has `place` has ended: `settle` puts what came of it on the stacks, now or once no undo waits that went
    /// past it.
    private func ends(_ place: Place, _ settle: @escaping (FileOperations) -> Void) {
        if keeps(place) { ended.append(settle) } else { settle(self) }
    }

    /// The change that has `place` has ended, made or not: nothing holds it any more.
    private func leave(_ place: Place) {
        guard let pending = place.holder, let i = undoEntries.lastIndex(where: { $0.pending === pending }) else { return }
        undoEntries.remove(at: i)
        making.removeAll { $0 == place.serial }
        if pending.isPassedOver { passedOver -= 1 }
    }

    /// A change that began as `serial` was made: nothing undone before that can be redone.
    private func made(_ serial: Int) {
        newest = max(newest, serial)
        let dropped = redoEntries.firstIndex { $0.serial > serial } ?? redoEntries.count
        guard dropped > 0 else { return }
        free(Array(redoEntries[..<dropped]))
        redoEntries.removeFirst(dropped)
    }

    /// Changes that can no longer be redone may hold thousands of files (a batch): freed off this thread.
    private func free(_ dropped: [Entry]) {
        guard !dropped.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { withExtendedLifetime(dropped) {} }
    }

    /// Push a batch made elsewhere (`trashAll`, `moveAll`, `copyAll`, `tagAll`) onto the undo stack as one change, so that one undo
    /// puts every file back; nothing when it changed no file. `place`: the one it took as it began. The changes recorded since
    /// (a photo trashed or flagged while it ran) came after it, and stay above it: the next undo reaches them first. O(1)
    /// here: the identity of each file its undo touches was noted as the batch ran. Those above a batch that renamed its files
    /// (#125) name them as they are called now. The photos it split (`Split`) are a change of their own, undone first.
    public func record(_ batch: Batch, at place: Place? = nil) {
        let entries = batch.parts.isEmpty ? [] : [batch.entry ?? Entry(batch: batch.parts)]
        record(entries + Self.rejoining(batch.stuck, on: batch.disks), renamed: batch.renames, at: place)
    }

    /// Put `entries` at `place`, or on top; what is above it follows the files it renamed.
    private func record(_ entries: [Entry], renamed: [URL: URL], at place: Place?) {
        guard let place else { return entries.forEach(push) }
        let entries = entries.map { entry in
            var entry = entry
            entry.disks = entry.disks ?? Disks(of: entry)
            return entry
        }
        ends(place) { stacks in
            stacks.leave(place)
            stacks.follow(renamed, since: place.serial)
            for entry in entries { stacks.insert(entry, at: place) }
            if !entries.isEmpty { stacks.made(place.serial) }
        }
    }

    /// The one change that puts the photos of `stuck` (each one's files that kept a name) together again; none for none. `disks`:
    /// those of the change that split them.
    private static func rejoining(_ stuck: [Entry], on disks: Disks?) -> [Entry] {
        (stuck.count > 1 ? [Entry(batch: stuck)] : stuck).map { entry in
            var entry = entry
            entry.disks = disks
            return entry
        }
    }

    /// The changes of the undo stack that began after `serial` follow the files renamed (old URL to new).
    private func follow(_ renames: [URL: URL], since serial: Int) {
        guard !renames.isEmpty else { return }
        for i in undoEntries.indices.reversed() {
            guard undoEntries[i].serial > serial else { break }
            guard undoEntries[i].pending == nil else { continue }
            undoEntries[i] = undoEntries[i].following(renames)
        }
    }

    /// The changes on both stacks go by what an undo or a redo made of their files. Before its own entry joins them.
    private func follow(_ files: NewFiles) {
        guard !files.isEmpty else { return }
        for i in undoEntries.indices { undoEntries[i].follow(files) }
        for i in redoEntries.indices { redoEntries[i].follow(files) }
    }

    /// Push `entry` onto the undo stack: a new change, after which nothing undone before can be redone.
    private func push(_ entry: Entry) {
        var entry = entry
        entry.disks = entry.disks ?? Disks(of: entry)
        recordedCount += 1
        insert(entry, at: Place(serial: recordedCount, holder: nil))
        made(recordedCount)
    }

    /// Put `entry` on the undo stack at `place`, below the changes that began later.
    private func insert(_ entry: Entry, at place: Place) {
        var entry = entry
        entry.serial = place.serial
        undoEntries.insert(entry, at: undoEntries.lastIndex { $0.serial <= place.serial }.map { $0 + 1 } ?? 0)
    }

    /// Put the result of undoing (or redoing) a change where it belongs: the resulting entry on the other
    /// stack, or the change back on its own after a failure that may pass. A change that can never be undone
    /// (its file is gone, or was replaced or edited) is dropped instead, so that the next undo reaches the
    /// older changes rather than failing on it for the rest of the session. What was recorded while the work ran stays above
    /// it, and an undone change can no longer be redone then.
    private func settle(_ slow: SlowChange, _ result: Result<Entry, Error>) throws -> Change {
        switch result {
        case .success(let done):
            guard let own = joining(done, of: slow.entry) else { return redoEntries.last?.change ?? done.change }
            place(own, of: slow, done: true)
            return done.change
        case .failure(let error):
            if let failure = error as? Failure, failure.permanent { throw failure }
            place(slow.entry, of: slow, done: false)
            throw error
        }
    }

    /// What of `done`, the undo of `change`, is to be redone on its own: the rest of a photo that came back to it is of the photo's
    /// change again, so that one redo takes them all under one stem (#215). Unless that is no longer the next one to redo.
    private func joining(_ done: Entry, of change: Entry) -> Entry? {
        guard let disks = change.disks, canRedo, let photos = redoEntries.indices.last, redoEntries[photos].disks == disks else {
            return done
        }
        func isOwn(_ entry: Entry) -> Bool { entry.photo.map { !redoEntries[photos].take(entry, of: $0) } ?? true }
        guard done.isBatch else { return isOwn(done) ? done : nil }
        let own = done.parts.filter(isOwn)
        return own.isEmpty ? nil : own.count == done.parts.count ? done : Entry(batch: own)
    }

    /// Put an entry after the undo or redo `slow`: the result of the work (`done`) on the other stack, else the entry back on
    /// its own, each at its place in the order of that stack, also when others were undone while the work ran (`passOver`).
    /// When a change was made meanwhile, an undone one can no longer be redone, nor a redo that failed be tried again. A photo
    /// put together again (`Entry.rejoins`) is never split by a redo. The entry is of `slow`'s change, made on the same disks.
    private func place(_ entry: Entry, of slow: SlowChange, done: Bool) {
        var entry = entry
        entry.disks = slow.entry.disks
        guard done == slow.isUndo else { return insert(entry, at: slow.place) }
        entry.serial = slow.isUndo ? slow.since : slow.entry.serial
        guard !entry.rejoins, entry.serial > newest else { return free([entry]) }
        redoEntries.insert(entry, at: redoEntries.lastIndex { $0.serial <= entry.serial }.map { $0 + 1 } ?? 0)
    }

    // MARK: Undo and redo off the main thread

    /// An undo or redo that copies a file across volumes (seconds for a large file on a card or a network
    /// share), or that of a batch (thousands of files), taken off its stack so that it can run off the main thread:
    /// `perform(_:)` it on any thread, then hand the result to `finish(_:with:)` on the owning one.
    public struct SlowChange: Sendable {
        fileprivate let entry: Entry
        public let isUndo: Bool
        /// Its place on the undo stack: the one the change had, or gets when it is redone. It holds that until it is finished.
        public let place: Place
        /// Its serial (`recordedCount`): what is recorded while it runs has a higher one.
        fileprivate let since: Int
        /// How an undone copy is put away (the stack owner's settings).
        fileprivate let removal: CopyRemoval
        /// The change as it stood on its stack.
        public var change: Change { entry.change }
        /// It changes files of a folder one after another (a photo's companions too, #107, or a rename's, #125): no
        /// listing should see it halfway.
        public let changesFolder: Bool
        /// It takes back, or sets again, the marks of many photos (`tagAll`).
        public var isMarks: Bool { entry.parts.first?.isTagged == true }

        /// The photos it changes, in the order it does them: the files of each, the photo's first and its companions' too, by
        /// the names they have before and after it (of a redone copy, only the originals); whether these go from where they are
        /// (not when they are only copied from there, marked, renamed or turned); where it brings the photo (nil: nowhere); and
        /// the file ID of the photo as it is now (0: not known).
        public var photos: [(files: [URL], leaves: Bool, to: URL?, fileID: UInt64)] {
            let photos = !entry.isBatch ? [entry] : isUndo ? entry.parts.reversed() : entry.parts
            return photos.map { photo in
                let leaves = switch photo.change {
                case .trashed, .moved: true
                case .copied, .created: isUndo
                case .tagged, .sidecar, .renamed, .turned, .batch: false
                }
                let files = ([photo] + photo.companions).flatMap { file in
                    // A redone copy may get another name than it had: that is no file of this photo (`to` says where it comes).
                    if !isUndo, case .copied = photo.change, let from = file.origin { [from] } else { file.places(undo: isUndo) }
                }
                return (files, leaves, destination(of: photo), photo.stamp?.inode ?? 0)
            }
        }

        /// The folder it brings its photos to; nil: none. A batch's may be several: the one of the first photo it has.
        public var folder: URL? { destination(of: entry.parts.first ?? entry)?.deletingLastPathComponent() }

        private func destination(of photo: Entry) -> URL? {
            switch photo.change {
            case .trashed(let original, _): isUndo ? original : nil
            case .moved(let from, let to): isUndo ? from : again(from, to)
            case .copied(let from, let to): isUndo ? nil : again(from, to)
            case .created(let url, _): isUndo ? nil : url
            case .tagged, .sidecar, .renamed, .turned, .batch: nil
            }
        }

        /// A redo looks for a free name again, from the one the photo has, whichever it had got.
        private func again(_ from: URL, _ to: URL) -> URL {
            to.deletingLastPathComponent().appendingPathComponent(from.lastPathComponent, isDirectory: false)
        }
    }

    /// An undo or a redo of `entry`, taken off its stack: a redone change comes on top. `elsewhere`: it runs off this thread,
    /// so that something holds its place meanwhile.
    private func slow(_ entry: Entry, undo: Bool, elsewhere: Bool = false, changesFolder: Bool = false) -> SlowChange {
        recordedCount += 1
        let holder = elsewhere ? Pending(of: entry, isUndo: undo) : nil
        let place = Place(serial: undo ? entry.serial : recordedCount, holder: holder)
        return SlowChange(entry: entry, isUndo: undo, place: place, since: recordedCount, removal: copyRemoval,
                          changesFolder: changesFolder)
    }

    /// Whether the next undo (or redo) gives photos other names, or turns one in its file (#126). Not of an undo that waits for
    /// what is still being made.
    public func changesPhotosNext(undo: Bool) -> Bool {
        guard let entry = undo ? nextUndo.index.map({ undoEntries[$0] }) : redoEntries.last else { return false }
        if case .turned = entry.change { return true }
        return entry.isBatch ? entry.parts.contains(where: \.isRename) : entry.isRename
    }

    /// Take the next undo off the stack if it copies the file back across volumes, writes into it and waits for the disk (a
    /// saved rotation, #126), or is of several files (a batch, a photo with companions or, by now, a sidecar); nil when the
    /// next undo is quick (use `undo()`) or there is none. While a change that was passed over runs, any undo: its disk may not
    /// answer either, so nothing is asked of it here.
    public func takeSlowUndo() -> SlowChange? {
        guard let i = nextUndo.index else { return nil }
        let entry = undoEntries[i]
        var several = passedOver > 0 || entry.isBatch || entry.isRename || !entry.companions.isEmpty, copies = false
        if !several {
            switch entry.change {
            case .moved(let from, let to):
                several = Self.hasSidecar(to)
                copies = !several && Self.crossesVolumes(to, from.deletingLastPathComponent())
            case .turned, .created: copies = true
            case .trashed, .copied, .tagged, .sidecar, .renamed, .batch: break
            }
        }
        guard several || copies else { return nil }
        let slow = slow(entry, undo: true, elsewhere: true, changesFolder: several && !entry.isTagsAlone)
        undoEntries[i] = Entry(holding: slow.place)
        return slow
    }

    /// Take the next redo off the stack if it copies (a move across volumes, or a copy), writes into a file (a rotation), or is
    /// of several files, or as `takeSlowUndo` while a change that was passed over runs; nil otherwise, and when it has to wait
    /// (`redoAwaits`).
    public func takeSlowRedo() -> SlowChange? {
        guard canRedo, redoAwaits == nil, let entry = redoEntries.last else { return nil }
        var several = passedOver > 0 || entry.isBatch || entry.isRename || !entry.companions.isEmpty, copies = false
        if !several {
            switch entry.change {
            case .trashed(let original, _): several = Self.hasSidecar(original)
            case .moved(let from, let to):
                several = Self.hasSidecar(from)
                copies = !several && Self.crossesVolumes(from, to.deletingLastPathComponent())
            case .copied, .turned, .created: copies = true
            case .tagged, .sidecar, .renamed, .batch: break
            }
        }
        guard several || copies else { return nil }
        redoEntries.removeLast()
        let slow = slow(entry, undo: false, elsewhere: true, changesFolder: several && !entry.isTagsAlone)
        undoEntries.append(Entry(holding: slow.place))
        return slow
    }

    /// What `perform(_:)` did, for `finish(_:with:)`.
    public struct SlowResult: Sendable {
        /// The entry for the other stack, with the identity of the item that its next undo or redo acts on,
        /// read off the main thread too (a lookup on a card or a share can take milliseconds). A batch's holds the files
        /// it did.
        fileprivate let result: Result<Entry, Error>
        /// A batch's files that failed in a way that may pass (a read-only folder, a full disk), the companions whose disk
        /// went after an undo had put their photo back, and the sidecars that did not follow the marks of their photo: they stay
        /// on their stack, for another try.
        fileprivate var kept: [Entry] = []
        /// A batch's: why each file it did not do failed (`IMG_0042.jpg is no longer in the Trash`), in its order.
        /// Also, for one change or a batch, why each companion (#107) that could not follow its photo failed.
        public private(set) var failures: [String] = []
        /// A batch's trashed or moved files that are in their own folders as it ends, as named there: those its undo put
        /// back, and those its redo left where they were (a few may be gone). The rest of each batch is elsewhere.
        public private(set) var inPlace: [URL] = []
        /// The files it renamed (#125), companions included, old URL to new.
        public private(set) var renames: [URL: URL] = [:]
        /// The photos a rename split (`Split`): the files of each that kept the name they got.
        fileprivate var stuck: [Entry] = []
        fileprivate var files = NewFiles()
        /// The files it gave back as new ones, copied from another disk: they are what each was (`OwnVersions`).
        public var newVersions: [(was: FileStamp, now: FileStamp)] { files.versions }
        /// A rename's: what else there is to say, as `Batch.notes`.
        public private(set) var notes: [String] = []
        fileprivate var isUndo = true

        /// Note what the renames `done`, and the files that are `stuck`, changed.
        fileprivate mutating func noteRenames(_ done: [Entry], stuck: [Entry] = [], in folders: StemIndex, listing: Bool) {
            guard !stuck.isEmpty || done.contains(where: \.isRename) else { return }
            for entry in done { entry.addRenames(back: isUndo, to: &renames) }
            for entry in stuck { entry.addRenames(back: false, to: &renames) }
            self.stuck = stuck
            notes = FileOperations.notes(on: done, back: isUndo, in: folders, listing: listing)
        }

        /// The photos it renamed (not their companions), as `Batch.photos`. Read where it ran.
        public var photos: [(from: URL, to: URL)] {
            guard case .success(let entry) = result else { return stuck.compactMap { $0.renamed(back: false) } }
            return (entry.isBatch ? entry.parts : [entry]).compactMap { $0.renamed(back: isUndo) }
                + stuck.compactMap { $0.renamed(back: false) }
        }

        /// Of a saved rotation (#126): what became of its photo.
        public var turned: Turned? { (try? result.get())?.turned(back: isUndo) }

        /// An undo's of one change (not a batch's): the companions (#107) it put back next to the photo, by name, for the
        /// photo's entry until the folder is listed again.
        public var companionsBack: [String] {
            guard case .success(let entry) = result, !entry.isBatch, let photo = ownPlace(entry.change) else {
                return []
            }
            let folder = photo.deletingLastPathComponent().standardizedFileURL.path
            return entry.companions.compactMap { companion in
                guard let url = ownPlace(companion.change),
                      url.deletingLastPathComponent().standardizedFileURL.path == folder else { return nil }
                return url.lastPathComponent
            }
        }
    }

    /// The file work of a taken undo or redo. Thread-safe: it touches no stack. A batch's files go one after another (in
    /// reverse for an undo), each with the checks of its own change; `progress` gets the number done after each one. `stop`
    /// is asked before each file of a batch: true ends it there, and the rest stays on its stack. Each photo's renames go
    /// through `guarding`, and so do its marks when they have a sidecar.
    public static func perform(_ slow: SlowChange, stop: () -> Bool = { false }, guarding: RenameGuard = { $0 { _, _ in } },
                               progress: (Int) -> Void = { _ in }) -> SlowResult {
        var work = Work(slow)
        work.folders.makeComing = {
            var renames: [URL: URL] = [:]
            slow.entry.addRenames(back: slow.isUndo, to: &renames)
            return Dictionary(renames.map { ($0.value.path, $0.key) }, uniquingKeysWith: { first, _ in first })
        }
        let missing = work.disks?.missing() ?? [:]
        func attempt(_ entry: Entry) -> Result<Entry, Error> {
            if let away = work.away(entry, missing) { return .failure(away) }
            let told = work.failures.count
            var result: Result<Entry, Error> = .failure(Failure("Not renamed"))
            if entry.isRename {
                guarding { report in
                    result = Result {
                        try renamedAgain(entry, back: slow.isUndo, in: work.folders, failures: &work.failures, report)
                    }
                }
            } else if entry.isTagged, !entry.companions.isEmpty {
                guarding { _ in result = Result { slow.isUndo ? try undone(entry, &work) : try redone(entry, &work) } }
            } else {
                result = Result { slow.isUndo ? try undone(entry, &work) : try redone(entry, &work) }
            }
            guard case .failure(let error) = result else { return slow.isUndo ? result.map { work.linked($0, of: entry) } : result }
            work.failures.removeSubrange(told...)  // its companions are as they were too
            return work.away(entry, after: error).map { .failure($0) } ?? result
        }
        guard slow.entry.isBatch else {
            let result = attempt(slow.entry)
            var done = SlowResult(result: result, kept: work.rest.map { [$0] } ?? [], failures: work.failures, files: work.files,
                                  isUndo: slow.isUndo)
            switch result {
            case .success(let entry): done.noteRenames([entry], in: work.folders, listing: false)
            case .failure(let error):
                done.noteRenames([], stuck: (error as? Split).map { [$0.entry] } ?? [], in: work.folders, listing: false)
            }
            return done
        }
        var done: [Entry] = [], kept: [Entry] = [], inPlace: [URL] = []
        done.reserveCapacity(slow.entry.parts.count)
        var splits: [Split] = []  // told first
        let parts = slow.isUndo ? Array(slow.entry.parts.reversed()) : slow.entry.parts
        for (i, part) in parts.enumerated() {
            if stop() {
                kept += parts[i...]
                if !slow.isUndo { inPlace += parts[i...].compactMap { ownPlace($0.change) } }
                break
            }
            defer { progress(i + 1) }
            do {
                let entry = try attempt(part).get()
                done.append(entry)
                if let rest = work.rest {
                    kept.append(rest)
                    work.rest = nil
                }
                // Put back: the redo's change names where.
                if slow.isUndo, let url = ownPlace(entry.change) { inPlace.append(url) }
            } catch {
                if let split = error as? Split { splits.append(split) } else { work.failures.append("\(error)") }
                // Left where it was, for a redo.
                if !slow.isUndo, let url = ownPlace(part.change) { inPlace.append(url) }
                // Gone, or replaced or edited since: dropped, as one change would be.
                if let failure = error as? Failure, failure.permanent { continue }
                kept.append(part)
            }
        }
        if slow.isUndo {
            done.reverse()
            kept.reverse()
            work.failures.reverse()
            inPlace.reverse()
        }
        var result = SlowResult(result: .success(Entry(batch: done)), kept: kept, failures: splits.map(\.message) + work.failures,
                                inPlace: inPlace, files: work.files, isUndo: slow.isUndo)
        result.noteRenames(done, stuck: splits.map(\.entry), in: work.folders, listing: true)
        return result
    }

    /// Where the file of a trash or a move is when that change is not in effect: its own folder.
    private static func ownPlace(_ change: Change) -> URL? {
        switch change {
        case .trashed(let original, _): return original
        case .moved(let from, _), .renamed(let from, _): return from
        case .copied, .tagged, .sidecar, .turned, .created, .batch: return nil
        }
    }

    /// Settle a taken undo or redo as `undo()` and `redo()` do, on the owning thread. Changes recorded while
    /// it ran stay above it on the undo stack. A batch never throws: the files it did go on the other stack as one
    /// batch (returned), those that may pass later back on their own, and `SlowResult.failures` says why each other
    /// one failed.
    @discardableResult
    public func finish(_ slow: SlowChange, with done: SlowResult) throws -> Change {
        guard !keeps(slow.place) else {
            ended.append { _ = try? $0.finish(slow, with: done) }
            return try done.result.get().change
        }
        leave(slow.place)
        follow(done.renames, since: slow.since)
        follow(done.files)
        // On top of what failed: the next undo puts the photos it split together again.
        defer {
            for entry in Self.rejoining(done.stuck, on: slow.entry.disks) { insert(entry, at: slow.place) }
        }
        guard slow.entry.isBatch, case .success(let entry) = done.result else {
            let change = try settle(slow, done.result)
            for rest in done.kept { place(rest, of: slow, done: false) }
            return change
        }
        if !entry.parts.isEmpty, let own = joining(entry, of: slow.entry) { place(own, of: slow, done: true) }
        if !done.kept.isEmpty { place(Entry(batch: done.kept), of: slow, done: false) }
        return entry.change
    }

    /// Move `item` to the Trash without recording it (thread-safe).
    private static func performTrash(_ item: Item) throws -> Entry {
        let trashed: URL
        if let folder = trashFolder {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                guard case .moved(let place) = try place(item, as: item.name, in: folder, StemIndex(), mode: .move) else {
                    throw Failure("The Trash did not return a location")
                }
                trashed = place.url
                afterTrashing?(item.url)
            } catch let failure as PlaceFailure {
                throw Failure("Cannot move \(item.name) to the Trash: \(failure.reason)")
            }
        } else {
            do {
                trashed = try trashItem(item)
            } catch let failure as Failure {
                throw failure
            } catch {
                // One that has none never takes it: an undo of an export (#127) is given up.
                throw Failure("Cannot move \(item.name) to the Trash: \(reason(error))", permanent: hasNoTrash(error))
            }
        }
        let change = Change.trashed(original: item.url, trashed: trashed)
        return Entry(change: change, stamp: stamp(undoing: change), name: item.name)
    }

    /// Move `item` to the Trash and return where it is there: the directory entry itself, so that a symbolic link goes and its
    /// target stays. The Trash keeps the letters of the name.
    private static func trashItem(_ item: Item) throws -> URL {
        var trashed: NSURL?
        do {
            if let trashRefusal { throw trashRefusal }
            try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashed)
        } catch {
            // A FAT card moves an item only by the form it was made or first looked up by, and the Trash is asked by URL: what
            // another app made composed there (`é` in one piece) takes the form of a URL first (#236).
            let spelled = Item(item.url.lastPathComponent, in: item.url.deletingLastPathComponent())
            guard (error as NSError).code == NSFileNoSuchFileError, !spelled.name.utf8.elementsEqual(item.name.utf8),
                  Darwin.rename(item.path, spelled.path) == 0 else { return try renameIntoTrash(item, after: error) }
            do {
                try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashed)
            } catch {
                Darwin.rename(spelled.path, item.path)
                throw error
            }
        }
        guard let trashed else { throw Failure("The Trash did not return a location") }
        return trashed as URL
    }

    /// On some mounts of an exFAT or FAT32 card macOS refuses to trash any file (this one error) for as long as the card stays
    /// in, though it has made the card's Trash and a rename into it works (#259): do that, under a free name. `error` stands when
    /// it is another one, when the file cannot be renamed (a locked one gets the same error there), and when the Trash or the
    /// folder it is in is a link: a card is not to say where its photos go. (A rename never leaves the volume.)
    private static func renameIntoTrash(_ item: Item, after error: Error) throws -> URL {
        func isFolder(_ url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
        }
        let refusal = error as NSError, cause = refusal.userInfo[NSUnderlyingErrorKey] as? NSError
        guard refusal.domain == NSCocoaErrorDomain, refusal.code == NSFileWriteUnknownError,
              cause?.domain == NSOSStatusErrorDomain, cause?.code == ioErr,
              let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: item.url, create: false),
              isFolder(trash), isFolder(trash.deletingLastPathComponent()),
              let there = try? give(item.name, in: trash, StemIndex(), to: item.path, reachable: !isOutOfReach(item)) else { throw error }
        return there.url
    }

    /// Move or copy into `folder` without recording it (thread-safe; `record(_:)` it on the owning thread).
    /// Never replaces an existing item (a taken name becomes "name 2.ext"), never follows a symbolic link
    /// (a link is moved or copied as a link), and a move to another volume removes the original only
    /// once the copy is complete, putting things back as they were when it cannot.
    ///
    /// A move to another volume removes the original only if it is still the file that was copied. When
    /// another app replaced it meanwhile (saved a new version over it) or it was renamed or removed, the
    /// result is `.copied`: the copy holds the version that was copied and the original is left as it is.
    /// When it was edited in place, the copy may be torn: it is removed again, and the move fails.
    public static func transfer(_ url: URL, toFolder folder: URL, copy: Bool) throws -> Change {
        try transfer(url, toFolder: folder, mode: copy ? .copy : .move)
    }

    enum Mode {
        case move, copy
        /// A move done as copy-then-delete, as across volumes (tests force it on one volume).
        case moveByCopying
    }

    static func transfer(_ url: URL, toFolder folder: URL, mode: Mode) throws -> Change {
        try transfer(requireItem(url), toFolder: folder, mode: mode, in: StemIndex()).change
    }

    /// `name`: the name to give it there (a companion that follows its photo's new name, #107); its own by default.
    /// `opened`: the item as it was opened before (`copyWhole`). `typed`: a folder that is made has its letters; the change names
    /// the folder by its usual URL.
    private static func transfer(_ item: Item, toFolder typed: URL, mode: Mode, as newName: String? = nil,
                                 opened: Opened? = nil, in folders: StemIndex) throws -> Entry {
        let copy = mode == .copy
        let verb = copy ? "copy" : "move"
        let folder = typed.standardizedFileURL
        if !copy, isSameDirectory(folder, item.url.deletingLastPathComponent()) {
            throw Failure("\(item.name) is already in \(folder.lastPathComponent)")
        }
        do {
            try makeFolder(folder, as: typed)
        } catch {
            throw Failure("Cannot \(verb) \(item.name): cannot create the folder \(folder.lastPathComponent) (\(reason(error)))")
        }
        let was = Stamp(item.path)
        do {
            let own = folders.name(of: item)
            switch try place(item, as: newName ?? own, in: folder, folders, mode: mode, opened: opened) {
            case .moved(let there):
                return Entry(change: .moved(from: item.url, to: there.url), stamp: Stamp(there.path), was: was, name: own)
            case .copied(let there):
                return Entry(change: .copied(from: item.url, to: there.url), stamp: Stamp(there.path), was: was, name: own)
            }
        } catch let failure as PlaceFailure {
            // Gone since it was looked up: another app took it, or another action.
            if failure.code == ENOENT { _ = try requireItem(item.url) }
            throw Failure("Cannot \(verb) \(item.name): \(failure.reason)", permanent: failure.changed && !copy)
        }
    }

    // MARK: A photo's rotation (#126)

    /// What became of a photo whose file was turned.
    public struct Turned: Equatable, Sendable {
        public let url: URL
        /// How it is turned now, seen from how it was.
        public let by: CGImagePropertyOrientation
        /// Its version before, and the one that has its new orientation.
        public let was, now: FileStamp
    }

    /// Turn the JPEG at `url` by `turn` as it is shown, by what its header says: no pixel is decoded, and nothing else of it
    /// changes (`rewrite`). Its RAW and sidecars stay as they are. Thread-safe, not recorded. Throws when it is not the `shown`
    /// version any more, is no JPEG or cannot be written, and leaves it as it is.
    public static func turn(_ url: URL, by turn: CGImagePropertyOrientation, shown: FileStamp?) throws -> Grouped {
        var made: [ByteEdit] = []
        let (was, now) = try rewrite(url) { file, now in
            guard shown == nil || shown == FileStamp(now) else { throw changed }
            made = try JPEGOrientation.edits(turning: JPEGOrientation.header { read(file, count: $0, at: 0) }, by: turn)
            return made
        }
        return Grouped(entry: Entry(change: .turned(url, by: turn, edits: made), stamp: now, was: was), failures: [])
    }

    /// `edits` take back the change of `entry` (`back`), or make it again: byte for byte, with the date that the file had then.
    private static func turned(_ entry: Entry, _ url: URL, _ edits: [ByteEdit], back: Bool, _ work: inout Work) throws -> Entry {
        let (was, now) = try rewrite(url, date: entry.was, takesBack: back) { _, now in
            guard now == entry.stamp else {
                throw Failure("\(url.lastPathComponent) was replaced or edited since its rotation was "
                              + "\(back ? "saved" : "taken back"): left as it is", permanent: true)
            }
            return edits
        }
        // Written anew, it is another file to the changes before this one.
        work.files.add(entry.was, now)
        return Entry(change: entry.change, stamp: now, was: was)
    }

    // MARK: An export (#127)

    /// Make one new file in `folder` (created if missing) from the photo at `url`: `make` gives its name and its bytes, once the
    /// folder is known to take a file. Thread-safe, not recorded. Nothing is ever replaced: a name that is taken gets a number,
    /// and so does one that would make a shot of the export and another photo's RAW or sidecar there (`freeExportName`). Throws,
    /// and leaves nothing there, nor the folders that it made, when it cannot be made, or when the folder holds that very file
    /// already.
    public static func export(_ url: URL, toFolder folder: URL, make: () throws -> (name: String, data: Data)) throws -> Grouped {
        do {
            return Grouped(entry: try exported(url, toFolder: folder, in: StemIndex(), make: make).entry, failures: [])
        } catch let there as ThereAlready {
            throw Failure("\(there.name) is in \(folder.standardizedFileURL.lastPathComponent) already")
        }
    }

    /// `export` each of `urls` into its folder (`folder(url)`), one after another: `make(i)` gives the name and the bytes of the
    /// `i`-th. The exports made before it are files of the folder as any other: of two photos of one name, from two folders, the
    /// second gets a number. One whose folder holds that very file already is counted (`alreadyThere`), one that fails named, and
    /// the others go on, but not on a full disk: then the rest counts as `stopped`. Each folder is listed once, unless `folders`
    /// has it: the names that were there then stay taken. Not recorded: `record(_:)` its `batch` on the owning thread. Off the
    /// main thread; `stop` and `progress` as `copyAll` has them.
    public static func exportAll(_ urls: [URL], toFolder folder: (URL) -> URL, in folders: StemIndex = StemIndex(),
                                 stop: () -> Bool = { false }, progress: (Int) -> Void = { _ in },
                                 make: (Int) throws -> (name: String, data: Data)) -> BatchCopy {
        var result = BatchCopy()
        for (i, url) in urls.enumerated() {
            if stop() {
                result.stopped = urls.count - i
                break
            }
            defer { progress(i + 1) }
            do {
                let (entry, other) = try exported(url, toFolder: folder(url), in: folders) { try make(i) }
                result.batch.append(entry)
                result.bytes += entry.stamp?.size ?? 0
                if let other {
                    result.renamed += 1
                    result.firstRenamed = result.firstRenamed ?? other
                } else {
                    result.copied += 1
                }
            } catch is ThereAlready {
                result.alreadyThere += 1
            } catch {
                result.failures.append("\(error)")
                result.failed.append(url.lastPathComponent)
                guard let code = (error as? NotExported)?.code, code == ENOSPC || code == EDQUOT else { continue }
                result.stopped = urls.count - i - 1
                break
            }
        }
        result.batch.finish()
        return result
    }

    /// The new file of `export`, and its name if that is another one than `make` gave it. Throws `ThereAlready` or why there is
    /// none.
    private static func exported(_ url: URL, toFolder typed: URL, in folders: StemIndex,
                                 make: () throws -> (name: String, data: Data)) throws -> (entry: Entry, other: String?) {
        beforeExporting?(url)
        let photo = try requireItem(url), folder = typed.standardizedFileURL
        let temporary = Item(".peekaboo-\(UUID().uuidString).tmp", in: folder)
        var made = missing(folder)
        defer { _ = made.first { rmdir($0) != 0 && errno != ENOENT } }  // up to one that something else is in by now
        do {
            try makeFolder(folder, as: typed)
        } catch {
            throw NotExported(photo, "cannot create the folder \(folder.lastPathComponent) (\(reason(error)))", code(of: error))
        }
        do {
            let file = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            guard file >= 0 else { throw PlaceFailure(errno) }
            var isLeft = true
            defer { if isLeft { discard(temporary, folders) } }
            let export = Result { try make() }.flatMap { export in
                write(export.data, to: file, at: 0) ? .success(export) : .failure(PlaceFailure(errno))
            }
            guard close(file) == 0 else { throw PlaceFailure(errno) }
            let (name, data) = try export.get()
            let free = try freeExportName(name, in: folder, folders, data)
            let there = try give(free, in: folder, folders, to: temporary.path, reachable: true)
            (isLeft, made) = (false, [])
            return (Entry(change: .created(there.url, trashed: nil), stamp: Stamp(there.path), name: there.name),
                    there.name == name ? nil : there.name)
        } catch let there as ThereAlready {
            throw there
        } catch let failure as PlaceFailure {
            throw NotExported(photo, failure.reason, failure.code)
        } catch {
            let code = code(of: error)
            throw NotExported(photo, code == nil ? "\(error)" : reason(error), code)
        }
    }

    private struct ThereAlready: Error {
        let name: String
    }

    private struct NotExported: Error, CustomStringConvertible {
        /// `Cannot export IMG_0042.CR3: No space left on device`.
        let description: String
        /// The system's error number, if it is one of its errors.
        let code: Int32?

        init(_ photo: Item, _ why: String, _ code: Int32?) {
            (description, self.code) = ("Cannot export \(photo.name): \(why)", code)
        }
    }

    /// `name`, or the first "stem 2.ext", "stem 3.ext", … of `folder` that is free and whose stem no RAW and no sidecar there has:
    /// the listing would take the export for that RAW's JPEG (#107), hide the RAW behind it and trash them together. Free: no file
    /// has it, nor had when `folders` listed the folder: an undo may bring back one that was trashed or moved since. Throws
    /// `ThereAlready` when one of those taken holds `data`.
    private static func freeExportName(_ name: String, in folder: URL, _ folders: StemIndex, _ data: Data? = nil) throws -> String {
        var n = 1
        while true {
            let target = folders.item(numbered(name, n), in: folder)
            if itemExists(target.path) {
                if let data, holds(target, data) { throw ThereAlready(name: target.name) }
            } else if try !folders.files(ofStem: stem(target.name), in: folder).contains(where: { takes(target.name, $0) }) {
                return target.name
            }
            n += 1
        }
    }

    /// No export gets `name` beside `file`, which has its stem.
    private static func takes(_ name: String, _ file: ImageFile) -> Bool {
        file.isRAW || isSidecar(file.name) || folded(file.name) == folded(name)
    }

    /// `name` as `freeExportName` has it in a folder with nothing but `photo` and its companions: known without a look at the disk.
    public static func exportName(_ name: String, beside photo: ImageFile) -> String {
        let nowhere = URL(fileURLWithPath: "/")  // only names are compared
        let files = StemIndex.stems(([photo.name] + photo.companions).map {
            ImageFile(url: nowhere, name: $0, byteSize: 0, modified: 0, fileID: 0)
        })
        var n = 1
        while let there = files[folded(stem(numbered(name, n)))], there.contains(where: { takes(numbered(name, n), $0) }) { n += 1 }
        return numbered(name, n)
    }

    /// The file `item` holds `data` and nothing else.
    private static func holds(_ item: Item, _ data: Data) -> Bool {
        let file = open(item.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var st = stat()
        guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size == data.count else { return false }
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 1 << 20).allSatisfy { start in
                let count = min(bytes.count - start, 1 << 20)
                guard let part = read(file, count: count, at: start), part.count == count else { return false }
                return memcmp(part, bytes.baseAddress! + start, count) == 0
            }
        }
    }

    // MARK: A photo and its companions

    /// What a trash, a move or a copy did to a photo and to its companions (#107: the RAW of a RAW+JPEG pair, the `.xmp`
    /// sidecars), made off the owning thread: `record(_:)` it there, as one change that one undo puts back whole.
    public struct Grouped: Sendable {
        fileprivate let entry: Entry
        /// What was done to the photo itself.
        public var change: Change { entry.change }
        /// Why each companion could not follow, e.g. `Cannot move IMG_0042.CR3 to the Trash: …`; also what else there is to
        /// say of a rename (`Batch.notes`).
        public let failures: [String]
        /// A copy's: the companions it was asked to take along and is without, by name (`failures` says why).
        public fileprivate(set) var left: [String] = []
        /// A saved rotation's (#126).
        public var turned: Turned? { entry.turned(back: false) }
        /// The size in bytes of the file it left, which an undo goes by.
        public var byteSize: Int64? { entry.stamp?.size }
        /// A rename (#125) that failed halfway and could not be taken back whole (`failures` says so): its change is of the
        /// files that kept the new name, and its undo puts them back with the rest of the photo.
        public var isSplit: Bool { entry.rejoins }
        /// A rename's (#125): the files renamed, companions included, old URL to new, and the companions' old names.
        public var renames: [URL: URL] {
            var renames: [URL: URL] = [:]
            entry.addRenames(back: false, to: &renames)
            return renames
        }
        public var renamedCompanions: [String] {
            entry.companions.compactMap { if case .renamed(let from, _) = $0.change { return from.lastPathComponent } else { return nil } }
        }
    }

    /// Move `url` to the Trash, then its `companions` (thread-safe, not recorded). Only ever the Trash: no companion is
    /// deleted. Throws when the photo itself cannot go, leaving the companions as they are.
    public static func trash(_ url: URL, companions: [URL]) throws -> Grouped {
        let photo = try requireItem(url)
        var failures: [String] = []
        let (companions, _) = present(companions)
        let entry = grouped(try performTrash(photo), of: photo, companions: companions, in: StemIndex(), on: nil, failures: &failures) {
            companion, _ in
            try performTrash(companion)
        }
        return Grouped(entry: entry, failures: failures)
    }

    /// Move or copy `url` into `folder`, then its `companions` (thread-safe, not recorded), each with the rules of
    /// `transfer`, under one name stem that is free there for all of them (`freeName`): a companion takes the name the
    /// photo got (`IMG_0042 2.JPG` takes `IMG_0042 2.CR3` along). Throws when the photo itself cannot go, leaving the
    /// companions as they are.
    public static func transfer(_ url: URL, companions: [URL], toFolder folder: URL, copy: Bool,
                                in folders: StemIndex = StemIndex()) throws -> Grouped {
        let photo = try requireItem(url)
        if copy { return try copyWhole(photo, companions: companions, toFolder: folder, in: folders) }
        let (companions, gone) = present(companions)
        let name = freeName(for: folders.name(of: photo), companions: companions.map(folders.name), in: folder, folders)
        let done = try transfer(photo, toFolder: folder, mode: .move, as: name, in: folders)
        var failures = gone
        let entry = grouped(done, of: photo, companions: companions, in: folders, on: nil, failures: &failures) { companion, name in
            try transfer(companion, toFolder: folder, mode: .move, as: name, in: folders)
        }
        return Grouped(entry: entry, failures: failures)
    }

    /// Copy `photo` into `folder` with its `companions`, all of them opened before the first is copied (#218): seconds may
    /// pass before the RAW's turn on a card, and a Trash, a move or a rename of the photo meanwhile takes none of them
    /// away. A companion whose copy is there already, under the name this one would get, is not copied again; which ones, only
    /// a look at the photo's own files can tell, so that comes first too.
    private static func copyWhole(_ photo: Item, companions: [URL], toFolder folder: URL, in folders: StemIndex,
                                  on disks: Disks? = nil) throws -> Grouped {
        var left = companions.map(\.lastPathComponent)
        let (companions, gone) = present(companions)
        let opened = Dictionary(([photo] + companions).map { ($0.name, Opened($0)) }, uniquingKeysWith: { first, _ in first })
        let name = freeName(for: folders.name(of: photo), companions: companions.map(folders.name), in: folder, folders) {
            isCopy(of: companions[$0], at: $1)
        }
        let held = Set(companions.compactMap { companion in
            let target = folders.item(follow(companion.name, photo.name, to: name ?? photo.name), in: folder)
            return isCopy(of: companion, at: target) ? target.path : nil
        })
        let done = try transfer(photo, toFolder: folder, mode: .copy, as: name, opened: opened[photo.name], in: folders)
        var failures = gone
        let entry = grouped(done, of: photo, companions: companions, in: folders, on: disks, failures: &failures) { companion, name in
            let target = Item(name, in: folder).path
            let done = held.contains(target) && itemExists(target) ? nil
                : try transfer(companion, toFolder: folder, mode: .copy, as: name, opened: opened[companion.name], in: folders)
            left.removeAll { $0 == companion.url.lastPathComponent }
            return done
        }
        return Grouped(entry: entry, failures: failures, left: left)
    }

    /// Push a photo's change with its companions' onto the undo stack, as one change. `place`: as a batch's.
    public func record(_ grouped: Grouped, at place: Place? = nil) {
        record([grouped.entry], renamed: grouped.renames, at: place)
    }

    /// Those of `companions` that are there, and what to say of the others: nothing for the Trash, where they were going.
    private static func present(_ companions: [URL]) -> (there: [Item], gone: [String]) {
        var gone: [String] = []
        let there = companions.compactMap { url in
            let item = Item(url)
            if item == nil { gone.append("\(url.lastPathComponent) is no longer there") }
            return item
        }
        return (there, gone)
    }

    /// `done`, the entry of what was done to `photo`, with what `work` then did to each of `companions`, under the name it
    /// follows (the photo's new stem, when the change gave it another name). A companion that fails stays where it is:
    /// `failures` says why. `work` returns nil to leave one as it is. `disks`: where the batch notes its disks, if it is one's.
    private static func grouped(_ done: Entry, of photo: Item, companions: [Item], in folders: StemIndex, on disks: Disks?,
                                failures: inout [String], _ work: (_ companion: Item, _ name: String) throws -> Entry?) -> Entry {
        var entry = done
        switch done.change {
        case .moved(_, let to):
            let folder = to.deletingLastPathComponent()
            let names = companions.map { folders.spelled(follow($0.name, photo.name, to: to.lastPathComponent), in: folder) }
            entry.beside = sidecars(beside: [to.lastPathComponent] + names, in: folder)
        case .copied:
            let own = Set(companions.map(\.name))
            entry.beside = sidecars(beside: [photo.name] + own, in: photo.url.deletingLastPathComponent()).filter { !own.contains($0.key) }
        default: break
        }
        guard !companions.isEmpty else { return entry }
        if disks == nil { entry.disks = Disks() }
        (disks ?? entry.disks)?.note(done.places(undo: false))  // the card can be out once they are done
        var name = photo.name
        switch done.change {
        case .moved(_, let to), .copied(_, let to): name = storedName(of: to) ?? to.lastPathComponent
        default: break
        }
        for companion in companions {
            do {
                let name = follow(folders.name(of: companion), photo.name, to: name)
                if let done = try work(companion, name) { entry.companions.append(done) }
            } catch {
                failures.append("\(error)")
            }
        }
        return entry
    }

    /// The name of the companion `name` when its photo `photo` is called `new`: the photo's new stem and the rest as it is; its
    /// own when the photo keeps its stem, or when it does not have it.
    private static func follow(_ name: String, _ photo: String, to new: String) -> String {
        let old = stem(photo), new = stem(new)
        return new != old && name.hasPrefix(old) ? new + name.dropFirst(old.count) : name
    }

    /// The name to give a photo in `folder` so that it and each of its `companions`, under the name that follows the
    /// photo's, are free there (#107): `photo`, its own, else "stem 2.ext", "stem 3.ext", …; nil without companions (the photo's
    /// own rules). The photo's name alone being free is not enough: its RAW would become "IMG_0001 2.CR3" beside another
    /// shot's "IMG_0001.CR3", which the listing would pair with the photo. `ignoring`: what has the name of the companion at
    /// this index counts for none (its copy, which `copyWhole` does not make again). A few `lstat`s, off the main thread;
    /// `place` still never replaces anything, should a name be taken meanwhile.
    private static func freeName(for photo: String, companions: [String], in folder: URL, _ folders: StemIndex,
                                 ignoring: (_ companion: Int, _ target: Item) -> Bool = { _, _ in false }) -> String? {
        guard !companions.isEmpty else { return nil }
        let folder = folder.standardizedFileURL, stem = Self.stem(photo)
        let followers = companions.indices.filter { companions[$0].hasPrefix(stem) }
        var n = 1
        while true {
            let name = numbered(photo, n)
            n += 1
            guard !itemExists(folders.item(name, in: folder).path) else { continue }
            let free = followers.allSatisfy { i in
                let target = folders.item(follow(companions[i], photo, to: name), in: folder)
                return !itemExists(target.path) || ignoring(i, target)
            }
            if free { return name }
        }
    }

    /// The item at `target` is a copy of `item` (`copyMatch`, as `holdsCopy` decides).
    private static func isCopy(of item: Item, at target: Item) -> Bool {
        var source = stat(), st = stat()
        guard lstat(item.path, &source) == 0, lstat(target.path, &st) == 0 else { return false }
        switch copyMatch(source: source, candidate: st) {
        case .same: return true
        case .likely: return sameSamples(item, target, size: Int(source.st_size))
        case .different: return false
        }
    }

    /// `name` without its extension.
    private static func stem(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    // MARK: Renaming (#125)

    /// A photo to rename: its new `name` (the extension it keeps included) and its `companions` (#107: a pair's RAW, the
    /// `.xmp` sidecars), which take the new stem along (`IMG_0042.CR3` → `Wedding-001.CR3`), with the sidecars it got since
    /// it was listed.
    public struct Rename: Equatable, Sendable {
        public let url: URL
        public let name: String
        public let companions: [URL]

        public init(url: URL, name: String, companions: [URL] = []) {
            self.url = url
            self.name = name
            self.companions = companions
        }
    }

    /// Runs the renames of one photo and its companions, `work`, which reports each file as soon as it has another name (and
    /// one that gets its old name back, the other way round): the app keeps the writes of its sidecars out meanwhile.
    public typealias RenameGuard = (_ work: (_ report: RenameReport) -> Void) -> Void
    /// A file has another name now: the URL it left, the one it got.
    public typealias RenameReport = (_ from: URL, _ to: URL) -> Void

    /// What one operation goes by in the folders of its files: how a name is spelled there (`spelled`) and, for renames, the
    /// images and `.xmp` sidecars the listing sees there (its visible files), as its first look at each folder found them (each
    /// is listed once, off the main thread), and the names it gave. The check of a batch and the batch share one. On one thread
    /// at a time.
    public final class StemIndex {
        /// By folder, then by name stem without letter case.
        private var folders: [String: [String: [ImageFile]]] = [:]
        /// The paths it renamed files to: a sidecar there is the photo's that got it, whatever its name says.
        fileprivate var given: Set<String> = []
        /// By the path a photo goes back to: the files (IDs) that the listing had with it there (`company`).
        fileprivate var company: [String: Set<UInt64>] = [:]
        /// An undo's or a redo's: the path that each file it renames gets, and where the file is until then. Made when first
        /// asked for.
        fileprivate lazy var coming = makeComing()
        fileprivate var makeComing: () -> [String: URL] = { [:] }
        /// The folders `isCard` was asked about.
        private var cards: [URL: Bool] = [:]
        /// A redo's: the names that the files of its photo had at first (`Entry.name`). One that was on a card since is in the
        /// letters of that now, and goes elsewhere in its own all the same.
        fileprivate var letters: [String] = []

        public init() {}

        /// The name of `item`, in the letters that it has for a change (`letters`, equal but for those).
        fileprivate func name(of item: Item) -> String { letters.first { $0 == item.name } ?? item.name }

        /// `name` as a file is to get it in `folder`, and to be looked for by it: as it is, but on an exFAT or FAT card as a file
        /// URL holds it (#236). Such a card stores both forms as one, and knows an item by the one that it was made or first
        /// looked up by until it is put in again: by another, exFAT deletes nothing and FAT renames nothing, and what other apps go
        /// by is a URL, or the list that macOS makes in its form. Only a name that is not ASCII asks for the volume, with one
        /// `statfs` for all of them in a folder.
        func spelled(_ name: String, in folder: URL) -> String {
            guard name.utf8.contains(where: { $0 >= 0x80 }), isCard(folder) else { return name }
            return folder.appendingPathComponent(name, isDirectory: false).lastPathComponent
        }

        /// `folder` is on an exFAT or FAT card. No for one that is not made yet, as nothing is there.
        fileprivate func isCard(_ folder: URL) -> Bool {
            if let known = cards[folder] { return known }
            var volume = statfs()
            guard statfs(folder.path, &volume) == 0 else { return false }
            let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let isCard = type == "exfat" || type == "msdos"
            cards[folder] = isCard
            return isCard
        }

        /// The item to look for, or to make, as `name` in `folder`.
        func item(_ name: String, in folder: URL) -> Item { Item(spelled(name, in: folder), in: folder) }

        /// The files in `folder` that belong to `stem`: its images, `<stem>.xmp`, and `<image>.xmp` of an image of it.
        /// Throws when the folder cannot be listed: then nothing says that a name is free.
        func files(ofStem stem: String, in folder: URL) throws -> [ImageFile] {
            let path = folder.path
            if folders[path] == nil {
                do {
                    folders[path] = Self.stems(try FolderScanner.listBulk(folder) ?? FolderScanner.listWithFileManager(folder))
                } catch {
                    throw Failure("Cannot list \(folder.lastPathComponent): \(FileOperations.reason(error))")
                }
            }
            return folders[path]?[FileOperations.folded(stem)] ?? []
        }

        /// List `folder` now, if it is there: what is asked of it later finds these files, beside those of a list made before.
        public func list(_ folder: URL) {
            let path = folder.standardizedFileURL.path, before = folders.removeValue(forKey: path)
            _ = try? files(ofStem: "", in: folder.standardizedFileURL)
            if let before { folders[path, default: [:]].merge(before) { $0 + $1 } }
        }

        /// Every file in `folder` that the listing could take together with one of the files `names`: those of its stem, and,
        /// for the sidecar `<image>.xmp`, those of an image's whole name.
        func files(around names: Set<String>, in folder: URL) throws -> [ImageFile] {
            var found: [String: ImageFile] = [:]
            for stem in Set(names.flatMap { [FileOperations.stem($0), $0] }) {
                for file in try files(ofStem: stem, in: folder) { found[file.name] = file }
            }
            return Array(found.values)
        }

        fileprivate static func stems(_ files: [ImageFile]) -> [String: [ImageFile]] {
            var stems = [String: [ImageFile]](minimumCapacity: files.count)
            func add(_ file: ImageFile, to stem: String) { stems[FileOperations.folded(stem), default: []].append(file) }
            for file in files {
                let stem = FileOperations.stem(file.name)
                if FolderScanner.isSupported(name: file.name) {
                    add(file, to: stem)
                } else if FileOperations.isSidecar(file.name) {
                    add(file, to: stem)
                    if FolderScanner.isSupported(name: stem) { add(file, to: FileOperations.stem(stem)) }
                }
            }
            return stems
        }
    }

    /// The other files of the photos that hold the files `own`, as the listing makes photos of the files `names` of a folder
    /// (`FolderScanner.images`); and the images that share the stem of a sidecar of `own`, when that makes it no one's. Whose
    /// sidecar one is, which file came beside a photo and which one stays: all go by this.
    private static func listed(with own: Set<String>, among names: Set<String>,
                               pairs: Bool = FolderScanner.pairsRawJPEG) -> Set<String> {
        guard !names.isSubset(of: own) else { return [] }
        let nowhere = URL(fileURLWithPath: "/")  // only names are compared
        let files = names.union(own).map { ImageFile(url: nowhere, name: $0, byteSize: 0, modified: 0, fileID: 0) }
        var others: Set<String> = [], left = own.filter(isSidecar)
        for photo in FolderScanner.images(files, pairs: pairs, order: .name) {
            let all = [photo.name] + photo.companions
            left.subtract(all)
            if !own.isDisjoint(with: all) { others.formUnion(all) }
        }
        for sidecar in left { others.formUnion(names.filter { !isSidecar($0) && stem($0) == stem(sidecar) }) }
        return others.subtracting(own)
    }

    /// `name` as volumes that ignore letter case compare names (`Straße` is `STRASSE` there, `ı` is not `i`).
    static func folded(_ name: String) -> String {
        name.utf8.allSatisfy { $0 < 0x80 } ? name.lowercased() : name.folding(options: .caseInsensitive, locale: nil)
    }

    private static func isSidecar(_ name: String) -> Bool { name.lowercased().hasSuffix(".xmp") }

    /// The stems under which the listing could take another shot's file together with `files` (a photo first, then its
    /// companions, by name): the photo's, and those its sidecars name (`W.CR3.xmp` is `W.CR3.jpg`'s before it is `W.CR3`'s).
    private static func sharedStems(_ files: [String]) -> [String] {
        let stem = Self.stem(files[0])
        return [stem] + files.dropFirst().filter(isSidecar).map(Self.stem).filter { $0 != stem }
    }

    /// The files that take the new stem when the photo at `url` is renamed to `name`, the photo first, each with its new
    /// name: `companions` that are there, and the sidecars on disk now that `companions` do not list (a rating written
    /// since) and the listing gives to one of its images (`listed`: the RAW of the stem, else its one image). A few lookups;
    /// each file goes by the name it has on disk, whose stem must be the one looked up, to the letter: a volume that ignores
    /// letter case finds another shot's `img_1.xmp` for `IMG_1.xmp` too.
    private static func group(_ url: URL, to name: String, companions: [URL], in folders: StemIndex) throws -> [(file: Item, name: String)] {
        let folder = url.deletingLastPathComponent()
        let photo = Item(url, name: letters(of: url))
        let stem = Self.stem(photo.name)
        var files = [photo]
        func take(_ file: URL) {
            guard let found = storedName(of: file), Self.stem(found) == Self.stem(file.lastPathComponent),
                  !files.contains(where: { $0.name == found }) else { return }
            let file = Item(found, in: folder)
            if !folders.given.contains(file.url.path) { files.append(file) }
        }
        for companion in companions where companion.lastPathComponent.hasPrefix(stem) { take(companion) }
        for sidecar in try sidecars(of: Set(files.map(\.name).filter { !isSidecar($0) }), in: folder, folders) {
            take(folder.appendingPathComponent(sidecar, isDirectory: false))
        }
        return inOrder(files.map { ($0, $0 == photo ? name : follow($0.name, photo.name, to: name)) })
    }

    /// The sidecars on disk now that the listing gives to one of `images`, a photo's (`listed`), by name.
    private static func sidecars(of images: Set<String>, in folder: URL, _ folders: StemIndex) throws -> [String] {
        let around = Set(try folders.files(around: images, in: folder).map(\.name))
        // `.xmp` as looked up now, and as the index has it, for a volume that tells `.XMP` from it.
        let sidecars = Set(images.flatMap { [stem($0), $0] }.map { $0 + ".xmp" }).union(around.filter(isSidecar))
            .filter { isFile(folder.appendingPathComponent($0, isDirectory: false)) }
        return listed(with: images, among: around.filter { !isSidecar($0) }.union(sidecars), pairs: false).filter(isSidecar).sorted()
    }

    /// The `files` of a photo in the order in which each finds its new name free, though another of them has it now: `a.CR3`
    /// with the extension typed into its name is `a.CR3.CR3`, and its rating `a.CR3.xmp` where `a.CR3.CR3.xmp` goes back to.
    /// To a longer stem the longest names go first, else the shortest. The photo itself stays the first.
    private static func inOrder(_ files: [(file: Item, name: String)]) -> [(file: Item, name: String)] {
        let longer = files[0].name.count > files[0].file.name.count
        return [files[0]] + files.dropFirst().sorted {
            longer ? $0.name.count > $1.name.count : $0.name.count < $1.name.count
        }
    }

    /// `name` is another item's: not in another letter case the `file`'s own, nor that of one of its photo's `files`, which
    /// leaves it first (`inOrder`).
    private static func isTaken(_ name: String, for file: Item, of files: [(file: Item, name: String)], _ folders: StemIndex) -> Bool {
        let target = folders.item(name, in: file.url.deletingLastPathComponent())
        return itemExists(target.path) && !isOwnName(file, target) && !files.contains { folded($0.file.name) == folded(name) }
    }

    /// A regular file or a link to one is at `url`: what a listing shows.
    private static func isFile(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    /// The companions that `files`, the ones that go along, leave out: gone since they were listed.
    private static func gone(_ companions: [URL], from files: [(file: Item, name: String)]) -> [String] {
        guard !companions.isEmpty else { return [] }
        let there = Set(files.map { folded($0.file.name) })
        return companions.map(\.lastPathComponent).filter { !there.contains(folded($0)) }.map { "\($0) is no longer there" }
    }

    /// The first file in the way of a photo's new stem, with that stem (`sharedStems`: the listing could take it together with
    /// `files`, each with its new name); nil when there is none. Not the names its own files have and get (each of those is
    /// looked up); nor, when only the stem's letter case changes, the files that have it as it is. A new name is taken in any
    /// letter case, and by a sidecar without its image.
    private static func stranger(to files: [(file: Item, name: String)], in folders: StemIndex) throws -> (name: String, stem: String)? {
        let folder = files[0].file.url.deletingLastPathComponent()
        let old = stem(files[0].file.name), new = stem(files[0].name)
        guard new != old else { return nil }
        let own = Set(files.flatMap { [$0.file.name, $0.name] })
        let onlyCase = folded(new) == folded(old)
        for shared in sharedStems(files.map(\.name)) {
            for name in try folders.files(ofStem: shared, in: folder).map(\.name) where !own.contains(name) {
                let named = stem(name)  // a sidecar's: the image or the stem it is of
                if onlyCase, named == old || (isSidecar(name) && stem(named) == old) { continue }
                return (name, shared)
            }
        }
        return nil
    }

    /// Why `renames` cannot be made as planned, nil when they can. The name stem is what must be free, as the listing pairs
    /// files by it (#107): another shot's RAW or sidecar of that stem would become this photo's, and go to the Trash with
    /// it. So a stem that any other image or `.xmp` of the folder has is taken (nothing is ever renamed over an item, not
    /// even a photo of the same batch that would move on), and two photos may not get one stem unless they share one
    /// already. Names are compared without letter case, as the default APFS volume does, but stems that differ in it are two,
    /// as in the listing. `count`: how many photos collide; `message` names the first, e.g. `IMG_0042.jpg: 2024-08-20.jpg is
    /// taken`. Each folder listed once (`folders`, for the batch too) and some `lstat`s per file: off the main thread. Throws
    /// when a folder cannot be listed. `stop` is asked before each photo: true ends the check, of what the batch, asked the
    /// same, does not rename either.
    public static func renameConflict(_ renames: [Rename], in folders: StemIndex = StemIndex(),
                                      stop: () -> Bool = { false }) throws -> (message: String, count: Int)? {
        var first: String?
        var count = 0
        var stems: [String: (photo: String, stem: String, new: String)] = [:]
        stems.reserveCapacity(renames.count)
        for rename in renames {
            if stop() { break }
            let photo = rename.url.lastPathComponent
            guard photo != rename.name else { continue }
            let folder = rename.url.deletingLastPathComponent()
            let files = try group(rename.url, to: rename.name, companions: rename.companions, in: folders)
            let stem = Self.stem(photo)
            var reason = files.first { isTaken($0.name, for: $0.file, of: files, folders) }.map { "\($0.file.name): \($0.name) is taken" }
            // Another photo of the batch may get one of its stems only when the two share theirs now, or keep two that differ
            // in letter case alone.
            for new in sharedStems(files.map(\.name)) {
                guard let other = stems[folded(folder.path + "/" + new)] else {
                    stems[folded(folder.path + "/" + new)] = (photo, stem, new)
                    continue
                }
                if other.stem != stem, other.new == new || folded(other.stem) != folded(stem) {
                    reason = reason ?? "\(other.photo) and \(photo) would both be named \(new)"
                }
            }
            if reason == nil, let other = try stranger(to: files, in: folders) {
                reason = "\(photo): the name \(other.stem) is taken by \(other.name)"
            }
            guard let reason else { continue }
            count += 1
            if first == nil { first = reason }
        }
        return first.map { ($0, count) }
    }

    /// APFS and HFS+ hold 255 UTF-16 units of a name's decomposed form (three for `한`, two for `é`), whatever its bytes.
    static func isTooLong(_ name: String) -> Bool {
        name.utf8.count > 127 && name.decomposedStringWithCanonicalMapping.utf16.count > 255  // two at most for a byte
    }

    /// A rename that failed halfway and could not be taken back whole (a card pulled, a file locked meanwhile): `entry` holds
    /// the files that kept the new name, so that the next undo puts them back with the rest of the photo.
    private struct Split: Error, CustomStringConvertible {
        let message: String
        let entry: Entry
        var description: String { message }
    }

    /// Rename `rename`'s photo with its companions (thread-safe, not recorded: `record(_:)` it on the owning thread, as one
    /// change that one undo puts back whole), all of them or none (`Grouped.isSplit`, when that failed too). Nothing is
    /// renamed when a name or the stem is taken (as in `renameConflict`). `report`: as in a `RenameGuard`.
    public static func rename(_ rename: Rename, report: RenameReport = { _, _ in }) throws -> Grouped {
        let folders = StemIndex(), disks = Disks()
        disks.note([rename.url])
        var gone: [String] = [], entry: Entry, failures: [String]
        do {
            entry = try renamed(rename, in: folders, gone: &gone, report)
            failures = gone + notes(on: [entry], back: false, in: folders, listing: false)
        } catch let split as Split {
            (entry, failures) = (split.entry, [split.message])
        }
        entry.disks = disks
        return Grouped(entry: entry, failures: failures)
    }

    /// Rename each of `renames` with its companions, one after another, as `rename(_:)` does, and return what it did as
    /// one batch (not recorded: `record(_:)` it on the owning thread). Check `renameConflict` first, with the same `folders`:
    /// this renames what it can, never over another item, and leaves a photo that fails as it is, companions included. A
    /// photo whose name does not change is skipped. Thread-safe: run it off the main thread; `check`, `stop` and `progress` as
    /// `trashAll`'s.
    public static func renameAll(_ renames: [Rename], in folders: StemIndex = StemIndex(), check: (Int) throws -> Void = { _ in },
                                 stop: () -> Bool = { false }, guarding: RenameGuard = { $0 { _, _ in } },
                                 progress: (Int) -> Void = { _ in }) -> Batch {
        var batch = Batch()
        batch.parts.reserveCapacity(renames.count)
        for (i, rename) in renames.enumerated() {
            if stop() {
                batch.stopped = renames.count - i
                break
            }
            defer { progress(i + 1) }
            guard rename.name != rename.url.lastPathComponent else {
                batch.skipped += 1
                continue
            }
            do {
                try check(i)
            } catch {
                batch.failures.append("\(error)")
                continue
            }
            batch.disks.note([rename.url])  // before it: a card that is pulled halfway splits the photo, which is not appended
            guarding { report in
                do {
                    batch.append(try renamed(rename, in: folders, gone: &batch.notes, report))
                } catch {
                    guard let split = error as? Split else { return batch.failures.append("\(error)") }
                    batch.failures.insert(split.message, at: batch.stuck.count)  // before the photos that are as they were
                    batch.stuck.append(split.entry)
                }
            }
        }
        batch.notes += notes(on: batch.parts, back: false, in: folders, listing: true)
        batch.finish()
        return batch
    }

    /// The entry of `rename` done. `gone`: its companions that were not there any more.
    private static func renamed(_ rename: Rename, in folders: StemIndex, gone: inout [String], _ report: RenameReport) throws -> Entry {
        let files = try group(rename.url, to: rename.name, companions: rename.companions, in: folders)
        if let other = try stranger(to: files, in: folders) {
            throw Failure("Cannot rename \(rename.url.lastPathComponent): the name \(other.stem) is taken by \(other.name)")
        }
        let entry = try renameGroup(files, back: false, in: folders, report)
        gone += Self.gone(rename.companions, from: files)
        return entry
    }

    /// The undo (`back`) or the redo of the rename `entry`: the photo, its companions and the sidecars it has by now, those
    /// made or written since included, or none of them. One made since stays, though (`notes` says so), where the listing
    /// would give it to another photo or where its name cannot be had: it may never be. Only the photo must be the file that
    /// was renamed; it may have been edited, as another name loses nothing. A name taken meanwhile leaves them all and may
    /// pass (the change stays on its stack); a file that came beside it is told (`notes`), and keeps nothing from going back.
    /// `failures`: the companions that are gone.
    private static func renamedAgain(_ entry: Entry, back: Bool, in folders: StemIndex, failures: inout [String],
                                     _ report: RenameReport) throws -> Entry {
        guard let photo = entry.renamed(back: back) else { throw Failure("Not a rename") }
        let item = try requireItem(photo.from)
        if let stamp = entry.stamp, Stamp(item.path)?.isSameFile(as: stamp) != true {
            throw Failure("\(photo.from.lastPathComponent) was replaced since it was renamed\(back ? "" : " back"): left as it is",
                          permanent: true)
        }
        let own = entry.files(back: back)
        // Each file gets the letters it had (#216), a sidecar's stem in another form than the photo's too.
        let names = Dictionary(([entry] + entry.companions).compactMap { file in
            file.renamed(back: back).map { ($0.from, file.name ?? $0.to.lastPathComponent) }
        }, uniquingKeysWith: { first, _ in first })
        // The files of a photo that was split go back as they are: the rest of it has its names already.
        var files = entry.rejoins
            ? inOrder(own.compactMap { file in Item(file.from).map { ($0, names[file.from]!) } })
            : try group(photo.from, to: names[photo.from]!, companions: own.dropFirst().map(\.from), in: folders)
                .map { ($0.file, names[$0.file.url] ?? $0.name) }
        let known = Set(own.map { folded($0.from.lastPathComponent) })
        let since = files.filter { !known.contains(folded($0.file.name)) }  // sidecars
        if !since.isEmpty {
            // Whose they would be there, beside the files that the photo left: those there now, and those yet to go back.
            let names = Set(files.map(\.name)), folder = photo.to.deletingLastPathComponent()
            let beside = entry.beside.keys.filter { name in
                let url = folder.appendingPathComponent(name, isDirectory: false)
                return storedName(of: url) == name || folders.coming[url.path].map { itemExists($0) } == true
            }
            let there = Set(try folders.files(around: names, in: folder).map(\.name))
                .subtracting(files.map(\.file.name)).union(names).union(beside)
            let mine = listed(with: names.filter { !isSidecar($0) }, among: there, pairs: false)
            for (file, name) in since
                where !mine.contains(name) || isTooLong(name) || isTaken(name, for: file, of: files, folders) {
                files.removeAll { $0.file == file }
            }
        }
        folders.company[photo.to.path] = company(of: entry, back: !back)
        var done = try renameGroup(files, back: back, in: folders, report)
        done.rejoins = entry.rejoins
        failures += gone(own.dropFirst().map(\.from), from: files)
        return done
    }

    /// Give each of `files` (a photo and its companions, `inOrder`) its new name, all of them or none: what can be known is
    /// checked first (a locked file, a taken name), and when one still fails, those renamed before it get their old names
    /// back; it throws a `Split` with the ones that do not. The entry of its undo, or (`back`: this is the undo) of its redo.
    private static func renameGroup(_ files: [(file: Item, name: String)], back: Bool, in folders: StemIndex,
                                    _ report: RenameReport) throws -> Entry {
        let photo = files[0].file
        func failure(_ error: Error, _ file: Item) -> Error {
            file == photo ? error : Failure("\(error) (\(photo.name) left as it is)")
        }
        for (file, name) in files {
            if isLocked(file.path) {
                throw failure(Failure("Cannot rename \(file.name): \(renameFailure(EPERM, file.path).reason)"), file)
            } else if isTaken(name, for: file, of: files, folders) {
                throw failure(Failure("Cannot rename \(file.name): \(name) is taken"), file)
            }
        }
        // As it is on disk: another app may have changed its letter case since it was listed.
        let onDisk = storedName(of: photo.url) ?? photo.name
        let around = try folders.files(around: Set(files.map(\.file.name)), in: photo.url.deletingLastPathComponent())
        /// The files `done` as one entry; what else was around them stays beside them, the rest of a split photo included.
        func entry(_ done: [(from: Item, to: Item)], back: Bool) -> Entry {
            let entries = done.map { from, to in
                Entry(change: back ? .renamed(from: to.url, to: from.url) : .renamed(from: from.url, to: to.url),
                      stamp: Stamp(to.path), name: from.name)
            }
            var entry = entries[0]
            entry.companions = Array(entries.dropFirst())
            let own = Set(done.map(\.from.name))
            for file in around where !own.contains(file.name) { entry.beside[file.name] = file.fileID }
            return entry
        }
        var done: [(from: Item, to: Item)] = []
        for (file, name) in files {
            do {
                let to = Item(name, in: file.url.deletingLastPathComponent())
                _ = try renameItem(file.url, as: name, folders)
                afterRenaming?(file.url, name)
                done.append((file, to))
                folders.given.insert(to.url.path)
                report(file.url, to.url)
            } catch {
                var stuck: [(from: Item, to: Item)] = []
                for (from, to) in done.reversed() {
                    guard (try? renameItem(to.url, as: from == photo ? onDisk : from.name, folders)) != nil else {
                        stuck.insert((from, to), at: 0)
                        continue
                    }
                    folders.given.remove(to.url.path)
                    report(to.url, from.url)
                }
                guard !stuck.isEmpty else { throw failure(error, file) }
                var split = entry(stuck, back: false)
                split.rejoins = true
                throw Split(message: "\(error) (\(photo.name) is split: \(stuck.map(\.to.name).joined(separator: ", ")) "
                            + "could not be renamed back, undo tries again)", entry: split)
            }
        }
        return entry(done, back: back)
    }

    /// The files (by ID) that the listing had as one photo with the files of `entry` where its rename (`back`: its undo) took
    /// them from.
    private static func company(of entry: Entry, back: Bool) -> Set<UInt64> {
        guard !entry.beside.isEmpty else { return [] }
        let own = Set(entry.files(back: back).map(\.from.lastPathComponent))
        return Set(listed(with: own, among: Set(entry.beside.keys)).compactMap { entry.beside[$0] })
    }

    /// What else there is to say of the renames `done` (`back`: undone), once they are all made, going by what the listing
    /// makes of their files where they were and where they are now, each file told once. A file that stayed though it was one
    /// photo with them, or a sidecar of their stem that is no one's, keeps its name. One that is one photo with them now and
    /// was not before, here or there (another shot's RAW, a RAW that an import brought), is beside it now. `folders`: as the
    /// operation found them; `listing`: list them once more, for what came while it ran (a batch). Not told is a sidecar
    /// that came beside a photo while it ran: Peekaboo writes one for a rating.
    private static func notes(on done: [Entry], back: Bool, in folders: StemIndex, listing: Bool) -> [String] {
        var notes: [String] = []
        var told: Set<String> = []
        let now = listing ? StemIndex() : folders
        for entry in done {
            let files = entry.files(back: back)
            guard let photo = files.first else { continue }
            let folder = photo.from.deletingLastPathComponent()
            let old = Set(files.map(\.from.lastPathComponent)), new = Set(files.map(\.to.lastPathComponent))
            func tell(_ names: Set<String>, _ text: String) {
                let images = names.filter { !isSidecar($0) }  // an image speaks for its sidecars
                for name in (images.isEmpty ? names : images).sorted()
                    where told.insert(folder.appendingPathComponent(name, isDirectory: false).path).inserted {
                    notes.append(name + text)
                }
            }
            var others = Set(entry.beside.keys)
            if listing { others.formUnion(((try? now.files(around: old, in: folder)) ?? []).map(\.name)) }
            others = others.subtracting(old).filter { !folders.given.contains(folder.appendingPathComponent($0, isDirectory: false).path) }
            tell(others.filter {
                !listed(with: [$0], among: others.union(old)).isDisjoint(with: old)
                    && storedName(of: folder.appendingPathComponent($0, isDirectory: false)) == $0
            }, " keeps its name")

            let there = ((try? now.files(around: new, in: folder)) ?? []).filter { !old.contains($0.name) && !new.contains($0.name) }
            let with = listed(with: new, among: Set(there.map(\.name)))
            guard !with.isEmpty else { continue }
            let known = company(of: entry, back: back).union(folders.company[photo.to.path] ?? [])
            let before = Set(((try? folders.files(around: new, in: folder)) ?? []).map(\.name))
            tell(Set(there.filter {
                with.contains($0.name) && !known.contains($0.fileID) && (!isSidecar($0.name) || before.contains($0.name))
            }.map(\.name)), " is beside \(photo.to.lastPathComponent) now")
        }
        return notes
    }

    /// Rename `url` to `name` in its folder and return where it is now (thread-safe). Exclusive: an item of that name
    /// (a dangling symbolic link included) is never replaced, not even one that appears while this runs. A name that
    /// differs only in letter case from the file's own, on a volume that ignores case, is the file's: it is renamed. On a
    /// volume without exclusive renames (an exFAT card, some network shares) the name is looked up first, and only one that is
    /// certainly free is taken; that is not atomic, so an item that another app makes there in between could be replaced.
    static func renameItem(_ url: URL, as name: String, _ folders: StemIndex = StemIndex()) throws -> URL {
        let file = try requireItem(url), target = folders.item(name, in: url.deletingLastPathComponent())
        beforeRenaming?(url, name)
        var code = renameExclusively(file.path, to: target.path)
        if code == EEXIST {
            code = takingAName(onVolumeOf: file.path) {
                guard isOwnName(file, target) else { return EEXIST }
                return Darwin.rename(file.path, target.path) == 0 ? 0 : errno
            }
        }
        if code == 0 { return target.url }
        if code == EEXIST { throw Failure("Cannot rename \(url.lastPathComponent): \(name) is taken") }
        throw Failure("Cannot rename \(url.lastPathComponent): \(renameFailure(code, file.path).reason)")
    }

    /// `target` is `file`'s own name in another letter case, on a volume that ignores case: the same item (volume and
    /// inode, not following symbolic links) under a name that differs only in case. Another hard link to it is another
    /// name, also one that differs only in case (on a volume that tells them apart).
    private static func isOwnName(_ file: Item, _ target: Item) -> Bool {
        guard folded(file.name) == folded(target.name) else { return false }
        var sa = stat(), sb = stat()
        guard lstat(file.path, &sa) == 0, lstat(target.path, &sb) == 0 else { return false }
        guard sa.st_dev == sb.st_dev, sa.st_ino == sb.st_ino else { return false }
        return file.name == target.name || pathconf(file.url.deletingLastPathComponent().path, _PC_CASE_SENSITIVE) != 1
    }

    // MARK: Many files at once

    /// What `trashAll`, `moveAll`, `copyAll`, `exportAll` or `tagAll` did to its files: a change for each file it trashed, moved,
    /// copied, made or marked, in their order, to record as one change (`record(_:)`), whose undo puts every file back.
    public struct Batch: Equatable, Sendable {
        /// Each change with the identity of the item its undo acts on, read right after it.
        fileprivate var parts: [Entry] = []
        /// The entry of the undo stack, made where the batch ran (`finish()`), so that recording it is O(1).
        fileprivate var entry: Entry?
        /// Files left as they are because `skipping` said so when their turn came (no longer flagged Reject, say), or because
        /// they have the marks that `tagAll` was to set.
        public internal(set) var skipped = 0
        /// Why each file that was not skipped and not done failed, e.g. `Cannot move IMG_0042.jpg to the Trash:
        /// Operation not permitted (it is locked)`.
        public internal(set) var failures: [String] = []
        /// `trashAll` and `moveAll`: the files it left where they were, skipped, failed or not reached (a few may be gone),
        /// in order.
        public internal(set) var inPlace: [URL] = []
        /// Files not reached because `stop` said so (Esc, #124): left as they are.
        public internal(set) var stopped = 0

        /// `stopped`: a batch that was stopped before it reached any of that many files.
        public init(stopped: Int = 0) { self.stopped = stopped }

        /// The files trashed, moved, copied or marked.
        public var count: Int { parts.count }
        /// What was done to each, in order.
        public var changes: [Change] { parts.map(\.change) }

        fileprivate let disks = Disks()

        fileprivate mutating func append(_ entry: Entry) {
            parts.append(entry)
            disks.note(entry.places(undo: false))
        }

        /// The files renamed (#125), companions included, old URL to new.
        public private(set) var renames: [URL: URL] = [:]
        /// The photos renamed, not their companions, with those of which a file kept the new name though the rest could not
        /// get one (`failures` says so first). Read where the batch ran.
        public var photos: [(from: URL, to: URL)] { (parts + stuck).compactMap { $0.renamed(back: false) } }
        /// Of each photo split (`Split`), the files that kept the new name.
        fileprivate var stuck: [Entry] = []
        /// What else there is to say of renames that were made, e.g. `IMG_0042.CR3 keeps its name`, `W-1.CR3 is beside W-1.JPG
        /// now`, `IMG_0042.xmp is no longer there`.
        public fileprivate(set) var notes: [String] = []

        fileprivate mutating func finish() {
            var entry = Entry(batch: parts)
            entry.disks = disks
            entry.addRenames(back: false, to: &renames)
            for entry in stuck { entry.addRenames(back: false, to: &renames) }
            self.entry = entry
        }
    }

    /// Move each of `urls` to the Trash, one after another, as `trash(_:)` does, and return what it did as one batch (not
    /// recorded: `record(_:)` it on the owning thread). `companions` (by file, or empty): each file's companions go with
    /// it (#107), as `trash(_:companions:)` takes them. `skipping` is asked right before each file that is still there:
    /// true leaves it as it is (it no longer is what the batch is for); one that is gone fails as such, and so does the `i`th if
    /// `check(i)` throws (`requireAsListed`). Thread-safe: run it off the main thread; `progress` gets the number of files done
    /// after each one, on the calling thread. `stop` is asked before each file: true ends the batch there, leaving the rest as
    /// they are (`Batch.stopped`).
    public static func trashAll(_ urls: [URL], companions: [[URL]] = [], skipping: (URL) -> Bool = { _ in false },
                                check: (Int) throws -> Void = { _ in }, stop: () -> Bool = { false },
                                progress: (Int) -> Void = { _ in }) -> Batch {
        batch(urls, companions: companions, in: StemIndex(), skipping: skipping, check: check, stop: stop, progress: progress) {
            file, _ in
            try performTrash(file)
        }
    }

    /// Move each of `urls` into its folder (`folder(url)`, created if missing), one after another, as `move(_:toFolder:)`
    /// does (a taken name becomes "name 2.ext"; across volumes, the original goes once its copy is complete), with its
    /// `companions`, and return what it did as one batch, as `trashAll` does.
    public static func moveAll(_ urls: [URL], companions: [[URL]] = [], toFolder folder: (URL) -> URL,
                               skipping: (URL) -> Bool = { _ in false }, check: (Int) throws -> Void = { _ in },
                               stop: () -> Bool = { false }, progress: (Int) -> Void = { _ in }) -> Batch {
        let folders = StemIndex()
        return batch(urls, companions: companions, in: folders, skipping: skipping, check: check, stop: stop, progress: progress, photoName: {
            freeName(for: $0.name, companions: $1.map(\.name), in: folder($0.url), folders)
        }) { file, name in
            try transfer(file, toFolder: folder(file.url), mode: .move, as: name, in: folders)
        }
    }

    /// `work(file, name)` done to each of `urls`, then to its companions (`name`: the one to give it, nil for the file's
    /// own; `photoName` gives each file's, from its companions).
    private static func batch(_ urls: [URL], companions: [[URL]], in folders: StemIndex, skipping: (URL) -> Bool,
                              check: (Int) throws -> Void, stop: () -> Bool, progress: (Int) -> Void,
                              photoName: (_ photo: Item, _ companions: [Item]) -> String? = { _, _ in nil },
                              _ work: (_ file: Item, _ name: String?) throws -> Entry) -> Batch {
        var batch = Batch()
        batch.parts.reserveCapacity(urls.count)
        for (i, url) in urls.enumerated() {
            if stop() {
                batch.stopped = urls.count - i
                batch.inPlace += urls[i...]
                break
            }
            defer { progress(i + 1) }
            let photo = Item(url)
            if photo != nil, skipping(url) {
                batch.skipped += 1
                batch.inPlace.append(url)
                continue
            }
            do {
                let photo = try photo ?? requireItem(url)
                try check(i)
                let (together, gone) = present(i < companions.count ? companions[i] : [])
                let done = try work(photo, photoName(photo, together))
                if case .trashed = done.change {} else { batch.failures += gone }  // else they are where they were going
                batch.append(grouped(done, of: photo, companions: together, in: folders, on: batch.disks, failures: &batch.failures) {
                    try work($0, $1)
                })
            } catch {
                batch.failures.append("\(error)")
                batch.inPlace.append(url)
            }
        }
        batch.finish()
        return batch
    }

    /// What `copyAll` did, or `exportAll`, whose exports count as copies here.
    public struct BatchCopy: Equatable, Sendable {
        /// Files copied under their own name.
        public var copied = 0
        /// Files copied under another name ("name 2.jpg"): a different file had theirs.
        public var renamed = 0
        /// The name the first of those got, e.g. "IMG_0042 2.jpg".
        public var firstRenamed: String?
        /// Files left alone because the folder holds them already: a copy made earlier (see `holdsCopy`), or the file
        /// itself.
        public var alreadyThere = 0
        /// Why each of the others could not be copied, e.g. `Cannot copy IMG_0042.jpg: Permission denied`.
        public var failures: [String] = []
        /// Files not reached because `stop` said so (Esc, #124), or because the disk is full (exports).
        public var stopped = 0
        /// The size of the exports made, and the names of the photos of which there is none (`failures` says why, in this order).
        public var bytes: Int64 = 0
        public var failed: [String] = []
        /// The copies made, to record as one change (`record(_:)`): its undo puts them away as `copy(_:toFolder:)`'s does.
        public var batch = Batch()

        public init() {}
    }

    /// Copy `urls` into `folder` (created if missing), one after another, with the rules of `transfer`: nothing is ever
    /// replaced (a taken name becomes "name 2.ext"), and a file the folder already holds (a copy made earlier, see
    /// `holdsCopy`) is skipped, so copying the same set again adds only what is new. `companions` (by file, or empty):
    /// each file's companions are copied with it (#107), under the name it got. Not recorded: `record(_:)` its
    /// `batch` on the owning thread. Thread-safe: run it off the main thread; `progress` gets the number of files done
    /// after each one, on the calling thread. `stop` is asked before each file: true ends the copy there. `check` as `trashAll`'s.
    public static func copyAll(_ urls: [URL], companions: [[URL]] = [], toFolder folder: URL, check: (Int) throws -> Void = { _ in },
                               stop: () -> Bool = { false }, progress: (Int) -> Void = { _ in }) -> BatchCopy {
        var result = BatchCopy()
        let usual = folder.standardizedFileURL, folders = StemIndex()
        for (i, url) in urls.enumerated() {
            if stop() {
                result.stopped = urls.count - i
                break
            }
            defer { progress(i + 1) }
            do {
                let photo = try requireItem(url)
                try check(i)
                if isSameDirectory(usual, url.deletingLastPathComponent()) || holdsCopy(of: photo, in: usual, folders) {
                    result.alreadyThere += 1
                    continue
                }
                // Its companions too (#107), under one free stem.
                let done = try copyWhole(photo, companions: i < companions.count ? companions[i] : [], toFolder: folder, in: folders,
                                         on: result.batch.disks)
                result.failures += done.failures
                result.batch.append(done.entry)
                switch done.change {
                case .copied(_, let to) where to.lastPathComponent != url.lastPathComponent:
                    result.renamed += 1
                    if result.firstRenamed == nil { result.firstRenamed = to.lastPathComponent }
                default: result.copied += 1
                }
            } catch {
                result.failures.append("\(error)")
            }
        }
        result.batch.finish()
        return result
    }

    /// Give each of `files` the tags that `change` makes of its own, one after another, and return what it did as one batch, as
    /// `trashAll` does. A photo that has them already is left alone (`Batch.skipped`), whatever their order, and so is one whose
    /// tags cannot be read or written (`Batch.failures`): they would be lost. `sidecar`: what the marks set (`[rating] xmp`),
    /// written to the XMP sidecar of each camera RAW, or pair's RAW, among them too, in the same step, through `guarding`, and
    /// undone and redone with its photo. One that says it already is left alone, and none is made to say that there is no mark.
    /// One that cannot be written is told, and its photo stays marked. When only the sidecar differs it alone is written, but not
    /// if the photo's tags could not be (it is locked): that photo is named, as a mark on it alone would be refused.
    public static func tagAll(_ files: [ImageFile], sidecar property: XMPSidecar.Edit.Property? = nil, star: String = "★",
                              check: (Int) throws -> Void = { _ in }, stop: () -> Bool = { false }, guarding: RenameGuard = { $0 { _, _ in } },
                              progress: (Int) -> Void = { _ in }, change: (Tags) -> Tags) -> Batch {
        var batch = Batch()
        batch.parts.reserveCapacity(files.count)
        for (i, file) in files.enumerated() {
            if stop() {
                batch.stopped = files.count - i
                break
            }
            defer { progress(i + 1) }
            do {
                _ = try requireItem(file.url)
                try check(i)
                let before = try readTags(of: file.url), after = change(before), isChange = !before.isSame(as: after)
                if isChange { try replace(before, with: after, of: file.url) }
                var entry = Entry(change: .tagged(file.url, before: before, after: isChange ? after : before), stamp: nil)
                if let property, let raw = XMPSidecar.subject(of: file) {
                    let edit = XMPSidecar.Edit(from: before, to: after, star: star, setting: property)
                    var written: Result<XMPSidecar.Written, Error>?
                    guarding { _ in
                        written = Result {
                            try XMPSidecar.write(edit, for: raw) { if !isChange { try requireTaggable(file.url) } }
                        }
                    }
                    switch written {
                    case .success(let done) where done.isWritten:
                        entry.companions = [Entry(change: .sidecar(raw: raw, wrote: edit, replaced: done.replaced), stamp: nil)]
                    case .failure(let error):
                        batch.failures.append("\(error)")
                        guard isChange else { continue }
                    default: break
                    }
                }
                if isChange || !entry.companions.isEmpty { batch.append(entry) } else { batch.skipped += 1 }
            } catch {
                batch.failures.append("\(error)")
            }
        }
        batch.finish()
        return batch
    }

    /// `folder` already holds a copy of `item`, under its name or a numbered one ("name 2.ext", what a copy is called
    /// when the name was taken): see `copyMatch`. A likely copy (on a volume that keeps file times coarser than the
    /// source's) counts once its first and last 64 KB are the same (`sameSamples`).
    private static func holdsCopy(of item: Item, in folder: URL, _ folders: StemIndex) -> Bool {
        var source = stat()
        guard lstat(item.path, &source) == 0 else { return false }
        let name = folders.spelled(item.name, in: folder)
        var n = 1
        while true {
            let candidate = Item(numbered(name, n), in: folder)
            var st = stat()
            guard lstat(candidate.path, &st) == 0 else { return false }
            switch copyMatch(source: source, candidate: st) {
            case .same: return true
            case .likely where sameSamples(item, candidate, size: Int(source.st_size)): return true
            case .likely, .different: n += 1
            }
        }
    }

    /// How an item of the destination compares with a file that may have been copied there (`holdsCopy`).
    enum CopyMatch: Equatable {
        /// The same type, size and modification time, to the nanosecond: a copy.
        case same
        /// The same type and size, and a modification time that the destination's volume may have cut from the
        /// source's: a copy if its contents are the same.
        case likely
        case different
    }

    /// Whether `candidate` can be a copy of `source`, from their status alone. A copy keeps the type, the size and the
    /// modification time, but only as precisely as the destination's volume stores times: APFS to the nanosecond, SMB
    /// shares to 100 ns, exFAT to 10 ms, HFS+ to the second and FAT to two seconds. So a regular file of the same size
    /// whose time is a whole multiple of 100 ns and within 2 s of the source's is `likely` a copy.
    static func copyMatch(source: stat, candidate: stat) -> CopyMatch {
        let type = source.st_mode & S_IFMT
        guard candidate.st_mode & S_IFMT == type, candidate.st_size == source.st_size else { return .different }
        let s = source.st_mtimespec, c = candidate.st_mtimespec
        if c.tv_sec == s.tv_sec, c.tv_nsec == s.tv_nsec { return .same }
        guard type == S_IFREG, c.tv_nsec % 100 == 0 else { return .different }
        let apart = abs((Int64(c.tv_sec) - Int64(s.tv_sec)) * 1_000_000_000 + Int64(c.tv_nsec) - Int64(s.tv_nsec))
        return apart <= 2_000_000_000 ? .likely : .different
    }

    /// The first and the last 64 KB of two files of `size` bytes are the same: what tells a copy from another photo of
    /// the same name and size, without reading both whole.
    static func sameSamples(_ a: Item, _ b: Item, size: Int) -> Bool {
        let fa = open(a.path, O_RDONLY | O_NOFOLLOW), fb = open(b.path, O_RDONLY | O_NOFOLLOW)
        defer {
            if fa >= 0 { close(fa) }
            if fb >= 0 { close(fb) }
        }
        guard fa >= 0, fb >= 0, size >= 0 else { return false }
        let chunk = min(size, 64 << 10)
        var x = [UInt8](repeating: 0, count: chunk), y = [UInt8](repeating: 0, count: chunk)
        for offset in size > chunk ? [0, size - chunk] : [0] {
            guard pread(fa, &x, chunk, off_t(offset)) == chunk, pread(fb, &y, chunk, off_t(offset)) == chunk, x == y else {
                return false
            }
        }
        return true
    }

    /// Put `item` back in `folder` as `name` (or "name 2.ext" if that name was taken meanwhile). A folder that is gone is made
    /// `anew`, as this URL spells it: none when its disk is away.
    private static func restore(_ item: Item, in folder: URL, as name: String, _ folders: StemIndex,
                                anew: () -> URL?) throws -> Item {
        func put() throws -> Placed { try place(item, as: name, in: folder, folders, mode: .move, back: true) }
        let placed: Placed
        do {
            do {
                placed = try put()
            } catch let failure as PlaceFailure where failure.code == ENOENT {
                guard let typed = anew() else { throw failure }
                try makeFolder(folder, as: typed)
                placed = try put()
            }
        } catch let failure as PlaceFailure {
            throw Failure("Cannot restore \(name): \(failure.reason)", permanent: failure.changed)
        } catch {
            throw Failure("Cannot restore \(name): \(reason(error))")
        }
        switch placed {
        case .moved(let back): return back
        case .copied:
            // Changed by another app while it was copied back across volumes: both versions are kept.
            throw Failure("\(name) changed while it was being moved back: both versions kept", permanent: true, isInBoth: true)
        }
    }

    /// Put away the copy at `url` as `removal` says (thread-safe); false when there is none any more.
    private static func removeCopy(_ url: URL, stamp: Stamp?, _ removal: CopyRemoval, _ folders: StemIndex) throws -> Bool {
        guard Item(url) != nil else { return false }
        // Never trash or delete a file that replaced the copy, or the copy after it was edited.
        let copy = try check(stamp, at: url, missing: "is no longer there", since: "copied")
        // The copy of a locked file is locked too: unlock it to remove it, and lock it again if that fails.
        let flags = flags(copy.path) ?? 0
        let locked = flags & lockFlags != 0
        if locked { lchflags(copy.path, flags & ~lockFlags) }
        do {
            if removal.trashes {
                do {
                    try removal.trash(url)
                } catch {
                    // Never delete it instead (a network share has no Trash): the copy may be the only one left. A volume
                    // without a Trash never takes it, so trying again cannot succeed: the change is dropped, and the next
                    // undo goes on to the change before it rather than failing here for the rest of the session.
                    guard hasNoTrash(error) else {
                        throw Failure("Cannot move the copy \(url.lastPathComponent) to the Trash: \(reason(error))")
                    }
                    throw Failure("Cannot move the copy \(url.lastPathComponent) to the Trash (its volume has none): left "
                                  + "as it is", permanent: true)
                }
            } else {
                let code = removeFile(copy, folders)
                if code != 0 { throw Failure("Cannot remove the copy: \(String(cString: strerror(code)))") }
            }
            return true
        } catch {
            if locked { lchflags(copy.path, flags) }
            throw error
        }
    }

    /// The Trash refused an item because its volume has none (a network share, some external disks): what
    /// `FileManager.trashItem` says there (`NSFeatureUnsupportedError`), or `ENOTSUP`.
    private static func hasNoTrash(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFeatureUnsupportedError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOTSUP) { return true }
        guard let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOTSUP)
    }

    static func reason(_ error: Error) -> String {
        if let code = code(of: error) { return String(cString: strerror(code)) }
        let ns = error as NSError
        return ns.localizedFailureReason ?? ns.localizedDescription
    }

    /// The system's error number that `error` is of; nil when it is none of the system's.
    private static func code(of error: Error) -> Int32? {
        let ns = error as NSError
        return [ns, ns.userInfo[NSUnderlyingErrorKey] as? NSError].lazy.compactMap { $0 }
            .first { $0.domain == NSPOSIXErrorDomain }.map { Int32($0.code) }
    }

    // MARK: Placing files safely

    private struct PlaceFailure: Error {
        let reason: String
        var code: Int32 = 0
        /// The item changed while it was being moved: trying again cannot move the version that was meant.
        var changed = false
        init(_ code: Int32, hint: String = "") {
            reason = String(cString: strerror(code)) + hint
            self.code = code
        }
        init(changed reason: String) {
            self.reason = reason
            changed = true
        }
    }

    /// Where `place` put the item.
    private enum Placed {
        case moved(Item)
        /// Copied (a copy, or a move across volumes whose original changed meanwhile and was left as it is).
        case copied(Item)
    }

    /// An item to copy, opened as it is found: what becomes of its name meanwhile does not matter to the copy (#218).
    private final class Opened {
        private let item: Item
        private let source: Int32
        /// Why it could not be opened, else 0.
        private let code: Int32
        /// What its extended attributes (tags, Finder info, resource fork) are read from: `source`, or a file that holds them
        /// (`attributesApart`); nil: it has none.
        private let attributes: Int32?

        /// Opens a symbolic link itself, and waits for nothing.
        init(_ item: Item) {
            self.item = item
            source = open(item.path, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
            code = source < 0 ? errno : 0
            attributes = source < 0 ? nil : Self.attributesApart(from: source)
        }

        deinit {
            if source >= 0 { close(source) }
            if let attributes, attributes != source { close(attributes) }
        }

        /// A volume without extended attributes of its own (exFAT, FAT, some shares) has those of `IMG_1.CR3` in the file
        /// `._IMG_1.CR3`, which goes with the name: a descriptor of the photo loses them when it is deleted or moved to another
        /// disk, and gets another file's when one is saved in its place. They are taken along at once, in a file of no name;
        /// nil when there are none. On any other volume, and when no such file can be made, the item's own (`source`).
        private static func attributesApart(from source: Int32) -> Int32? {
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
            // The length of what is returned (UInt32), then the capabilities, in sets of four bytes.
            var volume: (length: UInt32, can: vol_capabilities_attr_t) = (0, vol_capabilities_attr_t())
            guard fgetattrlist(source, &request, &volume, MemoryLayout.size(ofValue: volume), 0) == 0,
                  volume.can.valid.1 & ~volume.can.capabilities.1 & UInt32(VOL_CAP_INT_EXTENDED_ATTR) != 0 else { return source }
            guard flistxattr(source, nil, 0, 0) > 0 else { return nil }
            var path = Array((NSTemporaryDirectory() + "peekaboo-XXXXXX").utf8CString)
            let file = mkostemp(&path, O_CLOEXEC)
            guard file >= 0 else { return source }
            unlink(path)
            if fcopyfile(source, file, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 { return file }
            close(file)
            return source
        }

        /// Make its copy at `path`, where nothing is: an instant clone on its own APFS volume, else its data with what
        /// `copyfile(COPYFILE_CLONE)` keeps of the rest (dates, permissions, flags, extended attributes); of a link, a link.
        func copy(to path: String) throws {
            guard source >= 0 else { throw PlaceFailure(code) }
            if fclonefileat(source, AT_FDCWD, path, UInt32(CLONE_NOFOLLOW)) == 0 {
                FileOperations.whileCopying?(item.url)
                return
            }
            var before = stat(), after = stat()
            guard fstat(source, &before) == 0 else { throw PlaceFailure(errno) }
            let isLink = before.st_mode & S_IFMT == S_IFLNK
            guard isLink || before.st_mode & S_IFMT == S_IFREG else { throw PlaceFailure(ENOTSUP) }
            if isLink {
                let made = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX) + 1) { target in
                    let length = freadlink(source, target.baseAddress!, Int(PATH_MAX))
                    guard length >= 0 else { return false }
                    target[length] = 0
                    return symlink(target.baseAddress!, path) == 0
                }
                guard made else { throw PlaceFailure(errno) }
            }
            let target = open(path, isLink ? O_RDONLY | O_SYMLINK | O_CLOEXEC : O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard target >= 0 else { throw PlaceFailure(errno) }
            // The rest after attributes from elsewhere: a lock comes last, and so do the dates.
            let kept = COPYFILE_STAT | (isLink ? 0 : COPYFILE_DATA) | (attributes == source ? COPYFILE_XATTR : 0)
            guard attributes.map({ $0 == source || fcopyfile($0, target, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 }) ?? true,
                  fcopyfile(source, target, nil, copyfile_flags_t(kept)) == 0 else {
                let code = errno
                close(target)
                throw PlaceFailure(code)
            }
            // A network share may say only now that the last bytes had no room.
            guard close(target) == 0 else { throw PlaceFailure(errno) }
            FileOperations.whileCopying?(item.url)
            // Written to meanwhile: the copy may hold parts of two versions.
            guard fstat(source, &after) == 0 else { throw PlaceFailure(errno) }
            if Stamp(before) != Stamp(after) { throw PlaceFailure(changed: "it changed while it was being copied") }
        }
    }

    /// Rename the item at `path` to `folder/name`, or to the first free "stem N.ext". Exclusive: an existing item (a dangling
    /// symbolic link included) is never replaced, not even one that appears while this runs. `reachable`: refuse a name
    /// that no URL could reach there (`isOutOfReach`). Refused is also one of more than 765 bytes (255 UTF-16 units of three),
    /// which only a card would take: macOS lists it there cut short (exFAT) or not at all (FAT), and its Trash crashes on it.
    private static func give(_ name: String, in folder: URL, _ folders: StemIndex, to path: String, reachable: Bool) throws -> Item {
        let name = folders.spelled(name, in: folder)
        var n = 1
        while true {
            let target = Item(numbered(name, n), in: folder)
            n += 1
            if target.name.utf8.count > 765 || reachable && isOutOfReach(target) { throw PlaceFailure(ENAMETOOLONG) }
            if itemExists(target.path) { continue }
            let code = renameExclusively(path, to: target.path)
            if code == 0 { return target }
            if code == EEXIST { continue }
            throw PlaceFailure(code)
        }
    }

    /// Rename the item at `path` to `target`, which nothing may have, not even something that appears while this runs: 0, or
    /// why not (`EEXIST`: it is taken). A file system without exclusive renames (exFAT, some network volumes) is asked first,
    /// and takes only a name that is free for certain; when the lookup fails, this gives that error.
    static func renameExclusively(_ path: String, to target: String) -> Int32 {
        var code = ENOTSUP
        if renamesExclusively {
            if renamex_np(path, target, UInt32(RENAME_EXCL)) == 0 { return 0 }
            code = errno
        }
        guard code == ENOTSUP || code == EINVAL else { return code }
        return takingAName(onVolumeOf: path) {
            var st = stat()
            guard lstat(target, &st) != 0 else { return EEXIST }
            guard errno == ENOENT else { return errno }
            return Darwin.rename(path, target) == 0 ? 0 : errno
        }
    }

    /// The locks of `takingAName`, by volume (`st_dev`).
    private static let nameLocks = OSAllocatedUnfairLock(initialState: [dev_t: OSAllocatedUnfairLock<Void>]())

    /// `body` looks a name up and renames the item at `path` to it, on a volume without exclusive renames (or, on any, to its
    /// own name in another letter case): one thread at a time.
    /// Two photos of one name from two folders, trashed or moved at once, would both find it free otherwise, and the second
    /// replace the first for good. (A file that another app makes in between could still be replaced.) One lock a volume: a
    /// network share that hangs keeps nobody waiting on a card. The main thread may wait for one rename on its own card: a lock
    /// that lends its priority.
    static func takingAName(onVolumeOf path: String, _ body: () -> Int32) -> Int32 {
        var st = stat()
        let volume = lstat(path, &st) == 0 ? st.st_dev : 0
        let lock = nameLocks.withLock { locks in
            if let lock = locks[volume] { return lock }
            let lock = OSAllocatedUnfairLock()
            locks[volume] = lock
            return lock
        }
        return lock.withLockUnchecked(body)
    }

    /// Move or copy `source` to `folder/name`, or to the first free "stem N.ext", which is never an existing item (`give`).
    /// `back`: an undo, which gives a file the name it had whatever that is.
    private static func place(_ source: Item, as name: String, in folder: URL, _ folders: StemIndex, mode requested: Mode,
                              back: Bool = false, opened: Opened? = nil) throws -> Placed {
        let mode = requested == .move && movesByCopying ? .moveByCopying : requested
        // A name longer than any URL may have it (stored composed by another app) can stay so: refused is only a new one.
        let reachable = !back && !isOutOfReach(source)
        if mode == .move {
            do {
                return .moved(try give(name, in: folder, folders, to: source.path, reachable: reachable))
            } catch let failure as PlaceFailure {
                guard failure.code == EXDEV else { throw failure.code == 0 ? failure : renameFailure(failure.code, source.path) }
                return try place(source, as: name, in: folder, folders, mode: .moveByCopying, back: back)
            }
        }
        // What a move must find again after the copy before it may remove the original.
        let original = mode == .moveByCopying ? Snapshot(source.path) : nil
        // A locked file cannot be removed, so it cannot be moved (as it cannot be renamed): say so before copying.
        if let original, original.flags & (lockFlags | systemLockFlags) != 0 {
            throw PlaceFailure(EPERM, hint: " (it is locked)")
        }
        // Copy to a private name in the destination folder, then rename that exclusively into place: a failed
        // copy leaves nothing behind, and no existing file is ever written to.
        let temporary = Item(".peekaboo-\(UUID().uuidString).tmp", in: folder)
        do {
            try (opened ?? Opened(source)).copy(to: temporary.path)
        } catch {
            discard(temporary, folders)
            throw error
        }
        if mode == .moveByCopying { afterCopyingForMove?(source.url) }
        // The copy of a locked file is locked too, and could be neither renamed into place nor removed:
        // unlock it until it is in place, then lock it like the original.
        let copiedFlags = flags(temporary.path) ?? 0
        let locked = copiedFlags & lockFlags != 0
        if locked { lchflags(temporary.path, copiedFlags & ~lockFlags) }
        let target: Item
        do {
            target = try give(name, in: folder, folders, to: temporary.path, reachable: reachable)
        } catch {
            discard(temporary, folders)
            throw error
        }
        if locked { lchflags(target.path, copiedFlags) }
        guard mode == .moveByCopying else { return .copied(target) }
        // The copy is complete. Remove the original only if it is still the item that was copied, unchanged:
        // another app may have saved a new version meanwhile (a temporary file renamed over it), and removing
        // that would lose it. (`unlink` removes a link, never its target.)
        let now = Snapshot(source.path)
        if let original, now == original {
            let code = removeFile(source, folders)
            if code == 0 { return .moved(target) }
            discard(target, folders)
            let readOnly = code == EACCES || code == EPERM || code == EROFS
            throw PlaceFailure(code, hint: readOnly ? " (its folder is read-only: copy it instead)" : "")
        }
        if let original, let now, now.isSameItem(as: original) {
            // Written to while it was copied: the copy may hold parts of two versions. Keep only the original.
            discard(target, folders)
            throw PlaceFailure(changed: "it changed while it was being copied (left as it is)")
        }
        // Replaced, renamed or removed meanwhile: the copy holds the version that was copied; leave the rest alone.
        return .copied(target)
    }

    /// Finder's "Locked" and append-only: a file with either can be neither renamed nor removed.
    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
    /// The same set by the system, which no app can clear.
    private static let systemLockFlags = UInt32(SF_IMMUTABLE | SF_APPEND)

    /// The BSD flags of the item at `path` (not following a symbolic link).
    private static func flags(_ path: String) -> UInt32? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_flags : nil
    }

    static func isLocked(_ path: String) -> Bool { (flags(path) ?? 0) & (lockFlags | systemLockFlags) != 0 }

    /// Remove an item this code made (a temporary file, a copy), unlocking it first: the copy of a locked
    /// file is locked too, and `unlink` alone would leave it behind.
    private static func discard(_ item: Item, _ folders: StemIndex) {
        if let flags = flags(item.path), flags & lockFlags != 0 { lchflags(item.path, flags & ~lockFlags) }
        removeFile(item, folders)
    }

    /// `unlink` a file: 0, or why not. A card has its tags and the like in `._<name>` beside it. macOS removes that one with it,
    /// but not when `._` and the name are more than 255 bytes, as 28 Hangul syllables of three letters are in the form of a URL
    /// (#236): it goes here then, by the form that the card knows it by. (On exFAT it leaves that of a shorter name too when an
    /// app looked for it composed first; that is left, as finding out would cost every such photo a lookup.)
    @discardableResult
    private static func removeFile(_ item: Item, _ folders: StemIndex) -> Int32 {
        guard unlink(item.path) == 0 else { return errno }
        guard item.name.utf8.count > 253 else { return 0 }
        let folder = item.url.deletingLastPathComponent()
        if folders.isCard(folder), let attributes = Item(folder.appendingPathComponent("._" + item.name, isDirectory: false)) {
            unlink(attributes.path)
        }
        return 0
    }

    /// The failure of renaming the item at `path`, saying so when it is locked.
    private static func renameFailure(_ code: Int32, _ path: String) -> PlaceFailure {
        PlaceFailure(code, hint: code == EPERM && isLocked(path) ? " (it is locked)" : "")
    }

    // MARK: Names as stored (#216)

    /// An item by its folder and its name, letter for letter as the folder stores it (or is to). `url` names it for everything
    /// else but cannot say that: a file URL holds every name decomposed (`e` and its accent), and what is made or renamed by
    /// its path is stored so. What makes, moves or removes an item here goes by `path`.
    struct Item: Equatable, Sendable {
        let url: URL
        let name: String
        /// Folder and name for a C call.
        let path: String

        /// The item `name` of `folder`, there or not.
        init(_ name: String, in folder: URL) { self.init(folder.appendingPathComponent(name, isDirectory: false), name: name) }

        /// The item at `url`, nil when there is none. One `getattrlist`.
        init?(_ url: URL) {
            guard let name = FileOperations.storedName(of: url) else { return nil }
            self.init(url, name: name)
        }

        init(_ url: URL, name: String) {
            self.url = url
            self.name = name
            path = url.deletingLastPathComponent().path + "/" + name
        }
    }

    /// The name that the item at `url` has in its folder, in the letters stored there (and the letter case); nil when there is
    /// none.
    static func storedName(of url: URL) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        // The length of what is returned (UInt32), where the name is, then the name: at most 255 UTF-16 units.
        let (name, code) = withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 4) { buffer -> (String?, Int32) in
            let start = buffer.baseAddress!
            guard getattrlist(url.path, &request, start, buffer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return (nil, errno) }
            let offset = 4 + Int(start.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self).attr_dataoffset)
            return (String(cString: (start + offset).assumingMemoryBound(to: CChar.self)), 0)
        }
        let asked = url.lastPathComponent
        // What some server or driver might call it by another name altogether goes by the one that found it.
        if let name { return name == asked || folded(name) == folded(asked) ? name : asked }
        if code == ENAMETOOLONG {
            // It fits its folder composed, but no path made of a URL: only the folder's list has it.
            let folder = url.deletingLastPathComponent().path
            return (try? FileManager.default.contentsOfDirectory(atPath: folder))?.first { $0 == asked }
        }
        return code != ENOENT && itemExists(url) ? asked : nil
    }

    /// The name of `url` in the letters its folder stores; as `url` has it when nothing is there, or when another app changed
    /// more of it since it was listed (its letter case).
    public static func letters(of url: URL) -> String {
        let asked = url.lastPathComponent
        guard let stored = storedName(of: url), stored == asked else { return asked }
        return stored
    }

    /// The folder at `path` (absolute) by a URL that keeps its letters, as `URL(fileURLWithPath:)` does not: what says how a
    /// folder is to be spelled when it is made (`makeFolder`, #228), and what `destination` takes `.` and `..` out of. Only for
    /// that, as it is not `==` to the usual one that every file in the folder has.
    private static func folderURL(_ path: String) -> URL {
        var url = URLComponents()
        (url.scheme, url.host, url.path) = ("file", "", path + "/")
        let spelled = path.utf8.contains { $0 >= 0x80 } ? url.url : nil
        return spelled ?? URL(fileURLWithPath: path, isDirectory: true)
    }

    /// `folder` with the letters that its name and those of its parents are stored in, and their letter case (`folderURL`). A
    /// lookup for each that can be spelled in two ways; an ASCII name that was reached in another case than its own stays so.
    private static func asStored(_ folder: URL) -> URL {
        folderURL(folder.pathComponents.dropFirst().reduce(into: "") { path, name in
            path += "/"
            let hasOneForm = name.utf8.allSatisfy { $0 < 0x80 }
            path += hasOneForm ? name : storedName(of: URL(fileURLWithPath: path + name, isDirectory: true)) ?? name
        })
    }

    /// Make `folder`, with the parents it misses, unless it is there: in the letters of `typed`, the same folder as `folderURL`
    /// spells it. Everything else goes by `folder`, its usual URL.
    private static func makeFolder(_ folder: URL, as typed: URL) throws {
        var st = stat(), volume = statfs()
        let code = stat(folder.path, &st) == 0 ? 0 : errno
        if code == 0, st.st_mode & S_IFMT == S_IFDIR { return }
        var path = typed.standardized.path, missing: [String] = []
        while statfs(path, &volume) != 0, errno == ENOENT, path.utf8.count > 1 {
            missing.append(path)
            path = (path as NSString).deletingLastPathComponent
        }
        // Only APFS keeps the letters it is given. Others have one way for all names, and what is made composed on an exFAT card
        // no app can delete by the name that macOS lists, until the card is put in again.
        if withUnsafeBytes(of: volume.f_fstypename, { $0.starts(with: "apfs".utf8) }) {
            // No URL reaches one whose name or whole path is too long decomposed: it is not made, nor a parent for it.
            guard code != ENAMETOOLONG, !typed.pathComponents.contains(where: isTooLong) else { throw POSIXError(.ENAMETOOLONG) }
            for path in missing.reversed() { mkdir(path, 0o777) }
        }
        // What is not there now is made as any URL spells it, or this says why not.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// The paths of `folder` and of its parents that are not there, the innermost first.
    private static func missing(_ folder: URL) -> [String] {
        var path = folder.path, missing: [String] = []
        while !itemExists(path), path.utf8.count > 1 {
            missing.append(path)
            path = (path as NSString).deletingLastPathComponent
        }
        return missing
    }

    /// No URL reaches `item`, there or not: composed its name fits the volume, decomposed it is too long.
    private static func isOutOfReach(_ item: Item) -> Bool {
        var st = stat()
        return isTooLong(item.name) && lstat(item.url.path, &st) != 0 && errno == ENAMETOOLONG
    }

    /// `name` for n = 1, else "stem n.ext".
    private static func numbered(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
    }

    /// Whether anything has this name, without following a symbolic link (a dangling link counts).
    static func itemExists(_ url: URL) -> Bool { itemExists(url.path) }

    private static func itemExists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Whether two paths name the same directory (also through symbolic links or a different letter case).
    static func isSameDirectory(_ a: URL, _ b: URL) -> Bool {
        var sa = stat(), sb = stat()
        if stat(a.path, &sa) == 0, stat(b.path, &sb) == 0 { return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino }
        return a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    // MARK: Change detection

    /// Identity and version of the item at a path (not following a symbolic link): another file, or the
    /// same file after an edit, has a different stamp. Renames and tag changes keep it.
    struct Stamp: Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        /// When the file was made (`isSameFile`).
        private let born: timespec

        init?(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            self.init(st)
        }

        init(_ st: stat) {
            device = Int64(st.st_dev)
            inode = UInt64(st.st_ino)
            size = Int64(st.st_size)
            seconds = st.st_mtimespec.tv_sec
            nanoseconds = st.st_mtimespec.tv_nsec
            born = st.st_birthtimespec
        }

        /// Whatever the device number: a card that is put in again gets another one. (`Disks` tells its card from another.)
        static func == (a: Stamp, b: Stamp) -> Bool { a.inode == b.inode && a.size == b.size && a.isSameAge(as: b) }

        /// The same file (volume and inode), edited since or not.
        func isSameItem(as other: Stamp) -> Bool { device == other.device && inode == other.inode }

        private func isSameAge(as other: Stamp) -> Bool { seconds == other.seconds && nanoseconds == other.nanoseconds }

        /// The same file for the undo of its rename (#125), edited since or not. A card put in again may come back under
        /// another device number: what has the inode, the size and the time it had is still that file. Another card in its
        /// place may have its number, and a photo with that inode: made at another instant, and of another size (the size counts
        /// too, as APFS moves the birth back when the file is given a date before it).
        func isSameFile(as other: Stamp) -> Bool {
            guard isSameItem(as: other) else { return self == other }
            return size == other.size || (born.tv_sec == other.born.tv_sec && born.tv_nsec == other.born.tv_nsec)
        }
    }

    /// The item at a path exactly as it is: its `Stamp` plus the status-change time, which also moves on a
    /// write that keeps the size and modification time, and on tag, permission and lock changes.
    // Every field is read by the synthesized == (periphery reports them as assign-only).
    struct Snapshot: Equatable {
        let stamp: Stamp
        let changeSeconds: Int
        let changeNanoseconds: Int
        /// BSD file flags (`UF_IMMUTABLE` is Finder's "Locked").
        let flags: UInt32

        init?(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            self.init(st)
        }

        init(_ st: stat) {
            stamp = Stamp(st)
            changeSeconds = st.st_ctimespec.tv_sec
            changeNanoseconds = st.st_ctimespec.tv_nsec
            flags = st.st_flags
        }

        /// The same file (volume and inode), whether or not it changed.
        func isSameItem(as other: Snapshot) -> Bool {
            stamp.isSameItem(as: other.stamp)
        }
    }

    /// The item an undo of `change` acts on (a batch's are its files').
    private static func stamp(undoing change: Change) -> Stamp? {
        switch change {
        case .trashed(_, let trashed): return Stamp(trashed.path)
        case .moved(_, let to), .copied(_, let to), .renamed(_, let to), .created(let to, _): return Stamp(to.path)
        case .tagged, .sidecar, .turned, .batch: return nil
        }
    }

    /// The item at `url`, in the Trash with the URL it is `from`; throws unless it is the one `stamp` describes. Messages say
    /// its name, never a path. The failures are permanent: that item cannot come back (but for `Work.away`).
    private static func check(_ stamp: Stamp?, at url: URL, from original: URL? = nil, missing: String, since verb: String) throws -> Item {
        let name = (original ?? url).lastPathComponent
        guard let item = Item(url) else { throw Failure("\(name) \(missing)", permanent: true) }
        if let stamp, Stamp(item.path) != stamp {
            throw Failure("\(name) was replaced or edited since it was \(verb): left as it is", permanent: true)
        }
        return item
    }

    /// The item at `url`; throws (permanently) when nothing has that name any more, e.g. before tagging it.
    static func requireItem(_ url: URL) throws -> Item {
        guard let item = Item(url) else { throw Failure("\(url.lastPathComponent) is no longer there", permanent: true) }
        return item
    }

    // MARK: Destinations

    /// Whether moving `url` into `folder` crosses volumes (a copy plus delete rather than a rename).
    /// A folder that does not exist yet is judged by its nearest existing parent.
    public static func crossesVolumes(_ url: URL, _ folder: URL) -> Bool {
        func volume(_ start: URL) -> NSObject? {
            var probe = start.standardizedFileURL
            while true {
                if let id = (try? probe.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject { return id }
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path { return nil }
                probe = parent
            }
        }
        guard !movesByCopying else { return true }
        guard let a = volume(url), let b = volume(folder) else { return false }
        return !a.isEqual(b)
    }

    /// A target is a path (rather than a slot name) when it contains "/" or starts with "~" or ".".
    public static func isPathLike(_ target: String) -> Bool {
        target.contains("/") || target.hasPrefix("~") || target.hasPrefix(".")
    }

    /// A `file.move:` / `file.copy:` / `file.copy_picks:` / `file.copy_filtered:` / `file.move_rejects:` target a binding
    /// may name: a path, `ask`, `last`, a slot of `slots`, or one of the slots 1…9, which the default keys (opt+N,
    /// opt+shift+N) name whether set or not (unset, using one says so). Any other name is a typo of a slot.
    public static func isKnownTarget(_ target: String, slots: [String: String]) -> Bool {
        isPathLike(target) || target == "ask" || target == "last" || slots[target] != nil || numberedSlots.contains(target)
    }

    private static let numberedSlots: Set<String> = Set((1...9).map(String.init))

    /// The folder for a `file.move:` / `file.copy:` target: a slot name (looked up in `slots`) or a path.
    /// `~` expands; relative paths resolve against the image's folder. The result is absolute with every
    /// `.` and `..` resolved, and keeps the letters of the target, for the folder that is made (`folderURL`: compare its path).
    /// Nil for an unknown slot or an empty target.
    public static func destination(for target: String, slots: [String: String], imageURL: URL) -> URL? {
        let raw: String
        if let slot = slots[target] { raw = slot } else if isPathLike(target) { raw = target } else { return nil }
        let expanded = expanded(raw), parent = isAbsolute(expanded) ? nil : imageURL.deletingLastPathComponent()
        guard !expanded.isEmpty else { return nil }
        guard expanded.utf8.contains(where: { $0 >= 0x80 }) else {
            return URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: parent).absoluteURL.standardizedFileURL
        }
        // The same with the letters kept. Next to the photo `..` is taken as text, before `standardizingPath`, which would follow a
        // symbolic link there: it leaves the folder that the photo was opened by, whatever lies beside the one a link leads to.
        let path = parent.map { folderURL($0.path + "/" + expanded).standardized.path } ?? expanded
        return folderURL((path as NSString).standardizingPath)
    }

    private static func expanded(_ raw: String) -> String {
        (raw.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
    }

    /// By its first byte: as Swift sees it, `/` and an accent that begins a name are one letter.
    private static func isAbsolute(_ path: String) -> Bool { path.utf8.first == UInt8(ascii: "/") }

    /// `slot`'s folder depends on the photo: `destination` resolves it against the image's folder.
    public static func isRelative(slot: String) -> Bool { !isAbsolute(expanded(slot)) }

    /// `folder/name`, or the first free "stem 2.ext", "stem 3.ext", … (Finder's "Keep Both"). A dangling
    /// symbolic link counts as taken. Moves and copies re-check atomically, so this is only a forecast.
    public static func availableURL(for name: String, in folder: URL) -> URL {
        var n = 1
        while true {
            let candidate = Item(numbered(name, n), in: folder)
            if !itemExists(candidate.path) { return candidate.url }
            n += 1
        }
    }

    /// Stat a file into an `ImageFile` (for files that come back through undo).
    public static func imageFile(at url: URL) -> ImageFile {
        var st = stat()
        let ok = stat(url.path, &st) == 0
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: ok ? Int64(st.st_size) : 0,
                         modified: ok ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : 0,
                         fileID: ok ? UInt64(st.st_ino) : 0)
    }

    /// Throws for a photo whose file is no more the one that was listed as `file` (`FileStamp`): another one has its name by now,
    /// or it was written to since, but for what `versions` knows. One that no listing has seen passes, and so does one that is
    /// gone: what is done to it says so. When that is another app's to do (`isHandedOut`), this one does.
    public static func requireAsListed(_ file: ImageFile, _ versions: OwnVersions, isHandedOut: Bool = false) throws {
        guard let now = FileStamp.read(file.url) else {
            if isHandedOut { throw Failure("\(file.name) is no longer there") }
            return
        }
        guard let listed = FileStamp(file), !versions.isSame(listed, now) else { return }
        throw Failure("\(file.name) was changed or replaced since it was \(isHandedOut ? "listed" : "selected: left as it is")")
    }

    // MARK: Finder tags

    /// English Finder label names by label number; the app passes the localized ones.
    public static let englishLabelNames = ["None", "Gray", "Green", "Purple", "Blue", "Yellow", "Red", "Orange"]
    /// `meta.label` colour → Finder label number.
    public static let labelNumbers = ["none": 0, "gray": 1, "green": 2, "purple": 3, "blue": 4, "yellow": 5,
                                      "red": 6, "orange": 7]
    public static let pickTag = "Pick"
    public static let rejectTag = "Reject"

    /// Finder keeps tags in this extended attribute: a binary plist of `"name\n<colour>"` strings.
    static let tagAttribute = "com.apple.metadata:_kMDItemUserTags"
    /// The Finder info, whose flags hold the label number (`NSURLLabelNumberKey`) in bits 1–3 of byte 9.
    static let finderInfoAttribute = "com.apple.FinderInfo"
    private static let tagAttributeName = Array(tagAttribute.utf8)
    private static let finderInfoAttributeName = Array(finderInfoAttribute.utf8)

    /// Tags with their colours (read from the attribute: `URLResourceValues.tagNames` drops colours)
    /// plus the legacy Finder label number.
    public static func tags(of url: URL) -> Tags { tags(tagEntries(atPath: url.path) ?? [], of: url) }

    /// `tags(of:)` to change them: throws when they are there and cannot be read.
    private static func readTags(of url: URL) throws -> Tags {
        do {
            return tags(try readTagEntries(atPath: url.path) ?? [], of: url)
        } catch {
            throw Failure("Cannot read the tags of \(url.lastPathComponent): \(reason(error))")
        }
    }

    private static func tags(_ entries: [String], of url: URL) -> Tags {
        var tags = Tags()
        for entry in entries {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            guard !name.isEmpty, !tags.names.contains(name) else { continue }
            tags.names.append(name)
            if parts.count > 1, let color = Int(parts[1]), color > 0 { tags.colors[name] = color }
        }
        var fresh = url
        fresh.removeAllCachedResourceValues() // URLs cache resource values within a run-loop pass
        tags.label = (try? fresh.resourceValues(forKeys: [.labelNumberKey]))?.labelNumber ?? 0
        return tags
    }

    /// The raw entries of the tag attribute (`"name\n<colour>"`, or a bare name); nil when the file has none. One
    /// `getxattr` into a stack buffer: an untagged file costs a single failed call.
    static func tagEntries(atPath path: String) -> [String]? {
        guard let data = tagData(atPath: path), !data.isEmpty else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
    }

    /// `tagEntries(atPath:)`, nil only for a file that has none: throws when it has some that cannot be read.
    private static func readTagEntries(atPath path: String) throws -> [String]? {
        guard let data = tagData(atPath: path) else {
            let code = errno
            guard code == ENOATTR else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            return nil
        }
        guard !data.isEmpty else { return nil }
        let entries = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        guard let entries else { throw CocoaError(.propertyListReadCorrupt) }
        return entries
    }

    /// The bytes of the tag attribute; nil, with `errno`, when it cannot be read or there is none.
    private static func tagData(atPath path: String) -> Data? {
        withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 8) { buffer in
            let size = getxattr(path, tagAttribute, buffer.baseAddress, buffer.count, 0, 0)
            if size >= 0 { return Data(bytes: buffer.baseAddress!, count: size) }
            guard errno == ERANGE else { return nil }
            // Larger than the buffer (hundreds of tags): ask for the size, then read it.
            let needed = getxattr(path, tagAttribute, nil, 0, 0, 0)
            guard needed > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: needed)
            guard getxattr(path, tagAttribute, &bytes, needed, 0, 0) == needed else { return nil }
            return Data(bytes)
        }
    }

    /// Finder's label number of the item at `path` (1–7; 0: none), from its Finder info: what `NSURLLabelNumberKey`
    /// reads and writes, and all a label set that way carries (another app's, or one from an older system).
    static func finderLabel(atPath path: String) -> Int {
        var info: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        let size = withUnsafeMutableBytes(of: &info) {
            getxattr(path, finderInfoAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard size == MemoryLayout.size(ofValue: info) else { return 0 }
        return withUnsafeBytes(of: &info) { Int($0[9] >> 1) & 7 }
    }

    /// What the folder-wide read takes from the attributes of the item at `path`: the tag attribute's entries (nil:
    /// none) and Finder's label number (0: none). One `listxattr` says which of the two it has, and most files have
    /// neither. On a file with other attributes (`com.apple.provenance`, which macOS gives most files now) a `getxattr`
    /// of one it lacks costs five times a `listxattr` (5,000 such files: 23 → 4 ms on APFS, macOS 26); on a file
    /// without any, the same. nil: no item is there.
    static func tagAttributes(atPath path: String) -> (entries: [String]?, label: Int)? {
        var isGone = false
        // nil: more names than the buffer holds, and both are read.
        let has: (tags: Bool, info: Bool)? = withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 8) { buffer in
            let size = listxattr(path, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, 0)
            guard size >= 0 else {
                isGone = errno == ENOENT
                return errno == ERANGE ? nil : (false, false)  // gone, or a volume without them
            }
            var has = (tags: false, info: false)
            var start = 0
            for end in 0..<size where buffer[end] == 0 {
                let name = UnsafeRawBufferPointer(rebasing: buffer[start..<end])
                if same(name, tagAttributeName) {
                    has.tags = true
                } else if same(name, finderInfoAttributeName) {
                    has.info = true
                }
                start = end + 1
            }
            return has
        }
        guard !isGone else { return nil }
        let (tags, info) = has ?? (true, true)
        let entries = tags ? tagEntries(atPath: path) : nil, label = info ? finderLabel(atPath: path) : 0
        // Listed and then not found: it may have gone in between (a rename, #264).
        if (tags && entries == nil) || (info && label == 0), access(path, F_OK) != 0, errno == ENOENT { return nil }
        return (entries, label)
    }

    /// The attribute name `listxattr` listed is `wanted`.
    private static func same(_ name: UnsafeRawBufferPointer, _ wanted: [UInt8]) -> Bool {
        name.count == wanted.count
            && wanted.withUnsafeBytes { memcmp(name.baseAddress!, $0.baseAddress!, name.count) == 0 }
    }

    /// Whether the item at `url` carries the tag "Pick" (`meta.flag:pick`).
    public static func isPicked(_ url: URL) -> Bool {
        tagEntries(atPath: url.path).map { marks(ofTags: $0, star: "★").pick } ?? false
    }

    /// Whether the item at `url` carries the tag "Reject" (`meta.flag:reject`): one `getxattr`.
    public static func isRejected(_ url: URL) -> Bool {
        tagEntries(atPath: url.path).map { marks(ofTags: $0, star: "★").reject } ?? false
    }

    /// What the cull counter and the filter read in tag names (`"name"`, or an attribute entry `"name\n<colour>"`): the
    /// tags "Pick" and "Reject", a rating of 1–5 stars spelled with `star` (or ★, the default star), and the colours of
    /// the entries (a name alone has none: `marks(of:star:)` reads the colours of `tags(of:)`). The attribute's entries
    /// decode to bridged strings, on which the first and last UTF-16 units, equality and prefix tests are cheap and
    /// splitting at the newline is not.
    public static func marks(ofTags tags: [String], star: Character) -> CullMarks {
        var marks = CullMarks()
        for entry in tags {
            switch entry.utf16.first {
            case 0x50 where entry == pickTag || entry.hasPrefix(pickEntryPrefix):  // P
                marks.pick = true
            case 0x52 where entry == rejectTag || entry.hasPrefix(rejectEntryPrefix):  // R
                marks.reject = true
            default:
                if marks.rating == 0 { marks.rating = rating(ofTag: entry, star: star) }
            }
            marks.labels.formUnion(color(ofEntry: entry))
        }
        return marks
    }

    /// `marks(ofTags:star:)` of tags as `tags(of:)` reads them and the actions write them: the names, with the colours
    /// apart, and the label number's colour, as the folder-wide read counts it (`marks(of:star:)`).
    public static func marks(of tags: Tags, star: Character) -> CullMarks {
        var marks = Self.marks(ofTags: tags.names, star: star)
        for name in tags.names {
            if let color = tags.colors[name] { marks.labels.formUnion(ColorLabels(number: color)) }
        }
        marks.labels.formUnion(ColorLabels(number: tags.label))
        return marks
    }

    /// The colour of an attribute entry `"name\n<colour>"` (Finder's label numbers 1–7): none for a bare name, a tag
    /// without one (`"Pick\n0"`) or an entry without a name (which `tags(of:)` skips). The last two UTF-16 units.
    static func color(ofEntry entry: String) -> ColorLabels {
        let units = entry.utf16
        guard let last = units.last, last >= 0x31, last <= 0x37,
              let newline = units.index(units.endIndex, offsetBy: -2, limitedBy: units.startIndex),
              newline > units.startIndex, units[newline] == 0x0A else { return [] }
        return ColorLabels(number: Int(last) - 0x30)
    }

    private static let pickEntryPrefix = pickTag + "\n"
    private static let rejectEntryPrefix = rejectTag + "\n"

    /// The stars of a rating tag (`"★★★"`, or the entry `"★★★\n0"`): 1–5 copies of `star`, or of ★; 0 for any other.
    static func rating(ofTag entry: String, star: Character) -> Int {
        // One UTF-16 unit rules out the other tags (words, mostly): cheap on a bridged string, where `first` is not.
        guard let unit = entry.utf16.first, unit == star.utf16.first || unit == 0x2605,
              let first = entry.first, first == star || first == "★" else { return 0 }
        var count = 0
        for character in entry {
            if character == "\n" { break }
            guard character == first, count < 5 else { return 0 }
            count += 1
        }
        return count
    }

    /// The marks of each of `files` (`marks(ofTags:star:)`, with the colour of Finder's label number, which a label set
    /// through `NSURLLabelNumberKey` alone carries): a list of each file's attributes, and a read of those it has
    /// (`tagAttributes(atPath:)`), four files at a time (more lanes only contend in the file system). Thread-safe; slow
    /// on a large folder (≈ 1–4 µs per file), so never call it on the main thread. `sidecars` (`[rating] xmp`, #108): a
    /// camera RAW's rating in its XMP sidecar too, a RAW+JPEG pair's its RAW's (`XMPSidecar.subject(of:)`,
    /// `rating(for:)`: one `open` for a RAW without one). `place`: where a rename (#125) may have taken a listed file
    /// meanwhile, asked only for one that is gone (or a RAW without a sidecar).
    public static func marks(of files: [ImageFile], star: Character, sidecars: Bool = false,
                             place: @Sendable (URL) -> URL = { $0 }) -> [CullMarks] {
        marksFound(of: files, star: star, sidecars: sidecars, place: place).map { $0 ?? CullMarks() }
    }

    /// `marks(of:star:sidecars:place:)`, nil for a file that was not where it was looked for, which says nothing of it: a
    /// rename may have taken it that `place` did not know of yet (#264).
    private static func marksFound(of files: [ImageFile], star: Character, sidecars: Bool,
                                   place: @Sendable (URL) -> URL) -> [CullMarks?] {
        guard !files.isEmpty else { return [] }
        let marks = UnsafeMutableBufferPointer<CullMarks?>.allocate(capacity: files.count)
        marks.initialize(repeating: nil)
        defer { marks.deallocate() }
        /// What `read` finds of the file listed at `url`, wherever a rename takes it.
        func reading<T>(_ url: URL, _ read: (URL) -> T?) -> T? {
            var at = url
            while true {
                if let found = read(at) { return found }
                let now = place(url)
                if now == at { return nil }
                at = now
            }
        }
        let lanes = min(4, files.count)
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            for i in files.count * lane / lanes ..< files.count * (lane + 1) / lanes {
                guard let (tags, label) = reading(files[i].url, { tagAttributes(atPath: $0.path) }) else { continue }
                var found = tags.map { self.marks(ofTags: $0, star: star) } ?? CullMarks()
                if label != 0 { found.labels.formUnion(ColorLabels(number: label)) }
                if sidecars, let raw = XMPSidecar.subject(of: files[i]), let stars = reading(raw, XMPSidecar.rating(for:)) {
                    found.fileRating = Int8(stars)
                    found.fromSidecar = true
                }
                marks[i] = found
            }
        }
        return Array(marks)
    }

    /// The picks of `listing`, with its rejects, ratings and colours (`star`: `[rating] star`) for the cull counter and
    /// the filter. A file of the folder's previous read (`previous`, as listed then; `known`: what is known of those files
    /// now) keeps what is known of it while its size, modification time and inode are the same (writing a tag changes
    /// none of them). The others are read (`marks(of:star:)`): new files, files another app rewrote (an editor's save can
    /// drop the tags) and the `unknown` ones (a file moved out of the folder may come back), so a new listing of the
    /// folder reads only what changed. One that is not found keeps what is known too, and an `unknown` one that is
    /// the same the rating found in the file itself, of which the tags say nothing. A JPEG that came to a RAW of the read
    /// before gets that one's tags (`copyTags`), but for the `settled` RAWs: each gives them once, and one that was in a pair
    /// before never, as the marks of the pair since went to its JPEG alone. `sidecars`: the camera RAWs' XMP sidecar ratings
    /// too (`[rating] xmp`, #108); `place` as in `marks(of:star:sidecars:place:)`. Thread-safe; call it off the main thread.
    public static func readPicks(of listing: [ImageFile], previous: [ImageFile] = [], known: PickSet = PickSet(),
                                 unknown: Set<URL> = [], settled: Set<URL> = [], star: String = "★", sidecars: Bool = false,
                                 place: @Sendable (URL) -> URL = { $0 }) -> PicksRead {
        var found: [(file: ImageFile, marks: CullMarks)] = []
        var unread: [ImageFile] = []
        var before = [URL: ImageFile](minimumCapacity: previous.count)
        for file in previous { before[file.url] = file }
        func isTheSame(_ file: ImageFile) -> Bool {
            guard let old = before[file.url] else { return false }
            return old.byteSize == file.byteSize && old.modified == file.modified && old.fileID == file.fileID
        }
        if previous.isEmpty {
            unread = listing
        } else {
            for file in listing {
                if isTheSame(file), !unknown.contains(file.url) {
                    let marks = known.marks(of: file)
                    if !marks.isEmpty { found.append((file, marks)) }
                } else {
                    unread.append(file)
                }
            }
        }
        let read = marksFound(of: unread, star: star.first ?? "★", sidecars: sidecars, place: place)
        var given: Set<URL> = [], newlySettled: Set<URL> = []
        lazy var paired = Set(previous.lazy.compactMap(\.pairedRAW))
        for (file, tags) in zip(unread, read) {
            if !previous.isEmpty, ImageFile.isRAW(file.name), paired.contains(file.url) { newlySettled.insert(file.url) }
            // Asked by the name it was looked for: by now it may be back at the one listed.
            guard var marks = tags else {
                let before = known.marks(of: file)
                if !before.isEmpty { found.append((file, before)) }
                continue
            }
            if isTheSame(file) {
                let before = known.marks(of: file)
                if !before.fromSidecar { marks = marks.keepingFileRating(of: before) }
            } else if let raw = file.pairedRAW, before[raw] != nil, !settled.contains(raw), copyTags(of: raw, to: file.url) {
                marks = known.marks(of: raw).keepingFileRating(of: marks)
                given.insert(file.url)
                newlySettled.insert(raw)
            }
            guard marks.isEmpty else { found.append((file, marks)); continue }
            // None on a file that is not there now (its share hung up right after a rename, #125) says nothing of it.
            let before = known.marks(of: file)
            if !before.isEmpty, access(place(file.url).path, F_OK) != 0 { found.append((file, before)) }
        }
        return PicksRead(marks: PickSet(read: found), listing: listing, read: unread.count, given: given, settled: newlySettled)
    }

    /// A camera RAW was a photo of its own until its JPEG came, from the other card (#131), and the pair (#107) has the JPEG's
    /// tags: a JPEG that comes without any gets those of the RAW. False when there is nothing to give, or it has its own.
    private static func copyTags(of raw: URL, to jpeg: URL) -> Bool {
        let tags = tags(of: raw)
        guard !tags.names.isEmpty, tagEntries(atPath: jpeg.path) == nil else { return false }
        return (try? write(tags, to: jpeg)) != nil
    }

    /// Write the tag attribute the way Finder does (so colour tags show their colour), then the label number, unless the file
    /// has it (`label` false).
    static func write(_ tags: Tags, to url: URL, label: Bool = true) throws {
        beforeTagging?(url)
        let path = url.path
        if tags.names.isEmpty {
            if removexattr(path, tagAttribute, 0) != 0, errno != ENOATTR {
                throw Failure("Cannot tag \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
        } else {
            let entries = tags.names.map { "\($0)\n\(tags.colors[$0] ?? 0)" }
            let data: Data
            do {
                data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
            } catch {
                throw Failure("Cannot tag \(url.lastPathComponent): \(reason(error))")
            }
            let result = data.withUnsafeBytes { setxattr(path, tagAttribute, $0.baseAddress, data.count, 0, 0) }
            if result != 0 { throw Failure("Cannot tag \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        }
        guard label else { return }
        beforeTagging?(url)
        do {
            try (url as NSURL).setResourceValue(tags.label, forKey: .labelNumberKey)
        } catch {
            throw Failure("Cannot label \(url.lastPathComponent): \(reason(error))")
        }
    }

    /// Throws what writing its tags would.
    private static func requireTaggable(_ url: URL) throws {
        guard access(url.path, _WEXT_OK) != 0 else { return }
        throw Failure("Cannot tag \(url.lastPathComponent): \(String(cString: strerror(errno)))")
    }

    /// `write` in place of the tags `before`, which stay whole when the label cannot be written: its names go first.
    private static func replace(_ before: Tags, with after: Tags, of url: URL) throws {
        do {
            try write(after, to: url, label: before.label != after.label)
        } catch {
            try? write(before, to: url, label: false)
            throw error
        }
    }

    /// Rating `stars` (0 clears) as one tag of that many `star` characters, replacing any previous rating tag.
    public static func rating(_ stars: Int, star: String, in tags: Tags) -> Tags {
        var out = tags
        out.names.removeAll { isRatingTag($0, star: star) }
        if stars > 0 { out.names.append(String(repeating: star, count: stars)) }
        return out
    }

    /// The rating stored in `tags` (0 when none).
    public static func rating(of tags: Tags, star: String) -> Int {
        tags.names.first { isRatingTag($0, star: star) }?.count ?? 0
    }

    static func isRatingTag(_ name: String, star: String) -> Bool {
        !name.isEmpty && (name.allSatisfy { String($0) == star } || name.allSatisfy { $0 == "★" })
    }

    /// Colour label (`none` clears), as the label number plus the (localized) colour tag name.
    public static func label(_ color: String, in tags: Tags, labelNames: [String] = englishLabelNames) -> Tags {
        var out = tags
        let colorNames = Set((labelNames.dropFirst() + englishLabelNames.dropFirst()).map { $0.lowercased() })
        out.names.removeAll { colorNames.contains($0.lowercased()) }
        out.colors = out.colors.filter { out.names.contains($0.key) }
        let number = labelNumbers[color] ?? 0
        if number > 0 {
            let name = number < labelNames.count ? labelNames[number] : englishLabelNames[number]
            out.names.append(name)
            out.colors[name] = number
        }
        out.label = number
        return out
    }

    /// `pick` / `reject` as the tags "Pick" / "Reject" (mutually exclusive); `none` clears both.
    public static func flag(_ flag: String, in tags: Tags) -> Tags {
        var out = tags
        out.names.removeAll { $0 == pickTag || $0 == rejectTag }
        if flag == "pick" { out.names.append(pickTag) }
        if flag == "reject" { out.names.append(rejectTag) }
        return out
    }

    // MARK: exec templates

    /// `exec:` placeholders and the environment variables that carry their values.
    public static let execVariables: [String: String] = [
        "path": "PEEKABOO_PATH", "dir": "PEEKABOO_DIR", "name": "PEEKABOO_NAME", "stem": "PEEKABOO_STEM",
        "ext": "PEEKABOO_EXT", "index": "PEEKABOO_INDEX", "count": "PEEKABOO_COUNT",
    ]

    /// POSIX shell single-quoting: `it's` → `'it'\''s'`.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The values of the placeholders for the image `file` (the `index`-th, 0-based, of `count`), keyed by
    /// environment variable: `PEEKABOO_PATH`, `_DIR`, `_NAME`, `_STEM`, `_EXT`, `_INDEX` (1-based), `_COUNT`.
    /// The name is the one the folder stores, letter for letter (#216).
    public static func execEnvironment(file: URL, index: Int, count: Int) -> [String: String] {
        let item = Item(file, name: letters(of: file)), name = item.name as NSString
        return [
            "PEEKABOO_PATH": item.path, "PEEKABOO_DIR": file.deletingLastPathComponent().path, "PEEKABOO_NAME": item.name,
            "PEEKABOO_STEM": name.deletingPathExtension, "PEEKABOO_EXT": name.pathExtension,
            "PEEKABOO_INDEX": String(index + 1), "PEEKABOO_COUNT": String(count),
        ]
    }

    /// The placeholders whose values are digits only, so they may stand bare in `$((…))`.
    private static let numericExecVariables: Set<String> = ["PEEKABOO_INDEX", "PEEKABOO_COUNT"]

    /// The shell command for an `exec:` template: each placeholder becomes a reference to its environment
    /// variable, quoted for where it stands — `"${PEEKABOO_PATH}"` in plain text, `${PEEKABOO_PATH}` inside
    /// `"…"`, `'"${PEEKABOO_PATH}"'` inside `'…'`, `'"${PEEKABOO_PATH}"$'` inside bash's `$'…'` — so a value is
    /// always exactly one word and is never parsed as shell code. In `$((…))`, where quotes are a syntax error,
    /// `{index}` and `{count}` (digits only) stand bare and the others stay quoted, so the shell refuses them
    /// rather than evaluate file names as arithmetic. No file-derived text goes into the command: run it with
    /// `execEnvironment(…)`. `\{path}` and `${path}` are left alone.
    public static func execCommand(_ template: String) -> String {
        enum Context: Equatable {
            case plain, single, double, backtick, command(depth: Int)
            /// bash's `$'…'`: `\` escapes the next character, `'` ends it.
            case ansi
            /// `$((…))`; `depth` counts the parentheses open inside it.
            case arithmetic(depth: Int)
        }
        let chars = Array(template)
        var stack: [Context] = [.plain]
        var out = ""
        var i = 0
        /// At the "(" after a "$": `$((` opens an arithmetic expansion, `$(` a command substitution.
        func openSubstitution() {
            if i + 1 < chars.count, chars[i + 1] == "(" {
                out += "(("
                i += 2
                stack.append(.arithmetic(depth: 0))
            } else {
                out.append("(")
                i += 1
                stack.append(.command(depth: 0))
            }
        }
        while i < chars.count {
            let c = chars[i]
            let context = stack[stack.count - 1]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c == "{", i == 0 || chars[i - 1] != "$", let close = chars[i...].firstIndex(of: "}"),
               let variable = execVariables[String(chars[(i + 1)..<close])] {
                switch context {
                case .single: out += "'\"${\(variable)}\"'"
                case .ansi: out += "'\"${\(variable)}\"$'"
                case .double: out += "${\(variable)}"
                case .arithmetic where numericExecVariables.contains(variable): out += "${\(variable)}"
                default: out += "\"${\(variable)}\""
                }
                i = close + 1
                continue
            }
            out.append(c)
            i += 1
            switch context {
            case .single:
                if c == "'" { stack.removeLast() }
            case .ansi:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "'" {
                    stack.removeLast()
                }
            case .double:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "\"" {
                    stack.removeLast()
                } else if c == "$", next == "(" {
                    openSubstitution()
                } else if c == "`" {
                    stack.append(.backtick)
                }
            case .plain, .backtick, .command, .arithmetic:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "'" {
                    stack.append(.single)
                } else if c == "\"" {
                    stack.append(.double)
                } else if c == "$", next == "'" {
                    out.append("'")
                    i += 1
                    stack.append(.ansi)
                } else if c == "$", next == "(" {
                    openSubstitution()
                } else if c == "`" {
                    if context == .backtick { stack.removeLast() } else { stack.append(.backtick) }
                } else if case .command(let depth) = context, c == "(" || c == ")" {
                    stack.removeLast()
                    if c == "(" { stack.append(.command(depth: depth + 1)) }
                    else if depth > 0 { stack.append(.command(depth: depth - 1)) }
                } else if case .arithmetic(let depth) = context {
                    if c == "(" || c == ")" { stack.removeLast() }
                    if c == "(" {
                        stack.append(.arithmetic(depth: depth + 1))
                    } else if c == ")", depth > 0 {
                        stack.append(.arithmetic(depth: depth - 1))
                    } else if c == ")", next == ")" {
                        out.append(")")
                        i += 1
                    }
                    // Here `#` separates a base from its digits (16#ff); it never starts a comment.
                } else if c == "#", i == 1 || " \t\n;&|(".contains(chars[i - 2]) {
                    // A comment runs to the end of the line.
                    while i < chars.count, chars[i] != "\n" {
                        out.append(chars[i])
                        i += 1
                    }
                }
            }
        }
        return out
    }

    /// Run `command` with `/bin/sh -c` on a background queue; stdout is discarded. `environment` is added
    /// to the app's environment. `completion` gets the exit status and the tail of stderr, on an arbitrary queue.
    public static func run(_ command: String, environment: [String: String] = [:],
                           completion: (@Sendable (Int32, String) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, stderr) = runAndWait(command, environment: environment)
            completion?(status, stderr)
        }
    }

    /// Run `command` with `/bin/sh -c` on the calling thread, as `run` does, and return its exit status (-1: it could not
    /// start) and the tail of its stderr. The shell and what it starts run at `qos` (a `Process` does not inherit the
    /// calling queue's); `started` gets the process once it runs, e.g. to `terminate` it.
    static func runAndWait(_ command: String, environment: [String: String], qos: QualityOfService = .default,
                           started: (Process) -> Void = { _ in }) -> (status: Int32, stderr: String) {
        let process = Process()
        process.qualityOfService = qos
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A `Process` decomposes the command and the environment it hands on. What is not ASCII goes there spelled in ASCII, and
        // the shell gives it its letters (#216).
        func spelled(_ text: String) -> String {
            "$(printf %b '" + text.utf8.map { "\\0" + String($0 >> 6) + String($0 >> 3 & 7) + String($0 & 7) }.joined() + "')"
        }
        func isASCII(_ text: String) -> Bool { text.utf8.allSatisfy { $0 < 0x80 } }
        // The `x` keeps a line break at the end of a value, which `$(…)` drops.
        let letters = environment.filter { !isASCII($0.value) }.map { "\($0)=\(spelled($1 + "x")); \($0)=${\($0)%x}; " }.joined()
        process.arguments = ["-c", letters + (isASCII(command) ? command : "eval \"\(spelled(command))\"")]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return (-1, "\(error)")
        }
        started(process)
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: stderr.suffix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Stop a command `runAndWait` started, and everything it started: SIGTERM to its process group (a `Process` leads
    /// its own), so that `sh -c 'a; b'` ends with its children, not after them. Call it only while `runAndWait` still waits
    /// for it (the group then still exists: its pid names no other process).
    public static func terminate(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        killpg(pid, SIGTERM)
    }

    /// What `execAll` did.
    public struct ExecBatch: Equatable, Sendable {
        /// Files the command ran on and exited 0.
        public var succeeded = 0
        /// Why each other run failed, e.g. `IMG_0042.jpg: exit status 1` or `IMG_0042.jpg: sips: Error 13`.
        public var failures: [String] = []
        /// Files not reached because `stop` said so (Esc).
        public var stopped = 0

        public init() {}
    }

    /// Run an `exec:` template on each of `files`, one after another on the calling thread (run it off the main thread),
    /// each waited for and run at utility QoS, so that its reads and writes yield to the viewer's decodes: `{index}` is its
    /// place among them (1-based) and `{count}` their number, so that `exec:sips -Z 2048 {path} --out
    /// ~/Desktop/{index}-{name}` numbers the outputs (#124). `stop` is asked before each file; `running` gets each command's
    /// process while it runs and nil after it, so that a stop can `terminate` it (a command that failed once `stop` said
    /// so counts as stopped); `progress` gets the number of files done after each one. `check` as `trashAll`'s. What a command
    /// makes of its file goes to `versions`.
    public static func execAll(_ template: String, files: [URL], versions: OwnVersions = OwnVersions(),
                               check: (Int) throws -> Void = { _ in }, stop: () -> Bool = { false },
                               running: (Process?) -> Void = { _ in },
                               progress: (Int) -> Void = { _ in }) -> ExecBatch {
        let command = execCommand(template)
        var result = ExecBatch()
        for (i, file) in files.enumerated() {
            if stop() {
                result.stopped = files.count - i
                break
            }
            do {
                try check(i)
            } catch {
                result.failures.append("\(error)")
                progress(i + 1)
                continue
            }
            let (status, stderr) = versions.follow(file) {
                runAndWait(command, environment: execEnvironment(file: file, index: i, count: files.count), qos: .utility,
                           started: running)
            }
            running(nil)
            if status != 0, stop() {
                result.stopped = files.count - i
                break
            }
            if status == 0 {
                result.succeeded += 1
            } else {
                result.failures.append("\(file.lastPathComponent): \(stderr.isEmpty ? "exit status \(status)" : stderr)")
            }
            progress(i + 1)
        }
        return result
    }

    /// Run an `exec:` template for the image `file` (the `index`-th, 0-based, of `count`): the command
    /// from `execCommand`, the values in the environment. Returns the command (for logs: it holds no file names).
    @discardableResult
    public static func runExec(_ template: String, file: URL, index: Int, count: Int,
                               completion: (@Sendable (Int32, String) -> Void)? = nil) -> String {
        let command = execCommand(template)
        run(command, environment: execEnvironment(file: file, index: index, count: count), completion: completion)
        return command
    }
}
