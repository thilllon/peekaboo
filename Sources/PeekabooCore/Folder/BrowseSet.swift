import Darwin
import Foundation

/// A browsing set opened from several URLs (#91): the images of every folder, each folder in Finder order, and the
/// image files among them, in the order the URLs came. One URL is `FolderScanner.browse`'s alone.
///
/// Every file has one place. A folder reached again (under any path: the same device and inode) is listed once, at its
/// first place. A file inside one of the folders is browsed with that folder, in its order and under its rules (a
/// hidden file stays out); any other file at its own place, once. The set lists item after item, so the item of a file
/// follows from its URL alone (`item(of:)`, a dictionary lookup of its path, which knows each folder under the other
/// paths the listing met it by and its resolved ones) and an item's files from two binary searches: a rescan of one
/// folder replaces that folder's files only, and an undo finds where a file goes back without sorting the whole set
/// again.
///
/// A folder opened with its subfolders (#120, `FolderTree`) is a set too, of its folders depth first: `tree` holds the
/// folder opened and each item's place under it. With a capture-time order the images may be merged into one timeline
/// instead of lying item after item (#205, `isMerged`, MergedSet.swift).
public struct BrowseSet: Sendable {
    /// One opened URL.
    public enum Item: Sendable, Equatable {
        /// A folder: its images, as `FolderScanner.scan` lists them.
        case folder(URL)
        /// One image file.
        case file(URL)

        public var url: URL {
            switch self {
            case .folder(let url), .file(let url): return url
            }
        }
    }

    public private(set) var items: [Item]
    /// Folder items that did not list (macOS privacy protection or the folder's permissions refused it, a card or a share
    /// went away): the set has none of their images, and the viewer lists them again when they may list.
    public var refused: [Int]
    /// The images come from more than one folder: the viewer names the folder of the image on screen.
    public private(set) var spansFolders: Bool
    /// A folder and its subfolders (#120): nil for a set opened from several URLs.
    public let tree: Tree?
    /// The images are one timeline by capture time (#205, `merged(_:)`), not item after item.
    public internal(set) var isMerged = false
    /// The item of each folder and of each file item, by path (`URL.path`, as the URLs of the set spell it). A folder is
    /// also found under the other paths the listing met it by (`aliases`).
    private let folderItems: [String: Int]
    /// How many folder items there are, and the first one's folder: kept, as a set may have 100,000 items.
    public let folderCount: Int, firstFolder: URL?
    private var fileItems: [String: Int]
    /// Names a folder item leaves to file items of their own: files that came with a folder that could not be listed
    /// then (they keep their place when it lists).
    private var ownFiles: [Int: Set<String>]

    /// `aliases`: other paths of folder items (a symbolic link, another letter case), by path.
    public init(items: [Item], refused: [Int] = [], aliases: [String: Int] = [:]) {
        self.items = items
        self.refused = refused
        var folders: [String: Int] = [:]
        var files: [String: Int] = [:]
        var filePaths: [(item: Int, path: String)] = []
        for (k, item) in items.enumerated() {
            let path = item.url.path
            switch item {
            case .folder:
                if folders[path] == nil { folders[path] = k }
            case .file:
                if files[path] == nil { files[path] = k }
                filePaths.append((k, path))
            }
        }
        let folderURLs = items.lazy.compactMap { if case .folder(let url) = $0 { url } else { nil } }
        folderCount = folderURLs.count
        firstFolder = folderURLs.first
        var places = Set(folders.keys)
        for (alias, k) in aliases where folders[alias] == nil { folders[alias] = k }
        var own: [Int: Set<String>] = [:]
        for (k, path) in filePaths {
            let parent = Self.parent(path)
            guard let folder = folders[parent] else {
                places.insert(parent)
                continue
            }
            places.insert(items[folder].url.path)  // its folder, under any of its paths
            own[folder, default: []].insert(items[k].url.lastPathComponent)
        }
        folderItems = folders
        fileItems = files
        ownFiles = own
        spansFolders = places.count > 1
        tree = nil
    }

    /// The folders of a tree (#120), each an item: `places` in their order (the root first, then depth first), each
    /// also under the root's other paths, `rootPaths` (its resolved paths: those Finder, `fsgetpath` and FSEvents spell,
    /// so that `item(of:)` finds a file under them). `spansFolders`: the images come from more than one of the folders.
    /// `beyond`: the folders a bound left out (`Lister.beyond`). Linear in the folders, no file-system access.
    public init(tree places: [FolderTree.Place], rootPaths: [String], spansFolders: Bool, beyond: [String] = []) {
        items = places.map { .folder($0.url) }
        folderCount = places.count
        firstFolder = places.first?.url
        refused = []
        let rootPath = places.first?.url.path ?? ""
        let others = rootPaths.filter { $0 != rootPath }
        var folders = [String: Int](minimumCapacity: places.count * (1 + others.count))
        for (k, place) in places.enumerated() {
            let path = place.url.path
            if folders[path] == nil { folders[path] = k }
            for alias in others {
                let other = place.relative.isEmpty ? alias : alias + "/" + place.relative
                if folders[other] == nil { folders[other] = k }
            }
        }
        folderItems = folders
        fileItems = [:]
        ownFiles = [:]
        self.spansFolders = spansFolders
        tree = Tree(places: places, rootPaths: rootPaths, beyond: beyond)
    }

    /// A folder and its subfolders as a set's items (#120).
    public struct Tree: Sendable {
        /// Each item's place: its folder, its path under the root, its depth.
        public let places: [FolderTree.Place]
        /// The root's resolved paths (`BrowseSet.resolvedPaths`): a set made anew from this one finds its files under
        /// them too.
        public let rootPaths: [String]
        /// The folders a bound left out, in order (`FolderTree.Lister.beyond`), for a rescan that finds room. Their paths
        /// alone: there may be hundreds of thousands.
        public let beyond: [String]
        /// Per item, the item after its subfolders' (its subtree is `k..<end[k]`).
        let end: [Int]
        /// The root's name: the label of its own images.
        private let rootName: String

        init(places: [FolderTree.Place], rootPaths: [String], beyond: [String]) {
            self.places = places
            self.rootPaths = rootPaths
            self.beyond = beyond
            rootName = places.first?.url.lastPathComponent ?? ""
            // An item's subtree ends at the first item after it that is no deeper.
            var end = [Int](repeating: places.count, count: places.count)
            var open: [Int] = []
            for (k, place) in places.enumerated() {
                while let last = open.last, places[last].depth >= place.depth {
                    end[last] = k
                    open.removeLast()
                }
                open.append(k)
            }
            self.end = end
        }

        /// The folder opened.
        public var root: URL { places[0].url }

        /// The folder opened and its other paths (`rootPaths`): a folder inside the tree is under one of them.
        public var allRootPaths: [String] { [root.path] + rootPaths }

        /// What the HUD and the image list name the folder of item `k`: the root's name for its own images, else the
        /// path under the root (`Ceremony/Card A`).
        public func label(of k: Int) -> String { places[k].relative.isEmpty ? rootName : places[k].relative }

        /// The subfolders of item `k`, in order.
        func children(of k: Int) -> [Int] {
            var children: [Int] = []
            var c = k + 1
            while c < end[k] {
                children.append(c)
                c = end[c]
            }
            return children
        }
    }

    /// The item of the folder at `path` (as the set spells it, or under one of the other paths the listing met it by);
    /// nil when it is not a folder of the set.
    public func folderItem(atPath path: String) -> Int? { folderItems[path] }

    /// This set, naming the folder of each image (`spansFolders`) or not: a tree whose images come from more folders,
    /// or from one, since a rescan. O(1).
    public func spanning(_ spans: Bool) -> BrowseSet {
        var set = self
        set.spansFolders = spans
        return set
    }

    /// The images of `files` (a tree's, laid out item after item) come from more than one of its folders: its first and
    /// last do. Two lookups.
    public func treeSpans(_ files: [ImageFile]) -> Bool {
        guard tree != nil, let first = files.first, let last = files.last, files.count > 1 else { return false }
        return item(of: first.url) != item(of: last.url)
    }

    /// What `urls` name before anything is listed (no file-system access): a directory path is a folder. Linear in the
    /// URLs: off the main thread.
    public init(unlisted urls: [URL]) {
        self.init(items: urls.map { $0.hasDirectoryPath ? .folder($0) : .file($0) })
    }

    /// What a set of `init(unlisted:)` can browse before it is listed: its image files before the first folder, once
    /// each, as placeholders (the listing brings their sizes, dates and inodes). Linear in them: off the main thread.
    public func leadingFiles() -> [ImageFile] {
        var files: [ImageFile] = []
        for (k, item) in items.enumerated() {
            guard case .file(let url) = item else { break }
            let name = url.lastPathComponent
            guard FolderScanner.isSupported(name: name), fileItems[url.path] == k else { continue }
            files.append(ImageFile(url: url, name: name, byteSize: 0, modified: 0, fileID: 0))
        }
        return files
    }

    /// The set has image files opened on their own (file items), which no folder listing shows: a rescan that must find
    /// them as they are now lists them one by one (`list(_:)`). O(1).
    public var hasFileItems: Bool { !fileItems.isEmpty }

    /// This set after some files were renamed (#125; old URL to new): its file items among them keep their places under
    /// their new names. A name left goes back to the item that had it before, if any: a photo in the Trash, whose undo finds
    /// its place by it. `renamed`: those items. Linear in the set: off the main thread.
    public func following(_ renames: [URL: URL]) -> (set: BrowseSet, renamed: [Int]) {
        guard hasFileItems else { return (self, []) }
        let moved = renames.compactMap { from, to in fileItems[from.path].map { (item: $0, from: from, to: to) } }
        guard !moved.isEmpty else { return (self, []) }
        var set = self
        func give(_ url: URL, to k: Int?) {
            set.fileItems[url.path] = k
            guard let folder = folderItems[Self.parent(url.path)] else { return }
            if k == nil { set.ownFiles[folder]?.remove(url.lastPathComponent) } else { set.ownFiles[folder]?.insert(url.lastPathComponent) }
        }
        for (k, from, to) in moved {
            set.items[k] = .file(to)
            give(from, to: nil)
        }
        let left = Set(moved.map(\.from))
        for (k, item) in set.items.enumerated() {
            if case .file(let url) = item, left.contains(url) { give(url, to: k) }
        }
        for (k, _, to) in moved { give(to, to: k) }
        return (set, moved.map(\.item))
    }

    /// The folder items, by item.
    public var folders: [(item: Int, url: URL)] {
        items.enumerated().compactMap { k, item in
            if case .folder(let url) = item { return (k, url) }
            return nil
        }
    }

    /// The item `url` belongs to: its own file item, else the folder item it is in; nil when it is not part of the set.
    public func item(of url: URL) -> Int? {
        let path = url.path
        if !fileItems.isEmpty, let k = fileItems[path] { return k }
        return folderItems[Self.parent(path)]
    }

    /// Where item `k`'s files are in `files`, a set laid out item after item (as every set this type lists is, and as
    /// the viewer keeps it): two binary searches, ~25 lookups for 6,000 files.
    public func range(of k: Int, in files: [ImageFile]) -> Range<Int> {
        first(atOrAfter: k, in: files)..<first(atOrAfter: k + 1, in: files)
    }

    /// Where the files of tree item `k` and of all its subfolders are in `files` (#120): two binary searches. Item `k`'s
    /// own for a set that is no tree.
    func subtreeRange(of k: Int, in files: [ImageFile]) -> Range<Int> {
        guard let tree else { return range(of: k, in: files) }
        return first(atOrAfter: k, in: files)..<first(atOrAfter: tree.end[k], in: files)
    }

    /// The first position of `files` whose item is `k` or a later one (items never decrease along the set).
    private func first(atOrAfter k: Int, in files: [ImageFile]) -> Int {
        var low = 0
        var high = files.count
        while low < high {
            let mid = (low + high) / 2
            if (item(of: files[mid].url) ?? items.count) < k { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Position of the file at `url` in `files` (found among its item's files by name, as names are unique in a folder);
    /// nil when it is not there.
    public func index(of url: URL, in files: [ImageFile]) -> Int? {
        guard !url.hasDirectoryPath, let k = item(of: url) else { return nil }
        let name = url.lastPathComponent
        if isMerged { return files.firstIndex { $0.name == name && item(of: $0.url) == k } }
        return files[range(of: k, in: files)].firstIndex { $0.name == name }
    }

    /// Where `file` (not in `files`) goes back: among its folder's files in `order` (`[general] sort`, #118), or at its
    /// own item's place, or in a merged set (#205) at its place in the timeline; nil when it is not part of the set.
    public func insertionIndex(for file: ImageFile, in files: [ImageFile],
                               order: FileOrder = FolderScanner.order) -> Int? {
        guard let k = item(of: file.url) else { return nil }
        let range = isMerged ? files.indices : range(of: k, in: files)
        if !isMerged, case .file = items[k] { return range.lowerBound }
        let captures = isMerged ? FolderScanner.captures : nil
        var low = range.lowerBound
        var high = range.upperBound
        while low < high {
            let mid = (low + high) / 2
            let before = isMerged ? precedes(files[mid], file, order: order, captures: captures)
                : order.precedes(files[mid], file)
            if before { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Where the images of the folder after the one of `files[index]` begin in `files` (a set laid out item after item:
    /// the browsing set, or the picks-only view): the first image of the next folder that has any. Image files opened on
    /// their own count as their folder's. Nil at the last folder. A few binary searches (`nav.next_folder`). `among` some photos
    /// of the set: the first of these in the next folder that has one.
    public func startOfFolder(after index: Int, in files: [ImageFile], among photos: PhotoSubset? = nil) -> Int? {
        guard files.indices.contains(index), var k = item(of: files[index].url) else { return nil }
        let folder = self.folder(of: k)
        while true {
            let start = first(atOrAfter: k + 1, in: files)
            guard start < files.count, let next = item(of: files[start].url) else { return nil }
            if self.folder(of: next) != folder { return photos.map { $0.first(from: start) } ?? start }
            k = next  // another image file of the same folder, opened on its own
        }
    }

    /// Where the images of the folder before the one of `files[index]` begin in `files`: the first image of the
    /// previous folder that has any (`nav.prev_folder`); nil at the first folder. `among`: as above.
    public func startOfFolder(before index: Int, in files: [ImageFile], among photos: PhotoSubset? = nil) -> Int? {
        guard files.indices.contains(index), let k = item(of: files[index].url) else { return nil }
        let last = startOfFolder(containing: k, in: files) - 1
        guard let last = photos.map({ $0.last(upTo: last) }) ?? last, last >= 0, let previous = item(of: files[last].url) else {
            return nil
        }
        let start = startOfFolder(containing: previous, in: files)
        return photos.map { $0.first(from: start) } ?? start
    }

    /// The first position of item `k`'s folder in `files`: its own, or that of the files of the same folder before it.
    private func startOfFolder(containing k: Int, in files: [ImageFile]) -> Int {
        let folder = self.folder(of: k)
        var start = first(atOrAfter: k, in: files)
        while start > 0, let previous = item(of: files[start - 1].url), previous != k, self.folder(of: previous) == folder {
            start = first(atOrAfter: previous, in: files)
        }
        return start
    }

    /// The folder of item `k`: the folder itself, or the one an image file opened on its own is in.
    func folder(of k: Int) -> String {
        switch items[k] {
        case .folder(let url): return url.path
        case .file(let url): return Self.parent(url.path)
        }
    }

    /// List item `k` as the set browses it (a rescan): a folder's images, without the files that are items of their own;
    /// a file item's file as it is now (one `stat`, as the set's listing found it), or nothing once it is gone or no
    /// longer an image. File-system access: never on the main thread.
    public func list(_ k: Int) -> Result<[ImageFile], Error> {
        switch items[k] {
        case .folder(let url): return Result { try FolderScanner.scan(url) }.map { browsed(k, $0) }
        case .file(let url): return Self.listFile(url)
        }
    }

    /// The image file at `url` now: none when nothing is there or it is no image, a failure when it cannot be looked at
    /// (macOS privacy protection, say: the set keeps it as it was). One `stat`, which follows a symbolic link.
    static func listFile(_ url: URL) -> Result<[ImageFile], Error> {
        var info = stat()
        var code: Int32 = 0
        let found = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            if stat(path, &info) == 0 { return true }
            code = errno
            return false
        }
        guard found else {
            guard code != 0, code != ENOENT, code != ENOTDIR else { return .success([]) }
            return .failure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        }
        let name = url.lastPathComponent
        guard info.st_mode & S_IFMT == S_IFREG, FolderScanner.isSupported(name: name) else { return .success([]) }
        return .success([imageFile(url, name: name, info)])
    }

    /// The set's entry of the image file at `url`, of the status `info`.
    fileprivate static func imageFile(_ url: URL, name: String, _ info: stat) -> ImageFile {
        ImageFile(url: url, name: name, byteSize: Int64(info.st_size), modified: FolderScanner.seconds(info.st_mtimespec),
                  fileID: UInt64(info.st_ino))
    }

    private func browsed(_ k: Int, _ listed: [ImageFile]) -> [ImageFile] {
        guard let own = ownFiles[k] else { return listed }
        return listed.filter { !own.contains($0.name) }
    }

    /// The folder item `file` is in now, when the new `listing` of its folder no longer has it (not even renamed): it was
    /// moved to another folder of the set (a Finder move is one rename, which both folders see), found by its file ID.
    /// nil when it is still in its folder, gone, out of the set, or has no file ID. File-system access (`statfs`,
    /// `fsgetpath`): never on the main thread.
    public func folder(whereMoved file: ImageFile, from listing: [ImageFile]) -> Int? {
        guard file.fileID != 0, !listing.contains(where: { $0.fileID == file.fileID }) else { return nil }
        var volume = statfs()
        guard statfs(Self.parent(file.url.path), &volume) == 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&path, path.count, &volume.f_fsid, file.fileID) > 0 else { return nil }
        let moved = URL(fileURLWithPath: String(cString: path), isDirectory: false)
        guard let k = item(of: moved), case .folder = items[k] else { return nil }
        return k
    }

    /// `a` and `b` list the same files in the same versions (path, size, modification time and file ID), with the same
    /// companions (#107), in the same order. A file opened before its folder listed it has no file ID: the pipeline
    /// stamps it with its size and date when it decodes it, and the listing brings the rest.
    public static func sameFiles(_ a: ArraySlice<ImageFile>, _ b: [ImageFile]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.byteSize == y.byteSize && x.modified == y.modified && x.fileID == y.fileID && x.name == y.name
                && x.url == y.url && x.companions == y.companions
        }
    }

    /// Name of the folder `url` is in (the HUD's, when the set spans folders).
    public static func folderName(of url: URL) -> String { url.deletingLastPathComponent().lastPathComponent }

    /// The folder part of `path` (no file-system access).
    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}

// MARK: Listing

extension BrowseSet {
    /// The paths of folder `url` with its symbolic links resolved (~25 µs): with each name as the disk spells it
    /// (`realpath`, `/private/tmp/…`: what Finder, `fsgetpath` and FSEvents give), and without `/private` (`/tmp/…`).
    /// File-system access: off the main thread, but for the few folders of a file operation that a listing asks about (#217).
    public static func resolvedPaths(_ url: URL) -> [String] {
        var paths = [url.resolvingSymlinksInPath().path]
        if let real = realpath(url.path, nil) {
            paths.append(String(cString: real))
            free(real)
        }
        return paths
    }

    /// What listing several URLs found.
    public struct Listing {
        public let set: BrowseSet
        /// The images of the set, item after item.
        public let files: [ImageFile]
        /// Folders that could not be listed, with the system's reason (`FolderScanner.posixCode`).
        public let failures: [Failure]
    }

    public struct Failure {
        public let item: Int
        public let folder: URL
        public let error: Error
    }

    /// `urls` listed whole (`FolderScanner.browse`, tests).
    public static func list(_ urls: [URL]) -> Listing {
        var lister = Lister(urls)
        return lister.finish()
    }

    /// Lists several URLs in their order, first pixel first: `firstImages()` hands over the set's first folder as soon as
    /// it is listed, `finish()` the whole set. File-system access (one `stat` per URL, `FolderScanner.scan` per folder):
    /// never on the main thread, except the first folder at launch, as one folder is.
    public struct Lister {
        private let urls: [URL]
        /// What each URL is, for the URLs looked at so far.
        private var kinds: [Kind] = []
        /// Listings of the folders listed so far, by URL.
        private var listings: [Int: Result<[ImageFile], Error>] = [:]
        private var seenFolders: Set<Identity> = []
        private var seenFolderPaths: Set<String> = []

        fileprivate struct Identity: Hashable {
            let device: Int64
            let inode: UInt64
        }

        fileprivate enum Kind {
            /// A folder seen for the first time (its identity is nil when it cannot even be stat'ed).
            case folder(Identity?)
            /// A folder seen before, under this path or another (a symbolic link, another letter case).
            case folderAgain(Identity?)
            case file(ImageFile)
            /// A file that is not an image, nothing there.
            case skipped
        }

        public init(_ urls: [URL]) { self.urls = urls }

        /// The set's first images, as soon as they are known: those of the first folder that has images, when every URL
        /// before it is a folder without any (empty, or one Peekaboo may not read). nil when an image file comes first
        /// (it may be in a folder that comes later) or no folder has images.
        public mutating func firstImages() -> [ImageFile]? {
            while kinds.count < urls.count {
                let i = kinds.count
                let kind = classify(i)
                kinds.append(kind)
                switch kind {
                case .folder:
                    if case .success(let files) = list(i), !files.isEmpty { return files }
                case .folderAgain, .skipped:
                    continue
                case .file:
                    return nil
                }
            }
            return nil
        }

        /// The whole set.
        public mutating func finish() -> Listing {
            while kinds.count < urls.count { kinds.append(classify(kinds.count)) }
            for (i, kind) in kinds.enumerated() where listings[i] == nil {
                if case .folder = kind { _ = list(i) }
            }
            // A file inside a folder of the set that lists is browsed with that folder.
            var listed = Set<Identity>()
            for (i, kind) in kinds.enumerated() {
                if case .folder(let identity?) = kind, case .success? = listings[i] { listed.insert(identity) }
            }
            var parents: [String: Identity?] = [:]
            var seenFiles = Set<String>()
            var items: [Item] = []
            var sources: [Int] = []
            // The other paths each folder came by (a folder opened again through a link, a file dropped through one):
            // the set finds the folder under them too, as `item(of:)` looks up paths, not identities.
            var folderByIdentity: [Identity: Int] = [:]
            var folderByPath: [String: Int] = [:]
            var otherPaths: [(path: String, identity: Identity?, standardized: String?)] = []
            for (i, kind) in kinds.enumerated() {
                switch kind {
                case .folder(let identity):
                    let k = items.count
                    if let identity, folderByIdentity[identity] == nil { folderByIdentity[identity] = k }
                    let standardized = urls[i].standardizedFileURL.path
                    if folderByPath[standardized] == nil { folderByPath[standardized] = k }
                    items.append(.folder(urls[i]))
                    sources.append(i)
                case .folderAgain(let identity):
                    otherPaths.append((urls[i].path, identity, urls[i].standardizedFileURL.path))
                case .file(let file):
                    let path = file.url.path
                    if !listed.isEmpty, let parent = Self.parentIdentity(of: path, cache: &parents), listed.contains(parent) {
                        otherPaths.append((BrowseSet.parent(path), parent, nil))
                        continue
                    }
                    guard seenFiles.insert(Self.standardized(path, of: file.url)).inserted else { continue }
                    items.append(.file(file.url))
                    sources.append(i)
                case .skipped:
                    continue
                }
            }
            var aliases: [String: Int] = [:]
            for other in otherPaths {
                let byIdentity = other.identity.flatMap { folderByIdentity[$0] }
                guard let k = byIdentity ?? other.standardized.flatMap({ folderByPath[$0] }) else { continue }
                if aliases[other.path] == nil { aliases[other.path] = k }
            }
            // Each folder under its resolved paths too: the ones Finder and the shell open its files by.
            for (k, item) in items.enumerated() {
                guard case .folder(let url) = item else { continue }
                for path in BrowseSet.resolvedPaths(url) where aliases[path] == nil { aliases[path] = k }
            }
            var failures: [Failure] = []
            for (k, i) in sources.enumerated() {
                guard case .failure(let error)? = listings[i] else { continue }
                failures.append(Failure(item: k, folder: urls[i], error: error))
            }
            let set = BrowseSet(items: items, refused: failures.map(\.item), aliases: aliases)
            var files: [ImageFile] = []
            files.reserveCapacity(sources.reduce(0) { total, i in
                guard case .success(let listed)? = listings[i] else { return total + 1 }
                return total + listed.count
            })
            for (k, i) in sources.enumerated() {
                if case .file(let file) = kinds[i] {
                    files.append(file)
                } else if case .success(let listed)? = listings[i] {
                    files += set.browsed(k, listed)
                }
            }
            return Listing(set: set, files: files, failures: failures)
        }

        /// What URL `i` is. One `stat` (it follows symbolic links, like the listing).
        private mutating func classify(_ i: Int) -> Kind {
            let url = urls[i]
            var info = stat()
            let found = url.withUnsafeFileSystemRepresentation { path in path.map { stat($0, &info) == 0 } ?? false }
            guard found else {
                // Not reachable (privacy protection refuses even a `stat` in a protected folder; gone): what the URL says.
                // A folder is listed, which says why it cannot be; a file shows its error when it is reached.
                if url.hasDirectoryPath {
                    return seenFolderPaths.insert(url.standardizedFileURL.path).inserted ? .folder(nil) : .folderAgain(nil)
                }
                return FolderScanner.isSupported(url) ? .file(Self.placeholder(url)) : .skipped
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                // The same folder under another path (a symbolic link, another letter case) is the same folder.
                let identity = Identity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
                let freshPath = seenFolderPaths.insert(url.standardizedFileURL.path).inserted
                return seenFolders.insert(identity).inserted && freshPath ? .folder(identity) : .folderAgain(identity)
            case S_IFREG:
                let name = url.lastPathComponent
                guard FolderScanner.isSupported(name: name) else { return .skipped }
                return .file(BrowseSet.imageFile(url, name: name, info))
            default:
                return .skipped
            }
        }

        private mutating func list(_ i: Int) -> Result<[ImageFile], Error> {
            let result = Result { try FolderScanner.scan(urls[i]) }
            listings[i] = result
            return result
        }

        /// A file that could not be stat'ed (as several files were browsed before #91: it shows its error when reached).
        private static func placeholder(_ url: URL) -> ImageFile {
            ImageFile(url: url, name: url.lastPathComponent, byteSize: 0, modified: 0, fileID: 0)
        }


        /// Identity of the folder the file at `path` is in (one `stat` per folder, cached by its path).
        private static func parentIdentity(of path: String, cache: inout [String: Identity?]) -> Identity? {
            let folder = BrowseSet.parent(path)
            if let known = cache[folder] { return known }
            var info = stat()
            let found = URL(fileURLWithPath: folder, isDirectory: true).withUnsafeFileSystemRepresentation { path in
                path.map { stat($0, &info) == 0 } ?? false
            }
            let identity = found ? Identity(device: Int64(info.st_dev), inode: UInt64(info.st_ino)) : nil
            cache[folder] = .some(identity)
            return identity
        }

        /// `url.standardizedFileURL.path`, where `path` is `url`'s: without building another URL when the path has no
        /// `.` or `..` to remove (Finder's never has).
        private static func standardized(_ path: String, of url: URL) -> String {
            path.contains("/.") ? url.standardizedFileURL.path : path
        }
    }
}
