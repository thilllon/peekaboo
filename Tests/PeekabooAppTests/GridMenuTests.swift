import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The context menu of the thumbnail grid (#115) on a headless viewer: which photos it is about, that its items are done to these
/// and to no other, and which of them can be chosen. No menu is ever shown. The Trash is a folder of the test's.
final class GridMenuTests: GridMouseCase {
    private let gate = DispatchSemaphore(value: 0)
    private var isHeld = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        letGo()
        FileOperations.trashFolder = nil
        FileOperations.beforeTagging = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func menu(_ grid: GridWindowController, at point: CGPoint, _ type: NSEvent.EventType = .rightMouseDown,
                      _ flags: NSEvent.ModifierFlags = []) -> NSMenu? {
        grid.page.menu(for: NSEvent.mouseEvent(
            with: type, location: grid.page.convert(point, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: grid.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }

    private func menu(_ grid: GridWindowController, on photo: Int, line: UInt = #line) throws -> NSMenu {
        try XCTUnwrap(menu(grid, at: middle(grid, photo)), "no menu", line: line)
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }

    /// The items, of the submenus too, and whether each can be chosen.
    private func enabled(_ menu: NSMenu) -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: menu.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }.map { ($0.title, $0.isEnabled) })
    }

    private func choose(_ title: String, in menu: NSMenu, of submenu: String? = nil, line: UInt = #line) throws {
        let menu = try submenu.map { name in try XCTUnwrap(menu.items.first { $0.title == name }?.submenu, line: line) } ?? menu
        let place = menu.indexOfItem(withTitle: title)
        guard place >= 0 else { return XCTFail("no \(title) in \(titles(menu))", line: line) }
        menu.performActionForItem(at: place)
    }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests }, "it did not end", line: line)
        drainMainQueue(line: line)
    }

    private func select(_ grid: GridWindowController, _ photos: [Int]) {
        click(grid, photos[0])
        for photo in photos.dropFirst() { click(grid, photo, .command) }
    }

    private func rejected(_ urls: [URL]) -> [Int] {
        urls.indices.filter { FileOperations.tags(of: urls[$0]).names.contains("Reject") }
    }

    private func letGo() {
        if isHeld { gate.signal() }
        isHeld = false
    }

    // MARK: What it is about

    /// With nothing selected the photo clicked gets the border, as at a click, and the menu is the viewer's for that photo: the same
    /// items with the same keys, its marks checked. What is chosen is done to it alone, and the grid stays in front.
    func testTheMenuOfAPhoto() throws {
        let (viewer, grid) = try openFolder(12, pick: { $0 == 6 })
        let urls = viewer.pipeline.files.map(\.url)
        let menu = try menu(grid, on: 6)
        assertSelected(viewer, [], cursor: 6)
        XCTAssertEqual(menu.title, "img06.jpg")
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        viewer.run([.grid])
        waitForPhoto(viewer)
        let viewers = try XCTUnwrap(viewer.viewer(view, menuAt: CGPoint(x: view.bounds.midX, y: view.bounds.midY)))
        XCTAssertEqual(titles(menu), titles(viewers))
        XCTAssertEqual(menu.items.map(\.keyEquivalent), viewers.items.map(\.keyEquivalent))
        XCTAssertEqual(menu.items.first { $0.title == "Move to Trash" }?.keyEquivalent, "\u{8}")
        for menu in [menu, viewers] {
            XCTAssertEqual(menu.items.first { $0.title == "Flag" }?.submenu?.items.map(\.state), [.on, .off, .off])
            XCTAssertEqual(Set(enabled(menu).values), [true])
        }
        // Opened while the grid was in front, it is the grid's still.
        try choose("Reject", in: menu, of: "Flag")
        XCTAssertTrue(viewer.gridInFront)
        done(viewer)
        XCTAssertEqual(rejected(urls), [6])
        XCTAssertTrue(toast(viewer).contains("Reject"), toast(viewer))
    }

    /// On one of the photos selected it is about all of them, and says how many: the border stays, nothing is checked, and what is
    /// chosen is done to each.
    func testTheMenuOfThoseSelected() throws {
        let (viewer, grid) = try openFolder(12, pick: { $0 == 5 })
        let urls = viewer.pipeline.files.map(\.url)
        select(grid, [2, 5, 7])
        let menu = try menu(grid, on: 5)
        assertSelected(viewer, [2, 5, 7], cursor: 7)
        XCTAssertEqual(menu.items.first?.isSectionHeader, true)
        XCTAssertEqual(titles(menu).first, "3 photos selected")
        for title in ["Rating", "Label", "Flag"] {
            XCTAssertEqual(menu.items.first { $0.title == title }?.submenu?.items.contains { $0.state == .on }, false, title)
        }
        XCTAssertEqual(Set(enabled(menu).values), [true])
        try choose("Reject", in: menu, of: "Flag")
        done(viewer)
        XCTAssertEqual(rejected(urls), [2, 5, 7])
        assertSelected(viewer, [2, 5, 7], cursor: 7)
        var asked: [String] = []
        viewer.confirm = { message, _, _ in
            asked.append(message)
            return true
        }
        try choose("Move to Trash", in: menu)
        done(viewer)
        XCTAssertEqual(asked, ["Move 3 photos to the Trash?"])
        XCTAssertEqual(viewer.pipeline.files.map(\.url), [0, 1, 3, 4, 6, 8, 9, 10, 11].map { urls[$0] })

        // Of one alone its marks are checked, and it says still that it is about what is selected, not about the border.
        select(grid, [3])
        click(grid, 0, .command)
        click(grid, 3, .command)
        assertSelected(viewer, [0], cursor: 3)
        let one = try self.menu(grid, on: 0)
        XCTAssertEqual(titles(one).first, "1 photo selected")
        XCTAssertEqual(one.items.first?.isSectionHeader, true)
        XCTAssertEqual(one.title, "img00.jpg")
        XCTAssertEqual(one.items.first { $0.title == "Flag" }?.submenu?.items.map(\.state), [.off, .off, .on])
        try choose("Reject", in: one, of: "Flag")
        done(viewer)
        XCTAssertEqual(rejected([urls[0], urls[4]]), [0], "the one selected, not the one with the border")
    }

    /// Another photo than those selected gets the border and is what the menu is about, by its name: the others stay selected and are
    /// left alone.
    func testTheMenuOfAPhotoBesideThoseSelected() throws {
        let (viewer, grid) = try openFolder(12)
        let urls = viewer.pipeline.files.map(\.url)
        select(grid, [2, 5])
        let menu = try menu(grid, on: 8)
        assertSelected(viewer, [2, 5], cursor: 8)
        XCTAssertEqual(titles(menu).first, "Only img08.jpg")
        viewer.confirm = { message, _, _ in
            XCTFail(message)
            return false
        }
        try choose("Move to Trash", in: menu)
        done(viewer)
        XCTAssertEqual(viewer.pipeline.files.map(\.url), urls.filter { $0 != urls[8] })
        XCTAssertEqual(selected(viewer), [2, 5])
    }

    /// The ground between the photos has no menu, nor has the page while a rectangle is drawn; a click with Control asks for the
    /// menu and is no click.
    func testWhereThereIsNoMenu() throws {
        let (viewer, grid) = try openFolder(12)
        select(grid, [2, 5])
        let cell = grid.tiles.layout.frame(of: 6)
        for point in [CGPoint(x: cell.minX + 2, y: cell.midY), CGPoint(x: cell.midX, y: cell.minY + 2), CGPoint(x: 870, y: 400), middle(grid, 13)] {
            XCTAssertNil(menu(grid, at: point), "\(point)")
        }
        assertSelected(viewer, [2, 5], cursor: 5)
        XCTAssertNotNil(menu(grid, at: middle(grid, 6), .leftMouseDown, .control))
        mouse(grid, .leftMouseDown, at: CGPoint(x: 870, y: 400), .control)
        mouse(grid, .leftMouseUp, at: CGPoint(x: 870, y: 400), .control)
        assertSelected(viewer, [2, 5], cursor: 6)

        mouse(grid, .leftMouseDown, at: CGPoint(x: 870, y: 470))
        mouse(grid, .leftMouseDragged, at: middle(grid, 8))
        XCTAssertTrue(grid.page.isDrawing)
        XCTAssertNil(menu(grid, at: middle(grid, 8)))
        mouse(grid, .leftMouseUp, at: middle(grid, 8))
        XCTAssertNotNil(menu(grid, at: middle(grid, 8)))
    }

    /// The key that asks for a menu (macOS 15) is a key of the grid: it means the photos selected, else the one with the border.
    /// The menu is beside a photo that it is about, which comes into view: the border's, or the selected one nearest to that.
    func testTheMenuAKeyAsksFor() throws {
        let (viewer, grid) = try openFolder(60)
        XCTAssertTrue(grid.window?.firstResponder === grid.page)
        XCTAssertEqual(grid.page.onMenu?(nil)?.title, "img00.jpg")
        grid.scroll.contentView.scroll(to: CGPoint(x: 0, y: 1200))
        XCTAssertFalse(grid.shows(0))
        XCTAssertEqual(grid.page.onMenuKey?(), grid.tiles.layout.frame(of: 0))
        XCTAssertTrue(grid.shows(0))
        select(grid, [2, 5])
        click(grid, 5, .command)
        assertSelected(viewer, [2], cursor: 5)
        XCTAssertEqual(grid.page.onMenu?(nil)?.title, "img02.jpg")
        XCTAssertEqual(grid.page.onMenu?(nil).map(titles)?.first, "1 photo selected")
        XCTAssertEqual(grid.page.onMenuKey?(), grid.tiles.layout.frame(of: 2))
        click(grid, 6, .command)
        XCTAssertEqual(grid.page.onMenu?(nil)?.title, "2 photos selected")
        XCTAssertEqual(grid.page.onMenuKey?(), grid.tiles.layout.frame(of: 6))
        for photo in [40, 55, 55] {
            grid.scroll.contentView.scroll(to: CGPoint(x: 0, y: grid.tiles.layout.frame(of: photo).minY))
            click(grid, photo, .command)
        }
        assertSelected(viewer, [2, 6, 40], cursor: 55)
        grid.scroll.contentView.scroll(to: .zero)
        XCTAssertEqual(grid.page.onMenuKey?(), grid.tiles.layout.frame(of: 40))
        XCTAssertTrue(grid.shows(40))
        XCTAssertFalse(grid.shows(55))
        var shared: [CGPoint] = []
        viewer.showSharePicker = { _, area, _ in shared.append(area.origin) }
        try choose("Share…", in: try XCTUnwrap(grid.page.onMenu?(nil)))
        XCTAssertTrue(spin(20) { !shared.isEmpty })
        XCTAssertEqual(shared, [grid.host.convert(grid.tiles.layout.frame(of: 40).origin, from: grid.page)])
        if #available(macOS 15, *) {
            XCTAssertTrue(grid.page.selectionAnchorRect.isNull, "nothing asked")
        }
    }

    // MARK: Its items

    /// A menu that is still open when another photo comes on screen, or when others are selected, does nothing to either.
    func testAMenuOfOtherPhotosDoesNothing() throws {
        let (viewer, grid) = try openFolder(12)
        let urls = viewer.pipeline.files.map(\.url)
        let one = try menu(grid, on: 3)
        viewer.run([.next])
        try choose("Move to Trash", in: one)
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertEqual(toast(viewer), "Nothing done: another photo is on screen now")

        select(grid, [2, 5, 7])
        let several = try menu(grid, on: 5)
        click(grid, 5, .command)
        viewer.confirm = { message, _, _ in
            XCTFail(message)
            return false
        }
        try choose("Move to Trash", in: several)
        try choose("Reject", in: several, of: "Flag")
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertEqual(toast(viewer), "Nothing done: other photos are selected now")
        click(grid, 5, .command)
        try choose("Reject", in: several, of: "Flag")
        done(viewer)
        XCTAssertEqual(rejected(urls), [2, 5, 7], "they are the same again")
    }

    /// While a batch runs, what would have to wait for it cannot be chosen, on the photos selected as on one of them: the others
    /// can. Nor can what needs a picture of photos none of which can be opened; Copy Image copies the file then.
    func testWhatWorksCanBeChosen() throws {
        let (viewer, grid) = try openFolder(12)
        select(grid, [2, 5, 7])
        isHeld = true
        let once = Locked(true), gate = gate, reached = DispatchSemaphore(value: 0)
        FileOperations.beforeTagging = { _ in
            guard !Thread.isMainThread else { return }
            var isFirst = false
            once.mutate { (isFirst, $0) = ($0, false) }
            guard isFirst else { return }
            reached.signal()
            _ = gate.wait(timeout: .now() + 60)
        }
        viewer.run([.rate(3)])
        XCTAssertTrue(spin(20) { reached.wait(timeout: .now()) == .success })
        let free: Set = ["Open With…", "Reveal in Finder", "Share…", "Copy Image", "Copy Path", "Copy Name"]
        let changing: Set = ["Print…", "Move to…", "Copy to…", "Export…", "Rating", "Label", "Flag", "Move to Trash"]
        let busy = enabled(try menu(grid, on: 5))
        XCTAssertEqual(Set(busy.filter(\.value).keys), free)
        XCTAssertEqual(Set(busy.filter { !$0.value }.keys), changing)
        letGo()
        done(viewer)
        XCTAssertEqual(Set(enabled(try menu(grid, on: 5)).values), [true])

        let broken = folder.appendingPathComponent("broken.jpg")
        try Data("no picture".utf8).write(to: broken)
        viewer.run([.selectNone])
        XCTAssertTrue(spin(30) { viewer.pipeline.files.contains { $0.name == "broken.jpg" } })
        viewer.run([.first])
        XCTAssertTrue(spin(30) { self.hud(viewer).messageText?.hasPrefix("Cannot open") == true })
        let place = try XCTUnwrap(viewer.pipeline.files.firstIndex { $0.name == "broken.jpg" })
        let menu = enabled(try menu(grid, on: place))
        XCTAssertEqual(Set(menu.filter { !$0.value }.keys), ["Print…", "Export…"])
        // Selected it is no other, and with one that can be opened there is something to print.
        click(grid, place + 1)
        click(grid, place, .command)
        click(grid, place + 1, .command)
        XCTAssertEqual(selected(viewer), [place])
        XCTAssertEqual(Set(enabled(try self.menu(grid, on: place)).filter { !$0.value }.keys), ["Print…", "Export…"])
        click(grid, place + 1, .command)
        XCTAssertEqual(Set(enabled(try self.menu(grid, on: place)).values), [true])
    }

    /// Share… shows its picker at the click, for one photo and for those selected, whatever the page was scrolled to. A menu of the
    /// grid that was opened while the viewer was in front brings the grid there.
    func testShareAtTheClick() throws {
        let (viewer, grid) = try openFolder(60)
        var shared: [(urls: [URL], at: CGPoint, view: NSView)] = []
        viewer.showSharePicker = { shared.append(($0, $1.origin, $2)) }
        let urls = viewer.pipeline.files.map(\.url)
        grid.scroll.contentView.scroll(to: CGPoint(x: 0, y: 160))
        let menu = try menu(grid, on: 11), point = grid.host.convert(middle(grid, 11), from: grid.page)
        viewer.run([.grid])
        XCTAssertFalse(viewer.gridInFront)
        try choose("Share…", in: menu)
        XCTAssertTrue(viewer.gridInFront)
        XCTAssertEqual(shared.map(\.urls), [[urls[11]]])
        XCTAssertEqual(shared.last?.at, point)
        XCTAssertTrue(shared.last?.view === grid.host)

        select(grid, [11, 13])
        try choose("Share…", in: try self.menu(grid, on: 11))
        XCTAssertTrue(spin(20) { shared.count == 2 })
        XCTAssertEqual(shared.last?.urls, [urls[11], urls[13]])
        XCTAssertEqual(shared.last?.at, point)
        // The next one is asked for by a key: not at that click.
        viewer.run([.share])
        XCTAssertTrue(spin(20) { shared.count == 3 })
        XCTAssertNotEqual(shared.last?.at, point)
    }
}
