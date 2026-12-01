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
        /// How long a full tier takes (a NEF's full-size JPEG: ~0.12 s), and one from the RAW data more (a NEF's: ~0.58 s;
        /// beyond 0.15 s the speculative full tier of a pause leaves it alone).
        var fullDelay: TimeInterval = 0, rawDelay: TimeInterval = 0
        /// The RAW's size (set before it is opened).
        var size = (width: 6000, height: 4000)
        /// The screen tier is the full-size JPEG, a whole tier, as a ProRAW DNG's on a large display.
        var screenIsFullSize = false
        /// No JPEG in the file covers even its screen tier (a Sony ARW): every tier is its RAW decode.
        var withoutJPEG = false

        func probe(_ url: URL) throws -> ImageInfo {
            ImageInfo(pixelWidth: size.width, pixelHeight: size.height, orientation: .up, typeIdentifier: "com.nikon.raw-image",
                      hasAlpha: false, hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil, fromRAW: false)
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                    fromRAW: Bool) throws -> DecodedImage {
            if tier == .full {
                calls.mutate { $0.append(fromRAW) }
                let delay = fullDelay + (fromRAW || withoutJPEG ? rawDelay : 0)
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            }
            // The full tier's pixels at half the size too (unless the screen tier is full size): the tier, not its size, is
            // what this test is about.
            let width = tier == .preview ? min(480, size.width) : screenIsFullSize ? size.width : size.width / 2
            guard let pixels = pool.make(width: width, height: width * size.height / size.width, layout: .bgra8,
                                         alpha: .opaque, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
                throw DecodeError.outOfMemory
            }
            let source: RAWSource = withoutJPEG ? .rawOnly : tier == .full && fromRAW ? .raw : .jpeg
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: size.width, fullHeight: size.height, orientation: .up,
                                isHDR: false, decodeNanos: 1_000_000, rawSource: source)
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

    /// A RAW smaller than the view, whose screen tier is its full-size JPEG (a ProRAW DNG on a large display), with
    /// `embedded_jpeg = false`: at 100 % and beyond, where its line names what is on screen, its RAW decode replaces the
    /// JPEG; so at fit beyond 100 %, and at 100 %, where the whole image fits in the view.
    func testASmallRAWShowsItsRAWDecodeAt100PercentWithTheSettingOff() throws {
        // 12 MP: its RAW decode is not cheap enough for the speculative full tier before one is measured.
        let decoder = CameraRAWDecoder()
        decoder.size = (4032, 3024)
        decoder.screenIsFullSize = true
        let viewer = try makeViewer(toml: "[decode]\nembedded_jpeg = false\n", decoder: decoder)
        // A view a little larger than the RAW in device pixels, whatever the backing scale. The viewer's frame is saved
        // under its autosave name: this size must not become the next tests' windows'.
        let scale = viewer.window?.backingScaleFactor ?? 2
        viewer.window?.setFrameAutosaveName("")
        viewer.window?.setContentSize(NSSize(width: (4300 / scale).rounded(.up), height: (3300 / scale).rounded(.up)))
        openAndWait(viewer, try writeRAWs())
        XCTAssertGreaterThan(renderer(viewer).effectiveScale, 1.04, "fit, beyond 100 %")
        XCTAssertFalse(renderer(viewer).isZoomedBeyondFit)
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw }, "the RAW decode replaced the full-size JPEG")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("RAW") }, "\(hudParts(viewer))")
        viewer.perform(.zoomActual)
        XCTAssertFalse(renderer(viewer).isZoomedBeyondFit, "the image fits in the view at 100 %")
        spin(0.2)
        XCTAssertEqual(source(viewer), .raw)
        XCTAssertTrue(hudParts(viewer).contains("RAW"), "\(hudParts(viewer))")
        XCTAssertEqual(decoder.fullDecodes, [true])

        // The setting on at 100 %: the full-size JPEG replaces the RAW decode, decoded as a full tier (the screen tier
        // holds the same pixels, but the RAW decode stays on screen until a full tier replaces it).
        viewer.apply(.default)
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg }, "the camera's JPEG again")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("JPEG") }, "\(hudParts(viewer))")
        XCTAssertEqual(decoder.fullDecodes, [true, false])
        // j, and j again: the RAW decode, then the JPEG back on screen.
        viewer.perform(.raw)
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw })
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "Camera JPEG")
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg })
        XCTAssertEqual(decoder.fullDecodes, [true, false, true, false])
    }

    /// With keep zoom on at 100 %, a photo whose cached full tier is of the other kind than the setting now asks for gets
    /// the kind asked for when it is shown again: the setting turned off on the next photo, the first one comes back with
    /// its camera JPEG, and its RAW decode replaces it.
    func testAPhotoShownAgainGetsTheFullTierTheSettingNowAsksFor() throws {
        let decoder = CameraRAWDecoder()
        decoder.rawDelay = 0.2  // not decoded ahead: asked for
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, try writeRAWs())
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen })
        viewer.perform(.zoomKeep)
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.source(viewer) == .jpeg })
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "b.nef" && self.source(viewer) == .jpeg })
        var off = AppConfig.default
        off.embeddedJPEG = false
        viewer.apply(off)
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw })
        viewer.perform(.previous)
        XCTAssertEqual(viewer.displayedFile?.name, "a.nef")
        XCTAssertTrue(spin(5) { self.source(viewer) == .raw }, "a.nef's RAW decode replaced its cached JPEG")
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("RAW") }, "\(hudParts(viewer))")
        XCTAssertEqual(decoder.fullDecodes, [false, false, true, true])
    }

    /// A RAW whose screen tier already is its RAW decode (a Sony ARW: no JPEG in it covers even the screen) holds no
    /// full-size JPEG: `j` says so and decodes nothing, at fit as at 100 %, and the View menu shows the RAW decode.
    func testJOnARAWWithoutAFullSizeJPEGDecodesNothing() throws {
        let decoder = CameraRAWDecoder()
        decoder.withoutJPEG = true
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, try writeRAWs())
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen })
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "RAW decode: no full-size JPEG in this file")
        XCTAssertEqual(viewer.menuState(for: .raw), .on)
        waitUntilIdle(viewer)
        XCTAssertEqual(decoder.fullDecodes, [], "nothing decoded at fit")
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.source(viewer) == .rawOnly })
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("RAW") }, "\(hudParts(viewer))")
        viewer.perform(.raw)
        XCTAssertEqual(toastText(viewer), "RAW decode: no full-size JPEG in this file")
        waitUntilIdle(viewer)
        XCTAssertEqual(decoder.fullDecodes, [false])
    }

    /// Every decode asked for so far has landed, however slow the machine: the main queue drained (a plan queued there
    /// is made), then the pipeline idle (`runWhenIdle`).
    private func waitUntilIdle(_ viewer: ViewerWindowController, file: StaticString = #filePath, line: UInt = #line) {
        drainMainQueue(file: file, line: line)
        let idle = Locked(false)
        viewer.pipeline.runWhenIdle(lane: .cpu) { idle.mutate { $0 = true } }
        XCTAssertTrue(spin(10) { idle.value }, "the pipeline did not get idle", file: file, line: line)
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
