import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// A headless viewer with the thumbnail grid in front (#115), five photos a row and three rows in view, and a mouse for it.
class GridMouseCase: ViewerTestCase {
    /// `count` small photos, the viewer on `current`, sharp, their tags read, and the grid.
    func openFolder(_ count: Int, at current: Int = 0, toml: String? = nil, uiState: ViewerUIState = .inMemory(),
                    pick: (Int) -> Bool = { _ in false }, line: UInt = #line) throws -> (ViewerWindowController, GridWindowController) {
        let urls = writeSequence(count, width: 120, height: 80)
        let picks = urls.indices.filter(pick).map { urls[$0] }
        for url in picks { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard picks.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer(toml: toml, uiState: uiState)
        openAndWait(viewer, [urls[current]], line: line)
        waitForPhoto(viewer, line: line)
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false }, line: line)
        return (viewer, try openGrid(viewer, line: line))
    }

    func openGrid(_ viewer: ViewerWindowController, line: UInt = #line) throws -> GridWindowController {
        viewer.run([.grid])
        let grid = try XCTUnwrap(viewer.grid, line: line)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        XCTAssertEqual(grid.tiles.layout.perTile, 5, line: line)
        XCTAssertTrue(viewer.gridInFront, line: line)
        return grid
    }

    func waitForPhoto(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.shownTierForTests.map { $0 >= .screen } == true
                && viewer.displayedFile == viewer.pipeline.currentFile }, "the photo is not sharp", line: line)
        drainMainQueue(line: line)
        drainMainQueue(line: line)  // (the grid takes its turn after the viewer's)
    }

    // MARK: The mouse

    func middle(_ grid: GridWindowController, _ photo: Int) -> CGPoint {
        let cell = grid.tiles.layout.frame(of: photo)
        return CGPoint(x: cell.midX, y: cell.midY)
    }

    /// `at`: a point of the page.
    func mouse(_ grid: GridWindowController, _ type: NSEvent.EventType, at point: CGPoint, _ flags: NSEvent.ModifierFlags = [],
               clicks: Int = 1) {
        let event = NSEvent.mouseEvent(
            with: type, location: grid.page.convert(point, to: nil), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: grid.window?.windowNumber ?? 0, context: nil,
            eventNumber: 0, clickCount: clicks, pressure: 1)!
        switch type {
        case .leftMouseDown: grid.page.mouseDown(with: event)
        case .leftMouseDragged: grid.page.mouseDragged(with: event)
        default: grid.page.mouseUp(with: event)
        }
    }

    func click(_ grid: GridWindowController, _ photo: Int, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) {
        mouse(grid, .leftMouseDown, at: middle(grid, photo), flags, clicks: clicks)
        mouse(grid, .leftMouseUp, at: middle(grid, photo), flags, clicks: clicks)
    }

    /// A click on the first of `photos`, and one with Shift on the last, scrolled to; then the first row is in view again.
    func select(_ grid: GridWindowController, _ photos: ClosedRange<Int>) {
        let clip = grid.scroll.contentView
        clip.scroll(to: .zero)
        click(grid, photos.lowerBound)
        let row = grid.tiles.layout.frame(of: photos.upperBound)
        clip.scroll(to: CGPoint(x: 0, y: max(0, row.maxY - clip.bounds.height)))
        click(grid, photos.upperBound, .shift)
        clip.scroll(to: .zero)
    }

    // MARK: Keys

    @discardableResult
    func key(_ viewer: ViewerWindowController, _ code: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = [],
             isRepeat: Bool = false) -> Bool {
        viewer.handleKey(keyDown(viewer, keyCode: code, characters: characters, isRepeat: isRepeat, modifiers: flags))
    }

    enum Arrow { case left, right, up, down, home, end }

    @discardableResult
    func arrow(_ viewer: ViewerWindowController, _ arrow: Arrow, shift: Bool = false, isRepeat: Bool = false) -> Bool {
        let (code, character): (Int, Int)
        switch arrow {
        case .left: (code, character) = (kVK_LeftArrow, NSLeftArrowFunctionKey)
        case .right: (code, character) = (kVK_RightArrow, NSRightArrowFunctionKey)
        case .up: (code, character) = (kVK_UpArrow, NSUpArrowFunctionKey)
        case .down: (code, character) = (kVK_DownArrow, NSDownArrowFunctionKey)
        case .home: (code, character) = (kVK_Home, NSHomeFunctionKey)
        case .end: (code, character) = (kVK_End, NSEndFunctionKey)
        }
        let flags: NSEvent.ModifierFlags = shift ? [.function, .numericPad, .shift] : [.function, .numericPad]
        return key(viewer, code, String(UnicodeScalar(character)!), flags, isRepeat: isRepeat)
    }

    func escape(_ viewer: ViewerWindowController) { key(viewer, kVK_Escape, "\u{1b}") }

    // MARK: What is selected, and said

    /// The last toast, in the window in front.
    func toast(_ viewer: ViewerWindowController) -> String { hud(viewer).toastText }

    func selected(_ viewer: ViewerWindowController) -> [Int] {
        var photos: [Int] = []
        viewer.pipeline.selection.forEach { photos.append($0) }
        return photos
    }

    /// `photos` are selected in the set and shown as selected, every one in view and no other, with their number, and the photo
    /// with the border is `cursor`.
    func assertSelected(_ viewer: ViewerWindowController, _ photos: [Int], cursor: Int, _ message: String = "", line: UInt = #line) {
        guard let grid = viewer.grid else { return XCTFail("no grid", line: line) }
        XCTAssertEqual(selected(viewer), photos, message, line: line)
        XCTAssertEqual(viewer.pipeline.index, cursor, message, line: line)
        XCTAssertEqual(grid.tiles.cursor, cursor, message, line: line)
        XCTAssertEqual(countText(grid), photos.isEmpty ? nil : "\(photos.count) selected", message, line: line)
        let layout = grid.tiles.layout, inView = layout.tiles(in: grid.scroll.contentView.bounds).flatMap { layout.photos(on: $0) }
        func shown() -> [Int] { inView.filter { looksSelected(grid, $0) } }
        let wanted = inView.filter(Set(photos).contains)
        XCTAssertTrue(spin(10) { shown() == wanted }, "\(shown()) look selected, not \(wanted) \(message)", line: line)
    }

    func countText(_ grid: GridWindowController) -> String? {
        grid.count.box.isHidden ? nil : (grid.count.text.string as? NSAttributedString)?.string
    }

    /// The ground of the photo's cell, below its name, is the lighter one: read from the pixels its row shows.
    private func looksSelected(_ grid: GridWindowController, _ photo: Int) -> Bool {
        let layout = grid.tiles.layout, cell = layout.frame(of: photo), row = layout.frame(ofTile: photo / layout.perTile)
        guard let surface = grid.tiles.layer.sublayers?.first(where: { !$0.isHidden && $0.frame == row && $0.contents != nil })?
            .contents as? IOSurface else { return false }
        let scale = CGFloat(surface.width) / row.width
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let x = Int((cell.midX - row.minX) * scale), y = Int((cell.height - 3) * scale)
        return (surface.baseAddress + y * surface.bytesPerRow + x * 4).load(as: UInt8.self) > 50
    }
}

/// Selecting in the thumbnail grid (#115): what each gesture and key does to the selection there is, that it shows and is
/// counted, and that none is lost without a way back.
final class GridSelectionTests: GridMouseCase {
    // MARK: Clicks

    /// ⌘ adds a photo and takes it out, the first one with the photo clicked before; Shift takes all from the last one clicked,
    /// and the photos that the next Shift does not reach go again; a click alone lets them go.
    func testClicks() throws {
        let (viewer, grid) = try openFolder(15)
        click(grid, 1)
        click(grid, 3, .command)
        assertSelected(viewer, [1, 3], cursor: 3, "the photo with the border came along")
        click(grid, 8, .command)
        assertSelected(viewer, [1, 3, 8], cursor: 8)
        click(grid, 3, .command)
        assertSelected(viewer, [1, 8], cursor: 3, "taken out")
        click(grid, 5, .shift)
        assertSelected(viewer, [1, 3, 4, 5, 8], cursor: 5, "from the photo clicked last")
        click(grid, 2, .shift)
        assertSelected(viewer, [1, 2, 3, 8], cursor: 2, "the other way: 4 and 5 are not reached any more")
        click(grid, 12)
        assertSelected(viewer, [], cursor: 12)
        click(grid, 14, .shift)
        assertSelected(viewer, [12, 13, 14], cursor: 14, "from the photo with the border")
        click(grid, 14, .command)
        click(grid, 13, .command)
        click(grid, 12, .command)
        assertSelected(viewer, [], cursor: 12)
        click(grid, 7, .command)
        assertSelected(viewer, [7], cursor: 7, "nothing was left selected by hand: 12 is not taken along")
        click(grid, 0)
        click(grid, 2, .command)
        assertSelected(viewer, [0, 2], cursor: 2, "a click begins anew")
        click(grid, 2, .command)
        click(grid, 0, .command)
        click(grid, 9)
        click(grid, 10, .command)
        assertSelected(viewer, [9, 10], cursor: 10, "also one that found nothing selected")
    }

    /// The first ⌘-click takes the photo with the border along only where that looks chosen: a click or a key in the grid put it
    /// there, since photos selected were last let go, and it is in view. Not the photo that was on screen as the grid opened, nor
    /// the one that is next once others went to the Trash.
    func testTheFirstCommandClickTakesOnlyAChosenPhotoAlong() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let (viewer, grid) = try openFolder(60, at: 1)
        click(grid, 3, .command)
        assertSelected(viewer, [3], cursor: 3, "the viewer left the border at 1")
        viewer.run([.selectNone])
        click(grid, 5, .command)
        assertSelected(viewer, [5], cursor: 5, "3 was let go")
        click(grid, 4)
        viewer.run([.selectAll])
        viewer.run([.selectNone])
        click(grid, 5, .command)
        assertSelected(viewer, [5], cursor: 5, "4 was let go with all the others")
        escape(viewer)
        arrow(viewer, .right)
        click(grid, 8, .command)
        assertSelected(viewer, [6, 8], cursor: 8, "a key chose it")

        click(grid, 2)
        viewer.run([.trash])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 59 })
        XCTAssertEqual(viewer.pipeline.index, 2)
        click(grid, 7, .command)
        assertSelected(viewer, [7], cursor: 7, "nobody chose the photo after the one that went")

        click(grid, 0)
        grid.scroll.contentView.scroll(to: CGPoint(x: 0, y: grid.page.frame.height - grid.scroll.contentView.bounds.height))
        click(grid, 58, .command)
        assertSelected(viewer, [58], cursor: 58, "0 is not in view")
    }

    /// The photo under the mouse shows as it is pressed, but what is selected goes only with a click: not with a drag from a
    /// photo, nor with the click that brings the window forward, one that asks for a menu, or a double click, which looks at
    /// one of them.
    func testNoCarelessPressLetsThemGo() throws {
        let (viewer, grid) = try openFolder(15)
        click(grid, 0)
        click(grid, 2, .command)
        click(grid, 4, .command)
        mouse(grid, .leftMouseDown, at: middle(grid, 2))
        assertSelected(viewer, [0, 2, 4], cursor: 2, "pressed")
        var point = middle(grid, 2)
        for _ in 0..<20 {
            point.x += 15
            mouse(grid, .leftMouseDragged, at: point)
        }
        mouse(grid, .leftMouseUp, at: point)
        assertSelected(viewer, [0, 2, 4], cursor: 2, "dragged")

        mouse(grid, .leftMouseDown, at: middle(grid, 7))
        mouse(grid, .leftMouseDragged, at: CGPoint(x: middle(grid, 7).x + 2, y: middle(grid, 7).y - 2))
        mouse(grid, .leftMouseUp, at: CGPoint(x: middle(grid, 7).x + 2, y: middle(grid, 7).y - 2))
        assertSelected(viewer, [], cursor: 7, "a hand is never quite still: that was a click")

        viewer.run([.selectAgain])
        assertSelected(viewer, [0, 2, 4], cursor: 7)
        click(grid, 5, .control)
        assertSelected(viewer, [0, 2, 4], cursor: 7, "it asks for a menu")

        viewer.run([.grid])
        XCTAssertFalse(viewer.gridInFront)
        mouse(grid, .leftMouseDown, at: middle(grid, 6))  // AppKit gives the window the keys before the press
        mouse(grid, .leftMouseUp, at: middle(grid, 6))
        XCTAssertEqual(selected(viewer), [], "(a press by itself)")
        viewer.run([.grid])
        viewer.run([.selectAgain])
        grid.page.keySince = .infinity
        click(grid, 6)
        assertSelected(viewer, [0, 2, 4], cursor: 6, "the click that brought the window forward")
        // AppKit may tell of that only after the press.
        grid.page.keySince = 0
        mouse(grid, .leftMouseDown, at: middle(grid, 7))
        grid.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertLessThanOrEqual(grid.page.keySince, ProcessInfo.processInfo.systemUptime)
        XCTAssertGreaterThan(grid.page.keySince, 0)
        mouse(grid, .leftMouseUp, at: middle(grid, 7))
        assertSelected(viewer, [0, 2, 4], cursor: 7, "told of it while the mouse is down")

        click(grid, 4)
        click(grid, 4, clicks: 2)
        XCTAssertFalse(viewer.gridInFront, "a double click shows the photo")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img04.jpg")
        XCTAssertEqual(selected(viewer), [0, 2, 4], "it is one of those selected")
        viewer.run([.grid])
        assertSelected(viewer, [0, 2, 4], cursor: 4)
    }

    /// A drag from the ground lets go of what is selected and takes what its rectangle touches, with Shift it adds, and with ⌘
    /// it turns them round; that began on a photo selects only by the rectangle. A shrinking one gives back.
    func testTheRectangle() throws {
        let (viewer, grid) = try openFolder(13)
        let ground = CGPoint(x: middle(grid, 12).x + 200, y: middle(grid, 12).y)
        XCTAssertNil(grid.tiles.photo(at: ground))
        mouse(grid, .leftMouseDown, at: ground)
        XCTAssertFalse(grid.page.isDrawing)
        mouse(grid, .leftMouseDragged, at: middle(grid, 7))
        XCTAssertTrue(grid.page.isDrawing)
        assertSelected(viewer, [7, 8, 12], cursor: 0, "the border stays")
        mouse(grid, .leftMouseDragged, at: middle(grid, 1))
        assertSelected(viewer, [1, 2, 3, 6, 7, 8, 11, 12], cursor: 0)
        mouse(grid, .leftMouseDragged, at: middle(grid, 12))
        assertSelected(viewer, [12], cursor: 0, "it shrank")
        mouse(grid, .leftMouseDragged, at: middle(grid, 8))
        mouse(grid, .leftMouseUp, at: middle(grid, 8))
        XCTAssertFalse(grid.page.isDrawing)
        assertSelected(viewer, [8], cursor: 0)

        mouse(grid, .leftMouseDown, at: middle(grid, 5), .shift)
        assertSelected(viewer, [0, 1, 2, 3, 4, 5, 8], cursor: 5, "Shift pressed on a photo")
        mouse(grid, .leftMouseDragged, at: middle(grid, 11), .shift)
        assertSelected(viewer, [5, 6, 8, 10, 11], cursor: 5, "but it is a rectangle")
        mouse(grid, .leftMouseUp, at: middle(grid, 11), .shift)

        mouse(grid, .leftMouseDown, at: middle(grid, 6), .command)
        mouse(grid, .leftMouseDragged, at: middle(grid, 8), .command)
        assertSelected(viewer, [5, 7, 10, 11], cursor: 6, "⌘ turns 6, 7 and 8 round")
        mouse(grid, .leftMouseUp, at: middle(grid, 8), .command)

        mouse(grid, .leftMouseDown, at: ground)
        mouse(grid, .leftMouseUp, at: ground)
        assertSelected(viewer, [], cursor: 6, "a click on the ground")
    }

    /// Escape gives back what was selected before the rectangle, and only that; the next one works as ever. An action that
    /// comes while it is drawn ends it: the mouse, still pressed, changes nothing more.
    func testARectangleEndsEarly() throws {
        let (viewer, grid) = try openFolder(13)
        let ground = CGPoint(x: middle(grid, 12).x + 200, y: middle(grid, 12).y)
        click(grid, 0)
        click(grid, 1, .command)
        for flags in [[], .shift, .command] as [NSEvent.ModifierFlags] {
            mouse(grid, .leftMouseDown, at: ground, flags)
            mouse(grid, .leftMouseDragged, at: middle(grid, 1), flags)
            XCTAssertNotEqual(selected(viewer), [0, 1])
            escape(viewer)
            assertSelected(viewer, [0, 1], cursor: 1)
            mouse(grid, .leftMouseDragged, at: middle(grid, 7), flags)
            mouse(grid, .leftMouseUp, at: middle(grid, 7), flags)
            assertSelected(viewer, [0, 1], cursor: 1, "the mouse was let go after it")
        }
        mouse(grid, .leftMouseDown, at: ground)
        mouse(grid, .leftMouseDragged, at: middle(grid, 7))
        viewer.run([.selectInvert])
        assertSelected(viewer, [0, 1, 2, 3, 4, 5, 6, 9, 10, 11], cursor: 1)
        mouse(grid, .leftMouseDragged, at: middle(grid, 1))
        mouse(grid, .leftMouseUp, at: middle(grid, 1))
        assertSelected(viewer, [0, 1, 2, 3, 4, 5, 6, 9, 10, 11], cursor: 1)
    }

    /// Below what is in view the page scrolls on while the mouse rests there, and the rectangle takes what comes.
    func testTheRectangleScrollsThePage() throws {
        let (viewer, grid) = try openFolder(60)
        let visible = grid.scroll.contentView.bounds
        mouse(grid, .leftMouseDown, at: CGPoint(x: 5, y: 10))
        mouse(grid, .leftMouseDragged, at: CGPoint(x: middle(grid, 1).x, y: visible.maxY + 40))
        XCTAssertTrue(spin(20) { grid.scroll.contentView.bounds.maxY == grid.page.frame.height }, "it did not come to the end")
        XCTAssertEqual(selected(viewer), (0..<60).filter { $0 % 5 < 2 })
        mouse(grid, .leftMouseUp, at: CGPoint(x: middle(grid, 1).x, y: grid.scroll.contentView.bounds.maxY + 40))
        grid.scroll.contentView.scroll(to: .zero)
        XCTAssertFalse(spin(0.2) { grid.scroll.contentView.bounds.minY > 0 }, "it scrolls on")
        assertSelected(viewer, (0..<60).filter { $0 % 5 < 2 }, cursor: 0)
    }

    /// A hand is never still: the page scrolls on while events of the mouse keep coming, as many as they are.
    func testThePageScrollsWhileTheMouseMoves() throws {
        let (viewer, grid) = try openFolder(60)
        mouse(grid, .leftMouseDown, at: CGPoint(x: 5, y: 10))
        let end = giveUp(after: 20)
        var x: CGFloat = 0
        while grid.scroll.contentView.bounds.maxY < grid.page.frame.height, Date() < end {
            x = x == 0 ? 1 : 0
            mouse(grid, .leftMouseDragged, at: CGPoint(x: middle(grid, 1).x + x, y: grid.scroll.contentView.bounds.maxY + 40))
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(grid.scroll.contentView.bounds.maxY, grid.page.frame.height, "it did not come to the end")
        mouse(grid, .leftMouseUp, at: CGPoint(x: middle(grid, 1).x, y: grid.scroll.contentView.bounds.maxY + 40))
        assertSelected(viewer, (0..<60).filter { $0 % 5 < 2 }, cursor: 0)
    }

    /// Photos arrive while the rectangle is drawn: it has those that are in it now, before the mouse moves on, and Escape gives
    /// back the photos selected before, wherever they are.
    func testPhotosThatArriveUnderTheRectangle() throws {
        let (viewer, grid) = try openFolder(13)
        let ground = CGPoint(x: middle(grid, 12).x + 200, y: middle(grid, 12).y)
        click(grid, 1)
        click(grid, 2, .command)
        mouse(grid, .leftMouseDown, at: ground, .shift)
        mouse(grid, .leftMouseDragged, at: middle(grid, 7), .shift)
        assertSelected(viewer, [1, 2, 7, 8, 12], cursor: 2)
        func arrive(_ name: String, _ count: Int) throws {
            try FileManager.default.copyItem(at: folder.appendingPathComponent("img00.jpg"), to: folder.appendingPathComponent(name))
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == count }, "\(name) did not arrive")
            drainMainQueue()
            drainMainQueue()
        }
        try arrive("a.jpg", 14)
        assertSelected(viewer, [2, 3, 7, 8, 12, 13], cursor: 3, "1 and 2 have moved on, and the rectangle has not")
        try arrive("b.jpg", 15)
        escape(viewer)
        assertSelected(viewer, [3, 4], cursor: 4)
        mouse(grid, .leftMouseUp, at: middle(grid, 7), .shift)
    }

    /// Nor does it hold the photos that were there when others come before them, in rows that stay as full as they were.
    func testAPhotoThatArrivesBeforeTheRectangle() throws {
        let (viewer, grid) = try openFolder(20)
        let from = CGPoint(x: middle(grid, 5).x - grid.tiles.layout.frame(of: 5).width / 2 - 2, y: middle(grid, 5).y)
        mouse(grid, .leftMouseDown, at: from)
        mouse(grid, .leftMouseDragged, at: middle(grid, 6))
        XCTAssertEqual(selected(viewer), [5, 6])
        try FileManager.default.copyItem(at: folder.appendingPathComponent("img00.jpg"), to: folder.appendingPathComponent("a.jpg"))
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 21 }, "it did not arrive")
        drainMainQueue()
        drainMainQueue()
        mouse(grid, .leftMouseDragged, at: middle(grid, 6))
        XCTAssertEqual(selected(viewer), [5, 6], "what the rectangle encloses now")
        mouse(grid, .leftMouseUp, at: middle(grid, 6))
    }

    /// While photos are selected the page ends below the box with their number, so that the names of the last row can be read; it
    /// moves nothing as they come and go.
    func testTheLastRowCanBeSeenAboveTheNumber() throws {
        let (viewer, grid) = try openFolder(60)
        let clip = grid.scroll.contentView, rows = grid.tiles.layout.size.height
        func toTheEnd() { clip.scroll(to: CGPoint(x: 0, y: grid.page.frame.height - clip.bounds.height)) }
        XCTAssertEqual(grid.page.frame.height, rows)
        toTheEnd()
        let place = clip.bounds.minY
        click(grid, 58, .command)
        XCTAssertEqual(clip.bounds.minY, place, "nothing jumps")
        XCTAssertGreaterThan(grid.page.frame.height, rows)
        toTheEnd()
        let last = grid.host.convert(grid.tiles.layout.frame(of: 59), from: grid.page)
        XCTAssertFalse(last.intersects(grid.count.box.frame), "\(last) under \(grid.count.box.frame)")
        let below = clip.bounds.minY
        viewer.run([.selectNone])
        XCTAssertEqual(clip.bounds.minY, below, "nor as they go")
        clip.scroll(to: CGPoint(x: 0, y: place - 20))
        XCTAssertEqual(grid.page.frame.height, rows)
        clip.scroll(to: .zero)
        viewer.run([.selectAll])
        XCTAssertEqual(grid.page.frame.height, rows, "far from the end that would be work for nothing")
        toTheEnd()
        toTheEnd()
        XCTAssertGreaterThan(grid.page.frame.height, rows)
        XCTAssertEqual(clip.bounds.maxY, grid.page.frame.height)
        // Where every row is in view the page has no room to give.
        let few = writeSequence(3, in: root.appendingPathComponent("few", isDirectory: true), width: 120, height: 80)
        openAndWait(viewer, [few[0]])
        viewer.run([.grid])
        if !viewer.gridInFront { viewer.run([.grid]) }
        viewer.run([.selectAll])
        XCTAssertEqual(selected(viewer).count, 3)
        XCTAssertEqual(grid.page.frame.height, clip.bounds.height)
    }

    // MARK: Keys

    /// With Shift the arrows, Home and End take the photos on the way, held down too, and give them back on the way back;
    /// without it they let go. One that goes nowhere does neither, and none goes round the end.
    func testShiftWithAKeyThatMoves() throws {
        let (viewer, grid) = try openFolder(15, at: 6, toml: "[general]\nwrap = true\n")
        arrow(viewer, .right, shift: true)
        assertSelected(viewer, [6, 7], cursor: 7)
        arrow(viewer, .right, shift: true, isRepeat: true)
        assertSelected(viewer, [6, 7, 8], cursor: 8)
        arrow(viewer, .down, shift: true)
        assertSelected(viewer, Array(6...13), cursor: 13)
        arrow(viewer, .up, shift: true)
        arrow(viewer, .up, shift: true)
        assertSelected(viewer, [3, 4, 5, 6], cursor: 3, "past where it began")
        arrow(viewer, .end, shift: true)
        assertSelected(viewer, Array(6...14), cursor: 14)
        arrow(viewer, .right, shift: true)
        assertSelected(viewer, Array(6...14), cursor: 14, "not round the end")
        arrow(viewer, .home, shift: true)
        arrow(viewer, .left, shift: true)
        assertSelected(viewer, Array(0...6), cursor: 0, "nor round the beginning")
        arrow(viewer, .home)
        assertSelected(viewer, Array(0...6), cursor: 0, "it went nowhere")
        arrow(viewer, .right)
        assertSelected(viewer, [], cursor: 1)

        // Another photo came on screen in the viewer: the next Shift starts there.
        click(grid, 3, .shift)
        assertSelected(viewer, [1, 2, 3], cursor: 3)
        viewer.run([.grid])
        viewer.run([.jump(6)])
        viewer.run([.grid])
        arrow(viewer, .right, shift: true)
        assertSelected(viewer, [1, 2, 3, 9, 10], cursor: 10)
    }

    /// Shift and Space goes back as it always did, and a key that `[keys]` gives a meaning with Shift keeps it.
    func testAKeyBoundWithShiftIsNotTaken() throws {
        let (viewer, _) = try openFolder(15, at: 6, toml: "[keys]\n\"shift+right\" = \"nav.last\"\n")
        key(viewer, kVK_Space, " ", .shift)
        assertSelected(viewer, [], cursor: 5)
        arrow(viewer, .right, shift: true)
        assertSelected(viewer, [], cursor: 14)
        arrow(viewer, .left, shift: true)
        assertSelected(viewer, [13, 14], cursor: 13)
        XCTAssertFalse(key(viewer, kVK_ANSI_Y, "Y", .shift), "nothing that moves")
        viewer.run([.grid])
        XCTAssertFalse(arrow(viewer, .left, shift: true), "in the viewer it means nothing")
        XCTAssertEqual(viewer.pipeline.index, 13)
        viewer.run([.grid])
        assertSelected(viewer, [13, 14], cursor: 13)
    }

    /// A step to the next burst that waits until the bursts are made takes the photos on the way all the same.
    func testShiftWithAStepThatWaits() throws {
        for i in 0..<6 {
            let url = folder.appendingPathComponent("img0\(i).jpg")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let time = String(format: "2026:06:13 10:%02d:00", i / 3)
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time,
                                                 kCGImagePropertyExifSubsecTimeOriginal: "\(i % 3)"],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Maker", kCGImagePropertyTIFFModel: "Body"],
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let viewer = try makeViewer(toml: "[keys]\n\"y\" = \"nav.next_burst\"\n")
        openAndWait(viewer, [folder.appendingPathComponent("img00.jpg")])
        waitForPhoto(viewer)
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == 6 })
        let grid = try openGrid(viewer)
        click(grid, 1)
        key(viewer, kVK_ANSI_Y, "Y", .shift)
        XCTAssertEqual(viewer.pipeline.index, 1, "it waits: the bursts are made when first asked for")
        XCTAssertTrue(spin(20) { viewer.pipeline.index == 3 }, "it never went")
        assertSelected(viewer, [1, 2, 3], cursor: 3)
    }

    /// ⌘A, ⇧⌘A, ⌥⌘I and ⌥⌘A, in the grid; with the viewer in front they say where photos are selected and do nothing. While text
    /// is typed ⌘A is the text's.
    func testTheKeysForAllAndNone() throws {
        let (viewer, grid) = try openFolder(12, at: 3)
        key(viewer, kVK_ANSI_A, "a", .command)
        assertSelected(viewer, Array(0..<12), cursor: 3)
        XCTAssertTrue(spin(10) { grid.window?.subtitle == "4 of 12 · 12 selected" })
        click(grid, 5, .command)
        key(viewer, kVK_ANSI_I, "i", [.command, .option])
        assertSelected(viewer, [5], cursor: 5)
        key(viewer, kVK_ANSI_A, "A", [.command, .shift])
        assertSelected(viewer, [], cursor: 5)
        XCTAssertTrue(spin(10) { grid.window?.subtitle == "6 of 12" })
        key(viewer, kVK_ANSI_A, "A", [.command, .shift])
        XCTAssertEqual(toast(viewer), "Nothing is selected")
        viewer.run([.grid])
        for action in [Action.selectAll, .selectNone, .selectInvert, .selectAgain] {
            hud(viewer).showToast("")
            viewer.run([action])
            XCTAssertEqual(toast(viewer), "⇧T opens the thumbnail grid: photos are selected there", action.id)
        }
        XCTAssertEqual(selected(viewer), [])

        let text = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .titled, backing: .buffered, defer: true)
        text.isReleasedWhenClosed = false
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        text.contentView = view
        text.makeFirstResponder(view)
        XCTAssertFalse(viewer.canPerform(.selectAll, plainKeyEquivalent: false, keyWindow: text))
        XCTAssertTrue(viewer.canPerform(.selectAll, plainKeyEquivalent: false, keyWindow: grid.window))
        view.string = "wedding"
        let event = keyDown(viewer, keyCode: kVK_ANSI_A, characters: "a", modifiers: .command)
        XCTAssertTrue(EditingKeys.perform(event, in: text))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 7))
    }

    // MARK: The way back

    /// Whatever lets go of many photos at once says which key selects them again, and that key does: a click, a step, Escape,
    /// all, a rectangle and closing the grid.
    func testManyPhotosLetGoAreSelectedAgain() throws {
        let (viewer, grid) = try openFolder(33)
        let photos = Array(2...13)
        func select() {
            click(grid, 2)
            click(grid, 13, .shift)
            XCTAssertEqual(selected(viewer), photos)
            grid.scroll.contentView.scroll(to: .zero)
        }
        func assertBack(_ said: String, _ message: String, line: UInt = #line) {
            XCTAssertEqual(toast(viewer), said, message, line: line)
            key(viewer, kVK_ANSI_A, "å", [.command, .option])
            XCTAssertEqual(selected(viewer), photos, message, line: line)
        }
        let gone = "12 photos deselected · ⌥⌘A selects them again", others = "⌥⌘A goes back to the 12 photos selected before"
        select()
        click(grid, 5)
        assertBack(gone, "a click")
        arrow(viewer, .right)
        assertBack(gone, "a step")
        escape(viewer)
        XCTAssertTrue(viewer.gridInFront, "Escape let them go, and no more")
        assertBack(gone, "Escape")
        viewer.run([.selectNone])
        assertBack(gone, "none")
        hud(viewer).showToast("")
        viewer.run([.selectAll])
        XCTAssertEqual(selected(viewer).count, 33)
        assertBack(others, "all")
        XCTAssertEqual(toast(viewer), "12 photos selected again · ⌥⌘A once more: 33 others")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer).count, 33, "and forth")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), photos)
        viewer.run([.selectInvert])
        XCTAssertEqual(selected(viewer).count, 21)
        assertBack(others, "the others")

        for flags in [[], .command] as [NSEvent.ModifierFlags] {
            mouse(grid, .leftMouseDown, at: CGPoint(x: 5, y: 10), flags)
            let corner = middle(grid, flags == [] ? 1 : 14)
            mouse(grid, .leftMouseDragged, at: corner, flags)
            mouse(grid, .leftMouseUp, at: corner, flags)
            XCTAssertNotEqual(selected(viewer), photos)
            assertBack(others, "a rectangle")
        }

        escape(viewer)
        escape(viewer)
        XCTAssertFalse(viewer.gridInFront)
        XCTAssertEqual(selected(viewer), [])
        viewer.run([.grid])
        assertBack(toast(viewer), "closed")
        grid.close()
        XCTAssertEqual(toast(viewer), "12 photos deselected · ⇧T, then ⌥⌘A selects them again")
        viewer.run([.grid])
        assertBack(toast(viewer), "closed with a selection")
    }

    /// Each press goes one selection further back, and says what the next one selects: a slip of the hand after the first one costs
    /// nothing of what was selected before that.
    func testOneSelectionBackWithEachPress() throws {
        let (viewer, grid) = try openFolder(60)
        func select(_ photos: ClosedRange<Int>) { self.select(grid, photos) }
        select(0...39)
        select(1...12)
        click(grid, 5)
        XCTAssertEqual(toast(viewer), "12 photos deselected · ⌥⌘A selects them again")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...12))
        XCTAssertEqual(toast(viewer), "12 photos selected again · ⌥⌘A once more: 40 others")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0...39))
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...12), "and round again")
        viewer.run([.selectAgain])
        // Those go to the Trash: the others are still there to go back to.
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        viewer.confirm = { _, _, _ in true }
        viewer.run([.trash])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 20 })
        viewer.run([.selectAgain])
        XCTAssertEqual(toast(viewer), "None of the photos selected before is here")
        viewer.run([.undo])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 60 })
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0...39))
    }

    /// Every photo of the folder to the Trash and back by ⌘Z: the empty folder in between has forgotten nothing.
    func testTheWayBackAfterAnEmptyFolder() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let (viewer, _) = try openFolder(12)
        viewer.confirm = { _, _, _ in true }
        viewer.run([.selectAll])
        viewer.run([.trash])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.isEmpty })
        viewer.run([.undo])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 12 })
        drainMainQueue()
        if !viewer.gridInFront { viewer.run([.grid]) }
        XCTAssertEqual(selected(viewer), [])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0..<12))
    }

    /// A ⇧-click short of the photos meant takes all the others back, and a ⇧-End adds the rest of the folder to those picked by
    /// hand: both say how to go back, once.
    func testAnExtensionThatWentTooFar() throws {
        let (viewer, grid) = try openFolder(60)
        func back(_ count: Int) -> String { "⌥⌘A goes back to the \(count) photos selected before" }
        arrow(viewer, .right)
        for _ in 0..<5 { arrow(viewer, .down, shift: true) }
        XCTAssertEqual(selected(viewer), Array(1...26))
        hud(viewer).showToast("")
        grid.scroll.contentView.scroll(to: .zero)
        click(grid, 3, .shift)
        XCTAssertEqual(selected(viewer), Array(1...3))
        XCTAssertEqual(toast(viewer), back(26))
        hud(viewer).showToast("")
        arrow(viewer, .left, shift: true)
        XCTAssertEqual(toast(viewer), "", "said once")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...26))

        arrow(viewer, .end, shift: true)
        XCTAssertEqual(selected(viewer), Array(1...59), "from the photo with the border, on top of them")
        XCTAssertEqual(toast(viewer), back(26))
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...26))
    }

    /// After ⌥⌘A, or a rectangle begun on a photo, the next Shift begins at the photo with the border: not at one from before.
    func testTheNextShiftBeginsAtTheBorder() throws {
        let (viewer, grid) = try openFolder(40)
        click(grid, 2)
        click(grid, 13, .shift)
        click(grid, 20)
        click(grid, 25, .command)
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(2...13))
        arrow(viewer, .right, shift: true)
        XCTAssertEqual(selected(viewer), Array(2...13) + [25, 26])
        select(grid, 2...13)
        viewer.run([.selectInvert])
        arrow(viewer, .right, shift: true)
        XCTAssertEqual(selected(viewer), [0, 1] + Array(13..<40), "not from 2, over all that was just taken out")

        grid.scroll.contentView.scroll(to: .zero)
        for flags in [.shift, .command] as [NSEvent.ModifierFlags] {
            click(grid, 6)
            click(grid, 1, .shift)
            mouse(grid, .leftMouseDown, at: middle(grid, 12), flags)
            mouse(grid, .leftMouseDragged, at: middle(grid, 13), flags)
            mouse(grid, .leftMouseUp, at: middle(grid, 13), flags)
            XCTAssertEqual(selected(viewer), Array(1...6) + [12, 13])
            arrow(viewer, .right, shift: true)
            XCTAssertEqual(selected(viewer), Array(1...6) + [12, 13], "from 12, where the border is, to 13")
            arrow(viewer, .right, shift: true)
            XCTAssertEqual(selected(viewer), Array(1...6) + [12, 13, 14])
        }
    }

    /// The mouse is let go where nobody sees it: the rectangle ends with the next press, or as the window closes, and so many
    /// photos are not forgotten.
    func testARectangleNobodySawTheEndOf() throws {
        let (viewer, grid) = try openFolder(33)
        for closes in [false, true] {
            click(grid, 2)
            click(grid, 13, .shift)
            grid.scroll.contentView.scroll(to: .zero)
            mouse(grid, .leftMouseDown, at: CGPoint(x: 5, y: 10))
            mouse(grid, .leftMouseDragged, at: middle(grid, 1))
            XCTAssertEqual(selected(viewer), [0, 1])
            if closes {
                grid.close()
                XCTAssertEqual(toast(viewer), "⌥⌘A goes back to the 12 photos selected before")
                viewer.run([.grid])
            } else {
                mouse(grid, .leftMouseDown, at: middle(grid, 7))
                XCTAssertEqual(toast(viewer), "⌥⌘A goes back to the 12 photos selected before")
                mouse(grid, .leftMouseUp, at: middle(grid, 7))
            }
            viewer.run([.selectAgain])
            XCTAssertEqual(selected(viewer), Array(2...13), "closes: \(closes)")
        }
    }

    /// A Shift from a photo that the filter keeps only while it is on screen: from its place, as it leaves the set.
    func testShiftFromAPhotoTheFilterDoesNotKeep() throws {
        for (to, wanted) in [(Arrow.end, [10, 15, 20]), (.home, [0, 5]), (.right, [10]), (.left, [5])] {
            let (viewer, _) = try openFolder(24, at: 7, pick: { $0 % 5 == 0 })
            viewer.run([.picksOnly])
            XCTAssertEqual(viewer.pipeline.files.map(\.name), [0, 5, 7, 10, 15, 20].map { String(format: "img%02d.jpg", $0) })
            arrow(viewer, to, shift: true)
            XCTAssertEqual(viewer.pipeline.files.count, 5)
            XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].name }, wanted.map { String(format: "img%02d.jpg", $0) })
            viewer.close()
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// Picks only before the folder's tags are read: the photos selected that turn out to be picks are selected, and those that
    /// are not are said to be left out, once.
    func testAFilterBeforeTheTagsAreRead() throws {
        let urls = writeSequence(40, width: 120, height: 80)
        for url in urls.enumerated().filter({ $0.offset % 2 == 0 }).map(\.element) {
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
            guard FileOperations.isPicked(url) else { throw XCTSkip("volume does not store Finder tags") }
        }
        let viewer = try makeViewer(), queue = DispatchQueue(label: "held")
        queue.suspend()
        var isHeld = true
        defer { if isHeld { queue.resume() } }
        viewer.picksReadQueue = queue
        openAndWait(viewer, [urls[0]])
        waitForPhoto(viewer)
        let grid = try openGrid(viewer)
        select(grid, 0...29)
        XCTAssertEqual(selected(viewer).count, 30)
        viewer.run([.picksOnly])
        XCTAssertFalse(toast(viewer).contains("not selected"), "nobody knows yet: \(toast(viewer))")
        queue.resume()
        isHeld = false
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count > 15 && viewer.pipeline.files.count < 40 })
        XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].name },
                       urls[...29].enumerated().filter { $0.offset % 2 == 0 || $0.offset == 29 }.map(\.element.lastPathComponent))
        XCTAssertTrue(toast(viewer).contains("14 "), toast(viewer))
        XCTAssertTrue(toast(viewer).contains("not selected any more"), toast(viewer))
    }

    /// A few photos let go are not worth a word, and never take the place of the many.
    func testAFewDoNotReplaceTheMany() throws {
        let (viewer, grid) = try openFolder(30)
        viewer.run([.selectAgain])
        XCTAssertEqual(toast(viewer), "Nothing was selected before")
        click(grid, 0)
        click(grid, 1, .command)
        hud(viewer).showToast("")
        click(grid, 5)
        XCTAssertEqual(toast(viewer), "", "two are clicked again")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), [0, 1])
        click(grid, 5)
        click(grid, 14, .shift)
        XCTAssertEqual(selected(viewer).count, 10)
        click(grid, 0)
        click(grid, 2, .command)
        click(grid, 3)
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(5...14), "0 and 2, let go last, did not take their place")
    }

    /// Photos a filter leaves out are not selected any more, which is said, and not again once it is off; the way back has
    /// them all. So it has those that went to the Trash, once an undo has brought them back; and none in another folder.
    func testThoseThatLeaveTheSet() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let (viewer, grid) = try openFolder(30, at: 1, pick: { $0 % 5 == 0 })
        click(grid, 13, .shift)
        XCTAssertEqual(selected(viewer), Array(1...13))
        viewer.run([.picksOnly])
        // 0, 1 (it is on screen: the last one clicked), 5, 10 …
        XCTAssertEqual(viewer.pipeline.files.map(\.name).prefix(4), ["img00.jpg", "img05.jpg", "img10.jpg", "img13.jpg"])
        assertSelected(viewer, [1, 2, 3], cursor: 3)
        XCTAssertEqual(toast(viewer), "Picks only: 6 · 10 not selected any more")
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), [1, 2, 3])
        XCTAssertEqual(toast(viewer), "The others selected before are not here")
        viewer.run([.picksOnly])
        XCTAssertEqual(selected(viewer), [5, 10, 13])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...13))

        viewer.confirm = { _, _, _ in true }
        viewer.run([.trash])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 17 })
        XCTAssertEqual(selected(viewer), [])
        viewer.run([.undo])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 30 })
        XCTAssertEqual(selected(viewer), [])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(1...13))

        let other = writeSequence(12, in: root.appendingPathComponent("other", isDirectory: true), width: 120, height: 80)
        openAndWait(viewer, [other[0]])
        viewer.run([.grid])
        if !viewer.gridInFront { viewer.run([.grid]) }
        XCTAssertEqual(selected(viewer), [])
        viewer.run([.selectAgain])
        XCTAssertEqual(toast(viewer), "Nothing was selected before")
    }

    /// The first images of a slow folder can be selected, and stay so when the rest of it comes; all of them cannot, as long as
    /// nobody knows which these are.
    func testAFolderStillListing() throws {
        let first = writeSequence(5, in: root.appendingPathComponent("a", isDirectory: true), prefix: "a", width: 120, height: 80)
        writeSequence(6, in: root.appendingPathComponent("b", isDirectory: true), prefix: "b", width: 120, height: 80)
        let viewer = try makeViewer()
        let hold = ListingHold(viewer)
        viewer.open([first[0].deletingLastPathComponent(), root.appendingPathComponent("b", isDirectory: true)])
        XCTAssertTrue(spin(30) { viewer.displayedFile?.url == first[0] })
        XCTAssertTrue(viewer.isListingPendingForTests)
        let grid = try openGrid(viewer)
        click(grid, 2, .shift)
        assertSelected(viewer, [0, 1, 2], cursor: 2)
        for action in [Action.selectAll, .selectInvert] {
            viewer.run([action])
            XCTAssertEqual(toast(viewer), "Still listing the folders")
        }
        hold.release()
        XCTAssertTrue(spin(30) { !viewer.isListingPendingForTests })
        drainMainQueue()
        XCTAssertEqual(viewer.pipeline.files.count, 11)
        assertSelected(viewer, [0, 1, 2], cursor: 2)
    }

    // MARK: Escape and closing

    /// Escape stops the work that runs, then lets go of the selection, then closes the grid; held down it does one of these.
    func testEscape() throws {
        let (viewer, grid) = try openFolder(12)
        click(grid, 2, .shift)
        viewer.run([.batch(.selected, .exec("sleep 30"))])
        XCTAssertTrue(viewer.isRunningFileOperation)
        escape(viewer)
        XCTAssertEqual(toast(viewer), "Stopping…")
        XCTAssertEqual(selected(viewer), [0, 1, 2])
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation })
        escape(viewer)
        XCTAssertEqual(selected(viewer), [])
        XCTAssertTrue(viewer.gridInFront)
        key(viewer, kVK_Escape, "\u{1b}", isRepeat: true)
        XCTAssertTrue(viewer.gridInFront, "still held")
        escape(viewer)
        XCTAssertFalse(viewer.gridInFront)
    }

    // MARK: The number selected

    /// The title says it once the selection rests, and nothing of it while a rectangle is drawn; the box in the grid at once,
    /// in the size of `[hud] font_size`, whole in the smallest window.
    func testTheNumberSelected() throws {
        let (viewer, grid) = try openFolder(15, toml: "[hud]\nfont_size = 36\n")
        click(grid, 2, .shift)
        XCTAssertTrue(spin(10) { grid.window?.subtitle == "3 of 15 · 3 selected" })
        mouse(grid, .leftMouseDown, at: CGPoint(x: 5, y: 10))
        mouse(grid, .leftMouseDragged, at: middle(grid, 6))
        XCTAssertEqual(countText(grid), "4 selected")
        XCTAssertFalse(spin(0.4) { grid.window?.subtitle != "3 of 15 · 3 selected" }, "while it is drawn")
        mouse(grid, .leftMouseUp, at: middle(grid, 6))
        XCTAssertTrue(spin(10) { grid.window?.subtitle == "3 of 15 · 4 selected" })
        XCTAssertGreaterThan(grid.count.box.frame.height, 40)
        grid.window?.setContentSize(grid.window?.contentMinSize ?? .zero)
        viewer.run([.selectAll])
        let box = grid.count.box.frame
        XCTAssertTrue(grid.host.bounds.contains(box), "\(box) in \(grid.host.bounds)")
        XCTAssertEqual(countText(grid), "15 selected")
    }

    /// All of many photos in the turn of the key: only the rows in view are painted again.
    func testAllOfManyPaintsWhatIsInView() throws {
        let (viewer, grid) = try openFolder(400)
        XCTAssertTrue(spin(20) { grid.tiles.loader.pendingCount == 0 })
        drainMainQueue()
        let painted = grid.tiles.stats.painted
        viewer.run([.selectAll])
        assertSelected(viewer, Array(0..<400), cursor: 0)
        drainMainQueue()
        XCTAssertLessThanOrEqual(grid.tiles.stats.painted - painted, 12, "of 80 rows")
    }

    /// VoiceOver is told the number once it rests, by the toast if there is one, and a photo says that it is selected.
    func testVoiceOverIsToldTheNumber() throws {
        let (viewer, grid) = try openFolder(15)
        var said: [String] = []
        viewer.setVoiceOver(true) { if case .announcement(let text) = $0 { said.append(text) } }
        func focused() -> String? { (grid.page.accessibilityFocusedUIElement as? GridElement)?.accessibilityValue() as? String }
        click(grid, 3, .shift)
        XCTAssertTrue(spin(10) { said.contains { $0.hasPrefix("4 selected") } }, "\(said)")
        XCTAssertEqual(focused(), "selected, 4 of 15")
        said = []
        click(grid, 5)
        XCTAssertTrue(spin(10) { said.contains { $0.hasPrefix("Nothing selected") } }, "\(said)")
        XCTAssertEqual(focused(), "6 of 15")
        viewer.run([.selectAll])
        XCTAssertTrue(spin(10) { said.contains { $0.hasPrefix("15 selected") } }, "\(said)")
        said = []
        viewer.run([.selectNone])
        XCTAssertTrue(spin(10) { said.contains { $0.hasPrefix("15 photos deselected") } }, "\(said)")
        XCTAssertFalse(spin(0.6) { said.contains { $0.contains("Nothing selected") } }, "said twice: \(said)")
    }
}
