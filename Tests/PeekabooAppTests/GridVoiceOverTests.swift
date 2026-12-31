import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// What the thumbnail grid tells VoiceOver (#115) on a headless viewer: a list of the photos in view, made when it is asked for,
/// and what is said once the keys, or a scroll, pause. VoiceOver itself is never on, as in `VoiceOverTests`.
final class GridVoiceOverTests: GridMouseCase {
    private var events: [VoiceOver.Event] = []
    private var said: [String] {
        events.compactMap { if case .announcement(let text) = $0 { return text } else { return nil } }
    }
    private var layouts: Int { events.count { $0 == .layoutChanged } }

    private func photos(_ grid: GridWindowController) -> [GridElement] { grid.page.accessibilityChildren() as? [GridElement] ?? [] }
    private func value(_ element: NSAccessibilityProtocol) -> String? { element.accessibilityValue() as? String }

    private func scroll(_ grid: GridWindowController, to y: CGFloat) {
        grid.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        grid.scroll.reflectScrolledClipView(grid.scroll.contentView)
    }

    private var focuses: Int { events.count { $0 == .focusMoved } }

    @discardableResult
    private func turnOn(_ viewer: ViewerWindowController) throws -> VoiceOver {
        viewer.setVoiceOver(true) { [weak self] in self?.events.append($0) }
        return try XCTUnwrap(property(viewer, "voiceOver"))
    }

    /// Until `event` is told, and long enough for anything that would come after it.
    private func wait(for event: @escaping (VoiceOver.Event) -> Bool, line: UInt = #line) {
        XCTAssertTrue(spin(20) { self.events.contains(where: event) }, "it was not told", line: line)
        spin(0.5)
    }

    /// The elements are the photos in view, in their order, each where its cell is on screen.
    private func assertInPlace(_ grid: GridWindowController, _ message: String = "", line: UInt = #line) {
        let photos = photos(grid), layout = grid.tiles.layout, clip = grid.scroll.contentView.bounds
        let rows = layout.tiles(in: clip), first = layout.photos(on: rows.lowerBound).lowerBound
        let last = layout.photos(on: rows.upperBound - 1).upperBound
        XCTAssertEqual(photos.map(\.photo), Array(grid.tiles.files()[first..<last]), message, line: line)
        guard let window = grid.window else { return }
        for (i, element) in photos.enumerated() {
            let cell = layout.frame(of: first + i)
            let onScreen = window.convertToScreen(grid.host.convert(cell.offsetBy(dx: 0, dy: -clip.minY + grid.scroll.frame.minY), to: nil))
            XCTAssertEqual(element.accessibilityFrame(), onScreen, "\(message) \(element.photo.name)", line: line)
        }
    }

    // MARK: Elements

    /// The page is a list of the photos in view, each an image with its name, its position, marks and burst in the words of the
    /// viewer's own. What changes is read as it is then, with nothing told to it.
    func testThePageIsAListOfThePhotosInView() throws {
        let (viewer, grid) = try openFolder(60, at: 1, pick: { $0 == 6 })
        XCTAssertTrue(grid.page.isAccessibilityElement())
        XCTAssertEqual(grid.page.accessibilityRole(), .list)
        XCTAssertEqual(grid.page.accessibilityLabel(), "Photos")
        let photos = photos(grid)
        XCTAssertEqual(photos.count, 15)
        XCTAssertEqual(photos.map { $0.accessibilityRole() }, Array(repeating: .image, count: 15))
        XCTAssertEqual(photos[6].accessibilityLabel(), "img06.jpg")
        XCTAssertTrue(spin(20) { self.value(photos[6]) == "7 of 60, Pick" }, value(photos[6]) ?? "nothing")
        XCTAssertFalse(photos[6].isAccessibilitySelected())
        click(grid, 6)
        click(grid, 8, .command)
        XCTAssertEqual(value(photos[6]), "selected, 7 of 60, Pick")
        XCTAssertTrue(photos[6].isAccessibilitySelected())
        XCTAssertEqual(value(photos[7]), "8 of 60")
        XCTAssertEqual((grid.page.accessibilitySelectedChildren() as? [GridElement])?.map(\.photo.name), ["img06.jpg", "img08.jpg"])
        // The words of the photo on screen are those of its cell.
        XCTAssertEqual(viewer.viewer(try XCTUnwrap(property(viewer, "viewerView")), photoIn: nil),
                       PhotoInWords(name: "img08.jpg", state: "selected, 9 of 60"))
        XCTAssertEqual(value(photos[8]), "selected, 9 of 60")
        // With the viewer in front too: what is selected is said of the cells.
        viewer.run([.grid])
        XCTAssertEqual(value(photos[8]), "selected, 9 of 60")
        // From the window VoiceOver comes to the page, whose photo with the border has the focus.
        let found = NSAccessibility.unignoredChildren(from: [try XCTUnwrap(grid.window?.contentView)])
        XCTAssertTrue((found.first as? NSScrollView)?.accessibilityChildren()?.contains { $0 as? NSView === grid.page } == true, "\(found)")
    }

    /// Wherever the page was scrolled to and whatever the size of the cells, each element is where its cell is; a photo that stays in
    /// view keeps its element, and what is out of view has none.
    func testTheElementsAreWhereTheCellsAre() throws {
        let (viewer, grid) = try openFolder(200)
        assertInPlace(grid, "at the top")
        let before = photos(grid)
        scroll(grid, to: 243)
        assertInPlace(grid, "scrolled")
        let after = photos(grid)
        XCTAssertTrue(before[5] === after[0], "the same photo")
        XCTAssertTrue(photos(grid)[0] === after[0], "nothing changed")
        for action in [Action.zoomOut, .zoomIn, .zoomIn, .zoomIn, .zoomFit] {
            viewer.run([action])
            assertInPlace(grid, action.id)
        }
        viewer.run([.zoomOut])
        viewer.run([.last])
        assertInPlace(grid, "at the end")
        XCTAssertEqual(photos(grid).last?.photo.name, "img199.jpg")
        grid.window?.setContentSize(NSSize(width: 500, height: 300))
        assertInPlace(grid, "in a smaller window")
    }

    /// The focus is the border's. A press puts the border on the photo, which the viewer shows, and lets no photo go that is
    /// selected; the point on a photo is its element's, the ground the page's. A photo that has gone does nothing.
    func testTheFocusAndAPress() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let (viewer, grid) = try openFolder(60, at: 1)
        let window = try XCTUnwrap(grid.window)
        XCTAssertEqual((window.accessibilityFocusedUIElement as? GridElement)?.photo.name, "img01.jpg")
        XCTAssertEqual(photos(grid).filter { $0.isAccessibilityFocused() }.map(\.photo.name), ["img01.jpg"])
        select(grid, 3...5)
        let pressed = photos(grid)[7]
        XCTAssertTrue(pressed.accessibilityPerformPress())
        assertSelected(viewer, [3, 4, 5], cursor: 7)
        XCTAssertTrue(grid.page.accessibilityFocusedUIElement as? GridElement === pressed)
        func onScreen(_ point: CGPoint) -> CGPoint { window.convertPoint(toScreen: grid.page.convert(point, to: nil)) }
        XCTAssertTrue(grid.page.accessibilityHitTest(onScreen(middle(grid, 7))) as? GridElement === pressed)
        XCTAssertTrue(grid.page.accessibilityHitTest(onScreen(CGPoint(x: 870, y: 100))) as? NSView === grid.page)
        // Out of view the border has no element.
        scroll(grid, to: 1200)
        XCTAssertTrue(grid.page.accessibilityFocusedUIElement as? NSView === grid.page)
        scroll(grid, to: 0)
        viewer.run([.selectNone])
        viewer.run([.trash])
        XCTAssertFalse(pressed.accessibilityPerformPress())
        XCTAssertFalse(pressed.accessibilityPerformShowMenu())
        XCTAssertNil(value(pressed))
        XCTAssertEqual(pressed.accessibilityFrame(), .zero)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img08.jpg")
    }

    /// The grid is closed: its page keeps no element, nor the photo of one.
    func testTheElementsGoWithTheGrid() throws {
        let (viewer, grid) = try openFolder(60)
        XCTAssertEqual(photos(grid).count, 15)
        grid.close()
        XCTAssertEqual((property(grid.page, "elements") as [GridElement]?)?.count, 0)
        viewer.run([.grid])
        assertInPlace(grid, "opened again")
    }

    /// A photo with several Finder colours has them all in its words, as in its cell, before it was ever on screen and after that:
    /// Finder itself counts one of them.
    func testSeveralColours() throws {
        let urls = writeSequence(6, width: 120, height: 80), names = FileTags.labelNames
        for (photo, numbers) in [(2, [6, 1]), (3, [6, 1, 2]), (4, [2])] {
            let colors = Dictionary(uniqueKeysWithValues: numbers.map { (names[$0], $0) })
            try FileOperations.write(.init(names: numbers.map { names[$0] }, label: numbers[numbers.count - 1], colors: colors),
                                     to: urls[photo])
        }
        guard FileOperations.tags(of: urls[4]).names == [names[2]] else { throw XCTSkip("volume does not store Finder tags") }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[0]])
        waitForPhoto(viewer)
        XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false })
        let grid = try openGrid(viewer), all = photos(grid)
        let words = [2: "3 of 6, labels \(names[6]) and \(names[1])", 3: "4 of 6, labels \(names[6]), \(names[2]) and \(names[1])",
                     4: "5 of 6, label \(names[2])", 5: "6 of 6"]
        for (photo, words) in words { XCTAssertEqual(value(all[photo]), words, "never on screen") }
        for (photo, words) in words.sorted(by: { $0.key < $1.key }) {
            viewer.run([.jump(photo - viewer.pipeline.index)])
            waitForPhoto(viewer)
            XCTAssertTrue(spin(20) { (self.property(viewer, "tags") as [URL: FileTags]?)?[urls[photo]] != nil })
            XCTAssertEqual(value(all[photo]), words, "on screen")
        }
    }

    /// Its context menu is the photo's, at its cell, however flat the picture is.
    func testTheContextMenu() throws {
        let (viewer, grid) = try openFolder(12)
        var shown: [(title: String, at: CGPoint)] = []
        grid.page.popUpMenu = { menu, point, _ in shown.append((menu.title, point)) }
        XCTAssertTrue(photos(grid)[6].accessibilityPerformShowMenu())
        XCTAssertTrue(shown.isEmpty, "VoiceOver waits for the answer, and the menu for its turn")
        XCTAssertTrue(spin(20) { !shown.isEmpty })
        XCTAssertEqual(shown.map(\.title), ["img06.jpg"])
        XCTAssertTrue(grid.tiles.layout.frame(of: 6).contains(try XCTUnwrap(shown.first?.at)))
        assertSelected(viewer, [], cursor: 6)
        for photo in [CGSize(width: 9000, height: 100), CGSize(width: 100, height: 9000)] {
            let style = TileStyle.grid(side: 160), cell = CGRect(x: 0, y: 0, width: 160, height: 160)
            XCTAssertTrue(style.caption.contains(CGPoint(x: cell.midX, y: cell.maxY - 16)), "\(photo)")
        }
    }

    /// A folder without photos: the page says what the viewer does.
    func testAnEmptyFolder() throws {
        let viewer = try makeViewer()
        viewer.open([folder])
        XCTAssertTrue(spin(20) { self.hud(viewer).messageText != nil })
        let message = try XCTUnwrap(hud(viewer).messageText)
        viewer.run([.grid])
        let grid = try XCTUnwrap(viewer.grid)
        XCTAssertEqual(grid.page.accessibilityLabel(), VoiceOver.words(message, star: "★"))
        XCTAssertEqual(photos(grid).count, 0)
        XCTAssertTrue(grid.page.accessibilityFocusedUIElement as? NSView === grid.page)
    }

    // MARK: What is said

    /// A step is said once it rests, by the photo's words; a mark on those selected and their number by what the toast says; and a
    /// page that others came into view on is told once it stands, with nothing said. VoiceOver's cursor is taken to the photo that a
    /// step ended on, before its words.
    func testWhatIsSaidAtAPause() throws {
        let (viewer, grid) = try openFolder(200)
        let voiceOver = try turnOn(viewer), quietTime = voiceOver.quietTime
        defer { viewer.setVoiceOver(false) }
        arrow(viewer, .down)
        arrow(viewer, .right)
        wait { $0 != .focusMoved }
        XCTAssertEqual(events, [.focusMoved, .announcement("img06.jpg, 7 of 200")], "the same photos are in view")

        // (A busy Mac may take long for a step of a scroll.)
        voiceOver.quietTime = 5
        events = []
        for y in stride(from: 40, through: 1200, by: 40) {
            scroll(grid, to: CGFloat(y))
            spin(0.01)
        }
        XCTAssertEqual(events, [], "told while it scrolls")
        wait { $0 == .layoutChanged }
        XCTAssertEqual(events, [.layoutChanged])
        voiceOver.quietTime = quietTime
        events = []
        viewer.run([.zoomIn])
        wait { $0 == .layoutChanged }
        XCTAssertEqual(events, [.layoutChanged], "cells of another size")

        events = []
        viewer.run([.zoomOut])
        scroll(grid, to: 0)
        wait { $0 == .layoutChanged }
        XCTAssertEqual(layouts, 1)
        XCTAssertEqual(focuses, 0, "the border did not move")
        events = []
        click(grid, 2)
        click(grid, 4, .command)
        XCTAssertTrue(spin(20) { self.said.contains { $0.contains("2 selected") } }, "\(said)")
        XCTAssertEqual(events.first, .focusMoved)
        viewer.run([.rate(3)])
        XCTAssertTrue(spin(20) { self.said.contains { $0.contains("3 stars on 2 photos") } }, "\(said)")
        // In the viewer there is one photo, and no focus to move.
        events = []
        viewer.run([.grid])
        viewer.run([.next])
        wait { if case .announcement = $0 { return true } else { return false } }
        XCTAssertEqual(focuses, 0)
        viewer.run([.next])
        viewer.run([.grid])
        wait { $0 == .focusMoved }
        XCTAssertEqual(focuses, 1)
    }

    /// Nothing of it is made for nobody: no element, and no word of a photo, by the steps, a scroll, a mark and another size.
    func testNobodyAsksAndNothingIsMade() throws {
        let (viewer, grid) = try openFolder(200)
        var asked = 0
        let words = try XCTUnwrap(grid.page.inWords), cell = try XCTUnwrap(grid.page.cell)
        grid.page.inWords = { asked += 1; return words($0) }
        grid.page.cell = { asked += 1; return cell($0) }
        arrow(viewer, .down)
        scroll(grid, to: 900)
        viewer.run([.zoomIn])
        viewer.run([.flag("pick")])
        spin(0.5)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual((property(grid.page, "elements") as [GridElement]?)?.count, 0)
        XCTAssertNotNil(value(photos(grid)[0]))
        XCTAssertEqual(asked, 1, "one word asked for, one made")
    }
}
