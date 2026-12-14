import AppKit
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The AF point zoom (#117): `zoom.af_point` (`shift+a`) zooms to 100 % on the AF point the camera recorded, read when
/// the key is first pressed on a photo, off the main thread: from the maker notes (a Canon JPEG here; `AFPointTests` reads
/// each maker's), else EXIF's subject area (iPhones). Nothing is read while browsing.
final class AFPointZoomTests: ViewerTestCase {
    /// Counts the reads, records whether one ran on the main thread, and holds them while `gate` is set.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var onMain = false
        let gate: DispatchSemaphore?
        init(gate: DispatchSemaphore? = nil) { self.gate = gate }
        var reads: Int { lock.withLock { count } }
        var ranOnMain: Bool { lock.withLock { onMain } }
        var read: @Sendable (URL) -> CGRect? {
            { url in
                if let gate = self.gate {
                    gate.wait()
                    gate.signal()
                }
                self.lock.withLock {
                    self.count += 1
                    self.onMain = self.onMain || Thread.isMainThread
                }
                return AFPoint.read(url)
            }
        }
    }

    private func makeAFViewer(_ reads: Reads, toml: String? = nil) throws -> ViewerWindowController {
        let viewer = try makeViewer(toml: toml)
        viewer.readAFPoint = reads.read
        return viewer
    }

    private func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private func u32(_ v: Int) -> [UInt8] { u16(v >> 16) + u16(v) }

    /// A TIFF whose IFD0 names Canon and whose EXIF's maker notes hold one AF point in focus on a `width` × `height`
    /// AF image: `w` × `h` at `x`, `y` from the centre (y up). Big-endian, as Canon's JPEGs.
    private func canonTIFF(width: Int, height: Int, point: (w: Int, h: Int, x: Int, y: Int)) -> [UInt8] {
        // AFInfo2: size, mode, 1 point, 1 valid, image and AF image sizes, its width, height, x, y, in focus, selected.
        let info = [40, 2, 1, 1, width, height, width, height, point.w, point.h, point.x & 0xFFFF, point.y & 0xFFFF, 1, 1, 0]
        let notesAt = 8 + 2 + 2 * 12 + 4 + 6 + 2 + 12 + 4
        let notes = u16(1) + u16(0x0026) + u16(3) + u32(info.count) + u32(notesAt + 18) + u32(0) + info.flatMap(u16)
        return Array("MM".utf8) + u16(42) + u32(8)
            + u16(2) + u16(0x010F) + u16(2) + u32(6) + u32(8 + 2 + 24 + 4) + u16(0x8769) + u16(4) + u32(1) + u32(8 + 2 + 24 + 4 + 6)
            + u32(0) + Array("Canon\0".utf8)
            + u16(1) + u16(0x927C) + u16(7) + u32(notes.count) + u32(notesAt) + u32(0)
            + notes
    }

    /// A JPEG of `width` × `height` whose EXIF (an APP1 put first) is `canonTIFF`'s.
    private func writeCanonJPEG(_ name: String, width: Int, height: Int, point: (w: Int, h: Int, x: Int, y: Int)) throws -> URL {
        let url = writeImage(folder.appendingPathComponent(name), width: width, height: height, gray: 0.4)
        let tiff = canonTIFF(width: width, height: height, point: point)
        var bytes = try Data(contentsOf: url)
        let app1 = [0xFF, 0xE1] + u16(tiff.count + 8) + Array("Exif\0\0".utf8) + tiff
        bytes.insert(contentsOf: app1, at: 2)
        try bytes.write(to: url)
        XCTAssertNotNil(AFPoint.read(url), "the file's AF point")
        return url
    }

    private func assertCentred(_ viewer: ViewerWindowController, on point: CGPoint, line: UInt = #line) {
        let r = renderer(viewer)
        XCTAssertEqual(r.zoomMode, .scale(1), line: line)
        XCTAssertEqual(r.centerInPicture.x, point.x, accuracy: 1e-6, line: line)
        XCTAssertEqual(r.centerInPicture.y, point.y, accuracy: 1e-6, line: line)
    }

    /// `shift+a` zooms to the Canon JPEG's AF point (500 px right of and 300 px above the centre of 6000 × 4000), read once,
    /// off the main thread; again, or after the view turned, it stays on it. View › Zoom to AF Point shows the key, the
    /// help lists it under Zoom.
    func testTheKeyZoomsToTheCameraAFPoint() throws {
        XCTAssertEqual(KeyLabels.menuChord(for: .zoomAFPoint, in: Keymap.default), KeyChord(key: "a", modifiers: .shift))
        XCTAssertEqual(KeyLabels.title(.zoomAFPoint), "Zoom to AF Point")
        let help = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "Zoom" })
        XCTAssertTrue(help.lines.contains { $0.title == "Zoom to AF Point" }, "\(help.lines)")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let viewMenu = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        XCTAssertTrue(viewMenu.items.contains { ($0.representedObject as? ActionBox)?.action == .zoomAFPoint })

        let reads = Reads()
        let viewer = try makeAFViewer(reads)
        let url = try writeCanonJPEG("a.jpg", width: 6000, height: 4000, point: (200, 100, 500, 300))
        openAndWait(viewer, [url])
        let point = CGPoint(x: 3500.0 / 6000, y: 1700.0 / 4000)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_A, characters: "A", modifiers: .shift)))
        XCTAssertTrue(spin(10) { renderer(viewer).zoomMode == .scale(1) }, "the zoom did not follow the read")
        assertCentred(viewer, on: point)
        XCTAssertEqual(toastText(viewer), "AF point")
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_A, characters: "A", modifiers: .shift)),
                      "zoomed in: the zoomed table falls back to it")
        assertCentred(viewer, on: point)
        viewer.perform(.zoomFit)
        viewer.perform(.rotateClockwise)
        viewer.perform(.zoomAFPoint)
        assertCentred(viewer, on: point)
        XCTAssertEqual(reads.reads, 1, "the file was read again")
        XCTAssertFalse(reads.ranOnMain, "a read on the main thread")
    }

    /// An iPhone's photo: no maker notes, so EXIF's subject area (a rectangle around 1600, 1350 of the 4000 × 3000 pixels
    /// as stored), turned by its orientation (6: 90° clockwise) to where the picture shows it.
    func testTheSubjectAreaOfAPhoneTurnsWithThePhoto() throws {
        let url = folder.appendingPathComponent("phone.jpg")
        let context = try XCTUnwrap(CGContext(data: nil, width: 4000, height: 3000, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4000, height: 3000))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 15 Pro"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifSubjectArea: [1600, 1350, 400, 400]],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let reads = Reads()
        let viewer = try makeAFViewer(reads)
        openAndWait(viewer, [url])
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { renderer(viewer).zoomMode == .scale(1) }, "the zoom did not follow the read")
        // Stored (0.4, 0.45), shown turned clockwise: (1 − 0.45, 0.4).
        assertCentred(viewer, on: CGPoint(x: 0.55, y: 0.4))
        XCTAssertEqual(reads.reads, 1)
    }

    /// A photo without an AF point says so and stays as it is; the answer is kept.
    func testAPhotoWithoutAnAFPointSaysSo() throws {
        let reads = Reads()
        let viewer = try makeAFViewer(reads)
        let url = writeImage(folder.appendingPathComponent("a.jpg"), width: 4000, height: 3000, gray: 0.4)
        openAndWait(viewer, [url])
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { self.toastText(viewer) == "No AF point recorded" })
        XCTAssertTrue(renderer(viewer).zoomMode.isFit)
        viewer.perform(.zoomAFPoint)
        XCTAssertEqual(toastText(viewer), "No AF point recorded")
        XCTAssertEqual(reads.reads, 1)
    }

    /// A photo shown whole at 100 % or more (smaller than the window) has nothing to zoom in on: it stays at its fit.
    func testASmallPhotoStaysWhole() throws {
        let viewer = try makeAFViewer(Reads())
        let url = try writeCanonJPEG("small.jpg", width: 300, height: 200, point: (20, 20, 30, 10))
        openAndWait(viewer, [url])
        let before = renderer(viewer).effectiveScale
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { self.toastText(viewer) == "AF point, the whole photo in view" })
        XCTAssertTrue(renderer(viewer).zoomMode.isFit)
        XCTAssertEqual(renderer(viewer).effectiveScale, before, accuracy: 1e-9)
    }

    /// Browsing reads no AF point: only the key does.
    func testBrowsingReadsNothing() throws {
        let reads = Reads()
        let viewer = try makeAFViewer(reads)
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[0]])
        for _ in 0..<5 {
            viewer.perform(.next)
            spin(0.05)
        }
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "img05.jpg" })
        spin(0.3)
        XCTAssertEqual(reads.reads, 0)
    }

    /// Another photo, another key, a pinch, a drag or a held 100 % while the read runs drops the zoom: the view does not
    /// jump to the AF point over them when it lands.
    func testMovingOnDropsTheZoomThatWaits() throws {
        let view: (ViewerWindowController) -> ViewerView = { self.property($0, "viewerView")! }
        let actions: [(String, (ViewerWindowController) -> Void)] = [
            ("next photo", { viewer in
                viewer.perform(.next)
                XCTAssertTrue(self.spin(10) { viewer.displayedFile?.name == "af1.jpg" })
            }),
            ("another key", { $0.perform(.zoomIn) }),
            ("pinch", { viewer in
                let centre = CGPoint(x: view(viewer).bounds.midX, y: view(viewer).bounds.midY)
                viewer.viewer(view(viewer), magnifyBy: 1.3, at: centre, phase: .began)
                viewer.viewer(view(viewer), magnifyBy: 1, at: centre, phase: .ended)
            }),
            ("drag", { viewer in
                viewer.viewer(view(viewer), dragBy: CGVector(dx: 30, dy: 10), phase: .began)
                viewer.viewer(view(viewer), dragBy: .zero, phase: .ended)
            }),
            ("held 100 %", { viewer in
                XCTAssertTrue(viewer.viewer(view(viewer), beginHoldZoomAt: CGPoint(x: 200, y: 200)))
            }),
        ]
        let urls = try (0..<2).map { try writeCanonJPEG("af\($0).jpg", width: 6000, height: 4000, point: (200, 100, 500, 300)) }
        for (name, action) in actions {
            let gate = DispatchSemaphore(value: 0)
            let reads = Reads(gate: gate)
            let viewer = try makeAFViewer(reads)
            openAndWait(viewer, [urls[0]])
            viewer.perform(.zoomAFPoint)
            action(viewer)
            XCTAssertTrue(spin(10) { viewer.shownTierForTests != nil }, name)
            let state = renderer(viewer).viewState
            gate.signal()
            XCTAssertTrue(spin(10) { reads.reads == 1 }, "\(name): the read did not land")
            drainMainQueue()
            spin(0.1)
            XCTAssertEqual(renderer(viewer).viewState, state, "\(name): the AF point zoom jumped over it")
            viewer.window?.close()
        }
    }

    /// A RAW+JPEG pair shown as its JPEG: a JPEG without AF data reads its RAW's (a CR2 stand-in: the TIFF of a Canon's
    /// EXIF, never decoded); one with its own AF point keeps it and the RAW is not read.
    func testAPairReadsItsRAWWhenTheJPEGHasNone() throws {
        let reads = Reads()
        let viewer = try makeAFViewer(reads)
        let jpeg = writeImage(folder.appendingPathComponent("IMG_01.JPG"), width: 6000, height: 4000, gray: 0.4)
        XCTAssertNil(AFPoint.read(jpeg))
        try Data(canonTIFF(width: 6000, height: 4000, point: (200, 100, -900, -600)))
            .write(to: folder.appendingPathComponent("IMG_01.CR2"))
        openAndWait(viewer, [jpeg])
        XCTAssertEqual(viewer.pipeline.currentFile?.pairedRAW?.lastPathComponent, "IMG_01.CR2")
        viewer.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { renderer(viewer).zoomMode == .scale(1) }, "the zoom did not follow the RAW's read")
        assertCentred(viewer, on: CGPoint(x: 2100.0 / 6000, y: 2600.0 / 4000))
        XCTAssertEqual(reads.reads, 2, "the JPEG, then its RAW")
        viewer.window?.close()

        let own = Reads()
        let second = try makeAFViewer(own)
        let pair = try writeCanonJPEG("IMG_02.JPG", width: 6000, height: 4000, point: (200, 100, 500, 300))
        try Data(canonTIFF(width: 6000, height: 4000, point: (200, 100, -900, -600)))
            .write(to: folder.appendingPathComponent("IMG_02.CR2"))
        openAndWait(second, [pair])
        XCTAssertEqual(second.pipeline.currentFile?.pairedRAW?.lastPathComponent, "IMG_02.CR2")
        second.perform(.zoomAFPoint)
        XCTAssertTrue(spin(10) { renderer(second).zoomMode == .scale(1) }, "the zoom did not follow the read")
        assertCentred(second, on: CGPoint(x: 3500.0 / 6000, y: 1700.0 / 4000))
        XCTAssertEqual(own.reads, 1, "the JPEG's own point: the RAW is not read")
    }

    /// Presses while the read runs (key repeat, a slow card) wait for that read: no second one. One that takes long
    /// says so, and the zoom follows when it lands.
    func testPressesWhileTheReadRunsWaitForIt() throws {
        let gate = DispatchSemaphore(value: 0)
        let reads = Reads(gate: gate)
        let viewer = try makeAFViewer(reads)
        let url = try writeCanonJPEG("a.jpg", width: 6000, height: 4000, point: (200, 100, 500, 300))
        openAndWait(viewer, [url])
        for _ in 0..<3 {
            viewer.perform(.zoomAFPoint, isRepeat: true)
            spin(0.05)
        }
        XCTAssertTrue(spin(5) { self.toastText(viewer) == "Reading the AF point…" })
        gate.signal()
        XCTAssertTrue(spin(10) { renderer(viewer).zoomMode == .scale(1) }, "the zoom did not follow the read")
        assertCentred(viewer, on: CGPoint(x: 3500.0 / 6000, y: 1700.0 / 4000))
        XCTAssertEqual(toastText(viewer), "AF point")
        spin(0.2)
        XCTAssertEqual(reads.reads, 1, "a press while the read ran read the file again")
    }
}
