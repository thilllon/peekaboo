import Darwin
import Foundation

/// A card, or another folder, that photos are imported from (#131). It is only ever read: nothing is written to it, renamed on it
/// or deleted from it, and not even an access time changes (`withoutAccessTimes`).
public struct ImportSource: Equatable, Sendable {
    /// The card's volume, or the folder.
    public let root: URL
    /// The folder's name: `EOS_DIGITAL 1` for a second card of that name; with its parent's where two sources share one (`apart`).
    /// The report names files after it.
    public private(set) var name: String
    /// A card that was found (`cards`): the folders cameras write are read, not every one.
    public let isCard: Bool
    /// What `{card}` stands for: the volume's own name, else the folder's.
    let label: String
    /// Of `root`, when it was found: a card taken out leaves another there, or nothing.
    var device: dev_t

    private init(_ root: URL, isCard: Bool, label: String? = nil, device: dev_t) {
        self.root = root
        name = root.lastPathComponent
        self.isCard = isCard
        self.label = label.flatMap { $0.isEmpty ? nil : $0 } ?? name
        self.device = device
    }

    /// The folder at `folder`, nil when none is there. All of it is read, also when it holds a `DCIM`: nothing says that the photos
    /// beside that are no part of what the user chose.
    public init?(folder: URL) {
        guard let device = Self.look(folder.path).device else { return nil }
        self.init(folder, isCard: false, device: device)
    }

    /// The source as it is now: its disk may have come back under another device number since it was found. To be asked before each
    /// listing, so that `isThere` speaks of what was listed. Asks its volume: not on the main thread.
    public func refreshed() -> ImportSource {
        var now = self
        if let device = Self.look(root.path).device { now.device = device }
        return now
    }

    /// `sources`, with names that tell them apart: two folders called `DCIM` are `Canon/DCIM` and `Nikon/DCIM`.
    public static func apart(_ sources: [ImportSource]) -> [ImportSource] {
        let paths = sources.map { $0.root.path.split(separator: "/") }
        return sources.indices.map { n in
            var source = sources[n], count = 1
            while count < paths[n].count, paths.indices.contains(where: { $0 != n && paths[$0].suffix(count) == paths[n].suffix(count) }) {
                count += 1
            }
            if count > 1 { source.name = paths[n].suffix(count).joined(separator: "/") }
            return source
        }
    }

    /// The cards among `volumes` (`AppInstall.mountedVolumes`). None but these is touched, not even by a lookup: a local volume
    /// under `root` that no other person mounted; which `disk` (DiskArbitration, which reads nothing) says is no disk image, and
    /// whose media comes out or whose file system is a camera's (some fast readers call their cards fixed disks). Then one
    /// lookup finds the `DCIM`. It may have macOS ask for Removable Volumes: never on the main thread, and only once the user
    /// wants to import. A card that macOS keeps from Peekaboo is one too: its listing says so.
    public static func cards(in volumes: [AppInstall.Volume], under root: String = "/Volumes/", user: uid_t = getuid(),
                             disk: (URL) -> DiskDescription?) -> [ImportSource] {
        volumes.compactMap { volume in
            // (Accounts of people are 501 and up: macOS mounts some volumes itself.)
            guard volume.isLocal, volume.url.path.hasPrefix(root), volume.owner < 501 || volume.owner == user,
                  let disk = disk(volume.url), !disk.isDiskImage, disk.isRemovable || ["exfat", "msdos"].contains(disk.fileSystem),
                  let device = look(volume.url.path).device else { return nil }
            let photos = look(volume.url.path + "/DCIM")
            guard photos.device != nil || photos.error == EPERM || photos.error == EACCES else { return nil }
            return ImportSource(volume.url, isCard: true, label: disk.volumeName, device: device)
        }
    }

    /// The device of the folder at `path`, or why there is none. A link to one is none.
    private static func look(_ path: String) -> (device: dev_t?, error: Int32) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return (nil, errno) }
        return st.st_mode & S_IFMT == S_IFDIR ? (st.st_dev, 0) : (nil, ENOTDIR)
    }

    /// It is still what was found: a card that was taken out leaves nothing at its place, or a folder of another device.
    var isThere: Bool { Self.look(root.path).device == device }

    /// `folder`, there or not, is this source's or inside it, by whatever path it is reached.
    public func holds(_ folder: URL) -> Bool {
        var own = stat(), st = stat()
        guard stat(root.path, &own) == 0 else { return false }
        var path = folder.path
        while stat(path, &st) != 0, path.utf8.count > 1 { path = (path as NSString).deletingLastPathComponent }
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        path = String(cString: resolved)
        while true {
            if stat(path, &st) == 0, st.st_dev == own.st_dev, st.st_ino == own.st_ino { return true }
            guard path.utf8.count > 1 else { return false }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    // MARK: Files

    /// What a source holds: its files by folder and name, so that a shot's are neighbours, and the folders that could not be
    /// listed, each with the reason (`EOS_DIGITAL/DCIM/101CANON: Input/output error`): what they hold is not imported.
    public struct Listing: Equatable, Sendable {
        public let files: [ImageFile]
        public let unread: [String]
        /// Of all files.
        public let bytes: Int64

        public init(files: [ImageFile] = [], unread: [String] = []) {
            self.files = files
            self.unread = unread
            bytes = files.reduce(0) { $0 + $1.byteSize }
        }
    }

    /// For tests: what the disk says of a folder, instead of what it does.
    nonisolated(unsafe) static var identity: ((URL) -> (device: Int64, inode: UInt64))?

    /// Where cameras write: photos, and the clips of Sony's and of the AVCHD ones.
    private static let cameraFolders = ["DCIM", "PRIVATE/M4ROOT/CLIP", "PRIVATE/AVCHD/BDMV/STREAM"]

    /// Every visible file of a card's `DCIM` and clip folders, or of a folder and its subfolders: not only what Peekaboo can
    /// show, as what it does not know may still belong to the shoot. Without symbolic links and packages (a Photos library), and
    /// without two lists that some cameras keep beside the photos in `DCIM`, which mean nothing off the card. Throws a `POSIXError`
    /// when the source itself cannot be listed; nil once `isStopped` says so. Reads the disk: never on the main thread.
    public func list(isStopped: () -> Bool = { false }) throws -> Listing? {
        /// A folder, whatever its path: every volume counts its own from the same numbers.
        struct Identity: Hashable { let device: Int64, inode: UInt64 }
        return try Self.withoutAccessTimes {
            var pending: [URL] = [], all: [ImageFile] = [], unread: [String] = []
            var seen: [Identity: URL] = [:], packages: [String: Bool] = [:]
            if isCard {
                for name in Self.cameraFolders {
                    let folder = root.appendingPathComponent(name, isDirectory: true)
                    if Self.look(folder.path).device != nil || name == "DCIM" { pending.append(folder) }
                }
            } else {
                pending.append(root)
            }
            let first = pending[0]
            pending.reverse()
            while let folder = pending.popLast() {
                if isStopped() { return nil }
                var found: FolderScanner.FolderEntries? = .init()
                let files: [ImageFile]
                do {
                    files = try FolderScanner.listBulk(folder, entries: &found, links: false)
                        ?? FolderScanner.listWithFileManager(folder, entries: &found, links: false)
                } catch {
                    guard folder != first, isThere else { throw error }
                    unread.append("\(title(of: folder)): \(FileOperations.reason(error))")
                    continue
                }
                guard let found else { continue }
                // A damaged card's folder may hold itself: left out, and said, unless there is nothing in it.
                let (device, inode) = Self.identity?(folder) ?? (found.device, found.inode), identity = Identity(device: device, inode: inode)
                if let same = seen[identity] {
                    if !files.isEmpty || !found.subfolders.isEmpty {
                        unread.append("\(title(of: folder)): it is the same folder as \(title(of: same))")
                    }
                    continue
                }
                seen[identity] = folder
                let isCameras = folder.pathComponents.contains { $0.caseInsensitiveCompare("DCIM") == .orderedSame }
                all += files.filter { !isCameras || !Self.isCameraList($0.name) }.sorted { $0.name < $1.name }
                let place = FolderTree.Place(url: folder, relative: "", depth: 0)
                let names = FolderTree.children(found.subfolders, of: place, rules: .init(.init(), rootPaths: []), packages: &packages)
                for name in names.reversed() { pending.append(folder.appendingPathComponent(name, isDirectory: true)) }
            }
            return Listing(files: all, unread: unread)
        }
    }

    /// Nikon's and Canon's lists of what is on the card.
    private static func isCameraList(_ name: String) -> Bool {
        let name = name.lowercased()
        return name == "nc_fllst.dat" || name.hasSuffix(".ctg")
    }

    /// How the report names a file or folder of it: `EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3`.
    func title(of url: URL) -> String {
        let path = url.path, own = root.path + "/"
        return name + "/" + (path.hasPrefix(own) ? String(path.dropFirst(own.count)) : url.lastPathComponent)
    }

    /// Runs `body`, all of it on this thread, with the reads of the thread leaving the access times of files and folders alone.
    static func withoutAccessTimes<T>(_ body: () throws -> T) rethrows -> T {
        let before = getiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, max(before, IOPOL_ATIME_UPDATES_DEFAULT)) }
        return try body()
    }
}
