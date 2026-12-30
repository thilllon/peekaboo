import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Photos selected in the thumbnail grid go to other apps (#115): copied, shown in Finder, shared, opened in an app chosen in a
/// menu and dragged out. Exactly those selected go, in the set's order, and one that is another file by now stays out and is named.
/// The pasteboard is the test's own; no Finder, no app, no menu, no share picker and no drag is ever begun.
final class HandOutTests: GridMouseCase {
    private var pasteboard: NSPasteboard!

    override func setUp() {
        super.setUp()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("peekaboo-hand-out-tests-\(UUID().uuidString)"))
        pasteboard.clearContents()
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        super.tearDown()
    }

    // MARK: Helpers

    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        actions.pasteboard = { [pasteboard] in pasteboard! }
        return actions
    }

    private func openFolder(_ count: Int, selecting photos: [Int]) throws -> (ViewerWindowController, GridWindowController, FileActions) {
        let (viewer, grid) = try openFolder(count)
        select(grid, photos)
        return (viewer, grid, try fileActions(viewer))
    }

    private func select(_ grid: GridWindowController, _ photos: [Int]) {
        for photo in photos { click(grid, photo, photo == photos[0] ? [] : .command) }
    }

    /// Runs `action` and gives the toast it ends with.
    private func run(_ viewer: ViewerWindowController, _ action: Action, line: UInt = #line) -> String {
        hud(viewer).showToast("")
        viewer.run([action])
        XCTAssertTrue(spin(30) { !toast(viewer).isEmpty }, "\(action.id) said nothing", line: line)
        return toast(viewer)
    }

    private func photo(_ i: Int) -> URL { folder.appendingPathComponent(String(format: "img%02d.jpg", i)) }

    /// The files on the pasteboard, as an app reads them.
    private var pasted: [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// Everything on the pasteboard, item by item.
    private var contents: [[String: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.map { ($0.rawValue, item.data(forType: $0) ?? Data()) })
        }
    }

    /// Writes to the photo where it is, which no folder event tells, or takes it away: the listing knows nothing of it.
    private func write(to photo: URL) throws {
        let handle = try FileHandle(forWritingTo: photo)
        try handle.seekToEnd()
        handle.write(Data(count: 100))
        try handle.close()
    }

    /// What is asked for meanwhile waits: `act` comes between the key and what it does.
    private func beforeItIsLookedAt(_ actions: FileActions, _ act: () throws -> Void) throws {
        let queue: DispatchQueue = try XCTUnwrap(property(actions, "handOuts"))
        queue.suspend()
        defer { queue.resume() }
        try act()
    }

    // MARK: Copy

    /// The files of all of them, the paths and the names one a line, in the set's order, not that of the clicks.
    func testCopyTakesThemAll() throws {
        let (viewer, _, _) = try openFolder(12, selecting: [7, 2, 5])
        XCTAssertEqual(run(viewer, .copyImage), "Copied 3 photos")
        XCTAssertEqual(pasted, [2, 5, 7].map(photo))
        let copied = contents
        pasteboard.clearContents()
        pasteboard.writeObjects([2, 5, 7].map { photo($0) as NSURL })
        XCTAssertEqual(copied, contents, "files, as any app writes them, and no pixels")

        XCTAssertEqual(run(viewer, .copyPath), "Copied 3 paths")
        XCTAssertEqual(pasteboard.string(forType: .string), [2, 5, 7].map { photo($0).path }.joined(separator: "\n"))
        XCTAssertEqual(run(viewer, .copyName), "Copied 3 names")
        XCTAssertEqual(pasteboard.string(forType: .string), "img02.jpg\nimg05.jpg\nimg07.jpg")
        assertSelected(viewer, [2, 5, 7], cursor: 5)
    }

    /// One photo selected gives what the photo on screen gives, byte for byte: its file, its own bytes, a PNG and a TIFF of it. In
    /// the viewer the keys are for that photo, whatever is selected behind it.
    func testOnePhotoIsCopiedAsTheViewerDoes() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [4, 6])
        viewer.run([.grid])
        XCTAssertFalse(viewer.gridInFront)
        var ofTheViewer: [Action: [[String: Data]]] = [:]
        for (action, said) in [(Action.copyImage, "Copied image"), (.copyPath, "Copied path"), (.copyName, "Copied name")] {
            viewer.run([action])
            XCTAssertEqual(toast(viewer), said, "in the turn of the key")
            ofTheViewer[action] = contents
        }
        XCTAssertEqual(ofTheViewer[.copyImage]?.count, 1)
        XCTAssertEqual(ofTheViewer[.copyImage]?.first?["public.jpeg"], try Data(contentsOf: photo(6)))
        XCTAssertNotNil(ofTheViewer[.copyImage]?.first?["public.png"])
        XCTAssertEqual(ofTheViewer[.copyName]?.first?["public.utf8-plain-text"], Data("img06.jpg".utf8))

        viewer.run([.grid])
        // Another one has the border: the one selected is meant.
        click(grid, 4, .command)
        assertSelected(viewer, [6], cursor: 4)
        for (action, said) in [(Action.copyImage, "Copied image"), (.copyPath, "Copied path"), (.copyName, "Copied name")] {
            XCTAssertEqual(run(viewer, action), said)
            XCTAssertEqual(contents, ofTheViewer[action], action.id)
        }
    }

    /// Photos of one name in several folders are told apart by their paths; of a RAW+JPEG pair the JPEG goes, which the grid
    /// shows, and never a sidecar.
    func testFoldersAndPairs() throws {
        let trips = ["a", "b"].map { root.appendingPathComponent($0, isDirectory: true) }
        for trip in trips { _ = writeSequence(3, in: trip, width: 120, height: 80) }
        try Data("raw".utf8).write(to: trips[1].appendingPathComponent("img01.cr2"))
        try Data("xmp".utf8).write(to: trips[1].appendingPathComponent("img01.xmp"))
        let viewer = try makeViewer()
        openAndWait(viewer, trips, file: "img00.jpg")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 6 })
        XCTAssertEqual(viewer.pipeline.files[4].companions.sorted(), ["img01.cr2", "img01.xmp"])
        waitForPhoto(viewer)
        let grid = try openGrid(viewer), actions = try fileActions(viewer)
        select(grid, [1, 4])
        XCTAssertEqual(run(viewer, .copyImage), "Copied 2 photos")
        let photos = trips.map { $0.appendingPathComponent("img01.jpg") }
        XCTAssertEqual(pasted, photos)
        _ = run(viewer, .copyPath)
        XCTAssertEqual(pasteboard.string(forType: .string), photos.map(\.path).joined(separator: "\n"))
        var shown: [[URL]] = []
        actions.revealFiles = { shown.append($0) }
        XCTAssertEqual(run(viewer, .reveal), "2 photos shown in Finder")
        XCTAssertEqual(shown, [photos])
    }

    /// The list of names is one a line, so a name of two lines is no part of it, and is named.
    func testANameOfTwoLines() throws {
        let urls = writeSequence(3, width: 120, height: 80), odd = folder.appendingPathComponent("img01\nb.jpg")
        try FileManager.default.moveItem(at: urls[1], to: odd)
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[0]])
        waitForPhoto(viewer)
        let grid = try openGrid(viewer)
        _ = try fileActions(viewer)
        select(grid, [0, 1, 2])
        XCTAssertEqual(run(viewer, .copyName), "Copied 2 of 3 names · 1 failed: the name of img01 b.jpg has a line break")
        XCTAssertEqual(pasteboard.string(forType: .string), "img00.jpg\nimg02.jpg")
        XCTAssertEqual(run(viewer, .copyImage), "Copied 3 photos")
        XCTAssertEqual(pasted, [urls[0], odd, urls[2]])
        select(grid, [1])
        XCTAssertEqual(run(viewer, .copyName), "Copied name")
        XCTAssertEqual(pasteboard.string(forType: .string), "img01\nb.jpg")
    }

    /// Of many files each is on the pasteboard as an `NSURL` writes it, whatever its name, and is given without anybody asking: what
    /// a promise needs is let go.
    func testThousandsOfFilesAreGivenAfterwards() throws {
        let odd = ["a b.jpg", "\u{E9}t\u{E9}.jpg", "e\u{301}te\u{301}.jpg", "\u{ACB0}\u{D63C}.jpg", "100 %#?.jpg", "a\nb.jpg", "\u{1F600}.jpg"]
        let urls = (odd + (0..<2_000).map { "img\($0).jpg" }).map { folder.appendingPathComponent($0) }
        weak var promise: AnyObject?
        autoreleasepool {
            let writers = FilePromise.writers(for: urls)
            XCTAssertTrue(writers.allSatisfy { $0 is FilePromise })
            promise = writers.last as AnyObject
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects(writers))
        }
        XCTAssertNotNil(promise, "it may be asked for its file")
        FilePromise.keep(urls, on: pasteboard)
        XCTAssertTrue(spin(30) { promise == nil }, "it was not given")
        let given = contents
        XCTAssertEqual(pasted, urls)
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
        XCTAssertEqual(given, contents)
        XCTAssertTrue(FilePromise.writers(for: Array(urls.prefix(FilePromise.few))).allSatisfy { $0 is NSURL })
    }

    /// What is copied while thousands of files are still being given stays what it is.
    func testANewerCopyEndsTheGiving() throws {
        let urls = (0..<2_000).map { folder.appendingPathComponent("img\($0).jpg") }
        for _ in 0..<20 {
            weak var first: AnyObject?, last: AnyObject?
            autoreleasepool {
                let writers = FilePromise.writers(for: urls)
                (first, last) = (writers.first as AnyObject?, writers.last as AnyObject?)
                pasteboard.clearContents()
                pasteboard.writeObjects(writers)
            }
            FilePromise.keep(urls, on: pasteboard)
            asSoonAs({ first == nil }) { [pasteboard] in
                XCTAssertNotNil(last, "all were given at once")
                pasteboard!.clearContents()
                pasteboard!.setString("newer", forType: .string)
            }
            spin(0.02)
            XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
            XCTAssertEqual(pasteboard.string(forType: .string), "newer")
            XCTAssertEqual(pasted, [])
        }
    }

    /// A photo written to, replaced or gone since it was listed goes nowhere, and is named; when none is left the pasteboard
    /// stays as it is.
    func testAPhotoThatIsAnotherByNowStaysOut() throws {
        let (viewer, _, actions) = try openFolder(12, selecting: [2, 3, 5, 7])
        var shown: [[URL]] = [], opened: [[URL]] = [], shared: [[URL]] = []
        actions.revealFiles = { shown.append($0) }
        viewer.openedInApp = { urls, _ in opened.append(urls) }
        viewer.showSharePicker = { urls, _, _ in shared.append(urls) }
        // The keys were pressed before, one after another.
        try beforeItIsLookedAt(actions) {
            for action in [Action.copyPath, .reveal, .openWith("/System/Applications/Preview.app"), .share, .copyImage] { viewer.run([action]) }
            try write(to: photo(3))
            try FileManager.default.removeItem(at: photo(5))
        }
        XCTAssertTrue(spin(30) { pasted.count == 2 && !shared.isEmpty && !shown.isEmpty && !opened.isEmpty })
        for given in [[pasted], shown, opened, shared] { XCTAssertEqual(given.first, [photo(2), photo(7)]) }
        XCTAssertEqual([shown.count, opened.count, shared.count], [1, 1, 1])
        XCTAssertTrue(toast(viewer).hasSuffix("2 of 4 photos · 2 failed: img03.jpg was changed or replaced since it was listed (+1 more)")
                      || toast(viewer).contains("2 of 4 photos in Preview · 2 failed: ") || toast(viewer).contains("shown in Finder · 2 failed: "),
                      toast(viewer))

        XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests && viewer.pipeline.files.count == 11 })
        viewer.run([.selectAll])
        try beforeItIsLookedAt(actions) {
            viewer.run([.copyImage])
            for i in 0..<12 { try? FileManager.default.removeItem(at: photo(i)) }
        }
        XCTAssertTrue(spin(30) { toast(viewer).contains("is no longer there (+") }, toast(viewer))
        XCTAssertFalse(toast(viewer).contains("Copied"), toast(viewer))
        XCTAssertEqual(pasted, [photo(2), photo(7)], "nothing was copied")
    }

    /// What is copied while a slow drive answers stays: the copy asked for before it comes to nothing, and says so unless it was
    /// one of ours.
    func testAnotherCopyComesFirst() throws {
        let (viewer, _, actions) = try openFolder(12, selecting: [2, 5])
        try beforeItIsLookedAt(actions) {
            viewer.run([.copyImage])
            pasteboard.clearContents()  // another app
            pasteboard.setString("theirs", forType: .string)
        }
        XCTAssertTrue(spin(30) { toast(viewer) == "Another app copied something first: nothing copied" }, toast(viewer))
        XCTAssertEqual(pasteboard.string(forType: .string), "theirs")
        // Two keys in a row: the last one's.
        try beforeItIsLookedAt(actions) {
            viewer.run([.copyImage])
            viewer.run([.copyName])
        }
        XCTAssertTrue(spin(30) { toast(viewer) == "Copied 2 names" }, toast(viewer))
        spin(0.1)
        XCTAssertEqual(toast(viewer), "Copied 2 names")
        XCTAssertEqual(pasteboard.string(forType: .string), "img02.jpg\nimg05.jpg")
        XCTAssertEqual(pasted, [])
    }

    // MARK: Finder, apps, the share picker

    /// Finder opens a window for each folder: more than five are asked about.
    func testRevealAsksBeforeManyWindows() throws {
        let trips = (0..<6).map { root.appendingPathComponent("trip\($0)", isDirectory: true) }
        for trip in trips { _ = writeSequence(2, in: trip, width: 120, height: 80) }
        let viewer = try makeViewer()
        openAndWait(viewer, trips, file: "img00.jpg")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 12 })
        waitForPhoto(viewer)
        let grid = try openGrid(viewer), actions = try fileActions(viewer)
        var shown: [Int] = [], asked: [String] = [], answer = false
        actions.revealFiles = { shown.append($0.count) }
        viewer.confirm = { message, information, button in
            asked.append("\(message) | \(information) | \(button)")
            return answer
        }
        select(grid, 0...9)
        XCTAssertEqual(run(viewer, .reveal), "10 photos shown in Finder")
        XCTAssertEqual(asked, [], "five folders")
        viewer.run([.selectAll])
        viewer.run([.reveal])
        XCTAssertEqual(asked, ["Show 12 photos in 6 Finder windows? | Finder opens a window for each folder they are in. | Show in Finder"])
        answer = true
        XCTAssertEqual(run(viewer, .reveal), "12 photos shown in Finder")
        XCTAssertEqual(shown, [10, 12])
        viewer.run([.grid])
        viewer.run([.reveal])
        XCTAssertEqual(shown, [10, 12, 1], "the photo on screen, in the turn of the key")
        XCTAssertEqual(toast(viewer), "Shown in Finder")
    }

    /// Open With… offers the apps that open every kind of file selected, asks before more than 20 open, and opens them all.
    func testOpenWithOffersTheAppsThatOpenThemAll() throws {
        for i in 20..<22 { _ = writeImage(folder.appendingPathComponent("img\(i).tif"), width: 120, height: 80, gray: 0.5, type: .tiff) }
        let (viewer, grid) = try openFolder(20)
        XCTAssertEqual(viewer.pipeline.files.count, 22)
        let actions = try fileActions(viewer)
        func apps(_ type: UTType) -> [URL] {
            NSWorkspace.shared.urlsForApplications(toOpen: type).filter { $0 != Bundle.main.bundleURL }
        }
        var offered: [[URL]] = [], pick: URL?, opened: [(urls: [URL], app: URL)] = [], asked: [String] = [], answer = false
        actions.pickApp = { apps, _ in
            offered.append(apps)
            return pick
        }
        viewer.openedInApp = { opened.append(($0, $1)) }
        viewer.confirm = { message, _, _ in
            asked.append(message)
            return answer
        }
        select(grid, [1, 3])
        viewer.run([.openWithChooser])
        XCTAssertTrue(spin(30) { offered.count == 1 })
        XCTAssertEqual(offered[0], apps(.jpeg))
        drainMainQueue()
        XCTAssertEqual(opened.count, 0, "none was picked")

        let preview = URL(fileURLWithPath: "/System/Applications/Preview.app")
        pick = preview
        XCTAssertEqual(run(viewer, .openWithChooser), "Opening 2 photos in Preview")
        XCTAssertEqual(opened.first?.urls, [1, 3].map(photo))
        XCTAssertEqual(opened.first?.app, preview)

        viewer.run([.selectAll])
        viewer.run([.openWithChooser])
        XCTAssertTrue(spin(30) { asked.count == 1 })
        XCTAssertEqual(offered.last, apps(.jpeg).filter(Set(apps(.tiff)).contains))
        XCTAssertEqual(asked, ["Open 22 photos in Preview?"])
        drainMainQueue()
        XCTAssertEqual(opened.count, 1)
        answer = true
        XCTAssertEqual(run(viewer, .openWithChooser), "Opening 22 photos in Preview")
        XCTAssertEqual(opened.last?.urls.count, 22)
    }

    /// One photo selected is offered the apps that it is offered on screen: those of the file, for which Finder may have set one that
    /// opens no other photo.
    func testOpenWithOffersOnePhotoItsOwnApp() throws {
        let (viewer, grid) = try openFolder(3), actions = try fileActions(viewer)
        let app = ["version": 0, "path": "/System/Applications/TextEdit.app", "bundleidentifier": "com.apple.TextEdit"] as [String: Any]
        let own = try PropertyListSerialization.data(fromPropertyList: app, format: .binary, options: 0)
        XCTAssertEqual(own.withUnsafeBytes { setxattr(photo(1).path, "com.apple.LaunchServices.OpenWith", $0.baseAddress, $0.count, 0, 0) }, 0)
        var offered: [[URL]] = []
        actions.pickApp = { apps, _ in
            offered.append(apps)
            return nil
        }
        click(grid, 1)
        viewer.run([.openWithChooser])
        XCTAssertEqual(offered.count, 1, "the photo on screen, in the turn of the key")
        click(grid, 1, .command)
        assertSelected(viewer, [1], cursor: 1)
        viewer.run([.openWithChooser])
        XCTAssertTrue(spin(30) { offered.count == 2 })
        XCTAssertEqual(offered.first, offered.last)
    }

    /// The main queue goes on while the menu of apps, the question before many open and the share picker are up: pictures land, and
    /// what was copied before is given to who asks for it.
    func testTheMainQueueGoesOnWhileTheUserIsAsked() throws {
        let (viewer, _) = try openFolder(21), actions = try fileActions(viewer)
        var wentOn: [String: Bool] = [:]
        func ask(_ what: String) {
            var ran = false
            DispatchQueue.main.async { ran = true }
            wentOn[what] = spin(30) { ran }
        }
        actions.pickApp = { _, _ in
            ask("menu")
            return URL(fileURLWithPath: "/System/Applications/Preview.app")
        }
        viewer.confirm = { _, _, _ in
            ask("question")
            return false
        }
        viewer.showSharePicker = { _, _, _ in ask("share picker") }
        viewer.run([.selectAll])
        viewer.run([.openWithChooser])
        XCTAssertTrue(spin(90) { wentOn.count == 2 })
        viewer.run([.share])
        XCTAssertTrue(spin(60) { wentOn.count == 3 })
        XCTAssertEqual(wentOn, ["menu": true, "question": true, "share picker": true])
    }

    /// The share picker gets the files of all of them, in the grid's window.
    func testShareTakesThemAll() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [7, 2])
        var shared: [(urls: [URL], rect: NSRect, view: NSView)] = []
        viewer.showSharePicker = { shared.append(($0, $1, $2)) }
        key(viewer, kVK_ANSI_S, "S", [.command, .shift])
        XCTAssertTrue(spin(30) { shared.count == 1 })
        XCTAssertEqual(shared.first?.urls, [2, 7].map(photo))
        XCTAssertTrue(shared.first?.view === grid.host)
        XCTAssertTrue(shared.first.map { grid.host.bounds.contains($0.rect) } == true)
        assertSelected(viewer, [2, 7], cursor: 2)
    }

    // MARK: Drag out

    /// What the grid would have dragged, from now on.
    private func dragging(_ grid: GridWindowController) -> () -> [[NSDraggingItem]] {
        var drags: [[NSDraggingItem]] = []
        grid.page.beginDragOut = { items, _ in drags.append(items) }
        return { drags }
    }

    /// The mouse goes down on `photo` and pulls it by a few points.
    private func pull(_ grid: GridWindowController, _ photo: Int, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) {
        let at = middle(grid, photo)
        mouse(grid, .leftMouseDown, at: at, flags, clicks: clicks)
        mouse(grid, .leftMouseDragged, at: CGPoint(x: at.x + 3, y: at.y), flags)
        mouse(grid, .leftMouseDragged, at: CGPoint(x: at.x + 6, y: at.y), flags)
    }

    private func release(_ grid: GridWindowController, _ photo: Int) {
        mouse(grid, .leftMouseUp, at: middle(grid, photo))
        spin(0.1)
    }

    private func files(_ drag: [NSDraggingItem]?) -> [URL] { (drag ?? []).compactMap { $0.item as? URL } }

    /// Pulling at a photo selected drags all of them, with one picture under the pointer; pulling at another one drags that one
    /// alone. Neither changes what is selected, whether the mouse is let go here or there.
    func testADragTakesThoseSelected() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [7, 2, 5])
        let drags = dragging(grid)
        mouse(grid, .leftMouseDown, at: middle(grid, 5))
        mouse(grid, .leftMouseDragged, at: CGPoint(x: middle(grid, 5).x + 2, y: middle(grid, 5).y))
        spin(0.1)
        XCTAssertEqual(drags().count, 0, "a hand is never quite still")
        mouse(grid, .leftMouseDragged, at: CGPoint(x: middle(grid, 5).x + 9, y: middle(grid, 5).y + 4))
        XCTAssertTrue(spin(30) { drags().count == 1 })
        XCTAssertEqual(files(drags().first), [2, 5, 7].map(photo))
        let frame = try XCTUnwrap(drags().first?.first?.draggingFrame)
        XCTAssertEqual(frame.size, DragPile.size)
        XCTAssertEqual(frame.midX, middle(grid, 5).x + 9, accuracy: 0.5)
        XCTAssertEqual(frame.midY, middle(grid, 5).y + 4, accuracy: 0.5)
        XCTAssertEqual(drags().first?.map { $0.imageComponents?.contains { $0.contents != nil } == true }, [true, false, false])
        release(grid, 5)  // (no drag took it: a headless grid begins none)
        assertSelected(viewer, [2, 5, 7], cursor: 5)

        pull(grid, 9)
        XCTAssertTrue(spin(30) { drags().count == 2 })
        XCTAssertEqual(files(drags().last), [photo(9)])
        release(grid, 9)
        assertSelected(viewer, [2, 5, 7], cursor: 9)

        // A click still means the photo clicked alone, once it is let go.
        mouse(grid, .leftMouseDown, at: middle(grid, 5))
        assertSelected(viewer, [2, 5, 7], cursor: 5)
        mouse(grid, .leftMouseUp, at: middle(grid, 5))
        assertSelected(viewer, [], cursor: 5)
        XCTAssertEqual(drags().count, 2)
    }

    /// From the ground, and with ⌘ or Shift held, a drag draws the rectangle.
    func testOnlyAPlainDragFromAPhotoGoesOut() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [2, 5])
        let drags = dragging(grid)
        for flags in [NSEvent.ModifierFlags.command, .shift] {
            pull(grid, 7, flags)
            XCTAssertTrue(grid.page.isDrawing)
            spin(0.2)  // a drag would begin
            release(grid, 7)
        }
        let ground = CGPoint(x: middle(grid, 11).x + 170, y: middle(grid, 11).y)
        mouse(grid, .leftMouseDown, at: ground)
        mouse(grid, .leftMouseDragged, at: middle(grid, 11))
        XCTAssertTrue(grid.page.isDrawing)
        mouse(grid, .leftMouseUp, at: middle(grid, 11))
        spin(0.1)
        XCTAssertEqual(drags().count, 0)
        XCTAssertEqual(selected(viewer), [11])
    }

    /// The mouse let go, Escape or the window's end before it is known what goes: no drag begins, and nothing is let go.
    func testAPullThatEndsFirst() throws {
        let (viewer, grid, actions) = try openFolder(12, selecting: [2, 5])
        let drags = dragging(grid)
        try beforeItIsLookedAt(actions) {
            pull(grid, 5)
            release(grid, 5)
        }
        spin(0.1)
        assertSelected(viewer, [2, 5], cursor: 5)
        try beforeItIsLookedAt(actions) {
            pull(grid, 2)
            spin(0.1)
            escape(viewer)
        }
        spin(0.1)
        XCTAssertTrue(viewer.gridInFront)
        assertSelected(viewer, [2, 5], cursor: 2, "Escape was for the drag")
        mouse(grid, .leftMouseDragged, at: middle(grid, 7))
        release(grid, 7)
        assertSelected(viewer, [2, 5], cursor: 2)
        XCTAssertEqual(drags().count, 0)
        // What went before is over: Escape is for the selection again, and the next pull begins a drag.
        pull(grid, 2)
        XCTAssertTrue(spin(30) { drags().count == 1 })
        release(grid, 2)
        escape(viewer)
        assertSelected(viewer, [], cursor: 2)
    }

    /// A drive that takes its time answers for a pull that was let go when another photo is pulled: the drag takes what is pulled now.
    func testAPullTakesNothingOfTheOneBefore() throws {
        let (viewer, grid, actions) = try openFolder(12, selecting: [2, 5, 7])
        let drags = dragging(grid)
        for (first, then, files) in [(5, 9, [9]), (9, 5, [2, 5, 7])] {
            let before = drags().count
            try beforeItIsLookedAt(actions) {
                pull(grid, first)
                spin(0.3)  // until the drive is asked
                release(grid, first)
                pull(grid, then)
            }
            XCTAssertTrue(spin(30) { drags().count > before })
            spin(0.2)  // the other answer
            XCTAssertEqual(drags().count, before + 1)
            XCTAssertEqual(self.files(drags().last), files.map(photo), "pulled \(then) after \(first)")
            release(grid, then)
        }
        assertSelected(viewer, [2, 5, 7], cursor: 5)
    }

    /// The photo that was just picked with ⌘ or Shift is pulled out at once, with the others: that press and the one before are no
    /// double click. The next two are.
    func testAPullRightAfterTheLastPhotoWasPicked() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [2, 5])
        let drags = dragging(grid)
        click(grid, 7, .command)
        pull(grid, 7, clicks: 2)
        XCTAssertTrue(spin(30) { drags().count == 1 })
        XCTAssertEqual(files(drags().first), [2, 5, 7].map(photo))
        release(grid, 7)
        XCTAssertTrue(viewer.gridInFront)
        click(grid, 8, .shift)
        pull(grid, 8, clicks: 2)
        XCTAssertTrue(spin(30) { drags().count == 2 })
        XCTAssertEqual(files(drags().last), selected(viewer).map(photo))
        release(grid, 8)

        click(grid, 5, .command)
        click(grid, 5, clicks: 2)
        assertSelected(viewer, [], cursor: 5)
        XCTAssertTrue(viewer.gridInFront, "a click")
        click(grid, 5, clicks: 3)
        XCTAssertFalse(viewer.gridInFront, "and a double click")
        viewer.run([.grid])
        click(grid, 5)
        XCTAssertTrue(viewer.gridInFront)
        click(grid, 5, clicks: 2)
        XCTAssertFalse(viewer.gridInFront)
    }

    /// One that is another file by now does not go along, and is named; photos come and go under a pull.
    func testWhatIsGoneIsNotDragged() throws {
        let (viewer, grid, actions) = try openFolder(12, selecting: [2, 3, 5])
        let drags = dragging(grid)
        try beforeItIsLookedAt(actions) {
            pull(grid, 5)
            spin(0.1)
            try write(to: photo(3))
            try FileManager.default.removeItem(at: photo(0))
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 11 })
        }
        XCTAssertTrue(spin(30) { drags().count == 1 })
        XCTAssertEqual(files(drags().first), [photo(2), photo(5)])
        XCTAssertEqual(toast(viewer), "Dragging 2 of 3 photos · 1 failed: img03.jpg was changed or replaced since it was listed")
        release(grid, 4)

        // A pull that ended meanwhile drags nothing, and says nothing of what would have stayed out.
        XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests && selected(viewer) == [1, 4] })
        let said = toast(viewer)
        try beforeItIsLookedAt(actions) {
            pull(grid, 4)
            spin(0.1)
            try write(to: photo(2))
            release(grid, 4)
        }
        spin(0.2)
        XCTAssertEqual(drags().count, 1)
        XCTAssertEqual(toast(viewer), said)
    }

    /// Other apps get a copy and nothing else, whichever key is held; Peekaboo's own windows get nothing, and take nothing that comes
    /// from the grid.
    func testNobodyCanMoveThePhotos() throws {
        let page = GridPage(CALayer())
        XCTAssertEqual(GridPage.operations(.outsideApplication), .copy)
        XCTAssertEqual(GridPage.operations(.withinApplication), [])
        XCTAssertTrue(page.responds(to: #selector(NSDraggingSource.ignoreModifierKeys(for:))))
        XCTAssertTrue(page.responds(to: #selector(NSDraggingSource.draggingSession(_:sourceOperationMaskFor:))))
        XCTAssertTrue(page.registeredDraggedTypes.isEmpty)
    }

    // MARK: Commands of other apps (#134)

    private func command(_ viewer: ViewerWindowController, _ id: String, line: UInt = #line) -> CommandAnswer? {
        var answer: CommandAnswer?
        viewer.run(id) { answer = $0 }
        XCTAssertTrue(spin(30) { answer != nil }, "\(id) was not answered", line: line)
        return answer
    }

    /// Another app's action does what its key would, and is answered once it is done: an error names what stayed out. From the
    /// viewer `batch.selected:` means those selected.
    func testCommands() throws {
        let (viewer, _, actions) = try openFolder(12, selecting: [2, 5, 7])
        var shown: [[URL]] = [], shared = 0
        actions.revealFiles = { shown.append($0) }
        viewer.showSharePicker = { _, _, _ in shared += 1 }
        XCTAssertEqual(command(viewer, "file.copy_name"), .text("Copied 3 names"))
        XCTAssertEqual(pasteboard.string(forType: .string), "img02.jpg\nimg05.jpg\nimg07.jpg")
        XCTAssertEqual(command(viewer, "file.share"), .text(""))
        XCTAssertEqual(shared, 1)
        XCTAssertEqual(command(viewer, "file.open_with_chooser"), .cancelled, "no app was picked")
        viewer.run([.grid])
        XCTAssertEqual(command(viewer, "file.copy_name"), .text("Copied name"))
        XCTAssertEqual(pasteboard.string(forType: .string), "img07.jpg")
        XCTAssertEqual(command(viewer, "batch.selected:file.reveal"), .text("3 photos shown in Finder"))
        XCTAssertEqual(shown, [[2, 5, 7].map(photo)])
        try write(to: photo(5))
        XCTAssertEqual(command(viewer, "batch.selected:file.copy_image"), .failed(
            "Copied 2 of 3 photos · 1 failed: img05.jpg was changed or replaced since it was listed"))
        XCTAssertEqual(pasted, [2, 7].map(photo))
        XCTAssertTrue(spin(30) { selected(viewer) == [2, 7] }, "the folder is listed again, and shows it")
    }

    /// A command's copy that a later one of the user's overtakes is answered with an error, and the window shows what the later one
    /// did.
    func testACommandIsToldOfALaterCopy() throws {
        let (viewer, _, actions) = try openFolder(12, selecting: [2, 5])
        var answer: CommandAnswer?
        try beforeItIsLookedAt(actions) {
            viewer.run("file.copy_image") { answer = $0 }
            XCTAssertTrue(spin(30) { property(actions, "copies") == 1 })
            viewer.run([.copyName])
        }
        XCTAssertTrue(spin(30) { answer != nil && toast(viewer) == "Copied 2 names" }, toast(viewer))
        XCTAssertEqual(answer, .failed("Something else was copied first: nothing copied"))
        spin(0.1)
        XCTAssertEqual(toast(viewer), "Copied 2 names")
        XCTAssertEqual(pasteboard.string(forType: .string), "img02.jpg\nimg05.jpg")
    }

    /// The question before more than 20 open answers to Return, but not when a command raised it: a Return typed for the viewer is
    /// none for that.
    func testACommandsQuestionHasNoKey() throws {
        let (viewer, _) = try openFolder(21, toml: "[apps]\npreview = \"/System/Applications/Preview.app\"\n")
        let actions = try fileActions(viewer)
        actions.pickApp = { _, _ in URL(fileURLWithPath: "/System/Applications/Preview.app") }
        var keys: [String] = []
        viewer.confirm = { message, information, button in
            keys.append(actions.question(message, information, button).buttons[0].keyEquivalent)
            return false
        }
        viewer.run([.selectAll])
        for id in ["file.open_with:preview", "file.open_with_chooser"] {
            keys = []
            XCTAssertEqual(command(viewer, id), .cancelled)
            viewer.run([try XCTUnwrap(Action(id: id))])
            XCTAssertTrue(spin(30) { keys.count == 2 })
            XCTAssertEqual(keys, ["", "\r"], id)
        }
    }

    /// While photos get other names none is handed out: the name may be another photo's by the time an app reads it.
    func testNothingGoesOutDuringARename() throws {
        let (viewer, grid, _) = try openFolder(12, selecting: [2, 5])
        let drags = dragging(grid), go = DispatchSemaphore(value: 0)
        FileOperations.beforeRenaming = { _, _ in
            FileOperations.beforeRenaming = nil
            go.wait()
        }
        viewer.run([.rename("new-{index}")])
        for action in [Action.copyImage, .share, .reveal] {
            let said = run(viewer, action)
            XCTAssertTrue(said.hasPrefix("Still "), "\(action.id): \(said)")
        }
        pull(grid, 5)
        spin(0.3)
        XCTAssertEqual(drags().count, 0)
        release(grid, 5)
        go.signal()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && !viewer.isListingAgainForTests })
        XCTAssertTrue(spin(30) { run(viewer, .copyName) == "Copied 2 names" })
        XCTAssertEqual(pasteboard.string(forType: .string), "new-1.jpg\nnew-2.jpg")
    }
}
