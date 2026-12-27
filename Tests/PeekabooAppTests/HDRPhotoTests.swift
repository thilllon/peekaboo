import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// `opt+d` (`view.hdr`, #130) on a headless viewer: the photo on screen in HDR, every other one as `[decode] hdr` says; the
/// key again, or another photo, and it is as every photo. A photo without HDR, an animation, compare's panes, a RAW decode
/// and a display without headroom say so and decode nothing.
final class HDRPhotoTests: ViewerTestCase {
    /// Photos of 6000 × 4000 with a gain map (`plain…`: without one; `moving…`: an animation; `.nef`: a camera RAW), whose
    /// screen tiers have half their size.
    private final class GainMapDecoder: ImageDecoder, @unchecked Sendable {
        /// The decodes asked for in a range: file, tier and range.
        let asked = Locked<[String]>([])
        private let flags = Locked((held: false, fails: false, fullHeld: false, probesHeld: false, usualHeld: false))
        /// The decodes asked for in a range wait while it is on.
        var held: Bool { get { flags.value.held } set { flags.mutate { $0.held = newValue } } }
        /// They fail.
        var fails: Bool { get { flags.value.fails } set { flags.mutate { $0.fails = newValue } } }
        /// The full tiers as the setting says wait.
        var fullHeld: Bool { get { flags.value.fullHeld } set { flags.mutate { $0.fullHeld = newValue } } }
        /// Every tier as the setting says waits.
        var usualHeld: Bool { get { flags.value.usualHeld } set { flags.mutate { $0.usualHeld = newValue } } }
        /// The probes wait: nothing is known of a file, nor decoded.
        var probesHeld: Bool { get { flags.value.probesHeld } set { flags.mutate { $0.probesHeld = newValue } } }

        func probe(_ url: URL) throws -> ImageInfo {
            while probesHeld { Thread.sleep(forTimeInterval: 0.002) }
            let name = url.lastPathComponent, isRAW = url.pathExtension == "nef", moves = name.hasPrefix("moving")
            return ImageInfo(pixelWidth: 6000, pixelHeight: 4000, orientation: .up,
                             typeIdentifier: isRAW ? "com.nikon.raw-image" : moves ? "public.heics" : "public.jpeg",
                             hasAlpha: false, hasGainMap: !isRAW && !name.hasPrefix("plain"), frameCount: moves ? 9 : 1,
                             colorProfileName: nil, exif: ["format": "JPEG baseline"])
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            while usualHeld || fullHeld && tier == .full { Thread.sleep(forTimeInterval: 0.002) }
            return try make(tier, pool, hdr: ImageIODecoder.decodeHDR && tier != .preview)
        }

        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, hdr: Bool) throws -> DecodedImage {
            asked.mutate { $0.append("\(url.lastPathComponent) \(tier) \(hdr ? "HDR" : "SDR")") }
            while held { Thread.sleep(forTimeInterval: 0.002) }
            if fails { throw DecodeError.unsupported("range") }
            return try make(tier, pool, hdr: hdr)
        }

        private func make(_ tier: Tier, _ pool: PixelBufferPool, hdr: Bool) throws -> DecodedImage {
            let width = tier == .preview ? 480 : tier == .screen ? 3000 : 6000
            let space = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)!
            guard let pixels = pool.make(width: width, height: width * 2 / 3, layout: hdr ? .rgba16f : .bgra8, alpha: .opaque,
                                         colorSpace: space) else { throw DecodeError.outOfMemory }
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: 6000, fullHeight: 4000, orientation: .up, isHDR: hdr,
                                decodeNanos: 1_000_000)
        }
    }

    private let decoder = GainMapDecoder()

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard !ImageIODecoder.hdrForcedByEnvironment else { throw XCTSkip("PEEKABOO_HDR is set") }
    }

    override func tearDown() {
        (decoder.held, decoder.fullHeld, decoder.probesHeld, decoder.usualHeld) = (false, false, false, false)
        ImageIODecoder.decodeHDR = false
        super.tearDown()
    }

    /// A viewer on `names[0]`, sharp, in a view of 900 × 600 points (their bytes are no image: the decoder stands for them).
    private func open(_ names: [String], toml: String? = nil, line: UInt = #line) throws -> ViewerWindowController {
        let urls = try names.map { name in
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let viewer = try makeViewer(toml: toml, decoder: decoder)
        viewer.window?.setContentSize(NSSize(width: 900, height: 600))
        // The full tier only when a test asks for it, not for a photo that a slow machine looks at for longer.
        var config = viewer.pipeline.config
        config.tuning.fullMaxCostMs = 0
        viewer.pipeline.updateConfig(config)
        openAndWait(viewer, [urls[0]], line: line)
        XCTAssertTrue(spin(5) { viewer.shownTierForTests == .screen }, line: line)
        return viewer
    }

    private func shown(_ viewer: ViewerWindowController) -> String {
        renderer(viewer).image.map { "\($0.tier) \($0.isHDR ? "HDR" : "SDR")" } ?? "nothing"
    }

    private func press(_ viewer: ViewerWindowController) {
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_D, characters: "d", modifiers: .option)))
    }

    /// What the frames presented from now on show, each change once.
    private func frames(of viewer: ViewerWindowController) -> Locked<[String]> {
        let seen = Locked<[String]>([]), main = renderer(viewer), present = main.onPresent
        main.onPresent = { [weak self, weak viewer] drawable in
            if let self, let viewer {
                let now = self.shown(viewer)
                if seen.value.last != now { seen.mutate { $0.append(now) } }
            }
            present?(drawable)
        }
        return seen
    }

    func testTheKeyShowsThePhotoOnScreenInHDRAndBack() throws {
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let item = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu?.items.first {
            ($0.representedObject as? ActionBox)?.action == .hdr
        })
        XCTAssertEqual(item.keyEquivalent, "d")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.option])

        let viewer = try open(["a.jpg", "b.jpg"], toml: "[hud]\nmode = \"full\"\n")
        let main = renderer(viewer)
        func shownRow() -> String? {
            let content: HUDContent? = property(hud(viewer), "content")
            return content?.details.first { $0.label == "Shown" }?.value
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.zoomIn)
        let view = main.sharedView, scale = main.effectiveScale
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        decoder.held = true
        press(viewer)
        XCTAssertEqual(toastText(viewer), "HDR")
        XCTAssertEqual(viewer.menuState(for: .hdr), .on)
        XCTAssertTrue(spin(5) { !self.decoder.asked.value.isEmpty })
        spin(0.05)
        XCTAssertEqual(shown(viewer), "screen SDR", "until the HDR one is ready")
        XCTAssertTrue(spin(5) { shownRow() == "screen 3000×2000" }, shownRow() ?? "")
        func frames() -> Int { self.property(viewer, "framesRendered") ?? 0 }
        let before = frames()
        decoder.held = false
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        XCTAssertGreaterThan(frames(), before)
        XCTAssertTrue(spin(5) { shownRow() == "screen 3000×2000 HDR" }, shownRow() ?? "")
        XCTAssertEqual(main.sharedView, view, "nothing moved")
        XCTAssertEqual(main.effectiveScale, scale)
        XCTAssertEqual(main.quarterTurns, 1)

        press(viewer)
        XCTAssertEqual(toastText(viewer), "SDR")
        XCTAssertEqual(shown(viewer), "screen SDR", "at once")
        XCTAssertEqual(main.sharedView, view)
        XCTAssertEqual(main.quarterTurns, 1)
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        XCTAssertEqual(decoder.asked.value, ["a.jpg screen HDR"])
        // Pressed twice before the HDR one is there: nothing changes on screen.
        decoder.held = true
        press(viewer)
        press(viewer)
        decoder.held = false
        spin(0.2)
        XCTAssertEqual(shown(viewer), "screen SDR")
    }

    /// Leaving the photo ends it, also back and forth between two photos: the neighbours are SDR, ready as before, and so
    /// is the photo on the way back. Its HDR pixels are freed. From the second photo on, the photo and its three neighbours
    /// fill the renderer's places: none of them goes for the HDR one.
    func testAStepAwayAndBackShowsSDR() throws {
        let viewer = try open(["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"])
        viewer.perform(.next)
        let main = renderer(viewer), files = viewer.pipeline.files
        func allReady() -> Bool {
            (0..<4).allSatisfy { i in viewer.pipeline.best(for: files[i]).map { main.isPrepared($0) } ?? false }
        }
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen SDR" && allReady() }, "the photo's and the neighbours' GPU images")
        let own = try XCTUnwrap(main.image), before = main.preparedStats
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        weak let pixels = main.image?.pixels
        spin(0.1)
        XCTAssertEqual(main.preparedStats.evicted, before.evicted, "a GPU image went for it")
        XCTAssertEqual(main.preparedStats.made, before.made + 1)
        XCTAssertTrue(main.isPrepared(own))
        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile?.name, "c.jpg")
        XCTAssertEqual(shown(viewer), "screen SDR")
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        XCTAssertTrue(spin(5) { pixels == nil }, "its HDR pixels were not freed")
        viewer.perform(.previous)
        XCTAssertEqual(viewer.displayedFile?.name, "b.jpg")
        XCTAssertEqual(shown(viewer), "screen SDR")
        viewer.perform(.next)
        viewer.perform(.previous)
        spin(0.2)
        XCTAssertEqual(shown(viewer), "screen SDR")
        XCTAssertEqual(decoder.asked.value, ["b.jpg screen HDR"], "no other photo, and this one once")
    }

    /// At 100 %, the full tier in HDR takes the place of the SDR one, never a screen tier, which would blur the picture; at
    /// fit it is the screen tier, and the full one once zoomed in.
    func testAt100PercentTheFullTierTakesItsPlace() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full SDR" })
        decoder.held = true
        press(viewer)
        XCTAssertTrue(spin(5) { !self.decoder.asked.value.isEmpty })
        XCTAssertEqual(shown(viewer), "full SDR")
        decoder.held = false
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full HDR" })
        XCTAssertEqual(decoder.asked.value, ["a.jpg full HDR"])
        press(viewer)
        XCTAssertEqual(shown(viewer), "full SDR", "at once")

        viewer.perform(.zoomFit)
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full HDR" })
        spin(0.1)
        XCTAssertEqual(decoder.asked.value, ["a.jpg full HDR", "a.jpg screen HDR", "a.jpg full HDR"])
    }

    /// Switched at fit and zoomed in while the HDR screen tier decodes, with the photo's own full tier on screen: that one
    /// stays until the full tier in HDR is there.
    func testZoomingInWhileItDecodesNeverBlursThePicture() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full SDR" })
        viewer.perform(.zoomFit)
        decoder.held = true
        press(viewer)
        XCTAssertTrue(spin(5) { self.decoder.asked.value == ["a.jpg screen HDR"] })
        viewer.perform(.zoomActual)
        let seen = frames(of: viewer)
        XCTAssertTrue(spin(5) { self.decoder.asked.value == ["a.jpg screen HDR", "a.jpg full HDR"] }, "at once")
        decoder.held = false
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full HDR" })
        spin(0.1)
        XCTAssertFalse(seen.value.contains { $0.hasPrefix("screen") }, "\(seen.value)")
        XCTAssertEqual(decoder.asked.value.count, 2)
    }

    /// The photo's own full tier lands while it is shown in HDR: it is not shown, and ready for the way back, whose first
    /// frame shows it. The HDR pixels are freed with that frame.
    func testAFullTierThatLandsMeanwhileIsReadyForTheWayBack() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        let main = renderer(viewer), file = try XCTUnwrap(viewer.pipeline.currentFile)
        decoder.fullHeld = true
        viewer.perform(.zoomActual)
        viewer.perform(.zoomFit)
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        decoder.fullHeld = false
        XCTAssertTrue(spin(5) { viewer.pipeline.cachedTiers(for: file).contains(.full) })
        let own = try XCTUnwrap(viewer.pipeline.tier(for: file, atLeast: 6000))
        XCTAssertTrue(spin(5) { main.isPyramidComplete(for: own) }, "not prepared")
        XCTAssertEqual(shown(viewer), "screen HDR")
        weak let pixels = main.image?.pixels
        press(viewer)
        XCTAssertEqual(shown(viewer), "full SDR")
        XCTAssertFalse(main.isWaitingForLevel)
        XCTAssertEqual(main.layer.pixelFormat, .bgra8Unorm)
        XCTAssertTrue(spin(5) { pixels == nil }, "its HDR pixels were not freed")
    }

    /// Saved again in another app while it is shown in HDR (a rename over it, which the folder's listing finds): the new
    /// version is shown, as every photo.
    func testANewVersionOfThePhotoIsShown() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        weak let pixels = renderer(viewer).image?.pixels
        let saving = folder.appendingPathComponent(".saving-a.jpg")
        try Data("a.jpg, edited".utf8).write(to: saving)
        XCTAssertEqual(rename(saving.path, folder.appendingPathComponent("a.jpg").path), 0)
        XCTAssertTrue(spin(30) { self.shown(viewer) == "screen SDR" }, "the version before is still on screen")
        XCTAssertEqual(viewer.displayedFile?.name, "a.jpg")
        XCTAssertEqual(viewer.displayedFile?.byteSize, 13)
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        XCTAssertTrue(spin(5) { pixels == nil })
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
    }

    /// Written in place, the photo shows its new version in HDR at the key. The key again, before one of its own tiers of that
    /// version is there: the first sharp one takes the place of the HDR picture.
    func testTheWayBackBeforeTheNewVersionsOwnTiersAreThere() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        spin(0.05)
        let file = try FileHandle(forWritingTo: folder.appendingPathComponent("a.jpg"))
        try file.write(contentsOf: Data("a.jpg, edited".utf8))
        try file.close()
        decoder.usualHeld = true
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        XCTAssertEqual(viewer.pipeline.currentFile.map(viewer.pipeline.cachedTiers), [], "decoded anew")
        press(viewer)
        XCTAssertEqual(toastText(viewer), "SDR")
        XCTAssertEqual(shown(viewer), "screen HDR", "nothing else to show yet")
        decoder.usualHeld = false
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen SDR" }, "the HDR picture stayed")
    }

    /// A command of another app (#134) hears how the key's action ended.
    func testACommandHearsHowItEnded() throws {
        let viewer = try open(["a.jpg", "plain.jpg"])
        func run() -> CommandAnswer? {
            var answer: CommandAnswer?
            viewer.run(Action.hdr.id) { answer = $0 }
            XCTAssertTrue(spin(5) { answer != nil })
            return answer
        }
        XCTAssertEqual(run(), .text("HDR"))
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        XCTAssertEqual(run(), .text("SDR"))
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "plain.jpg" && self.shown(viewer) == "screen SDR" })
        XCTAssertEqual(run(), .failed("No HDR in this photo"))
        // It is about the photo on screen as it came.
        viewer.perform(.previous)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "a.jpg" && self.shown(viewer) == "screen SDR" })
        var answer: CommandAnswer?
        viewer.run(Action.hdr.id) { answer = $0 }
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { answer != nil })
        XCTAssertEqual(answer, .failed("Another photo came on screen first: nothing done"))
    }

    /// The key at a photo nothing is known of yet says so.
    func testBeforeThePhotoIsDecodedTheKeySaysSo() throws {
        let viewer = try open((0..<30).map { String(format: "p%02d.jpg", $0) })
        decoder.probesHeld = true
        viewer.perform(.last)
        press(viewer)
        XCTAssertEqual(toastText(viewer), "Still opening “p29.jpg”: try again in a moment")
        XCTAssertNil(viewer.pipeline.switchedToHDR)
        decoder.probesHeld = false
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "p29.jpg" && self.shown(viewer) == "screen SDR" })
    }

    /// What has no HDR to show says so and decodes nothing.
    func testWhatHasNoHDRSaysSo() throws {
        let viewer = try open(["plain.jpg", "moving.heic", "raw.nef", "a.jpg"])
        press(viewer)
        XCTAssertEqual(toastText(viewer), "No HDR in this photo")
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        func go(to name: String) {
            viewer.pipeline.files.firstIndex { $0.name == name }.map { viewer.perform(.first); viewer.perform(.jump($0)) }
            XCTAssertTrue(spin(5) { viewer.displayedFile?.name == name && viewer.shownTierForTests ?? .preview > .preview }, name)
        }
        go(to: "moving.heic")
        press(viewer)
        XCTAssertEqual(toastText(viewer), "HDR: not for an animation")
        go(to: "raw.nef")
        press(viewer)
        XCTAssertEqual(toastText(viewer), "No HDR in this photo")

        go(to: "a.jpg")
        viewer.displayHeadroom = { 1 }
        press(viewer)
        XCTAssertEqual(toastText(viewer), "This display shows no HDR")
        spin(0.1)
        XCTAssertEqual(decoder.asked.value, [])
        XCTAssertNil(viewer.pipeline.switchedToHDR)
        viewer.displayHeadroom = { 16 }
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
    }

    /// Compare's panes show photos as `[decode] hdr` says: the key says so there, and entering it ends a photo's HDR.
    func testCompareShowsEveryPhotoAsTheSettingSays() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        weak let pixels = renderer(viewer).image?.pixels
        viewer.perform(.compare(2))
        let panes = try XCTUnwrap(viewer.comparePanesForTests)
        XCTAssertTrue(spin(5) { panes.renderers.allSatisfy { $0.image?.tier == .screen } })
        XCTAssertEqual(panes.renderers.map { $0.image?.isHDR }, [false, false])
        XCTAssertTrue(spin(5) { pixels == nil }, "held by the single view")
        press(viewer)
        XCTAssertEqual(toastText(viewer), "HDR: for one photo on screen, not in compare mode")
        XCTAssertNil(viewer.pipeline.switchedToHDR)
        viewer.perform(.compare(2))
        XCTAssertEqual(shown(viewer), "screen SDR")
        XCTAssertEqual(decoder.asked.value.count, 1)
    }

    /// A RAW+JPEG pair: the JPEG in HDR; `j` ends it and shows the RAW's decode, which has none.
    func testAPairShowsItsJPEGInHDRNotItsRAWsDecode() throws {
        try Data("RAW".utf8).write(to: folder.appendingPathComponent("a.nef"))
        let viewer = try open(["a.jpg", "b.jpg"])
        XCTAssertNotNil(viewer.pipeline.currentFile?.pairedRAW)
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        viewer.perform(.raw)
        XCTAssertEqual(shown(viewer), "screen SDR")
        XCTAssertNil(viewer.pipeline.switchedToHDR)
        XCTAssertTrue(spin(5) { self.renderer(viewer).image?.rawSource == .raw })
        press(viewer)
        XCTAssertEqual(toastText(viewer), "No HDR in the RAW decode")
        viewer.perform(.raw)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full SDR" && self.renderer(viewer).image?.rawSource == nil })
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer).hasSuffix("HDR") })
        XCTAssertEqual(decoder.asked.value.count, 2)
    }

    func testAnHDRDecodeThatFailsSaysSoAndLeavesThePhoto() throws {
        let viewer = try open(["a.jpg", "b.jpg"])
        decoder.fails = true
        press(viewer)
        XCTAssertTrue(spin(5) { self.toastText(viewer) == "HDR: decoding failed" })
        XCTAssertEqual(shown(viewer), "screen SDR")
        XCTAssertNil(hudMessage(viewer))
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)

        // Its full tier, once zoomed in: the photo is shown in SDR at once, and its own full tier follows.
        decoder.fails = false
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        XCTAssertEqual(toastText(viewer), "HDR")
        (decoder.fails, decoder.fullHeld) = (true, true)
        viewer.perform(.zoomActual)
        XCTAssertTrue(spin(5) { self.toastText(viewer) == "HDR: decoding failed" })
        XCTAssertEqual(shown(viewer), "screen SDR")
        decoder.fullHeld = false
        XCTAssertTrue(spin(5) { self.shown(viewer) == "full SDR" })
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
    }

    /// `[decode] hdr = true`: every photo in HDR, and the key shows the one on screen in SDR, on any display.
    func testWithTheSettingOnTheKeyShowsSDR() throws {
        let viewer = try open(["a.jpg", "b.jpg"], toml: "[decode]\nhdr = true\n")
        viewer.displayHeadroom = { 1 }
        XCTAssertEqual(shown(viewer), "screen HDR")
        XCTAssertEqual(viewer.menuState(for: .hdr), .on)
        press(viewer)
        XCTAssertEqual(toastText(viewer), "SDR")
        XCTAssertEqual(viewer.menuState(for: .hdr), .off)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen SDR" })
        press(viewer)
        XCTAssertEqual(toastText(viewer), "HDR")
        XCTAssertEqual(shown(viewer), "screen HDR")
        press(viewer)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen SDR" })
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen HDR" })
        XCTAssertEqual(decoder.asked.value, ["a.jpg screen SDR", "a.jpg screen SDR"])
        // The setting off again while a photo is switched: SDR, like every photo.
        viewer.apply(.default)
        XCTAssertTrue(spin(5) { self.shown(viewer) == "screen SDR" })
        press(viewer)
        XCTAssertEqual(toastText(viewer), "This display shows no HDR")
    }
}
