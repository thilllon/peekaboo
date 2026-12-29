import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[rating] xmp` (#108) on a headless viewer: ratings the camera stored in the photos and those of RAW sidecars count,
/// filter and show like Finder-tag ratings, a Finder tag's rating wins, and a RAW's rating, label and flag go to its
/// sidecar in the background, undo included, without a rescan of the folder. Off, nothing of it happens.
final class XMPRatingTests: ViewerTestCase {
    private static let on = "[rating]\nxmp = true\n"

    private func hudParts(_ viewer: ViewerWindowController) -> [String] {
        let content: HUDContent? = property(hud(viewer), "content")
        return (content?.line ?? "").components(separatedBy: "  ·  ")
    }

    private func picks(_ viewer: ViewerWindowController) -> PickSet { property(viewer, "picks") ?? PickSet() }

    /// A JPEG the camera rated `rating` (IPTC `StarRating`, as ImageIO reports `xmp:Rating`).
    @discardableResult
    private func writePhoto(_ name: String, rating: Int?) -> URL {
        let url = folder.appendingPathComponent(name)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [0.4, 0.5, 0.6, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        var properties: [CFString: Any] = [:]
        if let rating { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCStarRating: rating] }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "cannot write \(name)")
        return url
    }

    private func waitForSweep(_ viewer: ViewerWindowController, files: Int, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == files },
                      "the sweep did not cover the \(files) files", line: line)
        drainMainQueue()
    }

    private func emptyFolder() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func requireTags(_ url: URL) throws {
        try FileOperations().setTags(FileOperations.Tags(names: ["probe"]), of: url)
        guard !FileOperations.tags(of: url).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        try FileOperations().setTags(FileOperations.Tags(), of: url)
    }

    /// The camera's ratings count (`★3+`), filter and show (`★★★★ in file`); a Finder tag's rating replaces one, and
    /// cleared, the camera's shows again.
    func testInCameraRatingsCountFilterAndShowWithTheSetting() throws {
        let viewer = try makeViewer(toml: Self.on)
        let urls = (0..<6).map { writePhoto(String(format: "shot%02d.jpg", $0), rating: [nil, 4, 2, 5, 0, 3][$0]) }
        try requireTags(urls[0])
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 6)
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 3 }, "\(hudParts(viewer))")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 4)
        XCTAssertTrue(hudParts(viewer).contains("★3+ 3"), "\(hudParts(viewer))")

        viewer.perform(.next)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        // A Finder tag's rating wins; cleared, the camera's counts and shows again.
        viewer.perform(.rate(1))
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 2 })
        XCTAssertTrue(spin(5) { !self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        viewer.perform(.rate(0))
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 3 })
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        XCTAssertEqual(try Data(contentsOf: urls[1]).count > 0, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: XMPSidecar.url(for: urls[1]).path), "a JPEG takes no sidecar")

        // The filter keeps them.
        viewer.perform(.filter("rating:3"))
        XCTAssertEqual(viewer.pipeline.files.map(\.name).sorted(), ["shot01.jpg", "shot03.jpg", "shot05.jpg"])
    }

    /// Without the setting the camera's ratings are not counted.
    func testWithoutTheSettingTheFilesOwnRatingsAreLeftOut() throws {
        let viewer = try makeViewer()
        let urls = (0..<4).map { writePhoto(String(format: "shot%02d.jpg", $0), rating: 4) }
        try requireTags(urls[0])
        try Data("<x xmp:Rating=\"5\"/>".utf8).write(to: folder.appendingPathComponent("a.xmp"))
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 4)
        spin(0.2)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0)
        XCTAssertFalse(hudParts(viewer).contains { $0.contains("in file") }, "\(hudParts(viewer))")
    }

    /// Two RAWs (their bytes are no image: a decoder stands for them), the second with Lightroom's sidecar.
    private func writeRAWs() throws -> [URL] {
        let urls = try ["a.nef", "b.nef"].map { name in
            let url = folder.appendingPathComponent(name)
            try Data("RAW".utf8).write(to: url)
            return url
        }
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\" xmlns:crs=\"http://ns.adobe.com/camera-raw-settings/1.0/\" xmp:Rating=\"4\" crs:Exposure2012=\"+0.35\"/></rdf:RDF></x:xmpmeta>".utf8)
            .write(to: XMPSidecar.url(for: urls[1]))
        return urls
    }

    private func sidecar(_ raw: URL) -> CGImageMetadata? {
        guard let data = try? Data(contentsOf: XMPSidecar.url(for: raw)) else { return nil }
        return CGImageMetadataCreateFromXMPData(data as CFData)
    }

    private func value(_ raw: URL, _ path: String) -> String? {
        sidecar(raw).flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, path as CFString) as String? }
    }

    /// A batch that takes the last pick out of the picks-only view says that with the rest of its summary: what failed of it too.
    func testTheSummaryOfABatchKeepsItsFailuresAsTheFilterEnds() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores permissions") }
        let viewer = try makeViewer(toml: Self.on, decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try writeRAWs()
        try requireTags(raws[0])
        try XMPSidecar.write(XMPSidecar.Edit(pick: .some(1)), for: raws[1])
        for raw in raws { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: raw) }
        let locked = XMPSidecar.url(for: raws[1]).path
        XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(locked, 0) }
        openAndWait(viewer, [raws[0]])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false
                && !self.picks(viewer).isReading })
        viewer.perform(.picksOnly)
        var seconds: TimeInterval = 0
        hud(viewer).onToast = { seconds = $1 }
        viewer.perform(.batch(.filtered, .flag("none")))
        XCTAssertTrue(spin(20) { !viewer.isPicksOnly })
        XCTAssertEqual(toastText(viewer), "Flag cleared on 2 picks · 1 failed: Cannot write b.xmp: Operation not permitted · ⌘Z"
                       + " · no picks left")
        XCTAssertEqual(seconds, 6)
        XCTAssertEqual(raws.map(FileOperations.isPicked), [false, false])
    }

    /// A sidecar's rating is read; a RAW's rating, label and flag are written to its sidecar, undo too, and the folder is
    /// not listed again for it.
    func testARAWsSidecarIsReadAndWrittenWithoutARescan() throws {
        let viewer = try makeViewer(toml: Self.on, decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try writeRAWs()
        try requireTags(raws[0])
        openAndWait(viewer, [raws[0]])
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 4) == 1 }, "b's sidecar rating")
        XCTAssertTrue(hudParts(viewer).contains("★3+ 1"), "\(hudParts(viewer))")
        spin(0.3)  // the listing's own events
        let compared = viewer.rescanStats.compared

        viewer.perform(.rate(3))
        viewer.perform(.label("red"))
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(5) { self.value(raws[0], "xmpDM:pick") == "1" }, "the sidecar was not written")
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3")
        XCTAssertEqual(value(raws[0], "xmp:Label"), "Red")
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raws[0], "xmpDM:pick") == nil }, "the undo of the pick")
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3")

        // b: Lightroom's sidecar keeps its develop settings; its rating cleared here is cleared there.
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ XMP") }, "\(hudParts(viewer))")
        viewer.perform(.rate(0))
        XCTAssertTrue(spin(5) { self.value(raws[1], "xmp:Rating") == "0" })
        XCTAssertEqual(value(raws[1], "crs:Exposure2012"), "+0.35")
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 1) == 1 }, "a's 3 alone")
        XCTAssertFalse(hudParts(viewer).contains("★★★★ XMP"), "\(hudParts(viewer))")

        spin(0.4)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "a sidecar write listed the folder again")
        XCTAssertEqual(try String(contentsOf: raws[0], encoding: .utf8), "RAW", "the RAW itself is never written")
        XCTAssertFalse(viewer.isRunningFileOperation)
    }

    /// Marks for every pick (#115) go to the RAWs' sidecars in line with those of the photo on screen, and one undo gives each
    /// what it held. The folder is listed at the end: its RAWs have the new sidecars then. Until it is, none of them is taken
    /// away without its own, though one that has its marks can be marked again. The camera's rating of a JPEG stays known.
    func testMarksForThePicksGoToTheirSidecars() throws {
        let viewer = try makeViewer(toml: Self.on)  // (nothing here is about what the RAWs show)
        let raws = try writeRAWs(), jpeg = writePhoto("c.jpg", rating: 5)
        try requireTags(raws[0])
        for url in raws + [jpeg] { try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: url) }
        openAndWait(viewer, [jpeg])
        viewer.perform(.first)
        waitForSweep(viewer, files: 3)
        XCTAssertTrue(spin(20) { self.picks(viewer).ratedCount(atLeast: 5) == 1 && self.picks(viewer).ratedCount(atLeast: 1) == 2 })
        func settle(line: UInt = #line) {
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests
                    && !self.picks(viewer).isReading }, line: line)
            FileActions.sidecarQueue.sync {}
            waitForSweep(viewer, files: 3, line: line)
        }
        settle()
        // The mark on one photo, whose sidecar waits behind another, then the batch.
        let first = DispatchSemaphore(value: 0), at = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        FileActions.sidecarQueue.async { _ = first.wait(timeout: .now() + 30) }
        viewer.perform(.rate(2))
        FileOperations.beforeTagging = { url in
            guard url.lastPathComponent == "b.nef", !Thread.isMainThread else { return }
            FileOperations.beforeTagging = nil
            at.signal()
            _ = go.wait(timeout: .now() + 30)
        }
        defer { FileOperations.beforeTagging = nil }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rate(3)))
        first.signal()
        XCTAssertTrue(spin(20) { at.wait(timeout: .now()) == .success })
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3", "the last one asked for")
        for action: Action in [.trash, .move("./_out"), .rename("W")] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still setting ★★★ on the picks: wait for it to finish", action.id)
        }
        viewer.perform(.rate(1))
        XCTAssertEqual(toastText(viewer), "★")
        viewer.rescanFolder()
        XCTAssertEqual(property(viewer, "rescanInFlight"), false, "it would list a part of the sidecars")
        go.signal()
        // Nor is one taken away once it has ended, until its new sidecar is listed.
        asSoonAs({ !viewer.isRunningFileOperation }) { [self] in
            XCTAssertEqual(toastText(viewer), "★★★ on 3 picks · ⌘Z")
            for action: Action in [.trash, .move("./_out")] {
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer), "Still reading the folder: try again in a moment", action.id)
            }
        }
        waitForListing(after: "the batch", in: viewer, since: compared)
        settle()
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared, compared + 2, "at most once more, for late folder events")
        XCTAssertEqual(raws.map { value($0, "xmp:Rating") }, ["1", "3"])
        XCTAssertEqual(viewer.pipeline.files.map(\.companions), [["a.xmp"], ["b.xmp"], []])
        XCTAssertFalse(FileManager.default.fileExists(atPath: XMPSidecar.url(for: jpeg).path))
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 3)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 2)

        viewer.perform(.undo)
        settle()
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3")
        viewer.perform(.undo)
        settle()
        XCTAssertEqual(toastText(viewer), "Undo: Tags of 3 photos")
        XCTAssertEqual(raws.map { value($0, "xmp:Rating") }, ["2", "4"])
        XCTAssertEqual(value(raws[1], "crs:Exposure2012"), "+0.35")
        XCTAssertEqual((raws + [jpeg]).map { FileOperations.tags(of: $0).names }, [["Pick", "★★"], ["Pick"], ["Pick"]])
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 5), 1, "the camera's")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 4), 2)
        viewer.perform(.redo)
        settle()
        XCTAssertEqual(raws.map { value($0, "xmp:Rating") }, ["3", "3"])
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 4), 0)

        // A sidecar that cannot be read is named, and stays; its photo has its marks.
        try Data("no xmp".utf8).write(to: XMPSidecar.url(for: raws[1]))
        viewer.perform(.batch(.picks, .label("red")))
        settle()
        XCTAssertEqual(toastText(viewer), "Label Red on 3 picks · 1 failed: Cannot read b.xmp: left as it is · ⌘Z")
        XCTAssertEqual(value(raws[0], "xmp:Label"), "Red")
        XCTAssertEqual(FileOperations.tags(of: raws[1]).names, ["Pick", "★★★", "Red"])
    }

    /// Off: no sidecar is written.
    func testWithoutTheSettingNoSidecarIsWritten() throws {
        let viewer = try makeViewer(decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try writeRAWs()
        try requireTags(raws[0])
        openAndWait(viewer, [raws[0]])
        viewer.perform(.rate(3))
        viewer.perform(.flag("pick"))
        spin(0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: XMPSidecar.url(for: raws[0]).path))
    }

    /// Undo puts back what the sidecar held: Lightroom's rating, label and flag, not what the Finder tags had before.
    func testUndoPutsBackWhatLightroomsSidecarHeld() throws {
        let viewer = try makeViewer(toml: Self.on, decoder: RAWFullTierTests.CameraRAWDecoder())
        let raw = folder.appendingPathComponent("c.nef")
        try Data("RAW".utf8).write(to: raw)
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\" xmp:Rating=\"4\" xmp:Label=\"Red\"/></rdf:RDF></x:xmpmeta>".utf8)
            .write(to: XMPSidecar.url(for: raw))
        try requireTags(raw)
        openAndWait(viewer, [raw])
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ XMP") }, "\(hudParts(viewer))")

        viewer.perform(.rate(2))
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "2" })
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "4" }, "Lightroom's rating is back")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ XMP") }, "\(hudParts(viewer))")
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 4) == 1 })
        viewer.perform(.redo)
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "2" }, "the redo")
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "4" })

        // 0 on a photo whose Finder tags have no rating: the tags do not change, the sidecar does, and undo restores it.
        viewer.perform(.rate(0))
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "0" })
        XCTAssertTrue(spin(5) { !self.hudParts(viewer).contains("★★★★ XMP") }, "\(hudParts(viewer))")
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Rating") == "4" }, "the undo of 0")

        viewer.perform(.label("green"))
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Label") == "Green" })
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raw, "xmp:Label") == "Red" }, "Lightroom's label is back")
        XCTAssertTrue(spin(5) { !viewer.isRunningFileOperation })
    }

    /// A RAW+JPEG pair, shown as its JPEG, writes its RAW's sidecar, which joins the pair's companions at once (no
    /// listing): copying the picks takes it along.
    func testAPairWritesItsRAWsSidecarAndCopyingThePicksTakesIt() throws {
        let selects = root.appendingPathComponent("selects", isDirectory: true)
        let viewer = try makeViewer(toml: Self.on + "[slots]\nselects = \"\(selects.path)\"\n")
        let jpegs = (0..<3).map { i in
            writeImage(folder.appendingPathComponent(String(format: "IMG_%02d.JPG", i)), width: 600, height: 400,
                       gray: CGFloat(i) / 4 + 0.1)
        }
        for i in 0..<3 {
            try Data("raw \(i)".utf8).write(to: folder.appendingPathComponent(String(format: "IMG_%02d.CR3", i)))
        }
        try requireTags(jpegs[0])
        openAndWait(viewer, [jpegs[0]])
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["IMG_00.JPG", "IMG_01.JPG", "IMG_02.JPG"])
        XCTAssertTrue(spin(5) { !self.picks(viewer).isReading })
        spin(0.3)  // the listing's own events
        let compared = viewer.rescanStats.compared

        let raw = folder.appendingPathComponent("IMG_00.CR3")
        viewer.perform(.rate(3))
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(5) { self.value(raw, "xmpDM:pick") == "1" }, "the pair's RAW's sidecar was not written")
        XCTAssertEqual(value(raw, "xmp:Rating"), "3")
        XCTAssertTrue(spin(5) { viewer.pipeline.files[0].companions == ["IMG_00.CR3", "IMG_00.xmp"] },
                      "\(viewer.pipeline.files[0].companions)")
        spin(0.4)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "the sidecar made listed the folder again")

        viewer.perform(.copyPicks("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selects.path).sorted(),
                       ["IMG_00.CR3", "IMG_00.JPG", "IMG_00.xmp"])
    }

    /// Copying the photos a ★3+ filter keeps copies those rated in a sidecar or in the file, as the filter shows them,
    /// and the read it makes keeps their ratings.
    func testCopyingAFilterCopiesThePhotosRatedInASidecarOrInTheFile() throws {
        let selects = root.appendingPathComponent("selects", isDirectory: true)
        // The JPEGs' own decoder: the stand-in's would note no rating for the photo on screen (the RAW cannot open).
        let viewer = try makeViewer(toml: Self.on + "[slots]\nselects = \"\(selects.path)\"\n")
        let rated = writePhoto("a.jpg", rating: 4)
        writePhoto("b.jpg", rating: nil)
        let raw = folder.appendingPathComponent("c.nef")
        try Data("RAW".utf8).write(to: raw)
        try Data("<x xmp:Rating=\"5\"/>".utf8).write(to: XMPSidecar.url(for: raw))
        try requireTags(rated)
        openAndWait(viewer, [rated])
        waitForSweep(viewer, files: 3)
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 2 }, "\(hudParts(viewer))")
        viewer.perform(.filter("rating:3"))
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["a.jpg", "c.nef"])
        viewer.perform(.copyFiltered("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(toastText(viewer), "Copied 2 photos to selects · ⌘Z")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selects.path).sorted(),
                       ["a.jpg", "c.nef", "c.xmp"])
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 3), 2, "the copy's read kept them")
        XCTAssertEqual(picks(viewer).marks(of: raw), CullMarks(fileRating: 5, fromSidecar: true))
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["a.jpg", "c.nef"])
    }

    /// With a filter on, photos rated in the file leave while the folder's tags are read, one alone or a batch: the read's end
    /// has the sweep go over them once more, and no rating of theirs is counted again (#266).
    func testPhotosThatLeaveUnderAFilterLeaveNoRating() throws {
        for (what, action, left) in [("one", Action.move("./_out"), 1), ("a batch", .batch(.picks, .move("./_out")), 2)] {
            try emptyFolder()
            let viewer = try makeViewer(toml: Self.on)
            let urls = (0..<5).map { writePhoto("shot0\($0).jpg", rating: 4) }
            try requireTags(urls[0])
            for url in urls[1...2] { try FileOperations().setTags(FileOperations.Tags(names: ["Pick"]), of: url) }
            openAndWait(viewer, [urls[1]])
            waitForSweep(viewer, files: 5)
            XCTAssertTrue(spin(20) { self.picks(viewer).ratedCount(atLeast: 1) == 5 && self.picks(viewer).count == 2 }, what)
            viewer.perform(.filter("rating:3"))
            XCTAssertEqual(viewer.pipeline.files.count, 5, what)
            let reads = DispatchQueue(label: "folder tag reads")
            reads.suspend()
            viewer.picksReadQueue = reads
            writePhoto("shot09.jpg", rating: nil)
            let isReading = spin(30) { self.picks(viewer).isReading }
            viewer.perform(action)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            reads.resume()
            XCTAssertTrue(isReading, "\(what): the folder's tags were not read again")
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 5 - left, what)
            XCTAssertTrue(spin(20) { !self.picks(viewer).isReading }, what)
            waitForSweep(viewer, files: 6)
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 5 - left, "\(what): counted again after the read")
            viewer.close()
        }
    }

    /// A batch of the sweep's ratings can land after the photos it speaks of left under a filter, one alone or a batch: they
    /// are not counted (#266), and those that come back are.
    func testARatingThatLandsAfterItsPhotoLeftIsNotCounted() throws {
        for (what, action, left) in [("one", Action.move("./_out"), 1), ("a batch", .batch(.picks, .move("./_out")), 2)] {
            try emptyFolder()
            let viewer = try makeViewer(toml: Self.on)
            let urls = (0..<4).map { writePhoto("shot0\($0).jpg", rating: 4) }
            try requireTags(urls[0])
            for url in urls[1...2] { try FileOperations().setTags(FileOperations.Tags(names: ["Pick"]), of: url) }
            openAndWait(viewer, [urls[1]])
            waitForSweep(viewer, files: 4)
            XCTAssertTrue(spin(20) { self.picks(viewer).ratedCount(atLeast: 1) == 4 && self.picks(viewer).count == 2 }, what)
            viewer.perform(.filter("rating:3"))
            // Over photos it knows: one batch, with every rating.
            viewer.pipeline.sweepMetadata(of: viewer.pipeline.files)
            waitForSweep(viewer, files: 4)
            XCTAssertEqual(viewer.pipeline.capturedRatings.count, 4, what)
            viewer.perform(action)
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 4 - left, what)
            viewer.pipeline.onCaptureMetadata?()
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 4 - left, "\(what): counted again")
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { viewer.pipeline.files.count == 4 && self.picks(viewer).ratedCount(atLeast: 1) == 4 },
                          "\(what): \(viewer.pipeline.files.count) photos, \(picks(viewer).ratedCount(atLeast: 1)) rated")
            viewer.close()
        }
    }

    /// Finder takes a photo away, and the sweep's ratings land while the folder's tags are read again: only those of the
    /// photos still there are counted, once the read has ended (#266).
    func testRatingsThatLandDuringAReadCountOnceItEnds() throws {
        let viewer = try makeViewer(toml: Self.on)
        let urls = (0..<4).map { writePhoto("shot0\($0).jpg", rating: 4) }
        try requireTags(urls[0])
        for url in urls { try FileOperations().setTags(FileOperations.Tags(names: ["Pick"]), of: url) }
        let land = viewer.pipeline.onCaptureMetadata
        viewer.pipeline.onCaptureMetadata = nil
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 4)
        XCTAssertTrue(spin(20) { self.picks(viewer).count == 4 })
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0, "on their way")
        // Over photos it knows: one batch, with every rating.
        viewer.pipeline.sweepMetadata(of: viewer.pipeline.files)
        waitForSweep(viewer, files: 4)
        XCTAssertEqual(viewer.pipeline.capturedRatings.count, 4)
        viewer.perform(.filter("picks"))
        XCTAssertEqual(viewer.pipeline.files.count, 4)
        let reads = DispatchQueue(label: "folder tag reads")
        reads.suspend()
        viewer.picksReadQueue = reads
        try FileManager.default.removeItem(at: urls[3])
        let isReading = spin(30) { self.picks(viewer).isReading }
        viewer.pipeline.onCaptureMetadata = land
        land?()
        reads.resume()
        XCTAssertTrue(isReading, "the folder's tags were not read again")
        XCTAssertTrue(spin(20) { !self.picks(viewer).isReading })
        waitForSweep(viewer, files: 3)
        XCTAssertTrue(spin(20) { self.picks(viewer).ratedCount(atLeast: 1) >= 3 })
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 3, "the photo taken away counts")
    }

    /// A RAW is rated and moved away before the viewer hears that its sidecar is written: that counts nothing for it (#266).
    func testASidecarWrittenAfterItsPhotoLeftCountsNothing() throws {
        for filter in [nil, "unrated"] {
            try emptyFolder()
            let viewer = try makeViewer(toml: Self.on, decoder: RAWFullTierTests.CameraRAWDecoder())
            let raws = try writeRAWs()
            try Data("RAW".utf8).write(to: folder.appendingPathComponent("c.nef"))
            try requireTags(raws[0])
            openAndWait(viewer, [raws[0]])
            let what = filter ?? "no filter"
            XCTAssertTrue(spin(20) { self.picks(viewer).ratedCount(atLeast: 1) == 1 && !self.picks(viewer).isReading }, what)
            if let filter { viewer.perform(.filter(filter)) }
            viewer.perform(.rate(3))
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 2, what)
            FileActions.sidecarQueue.sync {}
            XCTAssertEqual(value(raws[0], "xmp:Rating"), "3", what)
            viewer.perform(.move("./_out"))
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 1, what)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, what)
            XCTAssertEqual(viewer.pipeline.files.map(\.name), filter == nil ? ["b.nef", "c.nef"] : ["c.nef"], what)
            XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 1, "\(what): the photo that left counts")
            viewer.close()
        }
    }

    /// A batch larger than the main thread compares itself (a pass's first, after a rescan) is compared off it: the
    /// ratings arrive all the same, and a pass over the same set again changes nothing.
    func testALargeBatchOfRatingsIsTakenAsWell() throws {
        let viewer = try makeViewer(toml: Self.on)
        let template = writePhoto("t.jpg", rating: 4)
        var urls: [URL] = []
        for i in 0..<400 {
            let url = folder.appendingPathComponent(String(format: "p%03d.jpg", i))
            try FileManager.default.copyItem(at: template, to: url)
            urls.append(url)
        }
        try FileManager.default.removeItem(at: template)
        try requireTags(urls[0])
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 400)
        XCTAssertTrue(spin(10) { self.picks(viewer).ratedCount(atLeast: 4) == 400 }, "\(picks(viewer).ratedCount(atLeast: 4))")
        // The setting off and on again: the marks are read anew, without them, and the next pass's first batch (400,
        // compared off the main thread) brings them back.
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        let config = root.appendingPathComponent("config.toml")
        try Data("[rating]\nxmp = false\n".utf8).write(to: config)
        store.load()
        viewer.apply(store.config)
        XCTAssertTrue(spin(10) { self.picks(viewer).ratedCount(atLeast: 1) == 0 && !self.picks(viewer).isReading })
        try Data(Self.on.utf8).write(to: config)
        store.load()
        viewer.apply(store.config)
        XCTAssertTrue(spin(10) { self.picks(viewer).ratedCount(atLeast: 4) == 400 }, "\(picks(viewer).ratedCount(atLeast: 4))")
    }
}
