import CoreServices
import Darwin
import XCTest
@testable import PeekabooCore

/// A folder opened with its subfolders (#120): the order of the listing, what it leaves out, its bounds, the set it
/// makes and how a rescan regrows it, positions under it, and its watcher. On temporary folders.
final class FolderTreeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("peekaboo-tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A folder at `path` under the root with `names` (3-byte files), as a directory URL.
    @discardableResult
    private func folder(_ path: String, _ names: [String] = []) throws -> URL {
        let url = path.isEmpty ? root! : root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for name in names { try Data([0xFF, 0xD8, 0xFF]).write(to: url.appendingPathComponent(name)) }
        return url
    }

    /// The whole tree as `Lister` lists it: each folder's path under the root, and each image's.
    private func list(_ config: AppConfig = .default, skipping extra: FolderTree.Skips = FolderTree.Skips(),
                      maximumImages: Int = FolderTree.maximumImages, maximumFolders: Int = FolderTree.maximumFolders)
        throws -> (folders: [String], images: [String], lister: FolderTree.Lister) {
        var lister = FolderTree.Lister(root: root, config: config, skipping: extra, maximumImages: maximumImages,
                                       maximumFolders: maximumFolders)
        var folders = [""]
        var images = try lister.listRoot().map(\.name)
        while let next = lister.next() {
            folders.append(next.place.relative)
            images += next.files.map { next.place.relative + "/" + $0.name }
        }
        return (folders, images, lister)
    }

    // MARK: Listing

    /// The folder's own images first, then each subfolder's, depth first, every level in Finder order (`Card 2` before
    /// `Card 10`); folders without images keep their place.
    func testTheFolderFirstThenItsSubfoldersDepthFirstInFinderOrder() throws {
        try folder("", ["b.jpg", "a.jpg", "notes.txt"])
        try folder("Reception", ["r1.jpg"])
        try folder("Ceremony/Card 10", ["c10.jpg"])
        try folder("Ceremony/Card 2", ["c2b.jpg", "c2a.jpg"])
        try folder("Ceremony", ["vows.jpg"])
        try folder("Ceremony/Card 2/Burst", ["burst.jpg"])
        try folder("Empty")
        let (folders, images, lister) = try list()
        XCTAssertEqual(folders, ["", "Ceremony", "Ceremony/Card 2", "Ceremony/Card 2/Burst", "Ceremony/Card 10", "Empty",
                                 "Reception"])
        XCTAssertEqual(images, ["a.jpg", "b.jpg", "Ceremony/vows.jpg", "Ceremony/Card 2/c2a.jpg", "Ceremony/Card 2/c2b.jpg",
                                "Ceremony/Card 2/Burst/burst.jpg", "Ceremony/Card 10/c10.jpg", "Reception/r1.jpg"])
        XCTAssertEqual(lister.images, 8)
        XCTAssertEqual(lister.folders, 7)
        XCTAssertFalse(lister.capped)
        XCTAssertTrue(lister.isDone)
        XCTAssertTrue(FolderTree.precedes("Ceremony", "Ceremony/Card 2"))
        XCTAssertTrue(FolderTree.precedes("Ceremony/Card 2/Burst", "Ceremony/Card 10"))
        XCTAssertFalse(FolderTree.precedes("Reception", "Ceremony/Card 10"))
    }

    /// The root lists as one folder does (`FolderScanner.scan`); a folder without subfolders has none to list.
    func testTheRootListsAsOneFolder() throws {
        try folder("", ["img2.jpg", "img10.jpg", ".hidden.jpg"])
        var lister = FolderTree.Lister(root: root)
        XCTAssertEqual(try lister.listRoot(), try FolderScanner.scan(root))
        XCTAssertFalse(lister.hasSubfolders)
        XCTAssertNil(lister.next())
        XCTAssertTrue(lister.isDone)
    }

    /// Hidden folders (a dot, or Finder's hidden flag), packages, symbolic links to folders (no loops: a link to the
    /// root, a link out of the tree) are left out; a name with a dot that is no package's (`Party.2023`) is a folder.
    func testHiddenFoldersPackagesAndLinksAreLeftOut() throws {
        try folder("", ["a.jpg"])
        try folder(".thumbnails", ["t.jpg"])
        let flagged = try folder("Flagged", ["f.jpg"])
        XCTAssertEqual(chflags(flagged.path, UInt32(UF_HIDDEN)), 0)
        try folder("Photos Library.photoslibrary/originals", ["o.jpg"])
        try folder("Viewer.app/Contents/Resources", ["icon.png"])
        try folder("Plug.bundle", ["p.jpg"])
        try folder("Party.2023", ["p1.jpg"])
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-tree-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        try Data([0xFF, 0xD8, 0xFF]).write(to: outside.appendingPathComponent("out.jpg"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Out"), withDestinationURL: outside)
        let (folders, images, _) = try list()
        XCTAssertEqual(folders, ["", "Party.2023"])
        XCTAssertEqual(images, ["a.jpg", "Party.2023/p1.jpg"])
    }

    /// The folders the file operations move and copy to are left out, at every level: a slot's or a binding's relative
    /// path (`./_keep`, `../Selects`, every reject's `./Dump`), an absolute one inside the tree, a folder a move made this
    /// session; letter case does not count.
    func testTheFoldersOfTheFileOperationsAreLeftOut() throws {
        try folder("", ["a.jpg"])
        try folder("_keep", ["k.jpg"])
        try folder("Card A", ["c.jpg"])
        try folder("Card A/_Keep", ["k2.jpg"])
        try folder("Card A/Rejects", ["r.jpg"])
        try folder("Selects", ["s.jpg"])
        try folder("Picks/Selected", ["p.jpg"])
        try folder("Picks/Other", ["o.jpg"])
        try folder("Made", ["m.jpg"])
        try folder("Dump", ["d.jpg"])
        try folder("For the Web", ["w.jpg"])
        var config = try AppConfig(toml: """
        [slots]
        1 = "./_keep"
        2 = "\(root.appendingPathComponent("Card A/Rejects").path)"
        [keys]
        "s" = "file.copy:../Selects"
        "shift+s" = "file.move:./Picks/./Selected"
        "shift+d" = "file.move_rejects:./Dump"
        "x" = "file.export:size=2048 to=./For the Web"
        """)
        config.slots["3"] = "~/Pictures/Elsewhere"
        var made = FolderTree.Skips()
        made.add(root.appendingPathComponent("Made").path)
        let (folders, images, _) = try list(config, skipping: made)
        XCTAssertEqual(folders, ["", "Card A", "Picks", "Picks/Other"])
        XCTAssertEqual(images, ["a.jpg", "Card A/c.jpg", "Picks/Other/o.jpg"])
        // An absolute folder is found under the root's resolved path too (`/private/var/…` for `/var/…`).
        if let real = realpath(root.path, nil) {
            defer { free(real) }
            var resolved = FolderTree.Skips()
            resolved.add(String(cString: real) + "/Card A")
            XCTAssertEqual(try list(skipping: resolved).folders, ["", "_keep", "Dump", "For the Web", "Made", "Picks",
                                                                  "Picks/Other", "Picks/Selected", "Selects"])
        }
    }

    /// A batch's destination is left out as its action's is (#124): `batch.picks:file.move:./_keep`, a
    /// `batch.filtered:file.copy:` to a path, and `file.copy_filtered:`; a batch of an `exec:` names no folder.
    func testTheFoldersOfBatchMovesAndCopiesAreLeftOut() throws {
        try folder("", ["a.jpg"])
        try folder("_keep", ["k.jpg"])
        try folder("Card A", ["c.jpg"])
        try folder("Card A/_Keep", ["k2.jpg"])
        try folder("Selects", ["s.jpg"])
        try folder("Filtered", ["f.jpg"])
        try folder("Out", ["o.jpg"])
        let config = try AppConfig(toml: """
        [keys]
        "k" = "batch.picks:file.move:./_keep"
        "shift+k" = "batch.filtered:file.copy:../Selects"
        "shift+f" = "file.copy_filtered:./Filtered"
        "shift+e" = "batch.picks:exec:cp {path} ./Out"
        """)
        let (folders, images, _) = try list(config)
        XCTAssertEqual(folders, ["", "Card A", "Out"])
        XCTAssertEqual(images, ["a.jpg", "Card A/c.jpg", "Out/o.jpg"])
    }

    /// A huge tree stops at its bounds: before the folder that would take it past `maximumImages` (the root's own
    /// images always list), or at `maximumFolders`; `capped` says so.
    func testAHugeTreeStopsAtItsBounds() throws {
        try folder("", ["r1.jpg", "r2.jpg"])
        for name in ["A", "B", "C"] { try folder(name, ["\(name)1.jpg", "\(name)2.jpg", "\(name)3.jpg"]) }
        var bounded = try list(maximumImages: 5)
        XCTAssertEqual(bounded.folders, ["", "A"])
        XCTAssertEqual(bounded.images.count, 5)
        XCTAssertTrue(bounded.lister.capped)
        bounded = try list(maximumFolders: 3)
        XCTAssertEqual(bounded.folders, ["", "A", "B"])
        XCTAssertTrue(bounded.lister.capped)
        let whole = try list(maximumImages: 11, maximumFolders: 4)
        XCTAssertEqual(whole.folders, ["", "A", "B", "C"])
        XCTAssertFalse(whole.lister.capped, "exactly at the bounds")
        // The root's own images are never capped.
        let rootOnly = try list(maximumImages: 1)
        XCTAssertEqual(rootOnly.images, ["r1.jpg", "r2.jpg"])
        XCTAssertTrue(rootOnly.lister.capped)
    }

    // MARK: The set

    /// The set of a tree: its folders as items, found under the root's resolved paths; each file's label is its folder's
    /// path under the root (the root's own name for its images); the next and previous folder that has images.
    func testATreesSetFindsItsFoldersAndTheirStarts() throws {
        try folder("", ["a.jpg"])
        try folder("Ceremony", ["c1.jpg", "c2.jpg"])
        try folder("Ceremony/Empty")
        try folder("Reception", ["r1.jpg"])
        var lister = FolderTree.Lister(root: root)
        var places = [lister.root]
        var files = try lister.listRoot()
        while let next = lister.next() {
            places.append(next.place)
            files += next.files
        }
        let set = BrowseSet(tree: places, rootPaths: BrowseSet.resolvedPaths(root), spansFolders: true)
        XCTAssertEqual(set.items.count, 4)
        let tree = try XCTUnwrap(set.tree)
        XCTAssertEqual(tree.root, root)
        XCTAssertEqual(tree.children(of: 0), [1, 3])
        XCTAssertEqual(tree.children(of: 1), [2])
        XCTAssertEqual(set.items.indices.map { tree.label(of: $0) },
                       [root.lastPathComponent, "Ceremony", "Ceremony/Empty", "Reception"])
        XCTAssertEqual(files.map { set.item(of: $0.url) }, [0, 1, 1, 3])
        if let real = realpath(root.path, nil) {
            defer { free(real) }
            let path = String(cString: real)
            XCTAssertNotEqual(path, root.path, "the temporary folder is reached through a link")
            XCTAssertEqual(set.item(of: URL(fileURLWithPath: path + "/Ceremony/c2.jpg")), 1)
            XCTAssertEqual(set.folderItem(atPath: path + "/Ceremony/Empty"), 2)
        }
        XCTAssertEqual(set.range(of: 2, in: files), 3..<3)
        XCTAssertEqual(set.startOfFolder(after: 0, in: files), 1)
        XCTAssertEqual(set.startOfFolder(after: 2, in: files), 3, "past the empty folder")
        XCTAssertNil(set.startOfFolder(after: 3, in: files))
        XCTAssertEqual(set.startOfFolder(before: 3, in: files), 1)
        XCTAssertEqual(set.startOfFolder(before: 2, in: files), 0)
        XCTAssertNil(set.startOfFolder(before: 0, in: files))
        // Among some of its photos: the first of these in the next folder that has one.
        func some(_ photos: [Int]) -> PhotoSubset {
            var selection = PhotoSelection(size: files.count)
            for photo in photos { selection.toggle(photo) }
            return PhotoSubset(selection)
        }
        XCTAssertEqual(set.startOfFolder(after: 0, in: files, among: some([0, 2, 3])), 2)
        XCTAssertEqual(set.startOfFolder(after: 0, in: files, among: some([0, 3])), 3)
        XCTAssertNil(set.startOfFolder(after: 1, in: files, among: some([0, 1, 2])))
        XCTAssertEqual(set.startOfFolder(before: 3, in: files, among: some([0, 2, 3])), 2)
        XCTAssertEqual(set.startOfFolder(before: 3, in: files, among: some([0, 1, 2, 3])), 1)
        XCTAssertEqual(set.startOfFolder(before: 3, in: files, among: some([0, 3])), 0)
        XCTAssertNil(set.startOfFolder(before: 3, in: files, among: some([3])))
        // In a part of the set (the picks-only view), the same.
        let view = [files[0], files[2]]
        XCTAssertEqual(set.startOfFolder(after: 0, in: view), 1)
        XCTAssertNil(set.startOfFolder(after: 1, in: view))
        let back = FileOperations.imageFile(at: root.appendingPathComponent("Ceremony/c1.jpg"))
        XCTAssertEqual(set.insertionIndex(for: back, in: [files[0], files[2], files[3]]), 1)
    }

    /// The tree as the viewer opens it, with these bounds: its set and its images.
    private func open(_ images: Int, _ folders: Int = 1000) throws -> (set: BrowseSet, files: [ImageFile]) {
        var lister = FolderTree.Lister(root: root, maximumImages: images, maximumFolders: folders)
        var places = [lister.root], files = try lister.listRoot()
        while let next = lister.next() {
            places.append(next.place)
            files += next.files
        }
        return (BrowseSet(tree: places, rootPaths: BrowseSet.resolvedPaths(root), spansFolders: true, beyond: lister.beyond), files)
    }

    /// A tree at a bound, listed again after a change: what a new open of the folder would list, whichever of its folders
    /// the rescan looks into. So it takes no folder after one that does not fit, remembers those it left out, and gives the
    /// room of a folder that is gone or renamed, and of photos that went, to the next.
    func testARescanOfATreeAtABoundListsWhatANewOpenWould() throws {
        struct Opened: Equatable {
            var folders: [String], images: [String], beyond: [String]
        }
        func opened(_ set: BrowseSet, _ files: [ImageFile]) -> Opened {
            Opened(folders: set.tree?.places.map(\.relative) ?? [], images: files.map { String($0.url.path.dropFirst(root.path.count)) },
                   beyond: set.tree?.beyond ?? [])
        }
        /// `tree` (images per folder) opened, then for each step its change made and `listed` (nil: every folder) listed again.
        func check(_ what: String, _ tree: KeyValuePairs<String, Int>, images: Int = 1000, folders: Int = 1000, left: [String],
                   steps: [(listed: [String]?, change: () throws -> Void)], line: UInt = #line) throws {
            try FileManager.default.removeItem(at: root)
            try folder("")
            for (path, count) in tree { try fill(path, count) }
            var (set, files) = try open(images, folders)
            for (k, step) in steps.enumerated() {
                try step.change()
                let places = try XCTUnwrap(set.tree?.places)
                let items = places.indices.filter { step.listed?.contains(places[$0].relative) ?? true }
                if let grown = FolderTree.regrown(set, listed: items.map { ($0, set.listTree($0)) }, browsing: files,
                                                  skips: FolderTree.Skips(), maximumImages: images, maximumFolders: folders) {
                    (set, files) = (grown.set, grown.files)
                }
                let fresh = try open(images, folders)
                XCTAssertEqual(opened(set, files), opened(fresh.set, fresh.files), "\(what), step \(k)", line: line)
                let all = set.items.indices.map { ($0, set.listTree($0)) }
                XCTAssertNil(FolderTree.regrown(set, listed: all, browsing: files, skips: FolderTree.Skips(), maximumImages: images,
                                                maximumFolders: folders), "\(what): a new set for no change", line: line)
            }
            XCTAssertEqual(set.tree?.beyond, left, what, line: line)
        }
        func fill(_ path: String, _ count: Int) throws {
            try folder(path, (0..<count).map { "\($0).jpg" })
        }
        func move(_ from: String, _ to: String) throws {
            try FileManager.default.moveItem(at: root.appendingPathComponent(from), to: root.appendingPathComponent(to))
        }
        try check("stopped in a subfolder, the root alone listed", ["": 1, "A/x": 1, "A/y": 3, "B": 1], images: 4,
                  left: ["A/y", "B"], steps: [([""], {}), ([""], { try fill("0", 1) })])
        try check("the folder it stopped in renamed", ["2024/1": 2, "2024/2": 2, "2024/3": 2, "2024/4": 2, "2024/5": 2], images: 7,
                  left: ["2024 trip/4", "2024 trip/5"], steps: [([""], { try move("2024", "2024 trip") }), (nil, {})])
        try check("a folder renamed past the one it stopped at", ["": 1, "A": 4, "B": 3, "C": 1], images: 6,
                  left: ["Z"], steps: [([""], { try move("A", "Z") }), ([""], {})])
        try check("a bound reached by a rescan", ["": 1, "A": 1], images: 6, left: ["B/y", "C"], steps: [
            (nil, { try fill("B/x", 1); try fill("B/y", 4); try fill("C", 1) }), ([""], {}),
        ])
        try check("a large folder renamed, within the bounds", ["": 1, "B": 6, "C": 1], images: 10, left: [], steps: [
            ([""], { try move("B", "B2"); try fill("D", 1) }), ([""], {}),
        ])
        try check("a folder renamed at the bound of folders", ["": 1, "A": 1, "B": 1, "C": 1], folders: 4, left: [],
                  steps: [([""], { try move("B", "B2") })])
        try check("a new folder at the bound of folders", ["": 1, "A": 1, "B": 1], folders: 3, left: ["C"],
                  steps: [([""], { try fill("C", 1) })])
        try check("the folder it stopped at gone", ["": 1, "A": 1, "B": 9, "C": 1], images: 4, left: [],
                  steps: [([""], { try remove("B") })])
        try check("photos gone", ["": 2, "A": 2, "B": 3, "C": 1], images: 6, left: ["C"], steps: [
            ([""], {}), (["A"], { try remove("A/0.jpg") }), (nil, {}),
        ])
        try check("photos gone from the folder it stopped at", ["": 2, "B": 4, "C": 1], images: 5, left: [], steps: [
            ([""], { try remove("B/0.jpg") }), (nil, { try remove("B/1.jpg") }),
        ])
        try check("folders without images past the bound", ["": 6], images: 4, left: ["C", "D"], steps: [
            ([""], { try fill("A", 0); try fill("B/x", 0) }), (nil, { try fill("C", 1); try fill("D", 0) }),
        ])
        func remove(_ path: String) throws { try FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
    }

    /// A folder left out at a bound that the tree leaves out by now (photos are moved into it) is not in the others' way.
    func testAFolderNoLongerOfTheTreeMakesWayAtItsBound() throws {
        try folder("", ["a.jpg"])
        try folder("_keep", (0..<5).map { "\($0).jpg" })
        try folder("A", ["b.jpg"])
        let (set, files) = try open(4)
        XCTAssertEqual(set.tree?.beyond, ["_keep", "A"])
        var skips = FolderTree.Skips()
        skips.add("./_keep")
        let grown = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips,
                                                     maximumImages: 4))
        XCTAssertEqual(grown.files.map(\.name), ["a.jpg", "b.jpg"])
        XCTAssertEqual(grown.set.tree?.beyond, [])
        // Nor is one that was in the tree, listed again alone: its place goes to the next.
        let (before, had) = try open(6)
        XCTAssertEqual(before.tree?.places.map(\.relative), ["", "_keep"])
        let after = try XCTUnwrap(FolderTree.regrown(before, listed: [(1, before.listTree(1))], browsing: had, skips: skips,
                                                     maximumImages: 6))
        XCTAssertEqual(after.files.map(\.name), ["a.jpg", "b.jpg"])
    }

    /// A disk that goes away takes no folder off those left out: the tree is still a part when the disk is back. Nor does one
    /// that goes while the folders are listed. (A folder that is gone goes once the one it is in is listed.)
    func testATreeAtItsBoundIsStillAPartOnceItsDiskIsBack() throws {
        try folder("A", ["1.jpg", "2.jpg", "3.jpg"])
        try folder("B", ["1.jpg", "2.jpg"])
        try folder("C", ["1.jpg"])
        let (set, files) = try open(4)
        XCTAssertEqual(set.tree?.beyond, ["B", "C"])
        let before = set.items.indices.map { ($0, set.listTree($0)) }
        let away = root.appendingPathExtension("away")
        try FileManager.default.moveItem(at: root, to: away)
        defer { try? FileManager.default.removeItem(at: away) }
        for listed in [set.items.indices.map { ($0, set.listTree($0)) }, before] {
            XCTAssertNil(FolderTree.regrown(set, listed: listed, browsing: files, skips: FolderTree.Skips(), maximumImages: 4))
        }
        try FileManager.default.moveItem(at: away, to: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("B"))
        let grown = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files,
                                                     skips: FolderTree.Skips(), maximumImages: 4))
        XCTAssertEqual(grown.set.tree?.places.map(\.relative), ["", "A", "C"])
        XCTAssertEqual(grown.set.tree?.beyond, [])
    }

    /// What is in the tree stays when folders come before it for which there is no room: these are left out, though a new open
    /// would show them first.
    func testATreeAtItsBoundKeepsWhatItHas() throws {
        try folder("B", ["1.jpg", "2.jpg", "3.jpg"])
        let (set, files) = try open(4)
        try folder("A", ["1.jpg", "2.jpg"])
        try folder("C", ["1.jpg"])
        let grown = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files,
                                                     skips: FolderTree.Skips(), maximumImages: 4))
        XCTAssertEqual(grown.set.tree?.places.map(\.relative), ["", "B"])
        XCTAssertEqual(grown.files.count, 3)
        XCTAssertEqual(grown.set.tree?.beyond, ["A", "C"])
    }

    /// The first folder that has images lists whole, however many: a large folder alone in the one opened shows, as it does
    /// opened itself.
    func testAFirstFolderPastTheBoundListsWhole() throws {
        try folder("A", ["1.jpg", "2.jpg", "3.jpg", "4.jpg"])
        try folder("B", ["b.jpg"])
        let listed = try list(maximumImages: 3)
        XCTAssertEqual(listed.images.count, 4)
        XCTAssertEqual(listed.lister.beyond, ["B"])
    }

    /// A rescan of a folder whose subfolders changed regrows the tree: a new folder is listed whole at its place, one
    /// gone goes with its subfolders, a rename is both; the folders not listed keep the images the set had. A new folder
    /// the tree leaves out (a move's `_keep`) changes nothing.
    func testARescanRegrowsTheTreeWhereItsFoldersChanged() throws {
        try folder("", ["a.jpg"])
        try folder("B", ["b.jpg"])
        try folder("D", ["d.jpg"])
        var lister = FolderTree.Lister(root: root)
        var places = [lister.root]
        var files = try lister.listRoot()
        while let next = lister.next() {
            places.append(next.place)
            files += next.files
        }
        let set = BrowseSet(tree: places, rootPaths: BrowseSet.resolvedPaths(root), spansFolders: true)
        var skips = FolderTree.Skips()
        skips.add("./_keep")
        // Nothing changed: no new tree.
        XCTAssertNil(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips))
        try folder("_keep", ["kept.jpg"])
        XCTAssertNil(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips),
                     "a folder the tree leaves out")
        // A new folder with a subfolder, between the two.
        try folder("C/Inner", ["inner.jpg"])
        try folder("C", ["c.jpg"])
        let stamped = files.map { $0.url.lastPathComponent == "d.jpg" ? $0.restamped(FileStamp(size: 9, modified: 9, fileID: $0.fileID)) : $0 }
        let grown = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: stamped, skips: skips))
        XCTAssertEqual(grown.set.tree?.places.map(\.relative), ["", "B", "C", "C/Inner", "D"])
        XCTAssertEqual(grown.files.map(\.name), ["a.jpg", "b.jpg", "c.jpg", "inner.jpg", "d.jpg"])
        XCTAssertEqual(grown.files.last?.byteSize, 9, "a folder not listed keeps the set's images")
        XCTAssertTrue(grown.set.spansFolders)
        let rescan = Rescan(tree: grown, browsing: files, unlisted: nil, shown: files[1])
        XCTAssertNotNil(rescan.set)
        XCTAssertEqual(rescan.outcome, .changed(files: grown.files, shown: 1))
        // A file the listing leaves out (a hidden one, opened within the set) stays among its folder's files while its
        // folder's listing does not have it; the result also holds the set without it.
        let hidden = ImageFile(url: root.appendingPathComponent(".b2.jpg"), name: ".b2.jpg", byteSize: 3, modified: 1, fileID: 9)
        var withHidden = files
        withHidden.insert(hidden, at: 1)
        let kept = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: withHidden, skips: skips,
                                                    unlisted: hidden))
        XCTAssertEqual(kept.files.map(\.name), [".b2.jpg", "a.jpg", "b.jpg", "c.jpg", "inner.jpg", "d.jpg"])
        XCTAssertNil(kept.unlistedNow)
        let keptRescan = Rescan(tree: kept, browsing: withHidden, unlisted: hidden, shown: hidden)
        XCTAssertEqual(keptRescan.outcome, .changed(files: kept.files, shown: 0))
        XCTAssertEqual(keptRescan.withoutUnlisted, .changed(files: grown.files, shown: nil))
        // Renamed and removed.
        try FileManager.default.moveItem(at: root.appendingPathComponent("B"), to: root.appendingPathComponent("E"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("D"))
        let renamed = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips))
        XCTAssertEqual(renamed.set.tree?.places.map(\.relative), ["", "C", "C/Inner", "E"])
        XCTAssertEqual(renamed.files.map(\.name), ["a.jpg", "c.jpg", "inner.jpg", "b.jpg"])
        // An empty folder made: the set changes, the images do not.
        try FileManager.default.removeItem(at: root.appendingPathComponent("C"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("E"), to: root.appendingPathComponent("B"))
        try folder("D", ["d.jpg"])
        try folder("Z")
        let empty = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips))
        let same = Rescan(tree: empty, browsing: files, unlisted: nil, shown: nil)
        XCTAssertEqual(same.outcome, .unchanged)
        XCTAssertEqual(same.set?.items.count, 4)
        XCTAssertTrue(same.holdsFiles)
    }

    /// A folder of the tree that the tree leaves out now (a move or copy put photos into it, which held none of the
    /// set's: `Skips` gained it) goes when its own listing comes, with its subfolders and whatever was copied there; the
    /// other folders keep their images.
    func testARescanDropsAFolderTheTreeLeavesOutNow() throws {
        try folder("", ["a.jpg"])
        try folder("B", ["b.jpg"])
        let selects = try folder("Selects")
        try folder("Selects/Inner")
        var lister = FolderTree.Lister(root: root)
        var places = [lister.root]
        var files = try lister.listRoot()
        while let next = lister.next() {
            places.append(next.place)
            files += next.files
        }
        let set = BrowseSet(tree: places, rootPaths: BrowseSet.resolvedPaths(root), spansFolders: true)
        XCTAssertEqual(set.tree?.places.map(\.relative), ["", "B", "Selects", "Selects/Inner"])
        let k = try XCTUnwrap(set.folderItem(atPath: selects.path))
        // The images of a folder and its subfolders: all of them for the root, none for `Selects` and its subfolder.
        XCTAssertEqual(set.subtreeRange(of: 0, in: files), 0..<2)
        XCTAssertEqual(set.range(of: 0, in: files), 0..<1)
        XCTAssertTrue(set.subtreeRange(of: k, in: files).isEmpty)
        // The copies land there: without the skip they join the set.
        try folder("Selects", ["a.jpg", "b.jpg"])
        let copies = try set.listTree(k).get().files
        let joined = Rescan(set: [(k, .success(copies))], browsing: files, in: set, unlisted: nil, shown: nil)
        XCTAssertEqual(joined.outcome, .changed(files: files + copies, shown: nil))
        var skips = FolderTree.Skips()
        skips.add(BrowseSet.resolvedPaths(selects).last ?? selects.path)
        let dropped = try XCTUnwrap(FolderTree.regrown(set, listed: [(k, set.listTree(k))], browsing: files, skips: skips))
        XCTAssertEqual(dropped.set.tree?.places.map(\.relative), ["", "B"])
        XCTAssertEqual(dropped.files.map(\.name), ["a.jpg", "b.jpg"])
        let rescan = Rescan(tree: dropped, browsing: files, unlisted: nil, shown: nil)
        XCTAssertEqual(rescan.outcome, .unchanged, "its photos never joined")
        XCTAssertNotNil(rescan.set)
        // Listed with the folder it is in, the same.
        let fromRoot = try XCTUnwrap(FolderTree.regrown(set, listed: [(0, set.listTree(0))], browsing: files, skips: skips))
        XCTAssertEqual(fromRoot.set.tree?.places.map(\.relative), ["", "B"])
    }

    /// A folder opened with its subfolders that browses as one folder (none it has holds anything the tree lists, or it
    /// has none), listed again: its images alone while it has no subfolder the tree lists, else the tree they make, which
    /// names the photos' folders once they come from more than one.
    func testAFolderBrowsedAloneBecomesATreeOnceItHasASubfolder() throws {
        try folder("", ["a.jpg", "b.jpg"])
        let browsing = try FolderScanner.scan(root)
        var skips = FolderTree.Skips()
        skips.add("./_keep")
        let flat = try FolderTree.relisted(root, browsing: browsing, skips: skips, unlisted: nil)
        XCTAssertEqual(flat.files, browsing)
        XCTAssertFalse(flat.hasSubfolders)
        XCTAssertNil(flat.tree)
        try folder("_keep", ["kept.jpg"])
        try folder(".thumbnails", ["t.jpg"])
        let leftOut = try FolderTree.relisted(root, browsing: browsing, skips: skips, unlisted: nil)
        XCTAssertFalse(leftOut.hasSubfolders, "only folders the tree leaves out")
        XCTAssertNil(leftOut.tree)
        try folder("Card 1")
        let looked = try FolderTree.relisted(root, browsing: browsing, skips: skips, unlisted: nil, growing: false)
        XCTAssertTrue(looked.hasSubfolders)
        XCTAssertNil(looked.tree, "listed past the folder without growing")
        let empty = try XCTUnwrap(try FolderTree.relisted(root, browsing: browsing, skips: skips, unlisted: nil).tree)
        XCTAssertEqual(empty.set.tree?.places.map(\.relative), ["", "Card 1"])
        XCTAssertEqual(empty.files, browsing)
        XCTAssertFalse(empty.set.spansFolders)
        XCTAssertEqual(Rescan(tree: empty, browsing: browsing, unlisted: nil, shown: nil).outcome, .unchanged)
        try folder("Card 1", ["c1.jpg"])
        try folder("Card 2/Burst", ["c2.jpg"])
        let grown = try XCTUnwrap(try FolderTree.relisted(root, browsing: browsing, skips: skips, unlisted: nil).tree)
        XCTAssertEqual(grown.set.tree?.places.map(\.relative), ["", "Card 1", "Card 2", "Card 2/Burst"])
        XCTAssertEqual(grown.files.map(\.name), ["a.jpg", "b.jpg", "c1.jpg", "c2.jpg"])
        XCTAssertTrue(grown.set.spansFolders)
        // A tree's set names the folders once its images come from more than one: its first and last tell.
        XCTAssertTrue(empty.set.treeSpans(grown.files))
        XCTAssertFalse(empty.set.treeSpans(browsing))
        XCTAssertTrue(empty.set.spanning(true).spansFolders)
        XCTAssertEqual(empty.set.spanning(true).tree?.places, empty.set.tree?.places)
    }

    // MARK: Positions

    /// A photo of a subfolder is remembered by its path under the folder opened; the folder's own photos by their name,
    /// as when it was opened alone.
    func testAPositionInATreeIsThePhotosPathUnderIt() throws {
        try folder("", ["a.jpg"])
        try folder("Ceremony", ["a.jpg", "c.jpg"])
        var lister = FolderTree.Lister(root: root)
        var files = try lister.listRoot()
        while let next = lister.next() { files += next.files }
        let inSubfolder = ResumePosition(files[1], under: root.path)
        XCTAssertEqual(inSubfolder.name, "Ceremony/a.jpg")
        XCTAssertTrue(inSubfolder.isInSubfolder)
        XCTAssertEqual(inSubfolder.index(in: files, under: root.path), 1, "not the root's a.jpg")
        let ofRoot = ResumePosition(files[0], under: root.path)
        XCTAssertEqual(ofRoot, ResumePosition(files[0]))
        XCTAssertEqual(ofRoot.index(in: files, under: root.path), 0)
        XCTAssertEqual(FolderTree.folder(ofRelative: inSubfolder.name), "Ceremony")
        XCTAssertEqual(FolderTree.folder(ofRelative: "a.jpg"), "")
    }

    // MARK: Watching

    /// One stream watches every folder: a file added two levels down names its folder, as the file system spells it.
    func testTheWatcherNamesTheFolderThatChanged() throws {
        let deep = try folder("Ceremony/Card A", ["c.jpg"])
        var changed: [Set<String>?] = []
        let watcher = try XCTUnwrap(TreeWatcher(root: root, latency: 0.02) { changed.append($0) })
        defer { watcher.cancel() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))  // what came before the stream started
        changed.removeAll()
        try Data([0xFF, 0xD8, 0xFF]).write(to: deep.appendingPathComponent("new.jpg"))
        let real = realpath(deep.path, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? deep.path
        let deadline = giveUp(after: 10)
        while !changed.contains(where: { $0?.contains(real) == true }), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(changed.contains { $0?.contains(real) == true }, "\(changed)")
        watcher.cancel()
        changed.removeAll()
        try Data([0xFF, 0xD8, 0xFF]).write(to: deep.appendingPathComponent("after.jpg"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(changed.count, 0, "nothing after cancel")
    }

    /// What an event says the tree must list again: the folder of an item made, removed, renamed or written (a new
    /// subfolder's parent, which regrows there), nothing for an item whose metadata alone changed (a Finder tag: every
    /// pick, reject and rating) or a hidden one, and the path itself for a folder-level event.
    func testAnEventNamesTheFolderOfTheItemThatChanged() {
        func flags(_ values: Int...) -> FSEventStreamEventFlags { FSEventStreamEventFlags(values.reduce(0, |)) }
        let file = kFSEventStreamEventFlagItemIsFile
        let dir = kFSEventStreamEventFlagItemIsDir
        let photo = "/w/Ceremony/IMG_0001.JPG"
        XCTAssertEqual(TreeWatcher.folder(changedBy: photo, flags: flags(file, kFSEventStreamEventFlagItemCreated)),
                       "/w/Ceremony")
        XCTAssertEqual(TreeWatcher.folder(changedBy: photo, flags: flags(file, kFSEventStreamEventFlagItemRenamed)),
                       "/w/Ceremony")
        XCTAssertEqual(TreeWatcher.folder(changedBy: photo, flags: flags(file, kFSEventStreamEventFlagItemModified,
                                                                         kFSEventStreamEventFlagItemXattrMod)),
                       "/w/Ceremony", "written, and its tags")
        XCTAssertEqual(TreeWatcher.folder(changedBy: "/w/Card 2/", flags: flags(dir, kFSEventStreamEventFlagItemRemoved)),
                       "/w", "a folder gone: the one it was in")
        XCTAssertNil(TreeWatcher.folder(changedBy: photo, flags: flags(file, kFSEventStreamEventFlagItemXattrMod)),
                     "a tag written")
        XCTAssertNil(TreeWatcher.folder(changedBy: photo, flags: flags(file, kFSEventStreamEventFlagItemFinderInfoMod,
                                                                       kFSEventStreamEventFlagItemInodeMetaMod)))
        XCTAssertNil(TreeWatcher.folder(changedBy: "/w/Ceremony/.DS_Store",
                                        flags: flags(file, kFSEventStreamEventFlagItemModified)), "hidden")
        XCTAssertEqual(TreeWatcher.folder(changedBy: "/w/Ceremony/", flags: 0), "/w/Ceremony", "a folder-level event")
    }
}
