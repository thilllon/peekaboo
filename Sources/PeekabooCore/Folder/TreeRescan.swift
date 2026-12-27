import Foundation

// A tree's rescan (#120): a folder whose subfolders changed (one made, removed or renamed in Finder, an import) grows or
// loses them, listed off the main thread like the rest of the rescan (#148); the main thread takes the new set in O(1).

extension FolderTree {
    /// What a rescan lists of a folder of a tree: its images (Finder order) and its visible subfolders (unsorted).
    public struct Listing: Sendable {
        public let files: [ImageFile]
        public let subfolders: [String]

        public init(files: [ImageFile], subfolders: [String]) {
            self.files = files
            self.subfolders = subfolders
        }
    }

    /// A tree regrown by a rescan (`regrown`): its set and files now, and whether the listing of the unlisted file's own
    /// folder has that file now.
    public struct Regrown: Sendable {
        public let set: BrowseSet
        public let files: [ImageFile]
        public let listsUnlisted: Bool
    }

    /// The tree of `set` after new listings of some of its folders (`listed`, by item), when the subfolders of any of
    /// them changed: its folders depth first again, each new one listed whole (within what is left of the bounds),
    /// those that stay with their own subfolders, and its images (the listed folders' new ones, the others' from
    /// `browsing`, the set's files when the listing began). A listed folder the tree leaves out now (`skips` gained it:
    /// photos were moved or copied into it, which held none of the set's) goes, with its subfolders. The unlisted file
    /// (one the listing leaves out, which the set keeps while it is on screen) stays among its folder's files until that
    /// folder's listing has it, as in `Rescan(set:)`. Nil when no listed folder's subfolders changed: the set stays, and
    /// `Rescan(set:)` compares the files. File-system access for the new folders: off the main thread.
    /// A merged set's images (#205) are taken apart by folder first; the regrown ones lie folder after folder.
    public static func regrown(_ set: BrowseSet, listed: [(item: Int, result: Result<Listing, Error>)],
                               browsing: [ImageFile], skips: Skips, unlisted: ImageFile? = nil) -> Regrown? {
        guard let tree = set.tree else { return nil }
        var packages: [String: Bool] = [:]
        var changes: [Int: (files: [ImageFile], children: [String])] = [:]
        var regrows = false
        var leftOut = Set<Int>()
        let rules = Rules(skips, rootPaths: [tree.root.path] + tree.rootPaths)
        for (k, result) in listed where tree.places.indices.contains(k) {
            if k > 0, !rules.isEmpty, rules.contains(tree.places[k].relative.lowercased()) {
                leftOut.insert(k)
                regrows = true
                continue
            }
            guard case .success(let listing) = result else { continue }
            let children = FolderTree.children(listing.subfolders, of: tree.places[k], rules: rules, packages: &packages)
            if children != tree.children(of: k).map({ name(of: tree.places[$0]) }) { regrows = true }
            changes[k] = (listing.files, children)
        }
        guard regrows else { return nil }
        let browsing = set.isMerged ? set.apart(browsing) : browsing
        let own = unlisted.flatMap { set.item(of: $0.url) }
        let order = FolderScanner.order
        var listsUnlisted = false
        var places: [Place] = []
        var files: [ImageFile] = []
        places.reserveCapacity(tree.places.count)
        files.reserveCapacity(browsing.count)
        var withImages = 0
        var imagesLeft = max(FolderTree.maximumImages - browsing.count, 0)
        var foldersLeft = max(FolderTree.maximumFolders - tree.places.count, 0)
        func add(_ place: Place, _ own: some Collection<ImageFile>) {
            places.append(place)
            files.append(contentsOf: own)
            if !own.isEmpty { withImages += 1 }
        }
        func grow(_ k: Int) {
            guard !leftOut.contains(k) else { return }  // with its subfolders, its images out of the set
            let place = tree.places[k]
            let change = changes[k]
            if var listing = change?.files {
                if k == own, let unlisted {
                    if listing.contains(unlisted) {
                        listsUnlisted = true
                    } else {
                        // Until its folder's listing has it, among its folder's files, with the stamps the set has.
                        let i = listing.firstIndex { order.precedes(unlisted, $0) } ?? listing.count
                        listing.insert(browsing.first { $0 == unlisted } ?? unlisted, at: i)
                    }
                }
                add(place, listing)
            } else {
                add(place, browsing[set.range(of: k, in: browsing)])
            }
            let old = tree.children(of: k)
            guard let names = change?.children else { return old.forEach(grow) }
            var byName: [String: Int] = [:]
            for c in old { byName[name(of: tree.places[c])] = c }
            for name in names {
                if let c = byName[name] {
                    grow(c)
                    continue
                }
                // A new folder: listed whole, depth first.
                var lister = Lister(subtree: place.child(name), rules: rules, maximumImages: imagesLeft,
                                    maximumFolders: foldersLeft)
                while let folder = lister.next() { add(folder.place, folder.files) }
                imagesLeft = max(imagesLeft - lister.images, 0)
                foldersLeft = max(foldersLeft - lister.folders, 0)
            }
        }
        grow(0)
        let regrownSet = BrowseSet(tree: places, rootPaths: tree.rootPaths, spansFolders: withImages > 1)
        return Regrown(set: regrownSet, files: files, listsUnlisted: listsUnlisted)
    }

    /// A folder opened with its subfolders that browses as one folder (it has none the tree lists), listed again: its
    /// images, as `FolderScanner.scan` lists them, whether it has subfolders the tree lists now (an import made one), and
    /// with `growing`, the tree they make (`Regrown`: its images, then theirs, each subfolder listed whole). File-system
    /// access: off the main thread.
    public static func relisted(_ root: URL, browsing: [ImageFile], skips: Skips, unlisted: ImageFile?,
                                growing: Bool = true) throws -> (files: [ImageFile], hasSubfolders: Bool, tree: Regrown?) {
        let (files, entries) = try FolderScanner.scanTree(root)
        guard !entries.subfolders.isEmpty else { return (files, false, nil) }
        let place = Place(url: root, relative: "", depth: 0)
        let rootPaths = BrowseSet.resolvedPaths(root)
        var packages: [String: Bool] = [:]
        let rules = Rules(skips, rootPaths: [root.path] + rootPaths)
        guard !children(entries.subfolders, of: place, rules: rules, packages: &packages).isEmpty else {
            return (files, false, nil)
        }
        guard growing else { return (files, true, nil) }
        let alone = BrowseSet(tree: [place], rootPaths: rootPaths, spansFolders: false)
        let grown = regrown(alone, listed: [(0, .success(Listing(files: files, subfolders: entries.subfolders)))],
                            browsing: browsing, skips: skips, unlisted: unlisted)
        return (files, true, grown)
    }

    /// The last component of a folder's path under the root.
    private static func name(of place: Place) -> String {
        guard let slash = place.relative.lastIndex(of: "/") else { return place.relative }
        return String(place.relative[place.relative.index(after: slash)...])
    }
}

extension BrowseSet {
    /// List folder item `k` of a tree as a rescan does (#120): its images and its subfolders. File-system access: never
    /// on the main thread.
    public func listTree(_ k: Int) -> Result<FolderTree.Listing, Error> {
        Result {
            let (files, entries) = try FolderScanner.scanTree(items[k].url)
            return FolderTree.Listing(files: files, subfolders: entries.subfolders)
        }
    }
}

extension Rescan {
    /// A tree whose folders changed (`FolderTree.regrown`): its new set and files, against `browsing`, the files when
    /// the listing began. The outcome is a new set of files when they differ (`unchanged` when only the folders did, an
    /// empty folder made, say); `set` is the tree's new set either way. Taking the unlisted file out is a new set, as for
    /// one folder. `always`: as there. `merges`: its images are merged into one timeline (#205). Off the main thread.
    public init(tree regrown: FolderTree.Regrown, browsing: [ImageFile], unlisted: ImageFile?, shown: ImageFile?,
                always: Bool = false, merges: Bool = false) {
        comparedOnMainThread = Thread.isMainThread
        replaced = []
        readable = []
        let set = regrown.set.merged(merges)
        self.set = set
        listsUnlisted = regrown.listsUnlisted
        let files = merges ? set.timeline(regrown.files).files : regrown.files
        outcome = !always && BrowseSet.sameFiles(browsing[...], files)
            ? .unchanged : .changed(files: files, shown: Self.place(of: shown, in: files))
        guard !listsUnlisted, let unlisted, let i = set.index(of: unlisted.url, in: files) else {
            withoutUnlisted = nil
            return
        }
        var without = files
        without.remove(at: i)
        withoutUnlisted = .changed(files: without, shown: Self.place(of: shown, in: without))
    }
}
