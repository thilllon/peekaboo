import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// What is looked at while photos arrive in the folder on screen (#131): the photo, its zoom, the marks, the selection and the
/// filter stay as they are, and the set grows around them. When the listings come is `FolderRescanTests`'.
final class ArrivingPhotosTests: ViewerTestCase {
    override func tearDown() {
        super.tearDown()
        FolderScanner.order = .name
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    /// A photo comes in under its name, taken `minutes` after three.
    private func arrive(_ names: String..., at minutes: Int? = nil) {
        for name in names {
            let coming = root.appendingPathComponent("coming")
            let time = minutes.map { [kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:%02d:00", $0)] }
            writeImage(coming, width: 1200, height: 800, gray: 0.3, properties: time.map { [kCGImagePropertyExifDictionary: $0] })
            XCTAssertNoThrow(try FileManager.default.moveItem(at: coming, to: folder.appendingPathComponent(name)))
        }
    }

    private func waitFor(_ count: Int, in viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == count && !viewer.isListingAgainForTests }, "\(names(viewer))", line: line)
        drainMainQueue(line: line)
    }

    /// Zoomed into the third of ten photos, three picked, one of them selected in the grid: others come before it and after it, in
    /// the folder and then in the picks-only view, which takes none of them.
    func testWhatIsLookedAtStays() throws {
        let urls = writeSequence(10)
        for i in [1, 2, 7] { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: urls[i]) }
        guard FileOperations.isPicked(urls[1]) else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[2]])
        XCTAssertTrue(spin(30) { self.hudLine(viewer).contains("Picks 3") }, hudLine(viewer))
        viewer.perform(.zoomSet(4))
        viewer.perform(.pan(.right))
        viewer.pipeline.selection.toggle(1)
        viewer.pipeline.selection.toggle(2)
        spin(0.5)
        let view = renderer(viewer), center: SIMD2<Double> = try XCTUnwrap(property(view, "center"))
        let shown = viewer.displayedFile, steps: UInt64 = try XCTUnwrap(property(viewer, "steps"))
        func selected() -> [String] {
            var photos: [String] = []
            viewer.pipeline.selection.forEach { photos.append(viewer.pipeline.files[$0].name) }
            return photos
        }
        func check(_ position: String, selected names: [String], line: UInt = #line) {
            XCTAssertEqual(viewer.displayedFile, shown, line: line)
            XCTAssertEqual(viewer.pipeline.currentFile, shown, line: line)
            XCTAssertTrue(hudLine(viewer).contains(position), hudLine(viewer), line: line)
            XCTAssertTrue(hudLine(viewer).contains("Picks 3"), hudLine(viewer), line: line)
            XCTAssertEqual(view.effectiveScale, 4, line: line)
            XCTAssertEqual(property(view, "center"), center, line: line)
            XCTAssertEqual(selected(), names, line: line)
            XCTAssertEqual(property(viewer, "steps"), steps, "a step nobody made", line: line)
        }
        check("3/10", selected: ["img01.jpg", "img02.jpg"])
        arrive("a.jpg", "img02b.jpg", "z.jpg")
        waitFor(13, in: viewer)
        check("4/13", selected: ["img01.jpg", "img02.jpg"])
        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["img01.jpg", "img02.jpg", "img07.jpg"])
        let compared = viewer.rescanStats.changed
        arrive("b.jpg", "y.jpg")
        XCTAssertTrue(spin(30) { viewer.rescanStats.changed > compared && !viewer.isListingAgainForTests })
        drainMainQueue()
        XCTAssertEqual(names(viewer), ["img01.jpg", "img02.jpg", "img07.jpg"])
        XCTAssertTrue(viewer.isPicksOnly)
        XCTAssertEqual(view.effectiveScale, 4)
        viewer.perform(.picksOnly)
        waitFor(15, in: viewer)
        check("5/15", selected: ["img01.jpg", "img02.jpg"])
        // All of them, in the grid, are those there are, not those that come.
        viewer.run([.grid])
        defer { viewer.grid?.window?.close() }
        viewer.run([.selectAll])
        let all = names(viewer)
        arrive("c.jpg")
        waitFor(16, in: viewer)
        check("6/16", selected: all)
    }

    /// The last photo of the set is not the last any more: the one that came is decoded ahead, and the next step goes to it, also
    /// where it went to the first one until then.
    func testTheLastPhotoIsNotTheLastAnyMore() throws {
        for wrap in [false, true] {
            let urls = writeSequence(8, prefix: wrap ? "zw" : "w")
            let viewer = try makeViewer(toml: "[general]\nwrap = \(wrap)\n")
            openAndWait(viewer, [urls[7]])
            let count = viewer.pipeline.files.count
            if !wrap {
                viewer.perform(.next)
                XCTAssertEqual(toastText(viewer), "Last image")
            }
            arrive(wrap ? "zz.jpg" : "z.jpg")
            waitFor(count + 1, in: viewer)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, urls[7].lastPathComponent)
            let new = try XCTUnwrap(viewer.pipeline.files.last)
            XCTAssertTrue(spin(30) { viewer.pipeline.cachedTiers(for: new).contains(.screen) }, "it is not decoded ahead")
            viewer.perform(.next)
            XCTAssertEqual(viewer.displayedFile, new)
            XCTAssertEqual(viewer.shownTierForTests, .screen)
            viewer.window?.close()
        }
    }

    /// Another app writes a photo under its name from the start, and a listing comes while it is at it: once it is through, its
    /// capture time and its picture are those of the whole photo, though nothing else happens in the folder. In a folder, and in
    /// the second one of a set.
    func testAPhotoListedHalfwayComesRight() throws {
        writeSequence(3, width: 120, height: 80)
        let other = root.appendingPathComponent("a", isDirectory: true), whole = root.appendingPathComponent("whole.jpg")
        writeSequence(2, in: other, width: 120, height: 80)
        writeImage(whole, width: 1200, height: 800, gray: 0.3,
                   properties: [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:06:13 15:07:00"]])
        let data = try Data(contentsOf: whole)
        for (name, opened, count) in [("y.jpg", [folder!], 4), ("z.jpg", [other, folder!], 7)] {
            let viewer = try makeViewer(), url = folder.appendingPathComponent(name)
            openAndWait(viewer, opened, file: "img00.jpg")
            waitFor(count - 1, in: viewer)
            var config = viewer.pipeline.config
            config.tuning.settleMs = 6_000  // (a busy Mac may take seconds to list it)
            viewer.pipeline.updateConfig(config)
            viewer.rescanPace = RescanPace(interval: 0.1)
            viewer.perform(.grid)
            let grid = try XCTUnwrap(viewer.grid)
            defer { viewer.window?.close() }  // (the grid's window with it)
            try data.prefix(150).write(to: url)
            waitFor(count, in: viewer)
            XCTAssertTrue(spin(30) { viewer.pipeline.isMetadataComplete })
            XCTAssertNil(viewer.pipeline.captureIndex.metadata(of: viewer.pipeline.files[count - 1])?.time, name)
            let end = try FileHandle(forWritingTo: url)
            try end.seekToEnd()
            try end.write(contentsOf: data.dropFirst(150))
            try end.close()
            XCTAssertTrue(spin(30) {
                let file = viewer.pipeline.files[count - 1]
                return viewer.pipeline.captureIndex.metadata(of: file)?.time != nil && grid.tiles.loader.picture(of: file) != nil
            }, "\(name) stays the part of a photo that was listed")
            XCTAssertEqual(viewer.pipeline.files[count - 1].byteSize, Int64(data.count))
        }
    }

    /// The second look belongs to the folder that is open: another one opened meanwhile is not listed for it.
    func testTheSecondLookEndsWithTheFolder() throws {
        writeSequence(3, width: 120, height: 80)
        let viewer = try makeViewer(), next = root.appendingPathComponent("next", isDirectory: true)
        writeSequence(2, in: next, width: 120, height: 80)
        openAndWait(viewer, [folder], file: "img00.jpg")
        waitFor(3, in: viewer)
        viewer.rescanPace = RescanPace(interval: 0.01)
        let coming = writeImage(root.appendingPathComponent("coming.jpg"), width: 120, height: 80, gray: 0.3)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1.5)], ofItemAtPath: coming.path)
        try FileManager.default.moveItem(at: coming, to: folder.appendingPathComponent("y.jpg"))
        waitFor(4, in: viewer)
        let looksAt: Set<String>? = property(viewer, "foldersToLookAt")
        XCTAssertEqual(looksAt, [folder.path])
        openAndWait(viewer, [next], file: "img00.jpg")
        waitFor(2, in: viewer)
        let compared = viewer.rescanStats.compared
        spin(viewer.pipeline.config.tuning.settleMs / 1000 + 0.5)
        XCTAssertEqual(viewer.rescanStats.compared, compared)
    }

    /// A program writes its picture anew for as long as it runs: the looks at it grow apart. In a folder, and in the second one
    /// of a set.
    func testAPictureThatIsWrittenForEverIsLookedAtLess() throws {
        let urls = writeSequence(3, width: 120, height: 80), other = root.appendingPathComponent("a", isDirectory: true)
        writeSequence(2, in: other, width: 120, height: 80)
        for opened in [[folder!], [other, folder!]] {
            let viewer = try makeViewer()
            defer { viewer.window?.close() }
            openAndWait(viewer, opened, file: "img00.jpg")
            waitFor(opened.count == 1 ? 3 : 5, in: viewer)
            var config = viewer.pipeline.config
            config.tuning.settleMs = 20
            viewer.pipeline.updateConfig(config)
            viewer.rescanPace = RescanPace(interval: 0.001)
            var listed = -1, turns = 0
            XCTAssertTrue(spin(30) {
                // (A second ahead: a busy Mac may list it late. Later still, and nobody looks any more: it begins again.)
                let ahead: [FileAttributeKey: Any] = [.modificationDate: Date().addingTimeInterval(1)]
                try? FileManager.default.setAttributes(ahead, ofItemAtPath: urls[2].path)
                turns = viewer.rescanStats.compared == listed ? turns + 1 : 0
                if listed < 0 || turns == 1_000 {
                    viewer.folderChanged(Array(opened.indices))
                    turns = 0
                }
                listed = viewer.rescanStats.compared
                return viewer.rescanPace.untilNextLook(settle: 1) >= 4
            }, "\(opened.count): all looks are as far apart")
        }
    }

    /// The tags of a folder on a server take longer to read than the next photos to come: a read goes on to its end, and one for
    /// the photos that came meanwhile follows.
    func testTheTagsAreReadToTheEnd() throws {
        let urls = writeSequence(4), held = DispatchQueue(label: "arriving-photos-tests.tags")
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: urls[3])
        guard FileOperations.isPicked(urls[3]) else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer()
        held.suspend()
        var isHeld = true
        defer { if isHeld { held.resume() } }
        viewer.picksReadQueue = held
        openAndWait(viewer, [urls[0]])
        drainMainQueue()
        let generation: Int? = property(viewer, "picksReadGeneration")
        for i in 1...3 {
            arrive("new\(i).jpg")
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.Tags()), to: folder.appendingPathComponent("new\(i).jpg"))
            waitFor(4 + i, in: viewer)
        }
        XCTAssertEqual(property(viewer, "picksReadGeneration"), generation, "each listing begins the read anew")
        held.resume()
        isHeld = false
        XCTAssertTrue(spin(30) { self.hudLine(viewer).contains("Picks 4") }, hudLine(viewer))
        XCTAssertEqual(property(viewer, "picksReadGeneration"), generation.map { $0 + 1 }, "one read more, for all that came")
    }

    /// Two cards, the RAWs on one and the JPEGs on the other: the RAW on screen is marked before its JPEG is there. Then the two are
    /// one photo, the same one on screen, and it has the mark.
    func testARAWWhoseJPEGComesLater() throws {
        writeSequence(2)
        let raw = folder.appendingPathComponent("a.CR3")
        try Data("raw".utf8).write(to: raw)
        let viewer = try makeViewer()
        viewer.open([folder])
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "a.CR3" && viewer.pipeline.files.count == 3 })
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(30) { FileOperations.isPicked(raw) || self.toastText(viewer)?.contains("Cannot") == true })
        guard FileOperations.isPicked(raw) else { throw XCTSkip("volume does not store Finder tags") }
        XCTAssertTrue(spin(30) { self.hudLine(viewer).contains("Picks 1") }, hudLine(viewer))
        arrive("a.JPG")
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "a.JPG" }, "\(names(viewer))")
        XCTAssertEqual(names(viewer), ["a.JPG", "img00.jpg", "img01.jpg"])
        XCTAssertTrue(spin(30) { FileOperations.isPicked(self.folder.appendingPathComponent("a.JPG")) }, "the mark is lost")
        XCTAssertTrue(spin(30) { self.hudLine(viewer).contains("Picks 1") }, hudLine(viewer))
        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["a.JPG"])
        viewer.perform(.picksOnly)
        // It is rejected, which the JPEG says. Its JPEG goes and is written anew: the RAW alone has what it had, and gives it to no
        // other JPEG.
        let jpeg = folder.appendingPathComponent("a.JPG")
        viewer.perform(.flag("reject"))
        XCTAssertTrue(spin(30) { FileOperations.isRejected(jpeg) && !viewer.isRunningFileOperation })
        try FileManager.default.removeItem(at: jpeg)
        XCTAssertTrue(spin(30) { self.names(viewer).first == "a.CR3" && self.hudLine(viewer).contains("Picks 1") }, hudLine(viewer))
        arrive("a.JPG")
        XCTAssertTrue(spin(30) { self.names(viewer).first == "a.JPG" && !self.hudLine(viewer).contains("Picks 1") }, hudLine(viewer))
        XCTAssertEqual(FileOperations.tags(of: jpeg).names, [], "a mark that was replaced comes back")
    }

    /// Show Photos of an import brings the viewer back as a click on the Dock icon does, also one that was closed with its image
    /// list open: the list makes its pictures again.
    func testShowPhotosBringsAClosedViewerBack() throws {
        writeSequence(8, width: 90, height: 60)
        let viewer = try makeViewer()
        openAndWait(viewer, [folder], file: "img00.jpg")
        viewer.perform(.next)
        viewer.perform(.imageList)
        func panel() -> ImageListPanel? { property(viewer, "imageList") }
        XCTAssertTrue(spin(30) { panel()?.thumbnails.isPaused == false && viewer.displayedFile?.name == "img01.jpg" })
        viewer.window?.close()
        XCTAssertEqual(panel()?.thumbnails.isPaused, true)
        viewer.open(imported: [folder])
        XCTAssertEqual(viewer.window?.isVisible, true)
        XCTAssertEqual(panel()?.thumbnails.isPaused, false, "the list's pictures stay paused")
        XCTAssertEqual(viewer.displayedFile?.name, "img01.jpg")
    }

    /// To is browsed itself, as a tree that lists the days: on a photo of the import, Show Photos leaves it as it is, also when the
    /// tree has not listed the next day yet. On another photo it opens the import's folder, and so it does past the tree's bounds.
    func testShowPhotosInATree() throws {
        let days = ["old", "2026-12-26", "2026-12-27"].map { folder.appendingPathComponent($0, isDirectory: true) }
        writeSequence(3, in: days[0], prefix: "old", width: 90, height: 60)
        writeSequence(4, in: days[1], prefix: "new", width: 1200, height: 800)
        let viewer = try makeViewer()
        func open(_ name: String) {
            viewer.open([folder])
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 7 && !viewer.isListingTree && !viewer.isListingPendingForTests })
            viewer.perform(.jump(names(viewer).firstIndex(of: name)! - viewer.pipeline.index))
            XCTAssertTrue(spin(30) { viewer.displayedFile?.name == name })
        }
        open("new02.jpg")
        viewer.perform(.zoomSet(4))
        viewer.rescanPace = RescanPace(interval: 2)
        viewer.quietTime = 1e6  // nothing that comes is listed
        try FileManager.default.createDirectory(at: days[2], withIntermediateDirectories: true)
        for folders in [[days[1]], Array(days[1...])] {
            viewer.open(imported: folders)
            drainMainQueue()
            XCTAssertEqual(names(viewer).count, 7, "\(folders.count): opened anew")
            XCTAssertFalse(viewer.isListingPendingForTests)
            XCTAssertEqual(viewer.displayedFile?.name, "new02.jpg")
            XCTAssertEqual(renderer(viewer).effectiveScale, 4)
        }
        viewer.quietTime = 0.5
        open("old01.jpg")
        viewer.open(imported: [days[1]])
        XCTAssertTrue(spin(30) { self.names(viewer).count == 4 && viewer.displayedFile?.name == "new00.jpg" }, "\(names(viewer))")
        writeSequence(1, in: days[2], prefix: "next", width: 90, height: 60)
        viewer.treeBounds.images = 4
        viewer.open([folder])
        XCTAssertTrue(spin(30) { viewer.treeStats.capped && self.names(viewer).count == 4 && !viewer.isListingPendingForTests })
        viewer.perform(.jump(1))
        XCTAssertTrue(spin(30) { viewer.displayedFile?.name == "new01.jpg" })
        viewer.open(imported: Array(days[1...]))
        XCTAssertTrue(spin(30) { self.names(viewer).last == "next00.jpg" && viewer.displayedFile?.name == "new01.jpg" }, "\(names(viewer))")
    }

    /// In the order they were taken: a photo of the second card, taken earlier, goes where it belongs once its time is known, and
    /// the photo on screen stays. While photos keep coming the set is not sorted for each of them.
    func testInCaptureOrder() throws {
        for (i, name) in ["b0.jpg", "b1.jpg", "b2.jpg"].enumerated() { arrive(name, at: 10 + i) }
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        openAndWait(viewer, [folder.appendingPathComponent("b1.jpg")])
        // (The order it opens with settles: `CaptureOrderTests`.)
        XCTAssertTrue(spin(30) { viewer.pipeline.isMetadataComplete && FolderScanner.captures != nil && !viewer.isListingAgainForTests })
        spin(0.5)
        var now = Trace.now() + 3_600_000_000_000
        viewer.paceClock = { now }
        viewer.rescanPace = RescanPace(interval: 2)
        arrive("z.jpg", at: 5)
        XCTAssertTrue(spin(30) { self.names(viewer) == ["z.jpg", "b0.jpg", "b1.jpg", "b2.jpg"] }, "\(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b1.jpg")
        let compared = viewer.rescanStats.compared
        for i in 0..<8 {
            arrive("c\(i).jpg", at: 20 - i)
            spin(0.2)
        }
        // (Each of the first listings at once may be followed by one that puts its photo in place.)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared, compared + 2 * RescanPace.atOnce)
        for _ in 0..<4 {
            now += 7_000_000_000
            viewer.listChanges()
            spin(0.5)
        }
        let order = ["z.jpg", "b0.jpg", "b1.jpg", "b2.jpg"] + (0..<8).reversed().map { "c\($0).jpg" }
        XCTAssertTrue(spin(30) { self.names(viewer) == order }, "\(names(viewer))")
        XCTAssertEqual(viewer.displayedFile?.name, "b1.jpg")
    }
}
