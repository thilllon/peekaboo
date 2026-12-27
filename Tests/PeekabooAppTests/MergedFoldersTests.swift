import AppKit
import ImageIO
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// `[general] merge_folders` with a capture-time order (#205) on a headless viewer: two photographers' cards in
/// `CamA` and `CamB` are one timeline once the metadata sweep has read them, and what works in a tree (the folder keys,
/// file operations and their undo, the watcher, picks and filters, bursts, compare, the slideshow, wrap, resume) works in
/// it.
final class MergedFoldersTests: ViewerTestCase {
    override func tearDown() {
        FileOperations.beforeRenaming = nil
        super.tearDown()
        FolderScanner.order = .name
        FolderScanner.captures = nil
    }

    private let merging = "[general]\nsort = \"captured\"\nmerge_folders = true\n"

    /// `(path, camera, seconds after 15:00:00 on the camera's clock)`: both cards name their files alike, and each camera
    /// shoots a burst while the other does.
    private let shots: [(path: String, camera: String?, seconds: Int?)] = [
        ("CamA/IMG_1.jpg", "A", 10), ("CamA/IMG_2.jpg", "A", 12), ("CamA/IMG_3.jpg", "A", 14), ("CamA/IMG_4.jpg", "A", 60),
        ("CamB/IMG_1.jpg", "B", 11), ("CamB/IMG_2.jpg", "B", 13), ("CamB/IMG_3.jpg", "B", 40),
        ("CamB/screenshot.jpg", nil, nil),
    ]
    private var byFolder: [String] { shots.map(\.path) }
    private let byTime = ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamA/IMG_2.jpg", "CamB/IMG_2.jpg", "CamA/IMG_3.jpg",
                          "CamB/IMG_3.jpg", "CamA/IMG_4.jpg", "CamB/screenshot.jpg"]

    private func url(_ path: String) -> URL { folder.appendingPathComponent(path, isDirectory: false) }

    private func write(_ path: String, camera: String?, seconds: Int?, width: Int = 600, height: Int = 400,
                       gray: CGFloat? = nil) throws {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var properties: [CFString: Any]?
        if let camera, let seconds {
            properties = [
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:%02d:%02d", seconds / 60, seconds % 60),
                    kCGImagePropertyExifBodySerialNumber: "00\(camera)",
                ] as [CFString: Any],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Maker",
                                                 kCGImagePropertyTIFFModel: "Body \(camera)"] as [CFString: Any],
            ]
        }
        writeImage(url, width: width, height: height, gray: gray ?? CGFloat(seconds ?? 0) / 100, properties: properties)
    }

    private func writeCards() throws { for shot in shots { try write(shot.path, camera: shot.camera, seconds: shot.seconds) } }

    private func places(_ files: [ImageFile]) -> [String] {
        let base = folder.path + "/"
        return files.map { $0.url.path.hasPrefix(base) ? String($0.url.path.dropFirst(base.count)) : $0.url.path }
    }
    private func places(_ viewer: ViewerWindowController) -> [String] { places(viewer.pipeline.files) }
    private func shown(_ viewer: ViewerWindowController) -> String? { places(viewer.pipeline.currentFile.map { [$0] } ?? []).first }

    private func hudParts(_ viewer: ViewerWindowController) -> [String] {
        let content: HUDContent? = property(hud(viewer), "content")
        return (content?.line ?? "").components(separatedBy: "  ·  ")
    }

    private func openTree(_ viewer: ViewerWindowController, line: UInt = #line) {
        viewer.open([folder])
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests && !viewer.isListingTree && viewer.shownTierForTests != nil },
                      line: line)
    }

    private func waitFor(_ viewer: ViewerWindowController, _ expected: [String], _ message: String = "", line: UInt = #line) {
        XCTAssertTrue(spin(20) { self.places(viewer) == expected }, "\(message) \(places(viewer))", line: line)
    }

    private func openMerged(_ viewer: ViewerWindowController, line: UInt = #line) throws {
        try writeCards()
        openTree(viewer, line: line)
        waitFor(viewer, byTime, line: line)
    }

    /// Name order, folder after folder, while the sweep has not read the tree; then one timeline, taken in one change with
    /// the photo on screen and its tiers kept, and nothing listed for it. Each photo names its own folder, in the HUD and
    /// in the image list, which shows the timeline without a break.
    func testTheFoldersShowOneAfterAnotherThenAsOneTimeline() throws {
        let viewer = try makeViewer(toml: merging)
        try writeCards()
        let held = DispatchQueue(label: "merged-folders-tests.picks-read")
        held.suspend()
        var resumed = false
        defer { if !resumed { held.resume() } }
        viewer.picksReadQueue = held
        openTree(viewer)
        viewer.perform(.imageList)
        viewer.perform(.jump(2))
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile.map { viewer.pipeline.cachedTiers(for: $0).contains(.screen) } ?? false })
        let file = try XCTUnwrap(viewer.pipeline.currentFile)
        spin(0.3)
        XCTAssertEqual(places(viewer), byFolder, "nothing moves before the sweep has read the tree")
        let before = viewer.rescanStats, listed = viewer.lastSetRescan.serial
        held.resume()
        resumed = true
        waitFor(viewer, byTime)
        XCTAssertGreaterThan(viewer.lastSetRescan.serial, listed)
        XCTAssertEqual(viewer.lastSetRescan.listed, [], "no folder was listed for it")
        XCTAssertEqual(viewer.pipeline.currentFile, file, "the photo on screen stays")
        XCTAssertEqual(viewer.displayedFile, file)
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: file).contains(.screen), "and keeps its tiers")
        XCTAssertTrue(spin(20) { viewer.rescanStats.compared >= before.compared + 2 }, "the settling pass")
        spin(0.5)
        XCTAssertEqual(viewer.rescanStats.changed, before.changed + 1, "one change")
        // The watcher may report the cards' own writes this late: one listing more.
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared, before.compared + 3, "sorted again and again")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        XCTAssertEqual(Array(hudParts(viewer).prefix(2)), ["CamA › IMG_3.jpg", "5/8"])
        viewer.perform(.next)
        XCTAssertEqual(Array(hudParts(viewer).prefix(2)), ["CamB › IMG_3.jpg", "6/8"])

        let (rows, names) = try rowNames(viewer, count: 8)
        XCTAssertGreaterThanOrEqual(names.count, 3)
        XCTAssertEqual(names, byTime[rows].map { $0.replacingOccurrences(of: "/", with: " › ") })
    }

    /// The image list's rows in view and the names they show.
    private func rowNames(_ viewer: ViewerWindowController, count: Int, line: UInt = #line) throws -> (Range<Int>, [String?]) {
        let list: ImageListPanel = try XCTUnwrap(property(viewer, "imageList"))
        viewer.window?.layoutIfNeeded()
        viewer.window?.displayIfNeeded()
        XCTAssertTrue(spin(5) { list.table.numberOfRows == count }, line: line)
        let rows = try XCTUnwrap(Range(list.table.rows(in: list.table.visibleRect)))
        return (rows, rows.map {
            (list.table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? ImageListCell)?.accessibilityLabel()
        })
    }

    /// The only photo of a folder moved out and put back: once the rescan of each change lands, which finds the files as
    /// the viewer has them, the HUD, the neighbours' lines drawn ahead and the list's rows name the folders again.
    func testNamesFollowAFoldersOnlyPhotoOutAndBack() throws {
        let viewer = try makeViewer(toml: merging + "[slots]\nkeep = \"./_keep\"\n")
        for k in 0..<4 { try write("CamA/A_\(k).jpg", camera: "A", seconds: 10 * k) }
        try write("CamB/B_0.jpg", camera: "B", seconds: 15)
        let merged = ["CamA/A_0.jpg", "CamA/A_1.jpg", "CamB/B_0.jpg", "CamA/A_2.jpg", "CamA/A_3.jpg"]
        openTree(viewer)
        waitFor(viewer, merged)
        viewer.perform(.imageList)
        viewer.perform(.first)
        viewer.perform(.jump(2))
        XCTAssertEqual(hudParts(viewer).first, "CamB › B_0.jpg")
        spin(1)   // as a watcher's rescans of this open settle
        viewer.perform(.move("keep"))
        XCTAssertTrue(spin(20) { self.hudParts(viewer).first == "A_2.jpg" }, "one folder is left: \(hudParts(viewer))")
        XCTAssertEqual(try rowNames(viewer, count: 4).1.first, "A_0.jpg")
        spin(1)
        viewer.perform(.undo)
        XCTAssertEqual(places(viewer), merged)
        XCTAssertTrue(spin(20) { self.hudParts(viewer).first == "CamB › B_0.jpg" }, "\(hudParts(viewer))")
        let (rows, names) = try rowNames(viewer, count: 5)
        XCTAssertEqual(names, merged[rows].map { $0.replacingOccurrences(of: "/", with: " › ") })
        XCTAssertTrue(spin(10) { viewer.neighbourLinesDrawnForTests })
        viewer.perform(.next)
        XCTAssertEqual(hudParts(viewer).first, "CamA › A_2.jpg", "drawn ahead with the folder")
        XCTAssertTrue(spin(5) { viewer.window?.title == "CamA › A_2.jpg — 4/5" }, viewer.window?.title ?? "")
    }

    /// Off, the folders stay in place with each in capture order (#119); turned on and off it follows at once, nothing
    /// listed; in another order it changes nothing.
    func testTheSettingMergesAndTakesApart() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured-desc\"\n")
        try writeCards()
        openTree(viewer)
        let apart = ["CamA/IMG_4.jpg", "CamA/IMG_3.jpg", "CamA/IMG_2.jpg", "CamA/IMG_1.jpg",
                     "CamB/IMG_3.jpg", "CamB/IMG_2.jpg", "CamB/IMG_1.jpg", "CamB/screenshot.jpg"]
        waitFor(viewer, apart, "the setting off")
        let file = viewer.pipeline.currentFile
        var config = AppConfig.default
        config.sort = .capturedDescending
        config.mergeFolders = true
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, byTime.prefix(7).reversed() + byTime.suffix(1), "on")
        XCTAssertEqual(viewer.pipeline.currentFile, file)
        config.sort = .captured
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, byTime, "oldest first")
        config.mergeFolders = false
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, ["CamA/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_3.jpg", "CamA/IMG_4.jpg"] + byFolder.suffix(4), "off")
        config.sort = .name
        config.mergeFolders = true
        viewer.apply(try applied(config, to: viewer))
        spin(0.5)
        XCTAssertEqual(places(viewer), byFolder, "by name the folders stay in place")
        XCTAssertNil(FolderScanner.captures)
    }

    /// A folder is being listed as the last capture times arrive, so that its photos are sorted by them but not merged: that
    /// is no order to show, and the folders become one timeline in one change.
    func testAListingUnderWayAsTheLastTimesArriveComesMerged() throws {
        // On each card the names run against the time.
        for (k, seconds) in [30, 20, 10].enumerated() { try write("CamA/A_\(k).jpg", camera: "A", seconds: seconds) }
        for (k, seconds) in [25, 15].enumerated() { try write("CamB/B_\(k).jpg", camera: "B", seconds: seconds) }
        let viewer = try makeViewer(toml: merging)
        let landed = try XCTUnwrap(viewer.pipeline.onCaptureMetadata)
        var asked = false
        viewer.pipeline.onCaptureMetadata = {
            if viewer.pipeline.isMetadataComplete, !asked {
                asked = true
                viewer.rescanFolder()
            }
            landed()
        }
        let held = DispatchQueue(label: "merged-folders-tests.picks-read")
        held.suspend()
        viewer.picksReadQueue = held
        openTree(viewer)
        DispatchQueue.main.async { held.resume() }
        XCTAssertEqual(setsShown(viewer, until: ["CamA/A_2.jpg", "CamB/B_1.jpg", "CamA/A_1.jpg", "CamB/B_0.jpg", "CamA/A_0.jpg"]),
                       [["CamA/A_0.jpg", "CamA/A_1.jpg", "CamA/A_2.jpg", "CamB/B_0.jpg", "CamB/B_1.jpg"],
                        ["CamA/A_2.jpg", "CamB/B_1.jpg", "CamA/A_1.jpg", "CamB/B_0.jpg", "CamA/A_0.jpg"]])
        XCTAssertTrue(asked)
    }

    /// The folders merge after a look at the photo on screen longer than the prefetch horizon (2.5 s), as those of a large
    /// tree do: its new neighbours are prefetched as after a key press.
    func testAfterALongLookTheNewNeighboursArePrefetched() throws {
        let viewer = try makeViewer(toml: merging)
        try writeCards()
        let held = DispatchQueue(label: "merged-folders-tests.picks-read")
        held.suspend()
        viewer.picksReadQueue = held
        openTree(viewer)
        spin(3)
        let next = try XCTUnwrap(viewer.pipeline.files.first { places([$0]) == ["CamB/IMG_1.jpg"] })
        XCTAssertFalse(viewer.pipeline.cachedTiers(for: next).contains(.screen), "far from the photo on screen")
        held.resume()
        waitFor(viewer, byTime)
        XCTAssertEqual(shown(viewer), "CamA/IMG_1.jpg")
        XCTAssertTrue(spin(5) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "the next photo was not prefetched")
    }

    /// A photo that joins goes last until its capture time is read, and a folder listed again meanwhile leaves the others
    /// the timeline they are.
    func testTheTimelineStaysWhileThePhotosThatJoinAreRead() throws {
        // The sweep waits while a photo decodes.
        let decoder = LoggingDecoder(holding: ["IMG_9.jpg"])
        defer { decoder.release() }
        let viewer = try makeViewer(toml: merging, decoder: decoder)
        try openMerged(viewer)
        viewer.perform(.last)
        spin(1)
        try write("CamB/IMG_9.jpg", camera: "B", seconds: 13)
        let joined = Array(byTime.dropLast()) + ["CamB/IMG_9.jpg", "CamB/screenshot.jpg"]
        waitFor(viewer, joined)
        XCTAssertTrue(spin(10) { !viewer.pipeline.isMetadataComplete })
        let listed = viewer.lastSetRescan.serial
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { viewer.lastSetRescan.serial > listed })
        XCTAssertFalse(viewer.pipeline.isMetadataComplete)
        XCTAssertEqual(places(viewer), joined, "taken apart")
        decoder.release()
        var grown = byTime
        grown.insert("CamB/IMG_9.jpg", at: 4)
        waitFor(viewer, grown)
        XCTAssertEqual(shown(viewer), "CamB/screenshot.jpg")
    }

    /// `config`, written to the viewer's file and loaded, so that what the viewer reads and what it applies agree.
    private func applied(_ config: AppConfig, to viewer: ViewerWindowController) throws -> AppConfig {
        let store = try XCTUnwrap(property(viewer, "configStore") as ConfigStore?)
        try Data("[general]\nsort = \"\(config.sort.rawValue)\"\nmerge_folders = \(config.mergeFolders)\n".utf8).write(to: store.url)
        store.load()
        XCTAssertEqual(store.config.mergeFolders, config.mergeFolders)
        return store.config
    }

    /// B's clock is 100 s behind: synced (`view.sync_clock`), its photos move along the timeline at once.
    func testSyncingAClockMovesOnePhotographersPhotos() throws {
        let viewer = try makeViewer(toml: merging)
        try openMerged(viewer)
        viewer.perform(.last)
        viewer.perform(.previous)
        XCTAssertEqual(shown(viewer), "CamA/IMG_4.jpg")
        viewer.perform(.syncClock)
        viewer.perform(.jump(-6))
        viewer.perform(.next)
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "Clock of Maker Body B #00B: +49 s to match Maker Body A #00A")
        waitFor(viewer, ["CamA/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_3.jpg", "CamA/IMG_4.jpg", "CamB/IMG_1.jpg",
                         "CamB/IMG_2.jpg", "CamB/IMG_3.jpg", "CamB/screenshot.jpg"])
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
    }

    /// ⌥↓ and ⌥↑: the nearest photo of another folder after and before the one on screen; at the ends they say so. Wrap
    /// goes round the timeline.
    func testTheFolderKeysGoToTheNearestPhotoOfAnotherFolder() throws {
        let viewer = try makeViewer(toml: merging + "wrap = true\n")
        try openMerged(viewer)
        viewer.perform(.first)
        for (action, place) in [(Action.nextFolder, "CamB/IMG_1.jpg"), (.nextFolder, "CamA/IMG_2.jpg"), (.next, "CamB/IMG_2.jpg"),
                                (.previousFolder, "CamA/IMG_2.jpg"), (.previousFolder, "CamB/IMG_1.jpg"),
                                (.previousFolder, "CamA/IMG_1.jpg")] {
            viewer.perform(action)
            XCTAssertEqual(shown(viewer), place, action.id)
        }
        viewer.perform(.previousFolder)
        XCTAssertEqual(toastText(viewer), "No photo of another folder before this one")
        viewer.perform(.previous)
        XCTAssertEqual(toastText(viewer), "Wrapped to the last image")
        XCTAssertEqual(shown(viewer), "CamB/screenshot.jpg")
        viewer.perform(.nextFolder)
        XCTAssertEqual(toastText(viewer), "No photo of another folder after this one")
    }

    /// A move takes a photo out of the timeline and ⌘Z puts it back at its place; a photo added to one card, or gone from
    /// it, lists that folder alone and joins at its capture time; Finder opening a photo of either card goes to it there.
    func testMovesUndoAndAChangeOfOneCard() throws {
        let viewer = try makeViewer(toml: merging + "[slots]\nkeep = \"./_keep\"\n")
        try openMerged(viewer)
        viewer.open([url("CamB/IMG_1.jpg")])
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
        XCTAssertEqual(viewer.pipeline.index, 1)
        XCTAssertFalse(viewer.isListingPendingForTests)
        // As a watcher's rescans of this open settle.
        spin(1)
        viewer.perform(.move("keep"))
        XCTAssertEqual(places(viewer), byTime.filter { $0 != "CamB/IMG_1.jpg" })
        XCTAssertEqual(shown(viewer), "CamA/IMG_2.jpg", "the next photo of the timeline")
        spin(1)
        XCTAssertEqual(places(viewer), byTime.filter { $0 != "CamB/IMG_1.jpg" })
        viewer.perform(.undo)
        XCTAssertEqual(places(viewer), byTime, "the undo")
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
        spin(1)

        /// The folders listed until the photos are `expected`, and a moment longer.
        func folders(until expected: [String], line: UInt = #line) -> Set<Int> {
            var listed = Set<Int>()
            let from = viewer.lastSetRescan.serial
            func look() { if viewer.lastSetRescan.serial > from { listed.formUnion(viewer.lastSetRescan.listed) } }
            XCTAssertTrue(spin(30) { look(); return self.places(viewer) == expected }, "\(places(viewer))", line: line)
            spin(0.5) { look(); return false }
            return listed
        }
        var grown = byTime
        grown.insert("CamB/IMG_9.jpg", at: 4)
        // On a busy Mac FSEvents reports the changes above seconds late, or loses some and has every folder listed: once more
        // then.
        var added = Set<Int>(), removed = Set<Int>()
        for _ in 0..<5 where added != [2] || removed != [2] {
            try write("CamB/IMG_9.jpg", camera: "B", seconds: 13)
            added = folders(until: grown)
            XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
            try FileManager.default.removeItem(at: url("CamB/IMG_9.jpg"))
            removed = folders(until: byTime)
        }
        XCTAssertEqual([added, removed], [[2], [2]], "CamB alone is listed")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
    }

    /// A RAW+JPEG pair of one card is one photo of the timeline, at its JPEG's time.
    func testAPairStaysOnePhoto() throws {
        try Data("not a RAW".utf8).write(to: {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("CamA"), withIntermediateDirectories: true)
            return url("CamA/IMG_3.CR3")
        }())
        let viewer = try makeViewer(toml: merging)
        try openMerged(viewer)
        XCTAssertEqual(viewer.pipeline.files[4].companions, ["IMG_3.CR3"])
    }

    /// The picks-only view is the timeline of the picks, sorted anew with the rest while it is on (a clock synced in it);
    /// ending it shows the whole timeline at once.
    func testThePicksAreATimelineToo() throws {
        let viewer = try makeViewer(toml: merging)
        try openMerged(viewer)
        let ops = FileOperations()
        let picked = ["CamA/IMG_3.jpg", "CamB/IMG_1.jpg", "CamB/IMG_3.jpg"].map(url)
        for url in picked { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url) }
        guard picked.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        // Read as the tree opens.
        viewer.open([root])
        spin(0.5)
        openTree(viewer)
        waitFor(viewer, byTime)
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Picks 3") }, "\(hudParts(viewer))")
        viewer.perform(.jump(4))
        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), ["CamB/IMG_1.jpg", "CamA/IMG_3.jpg", "CamB/IMG_3.jpg"])
        viewer.perform(.first)
        viewer.perform(.nextFolder)
        XCTAssertEqual(shown(viewer), "CamA/IMG_3.jpg", "the nearest pick of another folder")
        // B's third photo at the moment of A's: B's clock goes back 26 s, before A's photos.
        viewer.perform(.syncClock)
        viewer.perform(.next)
        viewer.perform(.syncClock)
        waitFor(viewer, ["CamB/IMG_1.jpg", "CamA/IMG_3.jpg", "CamB/IMG_3.jpg"])
        XCTAssertTrue(spin(10) { FolderScanner.captures?.offsets.isEmpty == false })
        spin(0.3)
        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), ["CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamA/IMG_1.jpg", "CamA/IMG_2.jpg",
                                        "CamA/IMG_3.jpg", "CamB/IMG_3.jpg", "CamA/IMG_4.jpg", "CamB/screenshot.jpg"],
                       "the whole timeline, at once")
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
    }

    /// Each camera's burst is whole though the other shot between its photos: ⌥→ goes from burst to burst, the burst view
    /// steps through the photos of the burst on screen, and the slideshow plays them. Compare shows the photos next to
    /// each other in the timeline.
    func testBurstsAndCompareInTheTimeline() throws {
        let viewer = try makeViewer(toml: merging + "[slideshow]\ninterval = 60\n")
        try openMerged(viewer)
        viewer.perform(.first)
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("Burst 1/3") }, "\(hudParts(viewer))")
        viewer.perform(.next)
        XCTAssertEqual(shown(viewer), "CamA/IMG_2.jpg")
        XCTAssertTrue(hudParts(viewer).contains("Burst 2/3"), "\(hudParts(viewer))")
        viewer.perform(.last)
        XCTAssertEqual(shown(viewer), "CamA/IMG_3.jpg")
        viewer.perform(.next)
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
        viewer.perform(.nextBurst)
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
        viewer.perform(.slideshow)
        viewer.slideshowStep()
        XCTAssertEqual(shown(viewer), "CamB/IMG_2.jpg")
        viewer.slideshowStep()
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg", "the burst again")
        viewer.perform(.slideshow)
        viewer.perform(.nextBurst)
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
        viewer.perform(.previousBurst)
        XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg")
        viewer.perform(.bursts)
        viewer.perform(.compare(2))
        XCTAssertEqual(viewer.comparePanesForTests?.panes.compactMap(\.file).map { self.places([$0])[0] },
                       ["CamB/IMG_1.jpg", "CamA/IMG_2.jpg"])
        viewer.perform(.compare(2))
    }

    /// Four cameras' bursts, a photo of each in turn: a step of the burst view goes four photos on, and finds that photo
    /// prepared as an ordinary step does (its GPU image with the fit canvas, its line drawn ahead), making one GPU image;
    /// so does a step back.
    func testAStepOfTheBurstViewFindsItsPhotoPrepared() throws {
        let viewer = try makeViewer(toml: merging)
        for k in 0..<8 {
            for (c, camera) in ["A", "B", "C", "D"].enumerated() {
                // Written in the timeline's order; a burst is a second apart, the cameras by their folders.
                try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k, width: 3000, height: 2000,
                          gray: CGFloat(4 * k + c) / 40)
            }
        }
        openTree(viewer)
        waitFor(viewer, (0..<8).flatMap { k in ["A", "B", "C", "D"].map { "Cam\($0)/\($0)_\(k).jpg" } })
        viewer.perform(.first)
        viewer.perform(.nextFolder)
        XCTAssertEqual(shown(viewer), "CamB/B_0.jpg")
        viewer.perform(.bursts)
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 1/8") }, "\(hudParts(viewer))")
        let r = renderer(viewer), pipeline = viewer.pipeline
        func gpu(_ steps: Int) -> GPUImage? {
            let j = pipeline.index + 4 * steps
            guard pipeline.files.indices.contains(j), let best = pipeline.best(for: pipeline.files[j]), best.tier != .preview
            else { return nil }
            return r.isPrepared(best) ? r.gpuImageForTests(best) : nil
        }
        XCTAssertTrue(spin(20) { gpu(1) != nil && gpu(2) != nil }, "the next two of the burst")
        for (k, action) in [Action.next, .next, .next, .next, .previous, .previous, .next].enumerated() {
            let started = Date()
            XCTAssertTrue(spin(20) { gpu(action == .next ? 1 : -1)?.fitCanvas != nil && viewer.neighbourLinesDrawnForTests },
                          "step \(k): its photo was not prepared")
            let index = pipeline.index, made = r.preparedStats.made
            viewer.perform(action)
            XCTAssertEqual(pipeline.index, index + (action == .next ? 4 : -4))
            XCTAssertEqual(viewer.displayedFile, pipeline.currentFile, "step \(k): not shown in its frame")
            XCTAssertEqual(r.lastPath, "canvas", "step \(k)")
            XCTAssertFalse(r.lastFrameRasterised, "step \(k): its first frame ran a resampling pass")
            let content: HUDContent? = property(hud(viewer), "content")
            XCTAssertEqual(hud(viewer).shownText.line, content?.line, "step \(k): its line was not drawn ahead")
            XCTAssertEqual(content, viewer.builtHUDContentForTests, "step \(k)")
            XCTAssertTrue(spin(20) { gpu(-1) != nil && gpu(1) != nil }, "step \(k): the burst's photos around it")
            // About 3 Hz, so that the steps are no skim (which prepares nothing).
            spin(max(0.34 - Date().timeIntervalSince(started), 0.05))
            if (1...3).contains(k) {
                XCTAssertTrue(spin(20) { gpu(2) != nil }, "step \(k): the next but one")
                XCTAssertEqual(r.preparedStats.made - made, 1, "step \(k): GPU images made")
            }
        }
    }

    /// Two cards shot one after the other: merging them moves no photo, but a burst is one camera's from then on, for the
    /// HUD and for the keys, and photos next to each other again once the folders are apart.
    func testTheBurstsFollowAMergeThatMovesNoPhoto() throws {
        for (k, camera) in ["X", "Y", "X", "Y"].enumerated() { try write("CamA/A_\(k).jpg", camera: camera, seconds: 10 + k) }
        try write("CamB/B_0.jpg", camera: "Z", seconds: 30)
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        openTree(viewer)
        viewer.perform(.bursts)
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains("Burst 1/1") }, "\(hudParts(viewer))")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        let revision = viewer.pipeline.filesRevision
        var config = AppConfig.default
        config.sort = .captured
        for (merges, line, last) in [(true, "Burst 1/2", "CamA/A_2.jpg"), (false, "Burst 1/1", "CamA/A_0.jpg"),
                                     (true, "Burst 1/2", "CamA/A_2.jpg")] {
            config.mergeFolders = merges
            viewer.apply(try applied(config, to: viewer))
            XCTAssertTrue(spin(10) { self.hudParts(viewer).contains(line) }, "merged \(merges): \(hudParts(viewer))")
            viewer.perform(.last)
            XCTAssertEqual(shown(viewer), last, "merged \(merges)")
            viewer.perform(.first)
            XCTAssertEqual(shown(viewer), "CamA/A_0.jpg")
        }
        // Until the bursts are made for it, a step goes where it would without the view: those made before are of the
        // other kind.
        config.mergeFolders = false
        let apart = try applied(config, to: viewer)
        let landed = viewer.lastSetRescan.serial
        ViewerWindowController.burstQueue.suspend()
        viewer.apply(apart)
        XCTAssertTrue(spin(20) { viewer.lastSetRescan.serial > landed })
        viewer.perform(.next)
        XCTAssertEqual(shown(viewer), "CamA/A_1.jpg")
        ViewerWindowController.burstQueue.resume()
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 1/1") }, "\(hudParts(viewer))")
        XCTAssertEqual(viewer.pipeline.filesRevision, revision, "a photo moved")
    }

    /// In the burst view a photo that is moved away, alone or with the rejects, gives way to the next photo of its burst (to
    /// the one before it while the user browses backwards), and at the burst's end to the next burst: never to what another
    /// camera took meanwhile, which the next key would move.
    func testAPhotoThatLeavesInTheBurstViewGivesWayToItsBurst() throws {
        let viewer = try makeViewer(toml: merging + "[slots]\nkeep = \"./_keep\"\n[cull]\nburst_gap = 10\n")
        for camera in ["A", "B", "C"] {
            for k in 0..<7 { try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k) }
        }
        for url in ["CamB/B_2.jpg", "CamB/B_3.jpg", "CamC/C_2.jpg"].map(url) {
            try FileOperations.write(FileOperations.flag("reject", in: FileOperations.tags(of: url)), to: url)
            guard FileOperations.isRejected(url) else { throw XCTSkip("volume does not store Finder tags") }
        }
        openTree(viewer)
        waitFor(viewer, (0..<7).flatMap { k in ["A", "B", "C"].map { "Cam\($0)/\($0)_\(k).jpg" } })
        viewer.perform(.first)
        viewer.perform(.bursts)
        func waitForBurst(_ line: String, line at: UInt = #line) {
            XCTAssertTrue(spin(20) { self.hudParts(viewer).contains(line) }, "\(line): \(hudParts(viewer))", line: at)
        }
        func move(_ next: String, _ burst: String, line: UInt = #line) {
            viewer.perform(.move("keep"))
            XCTAssertEqual(shown(viewer), next, line: line)
            waitForBurst(burst, line: line)
        }
        waitForBurst("Burst 1/7")
        viewer.perform(.next)
        move("CamA/A_2.jpg", "Burst 2/6")
        move("CamA/A_3.jpg", "Burst 2/5")
        viewer.perform(.next)
        viewer.perform(.previous)
        move("CamA/A_0.jpg", "Burst 1/4")
        viewer.perform(.next)
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(shown(viewer), "CamA/A_6.jpg")
        move("CamB/B_0.jpg", "Burst 1/7")

        // The rejects at once, the photo on screen, B's next two and one of C's among them.
        viewer.perform(.next)
        viewer.perform(.flag("reject"))
        let rejects: PickSet? = property(viewer, "picks")
        XCTAssertEqual(rejects?.rejectCount, 4)
        viewer.perform(.moveRejects("./_rejects"))
        XCTAssertEqual(shown(viewer), "CamB/B_4.jpg")
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        waitForBurst("Burst 2/4")
        XCTAssertEqual(shown(viewer), "CamB/B_4.jpg")
    }

    /// The photo the timeline begins with is no beginning of the tree as it opens: it is remembered like any other, and
    /// the tree opens at it, then merges around it.
    func testTheTreeOpensAgainAtThePhotoItWasLeftOn() throws {
        let store = ResumeMemory().store()
        let viewer = try makeViewer(toml: merging, resumeStore: store)
        try writeCards()
        try write("CamB/IMG_0.jpg", camera: "B", seconds: 5)
        openTree(viewer)
        waitFor(viewer, ["CamB/IMG_0.jpg"] + byTime)
        viewer.perform(.first)
        XCTAssertEqual(shown(viewer), "CamB/IMG_0.jpg")
        viewer.window?.close()
        let next = try makeViewer(toml: merging, resumeStore: store)
        openTree(next)
        XCTAssertEqual(shown(next), "CamB/IMG_0.jpg")
        waitFor(next, ["CamB/IMG_0.jpg"] + byTime)
        XCTAssertEqual(shown(next), "CamB/IMG_0.jpg")
        XCTAssertEqual(next.pipeline.index, 0)
    }

    /// Several folders opened together merge too, and so do files opened on their own, which no folder lists.
    func testSeveralFoldersAndFilesMerge() throws {
        try writeCards()
        let viewer = try makeViewer(toml: merging)
        viewer.open([folder.appendingPathComponent("CamB", isDirectory: true), folder.appendingPathComponent("CamA", isDirectory: true)])
        waitFor(viewer, byTime, "two folders")
        XCTAssertEqual(hudParts(viewer).first, "CamB › IMG_1.jpg")
        let files = ["CamA/IMG_4.jpg", "CamB/IMG_2.jpg", "CamA/IMG_1.jpg"]
        viewer.open(files.map(url))
        waitFor(viewer, files.reversed(), "three files")
        XCTAssertEqual(shown(viewer), "CamA/IMG_4.jpg")
        spin(1)
        var config = AppConfig.default
        config.sort = .capturedDescending
        config.mergeFolders = true
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, files, "newest first")
        config.sort = .name
        viewer.apply(try applied(config, to: viewer))
        spin(0.3)
        XCTAssertEqual(places(viewer), files, "as they were opened")
    }

    // MARK: Renames (#125)

    /// Decodes with ImageIO, all but the photos named in `held` until `release`, and notes the files it decoded, by their
    /// places under `folder`.
    private final class LoggingDecoder: ImageDecoder, @unchecked Sendable {
        private let lock = NSCondition()
        private var held: Set<String>
        private var log: [String] = []
        private let decoder = ImageIODecoder()

        init(holding held: Set<String> = []) { self.held = held }

        var decoded: [String] { lock.withLock { log } }
        func release() { lock.withLock { held = []; lock.broadcast() } }

        func probe(_ url: URL) throws -> ImageInfo { try decoder.probe(url) }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            lock.withLock {
                while held.contains(url.lastPathComponent) { lock.wait() }
                if tier != .full { log.append(url.pathComponents.suffix(2).joined(separator: "/")) }
            }
            return try decoder.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
        }
    }

    /// Flags the photos at `paths` Pick, as the action does; skips the test where the volume stores no tags.
    private func pick(_ paths: [String]) throws {
        for url in paths.map(url) {
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
        }
        guard paths.map(url).allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    /// The files named after these at `paths`, which a rename takes along: a RAW, a sidecar.
    private func writeCompanions(_ paths: [String]) throws {
        for path in paths { try Data("x".utf8).write(to: url(path)) }
    }

    private func waitForPicks(_ viewer: ViewerWindowController, _ count: Int, line: UInt = #line) {
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains("Picks \(count)") }, "\(hudParts(viewer))", line: line)
    }

    /// What is in the folder `card` on disk.
    private func contents(_ card: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(card).path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// `paths` with some of them renamed, each at its place.
    private func renaming(_ paths: [String], _ renames: [String: String]) -> [String] { paths.map { renames[$0] ?? $0 } }

    /// Every set `viewer` shows from now until it is `expected` and has stayed so for a while, without repeats.
    private func setsShown(_ viewer: ViewerWindowController, until expected: [String], line: UInt = #line) -> [[String]] {
        var sets = [places(viewer)]
        func watch() { if sets.last != places(viewer) { sets.append(places(viewer)) } }
        XCTAssertTrue(spin(20) { watch(); return sets.last == expected && !viewer.isRunningFileOperation }, "\(sets)", line: line)
        spin(0.7) { watch(); return false }
        return sets
    }

    /// Runs `action`, a rename, its undo or its redo, on a timeline that has settled, and waits until it is `expected`.
    /// It comes in one change of the set: nothing goes back to the folders' order, no photo is out of its place in
    /// between. The photo on screen stays, and the metadata sweep reads no file for the new names.
    private func rename(_ viewer: ViewerWindowController, _ expected: [String], line: UInt = #line, by action: () -> Void) {
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete }, line: line)
        spin(0.5)  // the listings of the open, or of the change before, settle
        let changed = viewer.rescanStats.changed, index = viewer.pipeline.index, before = places(viewer)
        action()
        XCTAssertEqual(setsShown(viewer, until: expected, line: line), [before, expected], line: line)
        XCTAssertEqual(viewer.rescanStats.changed, changed + 1, "more than one change", line: line)
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, line: line)
        XCTAssertEqual(viewer.pipeline.index, index, "the photo on screen moved", line: line)
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete }, line: line)
        XCTAssertEqual(viewer.pipeline.metadataPass.read, 0, "metadata read again", line: line)
    }

    func testARenamedPhotoKeepsItsPlaceInTheTimeline() throws {
        let decoder = LoggingDecoder()
        let viewer = try makeViewer(toml: merging, decoder: decoder)
        try writeCards()
        // Each card has an IMG_2 with its own RAW and sidecar.
        try writeCompanions(["CamA/IMG_2.CR3", "CamA/IMG_2.xmp", "CamB/IMG_2.CR3", "CamB/IMG_2.xmp"])
        try pick(["CamB/IMG_2.jpg"])
        openTree(viewer)
        waitFor(viewer, byTime)
        waitForPicks(viewer, 1)
        viewer.perform(.imageList)
        viewer.perform(.jump(3))
        XCTAssertEqual(shown(viewer), "CamB/IMG_2.jpg")
        viewer.perform(.rate(4))
        viewer.perform(.bursts)
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 2/2") }, "\(hudParts(viewer))")
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile.map { viewer.pipeline.cachedTiers(for: $0).contains(.screen) } ?? false })
        let line = hudParts(viewer)
        let renamed = renaming(byTime, ["CamB/IMG_2.jpg": "CamB/zed.jpg"])
        for (action, expected, name) in [(Action.rename("zed"), renamed, "zed"), (.undo, byTime, "IMG_2"),
                                         (.redo, renamed, "zed")] {
            let decoded = decoder.decoded.count
            rename(viewer, expected) { viewer.perform(action) }
            XCTAssertEqual(shown(viewer), "CamB/\(name).jpg", action.id)
            XCTAssertEqual(decoder.decoded[decoded...].filter { $0.hasSuffix("/\(name).jpg") }, [], "decoded again")
            // Its own RAW and sidecar went along, not the other card's of that name.
            XCTAssertEqual(viewer.pipeline.currentFile?.companions, ["\(name).CR3", "\(name).xmp"], action.id)
            XCTAssertEqual(contents("CamB"), (["IMG_1.jpg", "IMG_3.jpg", "screenshot.jpg"]
                                              + ["CR3", "jpg", "xmp"].map { "\(name).\($0)" }).sorted(), action.id)
            // Its folder, its place, its marks and its burst.
            XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 2/2") }, "\(hudParts(viewer))")
            XCTAssertEqual(hudParts(viewer), line.map { $0 == "CamB › IMG_2.jpg" ? "CamB › \(name).jpg" : $0 }, action.id)
            XCTAssertTrue(spin(5) { viewer.window?.title == "CamB › \(name).jpg — 4/8" }, viewer.window?.title ?? "")
            let (rows, names) = try rowNames(viewer, count: 8)
            XCTAssertEqual(names, expected[rows].map { $0.replacingOccurrences(of: "/", with: " › ") }, action.id)
            viewer.perform(.previous)
            XCTAssertEqual(shown(viewer), "CamB/IMG_1.jpg", "\(action.id): the photo of its burst, two places before it")
            viewer.perform(.next)
            XCTAssertEqual(shown(viewer), "CamB/\(name).jpg", action.id)
        }
        XCTAssertEqual(contents("CamA"), ["IMG_1.jpg", "IMG_2.CR3", "IMG_2.jpg", "IMG_2.xmp", "IMG_3.jpg", "IMG_4.jpg"])
    }

    /// What other apps send (#134) right after a tree was opened waits until its folders have merged: a list of the photos,
    /// also of some of them, is the timeline, `{index}` counts along it, and a list after the rename has the new names there.
    func testCommandsSentBeforeTheFoldersMergeGoByTheTimeline() throws {
        let viewer = try makeViewer(toml: merging + "\n[cache]\nmemory_mb = 4096\n")
        try writeCards()
        for path in ["CamA/IMG_4.jpg", "CamB/IMG_1.jpg", "CamB/IMG_3.jpg"] {
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url(path))), to: url(path))
        }
        guard FileOperations.isPicked(url("CamB/IMG_1.jpg")) else { throw XCTSkip("volume does not store Finder tags") }
        viewer.confirm = { _, _, _ in true }
        func paths(_ answer: CommandAnswer?) -> [String]? {
            guard case .files(let urls) = answer else { return nil }
            return urls.map { String($0.path.dropFirst(folder.path.count + 1)) }
        }
        var all: CommandAnswer?, picks: CommandAnswer?, renamed: CommandAnswer?, after: CommandAnswer?
        viewer.open([folder])
        viewer.list(nil) { all = $0 }
        viewer.list("picks") { picks = $0 }
        viewer.run("batch.picks:file.rename:Pick_{index}") { renamed = $0 }
        viewer.list("picks") { after = $0 }
        XCTAssertTrue(spin(30) { after != nil })
        XCTAssertEqual(paths(all), byTime)
        XCTAssertEqual(paths(picks), ["CamB/IMG_1.jpg", "CamB/IMG_3.jpg", "CamA/IMG_4.jpg"])
        guard case .text = renamed else { return XCTFail("\(String(describing: renamed))") }
        XCTAssertEqual(paths(after), ["CamB/Pick_1.jpg", "CamB/Pick_2.jpg", "CamA/Pick_3.jpg"])
    }

    func testABatchCountsInTheTimelinesOrder() throws {
        let decoder = LoggingDecoder()
        // All eight photos are decoded before the batch, also on a Mac with little memory.
        let viewer = try makeViewer(toml: merging + "[cache]\nmemory_mb = 4096\n", decoder: decoder)
        try writeCards()
        try writeCompanions(["CamA/IMG_3.CR3", "CamB/IMG_3.xmp"])
        let picked = ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamA/IMG_3.jpg", "CamB/IMG_3.jpg"]
        try pick(picked)
        openTree(viewer)
        waitFor(viewer, byTime)
        waitForPicks(viewer, 4)
        viewer.perform(.jump(4))
        XCTAssertEqual(shown(viewer), "CamA/IMG_3.jpg")
        XCTAssertTrue(spin(10) { Set(decoder.decoded).count == 8 })
        // One card after the other it would count A1, A2, B3, B4.
        let names = ["CamA/W1.jpg", "CamB/W2.jpg", "CamA/W3.jpg", "CamB/W4.jpg"]
        let renamed = renaming(byTime, Dictionary(uniqueKeysWithValues: zip(picked, names)))
        var asked: FileActions.RenameQuestion?
        viewer.answerRename = { asked = $0; return "W{index}" }
        rename(viewer, renamed) { viewer.perform(.batch(.picks, .rename(nil))) }
        XCTAssertEqual(asked?.title, "Rename 4 Picks")
        XCTAssertEqual(toastText(viewer), "Renamed 4 picks · ⌘Z")
        XCTAssertEqual(shown(viewer), "CamA/W3.jpg")
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, ["W3.CR3"])
        XCTAssertEqual(contents("CamB"), ["IMG_2.jpg", "W2.jpg", "W4.jpg", "W4.xmp", "screenshot.jpg"])
        XCTAssertTrue(hudParts(viewer).contains("Picks 4"), "\(hudParts(viewer))")
        rename(viewer, byTime) { viewer.perform(.undo) }
        rename(viewer, renamed) { viewer.perform(.redo) }
        XCTAssertEqual(decoder.decoded.filter { $0.contains("/W") }, [], "decoded again")

        // In the picks-only view, which goes on; without it, the whole timeline.
        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), names)
        rename(viewer, picked) { viewer.perform(.undo) }
        let numbered = ["CamA/4-1.jpg", "CamB/4-2.jpg", "CamA/4-3.jpg", "CamB/4-4.jpg"]
        rename(viewer, numbered) { viewer.perform(.batch(.filtered, .rename("{count}-{index}"))) }
        XCTAssertEqual(shown(viewer), "CamA/4-3.jpg")
        viewer.perform(.picksOnly)
        XCTAssertEqual(places(viewer), renaming(byTime, Dictionary(uniqueKeysWithValues: zip(picked, numbered))))
    }

    func testRenamedPhotosOpenedAsFilesKeepTheirPlaces() throws {
        try writeCards()
        try pick(["CamA/IMG_1.jpg", "CamA/IMG_3.jpg", "CamB/IMG_2.jpg"])
        let decoder = LoggingDecoder()
        let viewer = try makeViewer(toml: merging, decoder: decoder)
        // Two photos of card A, which no listing of a folder shows, and card B.
        viewer.open([url("CamA/IMG_3.jpg"), url("CamA/IMG_1.jpg"), folder.appendingPathComponent("CamB", isDirectory: true)])
        let merged = ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamA/IMG_3.jpg", "CamB/IMG_3.jpg",
                      "CamB/screenshot.jpg"]
        waitFor(viewer, merged)
        waitForPicks(viewer, 3)
        XCTAssertEqual(shown(viewer), "CamA/IMG_3.jpg")
        XCTAssertTrue(spin(10) { Set(decoder.decoded).count == 6 })
        let one = renaming(merged, ["CamA/IMG_3.jpg": "CamA/aaa.jpg"])
        rename(viewer, one) { viewer.perform(.rename("aaa")) }
        XCTAssertEqual(Array(hudParts(viewer).prefix(2)), ["CamA › aaa.jpg", "4/6"])
        let batch = renaming(merged, ["CamA/IMG_1.jpg": "CamA/W1.jpg", "CamB/IMG_2.jpg": "CamB/W2.jpg", "CamA/IMG_3.jpg": "CamA/W3.jpg"])
        rename(viewer, batch) { viewer.perform(.batch(.picks, .rename("W{index}"))) }
        XCTAssertEqual(shown(viewer), "CamA/W3.jpg")
        rename(viewer, one) { viewer.perform(.undo) }
        rename(viewer, merged) { viewer.perform(.undo) }
        rename(viewer, one) { viewer.perform(.redo) }
        XCTAssertEqual(shown(viewer), "CamA/aaa.jpg")
        XCTAssertEqual(decoder.decoded.filter { $0.contains("/W") || $0.contains("/aaa") }, [], "decoded again")
        viewer.perform(.nextFolder)
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
        viewer.perform(.first)
        XCTAssertEqual(shown(viewer), "CamA/IMG_1.jpg")
    }

    /// The undo of a rename while a set is listed for the first time (F2 is refused until then). The listing has the
    /// photo on screen under its name of now where its folder is part of the set, and under the one it was opened by where it
    /// is a file of its own: it stays on screen either way.
    func testAPhotoRenamedWhileItsSetIsFirstListedStaysOnScreen() throws {
        try writeCards()
        let viewer = try makeViewer(toml: merging)
        let original = url("CamB/IMG_3.jpg"), renamed = url("CamB/zed.jpg")
        /// Renames the third photo of card B, opens `urls`, which name it so, and undoes the rename once it is on screen,
        /// before they are listed. The main thread takes nothing until the file has its name back.
        func undoWhileListing(_ urls: [URL], onScreen: () -> Bool) throws {
            openAndWait(viewer, [original])
            XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
            viewer.perform(.rename("zed"))
            XCTAssertTrue(spin(20) { self.shown(viewer) == "CamB/zed.jpg" && !viewer.isRunningFileOperation }, toastText(viewer) ?? "")
            viewer.open(urls)
            XCTAssertTrue(spin(10, until: onScreen), "\(places(viewer))")
            guard viewer.isListingPendingForTests else { throw XCTSkip("the set was listed before its files could be browsed") }
            XCTAssertEqual(shown(viewer), "CamB/zed.jpg")
            viewer.perform(.undo)
            for _ in 0..<5000 where !FileManager.default.fileExists(atPath: original.path) { usleep(1000) }
        }
        try undoWhileListing([renamed, url("CamA/IMG_1.jpg"), folder.appendingPathComponent("CamB", isDirectory: true)]) { true }
        waitFor(viewer, ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamB/IMG_3.jpg", "CamB/screenshot.jpg"])
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")

        // A folder without images that takes a while to list: both files browse meanwhile.
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        for i in 0..<15_000 { FileManager.default.createFile(atPath: notes.appendingPathComponent("\(i).txt").path, contents: nil) }
        try undoWhileListing([url("CamA/IMG_1.jpg"), renamed, notes]) {
            if viewer.pipeline.files.count == 2, viewer.pipeline.index == 0 { viewer.perform(.next) }
            return viewer.pipeline.index == 1
        }
        waitFor(viewer, ["CamA/IMG_1.jpg", "CamB/IMG_3.jpg"])
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
    }

    func testARenameWhileTheFoldersMerge() throws {
        let viewer = try makeViewer(toml: merging)
        try writeCards()
        // In the turn that asks for the timeline, which is sorted off the main thread: the rename begins meanwhile.
        let landed = try XCTUnwrap(viewer.pipeline.onCaptureMetadata)
        var asked = false
        viewer.pipeline.onCaptureMetadata = {
            landed()
            guard viewer.pipeline.isMetadataComplete, !asked else { return }
            asked = true
            XCTAssertEqual(self.places(viewer), self.byFolder)
            viewer.perform(.rename("zed"))
        }
        openTree(viewer)
        XCTAssertTrue(spin(20) { asked })
        let expected = renaming(byTime, ["CamA/IMG_1.jpg": "CamA/zed.jpg"])
        XCTAssertEqual(setsShown(viewer, until: expected), [byFolder, expected])
        XCTAssertEqual(shown(viewer), "CamA/zed.jpg")
        XCTAssertEqual(viewer.pipeline.metadataPass.read, 0, "metadata read again")
    }

    func testARenameWhileTheTimelineIsListed() throws {
        let viewer = try makeViewer(toml: merging)
        try openMerged(viewer)
        viewer.perform(.jump(3))
        spin(1)
        // A photo joins card B: its listing is under way as the rename begins.
        try write("CamB/IMG_9.jpg", camera: "B", seconds: 12)
        viewer.rescanFolder()
        viewer.perform(.rename("zed"))
        let renamed = renaming(byTime, ["CamB/IMG_2.jpg": "CamB/zed.jpg"])
        var expected = renamed
        expected.insert("CamB/IMG_9.jpg", at: 3)
        for set in setsShown(viewer, until: expected).dropFirst() {
            // The new photo goes last until its capture time is read; the others are at their places at once.
            XCTAssertEqual(set.filter { $0 != "CamB/IMG_9.jpg" }, renamed)
        }
        XCTAssertEqual(shown(viewer), "CamB/zed.jpg")
        // Renamed again and undone at once, while the listing that shows the new name is under way.
        viewer.perform(.rename("yak"))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { FileManager.default.fileExists(atPath: self.url("CamB/zed.jpg").path) })
        for var set in setsShown(viewer, until: expected) {
            set[4] = "CamB/zed.jpg"  // under whichever of its names
            XCTAssertEqual(set, expected)
        }
        XCTAssertEqual(shown(viewer), "CamB/zed.jpg")
        XCTAssertEqual(contents("CamB"), ["IMG_1.jpg", "IMG_3.jpg", "IMG_9.jpg", "screenshot.jpg", "zed.jpg"])
    }

    func testPhotosRenamedBeforeTheirMetadataIsReadKeepTheirTimes() throws {
        // The sweep waits while a photo decodes: it has read next to nothing as the batch begins.
        let decoder = LoggingDecoder(holding: ["IMG_2.jpg", "IMG_3.jpg", "IMG_4.jpg"])
        defer { decoder.release() }
        let viewer = try makeViewer(toml: merging, decoder: decoder)
        try writeCards()
        try pick(["CamA/IMG_2.jpg", "CamA/IMG_3.jpg", "CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamB/IMG_3.jpg"])
        openTree(viewer)
        waitForPicks(viewer, 5)
        XCTAssertFalse(viewer.pipeline.isMetadataComplete)
        let hold = RenameHold(before: "IMG_3.jpg")
        defer { hold.release() }
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        XCTAssertEqual(contents("CamA"), ["IMG_1.jpg", "IMG_3.jpg", "IMG_4.jpg", "W1.jpg"])
        // Halfway through the batch nothing decodes any more, and the photos already renamed are not where the sweep was
        // told: it must not take them for photos without a capture time.
        decoder.release()
        spin(1)
        hold.release()
        let expected = renaming(byTime, ["CamA/IMG_2.jpg": "CamA/W1.jpg", "CamA/IMG_3.jpg": "CamA/W2.jpg",
                                         "CamB/IMG_1.jpg": "CamB/W3.jpg", "CamB/IMG_2.jpg": "CamB/W4.jpg",
                                         "CamB/IMG_3.jpg": "CamB/W5.jpg"])
        let renamed = ["CamA/IMG_1.jpg", "CamA/IMG_4.jpg", "CamA/W1.jpg", "CamA/W2.jpg", "CamB/screenshot.jpg", "CamB/W3.jpg",
                       "CamB/W4.jpg", "CamB/W5.jpg"]
        XCTAssertEqual(setsShown(viewer, until: expected), [byFolder, renamed, expected], "a photo moved in the timeline")
        XCTAssertEqual(shown(viewer), "CamA/IMG_1.jpg")
    }

    /// F2 on a card that cannot be written: no photo gets another name, and no listing follows. What waited for the rename
    /// comes all the same: the metadata sweep, a clock's offset and the setting.
    func testWhatWaitsForARenameThatFailsComesAllTheSame() throws {
        let viewer = try makeViewer(toml: merging)
        try writeCards()
        let cards = ["CamA", "CamB"].map { url($0).path }
        defer { for card in cards { chmod(card, 0o755) } }
        for card in cards { chmod(card, 0o555) }
        let held = DispatchQueue(label: "merged-folders-tests.picks-read")
        held.suspend()
        viewer.picksReadQueue = held
        // Opened together: a tree's folder events might list a card again, which lets the sweep go on as well.
        viewer.open(["CamA", "CamB"].map(url))
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests && viewer.shownTierForTests != nil })
        /// F2 on the photo on screen, which fails once `change` was asked for and what it asked for has landed.
        func fail(_ change: () throws -> Void) rethrows {
            let hold = RenameHold(before: viewer.pipeline.currentFile!.name)
            viewer.perform(.rename("zed"))
            XCTAssertTrue(spin(20) { hold.isReached }, toastText(viewer) ?? "")
            try change()
            spin(0.3)
            hold.release()
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        }
        fail { held.resume() }
        waitFor(viewer, byTime, "the sweep")
        spin(1)

        viewer.perform(.syncClock)
        viewer.perform(.jump(3))
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
        // B's third photo at the moment of A's first: its clock goes back 30 s. The set is being sorted anew as F2 begins.
        viewer.perform(.syncClock)
        fail {}
        let synced = ["CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamA/IMG_1.jpg", "CamB/IMG_3.jpg", "CamA/IMG_2.jpg",
                      "CamA/IMG_3.jpg", "CamA/IMG_4.jpg", "CamB/screenshot.jpg"]
        waitFor(viewer, synced, "the offset")

        var config = AppConfig.default
        config.sort = .captured
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, byFolder, "apart")
        spin(1)
        config.mergeFolders = true
        try fail { viewer.apply(try applied(config, to: viewer)) }
        waitFor(viewer, synced, "the setting")
        XCTAssertEqual(shown(viewer), "CamB/IMG_3.jpg")
    }

    /// A card that cannot be listed after a rename (a share that hangs up, permissions) keeps its photos in the timeline by
    /// their new names, which put photos of the same moment in order; also in its own place again, when the folders are taken
    /// apart by the time the rename lands.
    func testACardThatCannotBeListedAfterARenameKeepsItsPhotosInOrder() throws {
        let viewer = try makeViewer(toml: merging)
        try writeCards()
        try write("CamA/IMG_5.jpg", camera: "A", seconds: 60)
        try write("CamB/note.jpg", camera: nil, seconds: nil)
        openTree(viewer)
        let merged = Array(byTime.prefix(6)) + ["CamA/IMG_4.jpg", "CamA/IMG_5.jpg", "CamB/note.jpg", "CamB/screenshot.jpg"]
        waitFor(viewer, merged)
        viewer.perform(.jump(6))
        let card = url("CamA").path
        defer { chmod(card, 0o755) }
        FileOperations.beforeRenaming = { _, _ in chmod(card, 0o300) }
        viewer.perform(.rename("zed"))
        waitFor(viewer, Array(merged.prefix(6)) + ["CamA/IMG_5.jpg", "CamA/zed.jpg", "CamB/note.jpg", "CamB/screenshot.jpg"])
        XCTAssertEqual(shown(viewer), "CamA/zed.jpg")
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })

        chmod(card, 0o755)
        viewer.perform(.rename("IMG_4"))
        var config = AppConfig.default
        config.sort = .captured
        viewer.apply(try applied(config, to: viewer))
        waitFor(viewer, (1...5).map { "CamA/IMG_\($0).jpg" } + (1...3).map { "CamB/IMG_\($0).jpg" }
                + ["CamB/note.jpg", "CamB/screenshot.jpg"])
        XCTAssertEqual(shown(viewer), "CamA/IMG_4.jpg")
        XCTAssertEqual(contents("CamA"), [], "the card can be listed")
    }

    /// Without tags to read (which draw the HUD again), and with a camera's clock being synced.
    func testTheBurstLineAndTheClockReferenceFollowARename() throws {
        let viewer = try makeViewer(toml: merging + "\n[rating]\nstorage = \"none\"\n")
        try openMerged(viewer)
        viewer.perform(.jump(3))
        viewer.perform(.bursts)
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 2/2") }, "\(hudParts(viewer))")
        viewer.perform(.syncClock)
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Clock reference: ") == true, toastText(viewer) ?? "")
        rename(viewer, renaming(byTime, ["CamB/IMG_2.jpg": "CamB/zed.jpg"])) { viewer.perform(.rename("zed")) }
        XCTAssertTrue(spin(10) { self.hudParts(viewer).contains("Burst 2/2") }, "\(hudParts(viewer))")
        viewer.perform(.previous)
        XCTAssertTrue(hudParts(viewer).contains("Burst 1/2"), "its line was drawn before the bursts were made: \(hudParts(viewer))")
        viewer.perform(.next)
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "Clock reference cleared")
    }
}
