import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// A camera RAW at 100 % (#97) on a headless viewer: the HUD says whether the full tier on screen is the camera's JPEG
/// or the RAW decode, `j` (`view.raw`) switches the photo on screen, and `[decode] embedded_jpeg` chooses for every
/// photo. A decoder stands for the RAWs: ImageIO cannot write one.
final class RAWFullTierTests: ViewerTestCase {
    /// A 6000 × 4000 camera RAW: a screen tier of half its size (more than fit needs, so that fit asks for no full tier),
    /// and a full tier from its full-size JPEG, or its RAW decode with `fromRAW`. Records the full tier's decodes.
    final class CameraRAWDecoder: ImageDecoder, @unchecked Sendable {
        private let calls = Locked<[Bool]>([])
        var fullDecodes: [Bool] { calls.value }
        /// How long a full tier takes (a NEF's full-size JPEG: ~0.12 s).
        var fullDelay: TimeInterval = 0

        func probe(_ url: URL) throws -> ImageInfo {
            ImageInfo(pixelWidth: 6000, pixelHeight: 4000, orientation: .up, typeIdentifier: "com.nikon.raw-image",
                      hasAlpha: false, hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil, fromRAW: false)
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                    fromRAW: Bool) throws -> DecodedImage {
            if tier == .full {
                calls.mutate { $0.append(fromRAW) }
                if fullDelay > 0 { Thread.sleep(forTimeInterval: fullDelay) }
            }
            // The full tier's pixels at half the size too: the tier, not its size, is what this test is about.
            let width = tier == .preview ? 480 : 3000
            guard let pixels = pool.make(width: width, height: width * 2 / 3, layout: .bgra8, alpha: .opaque,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw DecodeError.outOfMemory }
            let source: RAWSource = tier == .full && fromRAW ? .raw : .jpeg
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: 6000, fullHeight: 4000, orientation: .up, isHDR: false,
                                decodeNanos: 1_000_000, rawSource: source)
        }
    }

    private func hudParts(_ viewer: ViewerWindowController) -> [String] {
        let content: HUDContent? = property(hud(viewer), "content")
        return (content?.line ?? "").components(separatedBy: "  ·  ")
    }

    /// Two RAW files (their bytes are no image: the decoder stands for them).
    private func writeRAWs() throws -> [URL] {
        try ["a.nef", "b.nef"].map { name in
            let url = folder.appendingPathComponent(name)
            try Data("RAW".utf8).write(to: url)
            return url
        }
    }

    private func source(_ viewer: ViewerWindowController) -> RAWSource? {
        guard let image = renderer(viewer).image, image.tier == .full else { return nil }
        return image.rawSource
    }

    func testTheHUDNamesTheFullTierOnScreenAndJSwitchesIt() throws {
        let decoder = CameraRAWDecoder()
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, try writeRAWs())
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen })
        XCTAssertFalse(hudParts(viewer).contains("JPEG"), "at fit, the screen tier: no label \(hudParts(viewer))")
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg }, "100 %: the camera's full-size JPEG")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("JPEG") }, "\(hudParts(viewer))")
        XCTAssertEqual(viewer.menuState(for: .raw), .off)

        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_J, characters: "j")))
        XCTAssertEqual(toastText(viewer), "RAW decode")
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw }, "the RAW decode replaced it")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("RAW") }, "\(hudParts(viewer))")
        XCTAssertFalse(hudParts(viewer).contains("JPEG"))
        XCTAssertEqual(viewer.menuState(for: .raw), .on)

        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Camera JPEG")
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg })
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("JPEG") }, "\(hudParts(viewer))")
        XCTAssertEqual(decoder.fullDecodes, [false, true, false])
        XCTAssertEqual(viewer.displayedFile?.name, "a.nef")
    }

    /// `[decode] embedded_jpeg = false`: the RAW decode at 100 %. Turned on while zoomed in, the camera's JPEG replaces
    /// it, and off again, the RAW decode.
    func testTheSettingChoosesTheFullTier() throws {
        let decoder = CameraRAWDecoder()
        let viewer = try makeViewer(toml: "[decode]\nembedded_jpeg = false\n", decoder: decoder)
        openAndWait(viewer, try writeRAWs())
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen })
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw })
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("RAW") }, "\(hudParts(viewer))")
        viewer.apply(.default)
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg }, "the setting on: the JPEG replaces the RAW decode")
        var off = AppConfig.default
        off.embeddedJPEG = false
        viewer.apply(off)
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw })
        XCTAssertEqual(decoder.fullDecodes, [true, false, true])
    }

    /// At 100 % the line names the screen tier on screen (the camera's JPEG, magnified) while the full tier decodes, so
    /// that the full tier of the same kind lands without a new line to draw; with keep zoom on, the next photo's line drawn
    /// ahead has the label too, and the step swaps it in.
    func testTheLabelNeedsNoNewLineWhenTheFullTierLands() throws {
        let decoder = CameraRAWDecoder()
        decoder.fullDelay = 0.3
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, try writeRAWs())
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen })
        viewer.perform(.zoomActual)
        XCTAssertEqual(viewer.shownTierForTests, .screen, "the full tier still decodes")
        XCTAssertTrue(hudParts(viewer).contains("JPEG"), "the screen tier, the camera's JPEG: \(hudParts(viewer))")
        XCTAssertTrue(spin(5) { !self.hud(viewer).isDrawing && self.hud(viewer).shownText.line?.hasSuffix("  ·  JPEG") == true })
        let drawn = hud(viewer).boxesDrawn
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg }, "the full tier landed")
        spin(0.2)
        XCTAssertEqual(hud(viewer).boxesDrawn, drawn, "no new line for the full tier of the kind on screen")

        viewer.perform(.zoomKeep)
        XCTAssertTrue(spin(5) { viewer.neighbourLinesDrawnForTests }, "the next photo's line is drawn ahead")
        viewer.perform(.next)
        let line = hud(viewer).shownText.line ?? ""
        XCTAssertTrue(line.hasPrefix("b.nef") && line.hasSuffix("  ·  Zoom 100%  ·  JPEG"), "swapped in at the step: \(line)")
    }

    /// Another image than a RAW: no label at 100 %, and `j` says so.
    func testAnImageThatIsNoRAWHasNoLabel() throws {
        let urls = writeSequence(2, width: 3000, height: 2000)
        let viewer = try makeViewer()
        openAndWait(viewer, urls)
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.renderer(viewer).image.map(ViewerWindowController.isFullResolution) == true },
                      "full resolution on screen (the screen tier, on a screen as large as the image)")
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Not a RAW file")
        spin(0.2)
        XCTAssertFalse(hudParts(viewer).contains { $0 == "JPEG" || $0 == "RAW" }, "\(hudParts(viewer))")
    }
}
