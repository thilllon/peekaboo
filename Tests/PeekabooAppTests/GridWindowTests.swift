import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

extension ViewerTestCase {
    /// The tiles in view show the photos of the browsing set that belong there, the border is on the photo on screen, and
    /// every one of them has something to show.
    func assertInStep(_ viewer: ViewerWindowController, _ message: String = "", line: UInt = #line) {
        guard let grid = viewer.grid else { return XCTFail("no grid", line: line) }
        let tiles = grid.tiles, files = viewer.pipeline.files, layout = tiles.layout
        guard layout.count == files.count else {
            return XCTFail("the tiles have \(layout.count) photos of \(files.count) \(message)", line: line)
        }
        XCTAssertEqual(tiles.cursor, files.isEmpty ? nil : viewer.pipeline.index, message, line: line)
        let rows = layout.tiles(in: grid.scroll.contentView.bounds)
        let expected = rows.flatMap { layout.photos(on: $0) }.map { files[$0].url.path }
        XCTAssertEqual(tiles.photosInView.map(\.file.url.path), expected, message, line: line)
        for row in rows {
            let frame = layout.frame(ofTile: row)
            let shown = tiles.layer.sublayers?.contains { !$0.isHidden && $0.frame == frame && $0.contents != nil }
            XCTAssertEqual(shown, true, "row \(row) is blank \(message)", line: line)
        }
    }
}

/// The window of the thumbnail grid (`view.grid`, #115) on a headless viewer: when there is one, what the keys and clicks do
/// in it, and that it follows the viewer's photo, set and marks and keeps its place on screen. Five photos a row and three
/// rows in view, unless a test says otherwise.
final class GridWindowTests: ViewerTestCase {
    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
        FolderScanner.order = .name
    }

    // MARK: Helpers

    /// The grid of `viewer`, opened as `shift+t` does, at a size of five columns (with a scroller that takes room or without)
    /// and three rows.
    private func openGrid(_ viewer: ViewerWindowController, line: UInt = #line) throws -> GridWindowController {
        press(viewer, .grid)
        let grid = try XCTUnwrap(viewer.grid, line: line)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        XCTAssertEqual(grid.tiles.layout.perTile, 5, line: line)
        XCTAssertEqual(grid.scroll.contentView.bounds.height, 480, line: line)
        assertInStep(viewer, line: line)
        return grid
    }

    /// `count` small photos, the viewer on `current`, sharp, and the grid.
    private func openFolder(_ count: Int, at current: Int = 0, toml: String? = nil, pick: (Int) -> Bool = { _ in false },
                            line: UInt = #line) throws -> (ViewerWindowController, GridWindowController) {
        let urls = writeSequence(count, width: 120, height: 80)
        let picks = urls.indices.filter(pick).map { urls[$0] }
        for url in picks { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard picks.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer(toml: toml)
        openAndWait(viewer, [urls[current]], line: line)
        waitForSharp(viewer, line: line)
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false }, line: line)
        return (viewer, try openGrid(viewer, line: line))
    }

    private func waitForSharp(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.shownTierForTests.map { $0 >= .screen } == true
                && viewer.displayedFile == viewer.pipeline.currentFile }, "the photo is not sharp", line: line)
        drainMainQueue(line: line)
        drainMainQueue(line: line)  // (the grid takes its turn after the viewer's)
    }

    private enum Key { case grid, escape, close, right, left, up, down, pageDown, pageUp, space, end, home, letter(String) }

    @discardableResult
    private func press(_ viewer: ViewerWindowController, _ key: Key) -> Bool {
        func arrow(_ code: Int, _ character: Int) -> NSEvent {
            keyDown(viewer, keyCode: code, characters: String(UnicodeScalar(character)!), modifiers: [.function, .numericPad])
        }
        switch key {
        case .grid: return viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_T, characters: "T", modifiers: .shift))
        case .escape: return viewer.handleKey(keyDown(viewer, keyCode: kVK_Escape, characters: "\u{1b}"))
        case .close: return viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_W, characters: "w", modifiers: .command))
        case .right: return viewer.handleKey(arrow(kVK_RightArrow, NSRightArrowFunctionKey))
        case .left: return viewer.handleKey(arrow(kVK_LeftArrow, NSLeftArrowFunctionKey))
        case .up: return viewer.handleKey(arrow(kVK_UpArrow, NSUpArrowFunctionKey))
        case .down: return viewer.handleKey(arrow(kVK_DownArrow, NSDownArrowFunctionKey))
        case .pageDown: return viewer.handleKey(arrow(kVK_PageDown, NSPageDownFunctionKey))
        case .pageUp: return viewer.handleKey(arrow(kVK_PageUp, NSPageUpFunctionKey))
        case .end: return viewer.handleKey(arrow(kVK_End, NSEndFunctionKey))
        case .home: return viewer.handleKey(arrow(kVK_Home, NSHomeFunctionKey))
        case .space: return viewer.handleKey(keyDown(viewer, keyCode: kVK_Space, characters: " "))
        case .letter(let letter):
            let codes = ["d": kVK_ANSI_D, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "h": kVK_ANSI_H, "p": kVK_ANSI_P,
                         "3": kVK_ANSI_3]
            return viewer.handleKey(keyDown(viewer, keyCode: codes[letter]!, characters: letter))
        }
    }

    /// How far below the top edge of what is in view a photo's row begins.
    private func place(_ grid: GridWindowController, _ photo: Int) -> CGFloat {
        grid.tiles.layout.frame(of: photo).minY - grid.scroll.contentView.bounds.minY
    }

    private func isInView(_ grid: GridWindowController, _ photo: Int) -> Bool { (0...320).contains(place(grid, photo)) }

    private func scroll(_ grid: GridWindowController, to y: CGFloat) {
        grid.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        grid.scroll.reflectScrolledClipView(grid.scroll.contentView)
    }

    private func mouseDown(_ grid: GridWindowController, _ photo: Int, clicks: Int = 1,
                           at point: CGPoint = CGPoint(x: 80, y: 70)) {
        let cell = grid.tiles.layout.frame(of: photo)
        let location = grid.page.convert(CGPoint(x: cell.minX + point.x, y: cell.minY + point.y), to: nil)
        grid.page.mouseDown(with: NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: grid.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!)
    }

    private func text(_ toast: Toast) -> String? { (toast.text.string as? NSAttributedString)?.string }
    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        return try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
    }
    private func isOpen(_ viewer: ViewerWindowController) -> Bool { viewer.grid?.window?.isVisible == true }

    private let becameKey = Notification(name: NSWindow.didBecomeKeyNotification)

    /// The app is hidden (⌘H) or the window minimized: out of sight, as AppKit tells the window's delegate.
    private func hide(_ grid: GridWindowController) {
        grid.window?.orderOut(nil)
        grid.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
        XCTAssertTrue(grid.isCovered)
    }

    // MARK: Opening and closing

    /// Nothing of the grid exists before it is asked for: not at launch, nor with everything else of the viewer in use, nor
    /// after a grid that was open when its viewer was closed.
    func testNothingIsMadeBeforeItIsOpened() throws {
        let urls = writeSequence(4, width: 120, height: 80)
        let delegate = try makeDelegate(toml: "")
        defer { closeWindows(of: delegate) }
        delegate.application(NSApplication.shared, open: [urls[0]])
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let launched: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        XCTAssertTrue(spin(20) { launched.shownTierForTests != nil })
        XCTAssertNil(launched.grid)

        let state = ViewerUIState.inMemory()
        for round in 0..<2 {
            let viewer = try makeViewer(uiState: state)
            openAndWait(viewer, [urls[0]])
            for action in [Action.next, .imageList, .last, .first] { viewer.run([action]) }
            waitForSharp(viewer)
            XCTAssertNil(viewer.grid, "round \(round)")
            XCTAssertNil(hud(viewer).toastElsewhere)
            XCTAssertEqual(viewer.menuState(for: .grid), .off)
            XCTAssertFalse(NSApp.windows.contains { $0 is GridWindow && $0.isVisible })
            _ = try openGrid(viewer)
            viewer.window?.close()
        }
    }

    /// `shift+t` opens it, goes back to the viewer, which leaves it open, and to it again; Escape closes it, and in a viewer
    /// with a grid it goes there rather than close the window. ⌘W closes the window in front.
    func testTheWindowsGoBackAndForth() throws {
        let (viewer, grid) = try openFolder(12)
        XCTAssertTrue(viewer.gridInFront)
        XCTAssertTrue(isOpen(viewer))
        XCTAssertEqual(viewer.menuState(for: .grid), .on)
        press(viewer, .grid)
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertTrue(isOpen(viewer), "it stays open behind the viewer")
        press(viewer, .grid)
        XCTAssertTrue(viewer.gridInFront)
        press(viewer, .grid)
        press(viewer, .escape)
        XCTAssertTrue(viewer.gridInFront, "Escape in the viewer goes to the grid")
        XCTAssertTrue(viewer.window?.isVisible == true && isOpen(viewer))
        press(viewer, .escape)
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertFalse(isOpen(viewer), "Escape in the grid closes it")
        XCTAssertEqual(viewer.menuState(for: .grid), .off)
        XCTAssertTrue(viewer.window?.isVisible == true)
        XCTAssertEqual(grid.tiles.surfaceBytes, 0)
        XCTAssertEqual(grid.tiles.loader.bytes, 0)

        press(viewer, .grid)
        XCTAssertTrue(viewer.grid === grid, "the window is made once")
        assertInStep(viewer, "opened again")
        press(viewer, .close)
        XCTAssertFalse(isOpen(viewer))
        XCTAssertTrue(viewer.window?.isVisible == true, "⌘W closed the grid alone")
        press(viewer, .grid)
        press(viewer, .grid)
        press(viewer, .escape)
        press(viewer, .escape)
        press(viewer, .escape)
        XCTAssertFalse(viewer.window?.isVisible == true, "without a grid Escape closes the viewer as ever")
    }

    func testTheViewersCloseClosesTheGrid() throws {
        let (viewer, grid) = try openFolder(12)
        viewer.window?.close()
        XCTAssertFalse(isOpen(viewer))
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertEqual(grid.tiles.surfaceBytes, 0)
        XCTAssertFalse(viewer.pipeline.holdsIdleWork)
    }

    /// Clicked to the front, a window gets the keys, the menus and the toasts.
    func testTheWindowInFrontIsTheOneClicked() throws {
        let (viewer, grid) = try openFolder(12)
        viewer.windowDidBecomeKey(becameKey)
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertTrue(isOpen(viewer))
        grid.windowDidBecomeKey(becameKey)
        XCTAssertTrue(viewer.gridInFront)
    }

    /// Closed in the turn of a change it was to follow in the next one, it stays closed: nothing is painted or made for it,
    /// and the next opening is one like any other, at the photo on screen.
    func testClosedBeforeItCaughtUpItStaysClosed() throws {
        let (viewer, grid) = try openFolder(200, pick: { $0 % 2 == 0 })
        press(viewer, .grid)
        waitForSharp(viewer)
        viewer.run([.picksOnly])
        XCTAssertEqual(grid.tiles.layout.count, 200, "it follows in this turn")
        grid.close()
        let painted = grid.tiles.stats.painted
        func isAtWork() -> Bool { grid.tiles.surfaceBytes > 0 || grid.tiles.loader.pendingCount > 0 }
        XCTAssertTrue(spin(10) { !isAtWork() }, "what was being painted or made as it closed ends")
        XCTAssertFalse(spin(0.1) { isAtWork() })
        XCTAssertEqual(grid.tiles.stats.painted, painted)
        XCTAssertEqual(grid.tiles.loader.bytes, 0)
        viewer.run([.jump(80)])
        press(viewer, .grid)
        assertInStep(viewer, "opened again")
        XCTAssertEqual(grid.tiles.layout.count, 100)
        XCTAssertTrue(isInView(grid, 80))
    }

    /// The viewer closed while a sheet on the grid asks something: that is answered with no, and nothing is left of it.
    func testASheetOnTheGridGoesWithTheViewer() throws {
        let (viewer, grid) = try openFolder(12)
        let window = try XCTUnwrap(grid.window), sheet = HiddenPanel()
        var answers: [NSApplication.ModalResponse] = []
        window.beginSheet(sheet) { answers.append($0) }
        XCTAssertTrue(window.attachedSheet === sheet)
        viewer.window?.close()
        XCTAssertFalse(isOpen(viewer))
        XCTAssertTrue(spin(20) { !answers.isEmpty && window.attachedSheet == nil })
        XCTAssertEqual(answers, [.cancel])
        XCTAssertFalse(sheet.isVisible)
        openAndWait(viewer, [folder.appendingPathComponent("img00.jpg")])
        var answer: CommandAnswer?
        viewer.run("nav.next") { answer = $0 }
        XCTAssertTrue(spin(20) { answer != nil })
        XCTAssertEqual(answer, .text(""), "it still asks")
        press(viewer, .grid)
        XCTAssertNil(window.attachedSheet)
    }

    /// The viewer minimized, the grid in front: what is about windows works on the grid, and what needs the viewer brings it
    /// back. With no window in sight there is nothing to close.
    func testTheViewerMinimizedBehindTheGrid() throws {
        let (viewer, _) = try openFolder(12)
        viewer.window?.orderOut(nil)
        for action in [Action.close, .escape, .grid, .metadata, .imageList, .fullscreen] {
            XCTAssertTrue(viewer.canPerform(action, plainKeyEquivalent: false, keyWindow: nil), action.id)
        }
        press(viewer, .grid)
        XCTAssertTrue(viewer.window?.isVisible == true)
        press(viewer, .grid)
        viewer.window?.orderOut(nil)
        var answer: CommandAnswer?
        viewer.run("app.close") { answer = $0 }
        XCTAssertTrue(spin(20) { answer != nil })
        XCTAssertEqual(answer, .text(""))
        XCTAssertFalse(isOpen(viewer))
        XCTAssertFalse(viewer.canPerform(.close, plainKeyEquivalent: false, keyWindow: nil))
    }

    /// A folder that was refused is listed again when the user comes back from System Settings, to the grid as to the viewer.
    func testARefusedFolderIsListedAgain() throws {
        let urls = writeSequence(5, width: 120, height: 80), viewer = try makeViewer()
        XCTAssertEqual(chmod(folder.path, 0o311), 0)
        defer { _ = chmod(folder.path, 0o755) }
        guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == nil else {
            throw XCTSkip("the folder lists whatever its permissions say")
        }
        openAndWait(viewer, [urls[2]])
        XCTAssertEqual(viewer.pipeline.files.count, 1)
        let grid = try openGrid(viewer)
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        grid.windowDidBecomeKey(becameKey)
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count == 5 })
        assertInStep(viewer)
    }

    // MARK: Keys

    /// A key goes the way it points: a photo along the row, a row up or down, a page by the rows in view. What names no
    /// direction goes to the next or the last photo.
    func testKeysGoTheWayTheyPoint() throws {
        let (viewer, grid) = try openFolder(58, toml: "[keymap]\nvim = true\n")
        for (step, (key, index)) in [(Key.right, 1), (.down, 6), (.down, 11), (.left, 10), (.left, 9), (.up, 4), (.up, 4),
                                     (.space, 5), (.letter("j"), 10), (.letter("l"), 11), (.letter("k"), 6), (.letter("h"), 5),
                                     (.pageDown, 20), (.pageDown, 35), (.pageUp, 20), (.pageDown, 35), (.pageDown, 50),
                                     (.pageDown, 55), (.right, 56), (.down, 56), (.up, 51), (.right, 52), (.right, 53),
                                     (.right, 54), (.down, 57), (.pageDown, 57), (.up, 52), (.home, 0), (.up, 0), (.pageUp, 0),
                                     (.end, 57)].enumerated() {
            XCTAssertTrue(press(viewer, key))
            XCTAssertEqual(viewer.pipeline.index, index, "step \(step), \(key)")
            XCTAssertTrue(isInView(grid, index), "step \(step): not in view in the turn of the key")
            assertInStep(viewer, "step \(step)")
        }
        // In the viewer they are what they were.
        press(viewer, .grid)
        press(viewer, .home)
        press(viewer, .down)
        XCTAssertEqual(viewer.pipeline.index, 1)
        press(viewer, .up)
        XCTAssertEqual(viewer.pipeline.index, 0)
    }

    /// Half a sequence is forgotten when the grid loses the keys, as in the viewer: with vim's `d d`, a `d` before a look at
    /// another window and one after it put nothing in the Trash.
    func testHalfASequenceIsForgottenWithTheKeys() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        let (viewer, grid) = try openFolder(12, toml: "[keymap]\nvim = true\n")
        press(viewer, .letter("d"))
        grid.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        grid.windowDidBecomeKey(becameKey)
        let compared = viewer.rescanStats.compared
        press(viewer, .letter("d"))
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertEqual(viewer.pipeline.files.count, 12)
        press(viewer, .letter("d"))
        waitForListing(after: "d d", in: viewer, since: compared)
        XCTAssertEqual(viewer.pipeline.files.count, 11)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("img00.jpg").path))
    }

    /// By as little as shows the row: a step to a row in view moves nothing, one beyond it one row.
    func testAStepScrollsAsLittleAsItCan() throws {
        let (viewer, grid) = try openFolder(100)
        let clip = grid.scroll.contentView
        press(viewer, .down)
        press(viewer, .down)
        XCTAssertEqual(clip.bounds.minY, 0)
        press(viewer, .down)
        XCTAssertEqual(clip.bounds.minY, 160)
        press(viewer, .up)
        XCTAssertEqual(clip.bounds.minY, 160)
        press(viewer, .up)
        press(viewer, .up)
        XCTAssertEqual(clip.bounds.minY, 0)
        assertInStep(viewer)
    }

    /// What is about the picture is done where the picture is: the viewer comes forward. Marks and moves are done here.
    func testWhatIsAboutThePictureShowsIt() throws {
        let (viewer, _) = try openFolder(12)
        viewer.run([.histogram])
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertEqual(viewer.menuState(for: .histogram), .on)
        press(viewer, .grid)
        viewer.run([.zoomSet(40)])
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertEqual(renderer(viewer).zoomMode, .scale(40))
        // Zoomed in, the arrows pan in the viewer; in the grid they still go from photo to photo.
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
        press(viewer, .right)
        XCTAssertEqual(viewer.pipeline.index, 0)
        press(viewer, .grid)
        press(viewer, .right)
        XCTAssertEqual(viewer.pipeline.index, 1)
        for action in [Action.next, .picksOnly, .undo, .bursts, .bursts] {
            viewer.run([action])
            XCTAssertTrue(viewer.gridInFront, action.id)
        }
    }

    // MARK: Following the viewer

    /// With the viewer in front its photo goes first: in the turn of a step the border moves and nothing else is done. A
    /// photo out of view is scrolled to once it is sharp.
    func testAStepInTheViewerMovesTheBorderAlone() throws {
        let (viewer, grid) = try openFolder(200)
        XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
        spin(0.05)
        press(viewer, .grid)
        waitForSharp(viewer)
        let painted = grid.tiles.stats.painted, cells = grid.tiles.stats.cells
        for index in 1...12 {
            viewer.run([.next])
            XCTAssertEqual(grid.tiles.cursor, index)
            XCTAssertEqual(grid.scroll.contentView.bounds.minY, 0)
        }
        waitForSharp(viewer)
        XCTAssertEqual(grid.tiles.stats.painted, painted)
        XCTAssertEqual(grid.tiles.stats.cells, cells, "photos were looked at")
        viewer.run([.jump(90)])
        XCTAssertEqual(grid.tiles.cursor, 102)
        XCTAssertEqual(grid.scroll.contentView.bounds.minY, 0, "scrolled in the turn of the step")
        XCTAssertEqual(grid.tiles.stats.painted, painted)
        waitForSharp(viewer)
        XCTAssertTrue(spin(20) { self.isInView(grid, 102) })
        assertInStep(viewer)
        // The user looks elsewhere: the photo landing again, or its marks, do not bring the page back.
        scroll(grid, to: 0)
        viewer.run([.hud])
        waitForSharp(viewer)
        XCTAssertEqual(grid.scroll.contentView.bounds.minY, 0)
    }

    /// Whatever changes the set, what is on screen stays where it is: the photo with the border if it is in view.
    func testTheBorderKeepsItsPlaceInEveryChange() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        let (viewer, grid) = try openFolder(200, at: 100, pick: { $0 % 2 == 0 })
        scroll(grid, to: 160 * 19 - 30)
        let place = place(grid, 100)
        XCTAssertEqual(place, 190)

        /// `act` puts the photo at `index` of `count`, and the border stays.
        func change(_ name: String, _ index: Int, of count: Int, line: UInt = #line, _ act: () -> Void) {
            act()
            XCTAssertTrue(spin(20) { viewer.pipeline.files.count == count && viewer.pipeline.index == index },
                          "\(name): \(viewer.pipeline.index) of \(viewer.pipeline.files.count)", line: line)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, name, line: line)
            drainMainQueue()
            assertInStep(viewer, name, line: line)
            XCTAssertEqual(self.place(grid, index), place, "\(name): the photo moved on screen", line: line)
        }
        change("picks only", 50, of: 100) { viewer.run([.picksOnly]) }
        change("all again", 100, of: 200) { viewer.run([.picksOnly]) }
        var config = AppConfig.default
        config.sort = .nameDescending
        change("sort", 99, of: 200) { viewer.apply(config) }
        change("sorted back", 100, of: 200) { viewer.apply(AppConfig.default) }
        // The next photo takes the place of the one that goes, and an undo puts it back there.
        change("trash", 100, of: 199) { viewer.run([.trash]) }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img101.jpg")
        change("undo", 100, of: 200) { viewer.run([.undo]) }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img100.jpg")
        // Files that come from outside, before it and after it.
        let compared = viewer.rescanStats.compared
        change("rescan", 107, of: 210) {
            for i in 0..<7 { writeImage(folder.appendingPathComponent("a\(i).jpg"), width: 60, height: 40, gray: 0.5) }
            for i in 0..<3 { writeImage(folder.appendingPathComponent("z\(i).jpg"), width: 60, height: 40, gray: 0.5) }
        }
        XCTAssertGreaterThan(viewer.rescanStats.compared, compared)
        change("rename", 107, of: 210) { viewer.run([.rename("img100b")]) }
        XCTAssertEqual(grid.tiles.photosInView.first { $0.file.url == viewer.pipeline.currentFile?.url }?.file.name,
                       "img100b.jpg")
    }

    /// Scrolled away from the border, the first photo in view that is still in the set keeps its place.
    func testTheFirstPhotoInViewKeepsItsPlace() throws {
        let (viewer, grid) = try openFolder(200, at: 0, pick: { $0 % 3 == 0 || $0 == 0 })
        scroll(grid, to: 160 * 20 + 50)
        XCTAssertEqual(place(grid, 100), -50)
        viewer.run([.picksOnly])
        assertInStep(viewer, "picks only")
        XCTAssertEqual(viewer.pipeline.files[34].name, "img102.jpg")
        XCTAssertEqual(place(grid, 34), -50, "img102, the first pick that was in view")
        for _ in 0..<2 {
            viewer.run([.picksOnly])
            assertInStep(viewer, "all again")
            XCTAssertEqual(place(grid, 90), -50, "img90, the first pick of that row")
            viewer.run([.picksOnly])
            assertInStep(viewer, "picks only again")
            XCTAssertEqual(place(grid, 34), -50, "back and forth, the page stays")
        }
    }

    /// A folder that is listed in parts, and one opened from the viewer in front, whose photo comes first.
    func testFoldersThatFollowAndAnotherOne() throws {
        let large = root.appendingPathComponent("Large", isDirectory: true), first = writeSequence(30, width: 120, height: 80)
        try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
        for i in 0..<3000 {
            FileManager.default.createFile(atPath: large.appendingPathComponent("x\(i).jpg").path, contents: nil)
        }
        let viewer = try makeViewer()
        viewer.open([folder, large])
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count >= 30 })
        let grid = try openGrid(viewer)
        viewer.run([.jump(12)])
        let place = place(grid, 12)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 3030 && !viewer.isListingPendingForTests })
        waitForSharp(viewer)
        assertInStep(viewer, "all folders")
        XCTAssertEqual(self.place(grid, 12), place)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, first[12])
        viewer.updateTitleNow()
        XCTAssertEqual(grid.window?.title, "images and 1 more")

        // Another folder, at a photo in the middle of it: its row is in view, and nothing of the page before is kept.
        let other = root.appendingPathComponent("Other", isDirectory: true)
        let urls = writeSequence(90, in: other, prefix: "o", width: 120, height: 80)
        press(viewer, .grid)
        openAndWait(viewer, [urls[62]])
        waitForSharp(viewer)
        XCTAssertTrue(spin(20) { grid.tiles.layout.count == 90 })
        assertInStep(viewer, "another folder")
        XCTAssertTrue(isInView(grid, 62))
        XCTAssertTrue(spin(20) { grid.window?.title == "Other" })
    }

    /// A set that changed while the viewer's photo was on its way is there as soon as the grid is in front: the keys are for
    /// the photo with the border.
    func testComingToTheFrontItCatchesUp() throws {
        let (viewer, grid) = try openFolder(100, at: 60, pick: { $0 % 2 == 0 })
        press(viewer, .grid)
        grid.waitsForViewer = true
        viewer.run([.jump(20), .picksOnly])
        XCTAssertNotEqual(grid.tiles.layout.count, viewer.pipeline.files.count, "not in the turn of the viewer's step")
        grid.windowDidBecomeKey(becameKey)  // clicked
        assertInStep(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img80.jpg")
        XCTAssertTrue(isInView(grid, 40))
    }

    /// An empty folder has an empty page and its name, and the photos that come into it are there.
    func testAnEmptyFolder() throws {
        let viewer = try makeViewer()
        viewer.open([folder])
        XCTAssertTrue(spin(20) { self.hudMessage(viewer) != nil && !viewer.isListingPendingForTests })
        let grid = try openGrid(viewer)
        XCTAssertEqual(grid.tiles.layout.count, 0)
        XCTAssertEqual(grid.window?.title, "images")
        XCTAssertEqual(grid.window?.subtitle, "No photos")
        for key in [Key.right, .down, .pageDown, .end] { press(viewer, key) }
        mouseDown(grid, 0)
        writeSequence(7, width: 120, height: 80)
        XCTAssertTrue(spin(30) { grid.tiles.layout.count == 7 })
        waitForSharp(viewer)
        assertInStep(viewer)
    }

    /// A window made wider has more columns, and the border keeps its place where it can.
    func testAnotherSizeOfWindow() throws {
        let (viewer, grid) = try openFolder(200, at: 100)
        for size in [NSSize(width: 1240, height: 481), NSSize(width: 420, height: 700), NSSize(width: 880, height: 481)] {
            grid.window?.setContentSize(size)
            grid.window?.layoutIfNeeded()
            spin(0.02)
            let clip = grid.scroll.contentView.bounds
            XCTAssertEqual(grid.tiles.layout.perTile, Int(clip.width / 160), "\(size)")
            XCTAssertEqual(grid.page.frame.width, clip.width)
            assertInStep(viewer, "\(size)")
            XCTAssertTrue(grid.tiles.layout.frame(of: 100).intersects(clip), "\(size): the border is out of view")
        }
    }

    /// Out of sight it paints and makes nothing, in front or behind, and whichever way it comes back it has caught up with the
    /// set and the photo of now: that it shows is all it is told (the app unhidden, another window gone), it gets the keys,
    /// or `view.grid` brings it.
    func testOutOfSightItDoesNothingAndCatchesUp() throws {
        let (viewer, grid) = try openFolder(100, pick: { $0 % 2 == 0 })
        let shows: [(String, () -> Void)] = [
            ("shows", {
                grid.window?.orderInOutOfSight()
                grid.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
            }),
            ("has the keys", {
                grid.window?.orderInOutOfSight()
                grid.windowDidBecomeKey(self.becameKey)
            }),
            ("view.grid", {
                if viewer.gridInFront { viewer.run([.grid]) }
                viewer.run([.grid])
            }),
        ]
        var stars = 1
        for (name, show) in shows {
            for inFront in [true, false] {
                let name = "\(name), in front: \(inFront)"
                if viewer.gridInFront != inFront { press(viewer, .grid) }
                waitForSharp(viewer)
                XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
                spin(0.05)
                hide(grid)
                XCTAssertTrue(grid.tiles.loader.isPaused, name)
                let painted = grid.tiles.stats.painted, count = grid.tiles.layout.count
                viewer.run([.rate(stars)])  // a mark on a photo that is on a row
                stars = stars % 5 + 1
                spin(0.05)
                XCTAssertEqual(grid.tiles.stats.painted, painted, name)
                viewer.run([.picksOnly])
                viewer.run([.jump(count == 100 ? 30 : -30)])
                waitForSharp(viewer)
                spin(0.05)
                XCTAssertEqual(grid.tiles.stats.painted, painted, name)
                XCTAssertEqual(grid.tiles.layout.count, count, name)
                show()
                XCTAssertFalse(grid.isCovered, name)
                waitForSharp(viewer)
                assertInStep(viewer, name)
                XCTAssertNotEqual(grid.tiles.layout.count, count, name)
                XCTAssertFalse(grid.tiles.isPaused, name)
                XCTAssertTrue(isInView(grid, viewer.pipeline.index), name)
                XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 }, name)
                XCTAssertGreaterThan(grid.tiles.stats.painted, painted, name)
            }
        }
    }

    /// Another set and another size while nobody saw it: in the turn it shows again its rows are of that set.
    func testAnotherSizeOutOfSight() throws {
        let (viewer, grid) = try openFolder(100, pick: { $0 % 2 == 0 })
        hide(grid)
        viewer.run([.picksOnly])
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count == 50 })
        waitForSharp(viewer)
        grid.window?.setContentSize(NSSize(width: 880, height: 641))
        let painted = grid.tiles.stats.paintedInTurn
        grid.window?.orderInOutOfSight()
        grid.windowDidBecomeKey(becameKey)
        XCTAssertEqual(grid.tiles.stats.paintedInTurn, painted + 4)
        XCTAssertEqual(grid.tiles.photosInView.map(\.file.name), viewer.pipeline.files.prefix(20).map(\.name))
        waitForSharp(viewer)
        assertInStep(viewer)
    }

    /// Covered, it lets the rows go that waited beyond those in view; closed, it is not covered.
    func testCoveredItKeepsFewerRowsAndClosedItIsNotCovered() throws {
        let (viewer, grid) = try openFolder(100)
        func rows() -> Int { (grid.tiles.layer.sublayers ?? []).filter { !$0.isHidden && $0.contents != nil }.count }
        viewer.run([.jump(50)])
        XCTAssertTrue(spin(20) { rows() >= 6 }, "\(rows()) rows")
        hide(grid)
        XCTAssertLessThan(rows(), 6)
        grid.window?.orderInOutOfSight()
        grid.windowDidBecomeKey(becameKey)
        grid.close()
        grid.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
        XCTAssertFalse(grid.isCovered)
    }

    /// The photo on screen comes into the middle of the window on a whole point, whatever the height: half a pixel off, every
    /// name would be blurred on a screen of one pixel a point.
    func testThePageIsNeverBetweenTwoPixels() throws {
        let (viewer, grid) = try openFolder(200)
        for height in [482, 483, 401] as [CGFloat] {
            grid.close()
            grid.window?.setContentSize(NSSize(width: 880, height: height))
            viewer.run([.jump(33)])
            press(viewer, .grid)
            let clip = grid.scroll.contentView.bounds
            XCTAssertEqual(clip.height, height - 1)
            XCTAssertEqual(clip.minY, clip.minY.rounded(), "a window \(height) high")
            XCTAssertEqual(clip.midY, grid.tiles.layout.frame(of: viewer.pipeline.index).midY, accuracy: 0.5)
        }
        // Nor does a wheel's half point outlast a change of the set.
        scroll(grid, to: 640.5)
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        let compared = viewer.rescanStats.compared
        viewer.run([.trash])
        waitForListing(after: "trash", in: viewer, since: compared)
        assertInStep(viewer)
        XCTAssertEqual(grid.scroll.contentView.bounds.minY, grid.scroll.contentView.bounds.minY.rounded())
    }

    // MARK: Clicks

    /// A click shows the photo it is on; a double click also brings the viewer forward. Beside a photo it does nothing.
    func testClicks() throws {
        let (viewer, grid) = try openFolder(60)
        mouseDown(grid, 7)
        XCTAssertEqual(viewer.pipeline.index, 7)
        XCTAssertEqual(grid.tiles.cursor, 7)
        XCTAssertTrue(viewer.gridInFront)
        mouseDown(grid, 3, at: CGPoint(x: 2, y: 2))
        XCTAssertEqual(viewer.pipeline.index, 7, "between the photos")
        // The first click may scroll its row into view: the second one, at the same place on screen, is still for it.
        scroll(grid, to: 60)
        mouseDown(grid, 2)
        XCTAssertEqual(viewer.pipeline.index, 2)
        XCTAssertEqual(grid.scroll.contentView.bounds.minY, 0)
        mouseDown(grid, 7, clicks: 2)
        XCTAssertEqual(viewer.pipeline.index, 2)
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertTrue(isOpen(viewer))
    }

    /// A click before the tiles follow a changed set is for the photo it is on, not for the one that has its place by now.
    func testAClickIsForThePhotoThatShows() throws {
        let (viewer, grid) = try openFolder(60, at: 4, pick: { $0 % 2 == 0 })
        press(viewer, .grid)
        grid.waitsForViewer = true
        viewer.run([.picksOnly])
        XCTAssertEqual(grid.tiles.layout.count, 60)
        mouseDown(grid, 8)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img08.jpg")
        // One that is not in the set any more is not there to be shown.
        press(viewer, .grid)
        grid.waitsForViewer = true
        viewer.run([.picksOnly])
        viewer.run([.picksOnly])
        let shown = viewer.pipeline.currentFile
        if grid.tiles.layout.count == 60 { mouseDown(grid, 9) }
        XCTAssertEqual(viewer.pipeline.currentFile, shown)
    }

    /// The mouse buttons and swipes bound like keys (#129) do in the grid what they do in the viewer.
    func testBoundMouseButtons() throws {
        let toml = "[keys]\n\"nav.next\" = [\"right\", \"mouse4\", \"click\"]\n\"zoom.toggle\" = \"middle_click\"\n"
        let (viewer, grid) = try openFolder(12, toml: toml)
        func button(_ number: UInt32) -> NSEvent {
            let event = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero,
                                mouseButton: CGMouseButton(rawValue: number)!)!
            event.flags = []  // not the keys held on the Mac now
            return NSEvent(cgEvent: event)!
        }
        grid.page.otherMouseDown(with: button(3))
        XCTAssertEqual(viewer.pipeline.index, 1)
        XCTAssertTrue(viewer.gridInFront)
        mouseDown(grid, 6)
        XCTAssertEqual(viewer.pipeline.index, 6, "a click shows its photo, whatever it is bound to")
        grid.page.otherMouseDown(with: button(2))
        XCTAssertFalse(viewer.gridInFront, "the zoom is the viewer's")
        XCTAssertEqual(renderer(viewer).zoomMode, .scale(1))
    }

    // MARK: Actions on the photo with the border

    /// A mark is the photo's with the border, and shows on its tile alone.
    func testAMarkShowsOnItsTile() throws {
        let (viewer, grid) = try openFolder(60, at: 0, pick: { $0 == 0 })
        press(viewer, .right)
        waitForSharp(viewer)
        XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
        spin(0.05)
        let painted = grid.tiles.stats.painted, file = try XCTUnwrap(viewer.pipeline.currentFile)
        XCTAssertEqual(file.name, "img01.jpg")
        press(viewer, .letter("3"))
        XCTAssertTrue(spin(20) { grid.tiles.stats.painted > painted })
        XCTAssertEqual(grid.tiles.marks(file).rating, 3)
        XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation })
        spin(0.05)
        XCTAssertEqual(grid.tiles.stats.painted, painted + 1)
        XCTAssertEqual(FileOperations.tags(of: file.url).names, ["★★★"])
        press(viewer, .down)
        press(viewer, .letter("p"))
        XCTAssertTrue(spin(20) { FileOperations.isPicked(self.folder.appendingPathComponent("img06.jpg")) })
    }

    /// A key that marks every pick (#115) does it from the grid, which says so: the tiles of all of them follow at once, each
    /// painted once, and so do they for the undo.
    func testMarksForThePicksShowOnTheirTilesAtOnce() throws {
        let (viewer, grid) = try openFolder(60, at: 0, toml: "[keys]\n\"batch.picks:meta.rate:3\" = \"d\"\n", pick: { $0 % 4 == 1 })
        XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
        spin(0.05)
        // Every row has a pick.
        let files = viewer.pipeline.files, rows = grid.tiles.layer.sublayers?.filter { $0.contents != nil }.count ?? 0
        var painted = grid.tiles.stats.painted
        for (key, start, end, stars) in [
            (Key.letter("d"), "Setting ★★★ on 15 picks…", "★★★ on 15 picks · ⌘Z", 3),
            (nil, "Undo: putting back the tags of 15 photos…", "Undo: Tags of 15 photos", 0),
        ] {
            if let key { XCTAssertTrue(press(viewer, key)) } else { viewer.perform(.undo) }
            XCTAssertEqual(text(grid.toast), start)
            XCTAssertTrue(spin(20) { !viewer.isRunningFileOperation && self.text(grid.toast) == end }, text(grid.toast) ?? "-")
            XCTAssertTrue(spin(20) { files.enumerated().allSatisfy { grid.tiles.marks($1).rating == ($0 % 4 == 1 ? stars : 0) } })
            drainMainQueue()
            spin(0.05)
            XCTAssertEqual(grid.tiles.stats.painted, painted + rows, "each row there is once")
            painted = grid.tiles.stats.painted
        }
        XCTAssertTrue(viewer.gridInFront)
    }

    /// The Trash, a rename, an export and a print are for the photo with the border, and the sheets of the last three are the
    /// grid's.
    func testFileActionsAreForThePhotoWithTheBorder() throws {
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        let (viewer, grid) = try openFolder(60)
        press(viewer, .down)
        press(viewer, .right)
        let compared = viewer.rescanStats.compared
        viewer.run([.trash])
        waitForListing(after: "trash", in: viewer, since: compared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("img06.jpg").path))
        XCTAssertEqual(viewer.pipeline.files.count, 59)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img07.jpg")
        assertInStep(viewer)
        var asked: (title: String, window: NSWindow?)?
        try fileActions(viewer).askRename = { question, window, answer in
            asked = (question.title, window)
            answer(nil)
        }
        viewer.run([.rename(nil)])
        XCTAssertTrue(spin(20) { asked != nil })
        XCTAssertEqual(asked?.title, "Rename “img07.jpg”")
        XCTAssertTrue(asked?.window === grid.window)
        try fileActions(viewer).askExport = { question, window, answer in
            asked = (question.title, window)
            answer(nil)
        }
        viewer.run([.export(nil)])
        XCTAssertEqual(asked?.title, "Export “img07.jpg”")
        XCTAssertTrue(asked?.window === grid.window)
        var printedOn: NSWindow?
        try fileActions(viewer).runPrint = { operation, pages, window in
            printedOn = window
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        viewer.run([.print])
        XCTAssertTrue(printedOn === grid.window)
        drainMainQueue()  // it ends
        press(viewer, .grid)
        asked = nil
        viewer.run([.rename(nil)])
        XCTAssertTrue(spin(20) { asked != nil })
        XCTAssertTrue(asked?.window === viewer.window)
        viewer.run([.print])
        XCTAssertTrue(printedOn === viewer.window)
    }

    /// Behind a sheet on the grid (the print panel's, #133) the menus' keys and bound mouse buttons do nothing to its photo.
    func testNothingHappensBehindASheetOnTheGrid() throws {
        let (viewer, grid) = try openFolder(12, toml: "[keys]\n\"nav.next\" = \"mouse4\"\n")
        let window = try XCTUnwrap(grid.window), sheet = HiddenPanel(), button = KeyChord(key: "mouse4")
        XCTAssertEqual(grid.host.onPointer?(button), true)
        XCTAssertEqual(viewer.pipeline.index, 1)
        XCTAssertTrue(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: nil))
        window.beginSheet(sheet)
        XCTAssertFalse(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: nil))
        XCTAssertEqual(grid.host.onPointer?(button), true)
        XCTAssertEqual(viewer.pipeline.index, 1)
        window.endSheet(sheet)
        XCTAssertTrue(spin(20) { window.attachedSheet == nil })
        XCTAssertTrue(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: nil))
    }

    /// An action another app runs (#134) does what its key does in the window in front.
    func testACommandRunsInTheWindowInFront() throws {
        let (viewer, _) = try openFolder(12)
        var answers = 0
        func run(_ id: String) {
            let before = answers
            viewer.run(id) { _ in answers += 1 }
            XCTAssertTrue(spin(20) { answers > before }, id)
        }
        run("nav.next")
        XCTAssertEqual(viewer.pipeline.index, 1)
        XCTAssertTrue(viewer.gridInFront)
        run("zoom.toggle")
        XCTAssertFalse(viewer.gridInFront)
        run("view.grid")
        XCTAssertTrue(viewer.gridInFront)
        run("app.escape")
        XCTAssertFalse(isOpen(viewer))
        XCTAssertTrue(viewer.window?.isVisible == true)
    }

    // MARK: Toasts, title, VoiceOver

    /// A toast shows in the window in front, in the size `[hud] font_size` says, and the viewer knows that it shows.
    func testAToastShowsInTheWindowInFront() throws {
        let (viewer, grid) = try openFolder(12)
        press(viewer, .left)
        let generation = hud(viewer).toastGeneration
        XCTAssertEqual(text(grid.toast), "First image")
        XCTAssertFalse(grid.toast.box.isHidden)
        XCTAssertTrue(hud(viewer).isShowingToast(generation))
        XCTAssertNil(toastText(viewer), "in the viewer too")
        viewer.toast("Another")
        XCTAssertFalse(hud(viewer).isShowingToast(generation))
        let small = grid.toast.box.frame, letters = grid.tiles.layout.cell
        XCTAssertGreaterThan(small.height, 0)
        XCTAssertEqual(small.midX, grid.host.bounds.midX, accuracy: 1)
        var config = AppConfig.default
        config.hudFontSize = 26
        let painted = grid.tiles.stats.painted
        viewer.apply(config)
        viewer.toast("Larger")
        XCTAssertGreaterThan(grid.toast.box.frame.height, 1.5 * small.height)
        XCTAssertTrue(spin(20) { grid.tiles.stats.painted >= painted + 3 }, "the names keep their size")
        XCTAssertEqual(grid.tiles.layout.cell, letters)
        press(viewer, .grid)
        viewer.toast("Here")
        XCTAssertEqual(toastText(viewer), "Here")
        XCTAssertEqual(text(grid.toast), "Larger")
        grid.close()
        XCTAssertEqual(toastText(viewer), "Here", "the grid closed behind the viewer")
        // One that shows as the grid closes shows in the viewer from then on; one that is over, or in the viewer, does not.
        press(viewer, .grid)
        viewer.toast("Moved")
        press(viewer, .escape)
        XCTAssertEqual(toastText(viewer), "Moved")
        XCTAssertTrue(grid.toast.box.isHidden)
        viewer.toast("Closed")
        XCTAssertEqual(toastText(viewer), "Closed")
        press(viewer, .grid)
        hud(viewer).showToast("Short", seconds: 0)
        spin(0.01)
        press(viewer, .escape)
        XCTAssertEqual(toastText(viewer), "Closed")
    }

    /// The folder's name, and below it where in it the photo on screen is.
    func testTheTitle() throws {
        let (viewer, grid) = try openFolder(12, pick: { $0 < 3 })
        XCTAssertEqual(grid.window?.title, "images")
        XCTAssertEqual(grid.window?.subtitle, "1 of 12")
        press(viewer, .right)
        viewer.updateTitleNow()
        XCTAssertEqual(grid.window?.subtitle, "2 of 12")
        viewer.run([.picksOnly])
        viewer.updateTitleNow()
        XCTAssertEqual(grid.window?.subtitle, "2 of 3 picks")
        XCTAssertEqual(viewer.window?.title.hasPrefix("img01.jpg"), true, "the viewer's names its photo as ever")
    }

    /// The title is set at every pause after a step. It costs the same for a set of a thousand items (photos opened one by one
    /// are an item each) as for one of ten, with a folder among them too: nothing goes through them.
    func testTheTitleOfALargeSetCostsNoMore() throws {
        let urls = writeSequence(10, width: 120, height: 80) + (10..<4000).map { i -> URL in
            let url = folder.appendingPathComponent("x\(i).jpg")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return url
        }
        let empty = root.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let costs = try [10, 4000].map { count -> Double in
            let viewer = try makeViewer()
            openAndWait(viewer, urls[..<count] + [empty])
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == count })
            XCTAssertEqual(try openGrid(viewer).window?.title, "Empty")
            defer { viewer.window?.close() }
            return (0..<40).map { _ in
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                for _ in 0..<10 { viewer.updateTitleNow() }
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e4
            }.min()!
        }
        print(String(format: "the grid's title: %.1f µs for 10 photos, %.1f for 4000", costs[0], costs[1]))
        XCTAssertLessThan(costs[1], 5 * costs[0])
    }

    /// VoiceOver reads the photo with the border in the grid, and hears each step.
    func testVoiceOverHearsThePhotoWithTheBorder() throws {
        let (viewer, grid) = try openFolder(12, pick: { $0 == 5 })
        var said: [String] = []
        viewer.setVoiceOver(true) { if case .announcement(let text) = $0 { said.append(text) } }
        defer { viewer.setVoiceOver(false) }
        press(viewer, .down)
        XCTAssertTrue(grid.page.isAccessibilityElement())
        XCTAssertEqual(grid.page.accessibilityRole(), .image)
        XCTAssertEqual(grid.page.accessibilityLabel(), "img05.jpg")
        XCTAssertTrue(spin(20) { grid.page.accessibilityValue() as? String == "6 of 12, Pick" })
        XCTAssertTrue(spin(20) { said.contains { $0.contains("img05.jpg") } }, "\(said)")
    }

    // MARK: What it costs

    /// Rule #1: with the grid open behind the viewer a change of image costs the main thread what it costs without it. In
    /// the turn of a step the border moves, and nothing is painted and no cell looked at; the page follows a step beyond
    /// it, and another set, once the photo is sharp. Measured as `ImageListTests.testNavigationCostsTheSameWithTheListOpen`.
    func testNavigationCostsTheSameWithTheGridOpen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(60, width: 1600, height: 1067)
        openAndWait(viewer, [urls[0]])
        guard settleNavigation(viewer, "before the grid is made") else { return }
        let grid = try openGrid(viewer)
        press(viewer, .grid)
        let moves = [
            NavigationMove(name: "next / previous", start: 0, actions: [.next, .previous], rounds: 10),
            NavigationMove(name: "End / Home", start: 0, actions: [.last, .first], rounds: 10),
            NavigationMove(name: "20 × next from the first photo", start: 0, actions: Array(repeating: .next, count: 20),
                           rounds: 4),
            NavigationMove(name: "move to a folder and undo", start: 20, actions: [.move("./_out"), .undo], rounds: 10),
        ]
        func side(_ open: Int) {
            guard isOpen(viewer) != (open == 1) else { return }
            if open == 1 {
                viewer.run([.grid])
                viewer.run([.grid])  // the viewer in front again
            } else {
                grid.close()
            }
            XCTAssertFalse(viewer.gridInFront)
        }
        guard let costs = measureNavigation(viewer, moves, sides: ("with the grid closed", "with the grid open"), side: side,
                                            counters: { [grid.tiles.stats.painted, grid.tiles.stats.cells] }) else { return }
        for (m, move) in moves.enumerated() {
            print(costs.report(m))
            costs.assertBounds(m)
            XCTAssertEqual(costs.total(0, m, 1), 0, "\(move.name): rows were painted in the turn of a navigation")
            XCTAssertEqual(costs.total(1, m, 1), 0, "\(move.name): cells were looked at in the turn of a navigation")
        }
    }

    /// What a frame of a scroll costs the main thread, for the log. A frame that brings no row asks for none, one that
    /// brings some has them painted ahead, and no layer is made beyond those for the rows in view and three more.
    func testAScrolledFrame() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let first = writeSequence(3, width: 120, height: 80)[0]
        for i in 3..<1500 {
            let url = first.deletingLastPathComponent().appendingPathComponent(String(format: "img%04d.jpg", i))
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        openAndWait(viewer, [first])
        let grid = try openGrid(viewer), window = try XCTUnwrap(grid.window)
        XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
        // (How many there are by now depends on the screen, which the window was as large as when it opened.)
        let layers = grid.tiles.stats.layers
        var inView = 0
        for step in [10, 80, 250, 672] as [CGFloat] {  // the last one is 1.4 screens
            scroll(grid, to: 0)
            spin(0.1)
            var costs: [Double] = []
            for frame in 1...60 {
                let before = grid.tiles.stats, rows = grid.tiles.layout.tiles(in: grid.scroll.contentView.bounds)
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                scroll(grid, to: CGFloat(frame) * step)
                window.displayIfNeeded()
                CATransaction.flush()
                costs.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e6)
                let after = grid.tiles.stats, moved = grid.tiles.layout.tiles(in: grid.scroll.contentView.bounds)
                inView = max(inView, moved.count)
                if moved == rows {
                    XCTAssertEqual(after.painted, before.painted, "\(step) pt, frame \(frame)")
                    XCTAssertEqual(after.cells, before.cells, "cells were looked at, \(step) pt, frame \(frame)")
                }
                XCTAssertLessThanOrEqual(after.paintedInTurn - before.paintedInTurn, moved.count)
                XCTAssertLessThanOrEqual(after.painted - before.painted, moved.count + 3, "\(step) pt, frame \(frame)")
                assertInStep(viewer, "\(step) pt, frame \(frame)")
                spin(0.002)
            }
            print(String(format: "the grid scrolled by %.0f pt a frame: %.2f ms CPU a frame on the main thread, "
                            + "%.2f at worst, 5 x 3 photos in view", step, costs.sorted()[30], costs.max() ?? 0))
        }
        XCTAssertEqual(inView, 4)
        XCTAssertLessThanOrEqual(grid.tiles.stats.layers, max(layers, inView + 3), "scrolling made layers")
    }
}
