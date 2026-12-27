import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Several folders dropped together browse as one set (#91): navigation, the HUD, picks, file operations and undo,
/// the folder watchers and a folder Peekaboo may not read, on a headless viewer.
final class SeveralFoldersTests: ViewerTestCase {
    private func directory(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }

    /// `Folder/name` of each file of the browsing set.
    private func places(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.name)" }
    }

    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    private func hudStarts(_ viewer: ViewerWindowController, _ parts: [String], line: UInt = #line) {
        let shown = hudLine(viewer).components(separatedBy: "  ·  ")
        XCTAssertEqual(Array(shown.prefix(parts.count)), parts, hudLine(viewer), line: line)
    }

    /// Flag `urls` Pick on disk, as `meta.flag:pick` does.
    private func pick(_ urls: [URL]) throws {
        let ops = FileOperations()
        for url in urls { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    private func waitForPicks(_ viewer: ViewerWindowController, _ count: Int, line: UInt = #line) {
        let done = spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && self.hudLine(viewer).components(separatedBy: "  ·  ").contains("Picks \(count)")
        }
        XCTAssertTrue(done, "the picks were not read: \(hudLine(viewer))", line: line)
    }

    func testSeveralFoldersBrowseOneAfterAnother() throws {
        let viewer = try makeViewer()
        // The same names in both folders: each file is its own.
        let trip = writeSequence(3, in: directory("Trip"))
        let home = writeSequence(2, in: directory("Home"))
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "img00.jpg")
        XCTAssertEqual(places(viewer), ["Trip/img00.jpg", "Trip/img01.jpg", "Trip/img02.jpg", "Home/img00.jpg", "Home/img01.jpg"])
        XCTAssertEqual(viewer.displayedFile?.url, trip[0])
        hudStarts(viewer, ["Trip › img00.jpg", "1/5"])
        viewer.perform(.jump(3))
        hudStarts(viewer, ["Home › img00.jpg", "4/5"])
        XCTAssertTrue(spin(5) { viewer.displayedFile?.url == home[0] }, "\(viewer.displayedFile?.url.path ?? "nothing") on screen")
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(toastText(viewer), "Last image")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[1])
        viewer.perform(.previous)
        viewer.perform(.previous)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, trip[2], "← from a folder's first image goes to the folder before")
        viewer.updateTitleNow()   // as at a pause, or the Window menu about to show
        XCTAssertEqual(viewer.window?.title, "Trip › img02.jpg — 3/5")

        // Finder opens a file of one of the folders: it shows within the set, which stays as it is.
        viewer.open([home[1]])
        XCTAssertEqual(viewer.pipeline.files.count, 5)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[1])
        XCTAssertFalse(viewer.isListingPendingForTests)
    }

    /// First pixel first: the first folder's first image is on its way while a large folder after it is still listed.
    func testTheFirstFolderShowsBeforeTheRestIsListed() throws {
        let viewer = try makeViewer()
        let first = writeSequence(2, in: directory("First"), prefix: "f")
        let large = directory("Large")
        try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
        for i in 0..<15_000 {
            FileManager.default.createFile(atPath: large.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        viewer.open([directory("First"), large])
        var firstWhileListing = false
        let done = spin(30) {
            if viewer.isListingPendingForTests, viewer.pipeline.files.count == 2, viewer.pipeline.currentFile?.url == first[0] {
                firstWhileListing = true
            }
            return !viewer.isListingPendingForTests && viewer.displayedFile?.url == first[0]
        }
        XCTAssertTrue(done, "\(viewer.displayedFile?.name ?? "nothing") on screen")
        XCTAssertTrue(firstWhileListing, "the first image waited for the whole set")
        XCTAssertEqual(viewer.pipeline.files.count, 15_002)
        XCTAssertEqual(viewer.pipeline.index, 0)
    }

    /// At launch (AppKit services the main queue only once it has launched), the first folder is listed in the launch's
    /// turn, as one folder is, and its first image presented from there; the rest follows off the main thread.
    func testAtLaunchTheFirstFolderIsListedInTheLaunchsTurn() throws {
        let viewer = try makeViewer()
        let trip = writeSequence(2, in: directory("Trip"))
        writeSequence(3, in: directory("Home"))
        viewer.presentsSynchronously = true
        viewer.open([directory("Trip"), directory("Home")])
        viewer.presentsSynchronously = false
        XCTAssertEqual(viewer.displayedFile?.url, trip[0], "the first image was not presented in the launch's turn")
        XCTAssertNotNil(viewer.shownTierForTests)
        XCTAssertEqual(places(viewer), ["Trip/img00.jpg", "Trip/img01.jpg"], "the first folder was not listed in this turn")
        XCTAssertTrue(viewer.isListingPendingForTests, "the rest was listed on the main thread")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, trip[0])
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests && viewer.displayedFile?.url == trip[0] })
        XCTAssertEqual(viewer.pipeline.files.count, 5)
    }

    /// At launch the first image file before any folder is presented in the launch's turn, also when something else
    /// comes before it (a video of a camera folder, a sidecar, a document).
    func testAtLaunchTheFirstImageFileIsPresentedInTheLaunchsTurn() throws {
        let trip = writeSequence(2, in: directory("Trip"), prefix: "t")
        let desk = writeSequence(2, in: directory("Desk"), prefix: "d")
        let notes = directory("Desk").appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: notes)
        for (urls, first) in [([desk[0], directory("Trip")], desk[0]), ([notes, desk[1], directory("Trip")], desk[1])] {
            let viewer = try makeViewer()  // launched: nothing on screen yet
            viewer.presentsSynchronously = true
            viewer.open(urls)
            viewer.presentsSynchronously = false
            XCTAssertEqual(viewer.displayedFile?.url, first, "not presented in the launch's turn")
            XCTAssertNotNil(viewer.shownTierForTests)
            XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests })
            XCTAssertEqual(viewer.pipeline.currentFile?.url, first, "the listing took another image on screen")
            XCTAssertEqual(viewer.pipeline.files.map(\.url), [first] + trip)
            viewer.window?.close()
        }
    }

    /// The first image file decodes before anything is listed when something that is not an image comes before it, and
    /// several files browse before they are all stat'ed (one `stat` each, which a network volume makes slow).
    func testTheFirstImageFileShowsFirstAndSeveralFilesBrowseBeforeTheyAreListed() throws {
        let viewer = try makeViewer()
        let desk = directory("Desk")
        let shown = writeSequence(1, in: desk, prefix: "a")[0]
        let notes = desk.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: notes)
        let others = (0..<8_000).map { desk.appendingPathComponent(String(format: "x%05d.jpg", $0)) }
        for url in others { FileManager.default.createFile(atPath: url.path, contents: nil) }
        viewer.open([notes, shown] + others)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, shown, "the first image waits for the listing")
        var browsedWhileListing = false
        let done = spin(30) {
            if viewer.isListingPendingForTests, viewer.pipeline.files.count == 8_001 { browsedWhileListing = true }
            return !viewer.isListingPendingForTests && viewer.displayedFile?.url == shown
        }
        XCTAssertTrue(done, "\(viewer.displayedFile?.name ?? "nothing") on screen")
        XCTAssertTrue(browsedWhileListing, "the files waited for the whole listing")
        XCTAssertEqual(viewer.pipeline.files.count, 8_001)
        XCTAssertEqual(viewer.pipeline.index, 0)
        XCTAssertNotEqual(viewer.pipeline.files[0].fileID, 0, "the listing's sizes, dates and inodes")
    }

    /// A file moved away while the rest of the set is listed does not come back with that listing, and the image on
    /// screen stays.
    func testAFileMovedWhileTheSetIsListedStaysOut() throws {
        let viewer = try makeViewer()
        let first = writeSequence(3, in: directory("First"), prefix: "f")
        let large = directory("Large")
        try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
        for i in 0..<15_000 {
            FileManager.default.createFile(atPath: large.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        viewer.open([directory("First"), large])
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.url == first[0] })
        guard viewer.isListingPendingForTests else { throw XCTSkip("the set was listed before the first folder showed") }
        viewer.perform(.next)
        viewer.perform(.move("./_keep"))
        XCTAssertEqual(viewer.pipeline.currentFile?.url, first[2])
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests }, "the set was never listed")
        XCTAssertFalse(places(viewer).contains("First/f01.jpg"), "the moved file came back with the listing")
        XCTAssertEqual(viewer.pipeline.files.count, 15_002)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, first[2], "the listing took another image on screen")
        XCTAssertEqual(viewer.pipeline.index, 1)
    }

    /// A file opened first that is in one of the folders opened with it is browsed with that folder, at its place there,
    /// and stays on screen when the set is listed.
    func testAFileOpenedFirstInALaterFolderStaysOnScreenInItsFolder() throws {
        let viewer = try makeViewer()
        let trip = writeSequence(3, in: directory("Trip"), prefix: "t")
        writeSequence(2, in: directory("Home"), prefix: "h")
        viewer.open([trip[2], directory("Home"), directory("Trip")])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, trip[2], "the file is not the first thing decoded")
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests && viewer.displayedFile?.url == trip[2] })
        XCTAssertEqual(places(viewer), ["Home/h00.jpg", "Home/h01.jpg", "Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg"])
        XCTAssertEqual(viewer.pipeline.index, 4)
        hudStarts(viewer, ["Trip › t02.jpg", "5/5"])
    }

    /// An image file opened first decodes before anything is listed, and keeps its place among the folders.
    func testAFileOpenedFirstShowsFirstAndKeepsItsPlace() throws {
        let viewer = try makeViewer()
        try FileManager.default.createDirectory(at: directory("Desk"), withIntermediateDirectories: true)
        let loose = writeImage(directory("Desk").appendingPathComponent("loose.jpg"), width: 900, height: 600, gray: 0.3)
        writeSequence(2, in: directory("Trip"))
        viewer.open([loose, directory("Trip")])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, loose, "the file is not the first thing decoded")
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests && viewer.displayedFile?.url == loose })
        XCTAssertEqual(places(viewer), ["Desk/loose.jpg", "Trip/img00.jpg", "Trip/img01.jpg"])
        hudStarts(viewer, ["Desk › loose.jpg", "1/3"])
    }

    func testPicksWorkAcrossTheFolders() throws {
        let selects = root.appendingPathComponent("selects")
        let viewer = try makeViewer(toml: "[slots]\nselects = \"\(selects.path)\"\n")
        let trip = writeSequence(4, in: directory("Trip"))
        let home = writeSequence(4, in: directory("Home"), width: 1000, height: 700)  // other bytes than Trip's
        try pick([trip[1], home[2]])
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "img00.jpg")
        waitForPicks(viewer, 2)

        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), ["Trip/img00.jpg", "Trip/img01.jpg", "Home/img02.jpg"])
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[2])
        hudStarts(viewer, ["Home › img02.jpg", "Picks 2/2"])
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.count, 8)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[2])
        hudStarts(viewer, ["Home › img02.jpg", "7/8", "Picks 2"])
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        hudStarts(viewer, ["Home › img03.jpg", "8/8", "Picks 3"])

        // ⇧C: every pick of the set, in its order; a name two folders share is copied under a number, never replaced.
        try pick([home[1]])
        viewer.perform(.copyPicks("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selects.path).sorted(),
                       ["img01 2.jpg", "img01.jpg", "img02.jpg", "img03.jpg"])
        XCTAssertEqual(try Data(contentsOf: selects.appendingPathComponent("img01.jpg")), try Data(contentsOf: trip[1]))
        XCTAssertTrue(hudLine(viewer).contains("Picks 4"), "the copy's own read of the tags: \(hudLine(viewer))")
    }

    /// A move takes the file out of the set, and its undo puts it back into its folder's place (not sorted among all).
    func testAFileOperationAndItsUndoKeepEveryFolderInPlace() throws {
        let viewer = try makeViewer()
        writeSequence(3, in: directory("Trip"), prefix: "t")
        let home = writeSequence(3, in: directory("Home"), prefix: "h")
        // Trip first: sorted by name, Home's images would come before Trip's.
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "t00.jpg")
        viewer.perform(.jump(4))
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[1])
        viewer.perform(.move("./_keep"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory("Home").appendingPathComponent("_keep/h01.jpg").path),
                      "a relative slot is the folder of the image on screen")
        XCTAssertEqual(places(viewer), ["Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg", "Home/h00.jpg", "Home/h02.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[2])
        viewer.perform(.undo)
        XCTAssertEqual(places(viewer), ["Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg", "Home/h00.jpg", "Home/h01.jpg", "Home/h02.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, home[1])
        hudStarts(viewer, ["Home › h01.jpg", "5/6"])
        // The watchers' rescans of the move and the undo change nothing, compared off the main thread (#148): the
        // pipeline's set is not set again.
        let stats = viewer.rescanStats
        let revision = viewer.pipeline.filesRevision
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "no rescan (utility queue)")
        spin(0.5)
        XCTAssertEqual(places(viewer).count, 6)
        XCTAssertEqual(viewer.lastSetRescan.replaced, [])
        XCTAssertEqual(viewer.rescanStats.changed, stats.changed)
        XCTAssertEqual(viewer.pipeline.filesRevision, revision, "a second pass set the pipeline's files")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "compared on the main thread")

        // The undo stack outlives a set: undoing a move made in another folder leaves this set alone.
        let elsewhere = writeSequence(2, in: directory("Elsewhere"), prefix: "e")
        openAndWait(viewer, [elsewhere[0]])
        viewer.perform(.move("./_out"))
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "t00.jpg")
        viewer.perform(.undo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere[0].path), "the undo was not applied")
        XCTAssertEqual(places(viewer).count, 6, "a file of another folder was injected: \(places(viewer))")
    }

    /// The watcher of each folder: a change in one folder updates that folder's place in the set, and the image on
    /// screen stays.
    func testAChangeInOneFolderUpdatesItsPlaceInTheSet() throws {
        let viewer = try makeViewer()
        let trip = writeSequence(3, in: directory("Trip"), prefix: "t")
        writeSequence(3, in: directory("Home"), prefix: "h")
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "t00.jpg")
        viewer.perform(.next)
        let watchers: [Int: FolderWatcher] = try XCTUnwrap(property(viewer, "folderWatchers"))
        XCTAssertEqual(watchers.count, 2)
        writeImage(directory("Home").appendingPathComponent("h01b.jpg"), width: 900, height: 600, gray: 0.7)
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { self.places(viewer).contains("Home/h01b.jpg") }, "\(places(viewer))")
        XCTAssertEqual(places(viewer), ["Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg",
                                        "Home/h00.jpg", "Home/h01.jpg", "Home/h01b.jpg", "Home/h02.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, trip[1])
        try FileManager.default.removeItem(at: trip[2])
        XCTAssertTrue(spin(30) { !self.places(viewer).contains("Trip/t02.jpg") }, "\(places(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, trip[1])
        hudStarts(viewer, ["Trip › t01.jpg", "2/6"])
    }

    /// A change lists only its folder, and a rescan that finds a folder's files unchanged leaves the set alone (64 folders
    /// of 2,000 photos: merging every folder at each change, or setting the pipeline's 128,000 files again for nothing,
    /// would cost the main thread milliseconds each time).
    func testAChangeListsOnlyItsFolderAndAnUnchangedFolderLeavesTheSetAlone() throws {
        let viewer = try makeViewer()
        writeSequence(3, in: directory("Trip"), prefix: "t")
        writeSequence(2, in: directory("Home"), prefix: "h")
        openAndWait(viewer, [directory("Trip"), directory("Home")], file: "t00.jpg")
        let before = viewer.lastSetRescan.serial
        writeImage(directory("Home").appendingPathComponent("h02.jpg"), width: 900, height: 600, gray: 0.7)
        XCTAssertTrue(spin(30) { self.places(viewer).contains("Home/h02.jpg") }, "no rescan (utility queue)")
        XCTAssertEqual(viewer.lastSetRescan.listed, [1], "a change in Home listed \(viewer.lastSetRescan.listed)")
        XCTAssertEqual(viewer.lastSetRescan.replaced, [1])
        XCTAssertGreaterThan(viewer.lastSetRescan.serial, before)
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "compared on the main thread (#148)")

        // Something that is no image changes Home: listed again, nothing to replace, the pipeline's set untouched.
        let listedAt: UInt64 = try XCTUnwrap(property(viewer.pipeline, "listedAt"))
        let serial = viewer.lastSetRescan.serial
        try Data("x".utf8).write(to: directory("Home").appendingPathComponent("notes.txt"))
        XCTAssertTrue(spin(30) { viewer.lastSetRescan.serial > serial }, "no rescan (utility queue)")
        XCTAssertEqual(viewer.lastSetRescan, .init(serial: viewer.lastSetRescan.serial, listed: [1], replaced: []))
        XCTAssertEqual(property(viewer.pipeline, "listedAt"), listedAt, "an unchanged folder set the pipeline's files again")
        XCTAssertEqual(places(viewer).count, 6)
    }

    /// Finder moves the photo on screen to another folder of the set (one rename, which both folders' watchers see, in
    /// either order): it stays on screen, at its new place, as a rename within one folder keeps it.
    func testAPhotoMovedToAnotherFolderOfTheSetStaysOnScreen() throws {
        let viewer = try makeViewer()
        let a = writeSequence(3, in: directory("A"), prefix: "a")
        let b = writeSequence(3, in: directory("B"), prefix: "b")
        openAndWait(viewer, [directory("A"), directory("B")], file: "a00.jpg")
        for (photo, index, to, expected) in [(a[1], 1, directory("B"), ["A/a00.jpg", "A/a02.jpg", "B/a01.jpg", "B/b00.jpg",
                                                                    "B/b01.jpg", "B/b02.jpg"]),
                                             (b[1], 4, directory("A"), ["A/a00.jpg", "A/a02.jpg", "A/b01.jpg", "B/a01.jpg",
                                                                    "B/b00.jpg", "B/b02.jpg"])] {
            viewer.perform(.first)
            viewer.perform(.jump(index))
            XCTAssertEqual(viewer.pipeline.currentFile?.url, photo)
            XCTAssertTrue(spin(1) { viewer.displayedFile?.url == photo })
            let moved = to.appendingPathComponent(photo.lastPathComponent)
            XCTAssertEqual(rename(photo.path, moved.path), 0)
            XCTAssertTrue(spin(30) { self.places(viewer) == expected }, "\(places(viewer))")
            spin(0.3)  // the other folder's rescan too
            XCTAssertEqual(viewer.pipeline.currentFile?.url, moved, "the photo on screen did not follow its move")
            XCTAssertEqual(places(viewer), expected)
        }
    }

    /// Finder opens a file of the set that the set has not listed: saved into one of its folders just before (its
    /// watcher has not fired yet), into a folder past the watched ones, or a hidden one. It shows within the set, at its
    /// place, and the set stays.
    func testOpeningAFileTheSetHasNotListedKeepsTheSet() throws {
        let viewer = try makeViewer()
        writeSequence(3, in: directory("A"), prefix: "a")
        writeSequence(3, in: directory("B"), prefix: "b")
        openAndWait(viewer, [directory("A"), directory("B")], file: "a00.jpg")
        let new = writeImage(directory("B").appendingPathComponent("b01b.jpg"), width: 900, height: 600, gray: 0.4)
        viewer.open([new])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, new)
        XCTAssertEqual(places(viewer), ["A/a00.jpg", "A/a01.jpg", "A/a02.jpg", "B/b00.jpg", "B/b01.jpg", "B/b01b.jpg", "B/b02.jpg"])
        XCTAssertFalse(viewer.isListingPendingForTests)
        XCTAssertTrue(spin(30) { viewer.displayedFile?.url == new && viewer.pipeline.currentFile?.fileID != 0 },
                      "B was not listed again")
        hudStarts(viewer, ["B › b01b.jpg", "6/7"])

        // A hidden file stays while it is on screen, as in one folder, among its folder's files (sorted by name with the
        // whole set, it would go before A's).
        let hidden = writeImage(directory("B").appendingPathComponent(".b01h.jpg"), width: 900, height: 600, gray: 0.6)
        let serial = viewer.lastSetRescan.serial
        viewer.open([hidden])
        XCTAssertTrue(spin(10) { viewer.displayedFile?.url == hidden }, "\(viewer.displayedFile?.name ?? "nothing")")
        XCTAssertTrue(spin(30) { viewer.lastSetRescan.serial > serial }, "B was not listed again")
        spin(0.2)  // its watcher's rescan too
        XCTAssertEqual(viewer.pipeline.currentFile?.url, hidden)
        XCTAssertEqual(places(viewer).count, 8)
        XCTAssertEqual(Array(places(viewer).prefix(3)), ["A/a00.jpg", "A/a01.jpg", "A/a02.jpg"])
        XCTAssertTrue(places(viewer).contains("B/.b01h.jpg"), "\(places(viewer))")

        // More folders than are watched: a photo saved into one that is not, then opened from Finder.
        var folders: [URL] = []
        for i in 0..<(ViewerWindowController.maximumWatchedFolders + 2) {
            folders.append(directory(String(format: "F%02d", i)))
            writeSequence(1, in: folders[i], prefix: String(format: "f%02d_", i), width: 64, height: 48)
        }
        openAndWait(viewer, folders, file: "f00_00.jpg")
        let unwatched = writeImage(folders[folders.count - 1].appendingPathComponent("new.jpg"), width: 64, height: 48,
                                   gray: 0.4)
        viewer.open([unwatched])
        XCTAssertEqual(viewer.pipeline.currentFile?.url, unwatched)
        XCTAssertEqual(viewer.pipeline.files.count, folders.count + 1, "the set was replaced by the photo's folder")
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.fileID != 0 }, "its folder was not listed again")
        XCTAssertEqual(viewer.pipeline.index, folders.count, "\(places(viewer).suffix(3))")
    }

    /// Finder opens a photo saved into a folder of the set a moment ago. It is decoded, with its size and date, before its
    /// folder is listed again (a large one), which then finds nothing new: its tags and its metadata are read all the same.
    func testAPhotoOpenedBeforeItsFolderListsItIsRead() throws {
        let viewer = try makeViewer()
        writeSequence(2, in: directory("A"), prefix: "a")
        let seed = writeSequence(1, in: directory("B"), prefix: "b", width: 32, height: 32)[0]
        for i in 0..<2_500 {
            try FileManager.default.copyItem(at: seed, to: directory("B").appendingPathComponent(String(format: "x%04d.jpg", i)))
        }
        openAndWait(viewer, [directory("A"), directory("B")], file: "a00.jpg")
        XCTAssertTrue(spin(60) { viewer.pipeline.files.count == 2_503 && viewer.pipeline.isMetadataComplete })
        spin(1)
        let new = writeImage(directory("B").appendingPathComponent("b01.jpg"), width: 600, height: 400, gray: 0.4)
        try pick([new])
        let replaced = viewer.rescanStats.changed
        viewer.open([new])
        waitForPicks(viewer, 1)
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile.map { viewer.pipeline.captureIndex.metadata(of: $0) != nil } ?? false },
                      "its metadata was not read")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        if viewer.rescanStats.changed > replaced { print("its folder was listed before it was decoded: nothing shown") }
    }

    /// A hidden file of the set stays while it is on screen, whichever folder changes: a change in another folder leaves
    /// it apart from the listed files, so the next listing of its own folder keeps it, and an event there that changes
    /// no image replaces nothing. Once the user has moved on, the next rescan takes it out, as in one folder.
    func testAHiddenFileOnScreenStaysWhileTheFoldersOfTheSetChange() throws {
        let viewer = try makeViewer()
        writeSequence(3, in: directory("A"), prefix: "a")
        writeSequence(3, in: directory("B"), prefix: "b")
        openAndWait(viewer, [directory("A"), directory("B")], file: "a00.jpg")
        let hidden = writeImage(directory("B").appendingPathComponent(".b01h.jpg"), width: 900, height: 600, gray: 0.6)
        let serial = viewer.lastSetRescan.serial
        viewer.open([hidden])
        XCTAssertTrue(spin(10) { viewer.displayedFile?.url == hidden }, "\(viewer.displayedFile?.name ?? "nothing")")
        XCTAssertTrue(spin(30) { viewer.lastSetRescan.serial > serial }, "B was not listed again")
        spin(0.2)  // its watcher's rescan too

        // Another app adds a photo to A, then one to B, the hidden file's own folder.
        writeImage(directory("A").appendingPathComponent("a01b.jpg"), width: 900, height: 600, gray: 0.2)
        XCTAssertTrue(spin(30) { self.places(viewer).contains("A/a01b.jpg") }, "A was not listed again")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, hidden)
        writeImage(directory("B").appendingPathComponent("b02b.jpg"), width: 900, height: 600, gray: 0.8)
        XCTAssertTrue(spin(30) { self.places(viewer).contains("B/b02b.jpg") }, "B was not listed again")
        spin(0.3)  // a later event of the same write
        XCTAssertEqual(viewer.pipeline.currentFile?.url, hidden, "the hidden photo on screen left the set")
        XCTAssertEqual(places(viewer), ["A/a00.jpg", "A/a01.jpg", "A/a01b.jpg", "A/a02.jpg",
                                        "B/.b01h.jpg", "B/b00.jpg", "B/b01.jpg", "B/b02.jpg", "B/b02b.jpg"])

        // Something that is no image changes B: listed again, nothing to replace.
        let stats = viewer.rescanStats
        try Data("x".utf8).write(to: directory("B").appendingPathComponent("notes.txt"))
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > stats.compared }, "no rescan (utility queue)")
        spin(0.2)
        XCTAssertEqual(viewer.lastSetRescan.replaced, [])
        XCTAssertEqual(viewer.rescanStats.changed, stats.changed, "an event that changes no image replaced the set")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, hidden)

        // Moved on: the next rescan, of any folder, takes it out.
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b00.jpg")
        let moved = viewer.rescanStats
        try Data("y".utf8).write(to: directory("A").appendingPathComponent("notes.txt"))
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > moved.compared }, "no rescan (utility queue)")
        XCTAssertFalse(places(viewer).contains("B/.b01h.jpg"), "\(places(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b00.jpg")
    }

    /// A folder opened through a symbolic link, or with a file reached through one: the set finds its files under each
    /// path. The file opened first stays on screen, and Finder opening one of the folder's photos by its real path keeps
    /// the set.
    func testAFolderOpenedThroughALinkKeepsItsPhotos() throws {
        let viewer = try makeViewer()
        let a = writeSequence(3, in: directory("A"), prefix: "a")
        writeSequence(2, in: directory("B"), prefix: "b")
        let link = root.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory("A"))
        let throughLink = link.appendingPathComponent("a02.jpg", isDirectory: false)
        viewer.open([throughLink, directory("A")])
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests && viewer.shownTierForTests != nil })
        XCTAssertEqual(places(viewer), ["A/a00.jpg", "A/a01.jpg", "A/a02.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a02.jpg", "the file opened first left the screen")

        openAndWait(viewer, [link, directory("B")], file: "a00.jpg")
        let real = try XCTUnwrap(realpath(a[2].path, nil).map { path -> URL in
            defer { free(path) }
            return URL(fileURLWithPath: String(cString: path), isDirectory: false)
        })
        for url in [real, a[2]] {  // as Finder gives it (links resolved), and without /private
            viewer.open([url])
            XCTAssertEqual(viewer.pipeline.files.count, 5, "the set was replaced")
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "a02.jpg")
            viewer.perform(.first)
        }
    }

    /// Several files alone (no folder): that set, in its order, also across folders; an undo puts a file back at its
    /// own place.
    func testSeveralFilesBrowseExactlyThatSet() throws {
        let viewer = try makeViewer()
        let trip = writeSequence(3, in: directory("Trip"), prefix: "t")
        let home = writeSequence(2, in: directory("Home"), prefix: "h")
        openAndWait(viewer, [trip[2], home[0], trip[0]], file: "t02.jpg")
        XCTAssertEqual(places(viewer), ["Trip/t02.jpg", "Home/h00.jpg", "Trip/t00.jpg"])
        hudStarts(viewer, ["Trip › t02.jpg", "1/3"])
        viewer.perform(.next)
        viewer.perform(.move("./_keep"))
        XCTAssertEqual(places(viewer), ["Trip/t02.jpg", "Trip/t00.jpg"])
        viewer.perform(.undo)
        XCTAssertEqual(places(viewer), ["Trip/t02.jpg", "Home/h00.jpg", "Trip/t00.jpg"])
        // From one folder: no folder in the HUD.
        openAndWait(viewer, [trip[1], trip[0]], file: "t01.jpg")
        hudStarts(viewer, ["t01.jpg", "1/2"])
    }
}

/// A folder of the set Peekaboo may not read: the others are browsed and a toast says why and how to allow it; once
/// allowed, the folder joins the set when the window becomes key.
final class SeveralFoldersRefusedTests: ViewerTestCase {
    private func places(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.name)" }
    }

    /// `count` images in a folder that then lists no more (-wx--x--x: EACCES). Skipped where permissions are not
    /// enforced.
    private func refusedFolder(_ name: String, _ count: Int) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        writeSequence(count, in: url, prefix: String(name.lowercased().prefix(1)))
        XCTAssertEqual(chmod(url.path, 0o311), 0)
        addTeardownBlock { _ = chmod(url.path, 0o755) }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        if fd >= 0 { close(fd) }
        guard fd < 0 else { throw XCTSkip("permissions are not enforced for this user") }
        return url
    }

    private func becomeKey(_ viewer: ViewerWindowController) {
        viewer.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: viewer.window))
    }

    func testAFolderThatCannotBeReadSaysSoWhileTheOthersAreBrowsed() throws {
        let viewer = try makeViewer()
        let trip = root.appendingPathComponent("Trip", isDirectory: true)
        writeSequence(3, in: trip, prefix: "t")
        let locked = try refusedFolder("Locked", 2)
        let refusal = try XCTUnwrap(ViewerWindowController.accessDeniedToast(POSIXError(.EACCES), folder: locked))
        openAndWait(viewer, [trip, locked], file: "t00.jpg")
        XCTAssertEqual(places(viewer), ["Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg"])
        XCTAssertEqual(toastText(viewer), refusal)
        XCTAssertNil(hudMessage(viewer))
        // The others browse as usual, to their ends.
        viewer.perform(.last)
        viewer.perform(.next)
        XCTAssertEqual(toastText(viewer), "Last image")

        XCTAssertEqual(chmod(locked.path, 0o755), 0)
        becomeKey(viewer)
        XCTAssertTrue(spin(10) { self.places(viewer).count == 5 }, "the allowed folder did not join: \(places(viewer))")
        XCTAssertEqual(places(viewer), ["Trip/t00.jpg", "Trip/t01.jpg", "Trip/t02.jpg", "Locked/l00.jpg", "Locked/l01.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "t02.jpg")
        let watchers: [Int: FolderWatcher] = try XCTUnwrap(property(viewer, "folderWatchers"))
        XCTAssertEqual(watchers.count, 2, "the allowed folder is not watched")
    }

    func testFoldersThatCannotBeReadSayHowToAllowThemInTheMessage() throws {
        let viewer = try makeViewer()
        let first = try refusedFolder("Locked", 2)
        let second = try refusedFolder("Shut", 1)
        let refusal = try XCTUnwrap(ViewerWindowController.accessDeniedToast(POSIXError(.EACCES), folder: first))
        viewer.open([first, second])
        XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests && self.hudMessage(viewer) != nil })
        XCTAssertEqual(hudMessage(viewer), refusal)
        XCTAssertEqual(viewer.pipeline.files.count, 0)

        XCTAssertEqual(chmod(second.path, 0o755), 0)
        becomeKey(viewer)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "s00.jpg" }, "\(viewer.displayedFile?.name ?? "nothing")")
        XCTAssertNil(hudMessage(viewer))
    }

    /// Empty folders say so, by name for one, by count for more.
    func testEmptyFoldersSayTheyHaveNoImages() throws {
        let viewer = try makeViewer()
        let a = root.appendingPathComponent("A", isDirectory: true)
        let b = root.appendingPathComponent("B", isDirectory: true)
        for url in [a, b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        viewer.open([a, b])
        XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests && self.hudMessage(viewer) != nil })
        XCTAssertEqual(hudMessage(viewer), "No images in these 2 folders\nDrop images here or press ⌘O")
        // An image arrives in one of them: its watcher lists it.
        writeImage(b.appendingPathComponent("new.jpg"), width: 900, height: 600, gray: 0.5)
        XCTAssertTrue(spin(30) { viewer.displayedFile?.name == "new.jpg" }, "no rescan (utility queue)")
        XCTAssertNil(hudMessage(viewer))
    }
}
