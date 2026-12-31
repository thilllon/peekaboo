import AppKit
import ImageIO
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// `batch.picks:file.export:<recipe>` and `batch.filtered:…` (#127) on a headless viewer: every photo has its export, or the
/// summary names it; one undo takes them all back; and culling goes on beside it. A test holds the batch at a photo of its choice.
/// The Trash is a folder of the test's.
final class BatchExportTests: ViewerTestCase {
    private var web: URL { root.appendingPathComponent("Web", isDirectory: true) }
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    /// What the test holds: let go as it ends, whatever failed.
    private var holds: [Hold] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
    }

    override func tearDown() {
        for hold in holds { hold.release() }
        holds = []
        (FileOperations.beforeExporting, FileActions.whileExporting) = (nil, nil)
        FileActions.exports.sync {}
        spin(0.05)
        (FileOperations.movesByCopying, FileOperations.whileCopying) = (false, nil)
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    // MARK: Helpers

    /// Holds the batch as it comes to the photo of a name, the first time only.
    private final class Hold: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var name: String?

        init(_ name: String) { self.name = name }

        func pass(_ url: URL) {
            guard lock.withLock({
                guard name == url.lastPathComponent else { return false }
                name = nil
                return true
            }) else { return }
            reached.signal()
            _ = gate.wait(timeout: .now() + 60)
        }

        var isReached: Bool { reached.wait(timeout: .now()) == .success }
        func release() { gate.signal() }
    }

    private func hold(at name: String) -> Hold {
        let hold = Hold(name)
        holds.append(hold)
        FileOperations.beforeExporting = { hold.pass($0) }
        return hold
    }

    private func reach(_ hold: Hold, line: UInt = #line) {
        XCTAssertTrue(spin(20) { hold.isReached }, "it did not come to that photo", line: line)
    }

    private func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func shown(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "it did not end", line: line)
    }

    /// The toast, a size in it as `N KB`, without its line breaks.
    private func said(_ viewer: ViewerWindowController) -> String? {
        toastText(viewer)?.replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "· [0-9.,]+ (bytes|KB|MB)", with: "· N KB", options: .regularExpression)
    }

    /// Runs `action` to its end; returns what it says then.
    private func run(_ viewer: ViewerWindowController, _ action: Action, line: UInt = #line) -> String? {
        viewer.perform(action)
        done(viewer, line: line)
        return said(viewer)
    }

    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        return try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
    }

    private func picks(_ recipe: String, to folder: URL? = nil) -> Action {
        .batch(.picks, .export(recipe + " to=\((folder ?? web).path)"))
    }

    private func pick(_ urls: [URL], label: String? = nil) throws {
        for url in urls {
            var tags = FileOperations.flag("pick", in: FileOperations.tags(of: url))
            if let label { tags = FileOperations.label(label, in: tags, labelNames: NSWorkspace.shared.fileLabels) }
            try FileOperations.write(tags, to: url)
        }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    private func waitForTags(_ viewer: ViewerWindowController, _ count: Int, line: UInt = #line) {
        XCTAssertTrue(spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && picks?.count == count
        }, "the folder's tags were not read", line: line)
    }

    /// Eight photos, 1, 2, 4, 6 and 7 picked, 2 and 6 red too; open on `current`, tags read.
    private func openPicks(_ viewer: ViewerWindowController, at current: Int = 0) throws -> [URL] {
        let urls = writeSequence(8, width: 300, height: 200)
        try pick([1, 4, 7].map { urls[$0] })
        try pick([2, 6].map { urls[$0] }, label: "red")
        openAndWait(viewer, [urls[current]])
        waitForTags(viewer, 5)
        return urls
    }

    private func show(_ viewer: ViewerWindowController, _ name: String, line: UInt = #line) {
        viewer.perform(.jump((shown(viewer).firstIndex(of: name) ?? 0) - viewer.pipeline.index))
        XCTAssertTrue(spin(20) { viewer.displayedFile?.name == name && viewer.shownTierForTests != nil }, "\(name) does not show", line: line)
    }

    /// Which photo of `writeSequence` an export is of, by its gray, and its sides.
    private func content(_ name: String) throws -> (photo: Int, size: [Int]) {
        let (gray, size) = try look(at: web.appendingPathComponent(name)), originals = try grays.get()
        return (originals.indices.min { abs(originals[$0] - gray) < abs(originals[$1] - gray) } ?? -1, size)
    }

    /// The gray of each photo of `writeSequence`.
    private lazy var grays = Result {
        try writeSequence(8, in: root.appendingPathComponent("grays", isDirectory: true), width: 30, height: 20).map { try look(at: $0).gray }
    }

    private func look(at url: URL) throws -> (gray: Int, size: [Int]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), url.lastPathComponent)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), url.lastPathComponent)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(try XCTUnwrap(context.data).load(as: UInt8.self)), [image.width, image.height])
    }

    // MARK: What is made

    /// `{index}` counts among the picks, in the folder's order; the turn on screen, of one of them, is in none; ⌘Z and ⇧⌘Z are one
    /// step.
    func testThePicksAreExportedInTheirOrder() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer, at: 2), before = try urls.map { try Data(contentsOf: $0) }
        viewer.perform(.rotateClockwise)
        FileActions.exports.suspend()
        viewer.perform(picks("size=150 name={index:3} of {count}"))
        XCTAssertEqual(toastText(viewer), "Exporting 5 picks to Web…")
        FileActions.exports.resume()
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 5 picks to Web · N KB · ⌘Z")
        let made = ["001 of 5.jpg", "002 of 5.jpg", "003 of 5.jpg", "004 of 5.jpg", "005 of 5.jpg"]
        XCTAssertEqual(names(web), made)
        XCTAssertEqual(try made.map { try content($0).photo }, [1, 2, 4, 6, 7])
        XCTAssertEqual(try made.map { try content($0).size }, Array(repeating: [150, 100], count: 5))
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before)
        XCTAssertEqual(shown(viewer).count, 8)

        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo: moving 5 exported photos to the Trash…")
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Export 5 photos to Web")
        XCTAssertEqual(names(web), [])
        XCTAssertEqual(names(trash), made)
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), "Redo: moving 5 exported photos to Web…")
        done(viewer)
        XCTAssertEqual(toastText(viewer), "Redo: Export 5 photos to Web")
        XCTAssertEqual(names(web), made)
    }

    /// The photos a filter keeps, one of which is no pick, are exported next to themselves without a `to`.
    func testTheFilteredPhotosAreExported() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.perform(.batch(.filtered, .export("size=150")))
        XCTAssertEqual(toastText(viewer), "No filter on: View › Filter chooses one")
        viewer.perform(.filter("label:red"))
        XCTAssertEqual(run(viewer, .batch(.filtered, .export("size=150"))), "Exported 2 photos to Export · N KB · ⌘Z")
        XCTAssertEqual(names(folder.appendingPathComponent("Export")), ["img02.jpg", "img06.jpg"])
    }

    /// Asked for again nothing is made of those that are there; three more picks are three more exports, whose undo leaves the
    /// first.
    func testTheSamePicksTwiceAreThereAlready() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 5 picks to Web · N KB · ⌘Z")
        XCTAssertEqual(run(viewer, picks("size=150")), "All 5 picks are already in Web")
        for k in [0, 3, 5] {
            show(viewer, urls[k].lastPathComponent)
            viewer.perform(.flag("pick"))
        }
        try Data("not of an export".utf8).write(to: web.appendingPathComponent("img03.jpg"))
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 3 of 8 picks to Web · N KB · 1 saved under a new name (img03 2.jpg) · "
                       + "5 already there · ⌘Z")
        XCTAssertEqual(names(web).count, 9)
        XCTAssertEqual(run(viewer, .undo), "Undo: Export 3 photos to Web")
        XCTAssertEqual(names(web), ["img01.jpg", "img02.jpg", "img03.jpg", "img04.jpg", "img06.jpg", "img07.jpg"])
        XCTAssertEqual(try String(contentsOf: web.appendingPathComponent("img03.jpg"), encoding: .utf8), "not of an export")
    }

    /// Two folders browsed as one, with a photo of the same name each: into one folder both go.
    func testPhotosOfOneNameFromTwoFolders() throws {
        let viewer = try makeViewer()
        let a = writeSequence(2, in: root.appendingPathComponent("a", isDirectory: true), width: 300, height: 200)
        let b = writeSequence(4, in: root.appendingPathComponent("b", isDirectory: true), width: 200, height: 300)
        try pick([a[1], b[1], b[3]])
        viewer.open([a[0].deletingLastPathComponent(), b[0].deletingLastPathComponent()])
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 6 && viewer.shownTierForTests != nil })
        waitForTags(viewer, 3)
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 3 picks to Web · N KB · 1 saved under a new name (img01 2.jpg) · ⌘Z")
        XCTAssertEqual(names(web), ["img01 2.jpg", "img01.jpg", "img03.jpg"])
        XCTAssertEqual(run(viewer, picks("size=150")), "All 3 picks are already in Web")
        // A folder next to each photo is one in each folder.
        XCTAssertEqual(run(viewer, .batch(.picks, .export("size=100 to=./Small"))), "Exported 3 picks to Small · N KB · ⌘Z")
        XCTAssertEqual([a, b].map { names($0[0].deletingLastPathComponent().appendingPathComponent("Small")) },
                       [["img01.jpg"], ["img01.jpg", "img03.jpg"]])
        XCTAssertEqual(run(viewer, .undo), "Undo: Export 3 photos to Small")
    }

    /// The picker names what goes and where it is about to, and the photos are those it asked for, whatever is opened meanwhile.
    /// The folder of the next move is the one it was.
    func testItAsksWhereTo() throws {
        let viewer = try makeViewer(toml: "[slots]\nweb = \"\(web.path)\"\n")
        let urls = try openPicks(viewer), actions = try fileActions(viewer)
        let other = writeSequence(2, in: root.appendingPathComponent("other", isDirectory: true), prefix: "o", width: 60, height: 40)
        viewer.perform(.copy(root.appendingPathComponent("copies").path))
        done(viewer)
        var titles: [String] = []
        actions.pickDestination = { menu in
            titles.append(menu.title)
            return nil
        }
        let ask = Action.batch(.picks, .export("size=150 to=ask"))
        viewer.perform(ask)
        XCTAssertFalse(viewer.isRunningFileOperation)
        actions.pickDestination = { [unowned viewer] menu in
            self.openAndWait(viewer, [other[0]])
            return menu.items.first { $0.title.hasPrefix("web ") }?.tag
        }
        XCTAssertEqual(run(viewer, ask), "Exported 5 picks to Web · N KB · ⌘Z")
        XCTAssertEqual(titles, ["Export 5 Picks to…"])
        XCTAssertEqual(names(web), [1, 2, 4, 6, 7].map { urls[$0].lastPathComponent })
        XCTAssertEqual((property(actions, "lastDestination") as URL?)?.lastPathComponent, "copies")
    }

    // MARK: What is not made

    /// Whatever keeps a photo from being exported, the summary names it, and the others are there. The same again tries those.
    func testPhotosThatFailAreNamedAndTheRestGoOn() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(8, width: 300, height: 200), damaged = try Data(contentsOf: urls[2])
        try Data("no photo".utf8).write(to: urls[2])
        try Data("raw".utf8).write(to: folder.appendingPathComponent("img06.CR3"))
        try pick(urls)
        openAndWait(viewer, [urls[6]])
        waitForTags(viewer, 8)
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.companions == ["img06.CR3"] }, "not listed as a pair")
        viewer.perform(.raw)  // its RAW is on screen, so that is what the export is made from: this one cannot be read
        let hold = hold(at: "img03.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        // Another app takes one away, and gives the name of another one to a third.
        let files = FileManager.default
        try files.removeItem(at: urls[4])
        try files.removeItem(at: urls[5])
        try files.moveItem(at: urls[7], to: urls[5])
        hold.release()
        done(viewer)
        let text = try XCTUnwrap(said(viewer))
        XCTAssertEqual(text, "Exported 3 of 8 picks to Web · N KB · 5 failed: Cannot export img02.jpg: Unsupported format "
                       + "(also img04.jpg, img05.jpg, img06.jpg, img07.jpg) · ⌘Z")
        XCTAssertEqual(names(web), ["img00.jpg", "img01.jpg", "img03.jpg"])
        XCTAssertEqual(try names(web).map { try content($0).photo }, [0, 1, 3])
        // One of them is well again.
        try damaged.write(to: urls[2])
        try pick([urls[2]])
        XCTAssertTrue(spin(20) { self.shown(viewer).count == 6 && !viewer.isListingAgainForTests }, "\(shown(viewer))")
        waitForTags(viewer, 6)
        let again = try XCTUnwrap(run(viewer, picks("size=150")))
        XCTAssertTrue(again.hasPrefix("Exported 2 of 6 picks to Web · N KB · 3 already there · 1 failed: Cannot export img06.jpg: "), again)
        XCTAssertEqual(names(web), ["img00.jpg", "img01.jpg", "img02.jpg", "img03.jpg", "img05.jpg"])
    }

    /// The names of all that failed, as far as a toast has room for them.
    func testTheSummaryNamesTwelveMoreOfThoseThatFailed() throws {
        let viewer = try makeViewer(), photo = writeSequence(1, width: 300, height: 200)[0]
        let others = try (10..<25).map { k in
            let url = folder.appendingPathComponent("x\(k).jpg")
            try Data("no photo".utf8).write(to: url)
            return url
        }
        try pick([photo] + others)
        openAndWait(viewer, [photo])
        waitForTags(viewer, 16)
        let twelve = (11..<23).map { "x\($0).jpg" }.joined(separator: ", ")
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 1 of 16 picks to Web · N KB · 15 failed: Cannot export x10.jpg: "
                       + "Unsupported format (also \(twelve) and 2 more) · ⌘Z")
    }

    /// A file that is written to while it is read may give half of a picture.
    func testAPhotoWrittenToMeanwhileIsNamed() throws {
        let viewer = try makeViewer()
        writeSequence(8, width: 300, height: 200)
        try pick([1, 4, 6].map { folder.appendingPathComponent("img0\($0).jpg") })
        openAndWait(viewer, [folder.appendingPathComponent("img00.jpg")])
        waitForTags(viewer, 3)
        FileActions.whileExporting = { source in
            if source.lastPathComponent == "img04.jpg" { utimes(source.path, nil) }
        }
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 2 of 3 picks to Web · N KB · 1 failed: Cannot export img04.jpg: it was "
                       + "changed while it was exported · ⌘Z")
        XCTAssertEqual(names(web), ["img01.jpg", "img06.jpg"])
    }

    /// Esc ends it after the photo at hand and does nothing else; what is made stays, and one undo takes it back.
    func testEscStopsTheExportBeforeItsNextPhoto() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let hold = hold(at: "img02.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        viewer.perform(.escape)
        XCTAssertEqual(toastText(viewer), "Stopping…")
        XCTAssertTrue(viewer.isRunningFileOperation)
        hold.release()
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 2 of 5 picks to Web · N KB · stopped: 3 not exported · ⌘Z")
        XCTAssertEqual(names(web), ["img01.jpg", "img02.jpg"])
        XCTAssertEqual(viewer.window?.isVisible, true)
        XCTAssertEqual(run(viewer, .undo), "Undo: Export 2 photos to Web")
        XCTAssertEqual(names(web), [])
    }

    /// A quit does not wait for hundreds of photos: the batch ends once the one at hand is whole.
    func testAQuitEndsTheExportAtItsNextPhoto() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let actions = try fileActions(viewer), hold = hold(at: "img02.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        let quits = Locked(false)
        XCTAssertTrue(actions.stopForQuit { quits.mutate { $0 = true } })
        XCTAssertFalse(quits.value)
        hold.release()
        XCTAssertTrue(spin(20) { quits.value })
        XCTAssertEqual(names(web), ["img01.jpg", "img02.jpg"], "whole, and no hidden file")
        done(viewer)
    }

    // MARK: Beside it

    /// It may take minutes: the photos are marked and trashed as ever, also those it has not come to, and what was done since it
    /// began is undone and redone. What gives them other names or writes into them waits, as do another batch and its own undo.
    func testCullingGoesOnMeanwhile() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        viewer.perform(.rate(2))
        viewer.perform(.undo)
        let hold = hold(at: "img02.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        let still = "Still exporting the picks: wait for it to finish"
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), still, "of what came before it")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), still, "its own")
        show(viewer, "img04.jpg")
        viewer.perform(.rate(3))
        XCTAssertEqual(toastText(viewer), "★★★")
        viewer.perform(.undo)
        XCTAssertEqual(FileOperations.tags(of: urls[4]).names, ["Pick"])
        viewer.perform(.redo)
        XCTAssertEqual(FileOperations.tags(of: urls[4]).names.count, 2)
        viewer.perform(.trash)
        XCTAssertEqual(names(trash), ["img04.jpg"])
        viewer.perform(.undo)
        XCTAssertEqual(names(trash), [], "back before its turn")
        show(viewer, "img06.jpg")
        viewer.perform(.rotateClockwise)
        for action in [Action.rename("other"), .saveRotation, .batch(.picks, .rate(1)), picks("size=100")] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), still, action.id)
        }
        viewer.perform(.trash)
        XCTAssertEqual(names(trash), ["img06.jpg"], "it has not come to that one either")
        XCTAssertTrue(viewer.isRunningFileOperation)
        hold.release()
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 4 of 5 picks to Web · N KB · 1 failed: img06.jpg is no longer there · ⌘Z")
        XCTAssertEqual(names(web), ["img01.jpg", "img02.jpg", "img04.jpg", "img07.jpg"])
        // The trash came after it began.
        viewer.perform(.undo)
        XCTAssertEqual(names(trash), [])
        XCTAssertEqual(names(web).count, 4)
        viewer.perform(.undo)
        XCTAssertEqual(FileOperations.tags(of: urls[4]).names, ["Pick"])
        XCTAssertEqual(run(viewer, .undo), "Undo: Export 4 photos to Web")
        XCTAssertEqual(names(web), [])
    }

    /// A photo exported on its own meanwhile comes after the batch, and is undone first; the undos in line come in that order.
    func testAPhotoExportedMeanwhileComesAfterIt() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let hold = hold(at: "img02.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        viewer.perform(.export("size=100 to=\(web.path)"))
        XCTAssertEqual(toastText(viewer), "Exporting img00.jpg…")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still exporting img00.jpg to Web")
        hold.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && self.names(self.trash) == ["img00.jpg"] }, "\(names(trash))")
        XCTAssertEqual(names(web), ["img01.jpg", "img02.jpg", "img04.jpg", "img06.jpg", "img07.jpg"])
        XCTAssertEqual(run(viewer, .undo), "Undo: Export 5 photos to Web")
    }

    /// What another job takes away or writes to is not exported, and then none of the photos is: the words are those of an export of
    /// it alone.
    func testItDoesNotBeginWhileOneOfItsPhotosIsChanged() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer, at: 1), out = root.appendingPathComponent("out", isDirectory: true)
        let leaving = Hold("img01.jpg"), writing = Hold("sync")
        holds += [leaving, writing]
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { leaving.pass($0) }
        FileOperations.beforeRewriting = { step in
            writing.pass(URL(fileURLWithPath: "/" + step))
            return nil
        }
        defer { FileOperations.beforeRewriting = nil }
        viewer.perform(.move(out.path))
        reach(leaving)
        openAndWait(viewer, [urls[1]])  // the folder lists it as long as it is there
        waitForTags(viewer, 5)
        viewer.perform(picks("size=150"))
        XCTAssertEqual(toastText(viewer), "Still moving img01.jpg to out: wait for it to finish")
        leaving.release()
        done(viewer)
        XCTAssertTrue(spin(20) { self.shown(viewer).count == 7 && !viewer.isListingAgainForTests })
        show(viewer, "img02.jpg")
        XCTAssertTrue(spin(20) { viewer.shownTierForTests.map { $0 >= .screen } == true })
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        reach(writing)
        viewer.perform(picks("size=150"))
        XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish")
        writing.release()
        done(viewer)
        XCTAssertEqual(names(web), [])
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 4 picks to Web · N KB · ⌘Z")
        XCTAssertEqual(try content("img02.jpg").size, [100, 150], "turned, now that its file is")
    }

    /// While an undo takes exports out of the folder none goes there: one that is there now would count as there already.
    func testNothingGoesWhereAnUndoRuns() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.perform(.export("size=150 to=\(web.path)"))
        done(viewer)
        let go = DispatchSemaphore(value: 0), reached = Locked(false)
        FileOperations.afterTrashing = { _ in
            reached.mutate { $0 = true }
            _ = go.wait(timeout: .now() + 30)
        }
        defer { FileOperations.afterTrashing = nil }
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { reached.value })
        viewer.perform(picks("size=150"))
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Still") == true }, toastText(viewer) ?? "")
        XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish")
        FileOperations.afterTrashing = nil
        go.signal()
        done(viewer)
        XCTAssertEqual(names(web), [])
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 5 picks to Web · N KB · ⌘Z")
    }

    /// What is decoded for the screen goes first: the batch takes no photo meanwhile (for 5 s at most).
    func testItWaitsBetweenTwoPhotosWhileTheViewerDecodes() throws {
        let decoder = StuckDecoder("img05.jpg"), viewer = try makeViewer(decoder: decoder)
        defer { decoder.open() }
        let urls = writeSequence(8, width: 300, height: 200)
        try pick([1, 2].map { urls[$0] })
        viewer.open([urls[5]])
        waitForTags(viewer, 2)
        XCTAssertTrue(spin(20) { decoder.isReached })
        let began = Date(), early = Locked(0)
        FileOperations.beforeExporting = { _ in
            if !decoder.isOpen, Date().timeIntervalSince(began) < 5 { early.mutate { $0 += 1 } }
        }
        viewer.perform(picks("size=150"))
        spin(0.3)
        decoder.open()
        done(viewer)
        XCTAssertEqual(early.value, 0)
        XCTAssertEqual(said(viewer), "Exported 2 picks to Web · N KB · ⌘Z")
    }

    // MARK: What changes while it waits for its turn

    /// Asks for the exports, which wait for their turn until `body` has run.
    private func inLine(_ viewer: ViewerWindowController, _ action: Action, _ body: () throws -> Void) rethrows {
        FileActions.exports.suspend()
        defer { FileActions.exports.resume() }
        viewer.perform(action)
        FileActions.exportLooks.sync {}
        try body()
    }

    /// The photos picked are exported, not what has their names by then: the RAW of a pair too, when that was chosen. Nor does an
    /// export become the JPEG of a RAW that came into its folder by then.
    func testAFileThatTookAPicksNameBeforeItsTurnIsNamed() throws {
        let viewer = try makeViewer()
        let raw = folder.appendingPathComponent("img04.CR3")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("raw".utf8).write(to: raw)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        let urls = try openPicks(viewer, at: 4)
        viewer.perform(.raw)
        try inLine(viewer, picks("size=150")) {
            try Data("raw".utf8).write(to: web.appendingPathComponent("img06.CR3"))
            for url in [urls[2], raw] {
                try FileManager.default.moveItem(at: url, to: root.appendingPathComponent(url.lastPathComponent))
                try FileManager.default.copyItem(at: urls[0], to: url)
            }
        }
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 3 of 5 picks to Web · N KB · 1 saved under a new name (img06 2.jpg) · 2 failed: Cannot export "
            + "img02.jpg: another file has the name img02.jpg now (also img04.jpg) · ⌘Z")
        XCTAssertEqual(names(web), ["img01.jpg", "img06 2.jpg", "img06.CR3", "img07.jpg"])
    }

    /// Trashed right after the key, or later while the batch waits, and put back once it runs: it is the same file.
    func testAPickThatIsBackByItsTurnIsExported() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer, at: 6)
        for (isEarly, size) in [(false, 150), (true, 100)] {
            show(viewer, "img06.jpg")
            let hold = hold(at: "img01.jpg")
            FileActions.exports.suspend()
            if isEarly { FileActions.exportLooks.suspend() }
            viewer.perform(picks("size=\(size) name={stem}-\(size)"))
            if !isEarly { FileActions.exportLooks.sync {} }
            viewer.perform(.trash)
            XCTAssertEqual(names(trash), ["img06.jpg"])
            if isEarly { FileActions.exportLooks.resume() }
            FileActions.exports.resume()
            reach(hold)
            viewer.perform(.undo)
            XCTAssertEqual(names(trash), [])
            hold.release()
            done(viewer)
            XCTAssertEqual(said(viewer), "Exported 5 picks to Web · N KB · ⌘Z", isEarly ? "before it was looked at" : "after")
        }
    }

    /// The name of a photo that was trashed meanwhile is not free: its undo brings it back under that.
    func testAnExportLeavesAPhotoThatIsInTheTrashItsName() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer, at: 3), before = try Data(contentsOf: urls[3])
        inLine(viewer, .batch(.picks, .export("size=150 name=img{index:2} to=."))) { viewer.perform(.trash) }
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 5 picks to \(folder.lastPathComponent) · N KB · 5 saved under new names (img01 2.jpg, …) · ⌘Z")
        XCTAssertFalse(names(folder).contains("img03.jpg"), "\(names(folder))")
        XCTAssertTrue(names(folder).contains("img03 2.jpg"), "\(names(folder))")
        viewer.perform(.undo)
        XCTAssertEqual(try Data(contentsOf: urls[3]), before)
    }

    // MARK: Undos in line

    /// Holds the move of the photo on screen, which an undo then waits for, while the batch is at `hold`.
    private func moveAway(_ viewer: ViewerWindowController, _ name: String, to out: URL) -> Hold {
        let moving = Hold(name)
        holds.append(moving)
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { moving.pass($0) }
        viewer.perform(.move(out.path))
        reach(moving)
        return moving
    }

    /// Two undos in line, for a photo on its way and for the batch: once that has made nothing there is nothing to undo of it, and
    /// not the change before it instead.
    func testAnUndoOfABatchThatMadeNothingUndoesNothingElse() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer), out = root.appendingPathComponent("out", isDirectory: true)
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 5 picks to Web · N KB · ⌘Z")
        show(viewer, "img03.jpg")
        viewer.perform(.rate(4))
        let rated = FileOperations.tags(of: urls[3]).names
        XCTAssertFalse(rated.isEmpty)
        let hold = hold(at: "img01.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        show(viewer, "img05.jpg")
        let moving = moveAway(viewer, "img05.jpg", to: out)
        viewer.perform(.undo)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still moving img05.jpg to out")
        hold.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "All 5 picks are already in Web" }, toastText(viewer) ?? "")
        moving.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && self.names(out).isEmpty }, "\(names(out))")
        drainMainQueue()
        done(viewer)
        XCTAssertEqual(FileOperations.tags(of: urls[3]).names, rated, "an older change was undone")
        XCTAssertEqual(names(web).count, 5)
    }

    /// An undo in line for a photo on its way is not for the batch before it: it runs, also when nothing came of that.
    func testABatchThatFailsLeavesTheUndosInLineAlone() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer, at: 5), out = root.appendingPathComponent("out", isDirectory: true)
        let hold = hold(at: "img01.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        let moving = moveAway(viewer, "img05.jpg", to: out)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still moving img05.jpg to out")
        for i in [1, 2, 4, 6, 7] { try FileManager.default.removeItem(at: urls[i]) }
        hold.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Exported 0 of 5 picks") == true }, toastText(viewer) ?? "")
        moving.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && self.names(out).isEmpty }, "it was not undone: \(names(out))")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[5].path))
    }

    /// A batch that does not get on is passed over by the undos (#229). One that takes earlier exports out of its folder ends it:
    /// what it finds there is on its way to the Trash. One of something else leaves it alone.
    func testAnUndoOfEarlierExportsEndsABatchThatWasPassedOver() throws {
        try undoEndsABatch(afterExportsTo: web)
    }

    /// Also when those went there by another path: the undo learns only on its own thread that it is the same folder.
    func testAnUndoOfExportsMadeThroughALinkEndsTheBatchToo() throws {
        let link = root.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: web)
        try undoEndsABatch(afterExportsTo: link)
    }

    private func undoEndsABatch(afterExportsTo earlier: URL) throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer, at: 5)
        let actions = try fileActions(viewer), patience = actions.patience
        XCTAssertEqual(run(viewer, picks("size=150", to: earlier)), "Exported 5 picks to \(earlier.lastPathComponent) · N KB · ⌘Z")
        viewer.perform(.trash)
        XCTAssertEqual(names(trash), ["img05.jpg"])
        let hold = hold(at: "img02.jpg"), trashing = Hold("img07.jpg")
        holds.append(trashing)
        viewer.perform(picks("size=150"))
        reach(hold)
        actions.patience = { 0 }
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Still exporting the picks · ⌘Z again undoes the change before it")
        actions.patience = patience
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.names(trash).isEmpty }, "the photo is not back")
        let next = self.hold(at: "img04.jpg")
        hold.release()
        reach(next)  // it goes on
        FileOperations.afterTrashing = { trashing.pass($0) }
        defer { FileOperations.afterTrashing = nil }
        // Refused until the one before it has ended, and once it runs itself.
        XCTAssertTrue(spin(20) {
            viewer.perform(.undo)
            return trashing.isReached
        }, toastText(viewer) ?? "")
        next.release()
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Exported") == true }, toastText(viewer) ?? "")
        XCTAssertEqual(toastText(viewer), "Exported 0 of 5 picks to Web · stopped: 5 not exported")
        trashing.release()
        done(viewer)
        XCTAssertEqual(names(web), [])
        XCTAssertEqual(run(viewer, picks("size=150")), "Exported 5 picks to Web · N KB · ⌘Z")
    }

    // MARK: The RAW of a pair

    /// `batch.picks` is of all picks, whatever the filter shows: the RAW chosen for one that it leaves out is what is exported.
    func testTheRAWChosenOfAPickThatAFilterLeavesOut() throws {
        let viewer = try makeViewer()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("raw".utf8).write(to: folder.appendingPathComponent("img04.CR3"))
        _ = try openPicks(viewer, at: 4)
        viewer.perform(.raw)
        viewer.perform(.filter("label:red"))
        XCTAssertTrue(spin(20) { self.shown(viewer).allSatisfy { ["img02.jpg", "img04.jpg", "img06.jpg"].contains($0) } })
        show(viewer, "img02.jpg")
        XCTAssertTrue(spin(20) { self.shown(viewer) == ["img02.jpg", "img06.jpg"] }, "\(shown(viewer))")
        viewer.perform(picks("size=150"))
        done(viewer)
        XCTAssertEqual(said(viewer), "Exported 4 of 5 picks to Web · N KB · 1 failed: Cannot export img04.jpg: Unsupported format (img04.CR3) · ⌘Z",
                       "of the RAW, which is none here")
        viewer.perform(.filter("none"))
        show(viewer, "img04.jpg")
        XCTAssertTrue(viewer.pipeline.decodesRAW(try XCTUnwrap(viewer.pipeline.currentFile)))
    }

    // MARK: Listings

    /// The folders that relative targets go beside, found without a look at every photo's.
    func testTheFoldersOfPhotos() {
        let names = ["/a/1.jpg", "/a/2.jpg", "/a/b/1.jpg", "/a/b c/1.jpg", "/a/b%2F/1.jpg", "/a/\u{D558}\u{B8E8}/\u{C0AC}\u{C9C4}.jpg", "/a/1 2.jpg",
                     "/ab/1.jpg", "/1.jpg"]
        let files = names.map { name in
            ImageFile(url: URL(fileURLWithPath: name), name: (name as NSString).lastPathComponent, byteSize: 1, modified: 1, fileID: 1)
        }
        XCTAssertEqual(FileActions.folders(of: files), Set(files.map { $0.url.deletingLastPathComponent() }))
        XCTAssertEqual(FileActions.folders(of: files).count, 7)
        XCTAssertEqual(FileActions.folders(of: []), [])
    }

    /// Exports into the folder browsed: its listing waits for the last one, and has them all.
    func testExportsIntoTheBrowsedFolderAreListedOnce() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let hold = hold(at: "img07.jpg"), compared = viewer.rescanStats.compared
        viewer.perform(picks("size=150 name={stem}_web", to: folder))
        reach(hold)
        XCTAssertTrue(spin(30) { viewer.isListingAgainForTests }, "the folder watcher says nothing of the four that are there")
        drainMainQueue()
        XCTAssertEqual(viewer.rescanStats.compared, compared, "listed halfway")
        XCTAssertEqual(shown(viewer).count, 8)
        hold.release()
        asSoonAs({ viewer.rescanStats.compared > compared }) { XCTAssertEqual(self.shown(viewer).count, 13) }
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        XCTAssertEqual(names(folder).filter { $0.hasSuffix("_web.jpg") }.count, 5)
    }

    /// Exports elsewhere ask for no listing, and hold none: photos that arrive meanwhile (a tethered camera) show at once.
    func testExportsIntoAnotherFolderLeaveTheListingsAlone() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let arriving = writeSequence(2, in: root.appendingPathComponent("card", isDirectory: true), prefix: "new", width: 60, height: 40)
        let hold = hold(at: "img07.jpg")
        viewer.perform(picks("size=150"))
        reach(hold)
        for (k, url) in arriving.enumerated() {
            try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
            XCTAssertTrue(spin(30) { self.shown(viewer).count == 9 + k && !viewer.isListingAgainForTests }, "\(shown(viewer))")
        }
        let revision = viewer.pipeline.filesRevision
        hold.release()
        asSoonAs({ !viewer.isRunningFileOperation }) { XCTAssertFalse(viewer.isListingAgainForTests, "it asks for a listing") }
        XCTAssertEqual(viewer.pipeline.filesRevision, revision)
        XCTAssertEqual(names(web).count, 5)
    }

    // MARK: Cost

    /// A step to the next photo costs the main thread what it costs without an export: the batch runs from before each move to
    /// after it, and its last photo is exported again and again until the test ends it.
    func testNavigationCostsTheSameWhileItExports() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let viewer = try makeViewer(), urls = writeSequence(24)
        try pick(Array(urls[20...]))
        openAndWait(viewer, [urls[0]])
        waitForTags(viewer, 4)
        let ends = Locked(true), exported = Locked(0)
        let exporter = PhotoExporter(try ExportRecipe("size=600"), device: RenderContext.shared.device)
        FileOperations.beforeExporting = { url in
            guard url.lastPathComponent == "img23.jpg" else { return }
            repeat {
                _ = try? exporter.data(for: ExportPhoto(file: FileOperations.imageFile(at: url)))
                exported.mutate { $0 += 1 }
            } while !ends.value
        }
        defer { ends.mutate { $0 = true } }
        func side(_ s: Int) {
            if s == 0 {
                ends.mutate { $0 = true }
                done(viewer)
            } else if !viewer.isRunningFileOperation {
                ends.mutate { $0 = false }
                viewer.perform(picks("size=600"))
            }
        }
        let moves = [
            NavigationMove(name: "next / previous", start: 10, actions: [.next, .previous], rounds: 8),
            NavigationMove(name: "6 × next", start: 2, actions: Array(repeating: .next, count: 6), rounds: 3),
        ]
        guard let costs = measureNavigation(viewer, moves, sides: ("alone", "while it exports"), steps: true, side: side,
                                            counters: { [viewer.isRunningFileOperation ? 1 : 0] }) else { return }
        done(viewer)
        for m in moves.indices {
            print(costs.report(m))
            costs.assertBounds(m)
        }
        print("exported meanwhile: \(exported.value)")
        XCTAssertGreaterThan(exported.value, 10, "nothing ran beside it")
    }
}

/// ImageIO's decoder, but for one photo, which it gives once the test opens it.
private final class StuckDecoder: ImageDecoder, @unchecked Sendable {
    private let base = ImageIODecoder(), name: String, lock = NSCondition()
    private var opened = false, reached = false

    init(_ name: String) { self.name = name }

    var isReached: Bool { lock.withLock { reached } }
    var isOpen: Bool { lock.withLock { opened } }
    func open() {
        lock.withLock {
            opened = true
            lock.broadcast()
        }
    }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        if url.lastPathComponent == name {
            lock.lock()
            reached = true
            while !opened, lock.wait(until: Date(timeIntervalSinceNow: 30)) {}
            lock.unlock()
        }
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }
}
