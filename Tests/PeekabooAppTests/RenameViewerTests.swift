import AppKit
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Renaming on a headless viewer (#125): the photo on screen in the rename sheet (a test answers it; none is shown), or
/// the picks with one template, in the background, with their RAW and sidecars (#107). Never over another file; one undo
/// puts every name back; the photo on screen stays on screen under its new name with what is decoded of it, the picks
/// stay picks, and the folder is listed once at the end.
final class RenameViewerTests: ViewerTestCase {
    override func tearDown() {
        FileOperations.beforeRenaming = nil
        super.tearDown()
        FolderScanner.order = .name
        FolderScanner.captures = nil
    }

    /// Holds a batch as it is about to rename the photo of a name (`FileOperations.beforeRenaming`), on its thread.
    private final class Hold: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)

        init(before name: String) {
            FileOperations.beforeRenaming = { [self] url, _ in
                guard url.lastPathComponent == name else { return }
                FileOperations.beforeRenaming = nil
                reached.signal()
                _ = go.wait(timeout: .now() + 30)
            }
        }

        var isReached: Bool { reached.wait(timeout: .now()) == .success }
        func release() { go.signal() }
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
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
        XCTAssertTrue(spin(10) { toastText(viewer) == "img02.jpg: img03.jpg is taken" }, toastText(viewer) ?? "no toast")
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
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg and img02.jpg would both be same.jpg · {index} numbers them")
        viewer.perform(.batch(.picks, .rename("img{index:2}")))
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        XCTAssertEqual(toastText(viewer), "Nothing renamed: img00.jpg: img01.jpg is taken")
        // Another shot's RAW would become the photo's: its stem is taken too.
        try Data("raw".utf8).write(to: folder.appendingPathComponent("other.CR3"))
        XCTAssertTrue(spin(10) { self.names(viewer).contains("other.CR3") })
        viewer.perform(.rename("other"))
        XCTAssertTrue(spin(10) { toastText(viewer) == "img00.jpg: the name other is taken by other.CR3" }, toastText(viewer) ?? "")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("other.CR3"))
        XCTAssertTrue(spin(10) { !self.names(viewer).contains("other.CR3") })
        XCTAssertEqual(listing(), urls.map(\.lastPathComponent))
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent))
        spin(0.2)
        XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, 4)
    }

    /// Decodes nothing but `first` and the previews of the photos after `second` until `release`, then what it is asked
    /// for, and counts what is no longer there.
    private final class HeldDecoder: ImageDecoder, @unchecked Sendable {
        private let lock = NSCondition()
        private var held = true
        private var missing = 0
        private var screens: [String] = []
        private let first: String, second: String
        private let decoder = ImageIODecoder()

        init(first: String, second: String) { (self.first, self.second) = (first, second) }

        var missed: Int { lock.withLock { missing } }
        /// The names whose screen tier it was asked for.
        var screenDecodes: [String] { lock.withLock { screens } }
        func release() { lock.withLock { held = false; lock.broadcast() } }

        func probe(_ url: URL) throws -> ImageInfo { try decoder.probe(url) }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            lock.lock()
            let name = url.lastPathComponent
            while held, name != first, tier != .preview || name == second { lock.wait() }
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
        let urls = writeSequence(6)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        defer { decoder.release() }
        waitForTags(viewer)
        XCTAssertTrue(spin(10) { viewer.pipeline.best(for: viewer.pipeline.files[2]) != nil }, "no preview")
        let hold = Hold(before: "img05.jpg")
        defer { hold.release() }
        let compared = viewer.rescanStats.compared
        viewer.perform(.batch(.picks, .rename("W{index:2}")))
        XCTAssertTrue(spin(20) { hold.isReached })
        viewer.perform(.next)
        decoder.release()
        XCTAssertTrue(spin(20) { decoder.missed >= 2 && self.hudMessage(viewer) != nil }, "nothing was decoded meanwhile")
        hold.release()
        settle(viewer, since: compared)
        XCTAssertEqual(names(viewer), (1...6).map { String(format: "W%02d.jpg", $0) })
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "W02.jpg")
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
        let pressure = MemoryPressureEvents()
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
        try pressure.skipIfAny(dropping: "the photo's pixels")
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
        viewer.perform(.undo)
        watch(until: ["f.jpg", "e.jpg", "d.jpg", "c.jpg", "b.jpg", "a.jpg"])
        XCTAssertEqual(shown.count, 3, "the photo jumped: \(shown)")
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
        let hold = Hold(before: "b.nef")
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

    // MARK: The sheet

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
