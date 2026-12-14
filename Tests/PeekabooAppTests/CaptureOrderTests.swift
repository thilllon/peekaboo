import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[general] sort = "captured"` on a headless viewer (#119): a folder shows in name order, then in capture order once
/// the metadata sweep has read every photo, the photo on screen and its tiers kept; a camera's clock is lined up with
/// another's (`view.sync_clock`), in memory only; photos without a capture time follow the others; bursts (#106) are
/// made for the new order.
final class CaptureOrderTests: ViewerTestCase {
    override func tearDown() {
        super.tearDown()
        FolderScanner.order = .name
        FolderScanner.captures = nil
    }

    /// Two cameras, A (on time) and B (its clock 60 s behind), and a screenshot without a capture time: `(name, camera,
    /// seconds after 15:03:00 on the camera's clock)`. By the true time: a1 :10, b1 :15, a2 :20, b2 :20, a3 :30, a4 :31.
    private let shots: [(String, String?, Int?)] = [
        ("a1.jpg", "A", 70), ("a2.jpg", "A", 80), ("a3.jpg", "A", 90), ("a4.jpg", "A", 91),
        ("b1.jpg", "B", 15), ("b2.jpg", "B", 20), ("shot.jpg", nil, nil),
    ]

    /// The photos of `shots`, small JPEGs with EXIF `DateTimeOriginal` and the camera's make, model and serial number.
    private func writePhotos() -> [URL] {
        shots.enumerated().map { i, shot in
            let url = folder.appendingPathComponent(shot.0)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(colorSpace: space, components: [CGFloat(i) / 8, 0.4, 0.6, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            var properties: [CFString: Any] = [:]
            if let camera = shot.1, let seconds = shot.2 {
                properties[kCGImagePropertyExifDictionary] = [
                    kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:%02d:%02d", 3 + seconds / 60, seconds % 60),
                    kCGImagePropertyExifBodySerialNumber: "00\(camera)",
                ] as [CFString: Any]
                properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Maker",
                                                              kCGImagePropertyTIFFModel: "Body \(camera)"] as [CFString: Any]
            }
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return url
        }
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    /// By the cameras' clocks: B's photos first.
    private let byClocks = ["b1.jpg", "b2.jpg", "a1.jpg", "a2.jpg", "a3.jpg", "a4.jpg", "shot.jpg"]
    /// By the true time, once B's clock is 60 s on: a2 and b2 at the same moment, in name order.
    private let synced = ["a1.jpg", "b1.jpg", "a2.jpg", "b2.jpg", "a3.jpg", "a4.jpg", "shot.jpg"]

    /// Name order while the sweep has not read the folder (the folder's tag read, which it waits for, is held), then the
    /// capture order once it has: listed again off the main thread, the photo on screen and its tiers kept.
    func testTheFolderShowsInNameOrderThenInCaptureOrder() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        let urls = writePhotos()
        let held = DispatchQueue(label: "capture-order-tests.picks-read")
        held.suspend()
        var resumed = false
        defer { if !resumed { held.resume() } }
        viewer.picksReadQueue = held
        openAndWait(viewer, [urls[1]])
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "name order first")
        let shown = try XCTUnwrap(viewer.pipeline.currentFile)
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: shown).contains(.screen) })
        spin(0.3)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "nothing moves before the sweep has read the folder")
        let before = viewer.rescanStats
        held.resume()
        resumed = true
        XCTAssertTrue(spin(20) { self.names(viewer) == self.byClocks }, "\(names(viewer))")
        XCTAssertGreaterThan(viewer.rescanStats.compared, before.compared, "the folder was not listed again")
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0)
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "the photo on screen stays")
        XCTAssertEqual(viewer.displayedFile, shown)
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: shown).contains(.screen), "and keeps its tiers")
        // The set given again with every time known: its batch lists the folder once more and finds it in order, which
        // ends the cycle (a pass compares twice and changes once, whenever the second listing lands).
        XCTAssertTrue(spin(20) { viewer.rescanStats.compared >= before.compared + 2 }, "the settling listing")
        let settled = viewer.rescanStats
        XCTAssertEqual(settled.changed, before.changed + 1, "one re-sort")
        spin(0.5)
        XCTAssertEqual(viewer.rescanStats.compared, settled.compared, "a re-sort that lists the folder again and again")
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a3.jpg", "next in capture order")

        // Newest first: the photos with a time reversed, the screenshot still last; and back to name order.
        var config = AppConfig.default
        config.sort = .capturedDescending
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer).first == "a4.jpg" }, "\(names(viewer))")
        XCTAssertEqual(names(viewer), ["a4.jpg", "a3.jpg", "a2.jpg", "a1.jpg", "b2.jpg", "b1.jpg", "shot.jpg"])
        config.sort = .name
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer) == urls.map(\.lastPathComponent) }, "\(names(viewer))")
        XCTAssertNil(FolderScanner.captures, "the capture times are let go with the order")
    }

    /// `view.sync_clock` on a photo of A, then on the photo of B taken at the same moment: B's clock is 60 s on, and the
    /// order follows at once; on B's photo twice, B's clock is as the camera set it again. Bursts (#106) are made for the
    /// order on screen: A's a3 and a4, a second apart, are one.
    func testSyncingACameraClockReordersThePhotos() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        let urls = writePhotos()
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(20) { self.names(viewer) == self.byClocks }, "\(names(viewer))")
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { viewer.burstsForTests?.fileCount == 7 })
        XCTAssertEqual(viewer.burstsForTests?.starts, [0, 1, 2, 3, 4, 6], "a3 and a4 one burst")
        viewer.perform(.bursts)

        XCTAssertEqual(viewer.pipeline.currentFile?.name, "a2.jpg")
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer)?.hasPrefix("Clock reference: Maker Body A #00A"), true, toastText(viewer) ?? "")
        viewer.perform(.first)
        viewer.perform(.next)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b2.jpg")
        let shown = try XCTUnwrap(viewer.pipeline.currentFile)
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "Clock of Maker Body B #00B: +01 min 00 s to match Maker Body A #00A")
        XCTAssertTrue(spin(10) { self.names(viewer) == self.synced }, "\(names(viewer))")
        XCTAssertEqual(viewer.pipeline.currentFile, shown, "the photo on screen stays")
        viewer.perform(.bursts)
        XCTAssertTrue(spin(5) { viewer.burstsForTests?.fileCount == 7 && viewer.burstsForTests?.starts.count == 6 })
        let bursts = try XCTUnwrap(viewer.burstsForTests)
        XCTAssertEqual(bursts.starts, Bursts(viewer.pipeline.files, index: viewer.pipeline.captureIndex, gap: 2).starts)
        XCTAssertEqual(bursts.range(containing: 4), 4..<6, "a3 and a4 still one burst, next to each other")
        viewer.perform(.bursts)

        // A third camera's photo has no time: nothing to sync.
        viewer.perform(.last)
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "No capture time in this photo")
        // Twice on one photo: its camera's clock as it was.
        XCTAssertTrue(spin(5) { viewer.pipeline.index == 6 })
        viewer.perform(.previous)
        viewer.perform(.previous)
        viewer.perform(.previous)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b2.jpg")
        viewer.perform(.syncClock)
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer), "Clock of Maker Body B #00B: as the camera set it")
        XCTAssertTrue(spin(10) { self.names(viewer) == self.byClocks }, "\(names(viewer))")
    }

    /// In another order the offset is kept for the session (the toast says where it shows) and nothing moves; a capture
    /// order chosen then takes it.
    func testAClockSyncedInAnotherOrderWaitsForTheCaptureOrder() throws {
        let viewer = try makeViewer()
        let urls = writePhotos()
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        viewer.perform(.syncClock)
        viewer.perform(.jump(4))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "b2.jpg")
        viewer.perform(.syncClock)
        XCTAssertEqual(toastText(viewer),
                       "Clock of Maker Body B #00B: +01 min 00 s to match Maker Body A #00A (for Sort by: Capture time)")
        spin(0.3)
        XCTAssertEqual(names(viewer), urls.map(\.lastPathComponent), "name order stays")
        XCTAssertNil(FolderScanner.captures)
        var config = AppConfig.default
        config.sort = .captured
        viewer.apply(config)
        XCTAssertTrue(spin(10) { self.names(viewer) == self.synced }, "\(names(viewer))")
    }

    func testClockOffsetText() {
        XCTAssertEqual(ViewerWindowController.clockOffsetText(60), "+01 min 00 s")
        XCTAssertEqual(ViewerWindowController.clockOffsetText(-4.5), "−4.50 s")
        XCTAssertEqual(ViewerWindowController.clockOffsetText(12), "+12 s")
        XCTAssertEqual(ViewerWindowController.clockOffsetText(3_723), "+1 h 02 min 03 s")
        XCTAssertEqual(ViewerWindowController.clockOffsetText(-90_000), "−1 d 1 h 00 min 00 s")
    }
}
