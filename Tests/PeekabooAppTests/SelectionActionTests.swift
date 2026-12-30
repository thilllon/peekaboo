import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The keys of the thumbnail grid and `batch.selected:<action>` (#115) on a headless viewer: they are done to every photo
/// selected and to no other, as one undo, and what works on one photo alone is refused. The Trash is a folder of the test's, and no
/// app is ever opened.
final class SelectionActionTests: GridMouseCase {
    private var out: URL { root.appendingPathComponent("out", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func select(_ grid: GridWindowController, _ photos: [Int]) {
        click(grid, photos[0])
        for photo in photos.dropFirst() { click(grid, photo, .command) }
    }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "it did not end", line: line)
        XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests }, "it is not listed", line: line)
        drainMainQueue(line: line)
    }

    /// Runs `action` to its end and gives its last toast.
    private func run(_ viewer: ViewerWindowController, _ actions: [Action], line: UInt = #line) -> String {
        viewer.run(actions)
        done(viewer, line: line)
        return toast(viewer)
    }

    private func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// The photos of the folder whose tags `matches`, by their numbers.
    private func marked(_ matches: (FileOperations.Tags) -> Bool) -> [Int] {
        names(folder).filter { matches(FileOperations.tags(of: folder.appendingPathComponent($0))) }
            .compactMap { Int($0.filter(\.isNumber)) }
    }

    private func isRejected(_ tags: FileOperations.Tags) -> Bool { tags.names.contains("Reject") }

    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        return try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
    }

    // MARK: The keys of the grid

    /// `x` rejects every photo selected, and no other; they stay selected, the border stays (auto-advance is for one photo after
    /// the other), and one ⌘Z takes it all back. With the viewer in front `x` is about the photo there.
    func testAKeyIsForThoseSelected() throws {
        let (viewer, grid) = try openFolder(12, toml: "[rating]\nauto_advance = true\n")
        select(grid, [2, 5, 7])
        key(viewer, kVK_ANSI_X, "x")
        done(viewer)
        guard !marked({ _ in true }).isEmpty, !marked(isRejected).isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        XCTAssertEqual(marked(isRejected), [2, 5, 7])
        XCTAssertEqual(toast(viewer), "Reject on 3 photos · ⌘Z")
        assertSelected(viewer, [2, 5, 7], cursor: 7)
        viewer.run([.undo])
        done(viewer)
        XCTAssertEqual(marked(isRejected), [])
        assertSelected(viewer, [2, 5, 7], cursor: 7)

        viewer.run([.grid])
        XCTAssertFalse(viewer.gridInFront)
        key(viewer, kVK_ANSI_X, "x")
        done(viewer)
        XCTAssertEqual(marked(isRejected), [7])
        XCTAssertEqual(viewer.pipeline.index, 8, "it went on to the next photo")
        XCTAssertEqual(selected(viewer), [2, 5, 7])

        // Without a selection the key is about the photo with the border.
        viewer.run([.grid])
        viewer.run([.selectNone])
        key(viewer, kVK_ANSI_X, "x")
        done(viewer)
        XCTAssertEqual(marked(isRejected), [7, 8])
        assertSelected(viewer, [], cursor: 9)
    }

    /// A key's list that marks and steps on marks alone; one that would do two things to them, of which the second had to wait
    /// for the first, does neither and says so. A step to do nothing else is one.
    func testAKeyWithSeveralActions() throws {
        let toml = "[keys]\n\"y\" = [\"meta.rate:3\", \"nav.next\"]\n\"u\" = [\"meta.rate:4\", \"meta.flag:reject\"]\n"
        let (viewer, grid) = try openFolder(12, toml: toml)
        select(grid, [1, 3])
        key(viewer, kVK_ANSI_U, "u")
        XCTAssertFalse(viewer.isRunningFileOperation)
        XCTAssertEqual(toast(viewer), "Rate ★★★★ + Reject: one at a time while photos are selected")
        key(viewer, kVK_ANSI_Y, "y")
        done(viewer)
        XCTAssertEqual(toast(viewer), "★★★ on 2 photos · ⌘Z")
        assertSelected(viewer, [1, 3], cursor: 3)
        XCTAssertEqual(marked { !$0.names.isEmpty }, [1, 3])
        // Whatever goes to another photo stays out beside a mark, and goes there by itself.
        for step in [Action.next, .previous, .first, .last, .jump(6), .nextBurst, .previousBurst, .nextFolder, .previousFolder] {
            XCTAssertEqual(viewer.onSelection([.rate(3), step]), [.batch(.selected, .rate(3))], step.id)
            XCTAssertEqual(viewer.onSelection([step]), [step], step.id)
        }
    }

    /// What works on one photo is refused while several are selected, or another one than the photo with the border. A delete
    /// asks nothing then and deletes nothing; with that photo alone selected it is as ever.
    func testWhatTakesOnePhotoIsRefused() throws {
        let (viewer, grid) = try openFolder(12)
        var asked: [String] = []
        viewer.confirm = { message, _, _ in
            asked.append(message)
            return false
        }
        // Not run: they would open the Finder, or take the clipboard, were they not refused.
        let actions: [Action] = [.delete, .share, .reveal, .copyPath, .copyName, .copyImage, .openWithChooser, .saveRotation,
                                 .syncClock]
        select(grid, [2, 5, 7])
        for action in actions {
            hud(viewer).showToast("")
            XCTAssertNil(viewer.onSelection([action]), action.id)
            XCTAssertTrue(toast(viewer).hasSuffix(": one photo at a time, and 3 are selected"), "\(action.id): \(toast(viewer))")
        }
        hud(viewer).showToast("")
        viewer.run([.delete])
        XCTAssertEqual(toast(viewer), "Delete Immediately: one photo at a time, and 3 are selected")
        click(grid, 5, .command)
        click(grid, 2, .command)
        assertSelected(viewer, [7], cursor: 2)
        for action in actions {
            hud(viewer).showToast("")
            XCTAssertNil(viewer.onSelection([action]), action.id)
            XCTAssertTrue(toast(viewer).hasSuffix(": another photo is selected than the one with the border"), action.id)
        }
        XCTAssertEqual(asked, [])
        select(grid, [4])
        click(grid, 4, .command)
        assertSelected(viewer, [4], cursor: 4)
        for action in actions { XCTAssertEqual(viewer.onSelection([action]), [action]) }
        viewer.run([.delete])
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked.first?.contains("img04.jpg") == true, "\(asked)")
        XCTAssertEqual(names(folder).count, 12)
    }

    // MARK: Every action

    /// The Trash asks first, naming how many; a move, a copy, an app and a command take them too, in the set's order, each with
    /// its companions and one undo. A photo that was selected, and that the filter left out since, is not among them.
    func testEachActionTakesThemAll() throws {
        let (viewer, grid) = try openFolder(12, at: 1, pick: { $0 != 3 })
        try Data("raw".utf8).write(to: folder.appendingPathComponent("img05.xmp"))
        XCTAssertTrue(spin(30) { viewer.pipeline.files[5].companions == ["img05.xmp"] })
        select(grid, [7, 3, 5, 1])
        XCTAssertEqual(selected(viewer), [1, 3, 5, 7])
        viewer.run([.picksOnly])
        let photos = ["img01.jpg", "img05.jpg", "img07.jpg"]
        XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].name }, photos)
        XCTAssertEqual(toast(viewer), "Picks only: 11", "one is not worth a word")

        var asked: [String] = [], answer = false
        viewer.confirm = { message, information, button in
            asked.append("\(message) | \(information) | \(button)")
            return answer
        }
        let trash = Action.trash
        viewer.run([trash])
        XCTAssertEqual(asked, ["Move 3 photos to the Trash? | Every photo of this folder selected in the grid goes to the Trash. "
                               + "Undo (⌘Z) puts them all back. | Move to Trash"])
        XCTAssertEqual(names(folder).count, 13, "no: nothing changes")
        answer = true
        XCTAssertEqual(run(viewer, [trash]), "Moved 3 photos to the Trash · ⌘Z")
        XCTAssertEqual(names(try XCTUnwrap(FileOperations.trashFolder)), ["img01.jpg", "img05.jpg", "img05.xmp", "img07.jpg"])
        XCTAssertEqual(selected(viewer), [])
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(folder).count, 13)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 11 })
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].name }, photos)

        XCTAssertEqual(run(viewer, [.copy(out.path)]), "Copied 3 photos to out · ⌘Z")
        XCTAssertEqual(names(out), ["img01.jpg", "img05.jpg", "img05.xmp", "img07.jpg"])
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(out), [])
        XCTAssertEqual(selected(viewer).count, 3, "a copy takes none away")

        var opened: [[String]] = []
        viewer.openedInApp = { urls, _ in opened.append(urls.map(\.lastPathComponent)) }
        viewer.run([.openWith("/System/Applications/Preview.app")])
        XCTAssertEqual(opened, [photos])

        _ = run(viewer, [.exec("echo {index} of {count} {name} >> {dir}/../ran")])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("ran"), encoding: .utf8),
                       "1 of 3 img01.jpg\n2 of 3 img05.jpg\n3 of 3 img07.jpg\n")

        XCTAssertEqual(run(viewer, [.export("size=60 to=\(root.path)/web name={index} {stem}")]).prefix(23), "Exported 3 photos to we")
        XCTAssertEqual(names(root.appendingPathComponent("web")), ["1 img01.jpg", "2 img05.jpg", "3 img07.jpg"])
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(root.appendingPathComponent("web")), [])

        XCTAssertEqual(run(viewer, [.move(out.path)]), "Moved 3 photos to out · ⌘Z")
        XCTAssertEqual(names(out), ["img01.jpg", "img05.jpg", "img05.xmp", "img07.jpg"])
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(out), [])
        XCTAssertEqual(names(folder).count, 13)
    }

    /// So many photos in another app at once are asked about first: ⌘A and one key would be 5,000 of them, and no ⌘Z.
    func testManyPhotosOpenInAnAppAfterAQuestion() throws {
        let (viewer, grid) = try openFolder(24)
        var opened: [Int] = [], asked: [String] = [], answer = false
        viewer.openedInApp = { urls, _ in opened.append(urls.count) }
        viewer.confirm = { message, information, button in
            asked.append("\(message) | \(information) | \(button)")
            return answer
        }
        let open = Action.openWith("/System/Applications/Preview.app")
        click(grid, 0)
        click(grid, 19, .shift)
        viewer.run([open])
        XCTAssertEqual(asked, [])
        XCTAssertEqual(opened, [20])
        viewer.run([.selectAll])
        viewer.run([open])
        XCTAssertEqual(asked, ["Open 24 photos in Preview? | Every photo selected in the grid opens at once. | Open"])
        XCTAssertEqual(opened, [20])
        answer = true
        viewer.run([open])
        XCTAssertEqual(opened, [20, 24])
    }

    /// A command that writes to the photos selected leaves them selected, for the next command and for ⌥⌘A: the files are what it
    /// made of them. When another app writes to so many, they are not, and that is said.
    func testACommandThatWritesKeepsThemSelected() throws {
        let (viewer, grid) = try openFolder(14)
        click(grid, 0)
        click(grid, 11, .shift)
        for (n, command) in ["printf x >> {path}", "cp {path} {path}.new && mv {path}.new {path} && printf yy >> {path}"].enumerated() {
            let before = FileStamp.read(folder.appendingPathComponent("img03.jpg"))
            _ = run(viewer, [.exec(command)])
            XCTAssertNotEqual(FileStamp.read(folder.appendingPathComponent("img03.jpg")), before)
            XCTAssertTrue(spin(30) { viewer.pipeline.files.indices.allSatisfy { FileStamp(viewer.pipeline.files[$0]) == FileStamp.read(viewer.pipeline.files[$0].url) } })
            drainMainQueue()
            XCTAssertEqual(selected(viewer), Array(0...11), "command \(n)")
        }
        XCTAssertEqual(run(viewer, [.copy(out.path)]), "Copied 12 photos to out · ⌘Z")
        viewer.run([.selectNone])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0...11))

        // By somebody else, in one go: their names are given to other files.
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        hud(viewer).showToast("")
        for i in 0..<11 {
            let name = String(format: "img%02d.jpg", i), new = other.appendingPathComponent(name)
            try (Data(contentsOf: folder.appendingPathComponent(name)) + Data(count: 100)).write(to: new)
            XCTAssertEqual(rename(new.path, folder.appendingPathComponent(name).path), 0)
        }
        XCTAssertTrue(spin(30) { selected(viewer) == [11] }, "\(selected(viewer))")
        XCTAssertTrue(spin(30) { toast(viewer) == "11 photos not selected any more: their files have changed" }, toast(viewer))
        viewer.run([.selectAgain])
        XCTAssertEqual(toast(viewer), "The others selected before have changed since")
        XCTAssertEqual(selected(viewer), [11])
    }

    /// Photos moved to another disk and back by ⌘Z are new files: they are the photos that were selected all the same. So they are
    /// under the names that the app has given them since.
    func testTheWayBackAfterAMoveToAnotherDiskAndARename() throws {
        FileOperations.movesByCopying = true
        defer { FileOperations.movesByCopying = false }
        let (viewer, grid) = try openFolder(24)
        click(grid, 0)
        click(grid, 11, .shift)
        let before = viewer.pipeline.files[3].fileID
        XCTAssertEqual(run(viewer, [.move(out.path)]), "Moved 12 photos to out (new folder) · ⌘Z")
        XCTAssertEqual(selected(viewer), [])
        _ = run(viewer, [.undo])
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 24 })
        XCTAssertNotEqual(viewer.pipeline.files[3].fileID, before)
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0...11))

        select(grid, 1...14)
        _ = run(viewer, [.rename("trip-{index:2}")])
        XCTAssertEqual(names(folder).filter { $0.hasPrefix("trip") }.count, 14)
        viewer.run([.selectNone])
        _ = run(viewer, [.undo])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].name }, (1...14).map { String(format: "img%02d.jpg", $0) })
    }

    /// Marks that take the photos selected out of the filter's set are done to them all, and the toast adds that they are not
    /// selected any more; the way back has them once the filter is off.
    func testMarksUnderAFilterSayWhatTheyLetGo() throws {
        let (viewer, grid) = try openFolder(24, pick: { $0 < 20 })
        viewer.run([.picksOnly])
        click(grid, 0)
        click(grid, 14, .shift)
        viewer.run([.flag("reject")])
        done(viewer)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 6 }, "\(viewer.pipeline.files.count)")
        XCTAssertTrue(spin(30) { toast(viewer) == "Reject on 15 photos · ⌘Z · 14 not selected any more" }, toast(viewer))
        XCTAssertEqual(selected(viewer).count, 1, "the photo on screen stays")
        viewer.run([.picksOnly])
        viewer.run([.selectAgain])
        XCTAssertEqual(selected(viewer), Array(0...14))
    }

    /// ⌘P prints those selected, in their order, never the photo with the border alone; F2 gives them one template, and none of
    /// them a name when others are selected by the time it is answered.
    func testPrintAndRename() throws {
        let (viewer, grid) = try openFolder(12)
        select(grid, [7, 2, 5])
        var printed: [String] = []
        viewer.answerPrint = { operation, pages in
            printed = pages.photos.map(\.url.lastPathComponent)
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        key(viewer, kVK_ANSI_P, "p", .command)
        done(viewer)
        XCTAssertEqual(printed, ["img02.jpg", "img05.jpg", "img07.jpg"])

        var question: FileActions.RenameQuestion?, answer: ((String?) -> Void)?
        try fileActions(viewer).askRename = { (question, _, answer) = ($0, $1, $2) }
        viewer.run([.rename(nil)])
        XCTAssertEqual(question?.title, "Rename 3 Photos")
        viewer.run([.selectInvert])
        answer?("other-{index}")
        done(viewer)
        XCTAssertEqual(toast(viewer), "Nothing renamed: other photos are selected now")
        XCTAssertEqual(names(folder).filter { $0.hasPrefix("other") }, [])
        viewer.run([.selectInvert])
        viewer.run([.rename(nil)])
        answer?("wedding-{index}")
        done(viewer)
        XCTAssertEqual(names(folder).filter { $0.hasPrefix("wedding") }, ["wedding-1.jpg", "wedding-2.jpg", "wedding-3.jpg"])
        XCTAssertTrue(spin(30) { selected(viewer).map { viewer.pipeline.files[$0].name } == ["wedding-1.jpg", "wedding-2.jpg", "wedding-3.jpg"] },
                      "they stay selected")
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(folder).filter { $0.hasPrefix("img") }.count, 12)
    }

    /// ⌘E asks once for all those selected, whatever the filter, and exports them; not when others are selected by the answer.
    func testExportAsksForThoseSelected() throws {
        let (viewer, grid) = try openFolder(12, pick: { $0 != 3 })
        viewer.run([.picksOnly])
        select(grid, [7, 2, 5])
        let photos = selected(viewer).map { viewer.pipeline.files[$0].name }
        XCTAssertEqual(photos, ["img02.jpg", "img06.jpg", "img08.jpg"])
        let recipe = try ExportRecipe("size=60 to=\(out.path)")
        var asked: [ExportQuestion] = [], answers: [(ExportRecipe?) -> Void] = []
        try fileActions(viewer).askExport = { question, _, answer in
            asked.append(question)
            answers.append(answer)
        }
        key(viewer, kVK_ANSI_E, "e", .command)
        XCTAssertEqual(asked.map(\.title), ["Export 3 Photos"])
        XCTAssertEqual(asked.first?.first.name, "img02.jpg")
        XCTAssertEqual(asked.first?.count, 3)
        viewer.run([.selectInvert])
        try XCTUnwrap(answers.last)(recipe)
        done(viewer)
        XCTAssertEqual(toast(viewer), "Nothing exported: other photos are selected now")
        XCTAssertEqual(names(out), [])
        viewer.run([.selectInvert])
        key(viewer, kVK_ANSI_E, "e", .command)
        try XCTUnwrap(answers.last)(recipe)
        done(viewer)
        XCTAssertEqual(names(out), photos, toast(viewer))
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(selected(viewer).count, 3)
        _ = run(viewer, [.undo])
        XCTAssertEqual(names(out), [])
    }

    /// Another file under the name of a photo selected, or one written to where it is, which no folder event tells: the action
    /// leaves it alone and names it, does the others, and it is not selected any more.
    func testAPhotoThatIsAnotherByNowIsLeftAlone() throws {
        let actions: [(action: Action, said: String)] = [
            (.trash, "Moved 2 of 3 photos to the Trash"), (.move("OUT"), "Moved 2 of 3 photos to out"),
            (.copy("OUT"), "Copied 2 of 3 photos to out"), (.flag("reject"), "Reject on 2 of 3 photos"),
            (.rename("new-{index}"), "Renamed 2 of 3 photos"), (.exec("touch {dir}/../ran-{stem}"), "Ran touch"),
            (.export("size=60 to=OUT"), "Exported 2 of 3 photos to out"),
        ]
        for (n, each) in actions.enumerated() {
            let directory = root.appendingPathComponent("shoot\(n)", isDirectory: true), out = root.appendingPathComponent("out\(n)/out")
            let urls = writeSequence(12, in: directory, width: 120, height: 80), viewer = try makeViewer()
            // Of long ago: nothing looks at a photo again that was not written just now.
            for url in urls { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86400)], ofItemAtPath: url.path) }
            openAndWait(viewer, [urls[0]])
            waitForPhoto(viewer)
            XCTAssertTrue(spin(10) { (self.property(viewer, "picks") as PickSet?)?.isReading == false })
            let grid = try openGrid(viewer)
            select(grid, [3, 5, 9])
            waitForPhoto(viewer)
            viewer.confirm = { _, _, _ in true }
            // Decoded and swept: what reads the photo for the first time after it was written to notices that by itself.
            XCTAssertTrue(spin(30) {
                viewer.pipeline.isMetadataComplete && viewer.pipeline.isDecodingDone
                    && !viewer.pipeline.files.contains { viewer.pipeline.cachedTiers(for: $0).isEmpty }
            })
            let handle = try FileHandle(forWritingTo: urls[5])
            try handle.seekToEnd()
            handle.write(Data(count: 100))
            try handle.close()
            let before = FileOperations.tags(of: urls[5]).names
            let action = try XCTUnwrap(Action(id: each.action.id.replacingOccurrences(of: "OUT", with: out.path)), each.action.id)
            let said = run(viewer, [action])
            XCTAssertTrue(said.hasPrefix(each.said), said)
            XCTAssertTrue(said.contains("img05.jpg was changed or replaced since it was selected: left as it is"), said)
            XCTAssertTrue(FileManager.default.fileExists(atPath: urls[5].path), said)
            XCTAssertEqual(FileOperations.tags(of: urls[5]).names, before, said)
            XCTAssertFalse(names(out).contains("img05.jpg") || names(root).contains("ran-img05"), said)
            XCTAssertTrue(spin(30) { !selected(viewer).contains { viewer.pipeline.files[$0].name == "img05.jpg" } }, "\(said): still selected")
            viewer.close()
        }
    }

    /// A photo written to while it is selected, which the viewer notices by itself as it looks at it again: it is not selected any
    /// more, and the grid shows and counts one less.
    func testAPhotoThatChangesIsNotSelectedAnyMore() throws {
        let (viewer, grid) = try openFolder(12)
        select(grid, [3, 5, 9])
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent("img05.jpg"))
        try handle.seekToEnd()
        handle.write(Data(count: 100))
        try handle.close()
        XCTAssertTrue(spin(30) { !viewer.pipeline.selection.contains(5) })
        drainMainQueue()
        assertSelected(viewer, [3, 9], cursor: 9)
    }

    /// From the viewer `batch.selected:` means the same photos while the grid is open; without a grid, or with nothing selected
    /// there, it says so. Ratings need the Finder's tags, the other actions do not.
    func testTheActionByItsName() throws {
        let (viewer, grid) = try openFolder(12, toml: "[rating]\nstorage = \"none\"\n")
        viewer.run([.batch(.selected, .copy(out.path))])
        XCTAssertEqual(toast(viewer), "Nothing is selected in the thumbnail grid")
        select(grid, [2, 5])
        viewer.run([.grid])
        XCTAssertFalse(viewer.gridInFront)
        viewer.run([.batch(.selected, .rate(3))])
        XCTAssertEqual(toast(viewer), "Ratings are off ([rating] storage = \"none\")")
        XCTAssertEqual(run(viewer, [.batch(.selected, .copy(out.path))]), "Copied 2 photos to out · ⌘Z")
        XCTAssertEqual(names(out), ["img02.jpg", "img05.jpg"])
        grid.close()
        viewer.run([.batch(.selected, .copy(out.path))])
        XCTAssertEqual(toast(viewer), "⇧T opens the thumbnail grid: photos are selected there")
    }

    // MARK: Commands of other apps (#134)

    private func command(_ viewer: ViewerWindowController, _ id: String, meanwhile: () -> Void = {}, line: UInt = #line) -> CommandAnswer? {
        var answer: CommandAnswer?
        viewer.run(id) { answer = $0 }
        meanwhile()
        XCTAssertTrue(spin(30) { answer != nil }, "\(id) was not answered", line: line)
        return answer
    }

    /// Another app's action does what its key would: to the photos selected, with the grid in front. It asks a person before
    /// photos go to the Trash, runs no command on them, and does nothing to others than were selected as it came.
    func testCommands() throws {
        let (viewer, grid) = try openFolder(12)
        XCTAssertEqual(command(viewer, "select.all"), .text(""))
        XCTAssertEqual(selected(viewer).count, 12)
        select(grid, [2, 5, 7])
        XCTAssertEqual(command(viewer, "batch.selected:meta.rate:3"), .text("★★★ on 3 photos · ⌘Z"))
        XCTAssertEqual(command(viewer, "meta.rate:4"), .text("★★★★ on 3 photos · ⌘Z"))
        XCTAssertEqual(marked { !$0.names.isEmpty }, [2, 5, 7])
        var asked = 0
        viewer.confirm = { _, _, _ in
            asked += 1
            return false
        }
        XCTAssertEqual(command(viewer, "file.trash"), .cancelled)
        XCTAssertEqual(asked, 1, "one photo goes without a question, as ⌘Z brings it back: many do not")
        XCTAssertEqual(command(viewer, "file.delete"), .failed("Delete Immediately: one photo at a time, and 3 are selected"))
        XCTAssertEqual(asked, 1)
        guard case .failed(let why)? = command(viewer, "exec:touch {dir}/../never") else { return XCTFail("it ran") }
        XCTAssertTrue(why.hasPrefix("exec: does not run for another app"), why)
        guard case .failed(let print)? = command(viewer, "file.print") else { return XCTFail("it asked") }
        XCTAssertTrue(print.hasPrefix("batch.selected:file.print does not run for another app"), print)
        guard case .failed(let export)? = command(viewer, "file.export") else { return XCTFail("it asked") }
        XCTAssertTrue(export.hasPrefix("batch.selected:file.export does not run for another app"), export)

        // The user selects one more before its turn comes.
        XCTAssertEqual(command(viewer, "meta.rate:1") { self.click(grid, 8, .command) }, .failed("Other photos were selected first: nothing done"))
        XCTAssertEqual(command(viewer, "meta.rate:1"), .text("★ on 4 photos · ⌘Z"))

        // Two in a row, of which the first gives them other names: they are the same photos.
        var answers: [CommandAnswer] = []
        viewer.run("batch.selected:file.rename:trip-{index}") { answers.append($0) }
        viewer.run("batch.selected:meta.rate:5") { answers.append($0) }
        XCTAssertTrue(spin(30) { answers.count == 2 })
        XCTAssertEqual(answers.last, .text("★★★★★ on 4 photos · ⌘Z"))
        XCTAssertEqual(names(folder).filter { FileOperations.tags(of: folder.appendingPathComponent($0)).names.contains { $0.contains("5") || $0 == "★★★★★" } },
                       ["trip-1.jpg", "trip-2.jpg", "trip-3.jpg", "trip-4.jpg"])

        viewer.run([.grid])
        XCTAssertEqual(command(viewer, "select.none"), .failed("⇧T opens the thumbnail grid: photos are selected there"))
        XCTAssertEqual(command(viewer, "batch.selected:meta.rate:2"), .text("★★ on 4 photos · ⌘Z"))
        grid.close()
        XCTAssertEqual(command(viewer, "batch.selected:meta.rate:2"), .failed("⇧T opens the thumbnail grid: photos are selected there"))
    }

    /// A command after one that gave the photos selected names in another order is about the same photos. In the grid
    /// `file.rename` is the batch's.
    func testCommandsAfterARenameThatTurnsTheirOrder() throws {
        let urls = writeSequence(12, width: 120, height: 80)
        for (n, url) in urls.enumerated() {  // the later its name, the older it is
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_780_000_000 - Double(n) * 3600)],
                                                  ofItemAtPath: url.path)
        }
        let viewer = try makeViewer()
        openAndWait(viewer, [urls[0]])
        waitForPhoto(viewer)
        let grid = try openGrid(viewer)
        select(grid, [2, 5, 7])
        let ids = selected(viewer).map { viewer.pipeline.files[$0].fileID }
        var answers: [CommandAnswer] = []
        viewer.run("file.rename:{date}_{time}") { answers.append($0) }
        viewer.run("meta.rate:5") { answers.append($0) }
        XCTAssertTrue(spin(30) { answers.count == 2 })
        XCTAssertEqual(answers, [.text("Renamed 3 photos · ⌘Z"), .text("★★★★★ on 3 photos · ⌘Z")])
        done(viewer)
        XCTAssertEqual(selected(viewer).map { viewer.pipeline.files[$0].fileID }, ids.reversed(), "the names turn their order")
    }
}
