import Darwin
import Foundation
import IOKit

/// The disk that a folder is on which photos are copied to (#131), as macOS knows it: nothing on it is read.
public struct ImportDisk: Equatable, Sendable {
    /// Its name, as Finder shows it.
    public var name: String
    /// Its volume's own number, which it got when it was formatted; nil when it has none (some servers).
    public var volume: String?
    /// The same for volumes that share their free space: those of one APFS container.
    public var pool: String
    /// What an import can take there, in blocks of `block` bytes.
    public var free: Int64
    public var block: Int64
    public var isReadOnly: Bool
    /// The drives it lies on, by their numbers in the I/O registry. Empty when nothing tells: a network volume, and a disk image,
    /// whose file may be on any disk.
    public var drives: Set<UInt64>

    public init(name: String, pool: String, free: Int64, block: Int64 = 4096, isReadOnly: Bool = false, drives: Set<UInt64> = [],
                volume: String? = nil) {
        (self.name, self.pool, self.free, self.block, self.isReadOnly, self.drives) = (name, pool, free, block, isReadOnly, drives)
        self.volume = volume
    }

    /// Of the folder at `folder`. nil when there is none, or when the disk that its path names is not connected: the folder where
    /// a disk is mounted (in `mounts`) can stay behind on the startup disk, and photos copied into that would fill the wrong one.
    /// Asks the volume (0.5–1 ms): never on the main thread.
    public init?(folder: URL, mounts: String = "/Volumes/") {
        var st = stat(), volume = statfs()
        guard stat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, statfs(folder.path, &volume) == 0,
              let resolved = realpath(folder.path, nil) else { return nil }
        defer { Darwin.free(resolved) }
        func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        guard !String(cString: resolved).hasPrefix(mounts) || text(volume.f_mntonname).hasPrefix(mounts) else { return nil }
        let values = try? folder.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeAvailableCapacityForImportantUsageKey])
        name = values?.volumeLocalizedName ?? folder.lastPathComponent
        self.volume = ResumePositions.uuid(ofVolumeAt: folder.path)
        let device = text(volume.f_mntfromname).split(separator: "/").last.map(String.init) ?? ""  // disk3s5
        let container = device.hasPrefix("disk") ? device.dropFirst(4).prefix(while: \.isNumber) : ""
        pool = text(volume.f_fstypename) == "apfs" && !container.isEmpty ? "disk\(container)" : "\(st.st_dev)"
        block = max(1, Int64(volume.f_bsize))
        free = Int64(volume.f_bavail) * Int64(volume.f_bsize)
        // What macOS can make free (only the startup disk has a number here), less the room it needs itself.
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            free = max(0, max(free, important) - 1_000_000_000)
        }
        isReadOnly = volume.f_flags & UInt32(MNT_RDONLY) != 0
        drives = Self.drives(of: device)
    }

    /// What the disk `device` lies on: two volumes, partitions or APFS containers of one drive share it.
    private static func drives(of device: String) -> Set<UInt64> {
        var drives: Set<UInt64> = [], isKnown = true
        under(device) { entry, id in
            guard IOObjectConformsTo(entry, "IOBlockStorageDevice") != 0 else { return }
            let kind = property(entry, "Protocol Characteristics") as? [String: Any]
            // (A disk image is a drive too, a virtual one.)
            if kind?["Physical Interconnect"] as? String == "Virtual Interface" { isKnown = false }
            drives.insert(id)
        }
        return isKnown ? drives : []
    }

    /// The whole media that `device` lies on (`DiskDescription.media`): the card in a reader, which is one drive for all its cards.
    static func media(of device: String) -> Set<UInt64> {
        var media: Set<UInt64> = []
        under(device) { entry, id in
            if IOObjectConformsTo(entry, "IOMedia") != 0, property(entry, "Whole") as? Bool == true { media.insert(id) }
        }
        return media
    }

    /// One of `media` is still in: what is pulled out is no more in the I/O registry, while a card that is only not mounted is.
    public static func isIn(_ media: Set<UInt64>) -> Bool {
        media.contains { id in
            let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
            guard entry != 0 else { return false }
            IOObjectRelease(entry)
            return true
        }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Calls `body` with the disk `device` and all that it lies on, each with its number in the I/O registry.
    private static func under(_ device: String, _ body: (io_registry_entry_t, UInt64) -> Void) {
        let own = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, device))
        guard own != 0 else { return }
        var above: io_iterator_t = 0
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let isKnown = IORegistryEntryCreateIterator(own, kIOServicePlane, options, &above) == KERN_SUCCESS
        defer { if isKnown { IOObjectRelease(above) } }
        var entry = own
        while entry != 0 {
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS { body(entry, id) }
            IOObjectRelease(entry)
            entry = isKnown ? IOIteratorNext(above) : 0
        }
    }
}
