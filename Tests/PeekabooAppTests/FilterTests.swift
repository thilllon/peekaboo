import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The filter (#98) on a headless viewer: each criterion and their AND, the quick key (the photo on screen's label, else
/// its flag), a photo whose marks stop matching, undo, the HUD, the image list, copying what the filter keeps, the
/// menu, several folders, and what a navigation costs.
final class FilterTests: ViewerTestCase {
    private func hudLine(_ viewer: ViewerWindowController) -> String {
        let content: HUDContent? = property(hud(viewer), "content")
        return content?.line ?? ""
    }

    /// The parts of the HUD line before the dimensions: name, position, then the counts.
    private func hudStarts(_ viewer: ViewerWindowController, _ parts: [String], line: UInt = #line) {
        let shown = hudLine(viewer).components(separatedBy: "  ·  ")
        XCTAssertEqual(Array(shown.prefix(parts.count)), parts, hudLine(viewer), line: line)
    }

    private func numbers(_ viewer: ViewerWindowController) -> [String] {
        viewer.pipeline.files.map { String($0.name.dropFirst(3).prefix(2)) }
    }

    private func current(_ viewer: ViewerWindowController) -> String? { viewer.pipeline.currentFile?.name }

    private func filter(_ viewer: ViewerWindowController) -> BrowseFilter? {
        let filter: BrowseFilter?? = property(viewer, "filter")
        return filter ?? nil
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

    /// Until the folder's tags are read.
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

    /// The quick key.
    private func pressSameLabel(_ viewer: ViewerWindowController, line: UInt = #line) {
        press(viewer, kVK_ANSI_V, "V", .shift, line: line)
    }

    /// Ten photos: 00 and 09 unmarked, 01 yellow, 02 a pick, 03 a reject, 04 a yellow pick of 4 stars, 05 of 3 stars, 06 a
    /// red pick, 07 a yellow reject, 08 a pick of 5 stars.
    private func writeCull(in directory: URL? = nil) throws -> [URL] {
        let urls = writeSequence(10, in: directory, width: 600, height: 400)
        try mark(urls[1], label: "yellow")
        try mark(urls[2], flag: "pick")
        try mark(urls[3], flag: "reject")
        try mark(urls[4], flag: "pick", rating: 4, label: "yellow")
        try mark(urls[5], rating: 3)
        try mark(urls[6], flag: "pick", label: "red")
        try mark(urls[7], flag: "reject", label: "yellow")
        try mark(urls[8], flag: "pick", rating: 5)
        return urls
    }

    // MARK: Criteria

    /// Each criterion keeps its photos in folder order (with the photo on screen, which stays until the user moves on),
    /// and the criteria together keep the photos that meet each of them.
    func testEachCriterionAndTheirAndKeepTheirPhotos() throws {
        let viewer = try makeViewer()
        let urls = try writeCull()
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        let alone: [(String, [String])] = [
            ("unflagged", ["00", "01", "05", "09"]),
            ("rejects", ["00", "03", "07"]),
            ("no_rejects", ["00", "01", "02", "04", "05", "06", "08", "09"]),
            ("rating:3", ["00", "04", "05", "08"]),
            ("rating:5", ["00", "08"]),
            ("unrated", ["00", "01", "02", "03", "06", "07", "09"]),
            ("label:yellow", ["00", "01", "04", "07"]),
            ("label:red", ["00", "06"]),
        ]
        for (criterion, expected) in alone {
            viewer.perform(.filter(criterion))
            XCTAssertEqual(numbers(viewer), expected, criterion)
            XCTAssertEqual(current(viewer), "img00.jpg", "the photo on screen stays: \(criterion)")
            XCTAssertEqual(viewer.menuState(for: .filter(criterion)), .on, criterion)
            viewer.perform(.filter(criterion))
            XCTAssertNil(filter(viewer), "\(criterion) again turns it off")
            XCTAssertEqual(viewer.pipeline.files.count, 10)
            XCTAssertEqual(toastText(viewer), "All photos: 10")
        }
        // The picks are the picks-only view's key.
        viewer.perform(.picksOnly)
        XCTAssertEqual(numbers(viewer), ["00", "02", "04", "06", "08"])
        XCTAssertTrue(viewer.isPicksOnly)
        viewer.perform(.picksOnly)

        let together: [([String], [String], String)] = [
            (["label:yellow", "no_rejects"], ["00", "01", "04"], "Not rejected, Yellow"),
            (["label:yellow", "rating:3"], ["00", "04"], "★3+, Yellow"),
            (["picks", "rating:4"], ["00", "04", "08"], "Picks, ★4+"),
            (["label:yellow", "picks"], ["00", "04"], "Picks, Yellow"),
            (["label:red", "label:yellow"], ["00", "01", "04", "06", "07"], "Red or Yellow"),
            (["unflagged", "unrated"], ["00", "01", "09"], "Unflagged, Unrated"),
        ]
        for (criteria, expected, name) in together {
            for criterion in criteria { viewer.perform(criterion == "picks" ? .picksOnly : .filter(criterion)) }
            XCTAssertEqual(numbers(viewer), expected, name)
            XCTAssertEqual(filter(viewer)?.name, name)
            for criterion in criteria where criterion != "picks" {
                XCTAssertEqual(viewer.menuState(for: .filter(criterion)), .on, "\(name): \(criterion)")
            }
            XCTAssertEqual(viewer.menuState(for: .picksOnly), criteria.contains("picks") ? .on : .off, name)
            XCTAssertEqual(viewer.menuState(for: .filter("label:blue")), .off)
            viewer.perform(.filter("none"))
            XCTAssertNil(filter(viewer))
            XCTAssertEqual(viewer.pipeline.files.count, 10)
        }
        // A rating or a flag replaces the one there is.
        viewer.perform(.filter("rating:5"))
        viewer.perform(.filter("rating:3"))
        XCTAssertEqual(filter(viewer), BrowseFilter(rating: .atLeast(3)))
        viewer.perform(.filter("no_rejects"))
        XCTAssertEqual(numbers(viewer), ["00", "04", "05", "08"])
        viewer.perform(.picksOnly)
        XCTAssertEqual(filter(viewer), BrowseFilter(flag: .picks, rating: .atLeast(3)))
        XCTAssertEqual(numbers(viewer), ["00", "04", "08"])
        viewer.perform(.filter("none"))

        // A filter that keeps no photo does not start; nor does one while the folder is listed, or without tags.
        viewer.perform(.filter("label:blue"))
        XCTAssertNil(filter(viewer))
        XCTAssertEqual(toastText(viewer), "No photos match Blue")
        viewer.perform(.filter("label:yellow"))
        viewer.perform(.filter("rating:5"))
        XCTAssertEqual(filter(viewer), BrowseFilter(labels: ColorLabels(color: "yellow")!), "a criterion that keeps nothing")
        XCTAssertEqual(toastText(viewer), "No photos match ★5+, Yellow")
    }

    func testFiltersAreOffWithoutFinderTagStorage() throws {
        let viewer = try makeViewer(toml: "[rating]\nstorage = \"none\"\n")
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        spin(0.3)
        for action in [Action.filter("label:yellow"), .filter("same")] {
            viewer.perform(action)
            XCTAssertNil(filter(viewer))
            XCTAssertEqual(toastText(viewer), "Filters are off ([rating] storage = \"none\")")
        }
        viewer.perform(.picksOnly)
        XCTAssertEqual(toastText(viewer), "Picks are off ([rating] storage = \"none\")")
    }

    // MARK: The quick key

    /// `shift+v` filters by the label of the photo on screen, and again shows every photo; on a photo without a label, by
    /// its flag: the picks-only view on a pick, the rejects on a reject, the unflagged photos on the others.
    func testTheQuickKeyFiltersByTheLabelOfThePhotoOnScreenElseItsFlag() throws {
        let viewer = try makeViewer()
        let urls = try writeCull()
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        XCTAssertEqual(KeyLabels.menuChord(for: .filter("same"), in: Keymap.default), KeyChord(key: "v", modifiers: .shift))

        pressSameLabel(viewer)
        XCTAssertEqual(numbers(viewer), ["01", "04", "07"])
        hudStarts(viewer, ["img01.jpg", "Yellow 1/3"])
        XCTAssertEqual(toastText(viewer), "Filter: Yellow · 3")
        pressSameLabel(viewer)
        XCTAssertNil(filter(viewer))
        XCTAssertEqual(current(viewer), "img01.jpg")
        XCTAssertEqual(toastText(viewer), "All photos: 10")

        // An unlabelled pick: the picks-only view, as `v` shows it.
        viewer.perform(.next)
        pressSameLabel(viewer)
        XCTAssertTrue(viewer.isPicksOnly)
        XCTAssertEqual(filter(viewer), .picks)
        XCTAssertEqual(numbers(viewer), ["02", "04", "06", "08"])
        hudStarts(viewer, ["img02.jpg", "Picks 1/4"])
        XCTAssertEqual(toastText(viewer), "Picks only: 4")
        pressSameLabel(viewer)
        XCTAssertFalse(viewer.isPicksOnly)

        // A reject, then a rated photo without a flag.
        viewer.perform(.next)
        pressSameLabel(viewer)
        XCTAssertEqual(numbers(viewer), ["03", "07"])
        hudStarts(viewer, ["img03.jpg", "Rejects 1/2"])
        pressSameLabel(viewer)
        viewer.perform(.jump(2))
        XCTAssertEqual(current(viewer), "img05.jpg")
        pressSameLabel(viewer)
        XCTAssertEqual(numbers(viewer), ["00", "01", "05", "09"])
        hudStarts(viewer, ["img05.jpg", "Unflagged 3/4"])

        // From another filter, the key filters by the photo's label; on a photo of that label, it shows every photo.
        viewer.perform(.filter("none"))
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img07.jpg")
        viewer.perform(.filter("rejects"))
        pressSameLabel(viewer)
        XCTAssertEqual(filter(viewer)?.name, "Yellow")
        XCTAssertEqual(numbers(viewer), ["01", "04", "07"])
        pressSameLabel(viewer)
        XCTAssertNil(filter(viewer))
    }

    // MARK: Leaving the filtered set, and undo

    /// A photo whose marks stop matching stays on screen until the user moves on, then leaves the filtered set; undo
    /// brings it back, the photo on screen staying. When the last one goes, the next move goes on among every photo.
    func testAPhotoThatStopsMatchingLeavesWhenTheUserMovesOnAndUndoBringsItBack() throws {
        let viewer = try makeViewer(toml: "[cull]\ntarget = 3\n")
        let urls = try writeCull()
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.filter("label:yellow"))
        hudStarts(viewer, ["img01.jpg", "Yellow 1/3", "★3+ 3", "✗ 2", "Picks 4/3"])
        viewer.perform(.label("red"))
        XCTAssertEqual(numbers(viewer), ["01", "04", "07"], "it stays until the user moves on")
        hudStarts(viewer, ["img01.jpg", "Filtered out", "★3+ 3", "✗ 2", "Picks 4/3", "Yellow 2"])
        viewer.perform(.label("yellow"))
        hudStarts(viewer, ["img01.jpg", "Yellow 1/3"])
        viewer.perform(.label("none"))
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img04.jpg")
        XCTAssertEqual(numbers(viewer), ["04", "07"])
        hudStarts(viewer, ["img04.jpg", "Yellow 1/2"])
        viewer.perform(.undo)
        XCTAssertEqual(numbers(viewer), ["01", "04", "07"], "undo brings it back")
        XCTAssertEqual(current(viewer), "img04.jpg")
        hudStarts(viewer, ["img04.jpg", "Yellow 2/3"])
        XCTAssertEqual(viewer.pipeline.files[0].name, "img01.jpg")

        // A reject leaves the photos that are not rejected the same way.
        viewer.perform(.filter("none"))
        viewer.perform(.filter("no_rejects"))
        XCTAssertEqual(numbers(viewer), ["00", "01", "02", "04", "05", "06", "08", "09"])
        viewer.perform(.flag("reject"))
        hudStarts(viewer, ["img04.jpg", "Filtered out"])
        viewer.perform(.previous)
        XCTAssertEqual(current(viewer), "img02.jpg")
        XCTAssertEqual(numbers(viewer), ["00", "01", "02", "05", "06", "08", "09"])
        viewer.perform(.undo)
        XCTAssertEqual(numbers(viewer), ["00", "01", "02", "04", "05", "06", "08", "09"])

        // The one red photo loses its label: nothing is left, and the next move goes on among every photo.
        viewer.perform(.filter("none"))
        viewer.perform(.jump(4))
        XCTAssertEqual(current(viewer), "img06.jpg")
        viewer.perform(.filter("label:red"))
        XCTAssertEqual(numbers(viewer), ["06"])
        viewer.perform(.label("none"))
        hudStarts(viewer, ["img06.jpg", "Filtered out", "★3+ 3", "✗ 2", "Picks 4/3", "Red: none left"])
        viewer.perform(.next)
        XCTAssertNil(filter(viewer))
        XCTAssertEqual(current(viewer), "img07.jpg")
        XCTAssertEqual(toastText(viewer), "Nothing left in Red: all photos")
    }

    /// The HUD names the filter and counts within it, the ends of the filtered set say so, and the counts of the cull
    /// follow as in the whole folder.
    func testTheHUDNamesTheFilterAndItsCount() throws {
        let viewer = try makeViewer()
        let urls = try writeCull()
        openAndWait(viewer, [urls[4]])
        waitForTags(viewer)
        viewer.perform(.filter("rating:3"))
        hudStarts(viewer, ["img04.jpg", "★3+ 1/3", "★3+ 3", "✗ 2", "Picks 4"])
        XCTAssertEqual(toastText(viewer), "Filter: ★3+ · 3")
        viewer.perform(.filter("label:yellow"))
        hudStarts(viewer, ["img04.jpg", "★3+, Yellow 1/1"])
        viewer.perform(.next)
        XCTAssertEqual(toastText(viewer), "Last in ★3+, Yellow")
        viewer.perform(.previous)
        XCTAssertEqual(toastText(viewer), "First in ★3+, Yellow")
        viewer.perform(.filter("label:yellow"))
        viewer.perform(.last)
        hudStarts(viewer, ["img08.jpg", "★3+ 3/3"])
        // The title names the photo the HUD does.
        viewer.updateTitleNow()   // as at a pause, or the Window menu about to show
        XCTAssertEqual(viewer.window?.title, "img08.jpg — ★3+ 3/3")
        // A photo moved out of the folder leaves the set and the counts; the last one ends the filter.
        viewer.perform(.move("./_out"))
        XCTAssertEqual(current(viewer), "img05.jpg")
        hudStarts(viewer, ["img05.jpg", "★3+ 2/2", "★3+ 2"])
        viewer.perform(.filter("none"))
        viewer.perform(.filter("rating:5"))
        XCTAssertEqual(toastText(viewer), "No photos match ★5+")
        viewer.perform(.filter("label:red"))
        viewer.perform(.next)
        XCTAssertEqual(current(viewer), "img06.jpg")
        viewer.perform(.move("./_out"))
        XCTAssertNil(filter(viewer))
        XCTAssertTrue(toastText(viewer)?.hasSuffix(" · nothing left in Red") == true, toastText(viewer) ?? "no toast")
    }

    // MARK: The image list

    /// The image list lists the photos the filter keeps; one that stops matching moves its row out when the user moves on.
    func testTheImageListListsOnlyThePhotosTheFilterKeeps() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = try writeCull()
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.imageList)
        let list: ImageListPanel = try XCTUnwrap(property(viewer, "imageList"))
        func display() {
            viewer.window?.layoutIfNeeded()
            viewer.window?.displayIfNeeded()
        }
        display()
        XCTAssertEqual(list.table.numberOfRows, 10)
        pressSameLabel(viewer)
        display()
        XCTAssertEqual(list.files.map(\.name), ["img01.jpg", "img04.jpg", "img07.jpg"])
        XCTAssertEqual(list.table.numberOfRows, 3)
        XCTAssertEqual(list.selectedRow, 0)
        viewer.perform(.label("none"))
        display()
        XCTAssertEqual(list.table.numberOfRows, 3, "it stays until the user moves on")
        let reloads = list.reloadCount
        viewer.perform(.next)
        display()
        XCTAssertEqual(list.files.map(\.name), ["img04.jpg", "img07.jpg"])
        XCTAssertEqual(list.table.numberOfRows, 2)
        XCTAssertEqual(list.selectedRow, 0)
        XCTAssertEqual(list.reloadCount, reloads, "moving on made every row anew")
        pressSameLabel(viewer)
        display()
        XCTAssertEqual(list.table.numberOfRows, 10)
        XCTAssertEqual(list.selectedRow, 4)
    }

    // MARK: Copying

    /// File › Copy Filtered Photos to… copies what the filter keeps, in folder order, as copying the picks does: never
    /// replacing a file, skipping what is there, after reading the tags again (the filtered set follows that read).
    func testCopyingThePhotosTheFilterKeeps() throws {
        let selects = root.appendingPathComponent("selects")
        let viewer = try makeViewer(toml: "[slots]\nselects = \"\(selects.path)\"\n")
        let urls = try writeCull()
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.copyFiltered("selects"))
        XCTAssertEqual(toastText(viewer), "No filter on: View › Filter chooses one")
        XCTAssertFalse(viewer.canPerform(.copyFiltered("ask"), plainKeyEquivalent: false, keyWindow: nil))
        XCTAssertFalse(viewer.canPerform(.filter("none"), plainKeyEquivalent: false, keyWindow: nil))

        viewer.perform(.filter("label:yellow"))
        XCTAssertTrue(viewer.canPerform(.copyFiltered("ask"), plainKeyEquivalent: false, keyWindow: nil))
        XCTAssertTrue(viewer.canPerform(.filter("none"), plainKeyEquivalent: false, keyWindow: nil))
        // Another app labels img09 yellow meanwhile (a tag change raises no folder event): the copy's own read finds it.
        try mark(urls[9], label: "yellow")
        viewer.perform(.copyFiltered("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(toastText(viewer), "Copied 4 photos to selects · ⌘Z")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selects.path).sorted(),
                       ["img01.jpg", "img04.jpg", "img07.jpg", "img09.jpg"])
        XCTAssertEqual(numbers(viewer), ["00", "01", "04", "07", "09"], "the filtered set follows the copy's read")
        viewer.perform(.copyFiltered("last"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("All") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(toastText(viewer), "All 4 photos are already in selects")
        // The picks-only view's copy is the picks'.
        viewer.perform(.filter("none"))
        viewer.perform(.picksOnly)
        viewer.perform(.copyFiltered("selects"))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Copied") == true }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(toastText(viewer), "Copied 3 of 4 picks to selects · 1 already there · ⌘Z")
    }

    // MARK: The menu

    /// View › Filter has every criterion, with the keys of the picks and of the photo on screen's label, and Clear Filter;
    /// File has Copy Filtered Photos to…; the help overlay lists the quick key.
    func testTheMenuListsEveryCriterion() throws {
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let view = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        let filters = try XCTUnwrap(view.items.first { $0.title == "Filter" }?.submenu)
        XCTAssertEqual(filters.items.map { $0.isSeparatorItem ? "-" : $0.title }, [
            "Picks", "Unflagged", "Rejects", "Hide Rejects", "-",
            "★ or More", "★★ or More", "★★★ or More", "★★★★ or More", "★★★★★", "Unrated", "-",
            "Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray", "-",
            "Same Label as This Photo", "Clear Filter",
        ])
        let actions = filters.items.compactMap { ($0.representedObject as? ActionBox)?.action }
        XCTAssertEqual(actions, [.picksOnly] + Action.filters.map(Action.filter))
        let picks = try XCTUnwrap(filters.items.first)
        XCTAssertEqual(picks.keyEquivalent, "v")
        XCTAssertEqual(picks.keyEquivalentModifierMask, [])
        let same = try XCTUnwrap(filters.items.first { ($0.representedObject as? ActionBox)?.action == .filter("same") })
        XCTAssertEqual(same.keyEquivalent, "v")
        XCTAssertEqual(same.keyEquivalentModifierMask, [.shift])
        XCTAssertFalse(view.items.contains { ($0.representedObject as? ActionBox)?.action == .picksOnly },
                       "the picks-only view is under Filter")
        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        XCTAssertTrue(file.items.contains { $0.title == "Copy Filtered Photos to…" })
        let section = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "Rate, Label & Pick" })
        XCTAssertTrue(section.lines.contains { $0.keys == "⇧V" && $0.title == "Filter: Same Label as This Photo" },
                      "\(section.lines)")
        XCTAssertEqual(KeyLabels.title(.filter("rating:3")), "Filter: ★★★ or More")
        XCTAssertEqual(KeyLabels.title(.filter("none")), "Clear Filter")
        XCTAssertEqual(KeyLabels.title(.copyFiltered("keep")), "Copy Filtered Photos to keep")
    }

    // MARK: Several folders, and a folder that changes

    /// With several folders open together the filter keeps the photos of every folder, in the order they browse.
    func testTheFilterWorksAcrossTheFolders() throws {
        let viewer = try makeViewer()
        let trip = try writeCull(in: root.appendingPathComponent("Trip", isDirectory: true))
        let home = writeSequence(3, in: root.appendingPathComponent("Home", isDirectory: true), width: 500, height: 300)
        try mark(home[2], label: "yellow")
        openAndWait(viewer, [trip[0].deletingLastPathComponent(), home[0].deletingLastPathComponent()], file: "img00.jpg")
        waitForTags(viewer)
        viewer.perform(.jump(1))
        pressSameLabel(viewer)
        XCTAssertEqual(viewer.pipeline.files.map { "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.name)" },
                       ["Trip/img01.jpg", "Trip/img04.jpg", "Trip/img07.jpg", "Home/img02.jpg"])
        viewer.perform(.last)
        hudStarts(viewer, ["Home › img02.jpg", "Yellow 4/4"])
    }

    /// A photo of the label that another app adds to the folder joins the filtered set: the rescan reads its tags.
    func testAPhotoAddedToTheFolderJoinsTheFilteredSet() throws {
        let viewer = try makeViewer()
        let urls = try writeCull()
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.filter("label:yellow"))
        let incoming = writeImage(root.appendingPathComponent("incoming.jpg"), width: 600, height: 400, gray: 0.3)
        try mark(incoming, label: "yellow")
        try FileManager.default.moveItem(at: incoming, to: folder.appendingPathComponent("img03b.jpg"))
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.map(\.name) == ["img01.jpg", "img03b.jpg", "img04.jpg", "img07.jpg"] },
                      "\(viewer.pipeline.files.map(\.name))")
        hudStarts(viewer, ["img01.jpg", "Yellow 1/4"])
    }

    /// Another app renames the photo on screen while a filter is on: it stays on screen under its new name, in the
    /// filtered set; a photo the filter keeps that another app deletes leaves it; when the last one goes, the photo on
    /// screen among them, the filter ends there, on the photo after it.
    func testARescanWithAFilterOnKeepsThePhotoOnScreenAndEndsInPlace() throws {
        let viewer = try makeViewer()
        let urls = try writeCull()
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        viewer.perform(.filter("label:yellow"))
        XCTAssertEqual(numbers(viewer), ["01", "04", "07"])
        let renamed = folder.appendingPathComponent("img01-final.jpg")
        try FileManager.default.moveItem(at: urls[1], to: renamed)
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.map(\.name) == ["img01-final.jpg", "img04.jpg", "img07.jpg"] },
                      "\(viewer.pipeline.files.map(\.name))")
        XCTAssertEqual(current(viewer), "img01-final.jpg")
        XCTAssertEqual(filter(viewer)?.name, "Yellow")
        XCTAssertTrue(spin(10) { self.hudLine(viewer).contains("Yellow 1/3") }, hudLine(viewer))
        try FileManager.default.removeItem(at: urls[4])
        try FileManager.default.removeItem(at: urls[7])
        XCTAssertTrue(spin(30) { viewer.pipeline.files.map(\.name) == ["img01-final.jpg"] },
                      "\(viewer.pipeline.files.map(\.name))")
        try FileManager.default.removeItem(at: renamed)
        XCTAssertTrue(spin(30) { self.filter(viewer) == nil }, "the filter did not end")
        XCTAssertEqual(current(viewer), "img02.jpg")
        XCTAssertEqual(viewer.pipeline.files.count, 7)
        XCTAssertEqual(toastText(viewer), "Nothing left in Yellow: all photos")
    }

    /// With several folders open together, a photo another app adds to one of them joins the filtered set at its place,
    /// and the photo on screen stays.
    func testAPhotoAddedToOneOfTheFoldersJoinsTheFilteredSet() throws {
        let viewer = try makeViewer()
        let trip = try writeCull(in: root.appendingPathComponent("Trip", isDirectory: true))
        let homeFolder = root.appendingPathComponent("Home", isDirectory: true)
        let home = writeSequence(3, in: homeFolder, width: 500, height: 300)
        try mark(home[2], label: "yellow")
        openAndWait(viewer, [trip[0].deletingLastPathComponent(), homeFolder], file: "img00.jpg")
        waitForTags(viewer)
        viewer.perform(.jump(4))
        XCTAssertEqual(current(viewer), "img04.jpg")
        viewer.perform(.filter("label:yellow"))
        func places() -> [String] {
            viewer.pipeline.files.map { "\($0.url.deletingLastPathComponent().lastPathComponent)/\($0.name)" }
        }
        XCTAssertEqual(places(), ["Trip/img01.jpg", "Trip/img04.jpg", "Trip/img07.jpg", "Home/img02.jpg"])
        let incoming = writeImage(root.appendingPathComponent("incoming.jpg"), width: 500, height: 300, gray: 0.3)
        try mark(incoming, label: "yellow")
        try FileManager.default.moveItem(at: incoming, to: homeFolder.appendingPathComponent("img00b.jpg"))
        XCTAssertTrue(spin(30) {
            places() == ["Trip/img01.jpg", "Trip/img04.jpg", "Trip/img07.jpg", "Home/img00b.jpg", "Home/img02.jpg"]
        }, "\(places())")
        XCTAssertEqual(current(viewer), "img04.jpg")
        hudStarts(viewer, ["Trip › img04.jpg", "Yellow 2/5"])
    }

    /// A colour label set through `NSURLLabelNumberKey` alone (another app's, or one from an older system: Finder's
    /// label number, no tag attribute), which Finder and the HUD show, is a colour the filter keeps and the quick key
    /// takes, from both reads.
    func testALabelNumberAloneIsAColourOfTheFilter() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5, width: 600, height: 400)
        for url in [urls[1], urls[3]] { try (url as NSURL).setResourceValue(6, forKey: .labelNumberKey) }
        guard FileOperations.finderLabel(atPath: urls[1].path) == 6 else {
            throw XCTSkip("volume does not store Finder info")
        }
        openAndWait(viewer, [urls[1]])
        waitForTags(viewer)
        let red = "● \(FileTags.labelNames[6])"
        XCTAssertTrue(spin(10) { self.hudLine(viewer).contains(red) }, hudLine(viewer))
        viewer.perform(.filter("label:red"))
        XCTAssertEqual(numbers(viewer), ["01", "03"])
        XCTAssertEqual(toastText(viewer), "Filter: Red · 2")
        viewer.perform(.filter("none"))
        pressSameLabel(viewer)
        XCTAssertEqual(filter(viewer)?.name, "Red")
        XCTAssertEqual(numbers(viewer), ["01", "03"])
        hudStarts(viewer, ["img01.jpg", "Red 1/2"])
    }

    // MARK: Speed

    /// A filter that ends keeps what was decoded around the photo on screen (#149), as the picks-only view does: the
    /// next photo of the folder, which the filter left out, is still decoded, and the next key press shows it in its
    /// own frame.
    func testEndingAFilterKeepsTheDecodedNeighbours() throws {
        let pressure = MemoryPressureEvents()
        let viewer = try makeViewer()
        let urls = writeSequence(30, width: 600, height: 400)
        for k in [0, 10, 20] { try mark(urls[k], label: "yellow") }
        openAndWait(viewer, [urls[10]])
        waitForTags(viewer)
        let next = viewer.pipeline.files[11]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: next).contains(.screen) }, "the next photo was not prefetched")
        viewer.perform(.filter("label:yellow"))
        XCTAssertEqual(numbers(viewer), ["00", "10", "20"])
        let nextYellow = viewer.pipeline.files[2]
        XCTAssertTrue(spin(10) { viewer.pipeline.cachedTiers(for: nextYellow).contains(.screen) }, "not prefetched")
        viewer.perform(.filter("label:yellow"))
        XCTAssertNil(filter(viewer))
        try pressure.skipIfAny(dropping: "what the filter set aside")
        XCTAssertTrue(viewer.pipeline.cachedTiers(for: next).contains(.screen), "the filter let the next photo go")
        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile, next, "the next photo did not show in the frame of the key press")
    }

    /// Rule #1: on 5,000 photos, starting and ending a filter costs the main thread what the picks-only view does (the
    /// whole action: the set, the pipeline's `setFiles`, the prefetch restart, the HUD and the toast). A set change
    /// costs for the set it leaves and for the one it takes (the pipeline looks up in the new set every file that has
    /// state, and builds the new set's lookup): starting the picks-only view leaves the folder for its 100 photos, and
    /// ending it takes the folder back. So starting a filter that keeps k of the photos may cost what starting the
    /// picks-only view does and k / 5,000 of what ending it does, twice over or 1 ms more; ending it, the reverse. The
    /// marks: a pick on 1 in 50 photos, a colour on 1 in 20, a reject on 1 in 10, a rating on 1 in 4
    /// (`peekaboo-bench picks` has the same).
    ///
    /// Measured as the navigation costs are, so that a busy machine slows every action alike (#178): in rounds, each of
    /// which starts and ends every filter in the same order, so that an action finds the same pipeline in every round,
    /// once it has settled (`settleNavigation`, then the preview sweep done: it tries again the files a set change
    /// brought back, whose state the change before dropped), and from a main thread kept busy for 40 ms, which puts it
    /// on a performance core where there is one. Each action is measured in main-thread CPU time and in the time
    /// blocked (`measureTurn`). Its CPU time is held to the bound that the picks-only view's actions of the same round
    /// set, and the median of those rounds decides: a slow stretch of a busy machine slows the actions of a round alike,
    /// and one lucky round of the picks-only view does not set the bound for all. (The best of each action's rounds
    /// against the picks-only view's best put the start of a filter that keeps a quarter or more of the folder past its
    /// bound in 2 runs of 8 on efficiency cores under load: there one round of the picks-only view could come in at 0.7
    /// of its others, and a longer action seldom gets a round as lucky as that.) When an action's median of 9 rounds
    /// breaks its bound, 9 more rounds of every action follow, and the median of all 18 decides. The time blocked is
    /// judged the same way, where the picks-only view waits for next to nothing itself: in the median round, 1 ms more
    /// at most than the picks-only view's start (for a start) or end (for an end) in the same round. (The best of each
    /// action's rounds against the picks-only view's best failed the start of Unflagged on CI twice, 1.06 and 1.10 ms
    /// against a best of 0 for the picks-only view, #178: on a busy machine a round is now and then blocked for 5–20 ms,
    /// and one round of the shorter action that escaped set the bound for all, as it once did for the CPU time.) And
    /// counted in every action's turn: one set handed to the pipeline and one lookup of it built, never one per file,
    /// and as many info lines as the picks-only view draws (the photo's and its neighbours').
    func testStartingAndEndingAFilterCostsWhatThePicksOnlyViewDoes() throws {
        let viewer = try makeViewer()
        // Every preview counts as cheap, whatever this machine measures: the sweep tries the files itself, as on a
        // quiet machine. On a busy one the cost model hands them to QuickLook, which takes minutes for thousands.
        var config = viewer.pipeline.config
        config.tuning.cheapPreviewMs = .infinity
        viewer.pipeline.updateConfig(config)
        let photo = writeImage(folder.appendingPathComponent("IMG_02500.jpg"), width: 600, height: 400, gray: 0.4)
        try mark(photo, flag: "pick")
        let ops = FileOperations()
        for i in 0..<5000 where i != 2500 {
            let url = folder.appendingPathComponent(String(format: "IMG_%05d.jpg", i))
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard i % 50 == 0 || i % 20 == 7 || i % 10 == 3 || i % 4 == 1 else { continue }
            var tags = FileOperations.Tags()
            if i % 50 == 0 { tags = FileOperations.flag("pick", in: tags) }
            if i % 10 == 3 { tags = FileOperations.flag("reject", in: tags) }
            if i % 4 == 1 { tags = FileOperations.rating(3, star: "★", in: tags) }
            if i % 20 == 7 { tags = FileOperations.label("yellow", in: tags) }
            try ops.setTags(tags, of: url)
        }
        openAndWait(viewer, [photo])
        waitForTags(viewer)
        let photos = viewer.pipeline.files.count
        XCTAssertEqual(photos, 5000)
        let window = try XCTUnwrap(viewer.window)
        let filters: [(name: String, action: Action)] = [
            ("Picks", .picksOnly), ("Yellow", .filter("label:yellow")), ("★3+", .filter("rating:3")),
            ("Unflagged", .filter("unflagged")), ("Not rejected", .filter("no_rejects")),
        ]
        let rounds = 9
        // Each filter's start (action 2f) and end (2f + 1), then the change from Yellow to Not rejected, Yellow: the
        // samples by action, part and round, in ms, and how much each counter grew, by action and round.
        let actions = 2 * filters.count + 1
        var samples = [[[Double]]](repeating: Array(repeating: [], count: NavigationCosts.Part.allCases.count),
                                   count: actions)
        var counts = [[[Int]]](repeating: [], count: actions)
        var kept = [Int](repeating: 0, count: filters.count)
        let meter = BlockedTime()
        defer { meter.stop() }
        // The sets handed to the pipeline, the lookups of a whole set it built, and the info lines built.
        func counters() -> [Int] {
            [viewer.pipeline.filesRevision, viewer.pipeline.stats.positionRebuilds, viewer.linesBuilt]
        }
        // Until no sweep job is queued or running and the sweep tried nothing more, twice in a row across a drain of
        // the main queue (where its outcomes, and the plans after them, are handled). False, with the failure
        // recorded, when that never came about.
        func sweepEnded(_ point: String) -> Bool {
            var tried = -1, quiet = 0
            let deadline = Date().addingTimeInterval(60)
            while quiet < 2 {
                guard Date() < deadline else {
                    XCTFail("the sweep did not end, \(point): \(viewer.pipeline.schedulerState)")
                    return false
                }
                drainMainQueue()
                let state = viewer.pipeline.schedulerState, stats = viewer.pipeline.stats
                let now = stats.failures + stats.sweepDecodes + stats.quickLookPreviews + stats.wasted
                quiet = now == tried && !state.contains(":sweep:") && state.contains(" sweep=0") ? quiet + 1 : 0
                tried = now
                spin(0.005)
            }
            return true
        }
        // Settles, then measures `action` as action `a` of `round` (-1: a first round, not measured, in which the code
        // and the pipeline warm up). The first settle waits 120 ms after the last action, by when the plan that queues
        // the sweep has run (20 ms after it); the one after the sweep is quick. Then 40 ms of the main thread's own
        // work, so that every action runs on a performance core where there is one: a thread that has waited starts on
        // an efficiency core as often as not (an M4 Pro, idle or busy), where a turn costs 2–4× the CPU time, and moves
        // only after some tens of ms of work (5 ms were not enough). Without it, the actions after a long sweep (most
        // starts) ran on performance cores, and the others (the ends) on either.
        func measure(_ action: Action, _ a: Int, _ round: Int, _ place: String) -> Bool {
            let point = "before \(place), round \(round)"
            guard settleNavigation(viewer, step: true, point), sweepEnded(point),
                  settleNavigation(viewer, step: true, point) else { return false }
            let warm = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + 40_000_000
            while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < warm {}
            let counted = counters()
            let parts = measureTurn(window, meter) { viewer.perform(action) }
            if round >= 0 {
                for part in NavigationCosts.Part.allCases { samples[a][part.rawValue].append(parts[part.rawValue]) }
                counts[a].append(zip(counters(), counted).map { $0 - $1 })
            }
            return true
        }
        // Every filter started and ended, then the change, in each of `rounds`. False when an action did not settle.
        func play(_ rounds: Range<Int>) -> Bool {
            for round in rounds {
                for (f, filter) in filters.enumerated() {
                    guard measure(filter.action, 2 * f, round, "starting \(filter.name)") else { return false }
                    XCTAssertEqual(self.filter(viewer)?.name, filter.name)
                    kept[f] = viewer.pipeline.files.count
                    guard measure(filter.action, 2 * f + 1, round, "ending \(filter.name)") else { return false }
                    XCTAssertNil(self.filter(viewer))
                }
                viewer.perform(.filter("label:yellow"))
                guard measure(.filter("no_rejects"), actions - 1, round, "changing Yellow") else { return false }
                XCTAssertEqual(filter(viewer)?.name, "Not rejected, Yellow")
                viewer.perform(.filter("none"))
            }
            return true
        }
        func best(_ a: Int, _ part: NavigationCosts.Part) -> Double { samples[a][part.rawValue].min() ?? .infinity }
        func name(_ a: Int) -> String {
            a == actions - 1 ? "changing Yellow" : "\(a % 2 == 0 ? "starting" : "ending") \(filters[a / 2].name)"
        }
        // A filter's action's CPU time as a fraction of what it may cost, round by round: for a start, what starting
        // the picks-only view and `share` of what ending it cost in the same round, twice over or 1 ms more; for an end,
        // the reverse. The median of the rounds (of an even number, the higher of the middle two). Debug builds: a
        // release build's numbers are in the pull requests.
        func fraction(_ a: Int) -> Double {
            let share = Double(kept[a / 2]) / Double(photos)
            let cpu = NavigationCosts.Part.cpu.rawValue
            let start = samples[0][cpu], end = samples[1][cpu], own = a % 2 == 0 ? start : end
            let other = a % 2 == 0 ? end : start
            let fractions = samples[a][cpu].indices.map { round -> Double in
                let bar = own[round] + share * other[round]
                return samples[a][cpu][round] / max(2 * bar, bar + 1)
            }.sorted()
            return fractions.isEmpty ? .infinity : fractions[fractions.count / 2]
        }
        // How much longer a filter's action was blocked than the picks-only view's start (for a start) or end (for an
        // end) of the same round, in ms: the median of the rounds (of an even number, the higher of the middle two).
        func waits(_ a: Int) -> Double {
            let blocked = NavigationCosts.Part.blocked.rawValue, own = samples[a % 2][blocked]
            let excess = samples[a][blocked].indices.map { samples[a][blocked][$0] - own[$0] }.sorted()
            return excess.isEmpty ? .infinity : excess[excess.count / 2]
        }
        // A wait (a lock or a queue it shares with another thread, a sleep) costs no CPU time and holds the frame back
        // all the same. Bounded where the picks-only view waits for next to nothing itself (not on every machine).
        func waitsBounded() -> Bool { max(best(0, .blocked), best(1, .blocked)) < 0.5 }
        let filterActions = 2..<actions - 1
        guard play(-1..<rounds) else { return }
        if filterActions.contains(where: { fraction($0) >= 1 || waitsBounded() && waits($0) >= 1 }) {
            print("filter: an action's median of \(rounds) rounds broke its bound: \(rounds) rounds more")
            guard play(rounds..<2 * rounds) else { return }
        }
        let measured = samples[0][NavigationCosts.Part.cpu.rawValue].count
        func report(_ a: Int) -> String {
            let bound = filterActions.contains(a) ? String(format: " (median %.2f of its bound)", fraction(a)) : ""
            let wait = filterActions.contains(a) ? String(format: " (median %+.3f ms on the picks-only view's)", waits(a))
                : ""
            return String(format: "%.3f ms CPU%@, blocked %.3f ms%@ (wall %.3f ms)", best(a, .cpu), bound,
                          best(a, .blocked), wait, best(a, .wall))
        }
        for (f, filter) in filters.enumerated() {
            print("filter \(filter.name) on \(photos) photos (\(kept[f]) kept), main thread, best of \(measured) "
                  + "rounds: start \(report(2 * f)); end \(report(2 * f + 1))")
        }
        print("filter Yellow → Not rejected, Yellow, main thread, best of \(measured) rounds: \(report(actions - 1))")
        // One set and one lookup in every turn, and the info lines of starting the picks-only view.
        let lines = counts[0].first?[2] ?? 0
        for a in 0..<actions {
            // The first round that counted otherwise, if any, for each counter.
            for (k, expected) in [1, 1, lines].enumerated() {
                guard let round = counts[a].firstIndex(where: { $0[k] != expected }) else { continue }
                let count = counts[a][round][k]
                XCTFail("\(name(a)), round \(round): " + ["handed the pipeline \(count) sets",
                        "built \(count) lookups of a whole set",
                        "built \(count) info lines, the picks-only view \(lines)"][k])
            }
        }
        for a in filterActions {
            XCTAssertLessThan(fraction(a), 1, "\(name(a)) costs more than the picks-only view")
            if waitsBounded() { XCTAssertLessThan(waits(a), 1, "\(name(a)) waits longer than the picks-only view") }
        }
        if !waitsBounded() {
            print(String(format: "filter: the picks-only view is blocked %.3f ms here: the time blocked is not bounded",
                         max(best(0, .blocked), best(1, .blocked))))
        }
    }

    /// Rule #1: moving on from a photo that left a filter that keeps most of the folder (Unflagged, after a pick: a
    /// pass of a cull) costs the main thread what any other step does. The photo leaves the filtered set in place
    /// (`ImagePipeline.removeFile`); a new set of 5,000 files on the swept pipeline cost each such step ~1.1 ms more in
    /// a release build, ~4.7 ms in a debug one. 5,000 photos, the pipeline idle; the step after a pick, interleaved
    /// with the step without a mark and with the step after a pick in the whole folder; the navigation's part before
    /// the image swap (the trace's `nav main thread: pipeline`) and the whole action.
    func testMovingOnFromAPhotoThatLeftTheFilterCostsWhatAnyStepDoes() throws {
        let viewer = try makeViewer()
        let photo = writeImage(folder.appendingPathComponent("IMG_00100.jpg"), width: 600, height: 400, gray: 0.4)
        for i in 0..<5000 where i != 100 {
            let url = folder.appendingPathComponent(String(format: "IMG_%05d.jpg", i))
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        openAndWait(viewer, [photo])
        waitForTags(viewer)
        XCTAssertEqual(viewer.pipeline.files.count, 5000)
        viewer.perform(.flag("pick"))
        guard FileOperations.isPicked(photo) else { throw XCTSkip("volume does not store Finder tags") }
        // Once the pipeline is idle (its sweep has tried the files around), so that every step meets the same pipeline.
        let idle = Locked(false)
        viewer.pipeline.runWhenIdle(lane: .cpu) { idle.mutate { $0 = true } }
        XCTAssertTrue(spin(60) { idle.value }, "the pipeline never became idle")
        /// The navigation's part before the swap, and the whole `next`.
        func step(after action: Action?) -> (navigation: Double, action: Double) {
            if let action { viewer.perform(action) }
            spin(0.05)
            let started = Trace.now()
            viewer.perform(.next)
            return (viewer.lastNavigationPipelineMs, Trace.ms(since: started))
        }
        var whole: [(navigation: Double, action: Double)] = [], stays = whole, leaves = whole
        for _ in 0..<15 {
            whole.append(step(after: .flag("pick")))
            viewer.perform(.filter("unflagged"))
            XCTAssertEqual(filter(viewer)?.name, "Unflagged")
            stays.append(step(after: nil))
            let count = viewer.pipeline.files.count
            leaves.append(step(after: .flag("pick")))
            XCTAssertEqual(viewer.pipeline.files.count, count - 1, "the picked photo did not leave the filtered set")
            let position = "Unflagged \(viewer.pipeline.index + 1)/\(count - 1)"
            hudStarts(viewer, [viewer.pipeline.currentFile?.name ?? "", position])
            viewer.perform(.filter("none"))
        }
        func median(_ times: [Double]) -> Double { times.sorted()[times.count / 2] }
        let navigation = (whole: median(whole.map { $0.navigation }), stays: median(stays.map { $0.navigation }),
                          leaves: median(leaves.map { $0.navigation }))
        let action = (whole: median(whole.map { $0.action }), stays: median(stays.map { $0.action }),
                      leaves: median(leaves.map { $0.action }))
        print(String(format: "next on 5000 photos, main thread (medians), before the swap / the whole action: "
                     + "%.3f / %.3f ms after a pick in the whole folder, %.3f / %.3f ms in Unflagged without a mark, "
                     + "%.3f / %.3f ms in Unflagged after a pick (the photo leaves the set)", navigation.whole,
                     action.whole, navigation.stays, action.stays, navigation.leaves, action.leaves))
        // Catches ~0.5 ms more before the swap on a quiet machine (the removal costs ~0.05 ms in a debug build), and
        // ~1 ms more for the whole action, relative on a loaded one.
        let plain = max(navigation.stays, navigation.whole)
        XCTAssertLessThan(navigation.leaves, max(2 * plain, plain + 0.5),
                          "moving on from a photo that left the filter costs the navigation more than another step")
        let plainAction = max(action.stays, action.whole)
        XCTAssertLessThan(action.leaves, max(2 * plainAction, plainAction + 1),
                          "moving on from a photo that left the filter costs more than another step")
    }

    /// Rule #1: a navigation costs the main thread the same with a filter on as in the whole folder (one lookup more for
    /// the photo it leaves): a step and a step back from the 21st photo of each set, and a run of steps from the first,
    /// at a user's pace (steps, not skims). Measured as the image list's cost is, so that a busy machine slows both
    /// alike (#160): the best of interleaved rounds, each action from the same settled state, in CPU time and in the
    /// time blocked (`measureNavigation`). And counted in every action's turn: the browsing set stays as it is (every
    /// photo of the filtered set matches, so none leaves it), and the filter builds no more info lines than the folder
    /// (a step swaps in its line, drawn ahead, and builds the new neighbours'). The CPU time may be twice the folder's
    /// or 1 ms more, and the time blocked 1 ms longer (`assertBounds`): where a navigation costs the folder 0.3–0.6 ms
    /// (an M4 Pro), only 1 ms or more of extra work or waiting with a filter on fails the test; the counts catch extra
    /// lines and a changed set however cheap.
    func testNavigationCostsTheSameWithAFilterOn() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(60, width: 1600, height: 1067)
        for url in stride(from: 0, to: 60, by: 2).map({ urls[$0] }) { try mark(url, label: "yellow") }
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer)
        viewer.perform(.filter("label:yellow"))
        XCTAssertEqual(viewer.pipeline.files.count, 30)
        viewer.perform(.filter("label:yellow"))
        XCTAssertNil(filter(viewer))
        let moves = [
            NavigationMove(name: "next / previous", start: 20, actions: [.next, .previous], rounds: 10),
            NavigationMove(name: "10 × next from the first photo", start: 0, actions: Array(repeating: .next, count: 10),
                           rounds: 3),
        ]
        let yellow = Action.filter("label:yellow")
        func side(_ s: Int) { if (filter(viewer) != nil) != (s == 1) { viewer.perform(yellow) } }
        // On the start photo after a jump, heading back, with the info lines of its neighbours alone drawn ahead (the
        // filter off and on again, or on and off, draws them anew).
        func arrive() { for action in [Action.jump(2), .jump(-2), yellow, yellow] { viewer.perform(action) } }
        // Counted in each action's turn: the browsing set's revision, and the info lines built.
        guard let costs = measureNavigation(viewer, moves, sides: ("in the folder", "with a filter on"), steps: true,
                                            side: side, arrive: arrive,
                                            counters: { [viewer.pipeline.filesRevision, viewer.linesBuilt] }) else { return }
        for (m, move) in moves.enumerated() {
            print(costs.report(m) + "; lines built \(costs.total(1, m, 0)), \(costs.total(1, m, 1))")
            costs.assertBounds(m)
            XCTAssertEqual(costs.most(0, m, 0) + costs.most(0, m, 1), 0, "\(move.name): a navigation changed the set")
            XCTAssertLessThanOrEqual(costs.total(1, m, 1), costs.total(1, m, 0),
                                     "\(move.name): a filter on builds more info lines")
        }
    }
}
