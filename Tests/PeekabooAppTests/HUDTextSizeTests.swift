import AppKit
import QuartzCore
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The size of the HUD's text, `[hud] font_size` (#128): everything the HUD draws follows it in proportion, a change of
/// config.toml applies at once (the lines drawn ahead for the neighbours too), and whatever the size nothing overlaps or
/// leaves the window.
final class HUDTextSizeTests: ViewerTestCase {
    private let line = "IMG_0042.HEIC  ·  42/5000  ·  ★3+ 12  ·  ✗ 4  ·  Picks 37/40  ·  6240×4160  ·  Zoom 18%  ·  ★★★ ⚑ Pick"
    private let rows: [HUDContent.Row] = [
        .init(label: "Camera", value: "FUJIFILM X100V"), .init(label: "Lens", value: "FE 100-400mm F4.5-5.6 GM OSS"),
        .init(label: "Exposure", value: "23 mm  f/5.6  1/500 s  ISO 160"), .init(label: "Date", value: "2026-11-24 14:03"),
        .init(label: "Profile", value: "Display P3"), .init(label: "Format", value: "HEIC · HDR gain map · 24 frames"),
        .init(label: "Pixels", value: "6240×4160 (26.0 MP)"), .init(label: "Size", value: "12.4 MB"),
        .init(label: "Shown", value: "screen 3456×2304 HDR"),
    ]

    @discardableResult
    private func settle(_ hud: HUD) -> Bool { spin(5) { !hud.isDrawing } }

    /// A full HUD at `points`: line, details and badge, laid out in `size`.
    private func makeHUD(_ points: CGFloat, size: CGSize, scale: CGFloat = 2) -> HUD {
        let hud = HUD(parent: CALayer())
        hud.style = HUDStyle(fontSize: points)
        hud.layout(size: size, topInset: 28, scale: scale)
        hud.mode = .full
        hud.setContent(HUDContent(line: line, details: rows, badge: "Auto-advance →"))
        XCTAssertTrue(settle(hud), "\(points) pt: boxes drawn over and over")
        return hud
    }

    private func layer(_ hud: HUD, _ name: String) throws -> CALayer {
        let value = try XCTUnwrap(Mirror(reflecting: hud).children.first { $0.label == name }?.value)
        return try XCTUnwrap(value as? CALayer ?? (value as? TextBox)?.box, name)
    }

    /// Points of the first glyph of the text in `layer`.
    private func points(_ layer: CALayer) throws -> CGFloat {
        let text = try XCTUnwrap(layer.sublayers?.compactMap { $0 as? CATextLayer }.first?.string as? NSAttributedString)
        return try XCTUnwrap(text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize
    }

    /// 12 points is the design; at 24 every text is twice as large, and so are the boxes around it (their edges on whole
    /// points).
    func testEverythingFollowsTheSizeInProportion() throws {
        let size = CGSize(width: 4000, height: 3000)
        let help = [(title: "Navigate", lines: [(keys: "→  Space", title: "Next Image")])]
        var frames: [[CGSize]] = [], fonts: [[CGFloat]] = []
        for points in [12, 24] as [CGFloat] {
            let hud = makeHUD(points, size: size)
            hud.showToast("Copied path")
            hud.setMessage("Cannot open “a.jpg”\nDamaged file")
            hud.setHelp(help)
            XCTAssertTrue(settle(hud))
            let boxes = try ["badge", "toast", "message", "help"].map { try layer(hud, $0) }
            frames.append([try XCTUnwrap(hud.shownFrames.line).size, try XCTUnwrap(hud.shownFrames.details).size]
                + boxes.map(\.frame.size))
            fonts.append(try boxes.map { try self.points($0) })
        }
        XCTAssertEqual(HUDStyle().lineFont.pointSize, 12)
        XCTAssertEqual(HUDStyle().detailFont.pointSize, 11)
        XCTAssertEqual(HUDStyle().padding, CGSize(width: 9, height: 5))
        XCTAssertEqual(fonts[0], [12, 13, 15, 12.5], "badge, toast, message, help at 12 points")
        XCTAssertEqual(fonts[1], [24, 26, 30, 25])
        for (name, small, large) in zip3(["line", "details", "badge", "toast", "message", "help"], frames[0], frames[1]) {
            // (The system font sets larger text a little tighter.)
            XCTAssertEqual(large.width / small.width, 2, accuracy: 0.2, name)
            XCTAssertEqual(large.height / small.height, 2, accuracy: 0.12, name)
        }
    }

    private func zip3<A, B, C>(_ a: [A], _ b: [B], _ c: [C]) -> [(A, B, C)] { zip(a, zip(b, c)).map { ($0, $1.0, $1.1) } }

    /// The sizes looked at, in the window Peekaboo opens and in a small one, at 1x and 2x: the line and the badge share
    /// their row, the details are above the line and below the title bar and the message, the toast and the message are
    /// clear of the line, and the help's columns lie side by side in its panel, all in the window.
    func testNothingOverlapsOrLeavesTheWindow() throws {
        let toast = "config.toml:17: unknown action \"nav.nxt\" (did you mean \"nav.next\"?), and the previous configuration stays active"
        for size in [CGSize(width: 1280, height: 820), CGSize(width: 700, height: 480)] {
            for scale in [1, 2] as [CGFloat] {
                for points in [9, 12, 18, 24, 36] as [CGFloat] {
                    let what = "\(Int(points)) pt in \(Int(size.width))×\(Int(size.height)) @\(Int(scale))x"
                    let hud = makeHUD(points, size: size, scale: scale)
                    let window = CGRect(origin: .zero, size: size)
                    let badge = try layer(hud, "badge").frame
                    var info = try XCTUnwrap(hud.shownFrames.line), details = try XCTUnwrap(hud.shownFrames.details)
                    XCTAssertTrue(window.contains(info) && window.contains(badge), "\(what): line \(info), badge \(badge)")
                    XCTAssertLessThanOrEqual(info.maxX, badge.minX - 8, "\(what): the line runs into the badge")
                    XCTAssertGreaterThan(info.width, size.width / 3, "\(what): no room for the line")
                    XCTAssertLessThanOrEqual(details.maxY, info.minY - 6, "\(what): the details run into the line")
                    XCTAssertGreaterThanOrEqual(details.minY, 28, "\(what): the details run under the title bar")
                    XCTAssertLessThanOrEqual(details.maxX, size.width - 12, what)

                    hud.showToast(toast)
                    let toastBox = try layer(hud, "toast").frame
                    XCTAssertTrue(window.contains(toastBox) && toastBox.maxY <= info.minY, "\(what): toast \(toastBox)")
                    hud.setMessage("Cannot open “IMG_0042 with a rather long name.HEIC”\nDamaged file or not an image")
                    XCTAssertTrue(settle(hud), "\(what): boxes drawn over and over")
                    let message = try layer(hud, "message").frame
                    info = try XCTUnwrap(hud.shownFrames.line)
                    XCTAssertTrue(window.contains(message) && message.maxY <= info.minY, "\(what): message \(message)")
                    // The largest text leaves no room for the details below a message in the small window.
                    XCTAssertEqual(hud.shownFrames.details == nil, points == 36 && size.width == 700, what)
                    details = hud.shownFrames.details ?? CGRect(x: 0, y: size.height, width: 0, height: 0)
                    XCTAssertGreaterThanOrEqual(details.minY, message.maxY, "\(what): the details run into the message")

                    hud.setHelp(KeyLabels.helpSections(.default))
                    let panel = try layer(hud, "help")
                    XCTAssertTrue(window.contains(panel.frame), "\(what): help \(panel.frame)")
                    let columns = (panel.sublayers ?? []).map(\.frame)
                    XCTAssertGreaterThan(columns.count, 1, what)
                    for column in columns {
                        XCTAssertTrue(panel.bounds.contains(column), "\(what): column \(column) out of the panel \(panel.bounds)")
                    }
                    for (left, right) in zip(columns, columns.dropFirst()) {
                        XCTAssertLessThan(left.maxX, right.minX, "\(what): the help's columns overlap")
                    }
                }
            }
        }
    }

    /// The badge is one line that keeps clear of the info line and the details, in the narrowest places too: a small window
    /// and one of four compare panes, whose line may be in the badge's corner.
    func testTheBadgeStaysOneLine() throws {
        for (size, pane) in [(CGSize(width: 1280, height: 820), CGSize(width: 639, height: 409)),
                             (CGSize(width: 700, height: 480), CGSize(width: 349, height: 239)),
                             (CGSize(width: 460, height: 400), nil)] as [(CGSize, CGSize?)] {
            for points in [9, 12, 18, 24, 36] as [CGFloat] {
                let what = "\(points) pt in \(pane ?? size) of \(size)"
                let hud = makeHUD(points, size: size)
                hud.paneSize = pane
                XCTAssertTrue(settle(hud))
                let badge = try layer(hud, "badge")
                let text = try XCTUnwrap(badge.sublayers?.first as? CATextLayer), info = try XCTUnwrap(hud.shownFrames.line)
                XCTAssertFalse(text.isWrapped, "\(what): the badge wraps")
                XCTAssertLessThanOrEqual(try XCTUnwrap((text.string as? NSAttributedString)?.size().width), text.frame.width, what)
                XCTAssertLessThanOrEqual(badge.frame.height, info.height, what)
                // In the pane at the bottom right, the line begins where the pane does.
                let left = size.width - (pane ?? size).width
                XCTAssertLessThanOrEqual(left + info.maxX, badge.frame.minX - 8, "\(what): the line runs into the badge")
                if let details = hud.shownFrames.details {
                    XCTAssertLessThanOrEqual(details.maxY, badge.frame.minY, "\(what): the badge lies over the details")
                }
            }
        }
    }

    /// Wrapped text is drawn whole whatever fonts draw it: a name in Hangul, kanji or with an emoji has taller lines than
    /// the text's own font says, and a word too long for a line is cut in two. A toast at many sizes and widths, and a
    /// compare pane's reason.
    func testNothingIsCutFromWrappedText() throws {
        /// The last row with ink of `layer` as it is, and with all the height it could want.
        func lastInk(_ layer: CATextLayer) throws -> (shown: Int, whole: Int) {
            func last(_ height: CGFloat) throws -> Int {
                let copy = CATextLayer()
                (copy.isWrapped, copy.truncationMode, copy.alignmentMode) = (layer.isWrapped, layer.truncationMode, layer.alignmentMode)
                (copy.font, copy.fontSize, copy.string) = (layer.font, layer.fontSize, layer.string)
                copy.bounds = CGRect(x: 0, y: 0, width: layer.bounds.width, height: height)
                let width = Int(layer.bounds.width), rows = Int(height.rounded(.up))
                let context = try XCTUnwrap(CGContext(data: nil, width: width, height: rows, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                copy.render(in: context)
                let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                return (0..<rows).last { y in (0..<width).contains { pixels[(y * width + $0) * 4 + 3] > 60 } } ?? -1
            }
            return (try last(layer.bounds.height), try last(layer.bounds.height * 2 + 100))
        }
        // 31 points in 740: a word cut in two that is two points wider than in one piece.
        let sizes: [CGFloat] = stride(from: 9, through: 36, by: 4.25) + [31], widths: [CGFloat] = stride(from: 330, through: 900, by: 19) + [740]
        var wrapped = 0
        for text in ["Moved “제주도 가족 여행 사진 0001.HEIC” to “2026년 여름 고른 사진” · Undo with ⌘Z",
                     "Cannot open “家族旅行の写真その一.jpg”\nDamaged file or not an image",
                     "Cannot open “2026-12-28_very_long_name_without_any_space_whatsoever_0001_final_final.jpeg”\nUnsupported format",
                     "Copied “🏖 beach day.jpg” to “⭐️ picks of the summer” · ⌘Z",
                     "Cannot open “a\u{2028}b c d e f g h i j k l m n.jpg”\nDamaged file or not an image"] {
            for points in sizes {
                for width in widths {
                    let toast = TextBox(cornerRadius: 8, alpha: 0)
                    toast.set(style: HUDStyle(fontSize: points), maxWidth: width) {
                        NSAttributedString(string: text, attributes: [
                            .font: NSFont.systemFont(ofSize: $0.scaled(13), weight: .semibold), .foregroundColor: NSColor.white,
                        ])
                    }
                    guard toast.text.isWrapped else { continue }
                    wrapped += 1
                    let (shown, whole) = try lastInk(toast.text)
                    XCTAssertGreaterThanOrEqual(shown, whole - 1, "“\(text)” at \(points) pt, \(width) wide")
                }
            }
        }
        XCTAssertGreaterThan(wrapped, 100)

        let pane = ComparePanes.Pane()
        let name = "제주도 가족 여행 사진 첫째 날 0001.HEIC"
        let file = ImageFile(url: folder.appendingPathComponent(name), name: name, byteSize: 0, modified: 0, fileID: 0)
        pane.show(nil, of: file, key: nil)
        for width in [365, 639] as [CGFloat] {
            pane.layer.bounds = CGRect(x: 0, y: 0, width: width, height: 900)
            for points in stride(from: 9, through: 36, by: 1.5) as StrideThrough<CGFloat> {
                pane.textStyle = HUDStyle(fontSize: points)
                pane.setFailure("Damaged file or not an image")
                let label = try XCTUnwrap(pane.layer.sublayers?.compactMap { $0 as? CATextLayer }.first)
                let (shown, whole) = try lastInk(label)
                XCTAssertGreaterThanOrEqual(shown, whole - 1, "the reason at \(points) pt, in a pane \(width) wide")
            }
        }
    }

    /// Text of several lines is drawn whole at every size: the details' last row and a toast's last line have their ink, in
    /// their place and as far from the box's bottom as the padding says.
    func testTheLastLineIsDrawnAtEverySize() throws {
        let device = RenderContext.shared.device
        for half in stride(from: 12, through: 72, by: 1) {
            let style = HUDStyle(fontSize: CGFloat(half) / 2)
            let rows = (1...10).map { HUDContent.Row(label: "Row", value: $0 == 10 ? "gjpyQ" : "x") }
            let box = try XCTUnwrap(HUDBox.draw(HUDBoxKey(text: .details(rows), maxWidth: 2000, scale: 1, style: style),
                                                device: device))
            let width = box.texture.width, height = box.texture.height
            var pixels = [UInt8](repeating: 0, count: width * height)
            box.texture.getBytes(&pixels, bytesPerRow: width, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            assertInk(style, height: height, lines: 10, of: style.detailFont) { y in
                pixels[(y * width)..<((y + 1) * width)].contains { $0 > 40 }
            }

            let toast = TextBox(cornerRadius: 8, alpha: 0)
            let font = NSFont.systemFont(ofSize: style.scaled(13), weight: .semibold)
            toast.set(style: style, maxWidth: 2000) { _ in
                NSAttributedString(string: "Copied 12 of 40 picks\nto Album\ngjpyQ", attributes: [
                    .font: font, .foregroundColor: NSColor.white,
                ])
            }
            let size = toast.box.bounds.size
            let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                                  bytesPerRow: Int(size.width) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: toast.text.frame.minX, y: size.height - toast.text.frame.maxY)
            toast.text.render(in: context)
            let ink = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            assertInk(style, height: Int(size.height), lines: 3, of: font) { y in
                (0..<Int(size.width)).contains { ink[(y * Int(size.width) + $0) * 4 + 3] > 40 }
            }
        }
    }

    /// The lowest pixel row with ink is the last line's (`lines` of `font` in all), above the padding.
    private func assertInk(_ style: HUDStyle, height: Int, lines: CGFloat, of font: NSFont, line: UInt = #line,
                           hasInk: (Int) -> Bool) {
        guard let last = (0..<height).last(where: hasInk).map(CGFloat.init) else {
            return XCTFail("\(style.fontSize) pt: nothing drawn", line: line)
        }
        let padding = style.padding.height, pitch = font.ascender - font.descender + font.leading
        XCTAssertGreaterThan(last, padding + (lines - 0.6) * pitch, "\(style.fontSize) pt: the last line is missing", line: line)
        XCTAssertLessThanOrEqual(last, CGFloat(height) - padding + 1, "\(style.fontSize) pt: the last line is cut", line: line)
    }

    /// A toast too long for the window wraps (Core Animation draws a single line that does not fit as nothing at all).
    func testALongToastWraps() throws {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 500, height: 400), topInset: 28, scale: 2)
        hud.showToast("Copied path")
        let single = try layer(hud, "toast").frame.height
        hud.showToast(String(repeating: "Copied 12 of 40 picks to Album · ", count: 5))
        let box = try layer(hud, "toast")
        XCTAssertGreaterThan(box.frame.height, single * 1.8)
        XCTAssertLessThanOrEqual(box.frame.width, 500 - 40)
        XCTAssertEqual((box.sublayers?.first as? CATextLayer)?.isWrapped, true)
    }

    /// A change applies to everything on screen in the same turn (the line once it is drawn), the line and the details
    /// keep clear of each other at every turn of it, and nothing of the size before is shown for the new one.
    func testAChangeLaysOutWhatIsShown() throws {
        let hud = makeHUD(12, size: CGSize(width: 1600, height: 1000))
        hud.showToast("Copied path", seconds: 60)
        hud.setMessage("No images in “Album”")
        hud.setHelp(KeyLabels.helpSections(.default))
        XCTAssertTrue(settle(hud))
        let before = try XCTUnwrap(hud.shownFrames.line), drawn = hud.boxesDrawn
        hud.style = HUDStyle(fontSize: 18)
        XCTAssertEqual(try points(layer(hud, "badge")), 18)
        XCTAssertEqual(try points(layer(hud, "toast")), 19.5)
        XCTAssertEqual(try points(layer(hud, "message")), 22.5)
        XCTAssertGreaterThan(try points(layer(hud, "help")), 12.5)
        XCTAssertEqual(hud.shownFrames.line?.size, before.size, "the line stays until the new one is drawn")
        XCTAssertTrue(settle(hud))
        XCTAssertEqual(hud.boxesDrawn, drawn + 2, "the line and the details, once each")
        XCTAssertEqual(try XCTUnwrap(hud.shownFrames.line).height / before.height, 1.5, accuracy: 0.05)
        // Back: the boxes of 12 points are still there, and show in the same turn.
        hud.style = HUDStyle()
        XCTAssertEqual(hud.shownFrames.line, before)
        XCTAssertEqual(hud.boxesDrawn, drawn + 2)
    }

    /// The help is laid out once: the size at which it fits is found from the widths of its lines, not by trying. The same
    /// again (a reload of config.toml), and a resize that leaves its columns as they are, lay out nothing.
    func testTheHelpIsLaidOutOnce() throws {
        let sections = KeyLabels.helpSections(.default)
        for size in [CGSize(width: 1280, height: 820), CGSize(width: 700, height: 480), CGSize(width: 2560, height: 1400)] {
            for points in [9, 12, 18, 24, 36] as [CGFloat] {
                let what = "\(points) pt in \(size)"
                let hud = HUD(parent: CALayer())
                hud.style = HUDStyle(fontSize: points)
                hud.layout(size: size, topInset: 28, scale: 2)
                hud.setHelp(sections)
                // Text's width does not quite follow its size: where a size only just does not fit, the next one is tried.
                XCTAssertLessThanOrEqual(hud.helpLayouts, points == 12 ? 1 : 2, what)
                let laidOut = hud.helpLayouts, panel = try layer(hud, "help"), before = panel.frame
                hud.setHelp(KeyLabels.helpSections(.default))
                hud.layout(size: CGSize(width: size.width + 2, height: size.height), topInset: 28, scale: 2)
                XCTAssertEqual(hud.helpLayouts, laidOut, what)
                XCTAssertEqual(panel.frame, before.offsetBy(dx: 1, dy: 0), "\(what): in the middle of the new size")
                hud.layout(size: CGSize(width: size.width - 200, height: size.height - 100), topInset: 28, scale: 2)
                XCTAssertTrue(CGRect(x: 0, y: 0, width: size.width - 200, height: size.height - 100).contains(panel.frame), what)
            }
        }
    }

    // MARK: In the viewer

    private func content(_ viewer: ViewerWindowController) -> HUDContent { property(hud(viewer), "content") ?? HUDContent() }

    /// The height the line is shown at.
    private func lineHeight(_ viewer: ViewerWindowController) -> CGFloat { hud(viewer).shownFrames.line?.height ?? 0 }

    /// A reload of config.toml with another size draws the line of the photo on screen and those of the neighbours at it:
    /// the next step shows its own in its frame, at the new size, as every step does.
    func testAConfigChangeDrawsTheNeighboursLinesAtTheNewSizeToo() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8, width: 1600, height: 1067)
        openAndWait(viewer, [urls[2]])
        func waitForTheLines() {
            XCTAssertTrue(spin(5) { viewer.neighbourLinesDrawnForTests && !self.hud(viewer).isDrawing })
            XCTAssertEqual(hud(viewer).shownText.line, content(viewer).line)
        }
        waitForTheLines()
        let small = lineHeight(viewer)
        var config = AppConfig.default
        config.hudFontSize = 24
        viewer.apply(config)
        XCTAssertTrue(spin(5) { self.lineHeight(viewer) > small * 1.8 }, "the line at 24 points: \(lineHeight(viewer))")
        waitForTheLines()
        let large = lineHeight(viewer)
        for action in [Action.next, .next, .previous] {
            viewer.perform(action)
            XCTAssertEqual(hud(viewer).shownText.line, content(viewer).line, "\(action.id): the line was not drawn ahead")
            XCTAssertEqual(lineHeight(viewer), large, accuracy: 2, "\(action.id): a line of the size before")
            spin(0.34)
            waitForTheLines()
        }
    }

    /// With large text too, a step from a photo that cannot be opened, and one back to it, show the line and the details
    /// drawn ahead: those of the neighbours are drawn for a view without this photo's message.
    func testAStepFromABrokenPhotoShowsTheNextLineAtOnce() throws {
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\nfont_size = 36\n")
        // Rows enough that the details fit between the line and the message only as smaller text.
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "FUJIFILM", kCGImagePropertyTIFFModel: "X100V"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifLensModel: "XF 23mm F2", kCGImagePropertyExifDateTimeOriginal: "2026:11:24 14:03:00",
            ] as [CFString: Any],
        ]
        let urls = (0..<8).map { i in
            writeImage(folder.appendingPathComponent("img0\(i).jpg"), width: 1600, height: 1067, gray: 0.3, properties: properties)
        }
        try Data("not a jpeg".utf8).write(to: urls[3])
        // Opened on it, so that the neighbours' lines are first drawn under its message.
        viewer.open([urls[3]])
        func waitForTheLines() {
            XCTAssertTrue(spin(10) {
                !viewer.isListingPendingForTests && !self.hud(viewer).isDrawing && self.hud(viewer).shownText.line == self.content(viewer).line
            }, "\(hud(viewer).shownText)")
            spin(0.4)
        }
        XCTAssertTrue(spin(10) { self.hud(viewer).messageText != nil })
        waitForTheLines()
        for action in [Action.next, .previous, .previous, .next, .next, .next] {
            viewer.perform(action)
            XCTAssertEqual(hud(viewer).shownText.line, content(viewer).line, "\(action.id): the line was not drawn ahead")
            XCTAssertEqual(hud(viewer).shownText.details, content(viewer).details, "\(action.id): nor the details")
            waitForTheLines()
        }
    }

    /// A larger setting never ends in a smaller reason in a compare pane, however small the pane, and the reason stays
    /// above the info line where the pane has room for both.
    func testAPanesReasonNeverShrinksAsTheTextGrows() throws {
        let pane = ComparePanes.Pane()
        let url = folder.appendingPathComponent("IMG_0003.jpg")
        pane.show(nil, of: ImageFile(url: url, name: url.lastPathComponent, byteSize: 0, modified: 0, fileID: 0), key: nil)
        for size in [CGSize(width: 349, height: 239), CGSize(width: 229, height: 199), CGSize(width: 639, height: 409)] {
            pane.layer.bounds = CGRect(origin: .zero, size: size)
            var before: CGFloat = 0
            for points in stride(from: 9, through: 36, by: 0.5) as StrideThrough<CGFloat> {
                let style = HUDStyle(fontSize: points)
                pane.textStyle = style
                pane.setFailure("Damaged file or not an image")
                let label = try XCTUnwrap(pane.layer.sublayers?.compactMap { $0 as? CATextLayer }.first)
                XCTAssertGreaterThanOrEqual(label.fontSize, before, "\(points) pt in \(size)")
                XCTAssertTrue(pane.layer.bounds.contains(label.frame), "\(points) pt in \(size): \(label.frame)")
                XCTAssertLessThanOrEqual(label.frame.maxY, size.height - HUD.lineRow(style), "\(points) pt in \(size): under the line")
                before = label.fontSize
            }
            XCTAssertGreaterThan(before, 13, "\(size)")
        }
    }

    /// Compare mode: the line and the details keep to the selected pane at large sizes too, and a pane that cannot show
    /// its photo says so at the text's size, in the pane.
    func testComparePanesFollowTheSize() throws {
        let viewer = try makeViewer(toml: "[hud]\nmode = \"full\"\nfont_size = 24\n")
        let urls = writeSequence(4, width: 1200, height: 800)
        try Data("not a jpeg".utf8).write(to: urls[1])
        viewer.window?.setContentSize(NSSize(width: 460, height: 800))
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(4))
        let compare = try XCTUnwrap(viewer.comparePanesForTests)
        XCTAssertTrue(spin(10) { compare.panes[1].showsFailure })
        let scale = viewer.window?.backingScaleFactor ?? 2
        let pane = CGRect(x: 0, y: 0, width: compare.paneSize.width * scale, height: compare.paneSize.height * scale)
        XCTAssertTrue(spin(10) {
            viewer.redraw()
            let boxes = compare.selectedRenderer.overlay.prefix(2)
            return !self.hud(viewer).isDrawing && boxes.count == 2 && boxes.allSatisfy { pane.contains($0.rect) }
        }, "\(compare.selectedRenderer.overlay.map(\.rect)) in \(pane)")
        func reason() -> CATextLayer? { compare.panes[1].layer.sublayers?.compactMap { $0 as? CATextLayer }.first }
        let label = try XCTUnwrap(reason())
        XCTAssertEqual(label.fontSize, 26)
        XCTAssertTrue(compare.panes[1].layer.bounds.contains(label.frame))
        XCTAssertGreaterThan(label.frame.height, 90, "more lines of it than 44 points at 12, 88 at 24, have room for")
        viewer.apply(try AppConfig(toml: "[hud]\nmode = \"full\"\n"))
        XCTAssertEqual(label.fontSize, 13)
        XCTAssertEqual(label.frame.height, 44)
        viewer.perform(.escape)
        XCTAssertTrue(spin(5) { !self.hud(viewer).isDrawing && self.hud(viewer).shownText.line == self.content(viewer).line })
        XCTAssertNil(hud(viewer).paneSize, "the line has the view again")
    }
}
