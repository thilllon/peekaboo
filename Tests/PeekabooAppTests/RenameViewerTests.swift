import AppKit
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// What is said until the listing after a rename is there.
private let waits = "Still reading the folder: try again in a moment"

/// Renaming on a headless viewer (#125): the photo on screen in the rename sheet (a test answers it; none is shown), or
/// the picks with one template, in the background, with their RAW and sidecars (#107). Never over another file; one undo
/// puts every name back; the photo on screen stays on screen under its new name with what is decoded of it, the picks
/// stay picks, and the folder is listed once at the end.
final class RenameViewerTests: ViewerTestCase {
    override func tearDown() {
        FileOperations.beforeRenaming = nil
        FileOperations.afterRenaming = nil
        FileOperations.beforeTagging = nil
        FileOperations.afterCopyingForMove = nil
        FileOperations.movesByCopying = false
        super.tearDown()
        FolderScanner.order = .name
        FolderScanner.captures = nil
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    /// The photos listed, each with its companions: `A.JPG + A.CR3 + A.xmp`.
    private func pairs(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { ([$0.name] + $0.companions).joined(separator: " + ") }
    }

    /// `stem.JPG` with `stem.CR3`, a stand-in, and `stem.xmp`. Returns the JPEG.
    @discardableResult
    private func writePair(_ stem: String) throws -> URL {
        try Data("RAW".utf8).write(to: folder.appendingPathComponent(stem + ".CR3"))
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8).write(to: folder.appendingPathComponent(stem + ".xmp"))
        return writeImage(folder.appendingPathComponent(stem + ".JPG"), width: 600, height: 400, gray: 0.4)
    }

    private func listing(_ directory: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (directory ?? folder).path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Until the file operations have ended and the listing after them has been compared.
    private func settle(_ viewer: ViewerWindowController, since compared: Int, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "the rename did not end", line: line)
        XCTAssertTrue(spin(30) { viewer.rescanStats.compared > compared }, "no listing after it", line: line)
    }

    /// The pixels on screen now, once a sharp tier has landed.
    private func sharpPixels(_ viewer: ViewerWindowController, line: UInt = #line) -> PixelBuffer? {
        var best: DecodedImage?
        let sharp = spin(10) {
            best = viewer.pipeline.currentFile.flatMap(viewer.pipeline.best(for:))
            return best.map { $0.tier != .preview } ?? false
        }
        XCTAssertTrue(sharp, "the photo on screen did not get sharp", line: line)
        return best?.pixels
    }

    /// The photo on screen still has `pixels`, or a full tier decoded since on top of them (a pause decodes one).
    private func shows(_ viewer: ViewerWindowController, _ pixels: PixelBuffer) -> Bool {
        guard let best = viewer.pipeline.currentFile.flatMap(viewer.pipeline.best(for:)) else { return false }
        return best.pixels === pixels || best.tier == .full
    }

    /// Flag `urls` Pick, as the actions do; skips the test where the volume stores no tags.
    private func pick(_ urls: [URL]) throws {
        for url in urls { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    private func waitForTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }
        XCTAssertTrue(read, "the folder's tags were not read", line: line)
    }

    /// F2 asks in a sheet prefilled with the name without its extension; the photo is renamed (extension kept) and stays
    /// on screen at its place under its new name with the pixels it had (nothing decoded again). ⌘Z puts the name back,
    /// the photo still on screen; a cancelled sheet renames nothing.
    func testRenamingThePhotoOnScreenKeepsItOnScreenAndUndoes() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5)
        openAndWait(viewer, [urls[2]])
        let pixels = try XCTUnwrap(sharpPixels(viewer))
        var asked: [FileActions.RenameQuestion] = []
        viewer.answerRename = { asked.append($0); return nil }
        viewer.perform(.rename(nil))
        XCTAssertEqual(asked.map(\.text), ["img02"])
        XCTAssertEqual(asked.first?.title, "Rename “img02.jpg”")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent), "cancelled: nothing renamed")

        var compared = viewer.rescanStats.compared
        viewer.answerRename = { _ in "zz Wedding" }
        viewer.perform(.rename(nil))
        settle(viewer, since: compared)
        XCTAssertEqual(toastText(viewer), "Renamed to zz Wedding.jpg · ⌘Z")
        XCTAssertEqual(listing(), ["img00.jpg", "img01.jpg", "img03.jpg", "img04.jpg", "zz Wedding.jpg"])
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img03.jpg", "img04.jpg", "zz Wedding.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "zz Wedding.jpg", "the photo stays on screen")
        XCTAssertTrue(shows(viewer, pixels), "nothing decoded again")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)

        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        settle(viewer, since: compared)
        XCTAssertEqual(toastText(viewer), "Undo: Rename to zz Wedding.jpg")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertTrue(shows(viewer, pixels), "nothing decoded again")

        // A name another file has renames nothing.
        viewer.perform(.rename("img03"))
        XCTAssertTrue(spin(10) { toastText(viewer) == "Cannot rename img02.jpg: img03.jpg is taken" }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
    }

    /// `shift+f2` renames every pick with one template, in the browsing set's order, each with its RAW and sidecar (#107),
    /// in the picks-only view: the picks stay picks under their new names, the photo on screen stays, and one ⌘Z puts
    /// every name back. The folder is listed once for the whole batch.
    func testRenamingThePicksTakesTheirCompanionsAndUndoesInOneStep() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        for i in [1, 3] { try Data("raw \(i)".utf8).write(to: folder.appendingPathComponent(String(format: "img%02d.CR3", i))) }
        try Data("<x:xmpmeta/>".utf8).write(to: folder.appendingPathComponent("img03.xmp"))
        try pick([urls[1], urls[3], urls[4]])
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.picksOnly)
        XCTAssertEqual(names(viewer), ["img01.jpg", "img03.jpg", "img04.jpg"])
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        let pixels = try XCTUnwrap(sharpPixels(viewer))

        var asked: FileActions.RenameQuestion?
        viewer.answerRename = { asked = $0; return "Day1-{index:2}" }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename(nil)))
        XCTAssertEqual(asked?.title, "Rename 3 Picks")
        XCTAssertEqual(asked?.text, "{date}_{index:3}")
        settle(viewer, since: compared)
        XCTAssertEqual(toastText(viewer), "Renamed 3 picks · ⌘Z")
        XCTAssertEqual(listing(), ["Day1-01.CR3", "Day1-01.jpg", "Day1-02.CR3", "Day1-02.jpg", "Day1-02.xmp", "Day1-03.jpg",
                                   "img00.jpg", "img02.jpg", "img05.jpg"])
        XCTAssertEqual(names(viewer), ["Day1-01.jpg", "Day1-02.jpg", "Day1-03.jpg"], "still the picks-only view")
        XCTAssertEqual(viewer.pipeline.files.map(\.companions), [["Day1-01.CR3"], ["Day1-02.CR3", "Day1-02.xmp"], []])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "Day1-02.jpg")
        XCTAssertTrue(shows(viewer, pixels), "nothing decoded again")
        spin(0.5)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 2, "the renames listed the folder each")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        XCTAssertTrue(FileOperations.isPicked(folder.appendingPathComponent("Day1-03.jpg")))

        let undone = viewer.rescanStats.compared
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo: renaming 3 photos back…")
        settle(viewer, since: undone)
        XCTAssertEqual(toastText(viewer), "Undo: Rename 3 photos")
        XCTAssertEqual(listing(), ["img00.jpg", "img01.CR3", "img01.jpg", "img02.jpg", "img03.CR3", "img03.jpg", "img03.xmp",
                                   "img04.jpg", "img05.jpg"])
        XCTAssertEqual(names(viewer), ["img01.jpg", "img03.jpg", "img04.jpg"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
    }

    /// A template that would give two picks one name, or a name another file has, renames nothing at all and says why.
    func testACollidingTemplateRenamesNothing() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        try pick([urls[0], urls[2]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("same")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg and img02.jpg would both be named same · {index} numbers them")
        viewer.perform(.batch(.picks, .rename("img{index:2}")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg: img01.jpg is taken")
        // Another shot's RAW would become the photo's: its stem is taken too.
        try Data("raw".utf8).write(to: folder.appendingPathComponent("other.CR3"))
        XCTAssertTrue(spin(10) { self.names(viewer).contains("other.CR3") })
        viewer.perform(.rename("other"))
        XCTAssertTrue(spin(10) { toastText(viewer) == "Cannot rename img00.jpg: the name other is taken by other.CR3" }, toastText(viewer) ?? "")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("other.CR3"))
        XCTAssertTrue(spin(10) { !self.names(viewer).contains("other.CR3") })
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        spin(0.2)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 4)
    }

    /// Decodes nothing but `first` and the previews of the photos other than `second` until `release`, then what it is asked
    /// for, and counts what is no longer there.
    private final class HeldDecoder: ImageDecoder, @unchecked Sendable {
        private let lock = NSCondition()
        private var held = true
        private var missing = 0
        private var screens: [String] = []
        private let isHeld: (_ name: String, _ tier: Tier) -> Bool
        private let decoder = ImageIODecoder()

        init(first: String, second: String) { isHeld = { $0 != first && ($1 != .preview || $0 == second) } }
        /// Or decodes everything but `name` until then.
        init(holding name: String) { isHeld = { held, _ in held == name } }

        var missed: Int { lock.withLock { missing } }
        /// The names whose screen tier it was asked for.
        var screenDecodes: [String] { lock.withLock { screens } }
        func release() { lock.withLock { held = false; lock.broadcast() } }

        func probe(_ url: URL) throws -> ImageInfo { try decoder.probe(url) }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            lock.lock()
            let name = url.lastPathComponent
            while held, isHeld(name, tier) { lock.wait() }
            if !FileManager.default.fileExists(atPath: url.path) { missing += 1 }
            if tier == .screen { screens.append(name) }
            lock.unlock()
            return try decoder.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
        }
    }

    /// A photo whose decode finds nothing, as a batch has renamed it and the listing at its end has not come yet, is
    /// decoded under its new name, whether it had a preview or no pixels at all, and says nothing of an error.
    func testAPhotoDecodedBetweenItsRenameAndTheListingIsDecodedAgain() throws {
        let decoder = HeldDecoder(first: "img00.jpg", second: "img01.jpg")
        let viewer = try makeViewer(decoder: decoder)
        // Every preview is the decoder's, however slow this machine, and all are swept, however little memory it has.
        var config = viewer.pipeline.config
        config.tuning.cheapPreviewMs = .infinity
        config.previewBudget = 256 << 20
        viewer.pipeline.updateConfig(config)
        let urls = writeSequence(6)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        defer { decoder.release() }
        waitForTags(viewer)
        XCTAssertTrue(spin(10) { viewer.pipeline.best(for: viewer.pipeline.files[2]) != nil }, "no preview")
        let hold = RenameHold(before: "img05.jpg")
        defer { hold.release() }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index:2}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.next)
        decoder.release()
        XCTAssertTrue(spin(20) { decoder.missed >= 2 && self.hudMessage(viewer) != nil }, "nothing was decoded meanwhile")
        hold.release()
        idle(viewer)
        settle(viewer, since: compared)
        let expected = (1...6).map { String(format: "W%02d.jpg", $0) }
        XCTAssertEqual(names(viewer), expected)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, expected[1])
        for _ in 0..<5 {
            _ = sharpPixels(viewer)
            XCTAssertNil(hudMessage(viewer))
            viewer.perform(.next)
        }
    }

    /// Photos opened as files (#91) are no folder's listing: renamed, they stay in the set at their places, on screen
    /// with their pixels, and the actions that follow find them; undone too.
    func testPhotosOpenedAsFilesStayInTheSetUnderTheirNewNames() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        try pick([urls[1], urls[3]])
        openAndWait(viewer, [urls[3], urls[1]])
        waitForTags(viewer)
        let pixels = try XCTUnwrap(sharpPixels(viewer))
        XCTAssertEqual(names(viewer), ["img03.jpg", "img01.jpg"])
        viewer.perform(.rename("renamed"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["renamed.jpg", "img01.jpg"] }, "\(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "renamed.jpg")
        XCTAssertTrue(shows(viewer, pixels), "nothing decoded again")
        viewer.perform(.batch(.picks, .rename("z{index}")))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["z1.jpg", "z2.jpg"] }, "\(names(viewer))")
        XCTAssertTrue(shows(viewer, pixels), "nothing decoded again")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        viewer.perform(.flag("none"))
        XCTAssertEqual(toastText(viewer), "Flag cleared")
        viewer.perform(.undo)
        for expected in [["renamed.jpg", "img01.jpg"], ["img03.jpg", "img01.jpg"]] {
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { self.names(viewer) == expected }, "\(names(viewer))")
        }
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        // In the Trash they leave it.
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        viewer.perform(.rename("again"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["again.jpg", "img01.jpg"] })
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        viewer.perform(.trash)
        XCTAssertEqual(names(viewer), ["img01.jpg"])
    }

    /// A listing of the folder under way as a photo is renamed is of the names before: it is made again, and the photo on
    /// screen keeps its pixels.
    func testARenameWhileTheFolderIsListedKeepsThePixels() throws {
        let decoder = HeldDecoder(first: "img00.jpg", second: "img01.jpg")
        decoder.release()
        let viewer = try makeViewer(decoder: decoder)
        let urls = writeSequence(3)
        for i in 0..<1500 { try Data().write(to: folder.appendingPathComponent("x\(i).png")) }
        openAndWait(viewer, [urls[0]])
        _ = sharpPixels(viewer)
        for round in 0..<6 {
            try Data().write(to: folder.appendingPathComponent("y\(round).png"))
            viewer.rescanFolder()
            viewer.perform(.rename("a\(round)"))
            XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "a\(round).jpg" }, "round \(round)")
            XCTAssertNotNil(viewer.pipeline.best(for: viewer.pipeline.currentFile!), "no pixels in round \(round)")
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        }
        XCTAssertEqual(decoder.screenDecodes.filter { $0.hasPrefix("a") }, [], "decoded again")
    }

    /// `[general] sort = "captured"`: a renamed photo keeps its place in the listing that shows it, without another read
    /// of its metadata, and back.
    func testARenamedPhotoKeepsItsPlaceInCaptureOrder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        let urls = (0..<6).map { i -> URL in
            let url = folder.appendingPathComponent("\(["a", "b", "c", "d", "e", "f"][i]).jpg")
            let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.fill(CGRect(x: i * 20, y: 0, width: 300, height: 200))
            let time = [kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:%02d:00", 30 - i)]
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyExifDictionary: time] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return url
        }
        openAndWait(viewer, [urls[4]])
        XCTAssertTrue(spin(20) { self.names(viewer) == ["f.jpg", "e.jpg", "d.jpg", "c.jpg", "b.jpg", "a.jpg"] }, "\(names(viewer))")
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && viewer.pipeline.isMetadataComplete })
        spin(0.3)
        viewer.perform(.syncClock)
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Clock reference: ") == true, toastText(viewer) ?? "-")
        var shown: [[String]] = []
        func watch(until expected: [String], line: UInt = #line) {
            let done = spin(20) {
                if shown.last != self.names(viewer) { shown.append(self.names(viewer)) }
                return shown.last == expected && !viewer.isRunningFileOperation
            }
            XCTAssertTrue(done, "\(shown)", line: line)
            spin(0.5) { if shown.last != self.names(viewer) { shown.append(self.names(viewer)) }; return false }
        }
        shown = [names(viewer)]
        viewer.perform(.rename("zed"))
        watch(until: ["f.jpg", "zed.jpg", "d.jpg", "c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(shown.count, 2, "the photo jumped: \(shown)")
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        XCTAssertEqual(viewer.pipeline.metadataPass.read, 0, "its metadata was read again")
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "Clock reference cleared", "the reference is still that photo")
        viewer.perform(.undo)
        watch(until: ["f.jpg", "e.jpg", "d.jpg", "c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(shown.count, 3, "the photo jumped: \(shown)")
    }

    /// An uncompressed TIFF of one gray, taken at 03:04:0`second`: all of one size and date.
    @discardableResult
    private func writeTwin(_ name: String, gray: CGFloat, second: Int = 0) throws -> URL {
        let context = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let url = folder.appendingPathComponent(name)
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:0\(second)"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        return url
    }

    private func isLight(_ image: DecodedImage?) -> Bool? {
        (image?.pixels.baseAddress.assumingMemoryBound(to: UInt8.self)).map { $0[1] > 128 }
    }

    /// Two photos of one size and date (a burst of uncompressed RAWs on a card), told apart by their files alone: what is
    /// decoded, read and remembered of each stays its own when one gets the name the other had, and when both go back before
    /// one listing.
    func testPhotosOfOneSizeAndDateStayApartWhenOneGetsTheOthersName() throws {
        let viewer = try makeViewer()
        try writeTwin("A.tif", gray: 0.2, second: 5)
        try writeTwin("B.tif", gray: 0.8, second: 9)
        /// The photos listed: light or not on screen, and the second they were taken.
        func photos() -> [String] {
            viewer.pipeline.files.indices.map { i in
                viewer.perform(.jump(i - viewer.pipeline.index))
                XCTAssertNotNil(sharpPixels(viewer))
                XCTAssertTrue(spin(10) { self.renderer(viewer).image.map { $0.tier >= .screen } ?? false })
                let file = viewer.pipeline.files[i]
                // Not known for a moment when the sweep reads the file again: what it knows is this file's all the same.
                spin(10) { viewer.pipeline.captureIndex.metadata(of: file)?.time != nil }
                let time = viewer.pipeline.captureIndex.metadata(of: file)?.time?.local
                return "\(file.name) \(isLight(renderer(viewer).image) == true ? "light" : "dark") \(time.map { Int($0) % 60 } ?? -1)"
            }
        }
        // The light one alone has an AF point.
        let light = FileOperations.imageFile(at: folder.appendingPathComponent("B.tif")).fileID
        viewer.readAFPoint = {
            FileOperations.imageFile(at: $0).fileID == light ? CGRect(x: 0.1, y: 0.1, width: 0.02, height: 0.02) : nil
        }
        // And a face.
        viewer.detectFaces = { image in
            image.pixels.baseAddress.assumingMemoryBound(to: UInt8.self)[1] > 128 ? [CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1)] : []
        }
        openAndWait(viewer, [folder.appendingPathComponent("A.tif")])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        XCTAssertEqual(photos(), ["A.tif dark 5", "B.tif light 9"])
        viewer.perform(.first)
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { self.toastText(viewer) == "No AF point recorded" }, toastText(viewer) ?? "-")
        viewer.perform(.zoomFace)
        XCTAssertTrue(spin(10) { self.toastText(viewer) == "No faces found" }, toastText(viewer) ?? "-")
        let thumbnail = ThumbnailLoader.Key(viewer.pipeline.files[0])

        viewer.perform(.rename("X"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["B.tif", "X.tif"] && !viewer.isRunningFileOperation })
        viewer.perform(.first)
        viewer.perform(.rename("A"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.tif", "X.tif"] && !viewer.isRunningFileOperation })
        XCTAssertEqual(photos(), ["A.tif light 9", "X.tif dark 5"])
        XCTAssertNotEqual(ThumbnailLoader.Key(viewer.pipeline.files[0]), thumbnail, "the list shows the other one's")
        viewer.perform(.first)
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("AF point") == true }, toastText(viewer) ?? "-")
        viewer.perform(.zoomFace)
        XCTAssertTrue(spin(10) { ["Face", "1 face, the whole photo in view"].contains(self.toastText(viewer)) }, toastText(viewer) ?? "-")

        for undone in [["B.tif", "X.tif"], ["A.tif", "B.tif"]] {
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.names(viewer) == undone }, "\(names(viewer))")
        }
        XCTAssertEqual(photos(), ["A.tif dark 5", "B.tif light 9"])
    }

    /// Three undos swap the names of two photos of one size and date while the first of them is still on screen, as the photo
    /// stepped to has no pixels yet. Back at that name, the screen shows the photo that has it now, and a move takes the
    /// photo on screen.
    func testAStepBackToANameThatAnotherPhotoGotShowsThatPhoto() throws {
        let decoder = HeldDecoder(holding: "C.tif")
        let viewer = try makeViewer(decoder: decoder)
        defer { decoder.release() }
        withoutQuickLook(viewer)  // it has no picture of C.tif either, however long it is waited for
        try writeTwin("A.tif", gray: 0.2)
        let light = FileOperations.imageFile(at: try writeTwin("B.tif", gray: 0.8)).fileID
        try writeTwin("C.tif", gray: 0.5)
        openAndWait(viewer, [folder.appendingPathComponent("A.tif")])
        for (name, new) in [("A.tif", "X"), ("B.tif", "A"), ("X.tif", "B")] { rename(viewer, name, as: new) }
        show(viewer, "A.tif")
        XCTAssertTrue(spin(10) { self.isLight(self.renderer(viewer).image) == true })
        show(viewer, "C.tif")
        for _ in 0..<3 {
            viewer.perform(.undo)
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && FileActions.renamesInFlight.isEmpty }, "no listing")
        }
        XCTAssertEqual(viewer.pipeline.files.first { $0.fileID == light }?.name, "B.tif")
        XCTAssertEqual(isLight(renderer(viewer).image), true, "C.tif has pixels: the photo before it left the screen")
        show(viewer, "A.tif")
        XCTAssertTrue(spin(10) { self.isLight(self.renderer(viewer).image) == false }, "A.tif shows the photo that is B.tif now")
        let out = root.appendingPathComponent("out", isDirectory: true)
        viewer.perform(.move(out.path))
        XCTAssertTrue(spin(10) { self.names(viewer) == ["B.tif", "C.tif"] && !viewer.isRunningFileOperation }, "\(names(viewer))")
        XCTAssertEqual(listing(out), ["A.tif"])
        XCTAssertNotEqual(FileOperations.imageFile(at: out.appendingPathComponent("A.tif")).fileID, light)
    }

    /// Another app swaps the names of two photos of one size and date: one listing tells, and the screen shows the photo that
    /// has the name now.
    func testNamesThatAnotherAppSwapsShowThePhotosTheyHaveNow() throws {
        let viewer = try makeViewer()
        let a = try writeTwin("A.tif", gray: 0.2), b = try writeTwin("B.tif", gray: 0.8)
        openAndWait(viewer, [a])
        XCTAssertTrue(spin(10) { self.isLight(self.renderer(viewer).image) == false && self.names(viewer) == ["A.tif", "B.tif"] })
        let swapped = Array(viewer.pipeline.files.map(\.fileID).reversed())
        let x = root.appendingPathComponent("x.tif")
        for (from, to) in [(a, x), (b, a), (x, b)] { XCTAssertEqual(Darwin.rename(from.path, to.path), 0) }
        XCTAssertTrue(spin(10) { self.isLight(self.renderer(viewer).image) == true }, "A.tif shows the photo that is B.tif now")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.tif")
        // A listing made between two of the renames has one of the photos.
        XCTAssertTrue(spin(10) { viewer.pipeline.files.map(\.fileID) == swapped }, "\(names(viewer))")
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { self.isLight(self.renderer(viewer).image) == false })
    }

    // MARK: Marks and sidecars

    private func makeRAWViewer(_ names: [String]) throws -> (ViewerWindowController, [URL]) {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n", decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try names.map { name in
            let url = folder.appendingPathComponent(name)
            try Data("RAW".utf8).write(to: url)
            return url
        }
        try pick(raws)
        openAndWait(viewer, [raws[0]])
        waitForTags(viewer)
        return (viewer, raws)
    }

    private func idle(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, "still busy", line: line)
    }

    /// A rating set right before the rename makes its sidecar first, which goes along; the sidecar made or written over
    /// since the rename goes back with its undo.
    func testARAWKeepsItsSidecarThroughRatingsAndRenames() throws {
        let (viewer, _) = try makeRAWViewer(["a.nef", "b.nef"])
        viewer.perform(.rate(2))
        viewer.perform(.rename("W0"))
        idle(viewer)
        XCTAssertEqual(listing(), ["W0.nef", "W0.xmp", "b.nef"])
        XCTAssertEqual(XMPSidecar.rating(for: folder.appendingPathComponent("W0.nef")), 2)
        XCTAssertEqual(toastText(viewer), "Renamed to W0.nef with a.xmp · ⌘Z")
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.companions == ["W0.xmp"] })
        // Rated again and undone (the sidecar is written over twice), then the rename undone.
        viewer.perform(.rate(5))
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(XMPSidecar.rating(for: folder.appendingPathComponent("W0.nef")), 2)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Rename to W0.nef")
        XCTAssertEqual(listing(), ["a.nef", "a.xmp", "b.nef"])
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.companions == ["a.xmp"] })

        // Its first sidecar made since the rename.
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b.nef")
        viewer.perform(.rename("V"))
        idle(viewer)
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "V.nef" })
        viewer.perform(.rate(3))
        viewer.perform(.undo)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(), ["a.nef", "a.xmp", "b.nef", "b.xmp"])
    }

    /// Marks set while a batch renames the photos, on one it has not come to and on one it has been past: they reach the
    /// file and its sidecar, the picks stay picks, and undone they are undone, before the batch.
    func testMarksSetWhileABatchRunsReachTheFilesAndUndoFirst() throws {
        let (viewer, raws) = try makeRAWViewer(["a.nef", "b.nef", "c.nef"])
        let hold = RenameHold(before: "b.nef")
        defer { hold.release() }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        XCTAssertEqual(listing(), ["W1.nef", "b.nef", "c.nef"])
        viewer.perform(.rate(1))  // a, which is W1 now
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile, ImageFile(url: raws[2], name: "c.nef", byteSize: 0, modified: 0, fileID: 0))
        viewer.perform(.rate(3))
        viewer.perform(.previous)
        viewer.perform(.previous)
        spin(0.3)  // the tags read for the photos shown
        hold.release()
        settle(viewer, since: compared)
        idle(viewer)
        let renamed = (1...3).map { folder.appendingPathComponent("W\($0).nef") }
        XCTAssertEqual(listing(), ["W1.nef", "W1.xmp", "W2.nef", "W3.nef", "W3.xmp"])
        XCTAssertEqual(XMPSidecar.rating(for: renamed[0]), 1)
        XCTAssertEqual(XMPSidecar.rating(for: renamed[2]), 3)
        let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
        XCTAssertEqual(picks.count, 3, "a mark was lost, or stayed with an old name")
        XCTAssertEqual(picks.ratedCount(atLeast: 1), 2)

        viewer.perform(.undo)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(renamed.map { FileOperations.tags(of: $0).names }, [["Pick"], ["Pick"], ["Pick"]])
        XCTAssertEqual(XMPSidecar.rating(for: renamed[2]), 0)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(), ["a.nef", "a.xmp", "b.nef", "c.nef", "c.xmp"])
        XCTAssertTrue(raws.allSatisfy(FileOperations.isPicked))
    }

    // MARK: Before the listing, and between a rename and the listing after it

    /// Before the folder is listed the photo's RAW and sidecar are not known: F2 says so and neither asks nor renames. The
    /// sheet's answer takes along what is listed by then: a RAW that came while it was up.
    func testNoRAWIsLeftBehindForWantOfAListing() throws {
        let viewer = try makeViewer()
        let jpeg = try writePair("A")
        viewer.answerRename = { _ in XCTFail("asked before the folder is listed"); return "W" }
        viewer.open([jpeg])
        XCTAssertTrue(viewer.isListingPendingForTests)
        for action in [Action.rename("W"), .rename(nil)] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still reading the folder: try again in a moment")
        }
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && !viewer.isRunningFileOperation })
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp"])

        writeImage(folder.appendingPathComponent("B.JPG"), width: 600, height: 400, gray: 0.6)
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG"] })
        viewer.perform(.next)
        viewer.answerRename = { [unowned self, unowned viewer] _ in
            try? Data("RAW".utf8).write(to: folder.appendingPathComponent("B.CR3"))
            XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.companions == ["B.CR3"] }, "the RAW is not listed")
            return "W"
        }
        viewer.perform(.rename(nil))
        idle(viewer)
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp", "W.CR3", "W.JPG"])
        XCTAssertEqual(toastText(viewer), "Renamed to W.JPG with B.CR3 · ⌘Z")
    }

    /// One rename after another: a second one, or a batch, would check names that the first is about to give, and be undone
    /// before it. Nor does a batch go past the photo, whose files are where neither name says.
    func testARenameWaitsForTheLastOne() throws {
        let viewer = try makeViewer()
        try pick([try writePair("A"), try writePair("B")])
        let before = listing()
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        waitForTags(viewer)
        let hold = RenameHold(before: "A.CR3")
        defer { hold.release() }
        viewer.perform(.rename("W2"))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.next)
        let out = root.appendingPathComponent("out").path
        for action in [Action.rename("V"), .batch(.picks, .rename("W{index}")), .copyPicks(out), .batch(.picks, .move(out))] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish", action.id)
        }
        hold.release()
        idle(viewer)
        XCTAssertEqual(listing(), ["B.CR3", "B.JPG", "B.xmp", "W2.CR3", "W2.JPG", "W2.xmp"])
        XCTAssertTrue(spin(20) { self.names(viewer) == ["B.JPG", "W2.JPG"] })
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(), before)
    }

    /// The folder is opened again while a rename runs, and the listing of that open, made before the last file got its name,
    /// lands after the rename has ended: the folder is listed once more. Another folder opened instead is not held up by the
    /// names of the one before.
    func testAFolderOpenedWhileARenameRunsShowsTheNewNames() throws {
        let viewer = try makeViewer(resumeStore: ResumeMemory().store())
        openAndWait(viewer, [try writePair("A")])
        /// Renames the photo and opens it again before its RAW follows. Signal the semaphore for the listing of that open.
        func openAgainWhileRenaming(_ stem: String, to new: String) -> DispatchSemaphore {
            let hold = RenameHold(before: stem + ".CR3")
            defer { hold.release() }
            viewer.perform(.rename(new))
            XCTAssertTrue(spin(20) { hold.isReached })
            let listed = DispatchSemaphore(value: 0), land = DispatchSemaphore(value: 0)
            viewer.volumeIdentifier = .init { _ in  // asked for once the folder is listed
                listed.signal()
                _ = land.wait(timeout: .now() + 30)
                return nil
            }
            viewer.open([folder.appendingPathComponent(new + ".JPG")])
            XCTAssertTrue(spin(20) { listed.wait(timeout: .now()) == .success })
            viewer.volumeIdentifier = .init { _ in nil }
            return land
        }
        let land = openAgainWhileRenaming("A", to: "W")
        idle(viewer)
        XCTAssertEqual(listing(), ["W.CR3", "W.JPG", "W.xmp"])
        spin(0.3)  // the folder's watcher reports the last of them, and finds the listing under way
        land.signal()
        XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
        XCTAssertTrue(spin(20) { self.pairs(viewer) == ["W.JPG + W.CR3 + W.xmp"] }, "\(pairs(viewer))")

        let never = openAgainWhileRenaming("W", to: "V")
        idle(viewer)
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        openAndWait(viewer, [writeImage(other.appendingPathComponent("c.jpg"), width: 600, height: 400, gray: 0.6)])
        viewer.perform(.rename("X"))
        idle(viewer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent("X.jpg").path), toastText(viewer) ?? "")
        never.signal()
    }

    /// Once a photo is renamed, and before the listing that shows it, it is still listed by the name it had: a mark set
    /// then reaches the file and its sidecar (written after that listing here), and is undone before the rename. What takes
    /// many photos waits for that listing.
    func testAMarkSetBeforeTheListingAfterARenameReachesTheFile() throws {
        for i in 0..<1500 { try Data().write(to: folder.appendingPathComponent("x\(i).png")) }  // a listing that takes a while
        let (viewer, _) = try makeRAWViewer(["a.nef"])
        viewer.perform(.rename("W"))
        idle(viewer)
        guard viewer.pipeline.currentFile?.name == "a.nef" else { throw XCTSkip("the folder was listed at once") }
        let write = DispatchSemaphore(value: 0)
        FileActions.sidecarQueue.async { _ = write.wait(timeout: .now() + 30) }
        defer { write.signal() }
        viewer.perform(.rate(4))
        viewer.showSharePicker = { _, _, _ in XCTFail("shared by the old names") }
        for action in [Action.batch(.picks, .rename("V{index}")), .sharePicks, .copyPicks("./copies"), .moveRejects("./rejects")] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still reading the folder: try again in a moment", "\(action)")
        }
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "W.nef" }, "not listed again")
        write.signal()
        idle(viewer)
        let renamed = folder.appendingPathComponent("W.nef")
        XCTAssertEqual(FileOperations.tags(of: renamed).names, ["Pick", "★★★★"])
        XCTAssertEqual(XMPSidecar.rating(for: renamed), 4)
        let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
        XCTAssertEqual([picks.count, picks.ratedCount(atLeast: 4)], [1, 1], "the viewer lost the mark, or the pick")
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.companions == ["W.xmp"] })
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(FileOperations.tags(of: renamed).names, ["Pick"])
        XCTAssertEqual(XMPSidecar.rating(for: renamed), 0)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing().filter { !$0.hasSuffix(".png") }, ["a.nef", "a.xmp"])
    }

    /// The folder's tag read finds a photo that a rename (here its undo) is taking elsewhere: a pick is never none for it.
    func testThePicksStayWhileOneIsRenamed() throws {
        let viewer = try makeViewer()
        try pick([try writePair("A"), try writePair("B")])
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        waitForTags(viewer)
        let reads = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = reads
        reads.suspend()
        viewer.perform(.rename("V"))
        let listed = spin(20) { self.names(viewer) == ["B.JPG", "V.JPG"] }
        let hold = RenameHold(before: "V.CR3")
        defer { hold.release() }
        viewer.perform(.undo)
        let undoing = spin(20) { hold.isReached }
        reads.resume()
        XCTAssertTrue(listed && undoing)
        XCTAssertTrue(spin(20) {
            let read: [ImageFile]? = self.property(viewer, "picksListing")
            return read?.last?.name == "V.JPG"
        }, "the tags were not read")
        let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
        XCTAssertEqual(picks.count, 2)
        hold.release()
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG"] })
    }

    // MARK: What takes a photo while it has another name

    /// `file.trash`, `file.delete`, `file.move` and `file.copy` of the photo on screen say `toast` each and leave every file
    /// where it is.
    private func assertNothingTakes(_ viewer: ViewerWindowController, _ toast: String, _ why: String, line: UInt = #line) {
        let before = listing()
        let out = root.appendingPathComponent("out", isDirectory: true)
        for action in [Action.trash, .delete, .move(out.path), .copy(out.path)] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), toast, "\(why): \(action.id)", line: line)
        }
        XCTAssertEqual(listing(), before, why, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), why, line: line)
    }

    private func withoutQuickLook(_ viewer: ViewerWindowController) {
        var config = viewer.pipeline.config
        config.quickLookSweep = false
        viewer.pipeline.updateConfig(config)
    }

    /// `steps`, each as the one before it ends, then `check` as the last one ends: all of it before the listing after them.
    private func beforeTheListing(_ viewer: ViewerWindowController, _ steps: [Action], line: UInt = #line, _ check: @escaping () -> Void) {
        let compared = viewer.rescanStats.compared
        var left = steps[...], done = false
        viewer.onFileOperationsEnded = { [unowned viewer] in
            // One that needs no background has ended at once.
            while !viewer.isRunningFileOperation, let next = left.popFirst() { viewer.perform(next) }
            guard !done, !viewer.isRunningFileOperation else { return }
            done = true
            check()
        }
        viewer.perform(left.removeFirst())
        XCTAssertTrue(spin(20) { done }, "\(steps.map(\.id)) did not end", line: line)
        viewer.onFileOperationsEnded = nil
        settle(viewer, since: compared, line: line)
        XCTAssertTrue(spin(10) { !viewer.isRunningFileOperation && self.names(viewer).sorted() == self.listing().filter { $0.lowercased().hasSuffix("jpg") } },
                      "\(names(viewer))", line: line)
    }

    /// Two photos in turn had the name A, the dark one, which went to the Trash, and the light one. Undone in one go, before a
    /// listing, the dark one would be back under the name that the light one, on screen, is still listed by: what takes a
    /// photo, and what undoes and redoes, waits for the listing after a rename, in a folder and of photos opened as files. A
    /// mark reaches the photo on screen.
    func testWhatChangesFilesWaitsForTheListingAfterARename() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        for asFiles in [false, true] {
            for name in listing() { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            let urls = [("B", 0.8), ("C", 0.5), ("X", 0.2)].map { stem, gray in
                writeImage(folder.appendingPathComponent(stem + ".JPG"), width: 600, height: 400, gray: gray)
            }
            let light = FileOperations.imageFile(at: urls[0]).fileID, dark = FileOperations.imageFile(at: urls[2]).fileID
            /// `step`, then `next` as it ends: it does not run then, and nothing takes a photo. The set is on disk's then.
            func waitsAfter(_ step: Action, _ next: Action, _ names: [String], _ line: UInt = #line, _ more: @escaping () -> Void = {}) {
                beforeTheListing(viewer, [step, next], line: line) {
                    XCTAssertEqual(self.toastText(viewer), next == .undo ? "Undo waits for the last rename"
                                   : next == .redo ? "Redo waits for the last rename" : waits, line: line)
                    XCTAssertEqual(self.listing(), names, line: line)
                    self.assertNothingTakes(viewer, waits, "\(step.id), as files \(asFiles)", line: line)
                    more()
                    viewer.perform(.exec("true"))  // what waits goes: each step is looked at alone
                }
            }
            func onScreen(_ id: UInt64, _ name: String, _ line: UInt = #line) {
                XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
                XCTAssertEqual(viewer.pipeline.currentFile?.fileID, id, line: line)
            }
            openAndWait(viewer, asFiles ? urls : [urls[0]])
            waitForTags(viewer)
            viewer.perform(.last)
            waitsAfter(.rename("A"), .undo, ["A.JPG", "B.JPG", "C.JPG"])
            onScreen(dark, "A.JPG")
            viewer.perform(.trash)
            viewer.perform(.jump((viewer.pipeline.files.firstIndex { $0.name == "B.JPG" } ?? 0) - viewer.pipeline.index))
            waitsAfter(.rename("A"), .undo, ["A.JPG", "C.JPG"])
            onScreen(light, "A.JPG")

            waitsAfter(.undo, .undo, ["B.JPG", "C.JPG"])
            onScreen(light, "B.JPG")
            viewer.perform(.undo)
            onScreen(dark, "A.JPG")
            waitsAfter(.undo, .redo, ["B.JPG", "C.JPG", "X.JPG"])
            onScreen(dark, "X.JPG")
            waitsAfter(.redo, .redo, ["A.JPG", "B.JPG", "C.JPG"])
            onScreen(dark, "A.JPG")
            viewer.perform(.redo)
            XCTAssertEqual(names(viewer).sorted(), ["B.JPG", "C.JPG"])
            viewer.perform(.jump((viewer.pipeline.files.firstIndex { $0.name == "B.JPG" } ?? 0) - viewer.pipeline.index))
            waitsAfter(.redo, .trash, ["A.JPG", "C.JPG"]) { viewer.perform(.rate(5)) }
            onScreen(light, "A.JPG")
            XCTAssertEqual(FileOperations.tags(of: folder.appendingPathComponent("A.JPG")).names, ["★★★★★"])
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Moved to Trash · ⌘Z")
            XCTAssertEqual(names(viewer), ["C.JPG"])
        }
    }

    /// Another app deleted the photo on screen, and a rename gave its name to another one before the folder was listed, also in
    /// another letter case, which the volume does not tell apart. A photo that the rename did not touch does not wait.
    func testNothingTakesThePhotoThatGotTheNameOfOneThatIsGone() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        viewer.showSharePicker = { _, _, _ in XCTFail("shared another photo") }
        viewer.answerPrint = { operation, pages in
            XCTFail("printed another photo")
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        for new in ["A", "a"] {
            for name in listing() { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            for stem in ["A", "B", "X"] { try write(stem, 0.4, in: folder) }
            if new == "a", !FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.JPG").path) { return }
            openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
            let onDisk = ["A", "B", "X"].map { FileOperations.imageFile(at: folder.appendingPathComponent($0 + ".JPG")).fileID }
            XCTAssertTrue(spin(20) { viewer.pipeline.files.map(\.fileID) == onDisk })
            viewer.perform(.last)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("A.JPG"))
            beforeTheListing(viewer, [.rename(new), .first]) {
                XCTAssertEqual(self.names(viewer), ["A.JPG", "B.JPG", "X.JPG"])
                // The pipeline, which looks at files again on its own time, leaves the name to the one that is gone.
                XCTAssertEqual(viewer.pipeline.files.map { viewer.pipeline.isGone?($0) }, [true, false, false], new)
                self.assertNothingTakes(viewer, "A.JPG is no longer there", "the one that is gone, for \(new)")
                for action in [Action.rate(5), .label("red"), .flag("pick"), .share, .print, .openWith("/System/Applications/Preview.app"),
                               .exec("touch '\(self.root.path)/ran'"), .copyPath] {
                    viewer.perform(action)
                    XCTAssertEqual(self.toastText(viewer), "A.JPG is no longer there", "\(action.id) for \(new)")
                }
                XCTAssertNil(viewer.viewer(view, dragOutFileAt: CGPoint(x: view.bounds.midX, y: view.bounds.midY)))
                viewer.perform(.next)
                viewer.perform(.trash)
                XCTAssertEqual(self.toastText(viewer), "Moved to Trash · ⌘Z")
            }
            XCTAssertEqual(FileOperations.tags(of: folder.appendingPathComponent(new + ".JPG")).names, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ran").path))
        }
    }

    /// Gone to before the listing, such a photo without pixels says that it is no longer there: the photo shown before does
    /// not stay under its name. With the listing the photo that has the name shows.
    func testAPhotoThatIsGoneSaysSoWhenAnotherGotItsName() throws {
        let decoder = HeldDecoder(holding: "A.JPG")
        defer { decoder.release() }
        let viewer = try makeViewer(decoder: decoder)
        withoutQuickLook(viewer)  // which may have made a preview of A.JPG by the time it goes
        let urls = try ["A", "B", "X"].map { try write($0, 0.4, in: folder) }
        let renamed = FileOperations.imageFile(at: urls[1]).fileID
        openAndWait(viewer, [urls[2]])
        waitForTags(viewer)
        viewer.perform(.previous)
        try FileManager.default.removeItem(at: urls[0])
        beforeTheListing(viewer, [.rename("A"), .first]) {
            XCTAssertEqual(self.names(viewer), ["A.JPG", "B.JPG", "X.JPG"])
            XCTAssertEqual(self.hudMessage(viewer), "Cannot open “A.JPG”\nA.JPG is no longer there")
            decoder.release()
        }
        XCTAssertTrue(spin(10) { self.hudMessage(viewer) == nil && viewer.pipeline.currentFile.map { viewer.pipeline.best(for: $0) != nil } == true })
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        XCTAssertEqual(viewer.pipeline.currentFile?.fileID, renamed)
    }

    /// A photo that a batch has been past is opened by its new name from Finder, in a tree and among several folders: it is
    /// there, so it is marked and shared, and what would take it says what to wait for. Its mark stays through the listing.
    func testAPhotoOpenedByItsNewNameWhileABatchRunsIsThere() throws {
        let viewer = try makeViewer()
        for how in ["tree", "folders"] {
            let base = root.appendingPathComponent(how, isDirectory: true)
            let one = base.appendingPathComponent("one", isDirectory: true), two = base.appendingPathComponent("two", isDirectory: true)
            try pick(["A", "B", "C"].map { try write($0, 0.4, in: one) })
            try write("D", 0.6, in: two)
            openAndWait(viewer, how == "tree" ? [base] : [one, two], file: "A.JPG")
            XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG", "C.JPG", "D.JPG"] && !viewer.isListingTree }, how)
            waitForTags(viewer)
            let hold = RenameHold(before: "C.JPG")
            defer { hold.release() }
            let compared = viewer.rescanStats.compared
            viewer.perform(.batch(.picks, .rename("W{index}")))
            XCTAssertTrue(spin(20) { hold.isReached })
            let w1 = one.appendingPathComponent("W1.JPG")
            var shared: [URL] = []
            viewer.showSharePicker = { urls, _, _ in shared = urls }
            viewer.open([w1])
            XCTAssertEqual(viewer.pipeline.currentFile?.fileID, 0, "not known at once")
            viewer.perform(.share)
            XCTAssertEqual(shared, [w1], how)
            shared = []
            openAndWait(viewer, [w1])
            viewer.perform(.share)
            XCTAssertEqual(shared, [w1], how)
            viewer.perform(.rate(4))
            XCTAssertEqual(toastText(viewer), "★★★★", how)
            viewer.perform(.trash)
            XCTAssertEqual(toastText(viewer), "Still renaming the picks: wait for it to finish", how)
            hold.release()
            settle(viewer, since: compared)
            XCTAssertEqual(names(viewer), ["W1.JPG", "W2.JPG", "W3.JPG", "D.JPG"], how)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "W1.JPG", how)
            XCTAssertEqual(FileOperations.tags(of: w1).names, ["Pick", "★★★★"], how)
            waitForTags(viewer)
            let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
            XCTAssertEqual([picks.count, picks.ratedCount(atLeast: 4)], [3, 1], how)
            func line() -> String { (property(hud(viewer), "content") as HUDContent?)?.line ?? "" }
            XCTAssertTrue(spin(5) { line().contains("★★★★") }, "\(how): \(line())")
        }
    }

    /// Renames the photo listed as `name`, `text` its new name, and waits for the listing with it.
    private func rename(_ viewer: ViewerWindowController, _ name: String, as text: String, line: UInt = #line) {
        let compared = viewer.rescanStats.compared
        show(viewer, name, line: line)
        viewer.perform(.rename(text))
        settle(viewer, since: compared, line: line)
        let new = text + "." + (name as NSString).pathExtension
        XCTAssertTrue(names(viewer).contains(new), "\(names(viewer)), \(toastText(viewer) ?? "")", line: line)
    }

    /// Goes to the photo listed as `name`.
    private func show(_ viewer: ViewerWindowController, _ name: String, line: UInt = #line) {
        guard let i = names(viewer).firstIndex(of: name) else { return XCTFail("\(name) is not in \(names(viewer))", line: line) }
        viewer.perform(.jump(i - viewer.pipeline.index))
    }

    /// `stem.JPG` of `gray` in `directory`, made if it is not there.
    @discardableResult
    private func write(_ stem: String, _ gray: CGFloat, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return writeImage(directory.appendingPathComponent(stem + ".JPG"), width: 600, height: 400, gray: gray)
    }

    /// The folder cannot be listed after a rename (a share that hangs up, permissions): alone, in a tree and of two folders
    /// opened together. Its photos stay, under the names they have now and in the order of these, their RAW and sidecars too.
    /// So the light photo is not listed any more by the name under which the next undo brings the dark one back, and what takes
    /// the photo on screen takes that one.
    func testAFolderThatCannotBeListedAfterARenameKeepsItsPhotosUnderTheirNewNames() throws {
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        defer { FileOperations.trashFolder = nil }
        func id(_ url: URL) -> UInt64 { FileOperations.imageFile(at: url).fileID }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        for how in ["folder", "tree", "folders"] {
            let base = root.appendingPathComponent(how, isDirectory: true)
            let one = base.appendingPathComponent("one", isDirectory: true), two = base.appendingPathComponent("two", isDirectory: true)
            let a = try write("A", 0.2, in: one), e = try write("E", 0.8, in: one)
            try write("C", 0.5, in: one)
            try write("D", 0.4, in: two)
            for name in ["E.CR3", "E.xmp"] { try Data(name.utf8).write(to: one.appendingPathComponent(name)) }
            let dark = id(a), light = id(e)
            let others = how == "folder" ? [] : ["D.JPG"]
            openAndWait(viewer, how == "folder" ? [a] : how == "tree" ? [base] : [one, two], file: "A.JPG")
            XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "C.JPG", "E.JPG"] + others && !viewer.isListingTree }, how)
            waitForTags(viewer)
            viewer.perform(.trash)
            rename(viewer, "E.JPG", as: "A")
            XCTAssertEqual(pairs(viewer), ["A.JPG + A.CR3 + A.xmp", "C.JPG"] + others, how)

            defer { chmod(one.path, 0o755) }
            FileOperations.beforeRenaming = { [path = one.path] _, _ in chmod(path, 0o300) }
            viewer.perform(.undo)
            XCTAssertTrue(spin(5) { self.names(viewer).contains("E.JPG") }, "\(how): \(names(viewer)), \(toastText(viewer) ?? "")")
            FileOperations.beforeRenaming = nil
            XCTAssertEqual(pairs(viewer), ["C.JPG", "E.JPG + E.CR3 + E.xmp"] + others, how)
            viewer.perform(.undo)
            XCTAssertEqual(pairs(viewer), ["A.JPG", "C.JPG", "E.JPG + E.CR3 + E.xmp"] + others, "\(how): \(toastText(viewer) ?? "")")
            XCTAssertEqual([0, 2].map { viewer.pipeline.files[$0].fileID }, [dark, light], how)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG", how)
            viewer.perform(.rate(5))
            XCTAssertEqual(FileOperations.tags(of: a).names, ["★★★★★"], how)
            viewer.perform(.trash)
            XCTAssertEqual([toastText(viewer)], ["Moved to Trash · ⌘Z"], how)
            XCTAssertEqual(id(trash.appendingPathComponent("A.JPG")), dark, how)
            viewer.perform(.undo)
            viewer.perform(.delete)
            XCTAssertEqual(toastText(viewer), "Deleted A.JPG", how)
            show(viewer, "E.JPG")
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.listing(trash) == ["E.CR3", "E.JPG", "E.xmp"] }, how)
            XCTAssertEqual(id(trash.appendingPathComponent("E.JPG")), light, how)
            chmod(one.path, 0o755)
            XCTAssertEqual(listing(one), ["C.JPG"], how)
            for name in listing(trash) { try FileManager.default.removeItem(at: trash.appendingPathComponent(name)) }
        }
    }

    /// Another app deleted a photo, a rename gave its name to another one, in another letter case too where the volume ignores
    /// it, and the folder cannot be listed then: alone, in a tree, of two folders, and files opened as such, which no listing
    /// shows. The name is listed once, as the renamed photo, which is what is on screen by it, also for who was on the one that
    /// is gone; and only from there does it go to the Trash.
    func testANameThatARenameGaveIsListedOnceWhenTheFolderCannotBe() throws {
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer()
        for how in ["folder", "tree", "folders", "files"] {
            for (new, onGone) in [("X", false), ("X", true), ("x", false), ("x", true)] {
                let why = "\(how), \(new), on the one that is gone \(onGone)"
                let base = root.appendingPathComponent(why, isDirectory: true)
                let one = base.appendingPathComponent("one", isDirectory: true), two = base.appendingPathComponent("two", isDirectory: true)
                let urls = try [("A", 0.2), ("C", 0.5), ("X", 0.8)].map { try write($0, $1, in: one) }
                if new == "x", !FileManager.default.fileExists(atPath: one.appendingPathComponent("x.JPG").path) { continue }
                try write("D", 0.4, in: two)
                try pick([urls[2]])
                let dark = FileOperations.imageFile(at: urls[0]).fileID
                let others = how == "tree" || how == "folders" ? ["D.JPG"] : []
                openAndWait(viewer, how == "folder" ? [urls[0]] : how == "tree" ? [base] : how == "folders" ? [one, two] : urls, file: "A.JPG")
                XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "C.JPG", "X.JPG"] + others && !viewer.isListingTree }, why)
                waitForTags(viewer)

                defer { chmod(one.path, 0o755) }
                FileOperations.beforeRenaming = { [path = one.path] _, _ in chmod(path, 0o300) }
                if onGone { viewer.onFileOperationsEnded = { [unowned viewer] in viewer.perform(.jump(2)) } }
                try FileManager.default.removeItem(at: urls[2])
                viewer.perform(.rename(new))
                XCTAssertTrue(spin(10) { self.names(viewer).sorted() == ["C.JPG", new + ".JPG"].sorted() + others || self.names(viewer).count < 2 + others.count
                    || FileActions.renamesInFlight.isEmpty && !viewer.isRunningFileOperation }, why)
                FileOperations.beforeRenaming = nil
                viewer.onFileOperationsEnded = nil
                XCTAssertEqual(names(viewer), (how == "files" ? [new + ".JPG", "C.JPG"] : ["C.JPG", new + ".JPG"]) + others, why)
                XCTAssertEqual(viewer.pipeline.files.filter { $0.name == new + ".JPG" }.map(\.fileID), [dark], why)
                if !onGone || new == "X" { XCTAssertEqual(viewer.pipeline.currentFile?.name, new + ".JPG", why) }
                waitForTags(viewer)
                let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
                XCTAssertEqual(picks.count, 0, "the pick was the other one's, \(why)")

                show(viewer, "C.JPG")
                viewer.perform(.trash)
                XCTAssertEqual(listing(trash), ["C.JPG"], why)
                show(viewer, new + ".JPG")
                XCTAssertTrue(spin(10) {
                    guard let image = self.renderer(viewer).image, viewer.displayedFile?.fileID == dark else { return false }
                    return image.pixels.baseAddress.assumingMemoryBound(to: UInt8.self)[1] < 128
                }, "another photo's pixels, \(why)")
                viewer.perform(.trash)
                XCTAssertEqual(FileOperations.imageFile(at: trash.appendingPathComponent(new + ".JPG")).fileID, dark, why)
                XCTAssertEqual(names(viewer), others, why)
                chmod(one.path, 0o755)
                XCTAssertEqual(listing(one), [], why)
                for name in listing(trash) { try FileManager.default.removeItem(at: trash.appendingPathComponent(name)) }
            }
        }
    }

    /// A photo opened by the name a batch has given it is listed once by it when the folder cannot be listed at the batch's
    /// end, and stays in the set once another one is on screen.
    func testAPhotoOpenedByItsNewNameIsListedOnceWhenItsFolderCannotBe() throws {
        let viewer = try makeViewer()
        for (how, moves) in [("tree", false), ("tree", true), ("folders", false), ("folders", true)] {
            let base = root.appendingPathComponent("\(how) \(moves)", isDirectory: true)
            let one = base.appendingPathComponent("one", isDirectory: true), two = base.appendingPathComponent("two", isDirectory: true)
            try pick(["A", "B", "C"].map { try write($0, 0.4, in: one) })
            try write("D", 0.6, in: two)
            openAndWait(viewer, how == "tree" ? [base] : [one, two], file: "A.JPG")
            XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG", "C.JPG", "D.JPG"] && !viewer.isListingTree }, how)
            waitForTags(viewer)
            let hold = RenameHold(before: "C.JPG")
            defer { hold.release() }
            let compared = viewer.rescanStats.compared
            viewer.perform(.batch(.picks, .rename("W{index}")))
            XCTAssertTrue(spin(20) { hold.isReached })
            openAndWait(viewer, [one.appendingPathComponent("W1.JPG")])
            if moves { viewer.perform(.last) }
            defer { chmod(one.path, 0o755) }
            chmod(one.path, 0o300)
            hold.release()
            settle(viewer, since: compared)
            XCTAssertEqual(names(viewer), ["W1.JPG", "W2.JPG", "W3.JPG", "D.JPG"], "\(how), moved on \(moves)")
            XCTAssertEqual(viewer.pipeline.currentFile?.name, moves ? "D.JPG" : "W1.JPG", how)
            viewer.perform(.last)
            let again = viewer.rescanStats.compared
            viewer.rescanFolder()
            settle(viewer, since: again)
            XCTAssertEqual(names(viewer), ["W1.JPG", "W2.JPG", "W3.JPG", "D.JPG"], "\(how), moved on \(moves)")
        }
    }

    /// A tree opened again while a batch renames its photos lists some by their new names, one of them renamed since the open:
    /// all stay when their folder cannot be listed at the batch's end.
    func testATreeOpenedAgainWhileABatchRunsKeepsThePhotosOfAFolderThatCannotBeListed() throws {
        let viewer = try makeViewer(toml: "[view]\nresume = false\n", resumeStore: ResumeMemory().store())
        let one = folder.appendingPathComponent("one", isDirectory: true)
        try pick(["A", "B", "C"].map { try write($0, 0.4, in: one) })
        openAndWait(viewer, [folder], file: "A.JPG")
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG", "C.JPG"] && !viewer.isListingTree })
        waitForTags(viewer)
        let first = RenameHold(before: "B.JPG")
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { first.isReached })
        let second = RenameHold(before: "C.JPG")
        defer { second.release() }
        viewer.volumeIdentifier = .init { _ in  // asked for once the tree's own folder is listed, before `one` is
            first.release()
            second.wait()
            return nil
        }
        openAndWait(viewer, [folder], file: "C.JPG")
        XCTAssertTrue(spin(20) { self.names(viewer) == ["C.JPG", "W1.JPG", "W2.JPG"] && !viewer.isListingTree }, "\(names(viewer))")
        let compared = viewer.rescanStats.compared
        defer { chmod(one.path, 0o755) }
        chmod(one.path, 0o300)
        second.release()
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), ["W1.JPG", "W2.JPG", "W3.JPG"])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "W3.JPG")
    }

    /// A file is told by its ID and its volume: two volumes number theirs alike, as two cards from one camera do. (The system's
    /// own volumes: their top folders have one number.)
    func testAFileOfAnotherVolumeWithTheIDOfARenamedOneIsNotThatOne() throws {
        let volumes = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/System/Volumes"), includingPropertiesForKeys: nil)
        let byID = Dictionary(grouping: volumes) { FileOperations.imageFile(at: $0).fileID }
        guard let alike = byID.first(where: { $0.key != 0 && $0.value.count > 1 }) else { throw XCTSkip("no two volumes with one file ID") }
        let renames = FileActions.RenamesInFlight()
        renames.add(folder.appendingPathComponent("A.JPG"), alike.value[0])
        XCTAssertEqual(renames.renamed(at: alike.value[0]), alike.key)
        XCTAssertNil(renames.renamed(at: alike.value[1]))
        XCTAssertTrue(renames.isListed(alike.value[1]))
    }

    /// ⌘Z pressed three times at once after three renames: each comes after the one before it and its listing, and all three
    /// names are back; so do three ⇧⌘Z. Also when what is browsed by then cannot be listed: a folder that is gone, one that may
    /// not be read any more or never could, or files alone.
    func testEveryUndoPressedComesAfterTheOneBeforeIt() throws {
        let viewer = try makeViewer()
        for how in ["the folder", "gone", "unreadable", "refused", "files"] {
            let one = root.appendingPathComponent("one " + how, isDirectory: true)
            let two = root.appendingPathComponent("two " + how, isDirectory: true)
            for stem in ["A", "B", "C"] { try write(stem, 0.4, in: one) }
            let others = try ["M", "N"].map { try write($0, 0.6, in: two) }
            defer { chmod(two.path, 0o755) }
            openAndWait(viewer, [one.appendingPathComponent("A.JPG")])
            for (old, new) in [("A.JPG", "X"), ("B.JPG", "Y"), ("C.JPG", "Z")] { rename(viewer, old, as: new) }
            switch how {
            case "the folder": break
            case "refused":
                chmod(two.path, 0o300)
                viewer.open([two])
                XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
            case "files": openAndWait(viewer, others)
            default: openAndWait(viewer, [others[0]])
            }
            XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests })
            if how == "gone" { try FileManager.default.moveItem(at: two, to: root.appendingPathComponent("away")) }
            if how == "unreadable" { chmod(two.path, 0o300) }
            let browsed = how == "the folder" ? ["A.JPG", "B.JPG", "C.JPG"] : names(viewer)
            for _ in 0..<3 { viewer.perform(.undo) }
            XCTAssertTrue(spin(10) { self.listing(one) == ["A.JPG", "B.JPG", "C.JPG"] }, "\(how): \(listing(one)), \(toastText(viewer) ?? "")")
            XCTAssertTrue(spin(10) { FileActions.renamesInFlight.isEmpty && self.toastText(viewer) == "Undo: Rename to X.JPG" }, how)
            XCTAssertTrue(spin(10) { self.names(viewer) == browsed }, "\(how): \(names(viewer))")
            for _ in 0..<3 { viewer.perform(.redo) }
            XCTAssertTrue(spin(10) { self.listing(one) == ["X.JPG", "Y.JPG", "Z.JPG"] }, "\(how): \(listing(one)), \(toastText(viewer) ?? "")")
            XCTAssertTrue(spin(10) { FileActions.renamesInFlight.isEmpty && !viewer.isRunningFileOperation }, how)
            if how == "refused" {
                let refusal: String? = property(viewer, "refusedListing")
                XCTAssertNotNil(refusal, "the folder is still refused")
                XCTAssertEqual(hudMessage(viewer), refusal, "and says so")
            }
        }
    }

    /// Between two renames a pair went to the Trash, or the picks did: ⌘Z pressed three times at once brings all three changes
    /// back, though the second one takes its time and is no rename. While it runs and an undo waits, a batch does not start,
    /// which that undo would undo instead, nor does F2 ask, whose photo it may rename.
    func testUndosThatWaitComeAfterOneThatIsNoRename() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        FileOperations.movesByCopying = true
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        viewer.answerRename = { _ in XCTFail("asked while an undo waits"); return nil }
        for (way, trash) in [("a pair", Action.trash), ("the picks", .batch(.picks, .trash))] {
            let one = root.appendingPathComponent(way, isDirectory: true)
            for stem in ["A", "B", "C", "D"] { try write(stem, 0.4, in: one) }
            try Data("RAW".utf8).write(to: one.appendingPathComponent("B.CR3"))
            try pick(["B", "C"].map { one.appendingPathComponent($0 + ".JPG") })
            let before = listing(one)
            openAndWait(viewer, [one.appendingPathComponent("A.JPG")])
            waitForTags(viewer)
            rename(viewer, "A.JPG", as: "X")
            show(viewer, "B.JPG")
            viewer.perform(trash)
            idle(viewer)
            XCTAssertEqual(listing(one), trash == .trash ? ["C.JPG", "D.JPG", "X.JPG"] : ["D.JPG", "X.JPG"], way)
            rename(viewer, "D.JPG", as: "Y")

            let restoring = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
            defer { go.signal() }
            FileOperations.afterCopyingForMove = { _ in
                FileOperations.afterCopyingForMove = nil
                restoring.signal()
                _ = go.wait(timeout: .now() + 30)
            }
            for _ in 0..<3 { viewer.perform(.undo) }
            XCTAssertEqual(toastText(viewer), "Undo waits for the last rename", way)
            XCTAssertTrue(spin(20) { restoring.wait(timeout: .now()) == .success }, "\(way): \(toastText(viewer) ?? "")")
            let left = listing(one)
            for action in [Action.batch(.picks, .copy("out")), .rename(nil), .undo] {
                viewer.perform(action)
                XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish", "\(way): \(action.id)")
            }
            XCTAssertEqual(listing(one), left, way)
            go.signal()
            XCTAssertTrue(spin(20) { self.listing(one) == before }, "\(way): \(listing(one)), \(toastText(viewer) ?? "")")
            XCTAssertTrue(spin(10) { !viewer.isRunningFileOperation && self.names(viewer) == ["A.JPG", "B.JPG", "C.JPG", "D.JPG"] },
                          "\(way): \(names(viewer))")
            XCTAssertEqual(toastText(viewer), "Undo: Rename to X.JPG", way)
        }
    }

    /// An undo that fails ends those that wait after it, and its toast stays, whether it takes its time (a pair's) or not: the
    /// rename before it is not undone.
    func testNoUndoComesAfterOneThatFails() throws {
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        for how in ["a photo", "a pair", "the picks"] {
            let one = root.appendingPathComponent(how, isDirectory: true)
            for stem in ["A", "B", "C"] { try write(stem, 0.4, in: one) }
            if how == "a pair" { try Data("RAW".utf8).write(to: one.appendingPathComponent("B.CR3")) }
            try pick([one.appendingPathComponent("B.JPG")])
            openAndWait(viewer, [one.appendingPathComponent("A.JPG")])
            waitForTags(viewer)
            rename(viewer, "A.JPG", as: "X")
            show(viewer, "B.JPG")
            viewer.perform(how == "the picks" ? .batch(.picks, .trash) : .trash)
            idle(viewer)
            rename(viewer, "C.JPG", as: "Y")
            try FileManager.default.removeItem(at: trash)
            for _ in 0..<3 { viewer.perform(.undo) }
            XCTAssertTrue(spin(10) { self.names(viewer) == ["C.JPG", "X.JPG"] }, "\(names(viewer))")
            idle(viewer)
            spin(0.3)
            XCTAssertEqual(toastText(viewer), "Undo failed: B.JPG is no longer in the Trash", how)
            XCTAssertEqual(listing(one), ["C.JPG", "X.JPG"], how)
        }
    }

    /// Nor after a batch that is refused, or whose photos all have their names: it would undo the rename before the batch.
    func testNoUndoComesAfterABatchThatRenamesNothing() throws {
        let viewer = try makeViewer()
        for stem in ["A", "B", "E"] { try write(stem, 0.4, in: folder) }
        try pick(["A", "B"].map { folder.appendingPathComponent($0 + ".JPG") })
        openAndWait(viewer, [folder.appendingPathComponent("E.JPG")])
        waitForTags(viewer)
        rename(viewer, "E.JPG", as: "Z")
        for (template, toast) in [("same", "Nothing renamed: A.JPG and B.JPG would both be named same · {index} numbers them"),
                                  ("{stem}", "No pick renamed · 2 had those names already")] {
            viewer.perform(.batch(.picks, .rename(template)))
            viewer.perform(.undo)
            XCTAssertEqual(toastText(viewer), "Undo waits for the last rename")
            idle(viewer)
            spin(0.3)
            XCTAssertEqual(toastText(viewer), toast)
            XCTAssertEqual(listing(), ["A.JPG", "B.JPG", "Z.JPG"], template)
        }
        viewer.perform(.undo)
        XCTAssertTrue(spin(10) { self.names(viewer) == ["A.JPG", "B.JPG", "E.JPG"] }, "\(names(viewer))")
    }

    /// An undo waits for one that takes its time and changes no folder that is browsed (a photo comes back from another volume
    /// into another folder), and is no rename: no listing comes after that one.
    func testAWaitingUndoComesAfterOneOfAnotherFolder() throws {
        FileOperations.movesByCopying = true
        let viewer = try makeViewer()
        let one = root.appendingPathComponent("one", isDirectory: true), two = root.appendingPathComponent("two", isDirectory: true)
        let out = root.appendingPathComponent("out", isDirectory: true)
        for stem in ["A", "B"] { try write(stem, 0.4, in: one) }
        for stem in ["M", "N"] { try write(stem, 0.6, in: two) }
        openAndWait(viewer, [one.appendingPathComponent("A.JPG")])
        rename(viewer, "A.JPG", as: "X")
        openAndWait(viewer, [two.appendingPathComponent("M.JPG")])
        viewer.perform(.move(out.path))
        idle(viewer)
        XCTAssertEqual(listing(out), ["M.JPG"])
        openAndWait(viewer, [one.appendingPathComponent("B.JPG")])
        rename(viewer, "B.JPG", as: "Y")

        let restoring = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        defer { go.signal() }
        FileOperations.afterCopyingForMove = { _ in
            FileOperations.afterCopyingForMove = nil
            restoring.signal()
            _ = go.wait(timeout: .now() + 30)
        }
        for _ in 0..<3 { viewer.perform(.undo) }
        XCTAssertTrue(spin(20) { restoring.wait(timeout: .now()) == .success }, toastText(viewer) ?? "")
        spin(0.7)  // the listings that the folder's own changes ask for
        XCTAssertEqual(listing(one), ["B.JPG", "X.JPG"])
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish", "not one more that waits")
        go.signal()
        XCTAssertTrue(spin(5) { self.listing(one) == ["A.JPG", "B.JPG"] }, "\(listing(one)), \(toastText(viewer) ?? "")")
        XCTAssertTrue(spin(5) { self.names(viewer) == ["A.JPG", "B.JPG"] }, "\(names(viewer))")
        XCTAssertEqual(listing(two), ["M.JPG", "N.JPG"])
    }

    /// A photo is renamed and moved to another volume, alone and with its RAW and sidecar, and both are undone, redone and
    /// undone again, though the file that comes back is a new one.
    func testARenameIsUndoneAfterItsMoveToAnotherVolumeIs() throws {
        FileOperations.movesByCopying = true
        let viewer = try makeViewer()
        for raw in [false, true] {
            let one = root.appendingPathComponent("one \(raw)", isDirectory: true), out = root.appendingPathComponent("out \(raw)", isDirectory: true)
            for stem in ["A", "B"] { try write(stem, 0.4, in: one) }
            if raw { for name in ["A.CR3", "A.xmp"] { try Data(name.utf8).write(to: one.appendingPathComponent(name)) } }
            let before = listing(one)
            openAndWait(viewer, [one.appendingPathComponent("A.JPG")])
            rename(viewer, "A.JPG", as: "X")
            viewer.perform(.move(out.path))
            idle(viewer)
            for step in 0..<3 {
                XCTAssertEqual(listing(one), ["B.JPG"])
                for _ in 0..<2 {
                    viewer.perform(.undo)
                    idle(viewer)
                }
                XCTAssertTrue(spin(10) { self.names(viewer) == ["A.JPG", "B.JPG"] }, "\(names(viewer)), \(toastText(viewer) ?? "")")
                XCTAssertEqual(listing(one), before, "\(raw), \(step): \(toastText(viewer) ?? "")")
                XCTAssertEqual(listing(out), [])
                for _ in 0..<2 where step < 2 {
                    viewer.perform(.redo)
                    XCTAssertTrue(spin(10) { FileActions.renamesInFlight.isEmpty && !viewer.isRunningFileOperation })
                }
            }
        }
    }

    /// A swipe, a click or a mouse button that the keymap has undoes and takes as its key does: the undo waits, the Trash is
    /// refused. However many undos wait, they come one after the other.
    func testUndosOfAnyKindAndNumberWait() throws {
        let viewer = try makeViewer(toml: "[keys]\n\"swipe_left\" = \"app.undo\"\n\"mouse4\" = \"file.trash\"\n")
        for stem in ["A", "B"] { try write(stem, 0.4, in: folder) }
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        rename(viewer, "A.JPG", as: "X")
        beforeTheListing(viewer, [.rename("Y")]) {
            XCTAssertTrue(viewer.viewer(view, pointer: KeyChord(key: "mouse4")))
            XCTAssertEqual(self.toastText(viewer), waits)
            XCTAssertTrue(viewer.viewer(view, pointer: KeyChord(key: "swipe_left")))
            XCTAssertEqual(self.toastText(viewer), "Undo waits for the last rename")
            for _ in 0..<2_000 { viewer.perform(.undo) }
        }
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Nothing to undo" }, toastText(viewer) ?? "")
        XCTAssertTrue(spin(10) { self.names(viewer) == ["A.JPG", "B.JPG"] }, "\(names(viewer))")
        XCTAssertEqual(listing(), ["A.JPG", "B.JPG"])
    }

    /// Files are opened between the last file of a rename and its result: none of theirs has another name, and no folder is
    /// listed for them. The undo comes all the same.
    func testFilesOpenedAsARenameEndsHoldNothingUp() throws {
        let others = try ["M", "N"].map { try write($0, 0.6, in: root.appendingPathComponent("two", isDirectory: true)) }
        let viewer = try makeViewer()
        for action in [Action.rename("W"), .batch(.picks, .rename("W{index}"))] {
            let one = root.appendingPathComponent("one \(action.id.prefix(5))", isDirectory: true)
            let urls = try ["A", "B"].map { try write($0, 0.4, in: one) }
            try pick(urls)
            openAndWait(viewer, [urls[0]])
            waitForTags(viewer)
            let hold = RenameHold(before: "A.JPG")
            defer { hold.release() }
            viewer.perform(action)
            XCTAssertTrue(spin(20) { hold.isReached })
            hold.release()
            // The main thread takes no turn until the files are opened: the result comes after them.
            let last = one.appendingPathComponent(action == .rename("W") ? "W.JPG" : "W2.JPG")
            for _ in 0..<5000 where !FileManager.default.fileExists(atPath: last.path) { usleep(1000) }
            viewer.open(others)
            XCTAssertTrue(spin(20) { !viewer.isListingPendingForTests && !viewer.isRunningFileOperation })
            viewer.perform(.undo)
            XCTAssertTrue(spin(5) { self.listing(one) == ["A.JPG", "B.JPG"] }, "\(action.id): \(listing(one)), \(toastText(viewer) ?? "")")
            XCTAssertTrue(spin(5) { FileActions.renamesInFlight.isEmpty && !viewer.isRunningFileOperation })
            viewer.perform(.rename("O"))
            XCTAssertTrue(spin(5) { self.names(viewer) == ["O.JPG", "N.JPG"] }, "\(names(viewer)), \(toastText(viewer) ?? "")")
            viewer.perform(.undo)
            XCTAssertTrue(spin(5) { self.names(viewer) == ["M.JPG", "N.JPG"] }, "\(names(viewer)), \(toastText(viewer) ?? "")")
        }
    }

    /// An undo that waits is left alone by a file action that does nothing (a slot that is not set, a question answered with
    /// Cancel) or is not about a photo; it waits while the question is up. When another folder is opened, it is dropped.
    func testAWaitingUndoIsLeftByWhatDoesNothingAndDroppedByAnotherFolder() throws {
        let viewer = try makeViewer()
        let other = try write("M", 0.6, in: root.appendingPathComponent("two", isDirectory: true))
        for stem in ["A", "B"] { try write(stem, 0.4, in: folder) }
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        var asked = 0
        viewer.confirm = { [unowned viewer] _, _, _ in
            asked += 1
            XCTAssertTrue(self.spin(20) { self.names(viewer) == ["B.JPG", "W.JPG"] }, "no listing while it asks")
            self.spin(0.1)
            XCTAssertEqual(self.listing(), ["B.JPG", "W.JPG"], "undone while it asks")
            return false
        }
        for action in [Action.move("7"), .move("ask"), .copy("last"), .reloadConfig, .delete] {
            show(viewer, "A.JPG")
            let hold = RenameHold(before: "A.JPG")
            defer { hold.release() }
            viewer.perform(.rename("W"))
            viewer.perform(.undo)
            if action == .delete {
                hold.release()
                XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
                show(viewer, "B.JPG")
            }
            viewer.perform(action)
            hold.release()
            XCTAssertTrue(spin(10) { self.toastText(viewer) == "Undo: Rename to W.JPG" && self.names(viewer) == ["A.JPG", "B.JPG"] },
                          "\(action.id): \(names(viewer)), \(toastText(viewer) ?? "")")
        }
        XCTAssertEqual(asked, 1)

        show(viewer, "A.JPG")
        let hold = RenameHold(before: "A.JPG")
        defer { hold.release() }
        viewer.perform(.rename("W"))
        viewer.perform(.undo)
        openAndWait(viewer, [other])
        hold.release()
        idle(viewer)
        spin(0.3)
        XCTAssertEqual(listing(), ["B.JPG", "W.JPG"], "undone in a folder that is not browsed any more")
    }

    /// An undo that waits is dropped by another file action, which would be what it undoes, by a photo handed to another app,
    /// and by one that fails: its toast stays. A file action that is refused leaves it.
    func testAWaitingUndoGivesWay() throws {
        let viewer = try makeViewer()
        for stem in ["A", "B", "C"] { try write(stem, 0.4, in: folder) }
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        waitForTags(viewer)
        rename(viewer, "A.JPG", as: "X")
        rename(viewer, "B.JPG", as: "Y")
        show(viewer, "C.JPG")
        viewer.perform(.undo)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits for the last rename")
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(10) { self.names(viewer) == ["B.JPG", "C.JPG", "X.JPG"] })
        spin(0.3)
        XCTAssertEqual(listing(), ["B.JPG", "C.JPG", "X.JPG"])
        XCTAssertEqual(FileOperations.tags(of: folder.appendingPathComponent("C.JPG")).names, ["★★★"])

        viewer.perform(.undo)
        rename(viewer, "B.JPG", as: "Y")
        beforeTheListing(viewer, [.rename("W"), .undo, .undo]) { self.assertNothingTakes(viewer, waits, "undone next") }
        XCTAssertTrue(spin(10) { self.names(viewer) == ["B.JPG", "C.JPG", "X.JPG"] }, "\(names(viewer))")
        rename(viewer, "B.JPG", as: "Y")

        // A photo handed to another app keeps the name it has then: an undo that waits would take it away.
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        for drags in [false, true] {
            var handed: URL?
            viewer.showSharePicker = { urls, _, _ in handed = urls.first }
            beforeTheListing(viewer, [.rename("W"), .undo, .undo]) {
                if drags {
                    handed = viewer.viewer(view, dragOutFileAt: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
                } else {
                    viewer.perform(.share)
                }
            }
            spin(0.3)
            XCTAssertEqual(handed?.lastPathComponent, "W.JPG", "dragged \(drags)")
            XCTAssertEqual(listing(), ["C.JPG", "W.JPG", "X.JPG"], "dragged \(drags)")
            viewer.perform(.undo)
            XCTAssertTrue(spin(10) { self.names(viewer) == ["C.JPG", "X.JPG", "Y.JPG"] }, "\(names(viewer))")
        }

        try Data("another".utf8).write(to: folder.appendingPathComponent("B.JPG"))
        XCTAssertTrue(spin(10) { self.names(viewer).count == 4 })
        viewer.perform(.undo)
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Undo failed: "), true, toastText(viewer) ?? "")
        // Nor does it come later, once it could.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("B.JPG"))
        XCTAssertTrue(spin(10) { self.names(viewer).count == 3 })
        spin(0.3)
        XCTAssertEqual(listing(), ["C.JPG", "X.JPG", "Y.JPG"])
    }

    /// While a batch runs, the photos it has been past and the one it is at keep out of the way of what takes a photo, also
    /// when another app has saved a new file under a name one of them had. Those it has not come to go as ever.
    func testNothingTakesAPhotoTheBatchHasRenamed() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer()
        viewer.confirm = { _, _, _ in true }
        try pick(["A", "B", "C"].map { try writePair($0) })
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        waitForTags(viewer)
        let hold = RenameHold(before: "B.CR3")
        defer { hold.release() }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        try Data("another".utf8).write(to: folder.appendingPathComponent("A.JPG"))
        for name in ["A.JPG", "B.JPG"] {
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name)
            assertNothingTakes(viewer, "Still renaming the picks: wait for it to finish", name)
            viewer.perform(.next)
        }
        viewer.perform(.copy(root.appendingPathComponent("out").path))
        // The copy first: a rename of its sources meanwhile leaves some out, and says so (#218).
        let copied = spin(20) { self.listing(self.root.appendingPathComponent("out")) == ["C.CR3", "C.JPG", "C.xmp"] }
        hold.release()
        settle(viewer, since: compared)
        XCTAssertTrue(copied)
        XCTAssertEqual(listing().filter { $0.hasSuffix("JPG") }, ["A.JPG", "W1.JPG", "W2.JPG", "W3.JPG"])
    }

    /// The photo got another name while the delete's alert (the move's picker) was up, and another app saved a file under the
    /// one it had: that one is not the photo that was asked about.
    func testAnAnswerIsNotForAnotherPhotoOfThatName() throws {
        let viewer = try makeViewer(toml: "[slots]\nout = \"./out\"\n")
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("A.JPG"), width: 600, height: 400, gray: 0.4)])
        viewer.perform(.undo)  // nothing: makes the file actions
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        /// What happens while the question is up: a rename that had begun ends and is listed, and the name is used again.
        let meanwhile: (RenameHold, String, String) -> Void = { [unowned self, unowned viewer] hold, name, new in
            hold.release()
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && viewer.pipeline.currentFile?.name == new })
            XCTAssertNotNil(try? Data("another".utf8).write(to: folder.appendingPathComponent(name)))
        }
        var hold = RenameHold(before: "A.JPG")
        viewer.confirm = { _, _, _ in meanwhile(hold, "A.JPG", "V.JPG"); return true }
        viewer.perform(.rename("V"))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.delete)
        XCTAssertEqual(toastText(viewer), "Still reading the folder: try again in a moment")
        XCTAssertEqual(listing(), ["A.JPG", "V.JPG"])

        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "V.JPG"] && viewer.pipeline.currentFile?.name == "V.JPG" })
        hold = RenameHold(before: "V.JPG")
        actions.pickDestination = { menu in
            meanwhile(hold, "V.JPG", "W.JPG")
            return menu.items.first { $0.title.hasPrefix("out ") }?.tag
        }
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.move("ask"))
        XCTAssertEqual(toastText(viewer), "Still reading the folder: try again in a moment")
        XCTAssertEqual(listing(), ["A.JPG", "V.JPG", "W.JPG"])
    }

    /// The photo gets its new name while a mark of it is written: before its tags, or between them and its label, which a
    /// rating does not write. The mark reaches the file all the same, and its undo takes it away whole.
    func testAMarkInTheInstantOfARenameReachesThePhoto() throws {
        let viewer = try makeViewer()
        let a = try write("A", 0.4, in: folder), y = folder.appendingPathComponent("Y.JPG")
        try pick([a])
        openAndWait(viewer, [a])
        waitForTags(viewer)
        for (mark, step, writes, names, label) in [(Action.rate(3), 1, 2, ["Pick", "★★★"], 0),
                                                   (.label("red"), 1, 3, ["Pick", "Red"], 6),
                                                   (.label("red"), 2, 4, ["Pick", "Red"], 6)] {
            let hold = RenameHold(before: "A.JPG")
            defer { hold.release() }
            var steps = 0
            FileOperations.beforeTagging = { _ in
                steps += 1
                guard steps == step else { return }
                hold.release()
                for _ in 0..<5000 where FileActions.renamesInFlight[a] == nil { usleep(1000) }
            }
            viewer.perform(.rename("Y"))
            XCTAssertTrue(spin(20) { hold.isReached })
            viewer.perform(mark)
            FileOperations.beforeTagging = nil
            let why = "\(mark.id), at \(step)"
            XCTAssertEqual(steps, writes, why)
            XCTAssertEqual(toastText(viewer), mark == .rate(3) ? "★★★" : "Label: Red", why)
            XCTAssertEqual([FileOperations.tags(of: y).names, ["\(FileOperations.tags(of: y).label)"]], [names, ["\(label)"]], why)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.names(viewer) == ["Y.JPG"] }, why)
            viewer.perform(.undo)
            XCTAssertEqual(FileOperations.tags(of: y), FileOperations.Tags(names: ["Pick"]), why)
            viewer.perform(.undo)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.names(viewer) == ["A.JPG"] }, why)
        }
        // Written once the file has its new name, which nothing knows for some microseconds more.
        for i in 0..<100 {
            let from = i % 2 == 0 ? "A" : "Y", to = i % 2 == 0 ? "Y" : "A"
            let hold = RenameHold(before: from + ".JPG")
            defer { hold.release() }
            let path = folder.appendingPathComponent(to + ".JPG").path
            FileOperations.beforeTagging = { _ in
                FileOperations.beforeTagging = nil
                hold.release()
                while access(path, F_OK) != 0 {}
            }
            viewer.perform(.rename(to))
            XCTAssertTrue(spin(20) { hold.isReached })
            viewer.perform(.rate(i % 5 + 1))
            XCTAssertEqual(toastText(viewer), String(repeating: "★", count: i % 5 + 1), "\(i)")
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.names(viewer) == [to + ".JPG"] }, "\(i)")
        }
    }

    // MARK: While a batch runs

    /// The photos a batch has been past, and the one it is at with its RAW still to come, are handed to other apps by the
    /// names they have now, and a mark reaches them.
    func testPhotosGoOutByTheNamesTheyHaveWhileABatchRuns() throws {
        let viewer = try makeViewer()
        try pick(["A", "B", "C"].map { try writePair($0) })
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        waitForTags(viewer)
        var handed: [String] = []
        viewer.showSharePicker = { urls, _, _ in handed += urls.map(\.lastPathComponent) }
        viewer.openedInApp = { urls, _ in handed += urls.map(\.lastPathComponent) }
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let hold = RenameHold(before: "B.CR3")
        defer { hold.release() }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        XCTAssertEqual(listing(), ["B.CR3", "B.xmp", "C.CR3", "C.JPG", "C.xmp", "W1.CR3", "W1.JPG", "W1.xmp", "W2.JPG"])
        viewer.perform(.sharePicks)
        XCTAssertEqual(toastText(viewer), "Still renaming the picks: wait for it to finish")
        XCTAssertEqual(handed, [], "C.JPG would be gone a moment later")
        for (listed, name) in [("A.JPG", "W1.JPG"), ("B.JPG", "W2.JPG"), ("C.JPG", "C.JPG")] {
            XCTAssertEqual(viewer.pipeline.currentFile?.name, listed)
            handed = []
            viewer.perform(.share)
            viewer.perform(.openWith("/System/Applications/Preview.app"))
            let dragged = viewer.viewer(view, dragOutFileAt: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
            XCTAssertEqual(handed + [dragged?.lastPathComponent], [name, name, name])
            viewer.perform(.exec("cp {path} '\(root.path)/ran-{name}'"))
            XCTAssertTrue(spin(20) { FileManager.default.fileExists(atPath: self.root.appendingPathComponent("ran-" + name).path) },
                          toastText(viewer) ?? "exec did not run")
            viewer.perform(.rate(3))
            XCTAssertEqual(FileOperations.tags(of: folder.appendingPathComponent(name)).names, ["Pick", "★★★"], toastText(viewer) ?? "")
            viewer.perform(.next)
        }
        hold.release()
        settle(viewer, since: compared)
        XCTAssertEqual(pairs(viewer), (1...3).map { "W\($0).JPG + W\($0).CR3 + W\($0).xmp" })
    }

    /// A tag read that looks for a photo by the name a rename has just taken away, before the viewer knows of it, finds no file:
    /// that is no photo without tags (#264). Its marks stay, for the pick counter and for a batch right after the undo, and its
    /// tags are read by the name it has then.
    func testTagsLookedForAsAPhotoGetsItsNameAreNotNone() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        func picked() -> [String] { (self.property(viewer, "picks") as PickSet?)?.urls.map(\.lastPathComponent).sorted() ?? [] }
        /// Nobody has read the last photo's own tags when a step shows it as its file just got another name.
        func show(_ name: String, as rename: () -> Void) {
            let hold = RenameHold(after: name)
            defer { hold.release() }
            rename()
            XCTAssertTrue(spin(20) { hold.isReached }, "\(name) was not renamed")
            viewer.perform(.last)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name)
            XCTAssertTrue(spin(20) { (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true }, "no tags read")
            XCTAssertEqual(picked(), names(viewer), "no longer a pick")
        }
        var compared = viewer.rescanStats.compared
        show("img07.jpg") { viewer.perform(.batch(.picks, .rename("W{index}"))) }
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), (1...8).map { "W\($0).jpg" })
        XCTAssertEqual(picked(), names(viewer))
        let last = try XCTUnwrap(viewer.pipeline.currentFile?.url)
        XCTAssertTrue(spin(20) { (self.property(viewer, "tags") as [URL: FileTags]?)?[last]?.names == [FileOperations.pickTag] },
                      "the tags of W8.jpg were not read")
        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        XCTAssertEqual(picked(), names(viewer))
    }

    /// A rename undone before the folder's tags are read again: the photo is as the read before knew it, so that nothing reads
    /// it once more. What its own tag read made of the moment it got its name back (#264) would stay.
    func testMarksStayWhenARenameIsUndoneBeforeTheFoldersTagsAreRead() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        func picked() -> [String] { (self.property(viewer, "picks") as PickSet?)?.urls.map(\.lastPathComponent).sorted() ?? [] }
        let reads = DispatchQueue(label: "folder tag reads")
        viewer.picksReadQueue = reads
        reads.suspend()
        var isSuspended = true
        defer { if isSuspended { reads.resume() } }
        var compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), (1...8).map { "W\($0).jpg" })
        let hold = RenameHold(after: "W8.jpg")
        defer { hold.release() }
        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { hold.isReached }, "W8.jpg did not get its name back")
        viewer.perform(.last)
        XCTAssertTrue(spin(20) { (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true }, "no tags read")
        hold.release()
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        XCTAssertEqual(picked(), names(viewer))
        reads.resume()
        isSuspended = false
        waitForTags(viewer)
        XCTAssertEqual(picked(), names(viewer), "after the folder's read")
    }

    /// A mark set on the photo on screen while a batch comes to it, whose tags are then looked for by the name it has just lost
    /// (#264): those known from before the mark are not taken along, and its line says the mark once it is listed.
    func testAMarkSetAsAPhotoGetsItsNameIsInItsLine() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        try pick(urls)
        openAndWait(viewer, [urls[2]])
        waitForTags(viewer)
        func line(_ name: String) -> String? {
            (self.property(viewer, "tagSummaries") as [URL: String]?)?.first { $0.key.lastPathComponent == name }?.value
        }
        XCTAssertTrue(spin(20) { line("img02.jpg") == "⚑ Pick" }, line("img02.jpg") ?? "no tags")
        let read = DispatchSemaphore(value: 0)
        viewer.readTags = { url in
            if url.lastPathComponent == "img02.jpg" { _ = read.wait(timeout: .now() + 30) }
            return FileOperations.tags(of: url)
        }
        let before = RenameHold(before: "img02.jpg"), after = RenameHold(after: "img02.jpg")
        defer {
            before.release()
            after.release()
            read.signal()
        }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { before.isReached }, "the batch did not come to it")
        viewer.perform(.rate(3))
        before.release()
        XCTAssertTrue(spin(20) { after.isReached }, "it was not renamed")
        read.signal()
        XCTAssertTrue(spin(20) { (self.property(viewer, "tagReadSerials") as [URL: Int]?)?.isEmpty == true }, "no tags read")
        after.release()
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), ["W1.jpg", "W2.jpg", "W3.jpg"])
        XCTAssertTrue(spin(20) { line("W3.jpg") == "★★★ ⚑ Pick" }, line("W3.jpg") ?? "no tags")
    }

    /// What is read by the name of a photo that a batch has renamed is read from the file: the image list's thumbnails, the
    /// AF point, also when the read ends after the batch's listing, and the metadata window's rows. A photo that is away then
    /// (img04) is not remembered as one that has none. So all is there again once the batch is undone, and the photos have the
    /// names they had.
    func testReadsOfPhotosABatchHasRenamedFindThem() throws {
        let listed = DispatchSemaphore(value: 0)
        let untilListed: @Sendable () -> Void = {
            _ = listed.wait(timeout: .now() + 30)
            listed.signal()
        }
        // Made from the files, none from a tier held.
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let standard = ThumbnailLoader.standard(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device))
        let maker = ThumbnailLoader.Maker(cheap: { url, _, box, sharp in
            if url.lastPathComponent == "W3.jpg" { untilListed() }
            return standard.cheap(url, nil, box, sharp)
        }, decode: standard.decode)
        let viewer = try makeViewer(thumbnailMaker: maker)
        viewer.readAFPoint = { url in
            if url.lastPathComponent == "W1.jpg" { untilListed() }
            return FileManager.default.fileExists(atPath: url.path) ? CGRect(x: 0.6, y: 0.6, width: 0.05, height: 0.05) : nil
        }
        let urls = writeSequence(5)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        XCTAssertNotNil(sharpPixels(viewer))
        viewer.perform(.next)
        XCTAssertNotNil(sharpPixels(viewer))
        func rows() -> [Bool] {
            guard let list: ImageListPanel = property(viewer, "imageList") else { return [] }
            viewer.window?.layoutIfNeeded()
            viewer.window?.displayIfNeeded()
            var rows: [Bool] = []
            list.table.enumerateAvailableRowViews { row, _ in
                let thumbnail: CALayer? = (row.view(atColumn: 0) as? ImageListCell).flatMap { self.property($0, "thumbnail") }
                rows.append(thumbnail?.contents != nil)
            }
            return rows
        }
        let hold = RenameHold(before: "img04.jpg")
        defer { hold.release() }
        var compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(20) { toastText(viewer)?.hasPrefix("AF point") == true }, toastText(viewer) ?? "no toast")
        viewer.perform(.last)
        XCTAssertNotNil(sharpPixels(viewer))
        let away = root.appendingPathComponent("away.jpg")
        try FileManager.default.moveItem(at: urls[4], to: away)
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(20) { toastText(viewer) == "No AF point recorded" }, toastText(viewer) ?? "no toast")
        viewer.perform(.imageList)
        // These files have no picture in them, and none is decoded for a photo before all those above it have had their look:
        // the third one's is held here, after it the fifth's found nothing.
        XCTAssertTrue(spin(20) { rows() == [true, true, false, false, false] }, "rows without their thumbnail: \(rows())")
        try FileManager.default.moveItem(at: away, to: urls[4])
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(20) { toastText(viewer)?.hasPrefix("AF point") == true }, toastText(viewer) ?? "no toast")
        viewer.perform(.first)
        viewer.perform(.metadata)
        XCTAssertTrue(spin(20) { viewer.metadataWindow?.report != nil }, "no metadata of a photo renamed meanwhile")
        viewer.perform(.metadata)
        viewer.perform(.zoomAFPoint)
        hold.release()
        settle(viewer, since: compared)
        XCTAssertFalse(toastText(viewer)?.hasPrefix("AF point") == true)
        listed.signal()
        XCTAssertTrue(spin(20) { toastText(viewer)?.hasPrefix("AF point") == true }, "the zoom asked for before the listing")
        XCTAssertTrue(spin(20) { rows() == [true, true, true, true, true] }, "rows without their thumbnail: \(rows())")
        compared = viewer.rescanStats.compared
        viewer.perform(.undo)
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        XCTAssertTrue(spin(20) { rows() == [true, true, true, true, true] }, "rows without their thumbnail: \(rows())")
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(20) { toastText(viewer)?.hasPrefix("AF point") == true }, toastText(viewer) ?? "no toast")
        viewer.perform(.imageList)
    }

    /// `A.JPG`, dark, and `B.JPG`, light and larger, that swap names by three renames: so `A.JPG` is the light one until three
    /// undos, each with its listing. Returns the light one's file ID.
    private func openSwapped(_ viewer: ViewerWindowController) throws -> UInt64 {
        writeImage(folder.appendingPathComponent("A.JPG"), width: 600, height: 400, gray: 0.1)
        let light = writeImage(folder.appendingPathComponent("B.JPG"), width: 720, height: 400, gray: 0.9)
        let id = FileOperations.imageFile(at: light).fileID
        openAndWait(viewer, [folder.appendingPathComponent("A.JPG")])
        for (name, new) in [("A.JPG", "X"), ("B.JPG", "A"), ("X.JPG", "B")] { rename(viewer, name, as: new) }
        show(viewer, "A.JPG")
        XCTAssertEqual(viewer.pipeline.currentFile?.fileID, id)
        XCTAssertNotNil(sharpPixels(viewer))
        return id
    }

    /// Three times `action` (an undo, a redo), each with its listing, after which the light photo is listed as `name`.
    private func threeTimes(_ action: Action, _ viewer: ViewerWindowController, _ light: UInt64, is name: String, line: UInt = #line) {
        for _ in 0..<3 {
            viewer.perform(action)
            XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && FileActions.renamesInFlight.isEmpty }, "no listing", line: line)
        }
        XCTAssertEqual(names(viewer), ["A.JPG", "B.JPG"], toastText(viewer) ?? "", line: line)
        XCTAssertEqual(viewer.pipeline.files.first { $0.fileID == light }?.name, name, line: line)
    }

    /// The image list decodes a photo for its row once nothing else runs, and undone renames can be listed until then: that
    /// decode opens the photo that has the name now, whose picture is not the row's.
    func testNoRowShowsThePhotoThatGotTheNameWhileItsDecodeWaited() throws {
        let isFirst = Locked(true), go = DispatchSemaphore(value: 0)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let standard = ThumbnailLoader.standard(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device))
        let viewer = try makeViewer(thumbnailMaker: ThumbnailLoader.Maker(cheap: { url, _, box, sharp in
            standard.cheap(url, nil, box, sharp)  // none from a tier held
        }, decode: { url, box in
            var isHeld = false
            isFirst.mutate { (isHeld, $0) = ($0, false) }
            if isHeld { _ = go.wait(timeout: .now() + 30) }
            return standard.decode(url, box)
        }))
        let light = try openSwapped(viewer)
        viewer.perform(.imageList)
        XCTAssertTrue(spin(20) { !isFirst.value }, "no photo is decoded for its row")
        threeTimes(.undo, viewer, light, is: "B.JPG")
        go.signal()
        let list: ImageListPanel = try XCTUnwrap(property(viewer, "imageList"))
        func rows() -> [String] {
            viewer.window?.layoutIfNeeded()
            viewer.window?.displayIfNeeded()
            var rows: [String] = []
            list.table.enumerateAvailableRowViews { row, _ in
                let thumbnail: CALayer? = (row.view(atColumn: 0) as? ImageListCell).flatMap { self.property($0, "thumbnail") }
                guard let contents = thumbnail?.contents else { return rows.append("none") }
                var pixel = [UInt8](repeating: 0, count: 4)
                let image = contents as! CGImage
                let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))  // its corner
                rows.append(pixel[0] > 128 ? "light" : "dark")
            }
            return rows
        }
        XCTAssertTrue(spin(20) { rows().count == 2 && !rows().contains("none") }, "\(rows())")
        XCTAssertEqual(rows(), ["dark", "light"], "A.JPG and B.JPG")
        viewer.perform(.imageList)
    }

    /// What is read by a photo's name while undone renames are listed, its AF point and the metadata window's rows, may be another
    /// photo's: it is not shown, nor remembered for when the photo has that name again (a redo).
    func testWhatIsReadOfANameThatAnotherPhotoGotIsNotThePhotos() throws {
        let viewer = try makeViewer()
        let light = try openSwapped(viewer)
        let isHeld = Locked(true), begun = Locked(0), go = DispatchSemaphore(value: 0)
        let hold: @Sendable () -> Void = {
            guard isHeld.value else { return }
            begun.mutate { $0 += 1 }
            _ = go.wait(timeout: .now() + 30)
        }
        viewer.readAFPoint = { url in
            hold()
            return FileOperations.imageFile(at: url).fileID == light ? CGRect(x: 0.6, y: 0.6, width: 0.05, height: 0.05) : nil
        }
        viewer.perform(.metadata)
        let window = try XCTUnwrap(viewer.metadataWindow)
        XCTAssertTrue(spin(10) { window.shownFile?.fileID == light })
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { window.shownFile != nil && window.shownFile?.fileID != light })
        viewer.metadataQuietTime = 0.05
        var shown: [String] = []
        window.read = { file in
            hold()
            let isLight = FileOperations.imageFile(at: file.url).fileID == light
            return MetadataReport(sections: [.init("EXIF", [.init("Lens Model", isLight ? "light" : "dark")])])
        }
        viewer.perform(.previous)
        XCTAssertNotNil(sharpPixels(viewer))
        XCTAssertTrue(spin(10) { begun.value == 1 }, "the window does not read")
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { begun.value == 2 }, "the AF point is not read")
        viewer.metadataQuietTime = 1.5  // the pause after which the window is asked for the photo anew
        threeTimes(.undo, viewer, light, is: "B.JPG")
        isHeld.mutate { $0 = false }
        for _ in 0..<2 { go.signal() }
        XCTAssertTrue(spin(20) {
            if let lens = window.report?.sections.first?.fields.first?.value, shown.last != lens { shown.append(lens) }
            return shown.last == "light" && window.shownFile?.name == "B.JPG"
        }, "\(shown)")
        XCTAssertFalse(shown.contains("dark"), "the window showed the other photo's: \(shown)")
        XCTAssertEqual(begun.value, 2)
        threeTimes(.redo, viewer, light, is: "A.JPG")
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        viewer.perform(.previous)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "A.JPG")
        // And one that ends after a listing with the new name of another photo is read again for the zoom that waits for it.
        isHeld.mutate { $0 = true }
        beforeTheListing(viewer, [.batch(.picks, .rename("P"))]) { viewer.perform(.zoomAFPoint) }
        XCTAssertEqual(names(viewer), ["A.JPG", "P.JPG"])
        XCTAssertTrue(spin(10) { begun.value == 3 }, "the other photo's answer was remembered: \(toastText(viewer) ?? "")")
        isHeld.mutate { $0 = false }
        go.signal()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("AF point") == true }, toastText(viewer) ?? "no toast")
        viewer.perform(.metadata)
    }

    /// A shuffled slideshow holds the listing until it stops: it does not begin while the photos have names that are not
    /// listed yet, under which it would find none of them.
    func testAShuffledSlideshowWaitsForTheNewNames() throws {
        let viewer = try makeViewer(toml: "[slideshow]\nshuffle = true\ninterval = 60\n")
        let urls = writeSequence(4)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        beforeTheListing(viewer, [.batch(.picks, .rename("W{index}"))]) {
            viewer.perform(.slideshow)
            XCTAssertEqual(self.toastText(viewer), waits)
            XCTAssertFalse(viewer.isSlideshowPlaying)
        }
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        viewer.perform(.slideshow)
    }

    /// In a folder with subfolders, F2 lists the photo's folder again, not every one of them; its undo too.
    func testARenameInATreeListsItsFolderAlone() throws {
        let viewer = try makeViewer()
        for name in ["Card A", "Card B", "Card C"] {
            let directory = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            writeSequence(2, in: directory, prefix: "a")
        }
        openAndWait(viewer, [folder], file: "a00.jpg")
        XCTAssertTrue(spin(20) { self.names(viewer).count == 6 && !viewer.isListingPendingForTests })
        // The folder events of the photos above may come late, and would have their folders listed with the renamed one's.
        // Events come in order: with this file's all of them are in. (Another of its own may follow, for the same folder.)
        let last = folder.appendingPathComponent("Card B/last.jpg")
        XCTAssertTrue(FileManager.default.createFile(atPath: last.path, contents: nil))
        XCTAssertTrue(spin(60) { self.names(viewer).count == 7 && !viewer.isListingAgainForTests })
        viewer.perform(.jump(2))
        for (action, name) in [(Action.rename("W"), "W.jpg"), (.undo, "a00.jpg")] {
            let serial = viewer.lastSetRescan.serial
            viewer.perform(action)
            XCTAssertTrue(spin(20) { viewer.lastSetRescan.serial > serial && !viewer.isRunningFileOperation })
            XCTAssertEqual(viewer.lastSetRescan.listed.count, 1, "\(action.id) listed \(viewer.lastSetRescan.listed)")
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name)
            XCTAssertEqual(viewer.pipeline.currentFile?.url.deletingLastPathComponent().lastPathComponent, "Card B")
        }
        // Also when it ends while the folder is being listed for something else.
        let there = folder.appendingPathComponent("Card B", isDirectory: true)
        for i in 0..<3000 { FileManager.default.createFile(atPath: there.appendingPathComponent("x\(i).jpg").path, contents: nil) }
        func inFlight() -> Bool { property(viewer, "rescanInFlight") ?? false }
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count == 3007 && !inFlight() })
        spin(0.5)
        try Data("new".utf8).write(to: there.appendingPathComponent("y.jpg"))
        XCTAssertTrue(spin(20, until: inFlight))
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "W.jpg" && viewer.pipeline.files.count == 3008 && !inFlight() })
        XCTAssertEqual(viewer.lastSetRescan.listed.count, 1, "listed \(viewer.lastSetRescan.listed)")
    }

    /// The order changes while a photo is renamed, and a folder of the set is being listed as the rename begins: every folder
    /// is listed in the new order once it ends, not the photo's alone.
    func testAnOrderChangedDuringARenameReachesEveryFolder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"name-desc\"\n")
        let cards = ["Card A", "Card B"].map { folder.appendingPathComponent($0, isDirectory: true) }
        for (card, prefix) in zip(cards, ["a", "b"]) { writeSequence(3, in: card, prefix: prefix) }
        openAndWait(viewer, [folder], file: "a02.jpg")
        XCTAssertTrue(spin(20) { self.names(viewer) == ["a02.jpg", "a01.jpg", "a00.jpg", "b02.jpg", "b01.jpg", "b00.jpg"] })
        spin(0.5)
        viewer.perform(.jump(3))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b02.jpg")
        func inFlight() -> Bool { property(viewer, "rescanInFlight") ?? false }
        let hold = RenameHold(before: "b02.jpg")
        defer { hold.release() }
        // Another app saved a photo into card B.
        writeImage(cards[1].appendingPathComponent("b03.jpg"), width: 600, height: 400, gray: 0.5)
        viewer.rescanFolder()
        XCTAssertTrue(inFlight())
        viewer.perform(.rename("W"))
        var config = AppConfig.default
        config.sort = .name
        viewer.apply(config)
        XCTAssertTrue(spin(20) { hold.isReached })
        XCTAssertTrue(spin(20) { !inFlight() }, "listed again while the photo is renamed")
        hold.release()
        let expected = ["a00.jpg", "a01.jpg", "a02.jpg", "b00.jpg", "b01.jpg", "b03.jpg", "W.jpg"]
        XCTAssertTrue(spin(20) { self.names(viewer) == expected }, "\(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "W.jpg")
    }

    // MARK: What stays on screen

    /// A photo looked at closely stays as it is, zoomed, moved and turned, when it is renamed, when that is undone and when
    /// a batch it is part of ends; in every pane of compare mode too.
    func testTheViewStaysThroughRenames() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3, width: 2400, height: 1600)
        try pick(urls)
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        _ = sharpPixels(viewer)
        func view(_ renderers: [Renderer]) -> [Double] {
            renderers.flatMap { [$0.effectiveScale, $0.centerInPicture.x, $0.centerInPicture.y, Double($0.quarterTurns)] }
        }
        func check(_ renderers: [Renderer], _ shown: () -> [String?], _ steps: [(Action, [String])], line: UInt = #line) {
            var looked = view(renderers)
            XCTAssertTrue(spin(10) {  // until the zoom has settled
                defer { looked = view(renderers) }
                spin(0.2)
                return looked == view(renderers)
            }, line: line)
            for (action, names) in steps {
                let compared = viewer.rescanStats.compared
                viewer.perform(action)
                settle(viewer, since: compared, line: line)
                XCTAssertTrue(spin(10) { shown() == names }, "\(shown())", line: line)
                spin(0.2)
                for (now, before) in zip(view(renderers), looked) { XCTAssertEqual(now, before, accuracy: 1e-6, "\(action)", line: line) }
            }
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.zoomSet(3))
        viewer.perform(.panEdge(.right))
        check([renderer(viewer)], { [viewer.displayedFile?.name] },
              [(.rename("W"), ["W.jpg"]), (.undo, ["img01.jpg"]), (.batch(.picks, .rename("V{index}")), ["V2.jpg"])])
        viewer.perform(.compare(2))
        let panes = try XCTUnwrap(viewer.comparePanesForTests)
        XCTAssertTrue(spin(10) { panes.panes.allSatisfy { $0.renderer.image.map { $0.tier >= .screen } ?? false } })
        viewer.perform(.zoomSet(2))
        viewer.perform(.panEdge(.left))
        check(panes.panes.map(\.renderer), { panes.panes.map { $0.file?.name } },
              [(.rename("V2a"), ["V2a.jpg", "V3.jpg"]), (.undo, ["V2.jpg", "V3.jpg"]), (.undo, ["img01.jpg", "img02.jpg"])])
        XCTAssertTrue(panes.panes.allSatisfy { $0.renderer.image != nil })
    }

    // MARK: What is said

    /// JPEGs opened as files stand for themselves (#91): their RAWs keep the names they have, which the batch's sheet and
    /// the toasts say.
    func testTheRAWsOfJPEGsOpenedAsFilesKeepTheirNamesAndTheToastSaysSo() throws {
        let viewer = try makeViewer()
        let jpegs = [try writePair("A"), try writePair("B")]
        let before = listing()
        try pick(jpegs)
        openAndWait(viewer, jpegs)
        waitForTags(viewer)
        viewer.perform(.rename("V"))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["V.JPG", "B.JPG"] })
        XCTAssertEqual(toastText(viewer), "Renamed to V.JPG · ⌘Z · A.CR3 keeps its name")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG"] })
        XCTAssertEqual(toastText(viewer), "Undo: Rename to V.JPG", "back beside its RAW")
        viewer.answerRename = { question in
            XCTAssertTrue(question.informative.contains("the RAW beside a JPEG opened on its own keeps its name"), question.informative)
            return "W{index}"
        }
        viewer.perform(.batch(.picks, .rename(nil)))
        XCTAssertTrue(spin(20) { self.names(viewer) == ["W1.JPG", "W2.JPG"] })
        XCTAssertEqual(toastText(viewer), "Renamed 2 picks · A.CR3 keeps its name (+1 more) · ⌘Z")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.names(viewer) == ["A.JPG", "B.JPG"] })
        XCTAssertEqual(listing(), before)
    }

    /// A photo whose RAW cannot follow and whose JPEG cannot go back any more is split: the toast says that alone, the set
    /// lists its files as they are, and the next undo puts them together.
    func testASplitPhotoIsListedAsItIsAndPutTogetherByUndo() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [try writePair("A")])
        let locked = [folder.appendingPathComponent("W.JPG"), folder.appendingPathComponent("A.CR3")]
        defer { for url in locked + [folder.appendingPathComponent("A.JPG")] { chflags(url.path, 0) } }
        FileOperations.beforeRenaming = { url, _ in
            guard url.lastPathComponent == "A.CR3" else { return }
            for url in locked { chflags(url.path, UInt32(UF_IMMUTABLE)) }
        }
        viewer.perform(.rename("W"))
        idle(viewer)
        FileOperations.beforeRenaming = nil
        XCTAssertEqual(toastText(viewer), "Cannot rename A.CR3: Operation not permitted (it is locked) (A.JPG is split: "
                       + "W.JPG could not be renamed back, undo tries again)")
        XCTAssertEqual(listing(), ["A.CR3", "A.xmp", "W.JPG"])
        XCTAssertTrue(spin(20) { self.pairs(viewer) == ["A.CR3 + A.xmp", "W.JPG"] }, "\(pairs(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "W.JPG")
        for url in locked { chflags(url.path, 0) }
        viewer.perform(.undo)
        idle(viewer)
        XCTAssertEqual(listing(), ["A.CR3", "A.JPG", "A.xmp"])
        XCTAssertTrue(spin(20) { self.pairs(viewer) == ["A.JPG + A.CR3 + A.xmp"] }, "\(pairs(viewer))")
    }

    // MARK: The sheet

    /// Return on the name as it is renames nothing, even where a rename would change it (`:` becomes `-`). The answer is for
    /// the photo that was asked about, under the name another app gave it meanwhile, and says so when that one is gone.
    func testTheSheetsAnswerIsForItsPhoto() throws {
        let viewer = try makeViewer()
        let odd = writeImage(folder.appendingPathComponent("a:b .jpg"), width: 600, height: 400, gray: 0.4)
        writeImage(folder.appendingPathComponent("c.jpg"), width: 600, height: 400, gray: 0.6)
        openAndWait(viewer, [odd])
        viewer.answerRename = { $0.text }
        viewer.perform(.rename(nil))
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertEqual(listing(), ["a:b .jpg", "c.jpg"])

        viewer.answerRename = { [unowned self, unowned viewer] _ in
            try? FileManager.default.moveItem(at: odd, to: folder.appendingPathComponent("z.jpg"))
            XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "z.jpg" })
            return "W"
        }
        viewer.perform(.rename(nil))
        idle(viewer)
        XCTAssertEqual(listing(), ["W.jpg", "c.jpg"])
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "W.jpg" })

        viewer.answerRename = { [unowned self, unowned viewer] _ in
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("W.jpg"))
            XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "c.jpg" })
            return "V"
        }
        viewer.perform(.rename(nil))
        XCTAssertEqual(toastText(viewer), "Nothing renamed: another photo is on screen now")
        idle(viewer)
        XCTAssertEqual(listing(), ["c.jpg"])
    }

    /// A batch's sheet stays up while the folder changes: once it is answered, the picks are looked for again, and when none is
    /// left that is said.
    func testTheBatchSheetsAnswerIsForThePicksThereAreThen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        try pick([urls[0]])
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.answerRename = { [unowned viewer] _ in
            viewer.perform(.flag("none"))
            return "W{index}"
        }
        viewer.perform(.batch(.picks, .rename(nil)))
        XCTAssertEqual(toastText(viewer), "No picks: P picks the photo on screen")
        idle(viewer)
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
    }

    /// A name with braces is asked for as a template that gives it back: accepted as it is, or with a word more.
    func testANameWithBracesIsKept() throws {
        let viewer = try makeViewer()
        let url = writeImage(folder.appendingPathComponent("{3F25}.jpg"), width: 600, height: 400, gray: 0.4)
        openAndWait(viewer, [url])
        viewer.answerRename = { question in
            XCTAssertTrue(question.informative.contains("{{ and }}"), question.informative)
            return question.text + " edited"
        }
        viewer.perform(.rename(nil))
        idle(viewer)
        XCTAssertEqual(listing(), ["{3F25} edited.jpg"])
    }

    /// The sheet's field takes the standard editing keys, which no menu item sends it: ⌘A selects, ⌘V ⌘X ⌘C go to its
    /// editor (one that stands in, so that the pasteboard is left alone), ⌘Z undoes.
    func testTheSheetsFieldTakesTheEditingKeys() throws {
        final class Editor: NSTextView {
            var done: [String] = []
            override func cut(_ sender: Any?) { done.append("cut") }
            override func copy(_ sender: Any?) { done.append("copy") }
            override func paste(_ sender: Any?) { done.append("paste") }
        }
        final class Delegate: NSObject, NSWindowDelegate {
            let editor = Editor(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { editor }
        }
        // Never ordered in.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let delegate = Delegate()
        delegate.editor.isFieldEditor = true
        delegate.editor.allowsUndo = true
        window.delegate = delegate
        let field = SheetTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = "IMG_0042"
        window.contentView?.addSubview(field)
        func press(_ code: Int, _ character: String, _ modifiers: NSEvent.ModifierFlags = .command) -> Bool {
            window.performKeyEquivalent(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: UInt16(code))!)
        }
        XCTAssertFalse(press(kVK_ANSI_V, "v"), "the field is not being edited")
        XCTAssertTrue(window.makeFirstResponder(field))
        delegate.editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(press(kVK_ANSI_A, "a"))
        XCTAssertEqual(delegate.editor.selectedRange(), NSRange(location: 0, length: 8))
        XCTAssertTrue(press(kVK_ANSI_V, "v"))
        XCTAssertTrue(press(kVK_ANSI_X, "x"))
        XCTAssertTrue(press(kVK_ANSI_C, "c"))
        XCTAssertEqual(delegate.editor.done, ["paste", "cut", "copy"])
        delegate.editor.insertText("W", replacementRange: NSRange(location: 0, length: 8))
        XCTAssertEqual(delegate.editor.string, "W")
        XCTAssertTrue(press(kVK_ANSI_Z, "z"))
        XCTAssertEqual(delegate.editor.string, "IMG_0042")
        XCTAssertFalse(press(kVK_ANSI_B, "b"))
        window.makeFirstResponder(nil)
        window.close()
    }
}
