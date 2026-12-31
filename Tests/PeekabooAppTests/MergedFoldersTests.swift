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
        XCTAssertTrue(spin(5) { viewer.window?.title == "A_2.jpg — 3/4" }, viewer.window?.title ?? "")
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
        viewer.pipeline.onCaptureMetadata = { [unowned viewer] in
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
    /// steps through the photos of the burst on screen, and the slideshow plays them. Compare without the burst view shows
    /// the photos next to each other in the timeline.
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

    // MARK: Compare in the burst view (#239)

    /// Three cameras' bursts of six, a photo of each in turn every second, then one of A alone and one without a time:
    /// A_0…A_5, B_0…B_5, C_0…C_5, A_6 and shot burst after burst.
    private func openBursts(_ viewer: ViewerWindowController, picks: [String] = [], line: UInt = #line) throws {
        for camera in ["A", "B", "C"] {
            for k in 0..<6 { try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k) }
        }
        try write("CamA/A_6.jpg", camera: "A", seconds: 30)
        try write("CamC/shot.jpg", camera: nil, seconds: nil)
        try pick(picks)
        openTree(viewer, line: line)
        waitFor(viewer, inTurn, line: line)
        viewer.perform(.first)
    }
    private let inTurn = (0..<6).flatMap { k in ["A", "B", "C"].map { "Cam\($0)/\($0)_\(k).jpg" } } + ["CamA/A_6.jpg", "CamC/shot.jpg"]

    /// So that a burst some photos are missing from (a filter, a move) is one still.
    private let wideGap = "[cull]\nburst_gap = 10\n"

    /// The names in the panes, `*` after the selected one, which is the photo on screen; `-`: an empty pane.
    private func panes(_ viewer: ViewerWindowController, line: UInt = #line) -> String {
        guard let compare = viewer.comparePanesForTests else { return "off" }
        XCTAssertEqual(compare.panes[compare.selected].file?.url, viewer.pipeline.currentFile?.url, "the selected pane", line: line)
        return compare.panes.enumerated().map { k, pane in
            (pane.file.map { $0.url.deletingPathExtension().lastPathComponent } ?? "-") + (k == compare.selected ? "*" : "")
        }.joined(separator: " ")
    }

    private func burstView(_ viewer: ViewerWindowController, _ burst: String = "Burst 1/6", line: UInt = #line) {
        viewer.perform(.bursts)
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains(burst) }, "\(hudParts(viewer))", line: line)
    }

    /// The panes after each of `actions`, at once.
    private func panes(_ viewer: ViewerWindowController, after actions: [Action], line: UInt = #line) -> [String] {
        actions.map { viewer.perform($0); return panes(viewer, line: line) }
    }

    /// Runs `act`, which changes the set or its order, while no bursts can be made, then `steps` once `landed` says that the
    /// change has, and lets the bursts come. What the panes show from before it on, without repeats: until then, and after.
    private func paneChanges(_ viewer: ViewerWindowController, line: UInt = #line, landed: () -> Bool, steps: [Action] = [],
                             _ act: () throws -> Void) throws -> (held: [String], landed: [String]) {
        var shown = [panes(viewer)]
        func look() { if shown.last != panes(viewer) { shown.append(panes(viewer)) } }
        ViewerWindowController.burstQueue.suspend()
        do {
            defer { ViewerWindowController.burstQueue.resume() }
            try act()
            look()
            XCTAssertTrue(spin(20) { look(); return landed() }, "\(places(viewer))", line: line)
            spin(0.3) { look(); return false }
            for step in steps { viewer.perform(step); look() }
        }
        let held = shown
        shown = [panes(viewer)]
        for _ in 0..<2 { spin(0.4) { look(); return false } }
        return (held, shown)
    }

    /// The photos selected in the grid are compared in the order of the timeline, in the burst view too (#115), and one that
    /// leaves gives way to the next of them; the folder keys go to the nearest one of another folder.
    func testTheSelectedAreComparedInTheTimeline() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer)
        burstView(viewer)
        viewer.run([.grid])
        for name in ["A_0", "A_1", "C_2", "B_3", "B_5"] {
            viewer.pipeline.selection.toggle(try XCTUnwrap(inTurn.firstIndex { $0.hasSuffix("\(name).jpg") }))
        }
        viewer.run([.compare(2)])
        XCTAssertEqual(panes(viewer), "A_0* A_1")
        XCTAssertEqual(hudParts(viewer).dropFirst().prefix(3), ["1 of 5 selected", "1/20", "Burst 1/6"])
        XCTAssertEqual(panes(viewer, after: [.next, .next, .last, .previousFolder, .previousFolder, .nextFolder, .nextFolder]),
                       ["A_0 A_1*", "A_1 C_2*", "B_3 B_5*", "C_2* B_3", "A_1* C_2", "A_1 C_2*", "C_2 B_3*"])
        XCTAssertEqual(panes(viewer, after: [.previousBurst, .nextBurst, .nextBurst]), ["A_0* A_1", "C_2 B_3*", "C_2* B_3"],
                       "burst after burst: A's, B's, C's")
        XCTAssertEqual(panes(viewer, after: [.move("../out")]), ["B_3* B_5"])
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        XCTAssertEqual(hudParts(viewer)[1], "3 of 4 selected")
        XCTAssertEqual(panes(viewer, after: [.previous]), ["A_1* B_3"])
        viewer.perform(.escape)
        XCTAssertEqual(panes(viewer), "off")
    }

    /// Compare entered in the burst view shows the photo on screen and the next of its burst, as in a folder of its camera
    /// alone, then the next burst's: a step goes to the pane beside, past the last pane the next of the burst comes in, at
    /// the burst's end it stays. Turned off and on the view changes the photos around the one on screen, which keeps its
    /// pane where the timeline lets it.
    func testComparePanesShowTheBurst() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.compare(2), .next, .next, .previous, .previous, .last]),
                       ["A_0* A_1", "A_0 A_1*", "A_1 A_2*", "A_1* A_2", "A_0* A_1", "A_4 A_5*"])
        XCTAssertEqual(panes(viewer, after: [.next]), ["A_4 A_5*"])
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .previous, .next, .last, .first, .previousBurst]),
                       ["A_5 B_0*", "A_5 B_0*", "B_0 B_1*", "B_4 B_5*", "B_0* B_1", "A_0* A_1"])
        let compare = try XCTUnwrap(viewer.comparePanesForTests)
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.viewer(view, mouseDownAt: CGPoint(x: compare.paneSize.width * 1.5, y: compare.paneSize.height / 2))
        XCTAssertEqual(panes(viewer), "A_0 A_1*", "a click")
        XCTAssertEqual(panes(viewer, after: [.bursts, .previous, .bursts, .next, .bursts]),
                       ["C_0 A_1*", "C_0* A_1", "C_0* C_1", "C_0 C_1*", "B_1 C_1*"], "the burst view off and on")

        // Four panes, more than A_6's burst has; and the photos the order ends with, one in no burst.
        XCTAssertEqual(panes(viewer, after: [.last, .compare(4), .bursts, .previous, .previous, .next]),
                       ["A_6 shot*", "B_5 C_5 A_6 shot*", "C_4 C_5 A_6 shot*", "C_4 C_5 A_6* shot", "C_4 C_5 A_6* shot",
                        "C_4 C_5 A_6* shot"])
        XCTAssertEqual(panes(viewer, after: [.previousBurst, .next, .next, .next, .next, .first, .nextBurst]),
                       ["C_0* C_1 C_2 C_3", "C_0 C_1* C_2 C_3", "C_0 C_1 C_2* C_3", "C_0 C_1 C_2 C_3*", "C_1 C_2 C_3 C_4*",
                        "C_0* C_1 C_2 C_3", "C_3 C_4 C_5 A_6*"])
    }

    /// While the bursts of a changed set are being made, the panes keep their photos and a step goes to the pane beside:
    /// photos renamed, one of another camera that comes in, a filter that takes some out. Once they are there the panes
    /// change for a photo of the burst alone.
    func testThePanesHoldWhileTheBurstsAreMade() throws {
        let picks = ["CamA/A_1.jpg", "CamA/A_2.jpg", "CamA/A_4.jpg", "CamA/A_5.jpg", "CamB/B_1.jpg", "CamC/C_1.jpg"]
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer, picks: picks)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.next, .compare(4), .next]).last, "A_1 A_2* A_3 A_4")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        waitForPicks(viewer, picks.count)
        spin(1)

        var now = renaming(inTurn, ["CamA/A_1.jpg": "CamA/W1.jpg", "CamB/B_1.jpg": "CamB/W2.jpg", "CamC/C_1.jpg": "CamC/W3.jpg",
                                    "CamA/A_2.jpg": "CamA/W4.jpg", "CamA/A_4.jpg": "CamA/W5.jpg", "CamA/A_5.jpg": "CamA/W6.jpg"])
        var changes = try paneChanges(viewer, landed: { self.places(viewer) == now }, steps: [.next, .previous]) {
            viewer.perform(.batch(.picks, .rename("W{index}")))
        }
        XCTAssertEqual(changes.held, ["A_1 A_2* A_3 A_4", "W1 W4* A_3 W5", "W1 W4 A_3* W5", "W1 W4* A_3 W5"], "renamed")
        XCTAssertEqual(changes.landed, ["W1 W4* A_3 W5"])

        now.insert("CamB/B_9.jpg", at: 2)
        changes = try paneChanges(viewer, landed: { self.places(viewer) == now }) {
            try write("CamB/B_9.jpg", camera: "B", seconds: 0)
            viewer.rescanFolder()
        }
        XCTAssertEqual(changes.held, ["W1 W4* A_3 W5"], "another camera's photo comes in")
        XCTAssertEqual(changes.landed, ["W1 W4* A_3 W5"])

        now.insert("CamA/zee.jpg", at: try XCTUnwrap(now.firstIndex(of: "CamA/W4.jpg")) + 1)
        changes = try paneChanges(viewer, landed: { self.places(viewer) == now }) {
            try write("CamA/zee.jpg", camera: "A", seconds: 2)
            viewer.rescanFolder()
        }
        XCTAssertEqual(changes.held, ["W1 W4* A_3 W5"], "a photo of the burst comes in")
        XCTAssertEqual(changes.landed.last, "W1 W4* zee A_3")

        changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == picks.count },
                                  steps: [.next, .next, .previous]) { viewer.perform(.picksOnly) }
        XCTAssertEqual(changes.held, ["W1 W4* zee A_3", "W1 W4* W5 W6", "W1 W4 W5* W6", "W1 W4 W5 W6*",
                                      "W1 W4 W5* W6"], "the picks")
        XCTAssertEqual(changes.landed, ["W1 W4 W5* W6"])
    }

    /// A clock synced moves another camera's photos along the timeline, and its bursts among the others: the panes stay.
    func testThePanesStayWhileAClockIsSynced() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer)
        burstView(viewer)
        viewer.perform(.next)
        viewer.perform(.syncClock)
        viewer.perform(.nextBurst)
        XCTAssertEqual(panes(viewer, after: [.last, .compare(2)]).last, "B_5* C_0")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        // B's last photo is as late as A's second.
        let synced = (0..<4).map { "CamB/B_\($0).jpg" }
        let changes = try paneChanges(viewer, landed: { Array(self.places(viewer).prefix(4)) == synced }) {
            viewer.perform(.syncClock)
            XCTAssertEqual(self.panes(viewer, after: [.previous, .next]), ["B_4* B_5", "B_4 B_5*"])
        }
        XCTAssertEqual(changes.held.last, "B_4 B_5*")
        XCTAssertEqual(changes.landed, ["B_4 B_5*"])
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .previousBurst]), ["B_5 A_0*", "B_0* B_1"])
    }

    /// A photo that is moved away, alone or right after another, gives way to the pane beside it, and comes back to its
    /// place with the undo; one that goes from another pane, to the one before. All of it the same before the bursts are made
    /// as after.
    func testAPhotoThatLeavesThePanesGivesWayToItsBurst() throws {
        let viewer = try makeViewer(toml: merging + wideGap + "[slots]\nkeep = \"./_keep\"\n")
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.next, .compare(2), .next]).last, "A_1 A_2*")
        spin(1)
        func settled(_ expected: String, line: UInt = #line) {
            for _ in 0..<2 { spin(0.4) { XCTAssertEqual(self.panes(viewer), expected, line: line); return false } }
        }
        XCTAssertEqual(panes(viewer, after: [.move("keep"), .move("keep")]), ["A_1 A_3*", "A_1 A_4*"])
        settled("A_1 A_4*")
        XCTAssertEqual(panes(viewer, after: [.undo, .undo]), ["A_1 A_3*", "A_1 A_2*"])
        settled("A_1 A_2*")
        XCTAssertEqual(panes(viewer, after: [.next, .previous, .move("keep")]), ["A_2 A_3*", "A_2* A_3", "A_1* A_3"], "backwards")
        settled("A_1* A_3")
        XCTAssertEqual(panes(viewer, after: [.undo]), ["A_1 A_2*"], "the panes begin with the first photo they show still")
        settled("A_1 A_2*")
        XCTAssertEqual(panes(viewer, after: [.next, .next, .next, .move("keep")]), ["A_2 A_3*", "A_3 A_4*", "A_4 A_5*", "A_4 B_0*"],
                       "the burst's last")
        settled("A_4 B_0*")

        XCTAssertEqual(panes(viewer, after: [.next, .next]), ["B_0 B_1*", "B_1 B_2*"])
        spin(1)
        let left = inTurn.filter { !["CamA/A_5.jpg", "CamB/B_1.jpg"].contains($0) }
        let changes = try paneChanges(viewer, landed: { self.places(viewer) == left }) {
            try FileManager.default.removeItem(at: url("CamB/B_1.jpg"))
            viewer.rescanFolder()
        }
        XCTAssertEqual(changes.held, ["B_1 B_2*", "B_0 B_2*"], "the other pane's: the one before it, and B_2 stays")
        XCTAssertEqual(changes.landed, ["B_0 B_2*"])

        // The last photo of all: the one before it, though the user browses forwards.
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .nextBurst, .next, .bursts, .last, .bursts]).last, "A_6 shot*")
        spin(1)
        XCTAssertEqual(panes(viewer, after: [.move("keep")]), ["C_5 A_6*"], "the order's last")
        settled("C_5 A_6*")
    }

    /// Every reject moved at once, the photo on screen and the one after it in its burst among them: the next that stays takes
    /// over, or the one before them where no other follows.
    func testRejectsThatLeaveThePanesGiveWayToTheBurst() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        for camera in ["A", "B"] { for k in 0..<6 { try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k) } }
        try pick([])
        openTree(viewer)
        waitFor(viewer, (0..<6).flatMap { k in ["A", "B"].map { "Cam\($0)/\($0)_\(k).jpg" } })
        viewer.perform(.first)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.compare(4), .next, .next, .flag("reject"), .previous, .flag("reject")]).last, "A_0 A_1* A_2 A_3")
        guard FileOperations.isRejected(url("CamA/A_1.jpg")) else { throw XCTSkip("volume does not store Finder tags") }
        spin(1)
        func moveRejects(_ count: Int, _ expected: String, line: UInt = #line) throws {
            let changes = try paneChanges(viewer, line: line, landed: { viewer.pipeline.files.count == count && !viewer.isRunningFileOperation }) {
                viewer.perform(.moveRejects("./_rejects"))
            }
            XCTAssertEqual(changes.held.last, expected, line: line)
            XCTAssertEqual(changes.held.count, 2, "\(changes.held)", line: line)
            XCTAssertEqual(changes.landed, [expected], line: line)
        }
        viewer.perform(.next)
        viewer.perform(.previous)
        viewer.perform(.first)
        viewer.perform(.next)
        try moveRejects(10, "A_0 A_3* A_4 A_5")
        // B's last two, the order's: browsing forwards, to the one before them.
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .last, .flag("reject"), .previous, .flag("reject")]).last, "B_2 B_3 B_4* B_5")
        spin(1)
        viewer.perform(.first)
        for _ in 0..<4 { viewer.perform(.next) }
        try moveRejects(8, "B_0 B_1 B_2 B_3*")
    }

    /// The photo on screen is taken away by another app: the pane beside it takes over, as when the app moves it (the one
    /// before while the user browses backwards; at the burst's end the next burst's first), among the picks alone too, and in
    /// the single view the next of its burst. Never another camera's, which lies in its place in the timeline.
    func testAPhotoAnotherAppTakesGivesWayToItsBurst() throws {
        let picks = ["CamA/A_0.jpg", "CamA/A_1.jpg", "CamA/A_4.jpg", "CamB/B_1.jpg", "CamB/B_2.jpg", "CamC/C_1.jpg", "CamC/C_2.jpg"]
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer, picks: picks)
        waitForPicks(viewer, picks.count)
        burstView(viewer)
        var count = inTurn.count
        func take(_ path: String, _ expected: String, line: UInt = #line) throws {
            XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete }, line: line)
            spin(1)
            let before = panes(viewer)
            count -= 1
            let changes = try paneChanges(viewer, line: line, landed: { viewer.pipeline.files.count == count }) {
                try FileManager.default.removeItem(at: url(path))
                viewer.rescanFolder()
            }
            XCTAssertEqual(changes.held, [before, expected], line: line)
            XCTAssertEqual(changes.landed, [expected], line: line)
        }
        XCTAssertEqual(panes(viewer, after: [.compare(2), .next, .next]).last, "A_1 A_2*")
        try take("CamA/A_2.jpg", "A_1 A_3*")
        XCTAssertEqual(panes(viewer, after: [.next, .next]).last, "A_4 A_5*")
        try take("CamA/A_5.jpg", "A_4 B_0*")
        XCTAssertEqual(panes(viewer, after: [.next, .next, .next, .next, .previous]).last, "B_3* B_4")
        try take("CamB/B_3.jpg", "B_2* B_4")

        XCTAssertEqual(panes(viewer, after: [.previousBurst, .next, .picksOnly]).last, "A_0 A_1*")
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains("Burst 2/3") }, "\(hudParts(viewer))")
        count = picks.count
        try take("CamA/A_1.jpg", "A_0 A_4*")

        XCTAssertEqual(panes(viewer, after: [.compare(2)]), ["off"])
        viewer.perform(.nextBurst)
        XCTAssertEqual(shown(viewer), "CamB/B_1.jpg")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        try FileManager.default.removeItem(at: url("CamB/B_1.jpg"))
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count == count - 1 })
        XCTAssertEqual(shown(viewer), "CamB/B_2.jpg", "the single view")

        // A whole card at once, every photo of the burst with it; then the last one's, on from the photo on screen.
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains("Burst 2/4") }, "\(hudParts(viewer))")
        XCTAssertEqual(panes(viewer, after: [.previous, .compare(2)]).last, "B_0* B_2")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        try FileManager.default.removeItem(at: url("CamB"))
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { !self.places(viewer).contains { $0.hasPrefix("CamB") } }, "\(places(viewer))")
        XCTAssertEqual(shown(viewer), "CamA/A_4.jpg", "backwards: the last of A's burst")
        XCTAssertTrue(spin(20) { self.panes(viewer) == "A_4* C_0" }, panes(viewer))
        XCTAssertEqual(panes(viewer, after: [.nextBurst]).last, "A_4 C_0*")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        try FileManager.default.removeItem(at: url("CamC"))
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { !self.places(viewer).contains { $0.hasPrefix("CamC") } }, "\(places(viewer))")
        XCTAssertEqual(shown(viewer), "CamA/A_6.jpg", "forwards: the first of A's next burst")
        XCTAssertTrue(spin(20) { self.panes(viewer) == "A_4 A_6*" }, panes(viewer))
    }

    /// An undo brings a photo back to the pane it left, the first and the last of a burst too, before the bursts are made
    /// again, also once the user has gone on to another burst: never beside another camera's photo for a moment.
    func testAnUndoneMoveFillsThePanesAtOnce() throws {
        let viewer = try makeViewer(toml: merging + wideGap + "[slots]\nkeep = \"./_keep\"\n")
        try openBursts(viewer)
        burstView(viewer)
        func undoes(_ moved: String, _ back: String, line: UInt = #line) throws {
            XCTAssertEqual(panes(viewer, after: [.move("keep")]), [moved], line: line)
            spin(1)
            XCTAssertEqual(panes(viewer), moved, line: line)
            let changes = try paneChanges(viewer, line: line, landed: { viewer.pipeline.files.count == self.inTurn.count }) {
                viewer.perform(.undo)
            }
            XCTAssertEqual(changes.held, [moved, back], line: line)
            XCTAssertEqual(changes.landed, [back], line: line)
        }
        for (count, first, afterFirst, last, afterLast) in [
            (2, "B_0* B_1", "B_1* B_2", "B_4 B_5*", "B_4 C_0*"),
            (4, "B_0* B_1 B_2 B_3", "B_1* B_2 B_3 B_4", "B_2 B_3 B_4 B_5*", "B_2 B_3 B_4 C_0*"),
        ] {
            viewer.perform(.nextBurst)
            XCTAssertEqual(panes(viewer, after: [.compare(count)]), [first])
            try undoes(afterFirst, first)
            XCTAssertEqual(panes(viewer, after: Array(repeating: .next, count: 5)).last, last)
            try undoes(afterLast, last)
            XCTAssertEqual(panes(viewer, after: [.compare(count), .previousBurst]), ["off", "off"])
        }

        // With the burst view off and on meanwhile.
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .compare(2), .move("keep")]).last, "B_1* B_2")
        spin(1)
        XCTAssertEqual(panes(viewer, after: [.bursts, .bursts]), ["B_1* C_1", "B_1* B_2"])
        XCTAssertEqual(panes(viewer, after: [.undo]), ["B_0* B_1"])
        spin(1)
        XCTAssertEqual(panes(viewer, after: [.previousBurst, .compare(2)]), ["A_0* A_1", "off"])

        // From another burst.
        XCTAssertEqual(panes(viewer, after: [.nextBurst, .compare(2), .move("keep")]).last, "B_1* B_2")
        spin(1)
        XCTAssertEqual(panes(viewer, after: [.previousBurst, .previousBurst, .next, .next]).last, "A_1 A_2*")
        let changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == self.inTurn.count }, steps: [.next, .previous]) {
            viewer.perform(.undo)
        }
        XCTAssertEqual(changes.held.first, "A_1 A_2*")
        XCTAssertTrue(["B_0* B_1", "A_5 B_0*"].contains(changes.held[1]), "\(changes.held)")
        XCTAssertFalse(changes.held.dropFirst().contains { $0.contains("C_") || $0.contains("A_0") }, "\(changes.held)")
        XCTAssertTrue(changes.held.contains { $0.contains("B_1*") }, "\(changes.held)")
        XCTAssertEqual(changes.landed, [changes.held.last])
    }

    /// Among the picks alone an undo takes the pick back from a photo of another pane: it leaves the panes with the set.
    func testAnUndoneFlagLeavesThePanes() throws {
        let picks = ["CamA/A_0.jpg", "CamA/A_1.jpg", "CamA/A_5.jpg", "CamB/B_0.jpg"]
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer, picks: picks)
        waitForPicks(viewer, picks.count)
        for (merged, shown, without) in [(true, "A_1* A_3", "A_1* A_5"), (false, "A_1* A_3", "A_1* A_5")] {
            if merged { burstView(viewer) } else {
                XCTAssertEqual(panes(viewer, after: [.compare(2), .picksOnly]), ["off", "off"])
                var config = AppConfig.default
                config.sort = .captured
                config.mergeFolders = false
                viewer.apply(try applied(config, to: viewer))
                XCTAssertTrue(spin(20) { self.places(viewer).prefix(7) == (0..<7).map { "CamA/A_\($0).jpg" }[...] }, "\(places(viewer))")
                spin(1)
                viewer.perform(.bursts)
                viewer.perform(.first)
            }
            for _ in 0..<3 { viewer.perform(.next) }
            XCTAssertEqual(self.shown(viewer), "CamA/A_3.jpg")
            viewer.perform(.flag("pick"))
            waitForPicks(viewer, picks.count + 1)
            viewer.perform(.picksOnly)
            spin(1)
            viewer.perform(.previous)
            XCTAssertEqual(panes(viewer, after: [.compare(2)]), [shown], "merged \(merged)")
            spin(1)
            viewer.perform(.undo)
            XCTAssertEqual(viewer.pipeline.files.count, picks.count, "merged \(merged)")
            XCTAssertEqual(panes(viewer), without, "merged \(merged)")
            for _ in 0..<2 { spin(0.4) { XCTAssertEqual(self.panes(viewer), without, "merged \(merged)"); return false } }
        }
    }

    /// A photo saved anew by another app keeps its place in the timeline, in its burst and in its pane until its capture time
    /// is read again, on screen and in another pane.
    func testAPhotoSavedAnewKeepsItsPane() throws {
        let decoder = LoggingDecoder()
        defer { decoder.release() }
        let viewer = try makeViewer(toml: merging + wideGap, decoder: decoder)
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.next, .next, .compare(4)]).last, "A_2* A_3 A_4 A_5")
        for (k, name) in [(2, "A_2"), (4, "A_4")] {
            XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
            spin(1)
            // The sweep waits while other work runs: from before the file is there, as it could read it before its decode begins.
            let sweep = DispatchSemaphore(value: 0), begun = DispatchSemaphore(value: 0)
            viewer.pipeline.runWhenIdle(lane: .general) { begun.signal(); sweep.wait() }
            defer { sweep.signal() }
            XCTAssertTrue(spin(20) { begun.wait(timeout: .now()) == .success }, name)
            decoder.hold("\(name).jpg")
            let revision = viewer.pipeline.filesRevision
            var orders: [[String]] = [places(viewer)], shown = [panes(viewer)]
            func look() {
                if orders.last != places(viewer) { orders.append(places(viewer)) }
                if shown.last != panes(viewer) { shown.append(panes(viewer)) }
            }
            try write("CamA/.saving.jpg", camera: "A", seconds: k, width: 660)
            XCTAssertEqual(Darwin.rename(url("CamA/.saving.jpg").path, url("CamA/\(name).jpg").path), 0)
            viewer.rescanFolder()
            XCTAssertTrue(spin(20) { look(); return viewer.pipeline.filesRevision != revision }, name)
            spin(0.7) { look(); return false }
            XCTAssertFalse(viewer.pipeline.isMetadataComplete, "\(name): read already")
            decoder.release()
            sweep.signal()
            XCTAssertTrue(spin(20) { look(); return viewer.pipeline.isMetadataComplete }, name)
            spin(0.7) { look(); return false }
            XCTAssertEqual(orders, [inTurn], name)
            XCTAssertEqual(shown, ["A_2* A_3 A_4 A_5"], name)
        }
    }

    /// Steps past the panes while the bursts are being made, where the photo that comes next is not known: the step waits for
    /// them, then goes to the burst's next, or stays at its end; no step lands on another camera's photo.
    func testAStepWaitsForTheBurstsWhereNothingIsKnown() throws {
        let picks = ["CamA/A_0.jpg", "CamA/A_5.jpg"] + (0..<6).map { "CamB/B_\($0).jpg" }
        let viewer = try makeViewer(toml: merging + wideGap)
        for camera in ["A", "B"] { for k in 0..<6 { try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k) } }
        try pick(picks)
        openTree(viewer)
        let all = (0..<6).flatMap { k in ["A", "B"].map { "Cam\($0)/\($0)_\(k).jpg" } }
        waitFor(viewer, all)
        waitForPicks(viewer, picks.count)
        viewer.perform(.first)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.compare(2)]), ["A_0* A_1"])
        var changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == picks.count }, steps: [.next]) {
            viewer.perform(.picksOnly)
        }
        XCTAssertEqual(changes.held, ["A_0* A_1", "A_0* -"])
        XCTAssertEqual(changes.landed.last, "A_0 A_5*")

        // Back to the pane beside, the last photo of the burst before: it lies later in the timeline.
        XCTAssertEqual(panes(viewer, after: [.nextBurst]), ["A_5 B_0*"])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == picks.count - 1 }, steps: [.previous]) {
            try FileManager.default.removeItem(at: url("CamB/B_3.jpg"))
            viewer.rescanFolder()
        }
        XCTAssertEqual(changes.held, ["A_5 B_0*", "A_5* B_0"])
        XCTAssertEqual(viewer.pipeline.navigation.direction, -1)

        XCTAssertEqual(panes(viewer, after: [.nextBurst, .last]).last, "B_4 B_5*")
        spin(1)
        changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == picks.count - 2 }, steps: [.next]) {
            try FileManager.default.removeItem(at: url("CamA/A_0.jpg"))
            viewer.rescanFolder()
        }
        XCTAssertEqual(changes.held, ["B_4 B_5*"])
        XCTAssertEqual(changes.landed, ["B_4 B_5*"])
        XCTAssertEqual(toastText(viewer), "Last in burst · ⌥→: next burst")
    }

    /// In the burst view the photos decoded are the burst's, as in a folder of one camera (and the first of the next burst,
    /// where a burst key goes): four cameras, two and four panes and the single view, through the burst and back, and while
    /// the bursts are made again. None is decoded for a pane or a step that does not come, and none twice.
    func testOnlyTheBurstIsDecoded() throws {
        let decoder = LoggingDecoder()
        let viewer = try makeViewer(toml: merging + wideGap, decoder: decoder)
        let cameras = ["A", "B", "C", "D"]
        for k in 0..<20 { for camera in cameras { try write(String(format: "Cam%@/%@_%02d.jpg", camera, camera, k), camera: camera, seconds: k) } }
        openTree(viewer)
        let all = (0..<20).flatMap { k in cameras.map { String(format: "Cam%@/%@_%02d.jpg", $0, $0, k) } }
        waitFor(viewer, all)
        viewer.perform(.first)
        burstView(viewer, "Burst 1/20")
        spin(1)
        for count in [0, 2, 4] {
            viewer.perform(.nextBurst)
            if count > 0 { viewer.perform(.compare(count)) }
            spin(0.7)
            let camera = "Cam\(cameras[(all.firstIndex(of: try XCTUnwrap(shown(viewer))) ?? 0) % 4])", from = decoder.decoded.count
            for _ in 0..<12 { viewer.perform(.next); spin(0.12) }
            let landed = viewer.pipeline.files.count + 1
            _ = try paneChanges(viewer, landed: { viewer.pipeline.files.count == landed }) {
                try write("CamA/late_\(count).jpg", camera: "A", seconds: 300 + 60 * count)
                viewer.rescanFolder()
            }
            for _ in 0..<4 { viewer.perform(.previous); spin(0.12) }
            spin(0.5)
            let decoded = decoder.decoded[from...].filter { !$0.contains("late") }
            XCTAssertGreaterThanOrEqual(decoded.count, 8, "\(count) panes: \(decoded)")
            XCTAssertEqual(decoded.filter { !$0.hasPrefix(camera) && !$0.hasSuffix("_00.jpg") }, [], "\(count) panes: decoded for nobody")
            XCTAssertEqual(Set(decoded).count, decoded.count, "\(count) panes: decoded again: \(decoded)")
            if count > 0 { viewer.perform(.compare(count)) }
        }
    }

    /// Among the picks alone a photo un-picked leaves with the next step, which goes to the pane beside.
    func testAnUnpickedPhotoLeavesThePanes() throws {
        let picks = ["CamA/A_0.jpg", "CamA/A_1.jpg", "CamA/A_3.jpg", "CamA/A_5.jpg", "CamB/B_0.jpg", "CamB/B_4.jpg", "CamC/C_2.jpg"]
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer, picks: picks)
        waitForPicks(viewer, picks.count)
        burstView(viewer)
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(20) { self.hudParts(viewer).contains("Burst 1/4") }, "\(hudParts(viewer))")
        XCTAssertEqual(panes(viewer, after: [.compare(2), .next, .flag("none"), .next]),
                       ["A_0* A_1", "A_0 A_1*", "A_0 A_1*", "A_0 A_3*"])
        for _ in 0..<2 { spin(0.4) { XCTAssertEqual(self.panes(viewer), "A_0 A_3*"); return false } }
        XCTAssertEqual(panes(viewer, after: [.last, .nextBurst, .next]), ["A_3 A_5*", "A_5 B_0*", "B_0 B_4*"])
        // Every photo again: B_4 keeps its pane.
        let changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == self.inTurn.count }) {
            viewer.perform(.picksOnly)
        }
        XCTAssertEqual(changes.held, ["B_0 B_4*"])
        XCTAssertEqual(changes.landed.last, "B_3 B_4*")
    }

    /// A filter leaves none of the photos after the one on screen in its panes: they are empty until the bursts say which
    /// come next, and that photo keeps its pane all along.
    func testPanesStayEmptyUntilTheBurstsSayWhatComes() throws {
        let picks = (1...3).map { "CamA/A_\($0).jpg" } + (1...5).map { "CamC/C_\($0).jpg" }
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer, picks: picks)
        waitForPicks(viewer, picks.count)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.next, .next, .next, .compare(4)]).last, "A_3* A_4 A_5 B_0")
        let changes = try paneChanges(viewer, landed: { viewer.pipeline.files.count == picks.count }) { viewer.perform(.picksOnly) }
        XCTAssertEqual(changes.held, ["A_3* A_4 A_5 B_0", "A_3* - - -"])
        XCTAssertEqual(changes.landed.last, "A_3* C_1 C_2 C_3")
    }

    /// A photo that comes in has a pane after the bursts, beside those without a time, until its own is read: a step goes to
    /// it and back. Then it is one of its burst's, and the photo on screen keeps its pane.
    func testAPhotoNotReadYetHasItsPaneAfterTheBursts() throws {
        // The sweep waits while a photo decodes.
        let decoder = LoggingDecoder(holding: ["B_9.jpg"])
        defer { decoder.release() }
        let viewer = try makeViewer(toml: merging + wideGap, decoder: decoder)
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.bursts, .last, .bursts, .compare(4)]).last, "C_4 C_5 A_6 shot*")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(1)
        try write("CamB/B_9.jpg", camera: "B", seconds: 5)
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { self.panes(viewer) == "C_5 A_6 B_9 shot*" }, panes(viewer))
        XCTAssertEqual(panes(viewer, after: [.previous, .previous, .next, .next]),
                       ["C_5 A_6 B_9* shot", "C_5 A_6* B_9 shot", "C_5 A_6 B_9* shot", "C_5 A_6 B_9 shot*"])
        decoder.release()
        XCTAssertTrue(spin(20) { self.panes(viewer) == "C_4 C_5 A_6 shot*" }, panes(viewer))
    }

    /// Bursts made again that leave every pane its photo (more of the timeline read, say) do not end a drag across the panes.
    func testADragGoesOnWhenTheBurstsLand() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.compare(2), .zoomActual]).last, "A_0* A_1")
        let compare = try XCTUnwrap(viewer.comparePanesForTests)
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        XCTAssertTrue(spin(10) { compare.panes.allSatisfy { $0.renderer.image != nil } && viewer.pipeline.isMetadataComplete })
        spin(1)
        viewer.viewer(view, dragBy: .zero, phase: .began)
        viewer.viewer(view, dragBy: CGVector(dx: 20, dy: 10), phase: .changed)
        XCTAssertTrue(compare.renderers.allSatisfy(\.isInteracting))
        let bursts = try XCTUnwrap(viewer.burstsForTests)
        try write("CamB/B_9.jpg", camera: "B", seconds: 5)
        viewer.rescanFolder()
        XCTAssertTrue(spin(20) { viewer.burstsForTests.map { !$0.isSame(as: bursts) && $0.fileCount == self.inTurn.count + 1 } ?? false })
        XCTAssertTrue(compare.renderers.allSatisfy(\.isInteracting), "the drag ended")
        viewer.viewer(view, dragBy: .zero, phase: .ended)
        XCTAssertEqual(panes(viewer), "A_0* A_1")
    }

    /// Folders taken apart while comparing show each folder's photos next to each other, burst view or not; merged again,
    /// the bursts.
    func testThePanesFollowAMergeAndItsEnd() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        try openBursts(viewer)
        burstView(viewer)
        XCTAssertEqual(panes(viewer, after: [.compare(2), .nextBurst]).last, "A_5 B_0*")
        var config = AppConfig.default
        config.sort = .captured
        for (merges, expected) in [(false, "A_6 B_0*"), (true, "A_5 B_0*")] {
            config.mergeFolders = merges
            viewer.apply(try applied(config, to: viewer))
            XCTAssertTrue(spin(20) { self.panes(viewer) == expected }, "merged \(merges): \(panes(viewer))")
        }
    }

    /// Eight cameras: the photos a step brings into the panes are decoded and prepared in the pane that will show them,
    /// though seven others lie between, so the step makes no GPU image; and no farther one of the burst is decoded.
    func testWhatComesIntoThePanesIsReady() throws {
        let viewer = try makeViewer(toml: merging + wideGap)
        let cameras = ["A", "B", "C", "D", "E", "F", "G", "H"]
        for k in 0..<9 { for camera in cameras { try write("Cam\(camera)/\(camera)_\(k).jpg", camera: camera, seconds: k) } }
        openTree(viewer)
        waitFor(viewer, (0..<9).flatMap { k in cameras.map { "Cam\($0)/\($0)_\(k).jpg" } })
        viewer.perform(.first)
        burstView(viewer, "Burst 1/9")
        let pipeline = viewer.pipeline
        func sharp(_ k: Int) -> DecodedImage? {
            pipeline.files.first { $0.name == "A_\(k).jpg" }.flatMap(pipeline.best).flatMap { $0.tier == .preview ? nil : $0 }
        }
        for count in [2, 4] {
            viewer.perform(.first)
            viewer.perform(.compare(count))
            let compare = try XCTUnwrap(viewer.comparePanesForTests)
            XCTAssertTrue(spin(20) { (0..<count + 2).allSatisfy { sharp($0) != nil } }, "\(count) panes: the next two")
            spin(0.5)
            if count == 2 { XCTAssertEqual((0..<9).filter { sharp($0) != nil }, [0, 1, 2, 3], "decoded for nobody") }
            for _ in 1..<count { viewer.perform(.next); spin(0.35) }
            for next in [count, count + 1] {
                XCTAssertTrue(spin(20) { sharp(next).map(compare.panes[0].renderer.isPrepared) ?? false },
                              "\(count) panes: A_\(next) was not prepared")
                let taker = compare.panes[0].renderer, made = taker.preparedStats.made
                viewer.perform(.next)
                XCTAssertTrue(compare.panes[count - 1].renderer === taker)
                XCTAssertEqual(compare.panes[count - 1].file?.name, "A_\(next).jpg")
                XCTAssertTrue(taker.image.map { $0.tier >= .screen } ?? false, "\(count) panes: not sharp at once")
                XCTAssertEqual(taker.preparedStats.made, made, "\(count) panes: the step made a GPU image")
                spin(0.35)
            }
            XCTAssertTrue(spin(20) { sharp(1).map(compare.panes[count - 1].renderer.isPrepared) ?? false }, "\(count) panes: the previous")
            viewer.perform(.compare(count))
        }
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
        func hold(_ name: String) { lock.withLock { _ = held.insert(name) } }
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

    /// Every photo of the set is decoded, and the one on screen is there again. Each is shown for it: a decode a few photos
    /// away that has not begun soon after a step is left until the user comes nearer.
    private func decodeAll(_ viewer: ViewerWindowController, line: UInt = #line) {
        let start = viewer.pipeline.index
        for i in viewer.pipeline.files.indices {
            viewer.perform(.jump(i - viewer.pipeline.index))
            XCTAssertTrue(spin(10) { viewer.pipeline.best(for: viewer.pipeline.files[i])?.tier ?? .preview >= .screen },
                          viewer.pipeline.files[i].name, line: line)
        }
        viewer.perform(.jump(start - viewer.pipeline.index))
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
        decodeAll(viewer)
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
        let viewer = try makeViewer(toml: merging + "[cache]\nmemory_mb = 4096\n", decoder: decoder)
        // Two photos of card A, which no listing of a folder shows, and card B.
        viewer.open([url("CamA/IMG_3.jpg"), url("CamA/IMG_1.jpg"), folder.appendingPathComponent("CamB", isDirectory: true)])
        let merged = ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamA/IMG_3.jpg", "CamB/IMG_3.jpg",
                      "CamB/screenshot.jpg"]
        waitFor(viewer, merged)
        waitForPicks(viewer, 3)
        XCTAssertEqual(shown(viewer), "CamA/IMG_3.jpg")
        decodeAll(viewer)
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
        viewer.pipeline.onCaptureMetadata = { [unowned viewer] in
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
