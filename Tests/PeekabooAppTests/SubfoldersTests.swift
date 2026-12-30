import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// A folder opened with its subfolders (#120, `[general] recursive`): the order and what is left out, the first images
/// before the subfolders are listed and the rest in batches, another open stopping the listing, the bounds, the next and
/// previous folder, and everything that works for one folder working for the tree (picks and the counter, file
/// operations and undo, the watcher, resume, recent items, the image list), on a headless viewer.
final class SubfoldersTests: ViewerTestCase {
    /// A subfolder of the opened folder (`folder`, named `images`).
    private func sub(_ path: String) -> URL { folder.appendingPathComponent(path, isDirectory: true) }

    /// `count` small JPEGs `prefix00.jpg`, … in `directory` (made if needed): quick to decode.
    @discardableResult
    private func photos(_ count: Int, in directory: URL, prefix: String) -> [URL] {
        writeSequence(count, in: directory, prefix: prefix, width: 240, height: 160)
    }

    /// A subfolder `name` with `count` photos comes whole into the folder browsed, by a move: written there photo by photo, the
    /// watcher may list it half written, which fits a bound then and stays as it grows.
    private func bringIn(_ count: Int, _ name: String, prefix: String) throws {
        let made = root.appendingPathComponent("card", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        photos(count, in: made, prefix: prefix)
        try FileManager.default.moveItem(at: made, to: sub(name))
    }

    /// `count` empty files `prefix00000.jpg`, … in `directory`: listed, never shown (a large folder quick to make).
    private func emptyFiles(_ count: Int, in directory: URL, prefix: String = "x") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for i in 0..<count {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(String(format: "%@%05d.jpg", prefix, i)).path,
                                           contents: nil)
        }
    }

    /// Each file of the browsing set by its path under the opened folder.
    private func places(_ viewer: ViewerWindowController) -> [String] {
        let base = folder.path + "/"
        return viewer.pipeline.files.map { $0.url.path.hasPrefix(base) ? String($0.url.path.dropFirst(base.count)) : $0.url.path }
    }

    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    private func hudStarts(_ viewer: ViewerWindowController, _ parts: [String], line: UInt = #line) {
        let shown = hudLine(viewer).components(separatedBy: "  ·  ")
        XCTAssertEqual(Array(shown.prefix(parts.count)), parts, hudLine(viewer), line: line)
    }

    /// Open the folder and wait until its tree is listed and `name` shows a tier.
    private func openTree(_ viewer: ViewerWindowController, at name: String, line: UInt = #line) {
        viewer.open([folder])
        let done = spin(30) {
            !viewer.isListingPendingForTests && !viewer.isListingTree && viewer.displayedFile?.name == name
                && viewer.shownTierForTests != nil
        }
        XCTAssertTrue(done, "\(viewer.displayedFile?.name ?? "nothing") on screen, listing \(viewer.isListingTree)", line: line)
    }

    /// Mark `urls` on disk as `meta.flag` / `meta.rate` would.
    private func tag(_ urls: [URL], _ edit: (FileOperations.Tags) -> FileOperations.Tags) throws {
        let ops = FileOperations()
        for url in urls { try ops.setTags(edit(FileOperations.tags(of: url)), of: url) }
        guard urls.allSatisfy({ !FileOperations.tags(of: $0).names.isEmpty }) else {
            throw XCTSkip("volume does not store Finder tags")
        }
    }

    private func waitForPicks(_ viewer: ViewerWindowController, _ count: Int, line: UInt = #line) {
        let done = spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && self.hudLine(viewer).components(separatedBy: "  ·  ").contains("Picks \(count)")
        }
        XCTAssertTrue(done, "the picks were not read: \(hudLine(viewer))", line: line)
    }

    // MARK: Listing

    /// The folder's own images first, then each subfolder's, depth first, every level in Finder order; the HUD and the
    /// title name each image's folder by its path under the folder opened.
    func testAFolderBrowsesItsSubfoldersDepthFirst() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Reception"), prefix: "e")
        photos(1, in: sub("Ceremony/Card 10"), prefix: "t")
        photos(2, in: sub("Ceremony/Card 2"), prefix: "c")
        let vows = photos(1, in: sub("Ceremony"), prefix: "v")
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "Ceremony/v00.jpg", "Ceremony/Card 2/c00.jpg",
                                        "Ceremony/Card 2/c01.jpg", "Ceremony/Card 10/t00.jpg", "Reception/e00.jpg",
                                        "Reception/e01.jpg"])
        hudStarts(viewer, ["images › r00.jpg", "1/8"])
        viewer.perform(.jump(3))
        hudStarts(viewer, ["Ceremony/Card 2 › c00.jpg", "4/8"])
        viewer.updateTitleNow()   // as at a pause, or the Window menu about to show
        XCTAssertEqual(viewer.window?.title, "Ceremony/Card 2 › c00.jpg — 4/8")
        viewer.perform(.last)
        viewer.perform(.next)
        XCTAssertEqual(toastText(viewer), "Last image")
        // Finder opens a photo of a subfolder: it shows within the set, which stays as it is.
        viewer.open([vows[0]])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, vows[0])
        XCTAssertEqual(viewer.pipeline.files.count, 8)
        XCTAssertFalse(viewer.isListingPendingForTests)
    }

    /// `[general] recursive = false`: the folder alone, as before.
    func testTheSettingOffBrowsesTheFolderAlone() throws {
        let viewer = try makeViewer(toml: "[general]\nrecursive = false\n")
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Ceremony"), prefix: "c")
        openAndWait(viewer, [folder], file: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg"])
        XCTAssertFalse(viewer.isListingTree)
        hudStarts(viewer, ["r00.jpg", "1/2"])
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "No other folder")
        XCTAssertNotNil(property(viewer, "folderWatcher") as FolderWatcher?, "one folder's watcher")
    }

    /// Subfolders the tree leaves out (hidden, packages, links, the folder a slot moves photos to) leave one folder, as
    /// before: plain names, one folder's watcher. A subfolder without photos makes a tree, watched as one, whose photos
    /// keep their plain names while they all come from one folder.
    func testSubfoldersWithoutImagesLeaveOneFolder() throws {
        let viewer = try makeViewer(toml: "[slots]\nkeep = \"./_keep\"\n")
        photos(3, in: folder, prefix: "r")
        photos(1, in: sub("_keep"), prefix: "k")
        photos(1, in: sub(".thumbnails"), prefix: "h")
        photos(1, in: sub("Library.photoslibrary/originals"), prefix: "p")
        try FileManager.default.createSymbolicLink(at: sub("Loop"), withDestinationURL: folder)
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "r02.jpg"])
        hudStarts(viewer, ["r00.jpg", "1/3"])
        XCTAssertTrue(viewer.treeStats.ended)
        XCTAssertEqual(viewer.treeStats.batches, 0)
        XCTAssertNotNil(property(viewer, "folderWatcher") as FolderWatcher?, "one folder's watcher")
        XCTAssertNil(property(viewer, "treeWatcher") as TreeWatcher?)
        // An empty subfolder, and one with a text file only: a tree, whose photos keep their names.
        try FileManager.default.createDirectory(at: sub("Empty/Deeper"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: sub("Empty").appendingPathComponent("notes.txt"))
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "r02.jpg"])
        hudStarts(viewer, ["r00.jpg", "1/3"])
        XCTAssertNil(property(viewer, "folderWatcher") as FolderWatcher?)
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?, "the subfolders are not watched")
    }

    /// First pixel first: the folder's first image is on screen while the subfolders are still listing (its frame is
    /// committed before their listing ends), they follow off the main thread in batches, each appended without building
    /// the whole set's lookup again (O(batch)), and the HUD counts the images so far (`1/2…`).
    func testTheFolderShowsFirstAndItsSubfoldersFollowInBatches() throws {
        let viewer = try makeViewer()
        let first = photos(2, in: folder, prefix: "r")
        for k in 0..<30 { try emptyFiles(600, in: sub(String(format: "Card %02d", k))) }
        var committedWhileListing = false
        viewer.tracksFrames = true
        viewer.onFrameCommitted = { [unowned viewer] record in
            if record.file?.url == first[0], viewer.isListingTree { committedWhileListing = true }
        }
        let hold = ListingHold(viewer)
        viewer.open([folder])
        XCTAssertTrue(spin(30) { committedWhileListing }, "the first image's frame waited for the subfolders")
        XCTAssertEqual(viewer.pipeline.files.map(\.url), first)
        XCTAssertTrue(hudLine(viewer).contains("1/2…"), "no count while listing: \(hudLine(viewer))")
        let rebuilds = viewer.pipeline.stats.positionRebuilds
        hold.release()
        XCTAssertTrue(spin(60) { !viewer.isListingTree }, "the subfolders were not listed")
        viewer.onFrameCommitted = nil
        XCTAssertEqual(viewer.displayedFile?.url, first[0])
        XCTAssertEqual(viewer.pipeline.files.count, 18_002)
        XCTAssertEqual(viewer.pipeline.index, 0)
        XCTAssertGreaterThanOrEqual(viewer.treeStats.batches, 3, "a batch once \(ViewerWindowController.treeBatchImages) images wait")
        XCTAssertEqual(viewer.treeStats.images, 18_002)
        XCTAssertEqual(viewer.treeStats.folders, 31)
        XCTAssertEqual(viewer.pipeline.stats.positionRebuilds, rebuilds, "a batch built the whole set's lookup again")
        hudStarts(viewer, ["images › r00.jpg", "1/18002"])
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?, "the tree is watched once listed")
        // A batch costs the main thread its own images, not the set's: 1.0 ms for 5,000 in a release build. (CPU time, as a
        // busy Mac makes the main thread wait: 4 ms on an M4 Pro in a debug build, 7 ms on its efficiency cores.)
        XCTAssertGreaterThan(viewer.treeStats.longestBatchMs, 0)
        XCTAssertLessThan(viewer.treeStats.longestBatchMs, 50, "a batch took \(viewer.treeStats.longestBatchMs) ms")
    }

    /// A folder without images of its own starts at its first subfolder's (listed first), and a tree without any says
    /// so.
    func testAFolderWithoutImagesStartsAtItsFirstSubfoldersImages() throws {
        let viewer = try makeViewer()
        try FileManager.default.createDirectory(at: sub("A empty"), withIntermediateDirectories: true)
        photos(2, in: sub("Ceremony"), prefix: "c")
        photos(1, in: sub("Reception"), prefix: "e")
        openTree(viewer, at: "c00.jpg")
        XCTAssertEqual(places(viewer), ["Ceremony/c00.jpg", "Ceremony/c01.jpg", "Reception/e00.jpg"])
        hudStarts(viewer, ["Ceremony › c00.jpg", "1/3"])
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("A/B"), withIntermediateDirectories: true)
        viewer.open([empty])
        XCTAssertTrue(spin(10) { self.hudMessage(viewer) == "No images in “empty”\nDrop images here or press ⌘O" },
                      hudMessage(viewer) ?? "no message")
        viewer.window?.close()
        // At launch, in the open's turn, unless the search took longer than its share of that (`launchSearchMs`): a busy Mac may
        // stand still for as long once, not each time.
        var inTurn: String?
        for _ in 0..<10 where inTurn == nil {
            let launched = try makeViewer()
            launched.presentsSynchronously = true
            launched.open([folder])
            launched.presentsSynchronously = false
            inTurn = launched.displayedFile?.name
            XCTAssertTrue(spin(10) { launched.displayedFile?.name == "c00.jpg" && !launched.isListingTree && places(launched).count == 3 },
                          "\(places(launched))")
            launched.window?.close()
        }
        XCTAssertEqual(inTurn, "c00.jpg", "never presented in the launch's turn")
    }

    /// Another open stops the listing of the tree before it: none of its images come later.
    func testAnotherOpenStopsTheListing() throws {
        let viewer = try makeViewer()
        photos(1, in: folder, prefix: "r")
        for k in 0..<3 { try emptyFiles(10, in: sub("Card \(k)")) }
        let other = root.appendingPathComponent("other", isDirectory: true)
        let others = photos(2, in: other, prefix: "o")
        let hold = ListingHold(viewer)
        viewer.open([folder])
        XCTAssertTrue(spin(30) { viewer.isListingTree }, "the first image waited for the subfolders")
        viewer.open([other])
        XCTAssertFalse(viewer.isListingTree)
        hold.release()
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests && viewer.displayedFile?.url == others[0] })
        spin(1)  // the tree's listing, had it gone on, would have handed over its images by now
        XCTAssertEqual(viewer.pipeline.files.map(\.url), others)
        hudStarts(viewer, ["o00.jpg", "1/2"])
    }

    /// The loop of the listing stops between two folders once cancelled, and hands over nothing more.
    func testACancelledListingStopsBetweenTwoFolders() throws {
        try emptyFiles(ViewerWindowController.treeBatchImages, in: sub("A"))
        for k in 0..<5 { try emptyFiles(10, in: sub("B\(k)")) }
        var lister = FolderTree.Lister(root: folder)
        XCTAssertEqual(try lister.listRoot(), [])
        let start = ViewerWindowController.TreeStart(places: [lister.root], withImages: 0, set: nil, continues: true)
        let cancellation = ListingCancellation()
        var batches = 0
        var ended = false
        ViewerWindowController.listTree(&lister, after: start, since: TreeWatcher.currentEvent,
                                        cancellation: cancellation) { message in
            switch message {
            case .batch: batches += 1
            case .end: ended = true
            }
            cancellation.cancel()  // another open, as the first batch is handed over
        }
        XCTAssertEqual(batches, 1)
        XCTAssertFalse(ended, "a cancelled listing hands over its end")
        XCTAssertEqual(lister.folders, 2, "listed on past the cancellation")
    }

    /// The search for the first images of a folder without any (and the folders listed up to a resumed photo) stops
    /// between two folders once another open cancels it.
    func testACancelledSearchForTheFirstImagesStops() throws {
        for k in 0..<5 { try FileManager.default.createDirectory(at: sub("A\(k)"), withIntermediateDirectories: true) }
        photos(1, in: sub("B"), prefix: "b")
        var lister = FolderTree.Lister(root: folder)
        XCTAssertEqual(try lister.listRoot(), [])
        let cancellation = ListingCancellation()
        cancellation.cancel()
        let stopped = ViewerWindowController.treeStart(&lister, root: [], folder: folder, through: nil, since: nil,
                                                       cancellation: cancellation)
        XCTAssertEqual(lister.folders, 1, "listed on past the cancellation")
        XCTAssertEqual(stopped.files, [])
        let found = ViewerWindowController.treeStart(&lister, root: [], folder: folder, through: nil, since: nil,
                                                     cancellation: ListingCancellation())
        XCTAssertEqual(found.files.map(\.name), ["b00.jpg"])
        XCTAssertEqual(lister.folders, 7)
    }

    /// A tree that reaches a bound on the way to the photo it was left on still ends its listing, which says that a part of
    /// it shows.
    func testATreeThatStopsBeforeTheResumedPhotoSaysSo() throws {
        let r = photos(1, in: folder, prefix: "r")
        for name in ["A", "B", "C"] { photos(2, in: sub(name), prefix: name.lowercased()) }
        var lister = FolderTree.Lister(root: folder, maximumImages: 4)
        let start = ViewerWindowController.treeStart(&lister, root: try lister.listRoot(), folder: folder, through: "C/c00.jpg",
                                                     since: nil, cancellation: ListingCancellation())
        XCTAssertEqual(start.files.map(\.name), [r[0].lastPathComponent, "a00.jpg", "a01.jpg"])
        XCTAssertTrue(start.start.continues)
        XCTAssertEqual(start.start.set?.tree?.beyond, ["B", "C"])
        var capped = false, beyond: [String]?
        ViewerWindowController.listTree(&lister, after: start.start, since: TreeWatcher.currentEvent,
                                        cancellation: ListingCancellation()) { message in
            if case .end(let set, _, let isCapped, _, _, _) = message {
                (capped, beyond) = (isCapped, set?.tree?.beyond)
            }
        }
        XCTAssertTrue(capped)
        XCTAssertEqual(beyond, ["B", "C"])
    }

    /// At launch the search for the first images of a folder whose first subfolders hold none lists a few dozen folders
    /// at most in the open's turn (it never freezes the launch); the listing thread finds them, and they show.
    func testAtLaunchALongSearchForTheFirstImagesGoesOnOffTheMainThread() throws {
        for k in 0..<(ViewerWindowController.launchSearchFolders + 8) {
            try FileManager.default.createDirectory(at: sub(String(format: "A%03d", k)), withIntermediateDirectories: true)
        }
        let b = photos(2, in: sub("B"), prefix: "b")
        let viewer = try makeViewer()
        viewer.presentsSynchronously = true
        viewer.open([folder])
        viewer.presentsSynchronously = false
        XCTAssertNil(viewer.displayedFile, "the whole search ran in the launch's turn")
        XCTAssertTrue(viewer.isListingPendingForTests)
        XCTAssertTrue(spin(10) {
            viewer.displayedFile?.url == b[0] && viewer.shownTierForTests != nil && !viewer.isListingPendingForTests
                && !viewer.isListingTree
        }, "\(viewer.displayedFile?.name ?? "nothing") on screen")
        XCTAssertEqual(places(viewer), ["B/b00.jpg", "B/b01.jpg"])
        hudStarts(viewer, ["b00.jpg", "1/2"])
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?)
    }

    /// A huge tree stops at its bounds, and a toast says what it shows and how to see the rest.
    func testAHugeTreeStopsAtItsBoundsAndSaysSo() throws {
        let viewer = try makeViewer()
        viewer.treeBounds = (images: 4, folders: 100)
        photos(1, in: folder, prefix: "r")
        for name in ["A", "B", "C"] { photos(2, in: sub(name), prefix: name.lowercased()) }
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg", "A/a01.jpg"])
        XCTAssertTrue(viewer.treeStats.capped)
        XCTAssertEqual(toastText(viewer),
                       "“images” holds more than Peekaboo lists at once: showing its first 3 images\nOpen a subfolder for the rest")
        // Something changes in it: it is listed again, within its bounds.
        let compared = viewer.rescanStats.compared
        viewer.rescanFolder()
        XCTAssertTrue(spin(10) { viewer.rescanStats.compared > compared })
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg", "A/a01.jpg"])
        viewer.treeBounds = (images: 100, folders: 3)
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg", "A/a01.jpg", "B/b00.jpg", "B/b01.jpg"])
        XCTAssertEqual(toastText(viewer), "“images” holds more than Peekaboo lists at once: showing the images of its first 3 "
                       + "folders\nOpen a subfolder for the rest")
    }

    /// A tree that an import takes past a bound says so then, and no longer once it fits again.
    func testATreeThatAnImportTakesPastABoundSaysSo() throws {
        let viewer = try makeViewer()
        viewer.treeBounds = (images: 4, folders: 100)
        photos(1, in: folder, prefix: "r")
        photos(1, in: sub("A"), prefix: "a")
        openTree(viewer, at: "r00.jpg")
        XCTAssertFalse(viewer.treeStats.capped)
        try bringIn(3, "B", prefix: "b")
        try bringIn(1, "C", prefix: "c")
        viewer.rescanFolder()
        XCTAssertTrue(spin(10) { viewer.treeStats.capped })
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg"])
        XCTAssertEqual(toastText(viewer),
                       "“images” holds more than Peekaboo lists at once: showing its first 2 images\nOpen a subfolder for the rest")
        try FileManager.default.removeItem(at: sub("B"))
        viewer.rescanFolder()
        XCTAssertTrue(spin(10) { self.places(viewer) == ["r00.jpg", "A/a00.jpg", "C/c00.jpg"] }, "\(places(viewer))")
        XCTAssertFalse(viewer.treeStats.capped)
    }

    /// What a tree shows stays: a subfolder listed while an import still writes it grows with it, also past the bound. Nothing
    /// is left out, so nothing is said, until a folder comes that does not fit any more.
    func testASubfolderThatGrowsPastABoundShowsWhole() throws {
        let viewer = try makeViewer()
        viewer.treeBounds = (images: 4, folders: 100)
        photos(1, in: folder, prefix: "r")
        photos(1, in: sub("A"), prefix: "a")
        openTree(viewer, at: "r00.jpg")
        photos(5, in: sub("A"), prefix: "a")
        viewer.rescanFolder()
        let whole = ["r00.jpg"] + (0..<5).map { "A/a0\($0).jpg" }
        XCTAssertTrue(spin(10) { self.places(viewer) == whole }, "\(places(viewer))")
        XCTAssertFalse(viewer.treeStats.capped)
        XCTAssertNil(toastText(viewer))
        try bringIn(1, "B", prefix: "b")
        viewer.rescanFolder()
        XCTAssertTrue(spin(10) { viewer.treeStats.capped })
        XCTAssertEqual(places(viewer), whole)
        XCTAssertEqual(toastText(viewer),
                       "“images” holds more than Peekaboo lists at once: showing its first 6 images\nOpen a subfolder for the rest")
    }

    /// The photos that a cull takes away make room for the folder that a bound left out.
    func testPhotosTakenAwayMakeRoomForAFolderLeftOut() throws {
        let viewer = try makeViewer()
        viewer.treeBounds = (images: 5, folders: 100)
        photos(1, in: folder, prefix: "r")
        photos(3, in: sub("A"), prefix: "a")
        photos(2, in: sub("B"), prefix: "b")
        openTree(viewer, at: "r00.jpg")
        XCTAssertTrue(spin(10) { viewer.treeStats.capped })
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg", "A/a01.jpg", "A/a02.jpg"])
        viewer.perform(.next)
        viewer.perform(.move(root.appendingPathComponent("out", isDirectory: true).path))
        viewer.rescanFolder()  // (as the folder's event asks)
        XCTAssertTrue(spin(10) { self.places(viewer) == ["r00.jpg", "A/a01.jpg", "A/a02.jpg", "B/b00.jpg", "B/b01.jpg"] },
                      "\(places(viewer))")
        XCTAssertFalse(viewer.treeStats.capped)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a01.jpg")
    }

    /// A folder with more images than a tree lists shows all of its own: it is not past the bound for an empty folder in it, nor
    /// any more once the only folder left out is gone.
    func testAFolderThatShowsAllItsImagesIsNotPastTheBound() throws {
        let viewer = try makeViewer()
        viewer.treeBounds = (images: 4, folders: 100)
        photos(6, in: folder, prefix: "r")
        openTree(viewer, at: "r00.jpg")
        func rescan(_ change: () throws -> Void) rethrows {
            spin(0.3)
            let before = viewer.rescanStats.compared
            try change()
            viewer.rescanFolder()
            XCTAssertTrue(spin(10) { viewer.rescanStats.compared > before })
            spin(0.3)
        }
        try rescan { try FileManager.default.createDirectory(at: sub("Empty"), withIntermediateDirectories: true) }
        XCTAssertFalse(viewer.treeStats.capped)
        XCTAssertNil(toastText(viewer))
        try rescan { try bringIn(2, "More", prefix: "m") }
        XCTAssertTrue(viewer.treeStats.capped)
        XCTAssertEqual(places(viewer).count, 6)
        try rescan { try FileManager.default.removeItem(at: sub("More")) }
        XCTAssertFalse(viewer.treeStats.capped)
        // The same of one that was left out as the folder was opened: that shows as one folder.
        photos(2, in: sub("More"), prefix: "m")
        try FileManager.default.removeItem(at: sub("Empty"))
        viewer.open([writeSequence(1, in: root.appendingPathComponent("elsewhere"))[0]])
        openTree(viewer, at: "r00.jpg")
        XCTAssertTrue(spin(10) { viewer.treeStats.capped })
        try rescan { try FileManager.default.removeItem(at: sub("More")) }
        XCTAssertFalse(viewer.treeStats.capped)
        XCTAssertEqual(places(viewer).count, 6)
    }

    // MARK: Next and previous folder

    /// `nav.next_folder` / `nav.prev_folder` (⌥↓ / ⌥↑): the first image of the next or previous folder that has any; at the
    /// ends a toast says so; going back is a step backwards.
    func testTheNextAndPreviousFolderGoToTheirFirstImage() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Ceremony"), prefix: "c")
        try FileManager.default.createDirectory(at: sub("Dinner"), withIntermediateDirectories: true)
        photos(2, in: sub("Reception"), prefix: "e")
        openTree(viewer, at: "r00.jpg")
        viewer.perform(.next)
        viewer.perform(.nextFolder)
        XCTAssertEqual(places(viewer)[viewer.pipeline.index], "Ceremony/c00.jpg")
        viewer.perform(.nextFolder)
        XCTAssertEqual(places(viewer)[viewer.pipeline.index], "Reception/e00.jpg", "past the empty folder")
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "Last folder")
        XCTAssertEqual(viewer.pipeline.index, 4)
        viewer.perform(.next)
        viewer.perform(.previousFolder)
        XCTAssertEqual(places(viewer)[viewer.pipeline.index], "Ceremony/c00.jpg")
        XCTAssertLessThan(viewer.pipeline.navigation.direction, 0, "a step backwards")
        viewer.perform(.previousFolder)
        XCTAssertEqual(viewer.pipeline.index, 0)
        viewer.perform(.previousFolder)
        XCTAssertEqual(toastText(viewer), "First folder")
        // Its keys, in either context.
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_DownArrow, characters: "\u{F701}", modifiers: [.option])))
        XCTAssertEqual(viewer.pipeline.index, 2)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_UpArrow, characters: "\u{F700}", modifiers: [.option])))
        XCTAssertEqual(viewer.pipeline.index, 0)
        // Several folders opened together: their folders.
        let trip = root.appendingPathComponent("Trip", isDirectory: true)
        photos(2, in: trip, prefix: "t")
        openAndWait(viewer, [trip, sub("Reception")], file: "t00.jpg")
        viewer.perform(.nextFolder)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "e00.jpg")
    }

    /// While the folders are still listing, going on to the next folder says that more come (not that this is the last
    /// or the only folder); the folder's own photos are its first folder.
    func testTheFolderKeysSayTheFoldersAreStillListing() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        photos(1, in: sub("A"), prefix: "a")
        // At launch the root is listed in the open's turn, and nothing of its subfolders' listing has reached the main
        // thread before the test turns the run loop.
        viewer.presentsSynchronously = true
        viewer.open([folder])
        viewer.presentsSynchronously = false
        XCTAssertTrue(viewer.isListingTree)
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "Still listing the folders")
        viewer.perform(.previousFolder)
        XCTAssertEqual(toastText(viewer), "First folder")
        XCTAssertTrue(spin(10) { !viewer.isListingTree })
        viewer.perform(.nextFolder)
        XCTAssertEqual(places(viewer)[viewer.pipeline.index], "A/a00.jpg")
        // Several folders opened together, the first one shown while the others list.
        let trip = root.appendingPathComponent("Trip", isDirectory: true)
        photos(1, in: trip, prefix: "t")
        viewer.presentsSynchronously = true
        viewer.open([trip, sub("A")])
        viewer.presentsSynchronously = false
        XCTAssertTrue(viewer.isListingPendingForTests)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "t00.jpg")
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "Still listing the folders")
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests })
    }

    // MARK: Everything that works for one folder

    /// Picks, the counter and the picks-only view across the tree (the next folder there is the next folder's first pick).
    func testPicksAndTheCounterWorkAcrossTheTree() throws {
        let viewer = try makeViewer()
        let r = photos(2, in: folder, prefix: "r")
        let c = photos(3, in: sub("Ceremony"), prefix: "c")
        let e = photos(2, in: sub("Reception"), prefix: "e")
        try tag([c[1], e[0]]) { FileOperations.flag("pick", in: $0) }
        try tag([r[1]]) { FileOperations.flag("reject", in: $0) }
        try tag([c[2]]) { FileOperations.rating(4, star: "★", in: $0) }
        openTree(viewer, at: "r00.jpg")
        waitForPicks(viewer, 2)
        hudStarts(viewer, ["images › r00.jpg", "1/7", "★3+ 1", "✗ 1", "Picks 2"])
        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), ["r00.jpg", "Ceremony/c01.jpg", "Reception/e00.jpg"])
        viewer.perform(.next)
        hudStarts(viewer, ["Ceremony › c01.jpg", "Picks 1/2"])
        viewer.perform(.nextFolder)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, e[0])
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "Last folder with picks")
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.count, 7)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, e[0])
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        hudStarts(viewer, ["Reception › e01.jpg", "7/7", "★3+ 1", "✗ 1", "Picks 3"])
    }

    /// A move from a subfolder takes the photo out of the set and an undo puts it back at its place; the folder the move
    /// made (a slot's `./_keep`, or one no slot names) never joins the tree, and the watcher's rescans of the move cost
    /// the main thread nothing (compared off it, the set already reflects them).
    func testAMoveAndItsUndoInASubfolder() throws {
        let viewer = try makeViewer(toml: "[slots]\nkeep = \"./_keep\"\n")
        photos(2, in: folder, prefix: "r")
        let c = photos(3, in: sub("Ceremony"), prefix: "c")
        photos(2, in: sub("Reception"), prefix: "e")
        openTree(viewer, at: "r00.jpg")
        let all = places(viewer)
        viewer.perform(.jump(3))
        XCTAssertEqual(viewer.pipeline.currentFile?.url, c[1])
        for target in ["keep", "./_maybe"] {
            let stats = viewer.rescanStats
            viewer.perform(.move(target))
            let made = target == "keep" ? "_keep" : "_maybe"
            XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Ceremony/\(made)/c01.jpg").path), target)
            XCTAssertEqual(places(viewer), all.filter { $0 != "Ceremony/c01.jpg" }, target)
            XCTAssertEqual(viewer.pipeline.currentFile?.url, c[2])
            let revision = viewer.pipeline.filesRevision
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "\(target): no rescan (FSEvents)")
            spin(0.5)
            XCTAssertEqual(places(viewer), all.filter { $0 != "Ceremony/c01.jpg" }, "\(target): the folder joined the tree")
            XCTAssertEqual(viewer.rescanStats.changed, stats.changed, target)
            XCTAssertEqual(viewer.pipeline.filesRevision, revision, "\(target): the set was set again")
            XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, target)
            viewer.perform(.undo)
            XCTAssertEqual(places(viewer), all, target)
            XCTAssertEqual(viewer.pipeline.currentFile?.url, c[1], target)
            hudStarts(viewer, ["Ceremony › c01.jpg", "4/7"])
        }
    }

    /// The same for a slot whose name is typed composed, which no URL of a file holds (#228): the folder it makes is stored as it
    /// was typed, by `file.move:last` too when it was deleted since, and stays out of the tree.
    func testAFolderNamedInHangulIsMadeAsTypedAndStaysOut() throws {
        let slot = "\u{C120}\u{D0DD} caf\u{E9}"
        let viewer = try makeViewer(toml: "[slots]\nkeep = \"\(folder.path)/Ceremony/\(slot)\"\n")
        photos(2, in: folder, prefix: "r")
        photos(3, in: sub("Ceremony"), prefix: "c")
        openTree(viewer, at: "r00.jpg")
        let all = places(viewer)
        viewer.perform(.jump(3))
        for target in ["keep", "last"] {
            let stats = viewer.rescanStats
            viewer.perform(.move(target))
            XCTAssertEqual(toastText(viewer), "Moved to \(slot) (new folder) · ⌘Z", target)
            let made = try FileManager.default.contentsOfDirectory(atPath: sub("Ceremony").path).filter { !$0.hasPrefix("c") }
            XCTAssertEqual(made.map { Array($0.utf8) }, [Array(slot.utf8)], target)
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "\(target): no rescan (FSEvents)")
            spin(0.5)
            XCTAssertEqual(places(viewer), all.filter { $0 != "Ceremony/c01.jpg" }, target)
            viewer.perform(.undo)
            XCTAssertEqual(places(viewer), all, target)
            try FileManager.default.removeItem(at: sub("Ceremony/\(slot)"))
        }
    }

    /// Copies and moves into a folder of the tree that holds none of its photos (an empty `Selects`, one made meanwhile
    /// as the folder panel's New Folder makes it) never join the set: copying the picks there leaves the set and its
    /// picks as they were, and a photo moved there leaves the set, as it leaves one folder. A move into a folder whose
    /// subfolders have photos of the set (none of its own) keeps the photo, at its new place, and theirs.
    func testCopiesAndMovesIntoAFolderWithoutPhotosOfTheTreeStayOut() throws {
        let viewer = try makeViewer()
        let r = photos(2, in: folder, prefix: "r")
        let c = photos(2, in: sub("Ceremony/Card A"), prefix: "c")
        try FileManager.default.createDirectory(at: sub("Selects"), withIntermediateDirectories: true)
        try tag([r[0], c[1]]) { FileOperations.flag("pick", in: $0) }
        openTree(viewer, at: "r00.jpg")
        waitForPicks(viewer, 2)
        let all = places(viewer)
        // Copying the picks into the empty folder of the tree (as Other Folder… chooses it).
        var stats = viewer.rescanStats
        viewer.perform(.copyPicks(sub("Selects").path))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied 2 picks") == true }, toastText(viewer) ?? "no toast")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Selects").appendingPathComponent(c[1].lastPathComponent).path))
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "no rescan (FSEvents)")
        spin(0.5)
        XCTAssertEqual(places(viewer), all, "the copies joined the set")
        waitForPicks(viewer, 2)
        // A folder made in the panel, then a photo moved into it: it leaves the set, and stays out.
        try FileManager.default.createDirectory(at: sub("Album"), withIntermediateDirectories: true)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, r[1])
        stats = viewer.rescanStats
        viewer.perform(.move(sub("Album").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Album/r01.jpg").path))
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "no rescan (FSEvents)")
        spin(0.5)
        XCTAssertEqual(places(viewer), all.filter { $0 != "r01.jpg" }, "the moved photo came back")
        // Into a folder of the set whose photos are its subfolder's: the photo stays, in its new folder, and so do they.
        viewer.perform(.first)
        viewer.perform(.move(sub("Ceremony").path))
        XCTAssertTrue(spin(30) { self.places(viewer).contains("Ceremony/r00.jpg") }, "\(places(viewer))")
        spin(0.5)
        XCTAssertEqual(places(viewer), ["Ceremony/r00.jpg", "Ceremony/Card A/c00.jpg", "Ceremony/Card A/c01.jpg"])
    }

    /// Nor does an export (#127), which is a photo too, wherever in the tree it goes: a folder that it makes, or an empty one.
    func testExportsStayOut() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        photos(1, in: sub("Ceremony"), prefix: "c")
        try FileManager.default.createDirectory(at: sub("Empty"), withIntermediateDirectories: true)
        openTree(viewer, at: "r00.jpg")
        let all = places(viewer)
        for name in ["Web", "Empty"] {
            viewer.perform(.export("size=100 to=./\(name)"))
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
            XCTAssertTrue(FileManager.default.fileExists(atPath: sub(name).appendingPathComponent("r00.jpg").path), name)
            let compared = viewer.rescanStats.compared
            viewer.rescanFolder()
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared && !viewer.isListingAgainForTests })
            XCTAssertEqual(places(viewer), all, name)
        }
    }

    /// A batch of them (#127) makes a folder next to each photo: none is listed, also while it runs.
    func testABatchOfExportsStaysOut() throws {
        let viewer = try makeViewer()
        let r = photos(2, in: folder, prefix: "r"), c = photos(3, in: sub("Ceremony"), prefix: "c")
        try tag([r[1], c[0], c[2]]) { FileOperations.flag("pick", in: $0) }
        openTree(viewer, at: "r00.jpg")
        waitForPicks(viewer, 3)
        let all = places(viewer), reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        FileOperations.beforeExporting = {
            guard $0 == c[2] else { return }
            reached.signal()
            _ = go.wait(timeout: .now() + 60)
        }
        defer {
            go.signal()
            FileOperations.beforeExporting = nil
        }
        func listAgain(_ when: String) {
            let compared = viewer.rescanStats.compared
            viewer.rescanFolder()
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared && !viewer.isListingAgainForTests }, when)
            XCTAssertEqual(places(viewer), all, when)
        }
        viewer.perform(.batch(.picks, .export("size=100 to=./Web")))
        XCTAssertTrue(spin(30) { reached.wait(timeout: .now()) == .success })
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Ceremony/Web/c00.jpg").path))
        listAgain("while it runs")
        go.signal()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Exported 3 picks to Web · ") == true, toastText(viewer) ?? "")
        listAgain("once it is done")
    }

    /// A batch move of the picks across the tree to a relative target (#124): each pick goes to `_keep` next to it, the
    /// set loses them, and opened again the tree leaves every `_keep` out, as it does a `file.move:` binding's.
    func testABatchMoveOfThePicksAcrossTheTreeStaysOut() throws {
        let viewer = try makeViewer(toml: "[keys]\n\"k\" = \"batch.picks:file.move:./_keep\"\n")
        let r = photos(2, in: folder, prefix: "r")
        let c = photos(3, in: sub("Ceremony"), prefix: "c")
        photos(2, in: sub("Reception"), prefix: "e")
        try tag([r[1], c[0], c[2]]) { FileOperations.flag("pick", in: $0) }
        openTree(viewer, at: "r00.jpg")
        waitForPicks(viewer, 3)
        let all = places(viewer)
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .move("./_keep")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "the batch did not end")
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing at the batch's end")
        XCTAssertEqual(toastText(viewer), "Moved 3 picks to _keep · ⌘Z")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("_keep/r01.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Ceremony/_keep/c00.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub("Ceremony/_keep/c02.jpg").path))
        let kept = all.filter { !["r01.jpg", "Ceremony/c00.jpg", "Ceremony/c02.jpg"].contains($0) }
        spin(0.5)
        XCTAssertEqual(places(viewer), kept)
        // Opened again in a new window (as after a relaunch: no folder this session made), the `_keep` folders stay out.
        viewer.window?.close()
        spin(0.05)
        let again = try makeViewer(toml: "[keys]\n\"k\" = \"batch.picks:file.move:./_keep\"\n")
        openTree(again, at: "r00.jpg")
        XCTAssertEqual(places(again), kept)
    }

    /// An open stops watching the folders of the set opened before: one of them changing while the tree lists would
    /// name an item of that set, which is no folder of the tree (listing it once the tree was listed crashed the app).
    func testAnOpenStopsWatchingTheSetBeforeIt() throws {
        let viewer = try makeViewer()
        let cards = (0..<10).map { root.appendingPathComponent("card \($0)", isDirectory: true) }
        for card in cards { photos(1, in: card, prefix: "k") }
        openAndWait(viewer, cards, file: "k00.jpg")
        let watched: [Int: FolderWatcher] = property(viewer, "folderWatchers") ?? [:]
        XCTAssertEqual(watched.count, 10)
        photos(1, in: folder, prefix: "r")
        for k in 0..<10 { try emptyFiles(1_000, in: sub(String(format: "Card %02d", k))) }
        viewer.open([folder])
        let left: [Int: FolderWatcher] = property(viewer, "folderWatchers") ?? [:]
        XCTAssertEqual(left.count, 0, "the watchers of the set before still watch")
        XCTAssertTrue(spin(10) { viewer.isListingTree || viewer.treeStats.ended })
        photos(1, in: cards[9], prefix: "late")  // into the set before's tenth folder, while the tree lists
        XCTAssertTrue(spin(30) { viewer.treeStats.ended })
        spin(0.5)
        XCTAssertEqual(viewer.pipeline.files.count, 10_001)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "r00.jpg")
    }

    /// The opened folder lists no more until the test allows it again (chmod 755) or ends; returns what the viewer says
    /// of it. Skipped where permissions are not enforced.
    private func refuseListing() throws -> String {
        XCTAssertEqual(chmod(folder.path, 0o311), 0)  // -wx--x--x: it cannot be listed (EACCES)
        addTeardownBlock { [folder] in _ = chmod(folder!.path, 0o755) }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        if fd >= 0 { close(fd) }
        guard fd < 0 else { throw XCTSkip("permissions are not enforced for this user") }
        return try XCTUnwrap(ViewerWindowController.accessDeniedToast(POSIXError(.EACCES), folder: folder))
    }

    /// A folder Peekaboo could not read, whose photos are all in subfolders (a card's DCIM): once allowed and the window
    /// is key again, it opens with its subfolders, not as the folder alone.
    func testARefusedFolderListsItsSubfoldersOnceAllowed() throws {
        let viewer = try makeViewer()
        let c = photos(2, in: sub("100CANON"), prefix: "c")
        photos(1, in: sub("101CANON"), prefix: "d")
        let refusal = try refuseListing()
        viewer.open([folder])
        XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests && self.hudMessage(viewer) != nil })
        XCTAssertEqual(hudMessage(viewer), refusal)
        let becomeKey = Notification(name: NSWindow.didBecomeKeyNotification, object: viewer.window)
        viewer.windowDidBecomeKey(becomeKey)  // still refused: nothing changes
        spin(0.3)
        XCTAssertEqual(hudMessage(viewer), refusal)
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        viewer.windowDidBecomeKey(becomeKey)
        XCTAssertTrue(spin(10) {
            viewer.displayedFile?.url == c[0] && !viewer.isListingPendingForTests && !viewer.isListingTree
        }, "\(viewer.displayedFile?.name ?? "nothing") on screen: \(hudMessage(viewer) ?? "")")
        XCTAssertEqual(places(viewer), ["100CANON/c00.jpg", "100CANON/c01.jpg", "101CANON/d00.jpg"])
        XCTAssertNil(hudMessage(viewer))
    }

    /// Allowed, and the window closed, or minimized or hidden (here ordered out), before the rescan that finds the
    /// folder readable lands (a slow volume): the window stays out of sight (#154). It comes back saying the folder is
    /// refused, until it is key again, which opens the folder with its subfolders.
    func testARefusedFolderFoundReadableOutOfSightOpensOnceTheWindowIsBack() throws {
        let viewer = try makeViewer()
        let window = try XCTUnwrap(viewer.window)
        let c = photos(1, in: sub("100CANON"), prefix: "c")
        let becomeKey = Notification(name: NSWindow.didBecomeKeyNotification, object: window)
        let rescanning = { (self.property(viewer, "rescanInFlight") as Bool?) ?? false }
        let ways: [(name: String, leave: () -> Void, comeBack: () -> Void)] = [
            ("closed", { window.close() }, { viewer.reopen() }),
            ("ordered out", { window.orderOut(nil) }, { viewer.showWindow(nil) }),
        ]
        for way in ways {
            let refusal = try refuseListing()
            viewer.open([folder])
            XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests && self.hudMessage(viewer) != nil }, way.name)
            XCTAssertEqual(hudMessage(viewer), refusal, way.name)
            XCTAssertEqual(chmod(folder.path, 0o755), 0)
            viewer.windowDidBecomeKey(becomeKey)
            XCTAssertTrue(rescanning(), "\(way.name): becoming key did not list the refused folder again")
            // In the turn of the rescan: it lands in a later one (the test serves the main queue only when it spins).
            way.leave()
            XCTAssertTrue(spin(10) { !rescanning() }, "\(way.name): the rescan did not land")
            XCTAssertFalse(window.isVisible, "\(way.name): the rescan showed the window again")
            XCTAssertEqual(hudMessage(viewer), refusal, "\(way.name): the folder was opened out of sight")
            way.comeBack()
            XCTAssertTrue(window.isVisible, way.name)
            XCTAssertEqual(hudMessage(viewer), refusal, way.name)
            viewer.windowDidBecomeKey(becomeKey)  // as the window back on screen becomes key
            XCTAssertTrue(spin(10) {
                viewer.displayedFile?.url == c[0] && !viewer.isListingPendingForTests && !viewer.isListingTree
            }, "\(way.name): \(viewer.displayedFile?.name ?? "nothing") on screen: \(hudMessage(viewer) ?? "")")
            XCTAssertEqual(places(viewer), ["100CANON/c00.jpg"], way.name)
            XCTAssertNil(hudMessage(viewer), way.name)
        }
    }

    /// Subfolders without photos when the folder opens (cards to be imported into), and ones made later, also in a folder
    /// that had none: the photos that reach them join the set, named by their folder once they come from more than one.
    func testPhotosThatReachTheSubfoldersLaterJoin() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        try FileManager.default.createDirectory(at: sub("Card 1"), withIntermediateDirectories: true)
        openTree(viewer, at: "r00.jpg")
        hudStarts(viewer, ["r00.jpg", "1/2"])
        photos(2, in: sub("Card 1"), prefix: "a")
        XCTAssertTrue(spin(30) { self.places(viewer).count == 4 }, "\(places(viewer))")
        hudStarts(viewer, ["images › r00.jpg", "1/4"])
        photos(2, in: sub("Card 2"), prefix: "b")
        XCTAssertTrue(spin(30) { self.places(viewer).count == 6 }, "\(places(viewer))")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "Card 1/a00.jpg", "Card 1/a01.jpg", "Card 2/b00.jpg",
                                        "Card 2/b01.jpg"])
        // A folder without any subfolder, which an import gives one, and photos copied there later.
        let flat = root.appendingPathComponent("flat", isDirectory: true)
        photos(1, in: flat, prefix: "f")
        openAndWait(viewer, [flat], file: "f00.jpg")
        XCTAssertNotNil(property(viewer, "folderWatcher") as FolderWatcher?, "one folder's watcher")
        let card = flat.appendingPathComponent("Card 1", isDirectory: true)
        photos(2, in: card, prefix: "g")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 3 }, "\(viewer.pipeline.files.map(\.name))")
        photos(1, in: card, prefix: "h")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 4 }, "\(viewer.pipeline.files.map(\.name))")
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["f00.jpg", "g00.jpg", "g01.jpg", "h00.jpg"])
        hudStarts(viewer, ["flat › f00.jpg", "1/4"])
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?)
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
    }

    /// The tree's watcher starts from the event its own listing began at: a tree listed whole with its first images (a
    /// folder without photos of its own, whose one subfolder has them), opened after another tree, replays nothing of
    /// what changed before it was opened.
    func testATreesWatcherStartsFromItsOwnListing() throws {
        let viewer = try makeViewer()
        photos(1, in: folder, prefix: "r")
        photos(1, in: sub("A"), prefix: "a")
        openTree(viewer, at: "r00.jpg")
        let other = root.appendingPathComponent("other", isDirectory: true)
        photos(2, in: other.appendingPathComponent("Only", isDirectory: true), prefix: "o")
        spin(0.3)
        let compared = viewer.rescanStats.compared
        viewer.open([other])
        XCTAssertTrue(spin(10) {
            viewer.displayedFile?.name == "o00.jpg" && !viewer.isListingPendingForTests && !viewer.isListingTree
        })
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?)
        spin(1)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "the watcher replayed what changed before the open")
    }

    /// The tree's watcher (one stream): a photo added to a subfolder joins at its place, a new subfolder joins with its
    /// photos at its place, a subfolder removed takes its photos away; the photo on screen stays.
    func testTheWatcherFollowsTheTree() throws {
        let viewer = try makeViewer()
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Ceremony"), prefix: "c")
        photos(2, in: sub("Reception"), prefix: "e")
        openTree(viewer, at: "r00.jpg")
        viewer.perform(.next)
        writeImage(sub("Ceremony").appendingPathComponent("c00b.jpg"), width: 240, height: 160, gray: 0.6)
        XCTAssertTrue(spin(30) { self.places(viewer).contains("Ceremony/c00b.jpg") }, "\(places(viewer))")
        photos(2, in: sub("Dinner/Table 1"), prefix: "d")
        XCTAssertTrue(spin(30) { self.places(viewer).contains("Dinner/Table 1/d01.jpg") }, "\(places(viewer))")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "Ceremony/c00.jpg", "Ceremony/c00b.jpg", "Ceremony/c01.jpg",
                                        "Dinner/Table 1/d00.jpg", "Dinner/Table 1/d01.jpg", "Reception/e00.jpg",
                                        "Reception/e01.jpg"])
        try FileManager.default.removeItem(at: sub("Reception"))
        XCTAssertTrue(spin(30) { !self.places(viewer).contains("Reception/e00.jpg") }, "\(places(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "r01.jpg")
        hudStarts(viewer, ["images › r01.jpg", "2/7"])
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        // The new folder is a folder of the tree: the next folder goes there.
        viewer.perform(.nextFolder)
        viewer.perform(.nextFolder)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "d00.jpg")
        hudStarts(viewer, ["Dinner/Table 1 › d00.jpg", "6/7"])
    }

    /// Resume, keyed by the folder opened: a photo of a subfolder is remembered by its path under it, and the folder
    /// opens again at it (its first frame is that photo's), also at launch.
    func testTheFolderOpensAgainAtThePhotoOfASubfolderItWasLeftOn() throws {
        let memory = ResumeMemory()
        var store = memory.store()
        let viewer = try makeViewer(resumeStore: store)
        photos(2, in: folder, prefix: "r")
        photos(3, in: sub("Ceremony"), prefix: "c")
        photos(2, in: sub("Reception"), prefix: "e")
        openTree(viewer, at: "r00.jpg")
        viewer.perform(.jump(3))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "c01.jpg" })
        viewer.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "Ceremony/c01.jpg")
        for launch in [false, true] {
            store = memory.store()
            let next = try makeViewer(resumeStore: store)
            var frames: [String] = []
            next.tracksFrames = true
            next.onFrameCommitted = { record in
                if let name = record.file?.name, frames.last != name { frames.append(name) }
            }
            next.presentsSynchronously = launch
            next.open([folder])
            next.presentsSynchronously = false
            if launch {
                // Found by its path: on screen in the launch's turn, before its folders are listed (off the main thread).
                XCTAssertEqual(next.displayedFile?.name, "c01.jpg")
                XCTAssertTrue(next.isListingPendingForTests)
            }
            XCTAssertTrue(spin(10) {
                next.displayedFile?.name == "c01.jpg" && !next.isListingPendingForTests && !next.isListingTree
            }, "launch \(launch)")
            XCTAssertEqual(frames.first, "c01.jpg", "launch \(launch): \(frames)")
            XCTAssertEqual(next.pipeline.index, 3)
            XCTAssertEqual(places(next).count, 7)
            XCTAssertTrue(spin(3) { self.toastText(next)?.hasPrefix("Resumed at 4/") == true }, toastText(next) ?? "no toast")
            next.window?.close()
        }
        // Renamed since (Finder): found in its folder's listing by its file ID, size and date, also when another file with this
        // size and date has its name.
        let c01 = sub("Ceremony").appendingPathComponent("c01.jpg")
        let renamed = sub("Ceremony").appendingPathComponent("c01 renamed.jpg")
        try FileManager.default.moveItem(at: c01, to: renamed)
        for isTaken in [false, true] {
            if isTaken { try FileManager.default.copyItem(at: renamed, to: c01) }
            store = memory.store()
            let moved = try makeViewer(resumeStore: store)
            moved.open([folder])
            XCTAssertTrue(spin(10) {
                moved.displayedFile?.name == "c01 renamed.jpg" && !moved.isListingPendingForTests && !moved.isListingTree
            }, "renamed, \(isTaken): \(moved.displayedFile?.name ?? "nothing")")
            if !isTaken { XCTAssertEqual(moved.pipeline.index, 3) }
            moved.window?.close()
            store.flush()
        }
        try FileManager.default.removeItem(at: c01)
        let before = try XCTUnwrap(memory.position(of: folder))
        XCTAssertEqual(before.name, "Ceremony/c01.jpg", "the photo resumed at is the one remembered")
        // Edited since: not the photo it was left on; the folder opens at its first photo and keeps the position.
        store = memory.store()
        let edited = try makeViewer(resumeStore: store)
        writeImage(renamed, width: 300, height: 200, gray: 0.9)
        try FileManager.default.moveItem(at: renamed, to: c01)
        openTree(edited, at: "r00.jpg")
        XCTAssertEqual(edited.pipeline.index, 0)
        edited.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder), before, "the position stays until the user moves on")
        // The folder's own photos keep the name they had when it was opened alone.
        store = memory.store()
        let again = try makeViewer(resumeStore: store)
        openTree(again, at: "r00.jpg")
        again.perform(.jump(3))
        XCTAssertTrue(spin(5) { again.displayedFile?.name == "c01.jpg" })
        again.perform(.first)
        again.perform(.next)
        XCTAssertTrue(spin(5) { again.displayedFile?.name == "r01.jpg" })
        again.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "r01.jpg")
    }

    /// A tree left on a photo of a subfolder that has changed since (edited) lists none of its folders past the root
    /// before the first frame, which is the tree's first photo; one renamed in its folder is found there, and shows first.
    func testAResumedPhotoNoLongerThereListsNothingPastTheRootFirst() throws {
        let memory = ResumeMemory()
        var store = memory.store()
        let viewer = try makeViewer(resumeStore: store)
        photos(2, in: folder, prefix: "r")
        for k in 0..<12 { try emptyFiles(500, in: sub(String(format: "A%02d", k))) }
        let z = photos(2, in: sub("Z"), prefix: "z")
        openTree(viewer, at: "r00.jpg")
        viewer.perform(.last)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.url == z[1] })
        viewer.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "Z/z01.jpg")
        /// At launch: the first frame is in the open's turn, with the images listed then.
        func launch() throws -> (viewer: ViewerWindowController, shown: String?, listed: Int) {
            store = memory.store()
            let next = try makeViewer(resumeStore: store)
            next.presentsSynchronously = true
            next.open([folder])
            next.presentsSynchronously = false
            return (next, next.displayedFile?.name, next.pipeline.files.count)
        }
        // Renamed in its folder: found there by its file ID, and on screen before the folders up to it are listed.
        let renamed = sub("Z").appendingPathComponent("z01 renamed.jpg")
        try FileManager.default.moveItem(at: z[1], to: renamed)
        let found = try launch()
        XCTAssertEqual(found.shown, "z01 renamed.jpg")
        XCTAssertEqual(found.listed, 1, "listed before its photo showed")
        XCTAssertTrue(spin(10) { !found.viewer.isListingPendingForTests && !found.viewer.isListingTree })
        XCTAssertEqual(found.viewer.pipeline.currentFile?.url, renamed)
        XCTAssertEqual(found.viewer.pipeline.index, 6_003)
        found.viewer.window?.close()
        // Edited since: the first frame is the root's first photo, and none of the 6,000 files before it waited.
        try FileManager.default.moveItem(at: renamed, to: z[1])
        writeImage(z[1], width: 300, height: 200, gray: 0.9)
        let edited = try launch()
        XCTAssertEqual(edited.shown, "r00.jpg")
        XCTAssertEqual(edited.listed, 2, "the folders up to the photo were listed before the first frame")
        XCTAssertTrue(spin(10) { !edited.viewer.isListingTree })
        XCTAssertEqual(edited.viewer.pipeline.files.count, 6_004)
        XCTAssertEqual(edited.viewer.pipeline.index, 0)
        edited.viewer.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "Z/z01.jpg", "the position stays until the user moves on")
    }

    /// A tree left on the last of its own photos opens again heading forwards (its subfolders follow): marking and going
    /// on goes into them, not back through the folder's photos.
    func testATreeResumedOnTheLastOfItsOwnPhotosGoesOnForwards() throws {
        let memory = ResumeMemory()
        var store = memory.store()
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n", resumeStore: store)
        let r = photos(3, in: folder, prefix: "r")
        let c = photos(2, in: sub("Ceremony"), prefix: "c")
        openTree(viewer, at: "r00.jpg")
        viewer.perform(.jump(2))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.url == r[2] })
        viewer.window?.close()
        store.flush()
        XCTAssertEqual(memory.position(of: folder)?.name, "r02.jpg")
        store = memory.store()
        let next = try makeViewer(toml: "[rating]\nauto_advance = true\n", resumeStore: store)
        next.open([folder])
        XCTAssertTrue(spin(10) { next.displayedFile?.url == r[2] && !next.isListingPendingForTests })
        XCTAssertEqual(next.pipeline.navigation.direction, 1, "heading back from the last of the first images")
        XCTAssertTrue(spin(30) { !next.isListingTree })
        XCTAssertEqual(next.pipeline.index, 2)
        XCTAssertTrue(next.handleKey(keyDown(next, keyCode: kVK_ANSI_P, characters: "p")))
        XCTAssertEqual(next.pipeline.currentFile?.url, c[0], "auto-advance went back")
        XCTAssertEqual(next.pipeline.navigation.direction, 1)
    }

    /// Recent items list the folder opened (not its subfolders), and opening it from there browses its tree again.
    func testRecentItemsListTheFolderOpened() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Ceremony"), prefix: "c")
        delegate.application(NSApp, open: [folder])
        defer { closeWindows(of: delegate) }
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        viewer.pauseDelay = 0.2
        viewer.quietTime = 0.1
        XCTAssertTrue(spin(10) { !viewer.isListingTree && viewer.displayedFile?.name == "r00.jpg" })
        XCTAssertTrue(spin(5) { delegate.recentItems.urls() == [self.folder] }, "\(delegate.recentItems.urls())")
        XCTAssertEqual(viewer.pipeline.files.count, 4)
    }

    /// The image list shows the whole tree, each row with its folder, and follows the batches below its rows.
    func testTheImageListShowsTheTree() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        photos(2, in: folder, prefix: "r")
        photos(2, in: sub("Ceremony"), prefix: "c")
        try emptyFiles(ViewerWindowController.treeBatchImages + 10, in: sub("Reception"))
        viewer.perform(.imageList)
        openTree(viewer, at: "r00.jpg")
        let list: ImageListPanel = try XCTUnwrap(property(viewer, "imageList"))
        viewer.window?.layoutIfNeeded()
        viewer.window?.displayIfNeeded()
        XCTAssertTrue(spin(5) { list.table.numberOfRows == viewer.pipeline.files.count })
        XCTAssertEqual(list.table.numberOfRows, 4 + ViewerWindowController.treeBatchImages + 10)
        let names = Range(list.table.rows(in: list.table.visibleRect)).map { rows in
            rows.compactMap { (list.table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? ImageListCell)?.accessibilityLabel() }
        } ?? []
        XCTAssertEqual(Array(names.prefix(4)), ["images › r00.jpg", "images › r01.jpg", "Ceremony › c00.jpg", "Ceremony › c01.jpg"])
    }
}
