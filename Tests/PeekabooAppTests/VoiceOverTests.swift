import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// What the viewer tells VoiceOver (#128): the photo on screen, compare mode's panes and the help as accessibility
/// elements, and the photo and the toasts said once stepping pauses. VoiceOver itself is never on: the tests read the
/// elements through the accessibility methods and listen to the announcements themselves.
final class VoiceOverTests: ViewerTestCase {
    /// What VoiceOver was told.
    private var events: [VoiceOver.Event] = []
    private var said: [String] {
        events.compactMap { if case .announcement(let text) = $0 { return text } else { return nil } }
    }

    private func view(_ viewer: ViewerWindowController) -> ViewerView { property(viewer, "viewerView")! }
    private func value(_ element: NSAccessibilityProtocol) -> String? { element.accessibilityValue() as? String }
    private func children(_ viewer: ViewerWindowController) -> [ViewerElement] {
        view(viewer).accessibilityChildren() as? [ViewerElement] ?? []
    }

    /// `quietTime`: longer where keys must follow each other within it, also on a busy machine.
    private func turnOn(_ viewer: ViewerWindowController, quietTime: TimeInterval = 0.25) throws {
        viewer.setVoiceOver(true) { [weak self] in self?.events.append($0) }
        let voiceOver: VoiceOver = try XCTUnwrap(property(viewer, "voiceOver"))
        voiceOver.quietTime = quietTime
        self.quietTime = quietTime
    }

    private var quietTime: TimeInterval = 0.25

    /// Until something more is said, and long enough for anything that would come after it.
    private func waitForWords(line: UInt = #line) {
        let before = said.count
        XCTAssertTrue(spin(5) { said.count > before }, "nothing was said", line: line)
        spin(1.5 * quietTime)
    }

    /// Writes the tags of `url` as the actions do; skips the test where the volume stores no Finder tags.
    private func mark(_ url: URL, flag: String? = nil, rating: Int = 0, label: String? = nil) throws {
        var tags = FileOperations.tags(of: url)
        if let flag { tags = FileOperations.flag(flag, in: tags) }
        if rating > 0 { tags = FileOperations.rating(rating, star: "★", in: tags) }
        if let label { tags = FileOperations.label(label, in: tags, labelNames: NSWorkspace.shared.fileLabels) }
        try FileOperations().setTags(tags, of: url)
        guard !FileOperations.tags(of: url).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
    }

    // MARK: Elements

    /// The view is an image named as the HUD names the photo, whose value says its position and marks in words, and that
    /// it is a RAW+JPEG pair. A step changes what is read, with nothing told to it.
    func testThePhotoOnScreenIsReadInWords() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        try mark(urls[1], flag: "pick", rating: 3, label: "red")
        try Data("raw".utf8).write(to: folder.appendingPathComponent("img02.CR3"))
        openAndWait(viewer, [urls[0]])
        let view = view(viewer), red = FileTags.labelNames[6]
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .image)
        XCTAssertEqual(view.accessibilityLabel(), "img00.jpg")
        XCTAssertEqual(value(view), "1 of 3")
        XCTAssertEqual(view.accessibilityChildren()?.count, 0)
        let window = try XCTUnwrap(viewer.window)
        let found = NSAccessibility.unignoredChildren(from: [try XCTUnwrap(window.contentView)])
        XCTAssertTrue(found.first as? NSView === view, "not found from the window: \(found)")
        XCTAssertTrue(window.accessibilityFocusedUIElement as? NSView === view, "not what VoiceOver reads first")

        viewer.perform(.next)
        XCTAssertEqual(view.accessibilityLabel(), "img01.jpg")
        let words = "2 of 3, 3 stars, Pick, label \(red)"
        XCTAssertTrue(spin(5) { value(view) == words }, value(view) ?? "nothing")

        viewer.perform(.next)
        XCTAssertEqual(value(view), "3 of 3, RAW and JPEG")
    }

    /// Thousands are grouped as they are said, and a filtered set counts its own photos.
    func testThePositionInWords() throws {
        let viewer = try makeViewer()
        let first = writeSequence(1)[0]
        for i in 1..<1200 {
            try FileManager.default.linkItem(at: first, to: folder.appendingPathComponent(String(format: "link%04d.jpg", i)))
        }
        openAndWait(viewer, [first])
        XCTAssertEqual(value(view(viewer)), "1 of 1,200")
        viewer.perform(.last)
        XCTAssertEqual(value(view(viewer)), "1,200 of 1,200")

        let other = root.appendingPathComponent("marked", isDirectory: true)
        let urls = writeSequence(4, in: other)
        try mark(urls[1], flag: "pick")
        try mark(urls[3], flag: "pick", rating: 4)
        let held = DispatchQueue(label: "the folder's tag read")
        held.suspend()
        viewer.picksReadQueue = held
        openAndWait(viewer, [urls[1]])
        viewer.perform(.picksOnly)
        XCTAssertTrue(spin(5) { value(view(viewer)) == "1 of an unknown number of picks, Pick" }, value(view(viewer)) ?? "nothing")
        held.resume()
        XCTAssertTrue(spin(5) { value(view(viewer)) == "1 of 2 picks, Pick" }, value(view(viewer)) ?? "nothing")
        viewer.perform(.flag("none"))
        XCTAssertTrue(spin(5) { value(view(viewer)) == "not a pick" }, value(view(viewer)) ?? "nothing")
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { value(view(viewer)) == "1 of 1 pick, 4 stars, Pick" }, value(view(viewer)) ?? "nothing")
        viewer.perform(.filter("none"))
        viewer.perform(.filter("rating:3"))
        viewer.perform(.last)
        XCTAssertTrue(spin(5) { value(view(viewer))?.hasPrefix("1 of 1 in 3 stars or more, 4 stars") == true },
                      value(view(viewer)) ?? "nothing")
    }

    /// What the message in the middle says is read: nothing open, a folder without images, a photo that cannot be shown.
    func testTheMessagesAreRead() throws {
        let viewer = try makeViewer()
        viewer.showEmpty(nil)
        XCTAssertEqual(view(viewer).accessibilityLabel(), "Drop images or a folder here, or press Command O to open")
        XCTAssertEqual(value(view(viewer)), "")

        viewer.open([folder])
        XCTAssertTrue(spin(5) {
            view(viewer).accessibilityLabel() == "No images in “images”, Drop images here or press Command O"
        }, view(viewer).accessibilityLabel() ?? "nothing")

        let urls = writeSequence(1)
        try Data("<html></html>".utf8).write(to: folder.appendingPathComponent("wrong.jpg"))
        openAndWait(viewer, urls)
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { value(view(viewer))?.hasPrefix("2 of 2, cannot be opened: ") == true },
                      value(view(viewer)) ?? "nothing")
        XCTAssertEqual(view(viewer).accessibilityLabel(), "wrong.jpg")
    }

    /// Compare mode: the view is a group of its panes, each an image with its photo's name and state where it is on
    /// screen, one of them selected. The arrows move the selection, not the elements.
    func testEachPaneOfCompareModeIsAnElement() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5)
        openAndWait(viewer, [urls[1]])
        viewer.perform(.compare(2))
        let view = view(viewer), panes = children(viewer)
        XCTAssertEqual(view.accessibilityRole(), .group)
        XCTAssertEqual(panes.map { $0.accessibilityRole() }, [.image, .image])
        XCTAssertEqual(panes.map { $0.accessibilityLabel() }, ["img01.jpg", "img02.jpg"])
        XCTAssertEqual(panes.map(value), ["selected, 2 of 5", "3 of 5"])
        XCTAssertEqual(panes.map { $0.isAccessibilitySelected() }, [true, false])
        XCTAssertTrue(panes.allSatisfy { $0.accessibilityParent() as? NSView === view })
        let whole = view.accessibilityFrame(), frames = panes.map { $0.accessibilityFrame() }
        XCTAssertTrue(frames.allSatisfy { whole.contains($0) && $0.width < whole.width / 2 }, "\(frames) in \(whole)")
        XCTAssertLessThan(frames[0].maxX, frames[1].minX)

        viewer.perform(.next)
        XCTAssertEqual(panes.map(value), ["2 of 5", "selected, 3 of 5"])
        XCTAssertTrue(zip(children(viewer), panes).allSatisfy { $0 === $1 }, "the cursor would lose its element")
        XCTAssertEqual(view.accessibilityLabel(), "img02.jpg", "the group names the photo on screen")

        viewer.perform(.compare(2))
        XCTAssertEqual(view.accessibilityRole(), .image)
        XCTAssertEqual(children(viewer).count, 0)
    }

    /// The open help is read line by line, its keys in words.
    func testTheHelpIsReadLineByLine() throws {
        let viewer = try makeViewer(toml: "[keys]\n\"cmd+shift+right\" = \"nav.last\"")
        openAndWait(viewer, writeSequence(2))
        viewer.perform(.help)
        let lines = children(viewer).compactMap(value)
        XCTAssertEqual(children(viewer).first?.accessibilityRole(), .staticText)
        let config: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        let sections = KeyLabels.helpSections(config.config.keymap)
        XCTAssertEqual(lines.count, sections.reduce(0) { $0 + 1 + $1.lines.count })
        XCTAssertEqual(lines.first, sections[0].title)
        XCTAssertTrue(lines.contains { $0.hasPrefix("Last Image: ") && $0.contains("Shift Command Right Arrow") },
                      lines.joined(separator: "\n"))
        viewer.perform(.escape)
        XCTAssertEqual(children(viewer).count, 0)
    }

    /// Each line of the help is outlined where it is on screen, so that it is found there, at another window size too.
    func testTheHelpsLinesAreWhereTheyShow() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, writeSequence(2))
        viewer.perform(.help)
        let view = view(viewer)
        for size in [NSSize(width: 1280, height: 820), NSSize(width: 800, height: 600)] {
            viewer.window?.setContentSize(size)
            let panel = try XCTUnwrap(property(hud(viewer), "help") as CALayer?).frame
            let onScreen = NSAccessibility.screenRect(fromView: view, rect: panel).insetBy(dx: -1, dy: -1)
            let lines = children(viewer), frames = lines.map { $0.accessibilityFrame() }
            XCTAssertTrue(frames.allSatisfy { onScreen.contains($0) && $0.width > 10 && $0.height > 4 }, "\(frames) in \(onScreen)")
            for (i, frame) in frames.enumerated() {
                if i > 0 {  // (the screen's y goes up)
                    XCTAssertTrue(frame.maxY < frames[i - 1].minY + 0.5 || frame.minX > frames[i - 1].minX + 10,
                                  "\(value(lines[i]) ?? "") at \(frame) is not after the line before, at \(frames[i - 1])")
                }
                let found = view.accessibilityHitTest(CGPoint(x: frame.midX, y: frame.midY)) as? ViewerElement
                XCTAssertTrue(found === lines[i], "at \(value(lines[i]) ?? ""): \(found.flatMap(value) ?? "nothing")")
            }
            // Where the text layers have their ink: a line's frame holds its own, the gap between two columns has none.
            let columns: [CATextLayer] = try XCTUnwrap(property(hud(viewer), "helpColumns"))
            let first = try XCTUnwrap(columns.first), last = try XCTUnwrap(ink(of: first).last) + panel.minY + first.frame.minY
            let inFirst = lines.map { hud(viewer).helpLineFrame(self.index(of: $0)) }.filter { $0.minX < panel.minX + first.frame.maxX }
            let bottom = try XCTUnwrap(inFirst.last)
            XCTAssertTrue(bottom.minY < last && last < bottom.maxY, "the last line's ink ends at \(last), its frame is \(bottom)")
        }
    }

    /// A window so small that it cuts the help: a line it does not show is nowhere, not infinitely far away.
    func testLinesCutFromTheHelpAreNowhere() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, writeSequence(2))
        viewer.perform(.help)
        viewer.window?.setContentSize(NSSize(width: 300, height: 200))
        let frames = children(viewer).map { hud(viewer).helpLineFrame(index(of: $0)) }
        XCTAssertTrue(frames.contains(.zero), "nothing is cut")
        XCTAssertTrue(frames.allSatisfy { $0 == .zero || view(viewer).bounds.contains($0) }, "\(frames)")
        XCTAssertTrue(children(viewer).allSatisfy { !$0.accessibilityFrame().isInfinite && !$0.accessibilityFrame().isNull })
    }

    private func index(of element: ViewerElement) -> Int {
        if case .line(let index, _) = element.part { return index }
        return -1
    }

    /// The rows of `layer` (points from its top) that have ink.
    private func ink(of layer: CATextLayer) -> [CGFloat] {
        let width = Int(layer.bounds.width), height = Int(layer.bounds.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return [] }
        layer.render(in: context)
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        return (0..<height).filter { y in (0..<width).contains { pixels[(y * width + $0) * 4 + 3] > 60 } }.map { CGFloat($0) }
    }

    /// A punctuation key is named, as VoiceOver may not speak the mark alone.
    func testTheKeysOfTheHelpInWords() {
        XCTAssertEqual(VoiceOver.keys("."), "Period")
        XCTAssertEqual(VoiceOver.keys("⌘,"), "Command Comma")
        XCTAssertEqual(VoiceOver.keys("⇧,  ⇧R  ⌘L"), "Shift Comma or Shift R or Command L")
        XCTAssertEqual(VoiceOver.keys("-  ⌘-  Num-"), "Minus or Command Minus or Num Minus")
        XCTAssertEqual(VoiceOver.keys("[ ]  g g"), "Left Bracket Right Bracket or g g")
        XCTAssertEqual(VoiceOver.keys("⌥→  Swipe ←  Middle Click"), "Option Right Arrow or Swipe Left Arrow or Middle Click")
        let labels = KeyLabels.helpSections(.default).flatMap { $0.lines.map(\.keys) }.map(VoiceOver.keys)
        XCTAssertEqual(labels.filter { $0.contains { $0.isPunctuation || $0.isSymbol } }, [], "a mark is left as it is")
    }

    /// More Content has the info line and full mode's details, whatever the HUD shows, and auto-advance's badge.
    func testTheInfoOverlayIsInMoreContent() throws {
        let viewer = try makeViewer(toml: "[hud]\nmode = \"off\"")
        openAndWait(viewer, writeSequence(2))
        func details() -> [String: String] {
            Dictionary(uniqueKeysWithValues: view(viewer).accessibilityCustomContent.map { ($0.label, $0.value) })
        }
        XCTAssertTrue(details()["Info"]?.hasPrefix("img00.jpg, 1 of 2, 1200×800, Zoom ") == true, "\(details())")
        XCTAssertEqual(details()["Pixels"], "1200×800 (1.0 MP)")
        XCTAssertNil(details()["Auto-advance"])
        viewer.perform(.autoAdvance)
        XCTAssertEqual(details()["Auto-advance"], "on, to the next photo")
    }

    /// An animation's frame is a count.
    func testAnAnimationsFrameIsRead() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [try writeGIF(folder.appendingPathComponent("a.gif"), delay: 0.25)])
        viewer.perform(.frameNext)  // (whether it plays by itself is up to the Mac's settings)
        func frame() -> String? { view(viewer).accessibilityCustomContent.first { $0.label == "Frame" }?.value }
        XCTAssertTrue(spin(5) { frame() == "2 of 4, paused" }, frame() ?? "no such row")
    }

    /// Only counts are said as such in More Content: not a shutter speed, nor a folder's name.
    func testShutterSpeedsAndFolderNamesAreNoCounts() throws {
        let viewer = try makeViewer(toml: "[general]\nrecursive = true\n")
        let exif: [CFString: Any] = [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifFocalLength: 35,
            kCGImagePropertyExifISOSpeedRatings: [100],
        ] as [CFString: Any]]
        for (month, count) in [("2024/12", 2), ("2025/01", 1)] {
            let day = folder.appendingPathComponent(month, isDirectory: true)
            try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
            for i in 0..<count {
                writeImage(day.appendingPathComponent("img\(i).jpg"), width: 1200, height: 800, gray: 0.4, properties: exif)
            }
        }
        viewer.open([folder])
        func details() -> [String: String] {
            Dictionary(uniqueKeysWithValues: view(viewer).accessibilityCustomContent.map { ($0.label, $0.value) })
        }
        XCTAssertTrue(spin(10) { value(view(viewer)) == "1 of 3" && details()["Exposure"] != nil }, "\(details())")
        XCTAssertEqual(details()["Exposure"], "35 mm  f/2.8  1/250 s  ISO 100")
        XCTAssertEqual(view(viewer).accessibilityLabel(), "2024/12 › img0.jpg")
        XCTAssertTrue(details()["Info"]?.hasPrefix("2024/12 › img0.jpg, 1 of 3, 1200×800, Zoom ") == true, "\(details())")
    }

    /// The HUD's signs as they are said.
    func testTheSignsOfTheHUDInWords() {
        func words(_ text: String, star: String = "★") -> String { VoiceOver.words(text, star: star) }
        XCTAssertEqual(words("★★★ · Target reached: 40 picks"), "3 stars, Target reached: 40 picks")
        XCTAssertEqual(words("★"), "1 star")
        XCTAssertEqual(words("**", star: "*"), "2 stars")
        XCTAssertEqual(words("First in ★3+"), "First in 3 stars or more")
        XCTAssertEqual(words("a...b.jpg", star: "."), "a...b.jpg", "a name keeps its dots")
        XCTAssertEqual(words("Moved to Trash · ⌘Z"), "Moved to Trash, Command Z")
        XCTAssertEqual(words("Resumed at 42/5000 · ⇧Home goes to the first image"),
                       "Resumed at 42 of 5000, Shift Home goes to the first image")
        XCTAssertEqual(words("Paused · frame 3/24"), "Paused, frame 3 of 24")
        XCTAssertEqual(words("Copied to 2024/12 · 1/250 s"), "Copied to 2024/12, 1/250 s")
        func counts(_ text: String) -> String { VoiceOver.words(text, star: "★", counts: true) }
        XCTAssertEqual(counts("  ·  Picks 3/40  ·  ✗ 12  ·  ⚑ Pick  ·  ● Red"), ", Picks 3 of 40, 12 rejects, Pick, label Red")
        XCTAssertEqual(counts("3/24 · paused"), "3 of 24, paused")
        XCTAssertEqual(counts("  ·  1/9  ·  ★3+ 1  ·  ✗ 1  ·  ★★★"), ", 1 of 9, 1 photo with 3 stars or more, 1 reject, 3 stars")
        XCTAssertEqual(counts("  ·  ★3+ 1/9  ·  ★1+ 12  ·  ✗ 10"), ", 3 stars or more 1 of 9, 12 photos with 1 star or more, 10 rejects")
        XCTAssertEqual(words("Filter: ★3+ · 1"), "Filter: 3 stars or more, 1")
    }

    // MARK: Announcements

    /// A step is said once stepping pauses, and a skim says the photo it ends on alone.
    func testAPhotoIsSaidOnceSteppingPauses() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(18)[0]])
        try turnOn(viewer, quietTime: 0.6)
        spin(2 * quietTime)
        XCTAssertEqual(events, [], "the photo on screen is read by VoiceOver itself")

        var steps = QuickSteps()
        let words = { (i: Int) in String(format: "img%02d.jpg, %d of 18", i, i + 1) }
        for i in 1...14 {  // longer than the pause
            steps.willStep(to: words(i))
            viewer.perform(.next, isRepeat: i > 1)
            spin(0.05)
        }
        let paused = steps.paused(for: quietTime)
        if said.last != words(14) { waitForWords() }
        XCTAssertEqual(said.last, "img14.jpg, 15 of 18")
        XCTAssertEqual(said.dropLast().filter { !paused.contains($0) }, [], "said while stepping")
        XCTAssertEqual(events.count, said.count)
        XCTAssertEqual(Set(said).count, said.count, "\(said)")
        let before = said.count
        viewer.perform(.next)
        waitForWords()
        XCTAssertEqual(said.last, "img15.jpg, 16 of 18")
        // A mark is the toast's to say, not the photo's again.
        viewer.toast("Copied path")
        waitForWords()
        XCTAssertEqual(said.last, "Copied path")
        XCTAssertEqual(said.count, before + 2)
    }

    /// Toasts are said in words: a rating, with the photo auto-advance goes on to after it; `Last image` once however
    /// long the key is held; a batch's progress never.
    func testToastsAreSaid() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true")
        let urls = writeSequence(3)
        try mark(urls[2], flag: "pick")  // skips where no tags are stored
        openAndWait(viewer, [urls[0]])
        try turnOn(viewer, quietTime: 0.6)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: 20, characters: "3")))
        waitForWords()
        XCTAssertEqual(said, ["3 stars. img01.jpg, 2 of 3"])

        viewer.perform(.last)
        waitForWords()
        for _ in 0..<8 {
            viewer.perform(.next, isRepeat: true)
            spin(0.05)
        }
        waitForWords()
        XCTAssertEqual(said.dropFirst().map { $0 }, ["img02.jpg, 3 of 3, Pick", "Last image"])

        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        actions.onLateResult?(FileActionResult(toast: "Copying 40 photos…", progress: .start))
        waitForWords()
        actions.onLateResult?(FileActionResult(toast: "Copying 3 of 40 photos…", progress: .update))
        XCTAssertEqual(toastText(viewer), "Copying 3 of 40 photos…")
        spin(2 * quietTime)
        XCTAssertEqual(said.count, 4, "a batch's progress was said: \(said)")
        XCTAssertEqual(said.last, "Copying 40 photos…")
    }

    /// A toast is not said as if it were about the photo a skim ends on: steps after it, it is an earlier one's, and once
    /// it has left the screen nobody's.
    func testAToastLeftBehindIsNotTheNextPhotos() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(30)
        try mark(urls[29], flag: "pick")  // skips where no tags are stored
        openAndWait(viewer, [urls[0]])
        try turnOn(viewer, quietTime: 0.6)
        viewer.perform(.rate(3))
        for i in 1...4 {
            spin(0.02)
            viewer.perform(.next, isRepeat: i > 1)
        }
        waitForWords()
        XCTAssertEqual(said, ["Earlier: 3 stars. img04.jpg, 5 of 30"])

        viewer.perform(.rate(4))
        let end = Date().addingTimeInterval(1.4)  // the toast is gone after 1.2 s
        var step = 4
        while Date() < end, step < 28 {
            step += 1
            viewer.perform(.next, isRepeat: true)
            spin(0.06)
        }
        while Date() < end { spin(0.05); viewer.perform(step % 2 == 0 ? .next : .previous); step += step % 2 == 0 ? 1 : -1 }
        waitForWords()
        XCTAssertEqual(said.dropFirst().map { $0 }, [String(format: "img%02d.jpg, %d of 30", step, step + 1)])
    }

    /// Nobody stepped: a rename of the photo on screen, and its undo, are said as they are, though the folder is listed again.
    func testTheToastOfARenameIsAboutThePhotoOnScreen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[2]])
        try turnOn(viewer)
        viewer.perform(.rename("a holiday"))
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "a holiday.jpg" })
        viewer.rescanFolder()
        waitForWords()
        viewer.perform(.undo)
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "img02.jpg" })
        viewer.rescanFolder()
        XCTAssertTrue(spin(5) { self.said.contains { $0.contains("Undo") } })
        XCTAssertTrue(said.first?.hasPrefix("Renamed to a holiday.jpg") == true, "\(said)")
        XCTAssertEqual(said.filter { $0.contains("Earlier") }, [])
    }

    /// The words of a photo said before its folder is listed and its marks are read, and again as soon as they are: once
    /// for each that comes, unless it says the same.
    func testWhatComesLateIsSaidThen() {
        var scene = VoiceOver.Scene(photo: URL(fileURLWithPath: "/a.jpg")), words = "a.jpg, 1 of 2"
        var said: [String] = []
        let voiceOver = VoiceOver(scene: { scene }, photo: { words }, sinceStep: { .infinity }, post: {
            if case .announcement(let text) = $0 { said.append(text) }
        })
        voiceOver.quietTime = 0.01
        func change(_ body: () -> Void) -> [String] {
            said = []
            body()
            voiceOver.sceneMayHaveChanged()
            // The main queue runs what is due in its order: this comes after the check, however late both are.
            var checked = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 2 * voiceOver.quietTime) { checked = true }
            XCTAssertTrue(spin(10) { checked })
            return said
        }
        XCTAssertEqual(change { (scene.photo, scene.awaits, words) = (URL(fileURLWithPath: "/b.jpg"), [.count, .marks], "b.jpg, listing") },
                       ["b.jpg, listing"])
        XCTAssertEqual(change {}, [])
        XCTAssertEqual(change { words = "b.jpg, listing still" }, [], "nothing came")
        XCTAssertEqual(change { (scene.awaits, words) = (.marks, "b.jpg, 2 of 4") }, ["b.jpg, 2 of 4"])
        XCTAssertEqual(change { (scene.awaits, words) = ([], "b.jpg, 2 of 4, 3 stars") }, ["b.jpg, 2 of 4, 3 stars"])
        XCTAssertEqual(change { words = "b.jpg, 2 of 5, 3 stars" }, [], "all of it was said")
        XCTAssertEqual(change { scene.awaits = .marks }, [])
        XCTAssertEqual(change { scene.awaits = [] }, [], "read again, as after each mark: the toast said it")

        XCTAssertEqual(change { (scene.photo, scene.awaits, words) = (URL(fileURLWithPath: "/c.jpg"), .marks, "c.jpg, 3 of 5") },
                       ["c.jpg, 3 of 5"])
        XCTAssertEqual(change { scene.awaits = [] }, [], "it has no marks")
        XCTAssertEqual(change {
            scene.awaits = .marks
            voiceOver.marksChanged()
        }, [], "not read yet")
        XCTAssertEqual(change { scene.awaits = [] }, ["c.jpg, 3 of 5"], "an undo's")
    }

    /// The viewer says what a photo's words lack: its place until the folder is listed and the filter's tags are read, its
    /// marks until its own are. An undo of a mark says what the photo has now.
    func testThePhotoIsSaidAgainOnceItsMarksAndPlaceAreKnown() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(12)
        try mark(urls[0], flag: "pick")
        let held = DispatchQueue(label: "the folder's tag read")
        held.suspend()
        viewer.picksReadQueue = held
        try turnOn(viewer)
        func awaits() throws -> VoiceOver.Awaited? {
            let voiceOver: VoiceOver = try XCTUnwrap(property(viewer, "voiceOver"))
            let scene: () -> VoiceOver.Scene? = try XCTUnwrap(property(voiceOver, "scene"))
            return scene()?.awaits
        }
        viewer.open([urls[0]])
        XCTAssertEqual(try awaits(), [.count, .marks], "the turn it opens in")
        XCTAssertTrue(spin(10) { (try? awaits()) == [] })
        viewer.setVoiceOver(false)
        viewer.perform(.picksOnly)
        events = []
        // Turned on now, VoiceOver reads the window itself: a photo whose place is not known yet.
        try turnOn(viewer)
        XCTAssertEqual(try awaits(), .count)
        held.resume()
        waitForWords()
        XCTAssertEqual(said, ["img00.jpg, 1 of 1 pick, Pick"])
        viewer.perform(.filter("none"))
        waitForWords()
        viewer.perform(.jump(10))
        XCTAssertEqual(try awaits(), .marks, "its tags are read after the turn")
        waitForWords()

        viewer.perform(.flag("reject"))
        waitForWords()
        XCTAssertEqual(said.last, "Reject")
        viewer.perform(.undo)
        waitForWords()
        XCTAssertEqual(said.last, "Undo: Tags. img10.jpg, 11 of 12")
        viewer.perform(.redo)
        waitForWords()
        XCTAssertEqual(said.last, "Redo: Tags. img10.jpg, 11 of 12, Reject")

        // Past a copy that stands still an undo runs in the background (#229), and says the same.
        let isCopying = DispatchSemaphore(value: 0), goesOn = DispatchSemaphore(value: 0)
        FileOperations.whileCopying = { _ in
            isCopying.signal()
            _ = goesOn.wait(timeout: .now() + 60)
        }
        defer {
            goesOn.signal()
            FileOperations.whileCopying = nil
        }
        viewer.perform(.first)
        viewer.perform(.copy(root.appendingPathComponent("out", isDirectory: true).path))
        XCTAssertTrue(spin(20) { isCopying.wait(timeout: .now()) == .success })
        viewer.perform(.jump(10))
        viewer.commandPatience = 0.2
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.said.last?.contains("undoes the change before it") == true }, said.last ?? "-")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.said.last?.hasPrefix("Undo: Tags") == true }, said.last ?? "-")
        XCTAssertEqual(said.last, "Undo: Tags. img10.jpg, 11 of 12")
    }

    /// The end of a batch of marks (#115), and of its undo, says what the photo on screen has now, once that is read.
    func testMarksForManyPhotosAreSaidWithThePhotoOnScreen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        for url in urls[..<2] { try mark(url, flag: "pick") }
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(20) { (self.property(viewer, "picks") as PickSet?).map { $0.count == 2 && !$0.isReading } == true })
        try turnOn(viewer)
        viewer.perform(.batch(.picks, .rate(3)))
        XCTAssertTrue(spin(20) { self.said.last?.contains("img00.jpg") == true }, said.last ?? "-")
        XCTAssertEqual(said.last, "3 stars on 2 picks, Command Z. img00.jpg, 1 of 3, 3 stars, Pick")
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.said.last?.contains("Tags of 2 photos") == true && self.said.last?.contains("img00") == true })
        XCTAssertEqual(said.last, "Undo: Tags of 2 photos. img00.jpg, 1 of 3, Pick")

        // How many photos a filter begun before they are read keeps is said once they are.
        let held = DispatchQueue(label: "the folder's tag read")
        held.suspend()
        viewer.picksReadQueue = held
        viewer.perform(.batch(.picks, .rate(4)))
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        viewer.perform(.filter("rating:4"))
        let words = said.count
        let voiceOver: VoiceOver = try XCTUnwrap(property(viewer, "voiceOver"))
        let scene: () -> VoiceOver.Scene? = try XCTUnwrap(property(voiceOver, "scene"))
        XCTAssertEqual(scene()?.awaits.contains(.count), true)
        held.resume()
        XCTAssertTrue(spin(20) { self.said.count > words && self.said.last?.contains("1 of 2 in") == true }, said.last ?? "-")
    }

    /// A photo that turns out not to open is said again, with the reason.
    func testAPhotoThatCannotBeOpenedIsSaid() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(1)
        try Data("<html></html>".utf8).write(to: folder.appendingPathComponent("wrong.jpg"))
        openAndWait(viewer, urls)
        try turnOn(viewer)
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { said.last?.hasPrefix("wrong.jpg, 2 of 2, cannot be opened: ") == true }, "\(said)")
    }

    /// Compare mode and the help change the view's elements: VoiceOver is told, and hears what is on screen.
    func testCompareModeAndTheHelpAreSaid() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(4)[0]])
        try turnOn(viewer)
        viewer.perform(.compare(2))
        waitForWords()
        XCTAssertEqual(events, [.layoutChanged, .announcement(
            "Compare 2, click or arrows select, Esc: one photo. img00.jpg, 1 of 4")])
        events = []
        viewer.perform(.help)
        waitForWords()
        XCTAssertEqual(events, [.layoutChanged, .announcement("Keyboard shortcuts")])
        events = []
        viewer.perform(.escape)
        waitForWords()
        XCTAssertEqual(events, [.layoutChanged, .announcement("img00.jpg, 1 of 4")])
    }

    /// Off, nothing listens and nothing is said; the switch follows the system's, which is asked when it changes and
    /// never by a step.
    func testTheViewerFollowsVoiceOver() throws {
        final class System: NSWorkspace {
            var isOn = false {
                willSet { willChangeValue(for: \.isVoiceOverEnabled) }
                didSet { didChangeValue(for: \.isVoiceOverEnabled) }
            }
            private(set) var asked = 0
            override var isVoiceOverEnabled: Bool { asked += 1; return isOn }
        }
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(4)[0]])
        func speaks() -> Bool { (property(viewer, "voiceOver") as VoiceOver?) != nil && hud(viewer).onToast != nil }
        let system = System()
        viewer.followVoiceOver(system)
        spin(0.05)
        XCTAssertFalse(speaks())
        let asked = system.asked
        viewer.perform(.next)
        spin(0.05)
        XCTAssertEqual(system.asked, asked, "a step asked the system")

        system.isOn = true
        XCTAssertTrue(spin(2) { speaks() })
        system.isOn = false
        XCTAssertTrue(spin(2) { !speaks() })

        try turnOn(viewer)
        viewer.perform(.next)
        viewer.setVoiceOver(false)
        spin(2 * quietTime)
        XCTAssertEqual(events, [], "said after VoiceOver was turned off")
    }

    /// A closed window says nothing.
    func testAClosedWindowSaysNothing() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(3)[0]])
        try turnOn(viewer)
        viewer.perform(.next)
        viewer.window?.close()
        spin(2 * quietTime)
        XCTAssertEqual(events, [])
    }
}
