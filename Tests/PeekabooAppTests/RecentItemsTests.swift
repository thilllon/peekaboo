import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Recent items (#100): an open is noted at the viewer's next pause, after its first frame; File › Open Recent lists the
/// items and opens them as Finder would; quitting remembers the photo on screen and notes the opens of the last moment.
/// Lists and positions are in memory: a test never adds to macOS's recent items or writes the defaults.
final class RecentItemsTests: ViewerTestCase {
    private var delegate: AppDelegate?

    override func tearDown() {
        closeWindows(of: delegate)
        delegate = nil
        super.tearDown()
    }

    private func makeDelegate(memory: ResumeMemory? = nil) -> AppDelegate {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        if let memory { delegate.resumeStore = memory.store() }
        self.delegate = delegate
        return delegate
    }

    private func viewer(of delegate: AppDelegate) throws -> ViewerWindowController {
        try XCTUnwrap(property(delegate, "viewer"))
    }

    /// Only Peekaboo.app as the user runs it uses macOS's list: headless (tests), scripted runs and a run outside an app
    /// bundle keep one in memory, and headless there are no positions unless a test gives a store.
    func testOnlyTheAppUsesTheSystemsList() {
        let app = URL(fileURLWithPath: "/Applications/Peekaboo.app", isDirectory: true)
        XCTAssertTrue(RecentItems.usesSystemList(presentation: .interactive, scripted: false, bundleURL: app))
        XCTAssertFalse(RecentItems.usesSystemList(presentation: .headless, scripted: false, bundleURL: app))
        XCTAssertFalse(RecentItems.usesSystemList(presentation: .interactive, scripted: true, bundleURL: app))
        XCTAssertFalse(RecentItems.usesSystemList(presentation: .interactive, scripted: false, bundleURL: root))
        let delegate = makeDelegate()
        XCTAssertNil(delegate.resumeStore)
        delegate.recentItems.note([folder])
        XCTAssertEqual(delegate.recentItems.urls(), [folder], "in memory")
    }

    func testOpensAreNotedAtThePauseAfterTheirFirstFrame() throws {
        let delegate = makeDelegate()
        let urls = writeSequence(3)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(2, in: other, prefix: "o")
        delegate.application(NSApp, open: [folder])
        let viewer = try viewer(of: delegate)
        XCTAssertEqual(delegate.recentItems.urls(), [], "not in the open's turn")
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img00.jpg" })
        XCTAssertTrue(spin(5) { delegate.recentItems.urls() == [self.folder] }, "\(delegate.recentItems.urls())")
        viewer.pauseDelay = 0.2
        viewer.quietTime = 0.1

        // A file: the file. Several: the folders among them (the folder noted again comes first).
        delegate.application(NSApp, open: [urls[1]])
        XCTAssertTrue(spin(3) { delegate.recentItems.urls().first == urls[1] })
        delegate.application(NSApp, open: [other, urls[2], folder])
        XCTAssertTrue(spin(3) { delegate.recentItems.urls() == [self.folder, other, urls[1]] }, "\(delegate.recentItems.urls())")
        XCTAssertEqual(RecentItems.items(of: [urls[0]]), [urls[0]])
        XCTAssertEqual(RecentItems.items(of: [urls[0], urls[1]]), [])
    }

    /// A set of many folders opened together notes only as many as the list keeps (macOS's ten by default), the last
    /// of them, in one pause turn: never a note per folder that the list then drops.
    func testManyFoldersOpenedTogetherNoteOnlyWhatTheListKeeps() throws {
        let delegate = makeDelegate()
        var noted: [[URL]] = []
        delegate.recentItems = RecentItems(note: { noted.append($0) }, urls: { [] }, clear: {}, limit: { 10 })
        writeSequence(1)
        delegate.application(NSApp, open: [folder])
        let viewer = try viewer(of: delegate)
        XCTAssertTrue(spin(5) { noted == [[self.folder]] }, "\(noted)")
        viewer.pauseDelay = 0.2
        viewer.quietTime = 0.1
        let folders = (0..<30).map { root.appendingPathComponent(String(format: "shoot-%02d", $0), isDirectory: true) }
        for shoot in folders { writeSequence(1, in: shoot, width: 120, height: 80) }
        delegate.application(NSApp, open: folders)
        XCTAssertTrue(spin(5) { noted.count == 2 }, "\(noted.count) notes")
        XCTAssertEqual(noted.last, Array(folders.suffix(10)))
    }

    /// Never in a skim: the note waits until the steps stop.
    func testANoteWaitsForTheStepsToStop() throws {
        let delegate = makeDelegate()
        writeSequence(6, width: 400, height: 300)
        delegate.application(NSApp, open: [folder])
        let viewer = try viewer(of: delegate)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img00.jpg" && !viewer.isListingPendingForTests })
        viewer.quietTime = 1  // far longer than any gap between the steps below (50 ms), also on a loaded machine
        let started = Date()
        var step = 0
        while Date().timeIntervalSince(started) < 2.6 {  // past the pause of the open (2 s)
            viewer.perform(step % 4 < 2 ? .next : .previous)
            step += 1
            spin(0.05)
        }
        XCTAssertEqual(delegate.recentItems.urls(), [], "noted during the steps")
        XCTAssertTrue(spin(4) { delegate.recentItems.urls() == [self.folder] })
    }

    func testOpenRecentListsTheItemsAndOpensThem() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 300, height: 200, gray: 0.3)
        let wedding = root.appendingPathComponent("Wedding/Selects", isDirectory: true)
        let party = root.appendingPathComponent("Party/Selects", isDirectory: true)
        for directory in [wedding, party] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        var items = [folder!, a, wedding, party]
        var opened: [URL] = []
        let recent = OpenRecentMenu(urls: { items }, open: { opened.append($0) }, clear: { items = [] })
        let main = MainMenu.make(keymap: .default, target: NSObject(), openRecent: recent)
        let file = try XCTUnwrap(main.items.first { $0.title == "File" }?.submenu)
        XCTAssertEqual(file.items.prefix(4).map(\.title), ["Open…", "Open Recent", "Import…", KeyLabels.title(.openWithChooser)])
        let submenu = try XCTUnwrap(file.items[1].submenu)
        XCTAssertEqual(submenu.items, [], "made when it opens, never at launch")
        submenu.delegate?.menuNeedsUpdate?(submenu)
        let name = { (url: URL) in FileManager.default.displayName(atPath: url.path) }
        XCTAssertEqual(submenu.items.map(\.title), [name(folder), name(a), "Selects — Wedding", "Selects — Party", "", "Clear Menu"])
        XCTAssertTrue(submenu.items[4].isSeparatorItem)
        XCTAssertEqual(submenu.items[2].toolTip, (wedding.path as NSString).abbreviatingWithTildeInPath)
        XCTAssertNotNil(submenu.items[0].image)
        let second = submenu.items[1]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(second.action), to: second.target, from: second))
        XCTAssertEqual(opened, [a])
        let clear = submenu.items[5]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(clear.action), to: clear.target, from: clear))
        submenu.delegate?.menuNeedsUpdate?(submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Clear Menu"])
        XCTAssertNil(submenu.items[0].action, "nothing to clear")
        // Without one, there is no Open Recent.
        let plain = MainMenu.make(keymap: .default, target: NSObject())
        XCTAssertFalse(try XCTUnwrap(plain.items.first { $0.title == "File" }?.submenu).items.contains { $0.title == "Open Recent" })
    }

    /// An item of Open Recent opens as from Finder: a folder at the photo it was left on, also when its URL comes without
    /// the trailing slash of a folder.
    func testAFolderOpenedFromOpenRecentResumes() throws {
        let memory = ResumeMemory()
        let delegate = makeDelegate(memory: memory)
        writeSequence(8)
        delegate.application(NSApp, open: [folder])
        let viewer = try viewer(of: delegate)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img00.jpg" && !viewer.isListingPendingForTests })
        viewer.perform(.jump(5))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img05.jpg" })
        viewer.window?.close()
        spin(0.05)
        let slashless = URL(fileURLWithPath: folder.path, isDirectory: false)
        delegate.recentItems = RecentItems(note: { _ in }, urls: { [slashless] }, clear: {})
        let recent = delegate.openRecentMenu
        let menu = recent.makeMenu()
        recent.menuNeedsUpdate(menu)
        let item = menu.items[0]
        XCTAssertFalse(try XCTUnwrap(item.representedObject as? URL).hasDirectoryPath)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img05.jpg" && !viewer.isListingPendingForTests },
                      viewer.displayedFile?.name ?? "nothing shown")
        XCTAssertEqual(viewer.pipeline.files.count, 8, "opened as the folder")
    }

    /// An item that is gone is a folder that says so, whatever `[general] recursive` is; one named as a photo is a photo,
    /// whose folder is browsed.
    func testAnItemOfOpenRecentThatIsGone() throws {
        writeSequence(3)
        for recursive in [true, false] {
            closeWindows(of: self.delegate)
            let delegate = try makeDelegate(toml: "[general]\nrecursive = \(recursive)\n")
            self.delegate = delegate
            let recent = delegate.openRecentMenu
            let menu = recent.makeMenu()
            for (name, count) in [("Weding", 0), ("gone.jpg", 4)] {
                let gone = URL(fileURLWithPath: folder.path + "/" + name, isDirectory: false)
                delegate.recentItems = RecentItems(note: { _ in }, urls: { [gone] }, clear: {})
                recent.menuNeedsUpdate(menu)
                let item = menu.items[0]
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
                let viewer = try viewer(of: delegate)
                XCTAssertTrue(spin(5) { !viewer.isListingPendingForTests })
                XCTAssertEqual(viewer.pipeline.files.count, count, "\(name), recursive = \(recursive)")
                guard count == 0 else { continue }
                XCTAssertEqual(hudMessage(viewer), "Peekaboo cannot read “Weding”\nNo such file or directory")
            }
        }
    }

    func testQuittingRemembersThePhotoOnScreenAndNotesTheLastOpens() throws {
        let memory = ResumeMemory()
        let delegate = makeDelegate(memory: memory)
        writeSequence(8)
        delegate.application(NSApp, open: [folder])
        let viewer = try viewer(of: delegate)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img00.jpg" && !viewer.isListingPendingForTests })
        viewer.perform(.jump(4))
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(memory.position(of: folder)?.name, "img04.jpg", "written before the app exits")
        XCTAssertEqual(delegate.recentItems.urls(), [folder])
    }
}
