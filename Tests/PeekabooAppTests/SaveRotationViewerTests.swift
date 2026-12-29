import AppKit
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The rotation on screen saved into the JPEG (#126), on a headless viewer: the picture stays as it is on screen, the view's
/// rotation is the file's from then on, nothing is decoded again, and one undo takes both back.
final class SaveRotationViewerTests: ViewerTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        FileOperations.beforeRewriting = nil
        FileOperations.trashFolder = nil
        super.tearDown()
        FolderScanner.pairsRawJPEG = true
        FolderScanner.order = .name
        FolderScanner.captures = nil
    }

    /// JPEGs `a.jpg`, `b.jpg`, …, 900 × 600, with an EXIF orientation of up, or with none at all (`bare`).
    @discardableResult
    private func write(_ count: Int, bare: Bool = false) throws -> [URL] {
        try (0..<count).map { i in
            let url = writeImage(folder.appendingPathComponent("\(Character(UnicodeScalar(97 + i)!)).jpg"), width: 900, height: 600,
                                 gray: CGFloat(i) / 10 + 0.1, properties: [kCGImagePropertyOrientation: 1])
            if bare { try strip(url) }
            return url
        }
    }

    /// Without its metadata.
    private func strip(_ url: URL) throws {
        let bytes = [UInt8](try Data(contentsOf: url))
        var at = 2, kept: [UInt8] = [0xFF, 0xD8]
        while bytes[at + 1] != 0xDA {
            let next = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if bytes[at + 1] != 0xE1 { kept += bytes[at..<next] }
            at = next
        }
        try Data(kept + bytes[at...]).write(to: url)
    }

    private func orientation(_ url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
    }

    /// What the view shows, but for the HUD, which names the photo's size.
    private struct Picture: Equatable, CustomStringConvertible {
        let width: Int
        let bytes: [UInt8]
        var description: String { "\(width) × \(bytes.count / width / 4)" }
    }

    private func picture(_ viewer: ViewerWindowController, _ renderer: Renderer? = nil) throws -> Picture {
        let texture = try XCTUnwrap((renderer ?? self.renderer(viewer)).renderOffscreen(format: .bgra8Unorm))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&bytes, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        return Picture(width: texture.width, bytes: bytes)
    }

    /// The photo on screen (one of the first) and those near it are decoded, the third one ahead too, which waits until the user
    /// rests (#262), and its pyramid is built.
    private func settle(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) {
            viewer.pipeline.files.prefix(4).allSatisfy { viewer.pipeline.best(for: $0)?.tier ?? .preview >= .screen }
                && viewer.pipeline.isDecodingDone
                && (viewer.comparePanesForTests?.renderers ?? [self.renderer(viewer)]).allSatisfy { renderer in
                    renderer.image.map { renderer.isPyramidComplete(for: $0) } == true
                }
        }, "not decoded", line: line)
        if hud(viewer).drawsInfo { viewer.perform(.hudHide) }
        spin(0.3)
    }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation }, "it did not end", line: line)
    }

    /// Of `file` as it is on the disk by now.
    private func isUpToDate(_ viewer: ViewerWindowController, _ url: URL) -> Bool {
        viewer.pipeline.files.first { $0.url == url }.flatMap { FileStamp($0) } == FileStamp.read(url)
    }

    // MARK: On screen

    /// In place: the same picture and the same pixels before and after, through an undo and a redo, no decode and no listing.
    func testThePictureStaysAndNothingIsDecodedAgain() throws {
        for zoomed in [false, true] {
            let viewer = try makeViewer(), urls = try write(3), url = urls[1]
            openAndWait(viewer, [url])
            settle(viewer)
            // The viewer looks at a photo written moments ago again and again: it must not take the new file for another app's.
            FileOperations.beforeRewriting = { step in
                if step == "sync" { usleep(700_000) }
                return nil
            }
            let before = try Data(contentsOf: url), renderer = renderer(viewer)
            viewer.perform(.rotateClockwise)
            viewer.perform(.flipHorizontal)
            if zoomed {
                viewer.perform(.zoomSet(2))
                viewer.perform(.panEdge(.left))
                spin(1)
            }
            let turn = renderer.userOrientation, picture = try picture(viewer)
            XCTAssertNotEqual(turn, .up)
            let decodes = viewer.pipeline.stats.decodes, compared = viewer.rescanStats.compared, pixels = renderer.image?.pixels
            let view = renderer.sharedView

            func check(_ state: String, user: CGImagePropertyOrientation, file: CGImagePropertyOrientation, line: UInt = #line) throws {
                XCTAssertEqual(renderer.userOrientation, user, state, line: line)
                XCTAssertEqual(renderer.image?.orientation, file, state, line: line)
                XCTAssertEqual(orientation(url), Int(file.rawValue), state, line: line)
                XCTAssertEqual(try self.picture(viewer), picture, state, line: line)
                XCTAssertEqual(renderer.sharedView, view, state, line: line)
                XCTAssertTrue(isUpToDate(viewer, url), state, line: line)
                XCTAssertEqual(viewer.pipeline.currentFile.flatMap { viewer.pipeline.info(for: $0) }?.orientation, file, state, line: line)
            }
            viewer.perform(.saveRotation)
            XCTAssertEqual(renderer.userOrientation, turn, "in the background")
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Rotation saved · ⌘Z")
            try check("saved", user: .up, file: turn)
            viewer.perform(.undo)
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Undo: Save Rotation")
            try check("undone", user: turn, file: .up)
            XCTAssertEqual(try Data(contentsOf: url), before)
            viewer.perform(.redo)
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Redo: Save Rotation")
            try check("redone", user: .up, file: turn)

            spin(1)
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
            XCTAssertEqual(viewer.rescanStats.compared, compared, "the folder was listed again")
            XCTAssertTrue(renderer.image?.pixels === pixels)

            // Another photo and back: as the file is.
            viewer.perform(.next)
            viewer.perform(.previous)
            XCTAssertEqual(renderer.userOrientation, .up)
            XCTAssertEqual(renderer.image?.orientation, turn)
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
            viewer.window?.close()
            spin(0.05)
        }
    }

    /// A file that grows is another file in the folder, which is listed for the write alone, and the listing finds what the viewer
    /// knows. The write changes the folder twice (a hidden file, which then takes the photo's name): one listing, or two when more
    /// than 50 ms lie between them, as on a slow disk.
    func testAPhotoWithoutAnOrientationIsListedForTheWriteAlone() throws {
        defer { FileOperations.beforeRewriting = nil }
        for isSlow in [false, true] {
            let viewer = try makeViewer(), urls = try write(3, bare: true), url = urls[0]
            try FileOperations().setTags(FileOperations.Tags(names: ["Red", "★★★"], label: 6), of: url)
            openAndWait(viewer, [url])
            settle(viewer)
            viewer.perform(.rotateCounterClockwise)
            let picture = try picture(viewer), decodes = viewer.pipeline.stats.decodes, compared = viewer.rescanStats.compared
            FileOperations.beforeRewriting = {
                if isSlow, $0 == "rename" { usleep(200_000) }
                return nil
            }
            viewer.perform(.saveRotation)
            done(viewer)
            spin(2)
            XCTAssertEqual(orientation(url), 8)
            XCTAssertEqual(try self.picture(viewer), picture)
            XCTAssertTrue(isUpToDate(viewer, url))
            XCTAssertLessThanOrEqual(viewer.rescanStats.compared, compared + 2, "slow \(isSlow)")
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
            XCTAssertEqual(FileOperations.tags(of: url).names, ["Red", "★★★"])
            viewer.window?.close()
            spin(0.05)
        }
    }

    /// In a folder with subfolders (one stream of events, #120) and in a set of several, the photo's folder is listed for the
    /// events of the write at most: the viewer knows the photo as it is by then.
    func testInATreeItsFolderIsListedForTheEventsAlone() throws {
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(2, in: other, prefix: "x", width: 300, height: 200)
        writeSequence(2, in: folder.appendingPathComponent("sub", isDirectory: true), prefix: "s", width: 300, height: 200)
        for (bare, opened) in [(false, [folder!]), (true, [folder!]), (false, [folder!, other])] {
            let urls = try write(3, bare: bare), viewer = try makeViewer()
            spin(1)  // what was written now is told before the open
            openAndWait(viewer, opened, file: "a.jpg")
            XCTAssertTrue(spin(20) { !viewer.isListingAgainForTests && viewer.pipeline.files.count >= 5 })
            settle(viewer)
            spin(2)
            let renderer = renderer(viewer)
            viewer.perform(.rotateClockwise)
            let picture = try picture(viewer), decodes = viewer.pipeline.stats.decodes, compared = viewer.rescanStats.compared
            viewer.perform(.saveRotation)
            done(viewer)
            spin(3)
            XCTAssertEqual(orientation(urls[0]), 6)
            // One listing, as a rule: a tree's stream may tell of one write in two parts, 50 ms apart.
            XCTAssertLessThanOrEqual(viewer.rescanStats.compared, compared + (opened.count == 1 ? 2 : 1), "\(bare) \(opened.count)")
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes, "\(bare) \(opened.count)")
            XCTAssertEqual(try self.picture(viewer), picture)
            XCTAssertEqual(renderer.userOrientation, .up)
            XCTAssertTrue(isUpToDate(viewer, urls[0]))
            viewer.window?.close()
            spin(0.05)
        }
    }

    /// The user went on, or turned the photo again, while the file was written.
    func testWhatTheUserDoesMeanwhileStays() throws {
        let viewer = try makeViewer(), urls = try write(3)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        let renderer = renderer(viewer), go = DispatchSemaphore(value: 0)
        FileOperations.beforeRewriting = { step in
            if step == "sync" { _ = go.wait(timeout: .now() + 20) }
            return nil
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        viewer.perform(.rotateClockwise)
        viewer.perform(.flipHorizontal)
        let turned = try picture(viewer)
        viewer.perform(.saveRotation)
        XCTAssertEqual(toastText(viewer), "Still saving the rotation of a.jpg: wait for it to finish")
        go.signal()
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 6)
        XCTAssertEqual(try picture(viewer), turned)
        XCTAssertNotEqual(renderer.userOrientation, .up)
        go.signal()
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(renderer.userOrientation, .up)
        XCTAssertEqual(orientation(urls[0]), renderer.image.map { Int($0.orientation.rawValue) })
        XCTAssertEqual(try picture(viewer), turned)

        viewer.perform(.rotateClockwise)
        let last = try picture(viewer), decodes = viewer.pipeline.stats.decodes
        viewer.perform(.saveRotation)
        viewer.perform(.next)
        spin(0.2)
        go.signal()
        done(viewer)
        XCTAssertEqual(viewer.displayedFile?.name, "b.jpg")
        XCTAssertEqual(renderer.userOrientation, .up)
        XCTAssertEqual(renderer.image?.orientation, .up, "the photo on screen is another")
        viewer.perform(.previous)
        XCTAssertEqual(renderer.image.map { Int($0.orientation.rawValue) }, orientation(urls[0]))
        XCTAssertEqual(try picture(viewer), last)
        XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
    }

    /// A photo left and shown again before its file is written has no rotation of the view's any more: it turns to how its file has
    /// it then, on a save, an undo and a redo alike, and there is nothing left to save.
    func testAPhotoShownAgainMeanwhileTurnsWithItsFile() throws {
        for compared in [false, true] {
            let viewer = try makeViewer(), urls = try write(3)
            openAndWait(viewer, [urls[0]])
            settle(viewer)
            if compared {
                viewer.perform(.compare(2))
                XCTAssertTrue(spin(20) {
                    viewer.comparePanesForTests?.renderers.allSatisfy { $0.image?.tier ?? .preview >= .screen } == true
                })
                settle(viewer)
            }
            func shown() throws -> Renderer {
                guard let panes = viewer.comparePanesForTests else { return renderer(viewer) }
                return panes.renderers[try XCTUnwrap(panes.files.firstIndex { $0.url == urls[0] })]
            }
            let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
            FileOperations.beforeRewriting = { step in
                guard step == "sync" else { return nil }
                reached.signal()
                _ = go.wait(timeout: .now() + 20)
                return nil
            }
            let upright = try picture(viewer, shown()), decodes = viewer.pipeline.stats.decodes
            viewer.perform(.rotateClockwise)
            let turned = try picture(viewer, shown())
            XCTAssertNotEqual(upright, turned)
            for (action, toast, file) in [(Action.saveRotation, "Rotation saved · ⌘Z", 6), (.undo, "Undo: Save Rotation", 1),
                                          (.redo, "Redo: Save Rotation", 6)] {
                let state = "\(toast)\(compared ? ", compared" : "")"
                viewer.perform(action)
                XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success }, state)
                viewer.perform(.jump(2))
                spin(0.05)
                viewer.perform(.jump(-2))
                XCTAssertEqual(viewer.displayedFile?.name, "a.jpg", state)
                XCTAssertEqual(try picture(viewer, shown()), file == 6 ? upright : turned, "\(state): as the file is until then")
                let frames: Int = property(viewer, "framesRendered") ?? .max
                go.signal()
                done(viewer)
                XCTAssertEqual(toastText(viewer), toast)
                XCTAssertEqual(orientation(urls[0]), file, state)
                XCTAssertEqual(try shown().userOrientation, .up, state)
                XCTAssertEqual(try shown().image.map { Int($0.orientation.rawValue) }, file, state)
                XCTAssertEqual(try picture(viewer, shown()), file == 6 ? turned : upright, state)
                XCTAssertTrue(spin(5) { (self.property(viewer, "framesRendered") ?? 0) > frames }, "\(state): not drawn")
                XCTAssertFalse(viewer.isRunningFileOperation)
                viewer.perform(.saveRotation)
                XCTAssertEqual(toastText(viewer), "No rotation to save", state)
            }
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
            FileOperations.beforeRewriting = nil
            viewer.window?.close()
            spin(0.05)
            for url in urls { try FileManager.default.removeItem(at: url) }
        }
    }

    /// In compare mode the selected pane's photo, whose pane stays as it is; the others are not touched.
    func testInCompareMode() throws {
        let viewer = try makeViewer(), urls = try write(3)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        let panes = try XCTUnwrap(viewer.comparePanesForTests)
        XCTAssertTrue(spin(20) { panes.renderers.allSatisfy { $0.image?.tier ?? .preview >= .screen } })
        settle(viewer)
        viewer.perform(.next)
        viewer.perform(.rotateClockwise)
        let pictures = try panes.renderers.map { try picture(viewer, $0) }, decodes = viewer.pipeline.stats.decodes
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(urls.map(orientation), [1, 6, 1])
        XCTAssertEqual(panes.renderers.map(\.userOrientation), [.up, .up])
        XCTAssertEqual(panes.renderers.map { $0.image?.orientation }, [.up, .right])
        XCTAssertEqual(try panes.renderers.map { try picture(viewer, $0) }, pictures)
        viewer.perform(.undo)
        done(viewer)
        XCTAssertEqual(panes.renderers.map(\.userOrientation), [.up, .right])
        XCTAssertEqual(try panes.renderers.map { try picture(viewer, $0) }, pictures)
        viewer.perform(.saveRotation)
        done(viewer)
        viewer.perform(.escape)
        XCTAssertNil(viewer.comparePanesForTests)
        XCTAssertEqual(viewer.displayedFile?.name, "b.jpg")
        XCTAssertEqual(renderer(viewer).image?.orientation, .right)
        XCTAssertEqual(renderer(viewer).userOrientation, .up)
        XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
    }

    /// With a filter on, the whole set knows it too, what is read of it in the background first; and the photo keeps its marks.
    func testWithAFilterOn() throws {
        let viewer = try makeViewer(), urls = try write(4)
        func picks() -> Int? { (property(viewer, "picks") as PickSet?)?.count }
        for url in [urls[1], urls[2]] {
            try FileOperations().setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        openAndWait(viewer, [urls[1]])
        settle(viewer)
        XCTAssertTrue(spin(10) { picks() == 2 })
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["b.jpg", "c.jpg"])
        settle(viewer)
        viewer.perform(.rotateClockwise)
        let decodes = viewer.pipeline.stats.decodes, changed = viewer.pipeline.stats.changedOnDisk
        func isRead() -> Bool { viewer.pipeline.currentFile.flatMap { viewer.pipeline.captureIndex.metadata(of: $0) } != nil }
        XCTAssertTrue(spin(10) { isRead() })
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertTrue(spin(10) { isRead() }, "the sweep asks for the version before")
        viewer.perform(.picksOnly)
        XCTAssertEqual(viewer.pipeline.files.count, 4)
        XCTAssertTrue(isUpToDate(viewer, urls[1]))
        XCTAssertEqual(renderer(viewer).image?.orientation, .right)
        spin(0.5)
        XCTAssertEqual(picks(), 2)
        XCTAssertEqual(viewer.pipeline.stats.decodes, decodes)
        XCTAssertEqual(viewer.pipeline.stats.changedOnDisk, changed)
    }

    /// The image list makes one row again, with the photo's thumbnail as it is turned now.
    func testTheImageListMakesOneRowAgain() throws {
        let thumbnails = ThumbnailRecorder(), viewer = try makeViewer(thumbnailMaker: thumbnails.maker), urls = try write(4)
        openAndWait(viewer, [urls[1]])
        settle(viewer)
        viewer.perform(.imageList)
        let list: ImageListPanel = try XCTUnwrap(property(viewer, "imageList"))
        viewer.window?.displayIfNeeded()
        let names = urls.map(\.lastPathComponent)
        XCTAssertTrue(spin(10) { names.allSatisfy { thumbnails.count($0) == 1 } })
        let reloads = list.reloadCount
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertTrue(spin(10) {
            viewer.window?.displayIfNeeded()
            return thumbnails.count("b.jpg") == 2
        })
        spin(0.3)
        XCTAssertEqual(names.map(thumbnails.count), [1, 2, 1, 1])
        XCTAssertEqual(list.reloadCount, reloads)
        var shown: [String: String] = [:]
        list.table.enumerateAvailableRowViews { view, _ in
            if let cell = view.view(atColumn: 0) as? ImageListCell, let file = cell.file { shown[file.name] = file.version }
        }
        XCTAssertEqual(shown["b.jpg"], viewer.pipeline.files[1].version)
    }

    // MARK: What is said

    /// The JPEG of a pair alone is written, and the toast says so.
    func testOfAPairTheJPEGIsWritten() throws {
        let viewer = try makeViewer(), urls = try write(2)
        let raw = folder.appendingPathComponent("a.CR3"), sidecar = folder.appendingPathComponent("a.xmp")
        try Data("raw".utf8).write(to: raw)
        try Data("<x:xmpmeta/>".utf8).write(to: sidecar)
        let before = [FileOperations.Stamp(raw.path), FileOperations.Stamp(sidecar.path)]
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Rotation saved · a.CR3 keeps its orientation · ⌘Z")
        XCTAssertEqual(orientation(urls[0]), 6)
        XCTAssertEqual([FileOperations.Stamp(raw.path), FileOperations.Stamp(sidecar.path)], before)
        XCTAssertEqual(viewer.pipeline.files[0].companions, ["a.CR3", "a.xmp"])
    }

    /// With the RAW of a pair on screen there is nothing to save: its orientation is another than the JPEG's by now, which would
    /// get one that was never on screen. The RAW is shown as it is, whatever the JPEG takes or gives back.
    func testOfAPairWithTheRAWOnScreenNothingIsWritten() throws {
        let viewer = try makeViewer(), renderer = renderer(viewer)
        let jpeg = writeImage(folder.appendingPathComponent("a.JPG"), width: 900, height: 600, gray: 0.2,
                              properties: [kCGImagePropertyOrientation: 1])
        writeImage(folder.appendingPathComponent("a.CR3"), width: 900, height: 600, gray: 0.8, properties: [kCGImagePropertyOrientation: 1])
        openAndWait(viewer, [jpeg])
        settle(viewer)
        func show(raw: Bool, line: UInt = #line) {
            viewer.perform(.raw)
            XCTAssertTrue(spin(10) { (renderer.image?.rawSource != nil) == raw }, line: line)
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(orientation(jpeg), 6)
        let saved = try Data(contentsOf: jpeg)

        show(raw: true)
        XCTAssertEqual(renderer.image?.orientation, .up)
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        XCTAssertEqual(toastText(viewer), "The RAW keeps its orientation: J shows the JPEG")
        done(viewer)
        XCTAssertEqual(try Data(contentsOf: jpeg), saved)
        XCTAssertEqual(renderer.userOrientation, .right, "the view keeps it")
        // The JPEG is asked for, and the RAW still on screen.
        viewer.perform(.raw)
        if renderer.image?.rawSource != nil {
            viewer.perform(.saveRotation)
            XCTAssertEqual(toastText(viewer), "The RAW keeps its orientation: J shows the JPEG")
        }
        XCTAssertTrue(spin(10) { renderer.image?.rawSource == nil })
        XCTAssertEqual(renderer.image?.orientation, .right)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(orientation(jpeg), 3, "what the JPEG was shown by")
        XCTAssertEqual(renderer.userOrientation, .up)

        // Undone with the RAW on screen: the view has the rotation again, for both.
        show(raw: true)
        XCTAssertEqual(renderer.image?.orientation, .up)
        viewer.perform(.undo)
        done(viewer)
        XCTAssertEqual(orientation(jpeg), 6)
        XCTAssertEqual(renderer.image?.orientation, .up)
        XCTAssertEqual(renderer.userOrientation, .right)
        let raw = try picture(viewer)
        viewer.perform(.next)
        viewer.perform(.previous)
        show(raw: false)
        XCTAssertEqual(renderer.image?.orientation, .right)
        show(raw: true)
        while renderer.userOrientation != .right { viewer.perform(.rotateClockwise) }
        XCTAssertEqual(try picture(viewer), raw)

        // Neither while the rotation is on its way into the JPEG.
        show(raw: false)
        let go = DispatchSemaphore(value: 0)
        FileOperations.beforeRewriting = { step in
            if step == "sync" { _ = go.wait(timeout: .now() + 20) }
            return nil
        }
        viewer.perform(.saveRotation)
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish")
        let before = try picture(viewer)
        go.signal()
        done(viewer)
        spin(0.5)
        XCTAssertNil(renderer.image?.rawSource)
        XCTAssertEqual(try picture(viewer), before)
    }

    /// The RAW of a pair in the pane beside the selected one turns when its JPEG gives the rotation back, and is drawn so at once.
    func testAPairsRAWInAnotherPaneTurnsAtOnce() throws {
        let viewer = try makeViewer(), urls = try write(2)
        writeImage(folder.appendingPathComponent("a.CR3"), width: 900, height: 600, gray: 0.8, properties: [kCGImagePropertyOrientation: 1])
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        viewer.perform(.compare(2))
        let panes = try XCTUnwrap(viewer.comparePanesForTests)
        viewer.perform(.raw)
        XCTAssertTrue(spin(20) { panes.renderers[0].image?.rawSource != nil && panes.renderers[1].image?.tier ?? .preview >= .screen })
        viewer.perform(.next)
        settle(viewer)
        XCTAssertEqual(panes.renderers.map(\.userOrientation), [.up, .up])
        let frames: Int? = property(viewer, "framesRendered")
        viewer.perform(.undo)
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 1)
        XCTAssertEqual(panes.renderers.map(\.userOrientation), [.right, .up])
        XCTAssertGreaterThan(property(viewer, "framesRendered") ?? 0, frames ?? .max)
    }

    /// The photo being written to stays where it is until that is done: a trash or a move would take it away from under the write.
    /// What is done to others meanwhile is undone first.
    func testThePhotoBeingWrittenIsNotTakenAway() throws {
        for bare in [false, true] {
            let viewer = try makeViewer(), urls = try write(3, bare: bare)
            for url in urls[1...] { try FileOperations().setTags(FileOperations.flag("reject", in: FileOperations.tags(of: url)), of: url) }
            openAndWait(viewer, [urls[0]])
            settle(viewer)
            XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?)?.rejectCount == 2 })
            let go = DispatchSemaphore(value: 0), before = try Data(contentsOf: urls[0])
            FileOperations.beforeRewriting = { step in
                if step == "sync" { _ = go.wait(timeout: .now() + 20) }
                return nil
            }
            viewer.perform(.rotateClockwise)
            viewer.perform(.saveRotation)
            var asked = 0
            let actions: FileActions = try XCTUnwrap(property(viewer, "fileActionsMade"))
            actions.confirmDelete = { _, _ in asked += 1; return true }
            let kept = root.appendingPathComponent("kept", isDirectory: true)
            for action in [Action.trash, .delete, .move(kept.path), .copy(kept.path), .moveRejects(kept.path), .copyPicks(kept.path)] {
                let toasts = hud(viewer).toastGeneration
                viewer.perform(action)
                XCTAssertGreaterThan(hud(viewer).toastGeneration, toasts, "\(action)")
                let doing = [.moveRejects(kept.path), .copyPicks(kept.path)].contains(action) ? "busy with the last photo" : "saving the rotation of a.jpg"
                XCTAssertEqual(toastText(viewer), "Still \(doing): wait for it to finish", "\(action)")
            }
            XCTAssertEqual(asked, 0)
            XCTAssertEqual(viewer.pipeline.files.count, 3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
            // Another photo may go.
            viewer.perform(.next)
            viewer.perform(.trash)
            XCTAssertEqual(viewer.pipeline.files.map(\.name), ["a.jpg", "c.jpg"])
            go.signal()
            done(viewer)
            XCTAssertEqual(orientation(urls[0]), 6)
            viewer.perform(.undo)
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Undo: Move to Trash")
            XCTAssertTrue(FileManager.default.fileExists(atPath: urls[1].path))
            go.signal()
            viewer.perform(.undo)
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Undo: Save Rotation")
            XCTAssertEqual(try Data(contentsOf: urls[0]), before)
            FileOperations.beforeRewriting = nil
            viewer.window?.close()
            spin(0.05)
            for url in urls { try FileManager.default.removeItem(at: url) }
        }
    }

    /// A mark set while the file is written would go to the one that a new file replaces, or fail the save, which finds the photo
    /// changed: until that is over there is none. It says so, a list of actions ends at it, and other photos do not wait.
    func testThePhotoBeingWrittenIsNotMarked() throws {
        for (bare, step) in [(true, "sync"), (true, "check"), (true, "rename"), (false, "sync")] {
            let state = "\(bare ? "no orientation" : "in place"), \(step)"
            let viewer = try makeViewer(), urls = try write(3, bare: bare), url = urls[0], before = try Data(contentsOf: url)
            try FileOperations().setTags(FileOperations.Tags(names: ["Red"], label: 6), of: url)
            openAndWait(viewer, [url])
            settle(viewer)
            func picks() -> Int? { (property(viewer, "picks") as PickSet?)?.count }
            XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false })
            let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
            FileOperations.beforeRewriting = {
                guard $0 == step else { return nil }
                reached.signal()
                _ = go.wait(timeout: .now() + 20)
                return nil
            }
            func refusesMarks(_ still: String, line: UInt = #line) {
                XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success }, state, line: line)
                for mark in [Action.flag("pick"), .rate(4), .label("blue")] {
                    let toasts = hud(viewer).toastGeneration
                    viewer.run([mark, .next])
                    XCTAssertGreaterThan(hud(viewer).toastGeneration, toasts, state, line: line)
                    XCTAssertEqual(toastText(viewer), "Still \(still): wait for it to finish", "\(state), \(mark)", line: line)
                }
                XCTAssertEqual(viewer.pipeline.index, 0, state, line: line)
                XCTAssertEqual(picks(), 0, state, line: line)
                go.signal()
                done(viewer, line: line)
                XCTAssertEqual(FileOperations.tags(of: url).names, ["Red"], state, line: line)
            }
            viewer.perform(.rotateClockwise)
            viewer.perform(.saveRotation)
            refusesMarks("saving the rotation of a.jpg")
            XCTAssertEqual(toastText(viewer), "Rotation saved · ⌘Z", state)
            XCTAssertEqual(orientation(url), 6, state)
            viewer.perform(.undo)
            refusesMarks("undoing the last change")
            XCTAssertEqual(toastText(viewer), "Undo: Save Rotation", state)
            XCTAssertEqual(try Data(contentsOf: url), before, state)

            // Another photo is marked meanwhile, and this one after it.
            viewer.perform(.saveRotation)
            XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success }, state)
            viewer.perform(.next)
            viewer.perform(.flag("pick"))
            viewer.perform(.previous)
            XCTAssertTrue(FileOperations.isPicked(urls[1]), state)
            go.signal()
            done(viewer)
            viewer.perform(.flag("pick"))
            XCTAssertTrue(FileOperations.isPicked(url), state)
            XCTAssertEqual(orientation(url), 6, state)
            XCTAssertEqual(picks(), 2, state)
            FileOperations.beforeRewriting = nil
            viewer.window?.close()
            spin(0.05)
            for url in urls { try FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Undos meanwhile (#229)

    /// A save of `a.jpg`, held before it is written: signal the semaphore to let it, and each one after it, go on.
    private func holdSave(_ viewer: ViewerWindowController) -> DispatchSemaphore {
        let go = DispatchSemaphore(value: 0)
        FileOperations.beforeRewriting = { step in
            if step == "sync" { _ = go.wait(timeout: .now() + 20) }
            return nil
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        return go
    }

    /// An undo takes back at once what was done while the rotation is saved, and the next one waits for the file.
    func testAnUndoWaitsForTheRotationOnItsWay() throws {
        let viewer = try makeViewer(), urls = try write(3)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false })
        let before = try Data(contentsOf: urls[0]), upright = try picture(viewer)
        let go = holdSave(viewer), saved = try picture(viewer)
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) })
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        viewer.perform(.previous)
        viewer.perform(.rotateClockwise)
        XCTAssertEqual(try picture(viewer), saved)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still saving the rotation of a.jpg")
        XCTAssertEqual(try picture(viewer), saved)
        go.signal()
        go.signal()
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Undo: Save Rotation" }, toastText(viewer) ?? "-")
        done(viewer)
        XCTAssertEqual(try Data(contentsOf: urls[0]), before)
        XCTAssertEqual(try picture(viewer), saved, "the view has the rotation again")
        viewer.perform(.rotateCounterClockwise)
        XCTAssertEqual(try picture(viewer), upright)
        // Both are done again in their order.
        go.signal()
        viewer.perform(.redo)
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 6)
        XCTAssertEqual(try picture(viewer), upright)
        XCTAssertFalse(FileOperations.isPicked(urls[1]))
        viewer.perform(.redo)
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        XCTAssertTrue(isUpToDate(viewer, urls[0]))
    }

    /// A disk that does not answer holds the undos up for as long as they wait: then they go past the photo, whose own marks
    /// stay until the save is over.
    func testAnUndoGivesUpASaveThatStandsStill() throws {
        let viewer = try makeViewer(), urls = try write(2)
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false })
        viewer.perform(.flag("pick"))
        viewer.perform(.previous)
        settle(viewer)
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(20) { urls.allSatisfy(FileOperations.isPicked) })
        viewer.commandPatience = 0.3
        let go = holdSave(viewer)
        viewer.perform(.undo)
        let still = "saving the rotation of a.jpg"
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Still \(still) · ⌘Z again undoes the change before it" }, toastText(viewer) ?? "-")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Undo: ") == true }, toastText(viewer) ?? "-")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing else to undo: still \(still)")
        go.signal()
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 6)
        XCTAssertTrue(FileOperations.isPicked(urls[0]))
        go.signal()
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Undo: Save Rotation" }, toastText(viewer) ?? "-")
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 1)
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[0]) }, toastText(viewer) ?? "-")
    }

    /// A save that comes to nothing leaves the next undo to the change before it, and says so.
    func testAnUndoInLineBehindASaveThatFailsDoesNothing() throws {
        let viewer = try makeViewer(), urls = try write(2)
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picksListing") as [ImageFile]?)?.isEmpty == false })
        viewer.perform(.flag("pick"))
        viewer.perform(.previous)
        settle(viewer)
        XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[1]) })
        let go = DispatchSemaphore(value: 0)
        FileOperations.beforeRewriting = { step in
            guard step == "sync" else { return nil }
            _ = go.wait(timeout: .now() + 20)
            return EIO
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        viewer.perform(.undo)
        go.signal()
        done(viewer)
        spin(0.3)
        XCTAssertEqual(orientation(urls[0]), 1)
        XCTAssertTrue(FileOperations.isPicked(urls[1]), "the undo was for the rotation")
        FileOperations.beforeRewriting = nil
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { !FileOperations.isPicked(urls[1]) }, toastText(viewer) ?? "-")
    }

    /// A photo that is being copied keeps its file as it is (#244).
    func testAPhotoThatIsBeingCopiedIsNotWrittenTo() throws {
        let viewer = try makeViewer(), urls = try write(2)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0), before = try Data(contentsOf: urls[0])
        FileOperations.whileCopying = { _ in
            reached.signal()
            _ = go.wait(timeout: .now() + 20)
        }
        defer { FileOperations.whileCopying = nil }
        viewer.perform(.copy(out.path))
        XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success })
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        XCTAssertEqual(toastText(viewer), "Still copying a.jpg to out: wait for it to finish")
        go.signal()
        done(viewer)
        XCTAssertEqual(try Data(contentsOf: urls[0]), before)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("a.jpg")), before)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 6)
    }

    // MARK: What is known of the photo

    /// A JPEG with a capture time, an orientation if any, and a rating in its XMP if any.
    private func write(_ name: String, second: Int, orientation: Int? = 1, stars: Int? = nil) throws -> URL {
        var properties: [CFString: Any] = [kCGImagePropertyExifDictionary:
            [kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:00:%02d", second)]]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        if let stars { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCStarRating: stars] }
        let url = writeImage(folder.appendingPathComponent(name), width: 900, height: 600, gray: CGFloat(second) / 100 + 0.1,
                             properties: properties)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
        return url
    }

    /// `[general] sort = "captured"`: the photo keeps its capture time and its place; what is listed again is what any order has
    /// listed: nothing in place, the folder of a new file, and that of a photo in a tree, for the events of the write (one listing, as
    /// a rule: they may come in two parts).
    func testACaptureTimeOrderIsNotMadeAgain() throws {
        for (orientation, isTree, listings) in [(1, false, 0), (nil, false, 2), (1, true, 2)] as [(Int?, Bool, Int)] {
            let state = "\(orientation.map { "\($0)" } ?? "none"), tree \(isTree)"
            let names = ["a", "b", "c", "d"].map { $0 + ".jpg" }
            let urls = try names.enumerated().map { try write($1, second: 50 - $0, orientation: orientation) }  // against the names
            if isTree {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
                _ = try write("sub/s.jpg", second: 10)
            }
            let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
            spin(1)  // what was written now is told before the open
            openAndWait(viewer, isTree ? [folder] : [urls[2]], file: isTree ? "a.jpg" : "c.jpg")
            let expected = names.reversed() + (isTree ? ["s.jpg"] : [])
            XCTAssertTrue(spin(20) { viewer.pipeline.files.map(\.name) == expected && !viewer.isListingAgainForTests }, state)
            if isTree { for _ in 0..<2 { viewer.perform(.previous) } }
            settle(viewer)
            XCTAssertEqual(viewer.displayedFile?.name, "c.jpg", state)
            spin(2)
            let compared = viewer.rescanStats.compared, decodes = viewer.pipeline.stats.decodes
            func isKnown() -> Bool { viewer.pipeline.currentFile.flatMap { viewer.pipeline.captureIndex.metadata(of: $0)?.time } != nil }
            for (action, end) in [(Action.saveRotation, 1), (.undo, 2)] {
                if action == .saveRotation { viewer.perform(.rotateClockwise) }
                viewer.perform(action)
                done(viewer)
                XCTAssertTrue(isKnown(), "\(state): its capture time is read again")
                XCTAssertTrue(viewer.pipeline.isMetadataComplete, state)
                let until = Date().addingTimeInterval(3)
                while Date() < until {
                    spin(0.005)
                    if viewer.pipeline.files.map(\.name) != expected { XCTFail("\(state): \(viewer.pipeline.files.map(\.name))"); break }
                }
                XCTAssertLessThanOrEqual(viewer.rescanStats.compared - compared, listings * end, "\(state), \(action)")
                XCTAssertEqual(viewer.displayedFile?.name, "c.jpg", state)
            }
            XCTAssertEqual(viewer.pipeline.stats.decodes, decodes, state)
            viewer.window?.close()
            spin(0.05)
            try FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FolderScanner.captures = nil
        }
    }

    /// A filter by the ratings the files carry (`[rating] xmp`) keeps the photo, whose rating is the one it had, and stays on.
    func testAFilterByTheRatingInTheFileStays() throws {
        for orientation in [1, nil] {
            let urls = try ["a.jpg", "b.jpg", "c.jpg"].enumerated().map { i, name in
                try write(name, second: i, orientation: orientation, stars: i == 1 ? 4 : nil)
            }
            let viewer = try makeViewer(toml: "[rating]\nxmp = true\n")
            openAndWait(viewer, [urls[1]])
            settle(viewer)
            func stars() -> Int8? { (property(viewer, "picks") as PickSet?)?.marks(of: urls[1]).fileRating }
            XCTAssertTrue(spin(20) { stars() == 4 })
            viewer.perform(.filter("rating:4"))
            XCTAssertEqual(viewer.pipeline.files.map(\.name), ["b.jpg"])
            settle(viewer)
            for (action, toast) in [(Action.saveRotation, "Rotation saved · ⌘Z"), (.undo, "Undo: Save Rotation")] {
                if action == .saveRotation { viewer.perform(.rotateClockwise) }
                viewer.perform(action)
                done(viewer)
                XCTAssertEqual(toastText(viewer), toast)
                let until = Date().addingTimeInterval(2.5)
                while Date() < until {
                    spin(0.005)
                    if viewer.pipeline.files.count != 1 || stars() != 4 { XCTFail("\(action): the filter lost it"); break }
                }
                XCTAssertTrue(isUpToDate(viewer, urls[1]))
            }
            // The whole set has it as it is, too; and so it has one that the filter leaves out by then.
            viewer.perform(.filter("none"))
            XCTAssertEqual(viewer.pipeline.files.count, 3)
            XCTAssertTrue(isUpToDate(viewer, urls[1]))
            viewer.perform(.first)
            settle(viewer)
            viewer.perform(.rotateClockwise)
            viewer.perform(.saveRotation)
            done(viewer)
            viewer.perform(.filter("rating:4"))
            viewer.perform(.next)
            XCTAssertEqual(viewer.pipeline.files.map(\.name), ["b.jpg"])
            viewer.perform(.undo)
            done(viewer)
            XCTAssertEqual(toastText(viewer), "Undo: Save Rotation")
            viewer.perform(.filter("none"))
            XCTAssertTrue(isUpToDate(viewer, urls[0]))
            XCTAssertEqual(stars(), 4)
            viewer.window?.close()
            spin(0.05)
            for url in urls { try FileManager.default.removeItem(at: url) }
        }
    }

    func testWhatIsNotSavedSaysWhy() throws {
        let viewer = try makeViewer(), urls = try write(2)
        let png = writeImage(folder.appendingPathComponent("c.png"), width: 300, height: 200, gray: 0.5, type: .png)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        viewer.perform(.saveRotation)
        XCTAssertEqual(toastText(viewer), "No rotation to save")
        viewer.perform(.rotateClockwise)
        for _ in 0..<3 { viewer.perform(.rotateClockwise) }
        viewer.perform(.saveRotation)
        XCTAssertEqual(toastText(viewer), "No rotation to save", "all the way round")

        let renderer = renderer(viewer)
        chflags(urls[0].path, UInt32(UF_IMMUTABLE))
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        chflags(urls[0].path, 0)
        XCTAssertEqual(toastText(viewer), "Cannot save the rotation of a.jpg: it is locked")
        XCTAssertEqual(renderer.userOrientation, .right, "the view keeps it")
        XCTAssertEqual(renderer.image?.orientation, .up)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing to undo")

        viewer.perform(.last)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "c.png" && renderer.image != nil })
        let before = try Data(contentsOf: png)
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Cannot save the rotation of c.png: only a JPEG can keep one without being recompressed")
        XCTAssertEqual(try Data(contentsOf: png), before)
    }

    /// Another app saved the photo since it was put on screen: what was turned is not what is there now.
    func testAPhotoEditedSinceItWasShownIsLeftAlone() throws {
        let viewer = try makeViewer(), urls = try write(2)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        viewer.perform(.rotateClockwise)
        let edited = writeImage(root.appendingPathComponent("edited.jpg"), width: 600, height: 900, gray: 0.7)
        let bytes = try Data(contentsOf: edited)
        try bytes.write(to: urls[0])  // in place: no event tells the viewer
        viewer.perform(.saveRotation)
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Cannot save the rotation of a.jpg: it changed meanwhile: try again")
        XCTAssertEqual(try Data(contentsOf: urls[0]), bytes)
    }

    /// The default key, and the command that AppleScript, Shortcuts and the shell give.
    func testTheKeyAndACommand() throws {
        let viewer = try makeViewer(), urls = try write(2)
        openAndWait(viewer, [urls[0]])
        settle(viewer)
        viewer.perform(.rotateClockwise)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_S, characters: "s", modifiers: .command)))
        done(viewer)
        XCTAssertEqual(orientation(urls[0]), 6)

        var answer: CommandAnswer?
        viewer.run("file.save_rotation") { answer = $0 }
        XCTAssertTrue(spin(10) { answer != nil })
        XCTAssertEqual(answer, .failed("No rotation to save"))
        answer = nil
        viewer.perform(.rotateClockwise)
        viewer.run("file.save_rotation") { answer = $0 }
        XCTAssertTrue(spin(10) { answer != nil })
        XCTAssertEqual(answer, .text("Rotation saved · ⌘Z"))
        XCTAssertEqual(orientation(urls[0]), 3)
    }
}
