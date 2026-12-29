import Darwin
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Lists the images of a folder in Finder order.
///
/// `getattrlistbulk` reads names and metadata in one pass (10k entries ≈ 8 ms; FileManager with keys ≈ 31 ms) and
/// precomputed natural-sort keys order them like Finder (10k ≈ 7 ms; `localizedStandardCompare` ≈ 30 ms).
/// A FileManager listing is the fallback for file systems without bulk attributes.
public enum FolderScanner {
    /// Lower-cased filename extensions ImageIO can decode on this system. ImageIO reads by content, but no system type
    /// claims `.apng` (animated PNG) or `.avifs` (AVIF sequence): they are added by hand.
    public static let supportedExtensions: Set<String> = {
        var result: Set<String> = ["apng", "avifs"]
        let identifiers = (CGImageSourceCopyTypeIdentifiers() as? [String]) ?? []
        for identifier in identifiers {
            guard let type = UTType(identifier) else { continue }
            for ext in type.tags[.filenameExtension] ?? [] { result.insert(ext.lowercased()) }
        }
        return result
    }()

    public static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func isSupported(name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return supportedExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// Image files directly inside `directory`, sorted like Finder, then arranged in `order` (#118). Hidden files are
    /// skipped; symbolic links to regular files are included. A RAW+JPEG pair is one entry, and `.xmp` sidecars go with their photo (`images`).
    public static func scan(_ directory: URL, order: FileOrder = order) throws -> [ImageFile] {
        images(try listBulk(directory) ?? listWithFileManager(directory), order: order)
    }

    /// `[general] pair_raw_jpeg` (#107): a RAW and a JPEG of the same name stem are one photo. Set when the config is
    /// applied (on the main thread, before the first listing), read once by every listing, on its thread (a lock).
    public static var pairsRawJPEG: Bool {
        get { pairing.withLock { $0 } }
        set { pairing.withLock { $0 = newValue } }
    }
    private static let pairing = OSAllocatedUnfairLock(initialState: true)

    /// `[general] sort` (#118): the order every listing arranges a folder's images in (`FileOrder`). Set when the config
    /// is applied, as `pairsRawJPEG`, and read once by every listing, on its thread.
    public static var order: FileOrder {
        get { ordering.withLock { $0 } }
        set { ordering.withLock { $0 = newValue } }
    }
    private static let ordering = OSAllocatedUnfairLock(initialState: FileOrder.name)

    /// The capture times a capture-time order arranges by (#119): set by the viewer once the metadata sweep has read the
    /// whole browsing set (and when a camera's clock offset changes), nil otherwise (name order then). Read by a listing
    /// only when the order is by capture time.
    public static var captures: CaptureTimes? {
        get { captureTimes.withLock { $0 } }
        set { captureTimes.withLock { $0 = newValue } }
    }
    private static let captureTimes = OSAllocatedUnfairLock<CaptureTimes?>(initialState: nil)

    /// The images among a folder's `entries` (its visible regular files), in Finder order (#107). A RAW and a JPEG of the
    /// same name stem (`IMG_0042.CR3`, `IMG_0042.JPG`) are one entry when `pairs`: the JPEG's, which shows sooner (the
    /// camera's JPEG decodes at the screen's size straight away; the RAW's embedded preview is the same JPEG or a smaller
    /// one, behind its container), with the RAW as its companion. An `.xmp` sidecar (`IMG_0042.xmp`, or
    /// `IMG_0042.CR3.xmp`) is a companion of the photo it describes: the pair, else the RAW of its stem, else the one
    /// image of that stem. Only names are compared, with the listing, off the main thread (except the first folder at
    /// launch, as for the listing). Finder order puts the files of one stem next to each other but for a few (#219), so a
    /// pair is found by comparing each name's stem with the one before it, after the sort and without a table; one is made
    /// only when that leaves both a RAW and a JPEG alone. A folder without RAWs or without JPEGs, and without sidecars,
    /// pays one extension test per file more than before. The images are then arranged in `order` (`[general] sort`, #118):
    /// nothing more for the default, Finder order.
    static func images(_ entries: [ImageFile], pairs: Bool = pairsRawJPEG, order: FileOrder = order) -> [ImageFile] {
        order.arrange(finderOrdered(entries, pairs: pairs))
    }

    /// `images` in Finder order.
    private static func finderOrdered(_ entries: [ImageFile], pairs: Bool) -> [ImageFile] {
        var images: [ImageFile] = []
        images.reserveCapacity(entries.count)
        var sidecars: [String] = []
        var raws = false, jpegs = false
        for entry in entries {
            guard let ext = lowercasedExtension(entry.name) else { continue }
            if supportedExtensions.contains(ext) {
                images.append(entry)
                if isJPEG(ext) { jpegs = true } else if !raws, CostModel.rawExtensions.contains(ext) { raws = true }
            } else if ext == "xmp" {
                sidecars.append(entry.name)
            }
        }
        let sorted = NaturalSort.sort(images, by: \.name)
        let pairs = pairs && raws && jpegs
        guard pairs || !sidecars.isEmpty else { return sorted }
        return companioned(sorted, sidecars: sidecars, pairs: pairs)
    }

    /// `images` (in Finder order) with each companion folded into the entry it goes with, in the same order.
    private static func companioned(_ images: [ImageFile], sidecars: [String], pairs: Bool) -> [ImageFile] {
        var companions = [[String]](repeating: [], count: images.count)
        // The JPEG each RAW of a pair is folded into; -1: an entry of its own.
        var holder = [Int](repeating: -1, count: images.count)
        // The entry each stem's sidecars go with, by stem (only when there are sidecars).
        var heads: [Substring: Int] = [:]
        if !sidecars.isEmpty { heads.reserveCapacity(images.count) }
        // The runs without a pair, by their JPEG, their RAW or their one image (only when `pairs`).
        var alone: [Int] = []
        // Runs of names with one stem: Finder order puts nearly all of them next to each other.
        var start = 0
        var next = images.isEmpty ? ""[...] : Self.stem(images[0].name)
        while start < images.count {
            let stem = next
            var end = start + 1
            while end < images.count {
                next = Self.stem(images[end].name)
                guard next == stem else { break }
                end += 1
            }
            var jpeg = -1, raw = -1
            if end - start > 1 {
                for i in start..<end {
                    let ext = lowercasedExtension(images[i].name) ?? ""
                    if jpeg < 0, isJPEG(ext) { jpeg = i } else if raw < 0, CostModel.rawExtensions.contains(ext) { raw = i }
                }
            }
            let paired = pairs && jpeg >= 0 && raw >= 0
            // The pair, else the stem's RAW, else its one image.
            let head = paired ? jpeg : raw >= 0 ? raw : end - start == 1 ? start : -1
            if paired {
                holder[raw] = jpeg
                companions[jpeg].append(images[raw].name)
            } else if pairs, jpeg >= 0 || head >= 0 {
                alone.append(jpeg >= 0 ? jpeg : head)
            }
            if !sidecars.isEmpty, let before = heads.updateValue(head, forKey: stem) {
                // The same stem again, after another one: its pair, else its first RAW, else neither of its images.
                let both = [before, head].filter { $0 >= 0 }
                heads[stem] = both.first { !companions[$0].isEmpty } ?? both.first { images[$0].isRAW } ?? -1
            }
            start = end
        }
        // Another stem may sort between a RAW and its JPEG (`01.CR3`, `1.JPG`, `01.JPG`; `か.CR3`, `が.CR3`, `か.JPG`;
        // `IMG.CR3`, `IMG.edit.jpg`, `IMG.JPG`, #219): what the neighbours leave alone is matched by its stem.
        var jpegs: [Int] = [], raws: [Int] = []
        for i in alone {
            let ext = lowercasedExtension(images[i].name) ?? ""
            if isJPEG(ext) { jpegs.append(i) } else if CostModel.rawExtensions.contains(ext) { raws.append(i) }
        }
        if !jpegs.isEmpty, !raws.isEmpty {
            var byStem = Dictionary(raws.map { (Self.stem(images[$0].name), $0) }, uniquingKeysWith: { first, _ in first })
            for jpeg in jpegs {
                let stem = Self.stem(images[jpeg].name)
                guard let raw = byStem.removeValue(forKey: stem) else { continue }
                holder[raw] = jpeg
                companions[jpeg].append(images[raw].name)
                if let head = heads[stem], head < 0 || companions[head].isEmpty { heads[stem] = jpeg }
            }
        }
        var byName: [Substring: Int]?
        for name in sidecars.sorted() {
            let described = name.dropLast(4)  // without ".xmp"
            if let head = heads[described], head >= 0 {
                companions[head].append(name)
                continue
            }
            guard described.contains(".") else { continue }
            // `IMG_0042.CR3.xmp` (darktable, digiKam): the sidecar of that image, which may be a pair's RAW.
            if byName == nil {
                var names: [Substring: Int] = [:]
                for (i, image) in images.enumerated() { names[image.name[...]] = i }
                byName = names
            }
            guard var i = byName?[described] else { continue }
            if holder[i] >= 0 { i = holder[i] }
            companions[i].append(name)
        }
        var out: [ImageFile] = []
        out.reserveCapacity(images.count)
        for (i, image) in images.enumerated() where holder[i] < 0 {
            out.append(companions[i].isEmpty ? image : image.with(companions: companions[i]))
        }
        return out
    }

    /// `name` without its extension (its UTF-8 bytes searched for the last dot: no grapheme breaking).
    static func stem(_ name: String) -> Substring {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.startIndex else { return name[...] }
        return name[..<dot]
    }

    /// The extension of `name`, lower-cased; nil when it has none (or is a dot file's name).
    static func lowercasedExtension(_ name: String) -> String? {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot != utf8.startIndex else { return nil }
        return name[utf8.index(after: dot)...].lowercased()
    }

    private static func isJPEG(_ ext: String) -> Bool { ext == "jpg" || ext == "jpeg" || ext == "jpe" }

    /// What to browse for an opened URL: a folder lists its images; a file lists its siblings
    /// and returns its own index. Where nothing is, the URL says which of the two it is (its slash), and the folder throws,
    /// as a tree's root does. Several URLs browse the images of every folder and file among them, in their order
    /// (`BrowseSet`); that throws only when nothing is left to browse because a folder could not be listed.
    /// `unlisted`: the opened file is one its folder's listing leaves out (hidden), browsed at its Finder position: the
    /// folder's next listings leave it out too.
    public static func browse(_ urls: [URL]) throws -> (files: [ImageFile], index: Int, unlisted: Bool) {
        if urls.count == 1, let url = urls.first {
            var isDirectory: ObjCBool = false  // of a link, whether it leads to a folder
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if exists ? isDirectory.boolValue : url.hasDirectoryPath { return (try scan(url), 0, false) }
            let order = order
            return opened(url, in: try scan(url.deletingLastPathComponent(), order: order), order: order)
        }
        let listing = BrowseSet.list(urls)
        if listing.files.isEmpty, let failure = listing.failures.first { throw failure.error }
        return (listing.files, 0, false)
    }

    /// The opened file's place in its folder's listing. The path as typed may differ from the name on disk in letter
    /// case or Unicode normalisation (macOS file systems ignore both): it is matched by file identity then. A file the
    /// listing leaves out (hidden) is browsed at its place in `order` instead of silently showing the first image.
    static func opened(_ url: URL, in files: [ImageFile], order: FileOrder = order)
        -> (files: [ImageFile], index: Int, unlisted: Bool) {
        let target = url.standardizedFileURL
        if let index = files.firstIndex(where: { $0.url.standardizedFileURL == target }) { return (files, index, false) }
        // The RAW of a pair, or a sidecar: the photo it goes with (#107).
        let opened = target.lastPathComponent
        if let index = files.firstIndex(where: { !$0.companions.isEmpty && $0.companions.contains(opened) }) {
            return (files, index, false)
        }
        var info = stat()
        guard stat(target.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return (files, 0, false) }
        let id = UInt64(info.st_ino)
        let name = target.lastPathComponent
        let same = files.indices.filter { files[$0].fileID == id }
        if let index = same.first(where: { files[$0].name.compare(name, options: .caseInsensitive) == .orderedSame })
            ?? same.first ?? files.firstIndex(where: { $0.goes(by: name) }) {
            return (files, index, false)
        }
        guard isSupported(target) else { return (files, 0, false) }
        let file = ImageFile(url: target, name: name, byteSize: Int64(info.st_size), modified: seconds(info.st_mtimespec),
                             fileID: id)
        let index = files.firstIndex { order.precedes(file, $0) } ?? files.count
        var all = files
        all.insert(file, at: index)
        return (all, index, true)
    }

    /// `scan` for a folder of a tree (#120): its images in Finder order, and what the listing found besides (its visible
    /// subfolders, its identity), in the same pass.
    static func scanTree(_ directory: URL) throws -> (files: [ImageFile], entries: FolderEntries) {
        var entries: FolderEntries? = FolderEntries()
        let listed = try listBulk(directory, entries: &entries) ?? listWithFileManager(directory, entries: &entries)
        return (images(listed), entries ?? FolderEntries())
    }

    /// What a folder of a tree holds besides its files: the names of its visible subfolders (never a symbolic link,
    /// which a tree does not follow), unsorted, and the folder's identity (device and inode: a folder reached twice, by
    /// a hard link or a firmlink, is listed once).
    struct FolderEntries {
        var subfolders: [String] = []
        var device: Int64 = 0
        var inode: UInt64 = 0
    }

    // MARK: Listing

    /// Every visible regular file (or symlink to one) in `directory`, unsorted; nil when the file system does not
    /// support `getattrlistbulk`. Throws a `POSIXError` with the system's reason (`posixCode`).
    public static func listBulk(_ directory: URL) throws -> [ImageFile]? {
        var entries: FolderEntries?
        return try listBulk(directory, entries: &entries)
    }

    /// `listBulk`, and with `entries` the folder's subfolders and identity too (one `fstat` more). `links` false: without the
    /// symbolic links to files.
    static func listBulk(_ directory: URL, entries: inout FolderEntries?, links: Bool = true) throws -> [ImageFile]? {
        let path = directory.path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: path])
        }
        defer { close(fd) }
        if entries != nil {
            var info = stat()
            if fstat(fd, &info) == 0 {
                entries?.device = Int64(info.st_dev)
                entries?.inode = UInt64(info.st_ino)
            }
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
        let capacity = 256 << 10
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var out: [ImageFile] = []
        var first = true
        let base = path.hasSuffix("/") ? path : path + "/"
        while true {
            let count = getattrlistbulk(fd, &request, buffer, capacity, 0)
            if count < 0 {
                if first && (errno == ENOTSUP || errno == EINVAL) { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            first = false
            if count == 0 { break }
            var entry = buffer
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { continue }
                let nameRef = field.loadUnaligned(as: attrreference_t.self)
                let namePointer = (field + Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                field += MemoryLayout<attrreference_t>.size
                var objectType: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    objectType = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var modified = timespec()
                if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    modified = field.loadUnaligned(as: timespec.self)
                    field += MemoryLayout<timespec>.size
                }
                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                    flags = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var fileID: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                    fileID = field.loadUnaligned(as: UInt64.self)
                    field += 8
                }
                var size: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
                    size = field.loadUnaligned(as: Int64.self)
                    field += 8
                }
                guard namePointer.pointee != 0x2E /* '.' */, flags & UInt32(UF_HIDDEN) == 0 else { continue }
                let name = String(cString: namePointer)
                switch objectType {
                case UInt32(VREG.rawValue):
                    out.append(ImageFile(url: URL(fileURLWithPath: base + name, isDirectory: false), name: name,
                                         byteSize: size, modified: seconds(modified), fileID: fileID))
                case UInt32(VLNK.rawValue):
                    if links, let file = resolvedLink(base, name) { out.append(file) }
                case UInt32(VDIR.rawValue):
                    entries?.subfolders.append(name)
                default:
                    continue
                }
            }
        }
        return out
    }

    /// FileManager listing with the same rules as `listBulk` (fallback, and the reference in tests).
    public static func listWithFileManager(_ directory: URL) throws -> [ImageFile] {
        var entries: FolderEntries?
        return try listWithFileManager(directory, entries: &entries)
    }

    static func listWithFileManager(_ directory: URL, entries: inout FolderEntries?, links: Bool = true) throws -> [ImageFile] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles])
        var out: [ImageFile] = []
        out.reserveCapacity(urls.count)
        let base = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        if entries != nil {
            var info = stat()
            if stat(directory.path, &info) == 0 {
                entries?.device = Int64(info.st_dev)
                entries?.inode = UInt64(info.st_ino)
            }
        }
        for url in urls {
            let name = url.lastPathComponent
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFREG {
                out.append(ImageFile(url: URL(fileURLWithPath: base + name, isDirectory: false), name: name,
                                     byteSize: Int64(info.st_size), modified: seconds(info.st_mtimespec),
                                     fileID: UInt64(info.st_ino)))
            } else if info.st_mode & S_IFMT == S_IFLNK, links, let file = resolvedLink(base, name) {
                out.append(file)
            } else if info.st_mode & S_IFMT == S_IFDIR {
                entries?.subfolders.append(name)
            }
        }
        return out
    }

    private static func resolvedLink(_ base: String, _ name: String) -> ImageFile? {
        var info = stat()
        guard stat(base + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let url = URL(fileURLWithPath: base + name, isDirectory: false)
        return ImageFile(url: url, name: name, byteSize: Int64(info.st_size), modified: seconds(info.st_mtimespec),
                         fileID: UInt64(info.st_ino))
    }

    /// `ImageFile.modified` of a `stat` time (the listing and `FileStamp` must agree to the bit).
    static func seconds(_ time: timespec) -> Double { Double(time.tv_sec) + Double(time.tv_nsec) / 1e9 }

    /// The POSIX reason of an error `scan` or `browse` threw (the bulk listing's own, or the one under a FileManager
    /// error): `EPERM` when macOS privacy protection refuses the folder (System Settings › Privacy & Security › Files &
    /// Folders or Full Disk Access), `EACCES` when its permissions do. nil when there is none.
    public static func posixCode(_ error: Error) -> Int32? {
        var next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSPOSIXErrorDomain { return Int32(current.code) }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }
}
