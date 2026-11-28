import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The culling flow on a headless viewer: the cull counter with its target (#99), the key that turns auto-advance on
/// and off with its badge (#101), and going on in the direction of travel after a removal or a mark (#102).
final class CullTests: ViewerTestCase {
    private func hudContent(_ viewer: ViewerWindowController) -> HUDContent {
        let content: HUDContent? = property(hud(viewer), "content")
        return content ?? HUDContent()
    }

    private func hudLine(_ viewer: ViewerWindowController) -> String { hudContent(viewer).line }

    /// The parts of the HUD line before the dimensions: name, position, then the counts.
    private func hudStarts(_ viewer: ViewerWindowController, _ parts: [String], line: UInt = #line) {
        let shown = hudLine(viewer).components(separatedBy: "  ·  ")
        XCTAssertEqual(Array(shown.prefix(parts.count)), parts, hudLine(viewer), line: line)
    }

    private func current(_ viewer: ViewerWindowController) -> String? { viewer.pipeline.currentFile?.name }

    /// Writes the tags of `url` as the actions do; skips the test where the volume stores no Finder tags.
    private func mark(_ url: URL, flag: String? = nil, rating: Int = 0) throws {
        var tags = FileOperations.tags(of: url)
        if let flag { tags = FileOperations.flag(flag, in: tags) }
        if rating > 0 { tags = FileOperations.rating(rating, star: "★", in: tags) }
        try FileOperations().setTags(tags, of: url)
        guard !FileOperations.tags(of: url).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
    }

    private func marks(_ url: URL) -> CullMarks {
        FileOperations.marks(of: [FileOperations.imageFile(at: url)], star: "★")[0]
    }

    /// Until the folder's tags are read (the counter shows once they are).
    private func waitForTags(_ viewer: ViewerWindowController, line: UInt = #line) {
        let read = spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }
        XCTAssertTrue(read, "the folder's tags were not read", line: line)
    }

    private func press(_ viewer: ViewerWindowController, _ keyCode: Int, _ characters: String,
                       _ modifiers: NSEvent.ModifierFlags = [], line: UInt = #line) {
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: keyCode, characters: characters, modifiers: modifiers)),
                      "\(characters) was not handled", line: line)
    }

    // MARK: The cull counter (#99)

    /// `★3+ 2  ·  ✗ 1  ·  Picks 1/3`: the photos rated 3 stars or more, the rejects and the picks against the target, from
    /// the folder's tag read, then following every mark, undo and move in the frame of the action. Reaching the target
    /// says so; the picks-only view, whose position counts the picks, shows the target on its own.
    func testTheCullCounterCountsRatingsRejectsAndPicksAgainstTheTarget() throws {
        let viewer = try makeViewer(toml: "[cull]\ntarget = 3\n")
        let urls = writeSequence(8)
        try mark(urls[1], rating: 4)
        try mark(urls[2], flag: "reject")
        try mark(urls[3], rating: 2)
        try mark(urls[4], flag: "pick", rating: 5)
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        hudStarts(viewer, ["img00.jpg", "1/8", "★3+ 2", "✗ 1", "Picks 1/3"])

        viewer.perform(.rate(3))
        hudStarts(viewer, ["img00.jpg", "1/8", "★3+ 3", "✗ 1", "Picks 1/3"])
        viewer.perform(.flag("reject"))
        hudStarts(viewer, ["img00.jpg", "1/8", "★3+ 3", "✗ 2", "Picks 1/3"])
        viewer.perform(.next)
        viewer.perform(.rate(1))
        hudStarts(viewer, ["img01.jpg", "2/8", "★3+ 2", "✗ 2", "Picks 1/3"])
        viewer.perform(.flag("pick"))
        hudStarts(viewer, ["img01.jpg", "2/8", "★3+ 2", "✗ 2", "Picks 2/3"])
        XCTAssertEqual(toastText(viewer), "Pick")

        // The third pick reaches the target (a reject that becomes a pick); undo goes back below it, redo reaches it.
        viewer.perform(.next)
        viewer.perform(.flag("pick"))
        hudStarts(viewer, ["img02.jpg", "3/8", "★3+ 2", "✗ 1", "Picks 3/3"])
        XCTAssertEqual(toastText(viewer), "Pick · Target reached: 3 picks")
        viewer.perform(.undo)
        hudStarts(viewer, ["img02.jpg", "3/8", "★3+ 2", "✗ 2", "Picks 2/3"])
        XCTAssertEqual(toastText(viewer), "Undo: Tags")
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), "Redo: Tags · Target reached: 3 picks")
        viewer.perform(.flag("reject"))

        // A photo moved out of the folder leaves the counts.
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img03.jpg")
        hudStarts(viewer, ["img03.jpg", "3/7", "★3+ 2", "✗ 1", "Picks 2/3"])

        // In the picks-only view the position counts the picks, and the target shows on its own.
        viewer.perform(.picksOnly)
        hudStarts(viewer, ["img03.jpg", "Not a pick", "★3+ 2", "✗ 1", "Picks 2/3"])
        viewer.perform(.next)
        hudStarts(viewer, ["img04.jpg", "Picks 2/2", "★3+ 2", "✗ 1", "Target 3"])
        viewer.perform(.picksOnly)

        // Without a target, the pick counter is as before; without ratings of 3 stars or more, there is no such count.
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        try Data("[cull]\nmin_rating = 5\n".utf8).write(to: store.url)
        store.load()
        viewer.apply(store.config)
        hudStarts(viewer, ["img04.jpg", "4/7", "★5+ 1", "✗ 1", "Picks 2"])
        try Data("[cull]\nmin_rating = 0\n".utf8).write(to: store.url)
        store.load()
        viewer.apply(store.config)
        hudStarts(viewer, ["img04.jpg", "4/7", "✗ 1", "Picks 2"])
    }

    /// With `[rating] storage = "none"` no tags are read: no counts, no target.
    func testThereIsNoCounterWithoutFinderTagStorage() throws {
        let viewer = try makeViewer(toml: "[rating]\nstorage = \"none\"\n[cull]\ntarget = 40\n")
        let urls = writeSequence(3)
        try mark(urls[0], flag: "reject", rating: 4)
        openAndWait(viewer, [urls[0]])
        spin(0.3)
        hudStarts(viewer, ["img00.jpg", "1/3", "1200×800"])
    }

    // MARK: The direction of travel (#102)

    /// After a move (as after a trash or a delete), the photo shown is the neighbour in the direction of travel: the one
    /// before while browsing backwards, the one after while browsing forwards, the other one at an end of the set. Either
    /// was prefetched: it is on screen in the frame of the move (a prefetch hit).
    func testARemovalGoesOnInTheDirectionOfTravel() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(10)
        openAndWait(viewer, [urls[6]])
        /// Move the photo on screen out of the folder, once the neighbour in the direction of travel is prefetched.
        func moveOut(expecting name: String, line: UInt = #line) {
            let neighbour = viewer.pipeline.files.first { $0.name == name }!
            XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: neighbour).contains(.screen) },
                          "\(name) was not prefetched", line: line)
            let hits = viewer.pipeline.stats.hits
            viewer.perform(.move("./_out"))
            XCTAssertEqual(current(viewer), name, line: line)
            XCTAssertEqual(viewer.displayedFile?.name, name, "a prefetch hit shows in the frame of the move", line: line)
            XCTAssertEqual(viewer.pipeline.stats.hits, hits + 1, line: line)
        }
        viewer.perform(.previous)
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img04.jpg")
        moveOut(expecting: "img03.jpg")
        moveOut(expecting: "img02.jpg")  // still backwards
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img05.jpg")
        moveOut(expecting: "img06.jpg")
        // At the first photo, browsing backwards: the photo after it.
        viewer.perform(.first)
        viewer.perform(.next)
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img00.jpg")
        moveOut(expecting: "img01.jpg")
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["img01.jpg", "img02.jpg", "img06.jpg", "img07.jpg", "img08.jpg",
                                                           "img09.jpg"])
    }

    /// A set that changes around the photo on screen is no step of the user's: an undo that brings back a photo moved
    /// out while going backwards, and the redo of that move, keep going backwards, so marking goes on to the photo
    /// behind, not to one judged already.
    func testAnUndoOrARedoKeepsTheDirectionOfTravel() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        let urls = writeSequence(8)
        openAndWait(viewer, [urls[5]])
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img04.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img03.jpg")
        viewer.perform(.undo)
        XCTAssertEqual(current(viewer), "img04.jpg", "the undo shows the photo it brought back")
        XCTAssertEqual(viewer.pipeline.navigation.direction, -1)
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance ←")
        viewer.perform(.redo)
        XCTAssertEqual(current(viewer), "img03.jpg", "the redo goes on to the photo behind")
        viewer.perform(.undo)
        XCTAssertEqual(current(viewer), "img04.jpg")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(marks(urls[4]), CullMarks(reject: true))
        XCTAssertEqual(current(viewer), "img03.jpg", "rejected, then on backwards")
    }

    /// The other set changes that put another photo on screen are no steps either: a move that empties the picks-only
    /// view while going backwards (it shows the photo before, and still goes backwards), and a removal at either end of
    /// the set, which shows the other neighbour and keeps the direction.
    func testASetChangeAroundThePhotoIsNoStep() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        let urls = writeSequence(8)
        try mark(urls[3], flag: "pick")
        openAndWait(viewer, [urls[5]])
        waitForTags(viewer)
        viewer.perform(.picksOnly)
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img03.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertFalse(viewer.isPicksOnly, "the last pick left the view")
        XCTAssertEqual(current(viewer), "img02.jpg")
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance ←")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg", "rejected, then on backwards")
        // The last photo, going forwards: the photo before it shows, and the direction stays.
        viewer.perform(.last)
        viewer.perform(.previous)
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img07.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img06.jpg")
        XCTAssertEqual(viewer.pipeline.navigation.direction, 1)
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance →")
        // The first photo, going backwards: the photo after it shows, and the direction stays.
        viewer.perform(.first)
        viewer.perform(.next)
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img00.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img01.jpg")
        XCTAssertEqual(viewer.pipeline.navigation.direction, -1)
    }

    /// Home, End and the jumps set the direction of travel the way they move: Home and a jump ahead forwards, End and a
    /// jump back backwards, also when the move is one photo (Home from the second photo, End from the one before last).
    func testHomeEndAndTheJumpsGoOnTheWayTheyMove() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        let urls = writeSequence(24)
        openAndWait(viewer, [urls[1]])
        viewer.perform(.first)
        XCTAssertEqual(current(viewer), "img00.jpg")
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance →", "after Home")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg", "rejected, then on forwards")
        XCTAssertEqual(marks(urls[0]), CullMarks(reject: true))
        viewer.perform(.jump(10))
        XCTAssertEqual(current(viewer), "img11.jpg")
        XCTAssertEqual(viewer.pipeline.navigation.direction, 1, "after a jump ahead")
        viewer.perform(.next)
        viewer.perform(.next)
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img12.jpg")
        viewer.perform(.jump(-10))
        XCTAssertEqual(current(viewer), "img02.jpg")
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance ←", "after a jump back")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg", "rejected, then on backwards")
        viewer.perform(.jump(10))
        viewer.perform(.jump(10))
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img22.jpg")
        viewer.perform(.last)
        XCTAssertEqual(current(viewer), "img23.jpg")
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance ←", "after End")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img22.jpg", "rejected, then on backwards")
    }

    /// Marking and going on (shift+key, plain keys with `[rating] auto_advance`) goes on in the direction of travel; a
    /// key of the user's that runs another action, then `nav.next`, goes to the next image as written.
    func testMarkingThenGoingOnFollowsTheDirectionOfTravel() throws {
        let copies = root.appendingPathComponent("copies")
        let viewer = try makeViewer(toml: "[slots]\ncopies = \"\(copies.path)\"\n[keys]\n\"k\" = [\"file.copy:copies\", \"nav.next\"]\n")
        let urls = writeSequence(8)
        openAndWait(viewer, [urls[5]])
        viewer.perform(.previous)
        press(viewer, kVK_ANSI_X, "X", .shift)
        XCTAssertEqual(current(viewer), "img03.jpg", "reject, then on backwards")
        XCTAssertEqual(marks(urls[4]), CullMarks(reject: true))
        press(viewer, kVK_ANSI_3, "#", .shift)
        XCTAssertEqual(current(viewer), "img02.jpg")
        XCTAssertEqual(marks(urls[3]), CullMarks(rating: 3))
        press(viewer, kVK_ANSI_K, "k")
        XCTAssertEqual(current(viewer), "img03.jpg", "another action, then nav.next: the next image")
        // Forwards again.
        press(viewer, kVK_ANSI_P, "P", .shift)
        XCTAssertEqual(current(viewer), "img04.jpg")
        XCTAssertEqual(marks(urls[3]), CullMarks(pick: true, rating: 3))
        // The removal of the photo on screen while going forwards still shows the photo after it.
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img05.jpg")
    }

    // MARK: Auto-advance on and off (#101)

    /// `a` turns auto-advance on and off for the session: plain 0–9, p, x, u then also go on, in the direction of travel,
    /// and a badge says so (with that direction). Nothing is written: there is no config file before or after.
    func testTheAutoAdvanceKeyTurnsItOnAndOffForTheSession() throws {
        let viewer = try makeViewer()
        let configURL = root.appendingPathComponent("config.toml")
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[2]])
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img02.jpg", "auto-advance is off")
        XCTAssertFalse(viewer.isAutoAdvance)
        XCTAssertNil(hudContent(viewer).badge)

        press(viewer, kVK_ANSI_A, "a")
        XCTAssertTrue(viewer.isAutoAdvance)
        XCTAssertEqual(toastText(viewer), "Auto-advance: on")
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance →")
        press(viewer, kVK_ANSI_P, "p")
        XCTAssertEqual(current(viewer), "img03.jpg")
        XCTAssertEqual(marks(urls[2]), CullMarks(pick: true))
        press(viewer, kVK_ANSI_4, "4")
        XCTAssertEqual(current(viewer), "img04.jpg")
        XCTAssertEqual(marks(urls[3]), CullMarks(rating: 4))
        // Backwards: the badge turns, and marking goes on backwards.
        viewer.perform(.previous)
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance ←")
        press(viewer, kVK_ANSI_8, "8")
        XCTAssertEqual(current(viewer), "img02.jpg")
        press(viewer, kVK_ANSI_U, "u")
        XCTAssertEqual(current(viewer), "img01.jpg")
        XCTAssertEqual(marks(urls[2]), CullMarks())
        // shift+key goes on whether auto-advance is on or off; other keys are not touched.
        press(viewer, kVK_ANSI_A, "a")
        XCTAssertFalse(viewer.isAutoAdvance)
        XCTAssertEqual(toastText(viewer), "Auto-advance: off")
        XCTAssertNil(hudContent(viewer).badge)
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg")
        press(viewer, kVK_ANSI_X, "X", .shift)
        XCTAssertEqual(current(viewer), "img00.jpg", "shift+x still goes on, backwards")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "the toggle wrote a config file")
    }

    /// The session starts from `[rating] auto_advance`; `a` overrides it until the file's value changes (a reload with
    /// the same value keeps the session's choice), as `zoom.keep` does with `keep_zoom`.
    func testTheSessionStartsFromTheConfigAndFollowsItsChanges() throws {
        let viewer = try makeViewer(toml: "[rating]\nauto_advance = true\n")
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        func reload(_ toml: String) throws {
            try Data(toml.utf8).write(to: store.url)
            store.load()
            viewer.apply(store.config)
        }
        let urls = writeSequence(6)
        openAndWait(viewer, [urls[3]])
        XCTAssertTrue(viewer.isAutoAdvance)
        XCTAssertEqual(hudContent(viewer).badge, "Auto-advance →")
        viewer.perform(.previous)
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg", "the config's auto-advance goes on backwards too")
        press(viewer, kVK_ANSI_A, "a")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img01.jpg", "turned off for the session")
        try reload("[rating]\nauto_advance = true\n")
        XCTAssertFalse(viewer.isAutoAdvance, "the same value keeps the session's choice")
        press(viewer, kVK_ANSI_A, "a")
        try reload("[rating]\nauto_advance = false\n")
        XCTAssertFalse(viewer.isAutoAdvance, "a changed value replaces it")
        XCTAssertNil(hudContent(viewer).badge)
        press(viewer, kVK_ANSI_A, "a")
        press(viewer, kVK_ANSI_X, "x")
        XCTAssertEqual(current(viewer), "img00.jpg", "on for the session, over the file's false")
    }

    /// The key is free in every preset and context (`KeymapTests`); the help overlay, the Edit menu (with a check mark)
    /// and the Settings shortcut list show it.
    func testTheAutoAdvanceKeyShowsInTheHelpAndTheMenu() throws {
        XCTAssertEqual(KeyLabels.menuChord(for: .autoAdvance, in: Keymap.default), KeyChord(key: "a"))
        let section = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "Rate, Label & Pick" })
        XCTAssertTrue(section.lines.contains { $0.keys == "A" && $0.title == "Auto-Advance After Marking" }, "\(section.lines)")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        let item = try XCTUnwrap(edit.items.first { ($0.representedObject as? ActionBox)?.action == .autoAdvance })
        XCTAssertEqual(item.title, "Auto-Advance After Marking")
        XCTAssertEqual(item.keyEquivalent, "a")
        XCTAssertEqual(item.keyEquivalentModifierMask, [])
        let viewer = try makeViewer()
        XCTAssertTrue(viewer.canPerform(.autoAdvance, plainKeyEquivalent: false, keyWindow: nil), "no image needed")
    }
}
