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

    /// At fit, where a plain drag moves the window, an ⌥-drag on the image drags the photo out and leaves the window where
    /// it is; in the title-bar strip an ⌥-click drags nothing out and makes no menu (the strip is the window's).
    func testOptionDragAtFitDragsOutAndTheTitleBarStripDoesNot() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        openAndWait(viewer, [urls[0]])
        let view = viewerView(viewer)
        let window = try XCTUnwrap(viewer.window)
        var dragged: [NSDraggingItem] = []
        view.beginDragOut = { item, _ in dragged.append(item) }
        let point = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        XCTAssertTrue(viewer.viewer(view, dragMovesWindowAt: point), "at fit, a plain drag moves the window")
        let frame = window.frame

        view.mouseDown(with: mouse(.leftMouseDown, viewer, at: point, modifiers: .option))
        view.mouseDragged(with: mouse(.leftMouseDragged, viewer, at: CGPoint(x: point.x + 30, y: point.y + 20),
                                      modifiers: .option))
        view.mouseUp(with: mouse(.leftMouseUp, viewer, at: point, modifiers: .option))
        XCTAssertEqual(dragged.map { $0.item as? NSURL }, [urls[0] as NSURL])
        XCTAssertEqual(window.frame, frame, "an ⌥-drag moves no window")

        let strip = window.frame.height - window.contentLayoutRect.height
        guard strip > 1 else { throw XCTSkip("the window has no title-bar strip") }
        let top = CGPoint(x: view.bounds.midX, y: strip / 2)
        XCTAssertNil(viewer.viewer(view, dragOutFileAt: top))
        XCTAssertNil(viewer.viewer(view, menuAt: top))
    }

    /// The window opens nothing that its own view drags out, but still takes a file dragged in from elsewhere.
    func testTheWindowRefusesTheDragOutOfItsOwnView() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(1)
        openAndWait(viewer, [urls[0]])
        let root: ViewerRootView = try XCTUnwrap(property(viewer, "rootView"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("peekaboo-share-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([urls[0] as NSURL]))

        XCTAssertEqual(root.draggingEntered(DragInfo(pasteboard, source: viewerView(viewer))), [])
        XCTAssertEqual(root.draggingEntered(DragInfo(pasteboard, source: NSView())), [], "from another window of the app")
        XCTAssertEqual(root.draggingEntered(DragInfo(pasteboard, source: nil)), .copy)
        root.draggingExited(nil)
    }

    /// Before the folder's tag read lands (held here), the menu checks the marks of the photo's own tag read, which the
    /// HUD shows already: Pick and ★★★, not "none".
    func testContextMenuChecksThePhotosOwnTagsBeforeTheFoldersRead() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        try FileOperations.write(FileOperations.Tags(names: [FileOperations.pickTag, "★★★"]), to: urls[1])
        guard FileOperations.isPicked(urls[1]) else { throw XCTSkip("volume does not store Finder tags") }
        let held = DispatchQueue(label: "share-tests.picks-read")
        held.suspend()
        defer { held.resume() }
        viewer.picksReadQueue = held
        openAndWait(viewer, [urls[1]])
        XCTAssertTrue(spin(10) { (self.property(viewer, "tags") as [URL: FileTags]?)?[urls[1]] != nil },
                      "the photo's tags were not read")
        let listing: [ImageFile]? = property(viewer, "picksListing")
        XCTAssertEqual(listing?.isEmpty, true, "the folder's read is held")

        let view = viewerView(viewer)
        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, viewer, at: CGPoint(x: view.bounds.midX,
                                                                                          y: view.bounds.midY))))
        let rating = try XCTUnwrap(menu.items.first { $0.title == "Rating" }?.submenu)
        XCTAssertEqual(rating.items.map(\.state), [.off, .off, .off, .on, .off, .off])
        let flags = try XCTUnwrap(menu.items.first { $0.title == "Flag" }?.submenu)
        XCTAssertEqual(flags.items.map(\.state), [.on, .off, .off])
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
        XCTAssertEqual(titles, ["Open With…", "Reveal in Finder", "Share…", "Print…", "Copy Image", "Copy Path",
                                "Copy Name", "Move to…", "Copy to…", "Export…", "Rating", "Label", "Flag", "Move to Trash"])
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

    /// The viewer's menu, opened behind the thumbnail grid (#115), is the viewer's: it comes forward, the picker shows at the
    /// click in it, and so do the toasts.
    func testContextMenuBehindTheGridIsTheViewers() throws {
        let viewer = try makeViewer(), urls = writeSequence(3), shared = sharing(viewer), view = viewerView(viewer)
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        let point = CGPoint(x: view.bounds.midX + 10, y: view.bounds.midY + 20)
        for title in ["Share…", "Flag"] {
            viewer.run([.grid])
            XCTAssertTrue(viewer.gridInFront)
            let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, viewer, at: point)))
            XCTAssertTrue(viewer.gridInFront, "the menu may be closed again")
            let item = try XCTUnwrap(menu.items.first { $0.title == title })
            if let flags = item.submenu { flags.performActionForItem(at: 0) } else { menu.performActionForItem(at: menu.index(of: item)) }
            XCTAssertFalse(viewer.gridInFront)
        }
        XCTAssertEqual(shared().map(\.urls), [[urls[1]]])
        XCTAssertTrue(shared().first?.view === view)
        XCTAssertEqual(shared().first?.rect.origin, point)
        XCTAssertTrue(spin(5) { self.toastText(viewer)?.contains("Pick") == true })
        // From the grid's own key it is on the grid.
        viewer.run([.grid])
        viewer.run([.share])
        XCTAssertTrue(shared().last?.view === viewer.grid?.host)
    }

    /// In compare mode, a right-click selects the pane under the pointer first: the menu is about its photo (unflagged:
    /// the Flag submenu checks "none").
    func testContextMenuInCompareIsAboutThePaneUnderThePointer() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.compare(2))
        XCTAssertTrue(spin(5) { viewer.comparePanesForTests?.count == 2 })
        let view = viewerView(viewer)
        let right = CGPoint(x: view.bounds.width * 0.75, y: view.bounds.midY)
        let menu = try XCTUnwrap(view.menu(for: mouse(.rightMouseDown, viewer, at: right)))
        XCTAssertEqual(menu.title, urls[1].lastPathComponent)
        XCTAssertEqual(viewer.pipeline.currentFile?.url, urls[1])
        XCTAssertEqual(menu.items.first { $0.title == "Flag" }?.submenu?.items.map(\.state), [.off, .off, .on])
        let shared = sharing(viewer)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Share…"))
        XCTAssertEqual(shared().map(\.urls), [[urls[1]]])
    }
}

/// A drag that enters the window: only its pasteboard and source are read.
private final class DragInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSource: Any?
    init(_ pasteboard: NSPasteboard, source: Any?) {
        draggingPasteboard = pasteboard
        draggingSource = source
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
