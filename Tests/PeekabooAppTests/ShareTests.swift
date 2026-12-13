import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Sharing (#122), on a headless viewer: `file.share` hands the photo on screen to the share picker and
/// `file.share_picks` every pick of the browsing set; an ⌥-drag drags the photo out of the window as a file, without
/// panning or moving the window; a right-click makes the context menu of file actions and marks. The picker, the drag
/// and the menu are only built and inspected here: none is shown or begun.
final class ShareTests: ViewerTestCase {
    private struct Shared { let urls: [URL]; let rect: NSRect; let view: NSView }

    /// What the viewer hands to the share picker from now on.
    private func sharing(_ viewer: ViewerWindowController) -> () -> [Shared] {
        var shared: [Shared] = []
        viewer.showSharePicker = { urls, rect, view in shared.append(Shared(urls: urls, rect: rect, view: view)) }
        return { shared }
    }

    private func viewerView(_ viewer: ViewerWindowController) -> ViewerView {
        let view: ViewerView? = property(viewer, "viewerView")
        return view!
    }

    /// Flag `urls` Pick on disk, as `meta.flag:pick` does; skips the test where the volume stores no Finder tags.
    private func pick(_ urls: [URL]) throws {
        for url in urls { try FileOperations.write(FileOperations.Tags(names: [FileOperations.pickTag]), to: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    /// Until the folder's tags are read.
    private func waitForTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }
        XCTAssertTrue(read, "the folder's tags were not read", line: line)
    }

    private func mouse(_ type: NSEvent.EventType, _ viewer: ViewerWindowController, at point: CGPoint,
                       modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        let view = viewerView(viewer)
        return NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: modifiers,
                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: viewer.window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                                  clickCount: 1, pressure: 1)!
    }

    /// ⇧⌘S (and File › Share…) shares the photo on screen, from the viewer view; the default keymap binds it.
    func testShareHandsThePhotoOnScreenToThePicker() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[1]])
        let shared = sharing(viewer)
        viewer.perform(.share)
        XCTAssertEqual(shared().map(\.urls), [[urls[1]]])
        XCTAssertTrue(shared().first?.view === viewerView(viewer))
        XCTAssertTrue(shared().first.map { viewerView(viewer).bounds.contains($0.rect.origin) } ?? false)
        XCTAssertEqual(Keymap.default.resolve(try KeyChord.parseSequence("cmd+shift+s"), context: .normal),
                       .actions([.share]))
        XCTAssertEqual(Action(id: "file.share"), .share)
        XCTAssertEqual(Action(id: "file.share_picks"), .sharePicks)
        XCTAssertEqual(Action.sharePicks.id, "file.share_picks")
    }

    /// Every pick of the browsing set, in its order, whichever photo is on screen; none: a toast, and no picker.
    func testSharePicksHandsEveryPickToThePicker() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        let shared = sharing(viewer)
        viewer.perform(.sharePicks)
        XCTAssertEqual(shared().count, 0)
        XCTAssertEqual(toastText(viewer), "No picks: P picks the photo on screen")

        viewer.window?.close()
        spin(0.05)
        let again = try makeViewer()
        try pick([urls[4], urls[1], urls[2]])
        openAndWait(again, [urls[0]])
        waitForTags(again)
        let picked = sharing(again)
        again.perform(.sharePicks)
        XCTAssertEqual(picked().map(\.urls), [[urls[1], urls[2], urls[4]]])
    }

    /// An ⌥-drag drags the photo on screen out as its file URL, and pans nothing; a plain drag still pans the zoomed photo
    /// and drags nothing out.
    func testOptionDragDragsThePhotoOutWithoutPanning() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2, width: 2400, height: 1600)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.zoomSet(4))
        let view = viewerView(viewer)
        var dragged: [NSDraggingItem] = []
        view.beginDragOut = { item, _ in dragged.append(item) }
        let point = CGPoint(x: view.bounds.midX, y: view.bounds.midY)

        view.mouseDown(with: mouse(.leftMouseDown, viewer, at: point, modifiers: .option))
        XCTAssertEqual(dragged.count, 0, "a click alone drags nothing")
        view.mouseDragged(with: mouse(.leftMouseDragged, viewer, at: point, modifiers: .option))
        view.mouseDragged(with: mouse(.leftMouseDragged, viewer, at: point, modifiers: .option))
        XCTAssertEqual(dragged.count, 1)
        XCTAssertEqual(dragged.first?.item as? NSURL, urls[0] as NSURL)
        let panning: Bool? = property(viewer, "dragging")
        XCTAssertEqual(panning, false, "an ⌥-drag pans nothing")
        view.mouseUp(with: mouse(.leftMouseUp, viewer, at: point, modifiers: .option))

        view.mouseDown(with: mouse(.leftMouseDown, viewer, at: point))
        view.mouseDragged(with: mouse(.leftMouseDragged, viewer, at: point))
        let plain: Bool? = property(viewer, "dragging")
        XCTAssertEqual(plain, true, "a plain drag pans")
        view.mouseUp(with: mouse(.leftMouseUp, viewer, at: point))
        XCTAssertEqual(dragged.count, 1)
    }

    /// A right-click makes the menu then, with the file actions and the photo's marks checked; its items run the actions,
    /// and its Share… shows the picker at the click.
    func testContextMenuOffersTheFileActionsAndMarks() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        try pick([urls[1]])
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        let view = viewerView(viewer)
        let point = CGPoint(x: view.bounds.midX + 10, y: view.bounds.midY + 20)
        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, viewer, at: point)))
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(titles, ["Open With…", "Reveal in Finder", "Share…", "Copy Image", "Copy Path", "Copy Name",
                                "Move to…", "Copy to…", "Rating", "Label", "Flag", "Move to Trash"])
        let flags = try XCTUnwrap(menu.items.first { $0.title == "Flag" }?.submenu)
        XCTAssertEqual(flags.items.map(\.state), [.on, .off, .off])
        let share = try XCTUnwrap(menu.items.first { $0.title == "Share…" })
        XCTAssertEqual(share.keyEquivalent, "s")
        XCTAssertEqual(share.keyEquivalentModifierMask, [.command, .shift])

        let shared = sharing(viewer)
        menu.performActionForItem(at: menu.index(of: share))
        XCTAssertEqual(shared().map(\.urls), [[urls[1]]])
        XCTAssertEqual(shared().first?.rect.origin, point)

        let rating = try XCTUnwrap(menu.items.first { $0.title == "Rating" }?.submenu)
        rating.performActionForItem(at: 3)
        XCTAssertTrue(spin(5) { FileOperations.rating(of: FileOperations.tags(of: urls[1]), star: AppConfig.default.starCharacter) == 3 }, "the menu's rating was not written")
    }

    /// In compare mode, a right-click selects the pane under the pointer first: the menu is about its photo.
    func testContextMenuInCompareIsAboutThePaneUnderThePointer() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.compare(2))
        XCTAssertTrue(spin(5) { viewer.comparePanesForTests?.count == 2 })
        let view = viewerView(viewer)
        let right = CGPoint(x: view.bounds.width * 0.75, y: view.bounds.midY)
        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, viewer, at: right)))
        XCTAssertEqual(menu.title, urls[1].lastPathComponent)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, urls[1])
        let shared = sharing(viewer)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Share…"))
        XCTAssertEqual(shared().map(\.urls), [[urls[1]]])
    }
}
