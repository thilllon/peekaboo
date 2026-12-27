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

    /// A tree regrown by a rescan (`regrown`): its set and files now, and the unlisted file as the listing of its own folder
    /// has it now.
    public struct Regrown: Sendable {
        public let set: BrowseSet
        public let files: [ImageFile]
        public let unlistedNow: ImageFile?
    }

    /// The tree of `set` after new listings of some of its folders (`listed`, by item), when the subfolders of any of
    /// them changed, or when there is room now for the first folder that a bound left out (`Tree.beyond`): its folders depth
    /// first again, those that stay with their own subfolders, each new one listed whole, and so are those left out: in
    /// order, up to the first that does not fit, as at an open (what is in the tree stays, also after a new folder that does
    /// not fit); and its images (the listed folders' new ones, the others'
    /// from `browsing`, the set's files when the listing began). A listed folder the tree leaves out now (`skips` gained it:
    /// photos were moved or copied into it, which held none of the set's) goes, with its subfolders. The unlisted file
    /// (one the listing leaves out, which the set keeps while it is on screen) stays among its folder's files until that
    /// folder's listing has it, as in `Rescan(set:)`. Nil when neither is so: the set stays, and `Rescan(set:)` compares the
    /// files. File-system access for the new folders and the first one left out: off the main thread.
    /// A merged set's images (#205) are taken apart by folder first; the regrown ones lie folder after folder.
    public static func regrown(_ set: BrowseSet, listed: [(item: Int, result: Result<Listing, Error>)],
                               browsing: [ImageFile], skips: Skips, unlisted: ImageFile? = nil,
                               maximumImages: Int = FolderTree.maximumImages,
                               maximumFolders: Int = FolderTree.maximumFolders) -> Regrown? {
        guard let tree = set.tree else { return nil }
        var packages: [String: Bool] = [:]
        var changes: [Int: (files: [ImageFile], children: [String])] = [:]
        var regrows = false
        var leftOut = Set<Int>()
        let rules = Rules(skips, rootPaths: [tree.root.path] + tree.rootPaths)
        // The names of the folders a bound left out, by the folder each is in. One the tree leaves out by now makes way.
        var waiting: [String: [String]] = [:]
        for relative in tree.beyond {
            guard rules.isEmpty || !rules.contains(relative.lowercased()) else {
                regrows = true
                continue
            }
            waiting[folder(ofRelative: relative), default: []].append(name(ofRelative: relative))
        }
        /// The subfolders of item `k` known before, in order.
        func known(_ k: Int) -> [String] {
            let names = tree.children(of: k).map { name(ofRelative: tree.places[$0].relative) }
            guard let others = waiting[tree.places[k].relative] else { return names }
            return NaturalSort.sort(names + others, by: { $0 })
        }
        for (k, result) in listed where tree.places.indices.contains(k) {
            if k > 0, !rules.isEmpty, rules.contains(tree.places[k].relative.lowercased()) {
                leftOut.insert(k)
                regrows = true
                continue
            }
            guard case .success(let listing) = result else { continue }
            let children = FolderTree.children(listing.subfolders, of: tree.places[k], rules: rules, packages: &packages)
            if children != known(k) { regrows = true }
            changes[k] = (listing.files, children)
        }
        guard regrows || !tree.beyond.isEmpty else { return nil }
        let browsing = set.isMerged ? set.apart(browsing) : browsing
        // What stays counts first (a folder that is gone, or has another name now, makes room): the set, but for what goes.
        var images = browsing.count, folders = tree.places.count
        for (k, change) in changes { images += change.files.count - set.range(of: k, in: browsing).count }
        if regrows {
            var gone = Set<Int>()
            func leave(_ k: Int) {
                guard gone.insert(k).inserted else { return }
                folders -= 1
                images -= changes[k]?.files.count ?? set.range(of: k, in: browsing).count
                tree.children(of: k).forEach(leave)
            }
            leftOut.forEach(leave)
            for (k, change) in changes {
                let names = Set(change.children)
                for c in tree.children(of: k) where !names.contains(name(ofRelative: tree.places[c].relative)) { leave(c) }
            }
        } else if let first = tree.beyond.first {
            // Photos went, from the tree or from that folder. (One that does not list may be on a disk that went away: the
            // listing of the folder it is in tells whether it is gone.)
            guard folders < maximumFolders,
                  let files = try? FolderScanner.scanTree(tree.root.appendingPathComponent(first, isDirectory: true)).files,
                  Lister.fits(files.count, after: images, within: maximumImages) else { return nil }
        }
        let own = unlisted.flatMap { set.item(of: $0.url) }
        let order = FolderScanner.order
        var unlistedNow: ImageFile?
        var places: [Place] = []
        var files: [ImageFile] = []
        places.reserveCapacity(tree.places.count)
        files.reserveCapacity(browsing.count)
        var withImages = 0
        var beyond: [String] = []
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
                    if let i = Rescan.named(unlisted, in: listing) {
                        unlistedNow = listing[i]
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
            guard let names = change?.children ?? (waiting[place.relative] == nil ? nil : known(k)) else {
                return old.forEach(grow)
            }
            var byName: [String: Int] = [:]
            for c in old { byName[name(ofRelative: tree.places[c].relative)] = c }
            for name in names {
                if let c = byName[name] {
                    grow(c)
                    continue
                }
                // A new folder, or one left out before: listed whole, depth first, if none before it was left out.
                guard beyond.isEmpty else {
                    beyond.append(place.path(of: name))
                    continue
                }
                var lister = Lister(subtree: place.child(name), rules: rules, images: images, folders: folders,
                                    maximumImages: maximumImages, maximumFolders: maximumFolders)
                while let folder = lister.next() { add(folder.place, folder.files) }
                (images, folders, beyond) = (lister.images, lister.folders, lister.beyond)
            }
        }
        grow(0)
        let regrownSet = BrowseSet(tree: places, rootPaths: tree.rootPaths, spansFolders: withImages > 1,
                                   beyond: beyond)
        return Regrown(set: regrownSet, files: files, unlistedNow: unlistedNow)
    }

    /// A folder opened with its subfolders that browses as one folder (it has none the tree lists), listed again: its
    /// images, as `FolderScanner.scan` lists them, whether it has subfolders the tree lists now (an import made one), and
    /// with `growing`, the tree they make (`Regrown`: its images, then theirs, each subfolder listed whole). File-system
    /// access: off the main thread.
    public static func relisted(_ root: URL, browsing: [ImageFile], skips: Skips, unlisted: ImageFile?,
                                growing: Bool = true, maximumImages: Int = FolderTree.maximumImages,
                                maximumFolders: Int = FolderTree.maximumFolders)
        throws -> (files: [ImageFile], hasSubfolders: Bool, tree: Regrown?) {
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
                            browsing: browsing, skips: skips, unlisted: unlisted, maximumImages: maximumImages,
                            maximumFolders: maximumFolders)
        return (files, true, grown)
    }

    /// The last component of a folder's path under the root.
    private static func name(ofRelative path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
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
        unlistedNow = regrown.unlistedNow
        let files = merges ? set.timeline(regrown.files).files : regrown.files
        outcome = !always && BrowseSet.sameFiles(browsing[...], files)
            ? .unchanged : .changed(files: files, shown: Self.place(of: shown, in: files))
        guard unlistedNow == nil, let unlisted, let i = set.index(of: unlisted.url, in: files) else {
            withoutUnlisted = nil
            return
        }
        var without = files
        without.remove(at: i)
        withoutUnlisted = .changed(files: without, shown: Self.place(of: shown, in: without))
    }
}
