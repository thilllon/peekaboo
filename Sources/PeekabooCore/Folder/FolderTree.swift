import Darwin
import Foundation
import UniformTypeIdentifiers

/// A folder opened with its subfolders (#120, `[general] recursive`): the folder's own images first, then each
/// subfolder's, depth first, every level in Finder order (`Wedding`, `Wedding/Ceremony`, `Wedding/Ceremony/Card A`,
/// `Wedding/Reception`, …). Hidden folders, packages (`.app`, `.photoslibrary`, …) and symbolic links to folders are
/// left out (a link is never followed, so a tree has no loops, and a folder reached twice by a hard link or a firmlink
/// is listed once), and so are the folders the file operations move and copy photos to (`Skips`).
///
/// `Lister` lists one folder at a time: the viewer shows the first images as soon as their folder is listed and
/// appends the rest in batches. `maximumImages` and `maximumFolders` bound a huge tree (a home folder opened by
/// mistake). File-system access: never on the main thread, except the root's at launch, as one folder's.
public enum FolderTree {
    /// The most images a tree lists, the root's own aside (a folder is browsed whole, as before).
    public static let maximumImages = 100_000
    /// The most folders a tree lists: a tree of folders without images (a source tree, a home folder) stops there.
    public static let maximumFolders = 10_000

    /// A folder of the tree: where it is, its path under the root (`""` for the root itself, `Ceremony/Card A`) and its
    /// depth (0 for the root).
    public struct Place: Sendable, Equatable {
        public let url: URL
        public let relative: String
        public let depth: Int

        public init(url: URL, relative: String, depth: Int) {
            self.url = url
            self.relative = relative
            self.depth = depth
        }

        /// The place of its subfolder `name`.
        func child(_ name: String) -> Place {
            Place(url: url.appendingPathComponent(name, isDirectory: true), relative: path(of: name), depth: depth + 1)
        }

        /// The path of its subfolder `name` under the root.
        func path(of name: String) -> String { relative.isEmpty ? name : relative + "/" + name }
    }

    /// A folder as the listing found it: its place and its images, in Finder order.
    public struct Folder: Sendable {
        public let place: Place
        public let files: [ImageFile]
    }

    /// The folders a tree leaves out besides hidden ones, packages and symbolic links: those its file operations move
    /// and copy photos to, so that a photo moved there leaves the set, as it leaves one folder. A relative target
    /// (`./_keep`, `../Selects`, a slot `"./_rejects"`) is a folder next to whichever photo it is used on: every folder
    /// whose path ends in its components after the `.` and `..` (`_keep`, `Selects`) is left out; an absolute one
    /// (`~/Pictures/Keep`) is that folder. Letter case does not count, as the file system ignores it.
    public struct Skips: Sendable, Equatable {
        /// Path endings, lower-cased, each with its leading slash (`/_keep`, `/picks/selected`).
        public private(set) var endings: Set<String> = []
        /// Absolute folders, lower-cased, without a trailing slash.
        public private(set) var paths: Set<String> = []

        public init() {}

        /// The destinations of `config`'s slots and of its `file.move:`, `file.copy:`, `file.copy_picks:`,
        /// `file.copy_filtered:`, `file.move_rejects:` and `file.export:` bindings that name a path, batches of them too
        /// (`batch.picks:file.move:./_keep`, #124). A few dozen bindings: on the listing's thread.
        public init(_ config: AppConfig) {
            for target in config.slots.values { add(target) }
            for table in config.keymap.bindings.values {
                for actions in table.values {
                    for action in actions {
                        if let target = action.target, FileOperations.isPathLike(target) { add(target) }
                    }
                }
            }
        }

        /// Leave out the folder of the move or copy target `target` (a path: `FileOperations.isPathLike`). Text only, no
        /// file-system access: an absolute folder is matched under each path of a tree's root (`Rules`).
        public mutating func add(_ target: String) {
            let trimmed = target.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            let expanded = (trimmed as NSString).expandingTildeInPath
            var parts: [Substring] = []
            for part in expanded.split(separator: "/") where part != "." {
                if part == ".." {
                    // `a/../b` is `b`; leading `..` climb above the photo's folder, which any folder of the tree is.
                    if !parts.isEmpty { parts.removeLast() }
                } else {
                    parts.append(part)
                }
            }
            guard !parts.isEmpty else { return }
            let path = ("/" + parts.joined(separator: "/")).lowercased()
            if expanded.hasPrefix("/") { paths.insert(path) } else { endings.insert(path) }
        }

        /// Leave out the folders of `other` too.
        public mutating func formUnion(_ other: Skips) {
            endings.formUnion(other.endings)
            paths.formUnion(other.paths)
        }

        public var isEmpty: Bool { endings.isEmpty && paths.isEmpty }
    }

    /// `Skips` for one tree: the endings, and the absolute folders inside the tree as paths under its root (found under
    /// each of the root's paths, `rootPaths`: as opened and resolved), lower-cased.
    struct Rules {
        let endings: [String]
        let relative: Set<String>

        init(_ skips: Skips, rootPaths: [String]) {
            endings = Array(skips.endings)
            var relative = Set<String>()
            for path in skips.paths {
                for root in rootPaths {
                    let prefix = root.lowercased() + (root.hasSuffix("/") ? "" : "/")
                    if path.hasPrefix(prefix) { relative.insert(String(path.dropFirst(prefix.count))) }
                }
            }
            self.relative = relative
        }

        var isEmpty: Bool { endings.isEmpty && relative.isEmpty }

        /// The folder at `relative` (its path under the root, lower-cased) is left out.
        func contains(_ relative: String) -> Bool {
            if self.relative.contains(relative) { return true }
            guard !endings.isEmpty else { return false }
            let path = "/" + relative
            return endings.contains { path.hasSuffix($0) }
        }
    }

    /// The children of a folder the tree lists: `names` (its visible subfolders) without packages and the folders of
    /// `rules`, in Finder order. `packages` caches what each extension is.
    static func children(_ names: [String], of place: Place, rules: Rules, packages: inout [String: Bool]) -> [String] {
        var kept: [String] = []
        kept.reserveCapacity(names.count)
        let base = place.relative.isEmpty ? "" : place.relative.lowercased() + "/"
        for name in names where !isPackage(name, cache: &packages) {
            if !rules.isEmpty, rules.contains(base + name.lowercased()) { continue }
            kept.append(name)
        }
        return kept.count > 1 ? NaturalSort.sort(kept, by: { $0 }) : kept
    }

    /// A folder whose extension makes it a package for Finder (`.app`, `.photoslibrary`, `.bundle`, …): one
    /// LaunchServices lookup per extension, cached. A name without an extension (most photo folders) costs nothing.
    static func isPackage(_ name: String, cache: inout [String: Bool]) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        guard !ext.isEmpty, !ext.contains(" ") else { return false }
        if let known = cache[ext] { return known }
        let package = UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) ?? false
        cache[ext] = package
        return package
    }

    /// `a` comes before `b` depth first: `a` holds `b`, or the first components where they differ sort that way in
    /// Finder order (paths under the root, `""` for the root itself).
    public static func precedes(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "/"), y = b.split(separator: "/")
        for (p, q) in zip(x, y) where p != q {
            return NaturalSort.precedes(String(p), String(q))
        }
        return x.count < y.count
    }

    /// The folder part of a path under the root (`Ceremony/IMG_1.jpg` → `Ceremony`; `""` for a file of the root).
    public static func folder(ofRelative path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// Lists a tree depth first, one folder at a time (`next`), from the root (`listRoot`). Off the main thread but for
    /// the root at launch: what `next` needs from the config (`Skips`) is worked out at its first call.
    public struct Lister: Sendable {
        public let root: Place
        /// The config whose file operations' folders are left out, read at the first `next`.
        private let config: AppConfig
        /// More folders to leave out (a folder a move made this session).
        private let extraSkips: Skips
        private var rules: Rules?
        private let maximumImages: Int
        private let maximumFolders: Int
        /// The root's subfolders, as its listing found them, until `next` sorts and filters them.
        private var rootSubfolders: [String]?
        /// Folders still to list, the next one last: each folder's children are pushed in reverse Finder order, so they
        /// come off depth first, in Finder order.
        private var pending: [Place] = []
        private var seen: Set<Identity> = []
        private var packages: [String: Bool] = [:]
        /// Images and folders listed so far, the root's (or the rest of the tree's) included.
        public private(set) var images = 0
        public private(set) var folders = 0
        /// The tree holds more than `maximumImages` images or `maximumFolders` folders: the folder the listing stopped
        /// before and those it had yet to list, in order, as paths under the root (their own subfolders are not known).
        public private(set) var beyond: [String] = []
        public var capped: Bool { !beyond.isEmpty }

        private struct Identity: Hashable {
            let device: Int64
            let inode: UInt64
        }

        public init(root: URL, config: AppConfig = .default, skipping extra: Skips = Skips(),
                    maximumImages: Int = FolderTree.maximumImages, maximumFolders: Int = FolderTree.maximumFolders) {
            self.root = Place(url: root, relative: "", depth: 0)
            self.config = config
            extraSkips = extra
            self.maximumImages = maximumImages
            self.maximumFolders = maximumFolders
        }

        /// A lister of `place`'s subtree (a folder a rescan adds) in a tree that has `images` and `folders` already;
        /// `rules` are the tree's.
        init(subtree place: Place, rules: Rules, images: Int, folders: Int, maximumImages: Int, maximumFolders: Int) {
            root = place
            self.images = images
            self.folders = folders
            config = .default
            extraSkips = Skips()
            self.rules = rules
            self.maximumImages = maximumImages
            self.maximumFolders = maximumFolders
            pending = [place]
        }

        /// The root's images, as `FolderScanner.scan` lists them (it throws as `scan` does), its subfolders noted for
        /// `next`. The root's images are never capped.
        public mutating func listRoot() throws -> [ImageFile] {
            let (files, entries) = try FolderScanner.scanTree(root.url)
            seen.insert(Identity(device: entries.device, inode: entries.inode))
            rootSubfolders = entries.subfolders
            images = files.count
            folders = 1
            return files
        }

        /// The root has subfolders that may be listed (before `next` leaves out the packages and skipped ones).
        public var hasSubfolders: Bool { !(rootSubfolders?.isEmpty ?? true) || !pending.isEmpty }

        /// No folder is left to list.
        public var isDone: Bool { !hasSubfolders }

        /// The next folder depth first, with its images (an empty folder too: it is a folder of the tree), or nil once
        /// every folder is listed or the tree reached a bound (`capped`). A folder that cannot be listed (its
        /// permissions) is left out, with its subfolders.
        public mutating func next() -> Folder? {
            let rules = currentRules()
            if let names = rootSubfolders {
                rootSubfolders = nil
                push(FolderTree.children(names, of: root, rules: rules, packages: &packages), of: root)
            }
            while let place = pending.popLast() {
                guard folders < maximumFolders else { return stop(at: place) }
                guard let (files, entries) = try? FolderScanner.scanTree(place.url),
                      seen.insert(Identity(device: entries.device, inode: entries.inode)).inserted else { continue }
                // The folder that would take the tree past its bound is left out, with everything after it.
                guard Self.fits(files.count, after: images, within: maximumImages) else { return stop(at: place) }
                images += files.count
                folders += 1
                push(FolderTree.children(entries.subfolders, of: place, rules: rules, packages: &packages), of: place)
                return Folder(place: place, files: files)
            }
            return nil
        }

        /// A folder of `count` images fits in a tree that has `images`: never one that would take it past `bound`, but for the
        /// first that has any (a large folder alone in the one opened shows, as when it is opened itself).
        static func fits(_ count: Int, after images: Int, within bound: Int) -> Bool {
            count == 0 || images == 0 || images + count <= bound
        }

        /// The folders the listing leaves out (worked out once, at the first `next`: the keymap's walk, the root's
        /// resolved paths).
        private mutating func currentRules() -> Rules {
            if let rules { return rules }
            var skips = Skips(config)
            skips.formUnion(extraSkips)
            let made = Rules(skips, rootPaths: [root.url.path] + BrowseSet.resolvedPaths(root.url))
            rules = made
            return made
        }

        private mutating func stop(at place: Place) -> Folder? {
            beyond = [place.relative] + pending.reversed().map(\.relative)
            pending.removeAll()
            return nil
        }

        private mutating func push(_ names: [String], of place: Place) {
            for name in names.reversed() { pending.append(place.child(name)) }
        }
    }
}
