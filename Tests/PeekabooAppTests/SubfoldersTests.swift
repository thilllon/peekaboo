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
        XCTAssertTrue(spin(1) { viewer.window?.title == "Ceremony/Card 2 › c00.jpg — 4/8" }, viewer.window?.title ?? "")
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

    /// Subfolders without images (empty, hidden, packages, links, the folder a slot moves photos to) leave one folder,
    /// as before: plain names, one folder's watcher.
    func testSubfoldersWithoutImagesLeaveOneFolder() throws {
        let viewer = try makeViewer(toml: "[slots]\nkeep = \"./_keep\"\n")
        photos(3, in: folder, prefix: "r")
        photos(1, in: sub("_keep"), prefix: "k")
        photos(1, in: sub(".thumbnails"), prefix: "h")
        photos(1, in: sub("Library.photoslibrary/originals"), prefix: "p")
        try FileManager.default.createDirectory(at: sub("Empty/Deeper"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: sub("Empty").appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(at: sub("Loop"), withDestinationURL: folder)
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "r01.jpg", "r02.jpg"])
        hudStarts(viewer, ["r00.jpg", "1/3"])
        XCTAssertTrue(viewer.treeStats.ended)
        XCTAssertEqual(viewer.treeStats.batches, 0)
        XCTAssertNotNil(property(viewer, "folderWatcher") as FolderWatcher?, "one folder's watcher")
        XCTAssertNil(property(viewer, "treeWatcher") as TreeWatcher?)
    }

    /// First pixel first: the folder's first image is on its way as soon as the folder is listed, the subfolders follow
    /// off the main thread in batches, and the HUD counts the images so far (`1/2…`).
    func testTheFolderShowsFirstAndItsSubfoldersFollowInBatches() throws {
        let viewer = try makeViewer()
        let first = photos(2, in: folder, prefix: "r")
        for k in 0..<3 { try emptyFiles(6_000, in: sub("Card \(k)")) }
        viewer.open([folder])
        var firstWhileListing = false
        var counted = false
        let done = spin(60) {
            if viewer.isListingTree, viewer.pipeline.currentFile?.url == first[0] {
                firstWhileListing = true
                if self.hudLine(viewer).contains("/\(viewer.pipeline.files.count)…") { counted = true }
            }
            return !viewer.isListingTree && !viewer.isListingPendingForTests && viewer.displayedFile?.url == first[0]
        }
        XCTAssertTrue(done, "\(viewer.displayedFile?.name ?? "nothing") on screen")
        XCTAssertTrue(firstWhileListing, "the first image waited for the subfolders")
        XCTAssertTrue(counted, "no count while listing")
        XCTAssertEqual(viewer.pipeline.files.count, 18_002)
        XCTAssertEqual(viewer.pipeline.index, 0)
        XCTAssertGreaterThanOrEqual(viewer.treeStats.batches, 3, "a batch once \(ViewerWindowController.treeBatchImages) images wait")
        XCTAssertEqual(viewer.treeStats.images, 18_002)
        XCTAssertEqual(viewer.treeStats.folders, 4)
        // A batch costs the main thread its own images (O(batch)), not the set's: 1.0 ms for 5,000 in a release build,
        // 6.5 ms for 6,000 in a debug one.
        XCTAssertGreaterThan(viewer.treeStats.longestBatchMs, 0)
        XCTAssertLessThan(viewer.treeStats.longestBatchMs, 50, "a batch took \(viewer.treeStats.longestBatchMs) ms")
        hudStarts(viewer, ["images › r00.jpg", "1/18002"])
        XCTAssertNotNil(property(viewer, "treeWatcher") as TreeWatcher?, "the tree is watched once listed")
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
        // At launch, in the open's turn.
        let launched = try makeViewer()
        launched.presentsSynchronously = true
        launched.open([folder])
        launched.presentsSynchronously = false
        XCTAssertEqual(launched.displayedFile?.name, "c00.jpg", "not presented in the launch's turn")
        XCTAssertTrue(spin(10) { !launched.isListingTree })
        XCTAssertEqual(places(launched).count, 3)
    }

    /// Another open stops the listing of the tree before it: none of its images come later.
    func testAnotherOpenStopsTheListing() throws {
        let viewer = try makeViewer()
        photos(1, in: folder, prefix: "r")
        for k in 0..<30 { try emptyFiles(1_000, in: sub(String(format: "Card %02d", k))) }
        let other = root.appendingPathComponent("other", isDirectory: true)
        let others = photos(2, in: other, prefix: "o")
        viewer.open([folder])
        XCTAssertTrue(spin(10) { viewer.isListingTree }, "the tree was listed before another open")
        viewer.open([other])
        XCTAssertFalse(viewer.isListingTree)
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
        ViewerWindowController.listTree(&lister, after: start, cancellation: cancellation) { message in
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
        viewer.treeBounds = (images: 100, folders: 3)
        openTree(viewer, at: "r00.jpg")
        XCTAssertEqual(places(viewer), ["r00.jpg", "A/a00.jpg", "A/a01.jpg", "B/b00.jpg", "B/b01.jpg"])
        XCTAssertEqual(toastText(viewer), "“images” holds more than Peekaboo lists at once: showing the images of its first 3 "
                       + "folders\nOpen a subfolder for the rest")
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
        // Renamed since (Finder): found in its folder's listing by its file ID, size and date.
        let c01 = sub("Ceremony").appendingPathComponent("c01.jpg")
        let renamed = sub("Ceremony").appendingPathComponent("c01 renamed.jpg")
        try FileManager.default.moveItem(at: c01, to: renamed)
        store = memory.store()
        let moved = try makeViewer(resumeStore: store)
        moved.open([folder])
        XCTAssertTrue(spin(10) {
            moved.displayedFile?.name == "c01 renamed.jpg" && !moved.isListingPendingForTests && !moved.isListingTree
        }, "renamed: \(moved.displayedFile?.name ?? "nothing")")
        XCTAssertEqual(moved.pipeline.index, 3)
        moved.window?.close()
        store.flush()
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
