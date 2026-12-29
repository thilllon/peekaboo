import AppKit
import Carbon.HIToolbox
import ImageIO
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// `file.export:<recipe>` (#127) on a headless viewer: the photo on screen as it is turned there, in the background and one after
/// another, with an undo each.
final class ExportViewerTests: ViewerTestCase {
    private var web: URL { folder.appendingPathComponent("Web", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        FileOperations.beforeRewriting = nil
        FileOperations.beforeRenaming = nil
        FileOperations.whileCopying = nil
        FileOperations.movesByCopying = false
        super.tearDown()
    }

    private func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "it did not end", line: line)
    }

    private func size(_ name: String) -> [Int] {
        guard let source = CGImageSourceCreateWithURL(web.appendingPathComponent(name) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        return [image.width, image.height]
    }

    /// The colors of the quarters of an export (`writeQuarters`): top left, top right, bottom left, bottom right.
    private func quarters(_ name: String) throws -> String {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(web.appendingPathComponent(name) as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                              space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let names = ["red", "green", "blue", "gray"]
        return (0..<4).map { i -> String in
            let (r, g, b) = (Int(bytes[i * 4]), Int(bytes[i * 4 + 1]), Int(bytes[i * 4 + 2]))
            return max(r, g, b) - min(r, g, b) < 60 ? names[3] : r > max(g, b) ? names[0] : g > b ? names[1] : names[2]
        }.joined(separator: " ")
    }

    /// Red, green, blue and grey, from the top left to the bottom right.
    private func writeQuarters(_ name: String) throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let colors: [(x: Int, y: Int, rgb: [CGFloat])] = [(0, 200, [1, 0, 0]), (300, 200, [0, 1, 0]), (0, 0, [0, 0, 1]),
                                                          (300, 0, [0.5, 0.5, 0.5])]
        for (x, y, rgb) in colors {
            context.setFillColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            context.fill(CGRect(x: x, y: y, width: 300, height: 200))
        }
        let url = folder.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testAKeyExportsThePhotoOnScreenAndUndoTrashesIt() throws {
        let viewer = try makeViewer(toml: "[keys]\n\"k\" = \"file.export:size=300 to=./Web\"\n")
        let urls = writeSequence(2), before = try Data(contentsOf: urls[1])
        openAndWait(viewer, [urls[1]])
        FileActions.exports.suspend()
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_K, characters: "k")))
        XCTAssertEqual(toastText(viewer), "Exporting img01.jpg…")
        XCTAssertTrue(viewer.isRunningFileOperation, "in the background")
        XCTAssertEqual(names(web), [])
        FileActions.exports.resume()
        done(viewer)
        let text = try XCTUnwrap(toastText(viewer))
        XCTAssertTrue(text.hasPrefix("Exported img01.jpg to Web · ") && text.hasSuffix(" KB · ⌘Z"), text)
        XCTAssertEqual(size("img01.jpg"), [300, 200])
        XCTAssertEqual(try Data(contentsOf: urls[1]), before)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, urls[1])
        XCTAssertEqual(viewer.pipeline.files.count, 2)
        // The same again makes no other file, and leaves the undo of the first.
        viewer.perform(.export("size=300 to=./Web"))
        done(viewer)
        XCTAssertEqual(toastText(viewer), "img01.jpg is in Web already")
        viewer.perform(.undo)
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Export img01.jpg")
        XCTAssertEqual(names(web), [])
        XCTAssertEqual(names(root.appendingPathComponent("Trash")), ["img01.jpg"])
        viewer.perform(.redo)
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Redo: Export img01.jpg")
        XCTAssertEqual(names(web), ["img01.jpg"])
    }

    func testTheTurnOnScreenIsExported() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [try writeQuarters("a.jpg")])
        for (step, turn, expected) in [("", nil, "red green blue gray"), (" 2", Action.rotateClockwise, "blue red gray green"),
                                       (" 3", .flipHorizontal, "red blue green gray")] {
            if let turn { viewer.perform(turn) }
            viewer.perform(.export("to=./Web"))
            done(viewer)
            XCTAssertEqual(try quarters("a\(step).jpg"), expected, "\(turn?.id ?? "as it is")")
        }
        XCTAssertEqual(size("a 2.jpg"), [400, 600])
    }

    /// Right after a step the photo before is still on screen, turned its own way: the photo stepped to has no turn yet.
    func testATurnOfTheLastPhotoIsNotExported() throws {
        let decoder = HeldDecoder("b.jpg")
        defer { decoder.open() }
        let viewer = try makeViewer(decoder: decoder)
        let a = try writeQuarters("a.jpg")
        _ = try writeQuarters("b.jpg")
        openAndWait(viewer, [a])
        viewer.perform(.rotateClockwise)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b.jpg")
        XCTAssertEqual(renderer(viewer).userOrientation, .right, "of the photo that still shows")
        viewer.perform(.export("to=./Web"))
        done(viewer)
        XCTAssertEqual(names(web), ["b.jpg"])
        XCTAssertEqual(try quarters("b.jpg"), "red green blue gray")
    }

    func testKeysPressedInARowExportOneAfterAnother() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(2)[0]])
        FileActions.exports.suspend()
        for side in [600, 300, 150] { viewer.perform(.export("size=\(side) to=./Web")) }
        viewer.perform(.next)
        viewer.perform(.export("size=150 to=./Web"))
        FileActions.exports.resume()
        done(viewer)
        XCTAssertEqual(["img00.jpg", "img00 2.jpg", "img00 3.jpg", "img01.jpg"].map(size), [[600, 400], [300, 200], [150, 100], [150, 100]])
        for left in [["img00 2.jpg", "img00 3.jpg", "img00.jpg"], ["img00 2.jpg", "img00.jpg"], ["img00.jpg"], []] {
            viewer.perform(.undo)
            done(viewer)
            XCTAssertEqual(names(web), left)
        }
    }

    /// Nothing takes the photo away or writes into it until its export has read it, and an export does not begin while something
    /// does: it would read half of it, or nothing.
    func testAPhotoThatIsBeingChangedIsNotExportedNorTheOtherWayRound() throws {
        let viewer = try makeViewer()
        let url = writeSequence(2)[0]
        openAndWait(viewer, [url])
        viewer.perform(.rotateClockwise)
        FileActions.exports.suspend()
        viewer.perform(.export("size=300 to=./Web"))
        for action in [Action.trash, .saveRotation, .move(root.path), .rename("other")] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still exporting img00.jpg to Web: wait for it to finish", action.id)
        }
        FileActions.exports.resume()
        done(viewer)
        XCTAssertEqual(names(folder), ["Web", "img00.jpg", "img01.jpg"])
        XCTAssertEqual(names(web), ["img00.jpg"])

        let go = DispatchSemaphore(value: 0)
        FileOperations.beforeRewriting = { _ in
            _ = go.wait(timeout: .now() + 30)
            return nil
        }
        viewer.perform(.saveRotation)
        viewer.perform(.export("size=200 to=./Web"))
        let saving = toastText(viewer)
        FileOperations.beforeRewriting = nil
        go.signal()
        done(viewer)
        XCTAssertEqual(saving, "Still saving the rotation of img00.jpg: wait for it to finish")
        XCTAssertEqual(names(web), ["img00.jpg"])
    }

    /// On its way to another disk with its RAW a photo can still be opened: one of the two may be gone.
    func testAPhotoThatIsTakenAwayWithItsRAWIsNotExported() throws {
        let viewer = try makeViewer(), url = writeSequence(2)[0]
        try Data("raw".utf8).write(to: folder.appendingPathComponent("img00.CR3"))
        func open() {
            openAndWait(viewer, [url])
            XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.companions == ["img00.CR3"] }, "not listed as a pair")
        }
        open()
        let out = root.appendingPathComponent("out", isDirectory: true), go = DispatchSemaphore(value: 0)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { _ in _ = go.wait(timeout: .now() + 30) }
        viewer.perform(.move(out.path))
        open()
        viewer.perform(.export("size=200 to=./Web"))
        let toast = toastText(viewer)
        FileOperations.whileCopying = nil
        go.signal()
        done(viewer)
        XCTAssertEqual(toast, "Still moving img00.jpg to out: wait for it to finish")
        XCTAssertEqual(names(web), [])
    }

    /// The new name comes first: an export asked for meanwhile would look for the photo by the old one. The undo of a rename is
    /// one too.
    func testAPhotoThatIsBeingRenamedIsNotExported() throws {
        let viewer = try makeViewer(toml: "[keys]\n\"k\" = [\"file.rename:other\", \"file.export:size=300 to=./Web\"]\n")
        openAndWait(viewer, [writeSequence(2)[0]])
        let naming = RenameHold(before: "img00.jpg")
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_K, characters: "k")))
        let toast = toastText(viewer)
        naming.release()
        done(viewer)
        XCTAssertEqual(toast, "Still renaming img00.jpg: wait for it to finish")
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "other.jpg" })
        XCTAssertEqual(names(folder), ["img01.jpg", "other.jpg"])

        let undoing = RenameHold(before: "other.jpg")
        viewer.perform(.undo)
        undoing.wait()
        viewer.perform(.export("size=300 to=./Web"))
        let undo = toastText(viewer)
        undoing.release()
        done(viewer)
        XCTAssertEqual(undo, "Still undoing the last change: wait for it to finish")
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "img00.jpg" })
        viewer.perform(.export("size=300 to=./Web"))
        done(viewer)
        XCTAssertEqual(names(web), ["img00.jpg"])
    }

    /// Another app renames the photo while its export waits: the photo that has its name then is not exported for it, nor a file
    /// that is no longer there.
    func testAnotherPhotoWithItsNameIsNotExportedForIt() throws {
        let viewer = try makeViewer(), urls = writeSequence(3), files = FileManager.default
        for (left, why) in [(urls[1], "another file has the name img00.jpg now"), (nil, "img00.jpg is no longer there")] {
            openAndWait(viewer, [urls[0]])
            let isThere = left != nil
            FileActions.exports.suspend()
            viewer.perform(.export("size=300 to=./Web"))
            let toast = toastText(viewer)
            let away = root.appendingPathComponent("away \(isThere).jpg")
            _ = Result { try files.moveItem(at: urls[0], to: away) }
            if let left { _ = Result { try files.moveItem(at: left, to: urls[0]) } }
            FileActions.exports.resume()
            done(viewer)
            XCTAssertEqual(toast, "Exporting img00.jpg…")
            XCTAssertEqual(toastText(viewer), isThere ? "Cannot export img00.jpg: \(why)" : why)
            XCTAssertFalse(FileOperations.itemExists(web))
        }
    }

    /// Of a pair whose RAW is on screen it is the RAW's name that counts.
    func testAnotherRAWWithItsNameIsNotExportedForIt() throws {
        let viewer = try makeViewer(), url = writeSequence(2)[0]
        let raw = folder.appendingPathComponent("img00.CR3"), other = root.appendingPathComponent("other.CR3")
        for file in [raw, other] { try Data("raw".utf8).write(to: file) }
        openAndWait(viewer, [url])
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.companions == ["img00.CR3"] }, "not listed as a pair")
        viewer.perform(.raw)
        FileActions.exports.suspend()
        viewer.perform(.export("size=300 to=./Web"))
        let toast = toastText(viewer)
        _ = Result { try FileManager.default.replaceItemAt(raw, withItemAt: other) }
        FileActions.exports.resume()
        done(viewer)
        XCTAssertEqual(toast, "Exporting img00.jpg…")
        XCTAssertEqual(toastText(viewer), "Cannot export img00.jpg: another file has the name img00.CR3 now")
    }

    /// A photo that cannot be decoded, and a recipe's folder that cannot be made: the reason, and nothing left there.
    func testWhatFailsSaysWhy() throws {
        let viewer = try makeViewer()
        let url = folder.appendingPathComponent("a.jpg")
        try Data("no photo".utf8).write(to: url)
        viewer.open([url])
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "a.jpg" })
        viewer.perform(.export("to=./Web"))
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Cannot export a.jpg: Unsupported format")
        XCTAssertFalse(FileOperations.itemExists(web), "an empty folder")
        viewer.perform(.export("to=./a.jpg/Web"))
        done(viewer)
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Cannot export a.jpg: cannot create the folder Web ("), true, toastText(viewer) ?? "")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Nothing to undo")
    }
}

/// ImageIO, but the file named `held` is not decoded for the viewer before `open`.
private final class HeldDecoder: ImageDecoder, @unchecked Sendable {
    private let base = ImageIODecoder()
    private let held: String
    private let gate = DispatchSemaphore(value: 0)

    init(_ held: String) { self.held = held }

    func open() { gate.signal() }

    private func pass(_ url: URL) {
        guard url.lastPathComponent == held else { return }
        _ = gate.wait(timeout: .now() + 30)
        gate.signal()
    }

    func probe(_ url: URL) throws -> ImageInfo {
        pass(url)
        return try base.probe(url)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        pass(url)
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }
}
