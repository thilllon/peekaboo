import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The photos selected in the thumbnail grid side by side (`view.compare` there, #115), on a headless viewer: the panes and
/// every step go through them and no others, the info line says which of them each is, and what ends it. The Trash is a folder of
/// the test's.
final class CompareSelectedTests: GridMouseCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    // MARK: Helpers

    /// Photos 0… of the set, by their places; nil: an empty pane.
    private typealias Panes = [Int?]

    /// A folder of `count` photos with `photos` selected, the last one last (it has the border), and `panes` of them compared
    /// with the key of the grid.
    private func compare(_ photos: [Int], of count: Int = 15, panes: Int = 2, toml: String? = nil, pick: (Int) -> Bool = { _ in false },
                         line: UInt = #line) throws -> (ViewerWindowController, GridWindowController) {
        let (viewer, grid) = try openFolder(count, toml: toml, pick: pick, line: line)
        select(grid, photos)
        compareKey(viewer, panes)
        XCTAssertFalse(viewer.gridInFront, "the viewer comes forward", line: line)
        XCTAssertEqual(viewer.comparePanesForTests?.count, panes, line: line)
        return (viewer, grid)
    }

    private func select(_ grid: GridWindowController, _ photos: [Int]) {
        let clip = grid.scroll.contentView
        for (k, photo) in photos.enumerated() {
            clip.scroll(to: CGPoint(x: 0, y: max(0, grid.tiles.layout.frame(of: photo).maxY - clip.bounds.height)))
            click(grid, photo, k == 0 ? [] : .command)
        }
    }

    private func compareKey(_ viewer: ViewerWindowController, _ panes: Int) {
        if panes == 2 { key(viewer, kVK_ANSI_S, "S", .shift) } else { key(viewer, kVK_ANSI_D, "D", .shift) }
    }

    private func panes(_ viewer: ViewerWindowController) -> Panes? {
        viewer.comparePanesForTests?.panes.map { pane in pane.file.flatMap { viewer.pipeline.index(of: $0.url, name: $0.name) } }
    }

    /// The panes show `expected`, the outlined one `photo` of the set, which is on screen.
    private func assertPanes(_ viewer: ViewerWindowController, _ expected: Panes, _ photo: Int, _ message: String = "",
                             line: UInt = #line) {
        XCTAssertEqual(panes(viewer), expected, message, line: line)
        XCTAssertEqual(viewer.pipeline.index, photo, message, line: line)
        XCTAssertEqual(viewer.comparePanesForTests.map { expected[$0.selected] }, photo, "outlined " + message, line: line)
    }

    /// One photo is on screen, `photo` of the set, and the steps go through all of the set.
    private func assertOnePhoto(_ viewer: ViewerWindowController, _ photo: Int, line: UInt = #line) {
        XCTAssertNil(viewer.comparePanesForTests, "compare mode is over", line: line)
        XCTAssertNil(viewer.pipeline.subset, line: line)
        XCTAssertEqual(viewer.pipeline.index, photo, line: line)
        XCTAssertTrue(spin(20) { viewer.displayedFile == viewer.pipeline.currentFile }, line: line)
        XCTAssertTrue(spin(20) { self.renderer(viewer).image?.pixels === viewer.pipeline.best(for: viewer.pipeline.files[photo])?.pixels },
                      "the single view shows it", line: line)
    }

    /// The first parts of the info line after the name.
    private func position(_ viewer: ViewerWindowController, parts: Int = 2) -> [String] {
        Array((viewer.builtHUDContentForTests?.line ?? "").components(separatedBy: "  ·  ").dropFirst().prefix(parts))
    }

    private func shownLine(_ viewer: ViewerWindowController) -> String? { (property(hud(viewer), "content") as HUDContent?)?.line }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "it did not end", line: line)
        XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests }, "it is not listed", line: line)
        drainMainQueue(line: line)
    }

    private func waitForToast(_ viewer: ViewerWindowController, _ text: String, line: UInt = #line) {
        XCTAssertTrue(spin(10) { self.toast(viewer).contains(text) }, "“\(toast(viewer))”", line: line)
    }

    private static let notCompared = "this photo is not one of those compared"

    // MARK: Which photos, and in which order

    /// The panes and the arrows go through the photos selected alone, Home, End and the jumps too, and at either end a toast says
    /// so. The info line and VoiceOver say which of them each is, and its place in the folder. Esc: that photo alone, among all of
    /// the folder; Esc again: the grid, everything selected as before, the border on that photo.
    func testTheStepsGoThroughTheSelectedAlone() throws {
        let (viewer, grid) = try compare([14, 12, 8, 4, 1])
        assertPanes(viewer, [1, 4], 1)
        XCTAssertEqual(toast(viewer), "Compare 2 of the 5 selected · click or arrows select · Esc: one photo")
        XCTAssertEqual(position(viewer), ["1 of 5 selected", "2/15"])
        arrow(viewer, .right)
        assertPanes(viewer, [1, 4], 4)
        arrow(viewer, .right)
        assertPanes(viewer, [4, 8], 8)
        XCTAssertEqual(position(viewer), ["3 of 5 selected", "9/15"])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        XCTAssertEqual((view.accessibilityChildren() as? [ViewerElement])?.map { $0.accessibilityValue() as? String },
                       ["2 of 5 selected, 5 of 15", "selected, 3 of 5 selected, 9 of 15"])
        arrow(viewer, .left)
        arrow(viewer, .left)
        assertPanes(viewer, [1, 4], 1)
        arrow(viewer, .left)
        assertPanes(viewer, [1, 4], 1)
        XCTAssertEqual(toast(viewer), "First selected photo")
        viewer.run([.last])
        assertPanes(viewer, [12, 14], 14)
        arrow(viewer, .right)
        assertPanes(viewer, [12, 14], 14)
        XCTAssertEqual(toast(viewer), "Last selected photo")
        viewer.run([.jump(-3)])
        assertPanes(viewer, [4, 8], 4)
        viewer.run([.jump(100)])
        assertPanes(viewer, [12, 14], 14)
        viewer.run([.first])
        assertPanes(viewer, [1, 4], 1)
        viewer.run([.next])
        waitForPhoto(viewer)

        escape(viewer)
        assertOnePhoto(viewer, 4)
        XCTAssertEqual(position(viewer, parts: 1), ["5/15"])
        XCTAssertEqual(viewer.pipeline.neighbour(1), 5)
        XCTAssertFalse(viewer.gridInFront)
        escape(viewer)
        XCTAssertTrue(viewer.gridInFront)
        assertSelected(viewer, [1, 4, 8, 12, 14], cursor: 4)
        XCTAssertEqual(grid.window?.isVisible, true)
    }

    /// First comes the photo with the border if it is selected, else the next one after it that is, else the last one.
    func testWhichPhotoComesFirst() throws {
        let (viewer, grid) = try openFolder(15)
        func first(_ border: Int, _ expected: Panes, _ photo: Int, line: UInt = #line) {
            if !viewer.gridInFront { viewer.run([.escape, .grid]) }
            select(grid, [2, 5, 9, 12])
            click(grid, border, .command)
            click(grid, border, .command)
            if ![2, 5, 9, 12].contains(border) {
                XCTAssertEqual(selected(viewer), [2, 5, 9, 12], line: line)
            }
            XCTAssertEqual(viewer.pipeline.index, border, line: line)
            compareKey(viewer, 2)
            assertPanes(viewer, expected, photo, line: line)
        }
        first(5, [5, 9], 5)
        first(6, [9, 12], 9)
        first(0, [2, 5], 2)
        first(12, [9, 12], 12)
        first(14, [9, 12], 12)
    }

    /// Fewer photos than panes leave the last panes empty, as at the end of a small folder; as many fill them.
    func testAsManyPanesAsPhotosOrMore() throws {
        let (viewer, grid) = try compare([11, 7, 3], panes: 4)
        assertPanes(viewer, [3, 7, 11, nil], 3)
        XCTAssertTrue(toast(viewer).hasPrefix("Compare the 3 selected · "), toast(viewer))
        viewer.run([.last, .next])
        assertPanes(viewer, [3, 7, 11, nil], 11)
        XCTAssertEqual(position(viewer), ["3 of 3 selected", "12/15"])
        viewer.run([.escape, .grid])
        click(grid, 14, .command)
        compareKey(viewer, 4)
        assertPanes(viewer, [3, 7, 11, 14], 14)
        XCTAssertTrue(toast(viewer).hasPrefix("Compare the 4 selected · "), toast(viewer))
    }

    /// With one photo selected or none there is nothing to compare among them: the neighbours of the photo with the border, as
    /// without a grid. So does the key in the viewer, whatever is selected in the grid behind it.
    func testNeighboursAreComparedOtherwise() throws {
        let (viewer, grid) = try openFolder(15)
        click(grid, 6)
        compareKey(viewer, 2)
        assertPanes(viewer, [6, 7], 6, "none selected")
        XCTAssertNil(viewer.pipeline.subset)
        XCTAssertEqual(position(viewer, parts: 1), ["7/15"])
        viewer.run([.escape, .grid])
        click(grid, 9, .command)
        click(grid, 6, .command)
        XCTAssertEqual(selected(viewer), [9])
        compareKey(viewer, 2)
        assertPanes(viewer, [6, 7], 6, "one is selected, another has the border")
        viewer.run([.escape, .grid])
        click(grid, 2, .command)
        XCTAssertEqual(selected(viewer), [2, 9])
        viewer.run([.grid])
        compareKey(viewer, 2)
        assertPanes(viewer, [2, 3], 2, "in the viewer")
        viewer.run([.next, .next])
        assertPanes(viewer, [3, 4], 4)
    }

    /// Two panes and four show the same photos, and the key again ends it. The other key in the grid starts over with what is
    /// selected there now.
    func testBetweenTwoAndFourPanes() throws {
        let (viewer, grid) = try compare([13, 10, 8, 5, 3, 0])
        viewer.run([.next, .next])
        assertPanes(viewer, [3, 5], 5)
        compareKey(viewer, 4)
        assertPanes(viewer, [5, 8, 10, 13], 5)
        viewer.run([.previous])
        assertPanes(viewer, [3, 5, 8, 10], 3)
        compareKey(viewer, 2)
        assertPanes(viewer, [3, 5], 3)
        XCTAssertEqual(position(viewer), ["2 of 6 selected", "4/15"])
        viewer.run([.grid])
        click(grid, 5, .command)
        XCTAssertEqual(selected(viewer), [0, 3, 8, 10, 13])
        compareKey(viewer, 2)
        assertPanes(viewer, [8, 10], 8, "without the one taken out, which had the border")
        XCTAssertEqual(position(viewer), ["3 of 5 selected", "9/15"])
        compareKey(viewer, 2)
        assertOnePhoto(viewer, 8)
        assertSelected(viewer, [0, 3, 8, 10, 13], cursor: 8)
    }

    /// Either key in the grid with fewer than two photos selected by then compares the photo with the border and those after it, as
    /// if nothing had been compared: not those selected before, nor one photo alone.
    func testTheKeysWithFewerSelectedByThen() throws {
        for count in [2, 4] {
            for left in [[], [6]] {
                let (viewer, grid) = try compare([12, 9, 6, 2])
                viewer.run([.grid, .selectNone])
                left.forEach { click(grid, $0, .command) }
                XCTAssertEqual(selected(viewer), left)
                compareKey(viewer, count)
                let first = left.first ?? 2, message = "\(count) panes, \(left) selected"
                assertPanes(viewer, Array(first..<first + count), first, message)
                XCTAssertNil(viewer.pipeline.subset, message)
                XCTAssertEqual(position(viewer, parts: 1), ["\(first + 1)/15"], message)
                XCTAssertTrue(toast(viewer).hasPrefix("Compare \(count) · "), toast(viewer))
                XCTAssertFalse(viewer.gridInFront, message)
                compareKey(viewer, count)
                assertOnePhoto(viewer, first)
                grid.close()
                viewer.window?.close()
            }
        }
    }

    /// `[general] wrap`: a step past the last selected photo goes on at the first, unless the key repeats.
    func testRoundTheEndsWithWrap() throws {
        let (viewer, _) = try compare([12, 7, 2], toml: "[general]\nwrap = true\n")
        viewer.run([.previous])
        assertPanes(viewer, [7, 12], 12)
        XCTAssertEqual(toast(viewer), "Wrapped to the last selected photo")
        arrow(viewer, .right, isRepeat: true)
        assertPanes(viewer, [7, 12], 12)
        arrow(viewer, .right)
        assertPanes(viewer, [2, 7], 2)
        XCTAssertEqual(toast(viewer), "Wrapped to the first selected photo")
        XCTAssertGreaterThan(viewer.pipeline.navigation.direction, 0)
    }

    /// Another app's command with the grid in front does what the key does there.
    func testACommandOfAnotherApp() throws {
        let (viewer, grid) = try openFolder(15)
        select(grid, [11, 6, 1])
        var answered = false
        viewer.run("view.compare:2") { _ in answered = true }
        XCTAssertTrue(spin(20) { answered })
        assertPanes(viewer, [1, 6], 1)
        answered = false
        viewer.run("nav.last") { _ in answered = true }
        XCTAssertTrue(spin(20) { answered })
        assertPanes(viewer, [6, 11], 11)
    }

    // MARK: What is ready, and drawn ahead

    /// The next selected photo of each side is decoded ahead, whatever lies between, and its info line drawn: a step builds one
    /// line, of the photo that comes near, and shows the photo sharp and its own line at once. When the mode ends the photos
    /// beside the one on screen are again.
    func testTheNextSelectedOnesAreReady() throws {
        let photos = [44, 38, 33, 27, 22, 16, 11, 5, 0]
        let (viewer, _) = try compare(photos, of: 50)
        func between() -> Set<Int> {
            Set((0..<50).filter { !photos.contains($0) && viewer.pipeline.best(for: viewer.pipeline.files[$0]) != nil })
        }
        func ready(_ photos: [Int], line: UInt = #line) {
            XCTAssertTrue(spin(20) { viewer.pipeline.isDecodingDone && viewer.neighbourLinesDrawnForTests }, line: line)
            for photo in photos {
                XCTAssertTrue(viewer.pipeline.best(for: viewer.pipeline.files[photo]).map { $0.tier >= .screen } == true, "\(photo)",
                              line: line)
            }
        }
        ready([5, 11])
        let before = between()  // (some were beside a photo as it was selected)
        let faces: FaceIndex? = property(viewer, "faceIndexMade")
        XCTAssertTrue(spin(20) { [0, 5, 11].allSatisfy { faces?.faces(of: viewer.pipeline.files[$0]) != nil } }, "their faces are known")
        viewer.run([.next])
        ready([11, 16])
        viewer.run([.next])
        for (at, next) in [(11, 16), (16, 22), (22, 27), (27, 33)] {
            XCTAssertEqual(viewer.pipeline.index, at)
            ready([next])
            spin(0.3)  // (no skim)
            let lines = viewer.linesBuilt
            viewer.run([.next])
            XCTAssertEqual(viewer.displayedFile, viewer.pipeline.files[next])
            XCTAssertEqual(viewer.shownTierForTests.map { $0 >= .screen }, true, "sharp at once")
            XCTAssertLessThanOrEqual(viewer.linesBuilt - lines, 1, "its own was drawn ahead")
            XCTAssertEqual(shownLine(viewer), viewer.builtHUDContentForTests?.line)
        }
        ready([27, 38])
        XCTAssertTrue(between().isSubset(of: before), "photos between them were decoded")
        escape(viewer)
        XCTAssertTrue(spin(20) { [32, 34, 35].allSatisfy { viewer.pipeline.best(for: viewer.pipeline.files[$0]) != nil } })
    }

    /// As many other photos compared next, some of them the same: the lines drawn ahead for the ones before are not shown with the
    /// numbers they had, and those of the new neighbours are drawn.
    func testAsManyOthersAreComparedNext() throws {
        let (viewer, grid) = try openFolder(15)
        select(grid, [1, 4, 8])
        viewer.run([.selectNone])
        select(grid, [4, 12, 8])
        compareKey(viewer, 2)
        viewer.run([.previous])
        assertPanes(viewer, [4, 8], 4)
        viewer.run([.next])
        XCTAssertTrue(spin(20) { viewer.pipeline.isDecodingDone && viewer.neighbourLinesDrawnForTests })
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "9/15"])
        viewer.run([.grid, .selectAgain])
        XCTAssertEqual(selected(viewer), [1, 4, 8])
        compareKey(viewer, 2)
        assertPanes(viewer, [4, 8], 8)
        XCTAssertEqual(position(viewer), ["3 of 3 selected", "9/15"])
        XCTAssertTrue(spin(20) { viewer.pipeline.isDecodingDone && viewer.neighbourLinesDrawnForTests }, "the lines of these are drawn")
        viewer.run([.previous])
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "5/15"])
        XCTAssertEqual(shownLine(viewer), viewer.builtHUDContentForTests?.line)
        XCTAssertTrue(spin(20) { viewer.window?.title.contains("2 of 3 selected") == true }, viewer.window?.title ?? "")
    }

    /// The info line writes both its numbers alike, as it always has; VoiceOver is told them as a text writes them.
    func testMoreThanAThousand() throws {
        let (viewer, _) = try openFolder(3)
        viewer.pipeline.appendFiles((0..<1200).map { i in
            ImageFile(url: folder.appendingPathComponent("no\(i).jpg"), name: "no\(i).jpg", byteSize: 1, modified: 1, fileID: UInt64(1 << 40 + i))
        })
        viewer.run([.selectAll])
        compareKey(viewer, 2)
        XCTAssertEqual(toast(viewer), "Compare 2 of the 1,203 selected · click or arrows select · Esc: one photo")
        XCTAssertEqual(position(viewer), ["1 of 1203 selected", "1/1203"])
        let view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        XCTAssertEqual((view.accessibilityChildren() as? [ViewerElement])?.first?.accessibilityValue() as? String,
                       "selected, 1 of 1,203 selected, 1 of 1,203")
    }

    // MARK: The grid meanwhile

    /// The comparison goes on over the photos it began with when others are selected in the grid with the keys, or some are taken
    /// out of the selection, with the grid closed too. A click there on one of them outlines it; one on another photo, also one
    /// that adds it to the selection, or a step in the grid to one, shows that photo, and the comparison is over.
    func testTheSelectionChangesMeanwhile() throws {
        let (viewer, grid) = try compare([13, 9, 6, 2])
        viewer.run([.grid])
        XCTAssertTrue(viewer.gridInFront)
        viewer.run([.selectNone])
        assertPanes(viewer, [2, 6], 2, "none selected any more")
        viewer.run([.selectAgain])
        click(grid, 6, .command)
        XCTAssertEqual(selected(viewer), [2, 9, 13])
        assertPanes(viewer, [2, 6], 6, "one was taken out of the selection")
        viewer.run([.selectAll])
        viewer.run([.selectInvert])
        assertPanes(viewer, [2, 6], 6, "all were selected, then none")
        click(grid, 9)
        assertPanes(viewer, [6, 9], 9, "clicked, and the others are not selected any more")
        XCTAssertEqual(selected(viewer), [])
        grid.window?.performClose(nil)
        grid.close()
        XCTAssertFalse(viewer.gridInFront)
        viewer.run([.next])
        assertPanes(viewer, [9, 13], 13)
        XCTAssertEqual(position(viewer), ["4 of 4 selected", "14/15"])

        viewer.run([.grid])
        click(grid, 10)
        assertOnePhoto(viewer, 10)
        waitForToast(viewer, "Compare: off · " + Self.notCompared)
        select(grid, [9, 6, 2])
        compareKey(viewer, 2)
        assertPanes(viewer, [2, 6], 2)
        viewer.run([.grid])
        arrow(viewer, .right)
        assertOnePhoto(viewer, 3)
        XCTAssertTrue(viewer.gridInFront)
        for (flags, photo) in [(NSEvent.ModifierFlags.command, 7), (.shift, 11)] {
            select(grid, [9, 6, 2])
            compareKey(viewer, 2)
            assertPanes(viewer, [2, 6], 2)
            viewer.run([.grid])
            click(grid, photo, flags)
            XCTAssertTrue(selected(viewer).contains(photo))
            assertOnePhoto(viewer, photo)
            waitForToast(viewer, "Compare: off · " + Self.notCompared)
        }
    }

    // MARK: Photos that leave

    /// The photo thrown away is the outlined one alone; the next selected photo takes its place, the one before it when going
    /// back, and an undo brings it back among them. With one left the comparison is over, and the toast says so.
    func testPhotosAreThrownAway() throws {
        let (viewer, _) = try compare([12, 9, 6, 2])
        let files = viewer.pipeline.files
        viewer.run([.next])
        viewer.run([.trash])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.files, files.filter { $0 != files[6] })
        assertPanes(viewer, [2, 8], 8, "photo 9 of before")
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "9/14"])
        viewer.run([.undo])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.files.count, 15)
        XCTAssertEqual(viewer.pipeline.index, 6)
        XCTAssertEqual(position(viewer), ["2 of 4 selected", "7/15"])
        XCTAssertNotNil(viewer.comparePanesForTests)
        viewer.run([.next, .previous])
        viewer.run([.trash])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile, files[2], "it went back")
        viewer.run([.trash])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile, files[9])
        XCTAssertEqual(position(viewer), ["1 of 2 selected", "8/13"])
        viewer.run([.trash])
        done(viewer)
        assertOnePhoto(viewer, 9)
        XCTAssertEqual(viewer.pipeline.currentFile, files[12])
        waitForToast(viewer, "Compare: off, only one of the photos selected is left")
        XCTAssertTrue(toast(viewer).contains("Trash"), "what was done is said too: \(toast(viewer))")
        XCTAssertEqual(viewer.pipeline.files.count, 12)
    }

    /// A batch in the grid takes the outlined photo and the one after it: the next selected one that stays is outlined. One that
    /// takes them all ends the comparison.
    func testABatchTakesThemAway() throws {
        let (viewer, grid) = try compare([12, 9, 6, 2])
        let files = viewer.pipeline.files
        viewer.run([.grid])
        select(grid, [2, 6])
        XCTAssertEqual(viewer.pipeline.index, 6)
        viewer.run([.move("../out")])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile, files[9])
        assertPanes(viewer, [7, 10], 7)
        viewer.run([.selectAll, .move("../out")])
        done(viewer)
        XCTAssertNil(viewer.comparePanesForTests)
        XCTAssertNil(viewer.pipeline.subset)
        viewer.run([.undo])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.files.count, 13)
        XCTAssertNil(viewer.comparePanesForTests, "over is over")
    }

    /// The compared photos all moved away by one key in the grid: the comparison is over, and what is said at the end of that says so
    /// too, once.
    func testTheEndOfAMoveSaysItIsOver() throws {
        for photos in [[9, 2], [12, 9, 2]] {
            let (viewer, grid) = try compare(photos)
            viewer.comparisonOverSeconds = 600  // (however long the Mac takes)
            viewer.run([.grid])
            viewer.run([.move("../out\(photos.count)")])
            done(viewer)
            assertOnePhoto(viewer, 2)
            XCTAssertEqual(toast(viewer), "Moved \(photos.count) photos to out\(photos.count) (new folder) · ⌘Z"
                           + " · Compare: off, none of the photos selected is left")
            viewer.run([.undo])
            done(viewer)
            XCTAssertEqual(viewer.pipeline.files.count, 15)
            XCTAssertFalse(toast(viewer).contains("Compare"), toast(viewer))
            grid.close()
            viewer.window?.close()
        }
    }

    /// The undo of what ended the comparison does not say that it is over, also when it ends later, as one of a photo with a sidecar
    /// does.
    func testTheUndoDoesNotSayItIsOver() throws {
        for n in 0..<3 { try Data("x".utf8).write(to: folder.appendingPathComponent(String(format: "img%02d.xmp", n))) }
        let (viewer, _) = try compare([1, 2], of: 3)
        viewer.comparisonOverSeconds = 600
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, ["img02.xmp"])
        viewer.run([.trash])
        done(viewer)
        XCTAssertNil(viewer.comparePanesForTests)
        waitForToast(viewer, "Compare: off, only one of the photos selected is left")
        viewer.run([.undo])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.files.count, 3)
        waitForToast(viewer, "Undo: Move to Trash")
        XCTAssertFalse(toast(viewer).contains("Compare"), toast(viewer))
    }

    /// A move that takes longer goes on saying how far it is, first with the word that the comparison is over, for as long as a
    /// toast shows.
    func testALongMoveGoesOnSayingHowFarItIs() throws {
        for seconds in [600.0, 0] {
            let (viewer, grid) = try compare([9, 2])
            viewer.comparisonOverSeconds = seconds
            let report = try XCTUnwrap((property(viewer, "fileActionsMade") as FileActions?)?.onLateResult)
            let files = viewer.pipeline.files, over = " · Compare: off, none of the photos selected is left"
            report(FileActionResult(outcome: .removedAll([files[2], files[9]]), toast: "Moving 2 photos to out…", progress: .start))
            drainMainQueue()
            XCTAssertNil(viewer.comparePanesForTests)
            XCTAssertEqual(toast(viewer), "Moving 2 photos to out…" + over)
            let word = seconds > 0 ? over : ""
            report(FileActionResult(toast: "Moving 1 of 2 photos to out…", progress: .update))
            XCTAssertEqual(toast(viewer), "Moving 1 of 2 photos to out…" + word)
            report(FileActionResult(toast: "Moved 2 photos to out"))
            XCTAssertEqual(toast(viewer), "Moved 2 photos to out" + word)
            report(FileActionResult(toast: "Opened a file"))
            XCTAssertEqual(toast(viewer), "Opened a file")
            grid.close()
            viewer.window?.close()
        }
    }

    /// In the picks-only view a photo that is no pick any more stays until the user moves on, as with neighbours; then it is not
    /// compared any more, and back among them once every photo shows.
    func testAMarkTakesAPhotoOutOfTheFilter() throws {
        let (viewer, grid) = try openFolder(15, pick: { $0 % 2 == 0 })
        viewer.run([.picksOnly])
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 8 })
        select(grid, [6, 4, 3, 1])
        compareKey(viewer, 2)
        assertPanes(viewer, [1, 3], 1)
        XCTAssertEqual(position(viewer), ["1 of 4 selected", "Picks 2/8"])
        viewer.run([.next])
        let left = viewer.pipeline.files[3], next = viewer.pipeline.files[4]
        viewer.run([.flag("none")])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile, left, "it stays")
        XCTAssertEqual(position(viewer), ["2 of 4 selected", "Not a pick"])
        XCTAssertTrue(spin(20) { viewer.neighbourLinesDrawnForTests })
        let lines = viewer.linesBuilt
        viewer.run([.next])
        XCTAssertEqual(viewer.linesBuilt, lines, "all were drawn ahead, as they read once the photo has left")
        XCTAssertEqual(viewer.pipeline.currentFile, next)
        assertPanes(viewer, [1, 3], 3)
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "Picks 4/7"])
        XCTAssertEqual(shownLine(viewer), viewer.builtHUDContentForTests?.line)
        viewer.run([.picksOnly])
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 15 })
        XCTAssertEqual(viewer.pipeline.currentFile, next)
        XCTAssertEqual(position(viewer), ["3 of 4 selected", "9/15"])
        viewer.run([.previous])
        XCTAssertEqual(viewer.pipeline.currentFile, left)
    }

    /// A filter that leaves out all but one of them ends it; the photo on screen stays.
    func testAFilterLeavesOneOfThem() throws {
        let (viewer, _) = try compare([12, 9, 6, 2], pick: { [0, 4, 9, 14].contains($0) })
        viewer.run([.next, .next])
        let shown = viewer.pipeline.currentFile
        viewer.run([.picksOnly])
        XCTAssertTrue(spin(10) { viewer.pipeline.files.count == 4 })
        XCTAssertEqual(viewer.pipeline.currentFile, shown)
        assertOnePhoto(viewer, 2)
        waitForToast(viewer, "only one of the photos selected is left")
    }

    /// Another app takes compared photos away and others with them: the comparison goes on over those that are there.
    func testTheFolderChangesMeanwhile() throws {
        let (viewer, _) = try compare([12, 9, 6, 2], panes: 4)
        let files = viewer.pipeline.files
        viewer.run([.next])
        try FileManager.default.removeItem(at: files[6].url)
        for i in [0, 1, 5] { try FileManager.default.removeItem(at: files[i].url) }
        viewer.rescanFolder()
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 11 })
        XCTAssertEqual(viewer.pipeline.currentFile, files[9])
        assertPanes(viewer, [0, 5, 8, nil], 5)
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "6/11"])
        for i in [9, 12] { try FileManager.default.removeItem(at: files[i].url) }
        viewer.rescanFolder()
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 9 })
        assertOnePhoto(viewer, 0)
        waitForToast(viewer, "only one of the photos selected is left")
    }

    /// Another app renames the outlined photo and one that is not in a pane: both are compared as before, at their new places.
    func testAnotherAppRenamesThem() throws {
        let (viewer, _) = try compare([12, 9, 6, 2])
        viewer.run([.next])
        for (photo, name) in [(6, "img06b.jpg"), (9, "zz.jpg")] {
            try FileManager.default.moveItem(at: viewer.pipeline.files[photo].url, to: folder.appendingPathComponent(name))
        }
        viewer.rescanFolder()
        XCTAssertTrue(spin(30) { viewer.pipeline.files[6].name == "img06b.jpg" && viewer.pipeline.files.last?.name == "zz.jpg" })
        assertPanes(viewer, [2, 6], 6)
        XCTAssertEqual(position(viewer), ["2 of 4 selected", "7/15"])
        viewer.run([.next])
        assertPanes(viewer, [6, 11], 11, "photo 12 of before")
        viewer.run([.next])
        assertPanes(viewer, [11, 14], 14)
        XCTAssertEqual(position(viewer), ["4 of 4 selected", "15/15"])
        XCTAssertEqual(toast(viewer), "Compare 2 of the 4 selected · click or arrows select · Esc: one photo", "nothing else was said")
    }

    /// A photo that is given the name of one moved away is not compared in its place.
    func testAnotherPhotoGetsAFreedName() throws {
        let (viewer, _) = try compare([12, 9, 6, 2])
        let files = viewer.pipeline.files
        viewer.run([.next, .move("../out")])
        done(viewer)
        assertPanes(viewer, [2, 8], 8, "photo 9 of before")
        try FileManager.default.moveItem(at: files[4].url, to: files[6].url)
        viewer.rescanFolder()
        XCTAssertTrue(spin(30) { !viewer.pipeline.files.contains(files[4]) && viewer.pipeline.files.contains(files[6]) })
        assertPanes(viewer, [2, 8], 8)
        XCTAssertEqual(position(viewer), ["2 of 3 selected", "9/14"])
    }

    /// A photo renamed with F2 is compared as before, at its new place.
    func testAComparedPhotoIsRenamed() throws {
        let (viewer, _) = try compare([12, 9, 6, 2])
        viewer.run([.next])
        viewer.run([.rename("zz-{stem}")])
        done(viewer)
        XCTAssertTrue(spin(20) { viewer.pipeline.currentFile?.name == "zz-img06.jpg" })
        XCTAssertEqual(viewer.pipeline.index, 14)
        XCTAssertEqual(position(viewer), ["4 of 4 selected", "15/15"])
        XCTAssertNotNil(viewer.comparePanesForTests)
        viewer.run([.previous])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img12.jpg")
    }

    /// An undo that shows a photo which was not compared, and one that is opened from Finder, end it with a word.
    func testAnotherPhotoComesOnScreen() throws {
        let (viewer, grid) = try openFolder(15)
        click(grid, 4)
        viewer.run([.trash])
        done(viewer)
        select(grid, [10, 7, 1])
        compareKey(viewer, 2)
        assertPanes(viewer, [1, 7], 1)
        viewer.run([.undo])
        done(viewer)
        assertOnePhoto(viewer, 4)
        waitForToast(viewer, "Compare: off, " + Self.notCompared)
        viewer.run([.grid])
        select(grid, [10, 7, 1])
        compareKey(viewer, 2)
        viewer.open([viewer.pipeline.files[12].url])
        assertOnePhoto(viewer, 12)
        waitForToast(viewer, Self.notCompared)
        XCTAssertFalse(toast(viewer).contains("Esc"), "not after what compare mode began with: \(toast(viewer))")
    }

    /// Another folder: nothing of this one is compared.
    func testAnotherFolderOpens() throws {
        let (viewer, _) = try compare([12, 9, 6, 2])
        let other = writeSequence(4, in: root.appendingPathComponent("other"), prefix: "other", width: 120, height: 80)
        openAndWait(viewer, [other[1]])
        assertOnePhoto(viewer, 1)
        XCTAssertEqual(position(viewer, parts: 1), ["2/4"])
        viewer.run([.compare(2), .next, .next])
        assertPanes(viewer, [2, 3], 3)
    }

    // MARK: Slideshow, bursts

    /// The slideshow plays them alone, shuffled or not, and begins again at the first of them.
    func testTheSlideshowPlaysTheSelected() throws {
        for shuffle in [false, true] {
            let (viewer, grid) = try compare([12, 9, 6, 2], toml: "[slideshow]\ninterval = 60\nshuffle = \(shuffle)\n")
            let files = viewer.pipeline.files, compared = [2, 6, 9, 12].map { files[$0] }
            viewer.run([.slideshow])
            var seen = [viewer.pipeline.currentFile]
            for _ in 0..<4 {
                viewer.slideshowStep()
                seen.append(viewer.pipeline.currentFile)
            }
            XCTAssertEqual(Set(seen), Set(compared), "shuffled: \(shuffle)")
            XCTAssertEqual(seen.last, seen.first, "from the first again")
            if !shuffle { XCTAssertEqual(seen, compared + [compared[0]]) }
            viewer.run([.slideshow])
            XCTAssertEqual(viewer.pipeline.files, files)
            XCTAssertNotNil(viewer.comparePanesForTests)
            XCTAssertEqual(position(viewer), ["1 of 4 selected", "3/15"])
            grid.close()
            viewer.window?.close()
        }
    }

    /// The burst keys go to the first selected photo of the next and previous burst that has one, and the burst view keeps no
    /// step in its burst: it says where each photo is in its own.
    func testBurstsAmongTheSelected() throws {
        let seconds: [Double] = [0, 0.5, 1, 10, 10.5, 20, 30, 30.5, 31, 31.5]
        let urls = seconds.enumerated().map { i, second in
            writeImage(folder.appendingPathComponent("shot\(i).jpg"), width: 120, height: 80, gray: CGFloat(i) / 10, properties: [
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: String(format: "2026:06:13 15:04:%02d", Int(second)),
                    kCGImagePropertyExifSubsecTimeOriginal: String(Int(second * 10) % 10)] as [CFString: Any],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Body"]])
        }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == urls.count })
        select(try openGrid(viewer), [9, 8, 7, 4, 3, 2, 1])
        compareKey(viewer, 2)
        assertPanes(viewer, [1, 2], 1)
        viewer.run([.bursts])
        XCTAssertEqual(toast(viewer), "Bursts: on (through all selected until compare mode ends)")
        XCTAssertTrue(spin(20) { viewer.burstsForTests?.fileCount == urls.count })
        drainMainQueue()
        XCTAssertEqual(position(viewer, parts: 3), ["1 of 7 selected", "2/10", "Burst 2/3"])
        viewer.run([.next, .next])
        assertPanes(viewer, [2, 3], 3, "in the next burst")
        viewer.run([.nextBurst])
        assertPanes(viewer, [4, 7], 7, "past the burst of photo 5, which is not selected")
        viewer.run([.next, .nextBurst])
        XCTAssertEqual(toast(viewer), "Last burst with selected photos")
        assertPanes(viewer, [7, 8], 8)
        viewer.run([.previousBurst])
        assertPanes(viewer, [3, 4], 3)
        viewer.run([.previousBurst])
        assertPanes(viewer, [1, 2], 1)
        viewer.run([.previousBurst])
        XCTAssertEqual(toast(viewer), "First burst with selected photos")
        escape(viewer)
        viewer.run([.first, .previous])
        XCTAssertEqual(viewer.pipeline.index, 0, "within its burst again")
        XCTAssertTrue(toast(viewer).hasPrefix("First in burst"), toast(viewer))
    }

    /// The folder keys go to the first selected photo of the next and previous folder that has one.
    func testFoldersAmongTheSelected() throws {
        let folders = ["A", "B", "C"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in folders { writeSequence(4, in: folder, width: 120, height: 80) }
        let viewer = try makeViewer()
        openAndWait(viewer, folders, file: "img00.jpg")
        XCTAssertEqual(viewer.pipeline.files.count, 12)
        select(try openGrid(viewer), [11, 9, 2, 1])
        compareKey(viewer, 2)
        assertPanes(viewer, [1, 2], 1)
        viewer.run([.nextFolder])
        assertPanes(viewer, [2, 9], 9)
        viewer.run([.next, .nextFolder])
        XCTAssertEqual(toast(viewer), "Last folder with selected photos")
        assertPanes(viewer, [9, 11], 11)
        viewer.run([.previousFolder])
        assertPanes(viewer, [1, 2], 1)
        viewer.run([.previousFolder])
        XCTAssertEqual(toast(viewer), "First folder with selected photos")
    }
}
