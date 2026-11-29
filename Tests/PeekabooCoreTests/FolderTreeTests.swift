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
    /// path (`./_keep`, `../Selects`), an absolute one inside the tree, a folder a move made this session; letter case
    /// does not count.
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
        var config = try AppConfig(toml: """
        [slots]
        1 = "./_keep"
        2 = "\(root.appendingPathComponent("Card A/Rejects").path)"
        [keys]
        "s" = "file.copy:../Selects"
        "shift+s" = "file.move:./Picks/./Selected"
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
            XCTAssertEqual(try list(skipping: resolved).folders, ["", "_keep", "Made", "Picks", "Picks/Other", "Picks/Selected",
                                                                  "Selects"])
        }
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
        // In a part of the set (the picks-only view), the same.
        let view = [files[0], files[2]]
        XCTAssertEqual(set.startOfFolder(after: 0, in: view), 1)
        XCTAssertNil(set.startOfFolder(after: 1, in: view))
        let back = FileOperations.imageFile(at: root.appendingPathComponent("Ceremony/c1.jpg"))
        XCTAssertEqual(set.insertionIndex(for: back, in: [files[0], files[2], files[3]]), 1)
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
        let stamped = files.map { $0.url.lastPathComponent == "d.jpg" ? $0.restamped(FileStamp(size: 9, modified: 9)) : $0 }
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
        XCTAssertFalse(kept.listsUnlisted)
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
        let deadline = Date().addingTimeInterval(10)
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
}
