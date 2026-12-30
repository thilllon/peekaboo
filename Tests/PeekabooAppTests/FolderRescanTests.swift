import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The browsed folder changes on disk while it is shown (folder watcher → rescan).
final class FolderRescanTests: ViewerTestCase {
    /// Renaming the image on screen (in Finder) keeps it on screen under its new name.
    func testRenamingTheImageOnScreenKeepsIt() throws {
        let viewer = try makeViewer()
        let urls = ["a", "b", "c", "d"].map {
            writeImage(folder.appendingPathComponent("\($0).jpg"), width: 900, height: 600, gray: 0.5)
        }
        openAndWait(viewer, [urls[1]])
        try FileManager.default.moveItem(at: urls[1], to: folder.appendingPathComponent("z best.jpg"))
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.contains { $0.name == "z best.jpg" } }, "no rescan")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "z best.jpg")
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "z best.jpg" })
    }

    /// The app's own moves and undos come back as folder events (#148): their listing is compared with the browsing set
    /// off the main thread, which finds that the set reflects them, and the main thread takes nothing. No second pass
    /// over the set (comparing it on the main thread cost every keep and reject 7 ms for 5,000 photos), and the
    /// pipeline's set is not set again.
    func testTheAppsOwnChangesComeBackWithoutASecondPassOverTheSet() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        // A shoot's size, which made the comparison cost milliseconds.
        for i in 0..<5_000 {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        openAndWait(viewer, [urls[1]])
        var shares: [Double] = []
        let actions: [(Action, String)] = [(.move("./_keep"), "img02.jpg"), (.undo, "img01.jpg"),
                                           (.move("./_rejects"), "img02.jpg")]
        for (action, shown) in actions {
            let before = viewer.rescanStats
            viewer.perform(action)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, shown)
            let revision = viewer.pipeline.filesRevision
            // Its folder event (debounced 50 ms); the rescan runs on a utility queue, slow to get a core on a loaded CI
            // machine.
            XCTAssertTrue(spin(30) { viewer.rescanStats.compared > before.compared }, "\(action.id): no rescan")
            spin(0.3)  // a later event of the same action
            XCTAssertEqual(viewer.rescanStats.changed, before.changed, "\(action.id): the set was replaced again")
            XCTAssertEqual(viewer.pipeline.filesRevision, revision, "\(action.id): the pipeline's set was set again")
            XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "\(action.id): compared on the main thread")
            shares.append(viewer.rescanStats.mainThreadMs)
        }
        XCTAssertEqual(viewer.pipeline.files.count, 5_003)
        print("rescan: the main thread took the app's own changes in", shares.map { String(format: "%.3f ms", $0) })
        // The share counts freeing what the result still holds there: 0.65 ms when it keeps the listing.
        XCTAssertLessThan(shares.min()!, 0.2, "a regression guard: ~0.004 ms on an M4 Pro (debug build), 2 ms when the "
                          + "comparison runs on the main thread")
    }

    /// Another app's change is compared off the main thread too, and the new set taken with the photo on screen kept.
    func testAnotherAppsChangeIsComparedOffTheMainThread() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[2]])
        let before = viewer.rescanStats
        writeImage(folder.appendingPathComponent("img01b.jpg"), width: 900, height: 600, gray: 0.3)
        // The rescan runs on a utility queue: slow to get a core on a loaded CI machine.
        XCTAssertTrue(spin(30) { viewer.pipeline.files.contains { $0.name == "img01b.jpg" } }, "no rescan")
        XCTAssertGreaterThan(viewer.rescanStats.changed, before.changed)
        XCTAssertEqual(viewer.rescanStats.comparedOnMainThread, 0, "compared on the main thread")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertEqual(viewer.pipeline.index, 3)
    }

    /// Photos come in next to the one on screen after a look at that longer than the prefetch horizon (2.5 s): none of
    /// them is decoded before the last has come, and then the one that stays next to it is, as after a key press, so
    /// that → finds it sharp.
    func testAfterALongLookThePhotoThatStaysNextIsPrefetchedOnceTheFolderIsQuiet() throws {
        let viewer = try makeViewer()
        var config = viewer.pipeline.config
        config.tuning.quietMs = 3000  // the listings of a busy machine come far apart
        viewer.pipeline.updateConfig(config)
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[1]])
        spin(3)
        func isSharp(_ name: String) -> Bool {
            viewer.pipeline.files.first { $0.name == name }.map { viewer.pipeline.cachedTiers(for: $0).contains(.screen) } ?? false
        }
        // Each sorts right after the photo on screen, before the one that came last. They go on coming for longer than
        // `quietMs`: the wait starts again with each.
        let names = "lkjihgfedcba".map { "img01\($0).jpg" }
        for name in names {
            writeImage(folder.appendingPathComponent(name), width: 900, height: 600, gray: 0.3)
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count > 2 && viewer.pipeline.files[2].name == name }, "no rescan")
            spin(0.35)
            XCTAssertEqual(names.filter(isSharp), [], "decoded while photos come in")
        }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertTrue(spin(20) { isSharp("img01a.jpg") }, "not prefetched")
    }

    /// An import that brings another photo next to the one on screen every 250 ms: the full resolution of the photo on
    /// screen is decoded after the usual look at it (0.4 s), before the import ends, so that a 1:1 zoom has it at once.
    func testAnImportNextToThePhotoOnScreenLeavesItsFullTierOnTime() throws {
        let viewer = try makeViewer()
        var config = viewer.pipeline.config
        config.screenLongSide = 600  // half the photo's: its full tier is another decode
        config.tuning.fullMaxCostMs = .infinity  // on any machine
        viewer.pipeline.updateConfig(config)
        viewer.window?.setContentSize(NSSize(width: 280, height: 190))  // the fit view asks for no more than that
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        let shown = try XCTUnwrap(viewer.pipeline.currentFile)
        let before = viewer.rescanStats.changed
        var hadFull = false
        for i in 0..<12 where !hadFull {
            writeImage(folder.appendingPathComponent(String(format: "aa%02d.jpg", i)), width: 900, height: 600, gray: 0.3)
            hadFull = spin(0.25) { viewer.pipeline.cachedTiers(for: shown).contains(.full) }
        }
        XCTAssertTrue(hadFull, "held back until the import ends")
        XCTAssertTrue(spin(30) { viewer.rescanStats.changed > before }, "no rescan")
        XCTAssertEqual(viewer.pipeline.currentFile?.url, shown.url)
    }

    /// The look at the photo on screen goes on as if nothing had come when another photo comes in, and once the folder is
    /// quiet after it.
    func testAPhotoThatComesInLeavesTheClockAlone() throws {
        let viewer = try makeViewer()
        var config = viewer.pipeline.config
        config.tuning.quietMs = 100
        viewer.pipeline.updateConfig(config)
        let urls = writeSequence(4)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.next)
        let pressed = viewer.pipeline.navigation.lastNav
        writeImage(folder.appendingPathComponent("img01b.jpg"), width: 900, height: 600, gray: 0.3)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 5 }, "no rescan")
        spin(0.5)
        XCTAssertEqual(viewer.pipeline.navigation.lastNav, pressed)
    }

    // MARK: Another app fills the folder (#131)

    /// What is browsed while photos arrive: one folder, two opened together, or one with a subfolder.
    private enum Browsed: CaseIterable { case folder, set, tree }

    /// A viewer on eight photos of `browsed`, with the pace that a viewer on screen has and a clock that the test sets, and the
    /// folder that is filled. Any step was long ago.
    private func watch(_ browsed: Browsed) throws -> (viewer: ViewerWindowController, folder: URL, pass: (TimeInterval) -> Void) {
        let place = root.appendingPathComponent("\(browsed)", isDirectory: true)
        let card = browsed == .folder ? place : place.appendingPathComponent("Card", isDirectory: true)
        writeSequence(4, in: browsed == .set ? place.appendingPathComponent("Before", isDirectory: true) : place)
        writeSequence(4, in: card, prefix: "img1")
        let viewer = try makeViewer()
        openAndWait(viewer, browsed == .set ? [place.appendingPathComponent("Before", isDirectory: true), card] : [place], file: "img00.jpg")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 8 && !viewer.isListingTree })
        spin(0.3)  // (the tree's events of the photos just written)
        // (Photos written just now are looked at once more: `ArrivingPhotosTests`.)
        var config = viewer.pipeline.config
        config.tuning.settleMs = 0
        viewer.pipeline.updateConfig(config)
        var now = Trace.now() + 3_600_000_000_000
        viewer.paceClock = { now }
        viewer.rescanPace = RescanPace(interval: 2)
        return (viewer, card, { now += UInt64($0 * 1e9) })
    }

    private var arrived = 0
    /// Another photo comes in, under its name at once.
    private func arrive(in folder: URL) {
        arrived += 1
        writeImage(root.appendingPathComponent("coming.jpg"), width: 90, height: 60, gray: 0.3)
        let name = String(format: "img2%03d.jpg", arrived)
        XCTAssertNoThrow(try FileManager.default.moveItem(at: root.appendingPathComponent("coming.jpg"), to: folder.appendingPathComponent(name)))
    }

    /// Photos come while time stands still, each once the one before is listed, until the pace holds one back.
    private func arriveUntilItWaits(_ viewer: ViewerWindowController, in folder: URL, line: UInt = #line) {
        for _ in 0..<20 where !viewer.rescanPace.isWaiting {
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting || viewer.pipeline.files.count == 8 + self.arrivedIn(folder) }, line: line)
            XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests || viewer.rescanPace.isWaiting }, line: line)
        }
        XCTAssertTrue(viewer.rescanPace.isWaiting, "every photo is listed as it comes", line: line)
    }

    /// A folder that nobody fills: what is done there shows at once, while time stands still.
    func testTheFirstChangeIsListedAtOnce() throws {
        for browsed in Browsed.allCases {
            let (viewer, folder, _) = try watch(browsed)
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 9 }, "\(browsed): the first photo waits")
            viewer.window?.close()
        }
    }

    /// Photos keep coming while time stands still: the listings stop after the first ones. After two seconds there is one, with
    /// all that came, and none for what comes after it until two more have passed.
    func testAFolderThatKeepsChangingIsListedEveryTwoSeconds() throws {
        for browsed in Browsed.allCases {
            let (viewer, folder, pass) = try watch(browsed)
            let before = viewer.rescanStats.compared
            arriveUntilItWaits(viewer, in: folder)
            for _ in 0..<5 { arrive(in: folder) }
            spin(0.5)
            XCTAssertLessThanOrEqual(viewer.rescanStats.compared, before + RescanPace.atOnce, "\(browsed)")
            XCTAssertLessThanOrEqual(viewer.pipeline.files.count, 8 + arrivedIn(folder) - 5, "\(browsed)")
            for _ in 0..<2 {
                let listed = viewer.rescanStats.compared
                pass(1.5)
                viewer.listChanges()
                XCTAssertFalse(viewer.isListingAgainForTests, "\(browsed): before two seconds have passed")
                pass(0.6)
                viewer.listChanges()
                XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 8 + self.arrivedIn(folder) }, "\(browsed)")
                XCTAssertEqual(viewer.rescanStats.compared, listed + 1, "\(browsed): one listing for them all")
                arrive(in: folder)
                XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, "\(browsed)")
            }
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg", "\(browsed)")
            viewer.window?.close()
        }
    }

    private func arrivedIn(_ folder: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("img2") }.count
    }

    /// A change that comes while somebody steps is listed once they pause, the first one too.
    func testAListingWaitsForAPauseOfTheViewer() throws {
        for browsed in Browsed.allCases {
            let (viewer, folder, _) = try watch(browsed)
            let compared = viewer.rescanStats.compared
            viewer.quietTime = 1e6  // the last step was just now
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, "\(browsed)")
            viewer.listChanges()
            drainMainQueue()
            XCTAssertFalse(viewer.isListingAgainForTests, "\(browsed): listed while somebody steps")
            XCTAssertEqual(viewer.rescanStats.compared, compared, "\(browsed)")
            viewer.quietTime = 0.5
            viewer.listChanges()
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 9 }, "\(browsed)")
            viewer.window?.close()
        }
    }

    /// The viewer looks again by itself when the time has come: nothing else reminds it of the last photo.
    func testTheLastPhotoIsListedWithoutAnotherChange() throws {
        let (viewer, folder, _) = try watch(.folder)
        viewer.rescanPace = RescanPace(interval: 0.5)
        arriveUntilItWaits(viewer, in: folder)
        // One more. A watcher that waits longer than the viewer's says when that has told of it.
        var isTold = false
        let watcher = try XCTUnwrap(FolderWatcher(directory: folder, debounce: 0.3) { isTold = true })
        defer { watcher.cancel() }
        arrive(in: folder)
        XCTAssertTrue(spin(30) { isTold })
        XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests })
        XCTAssertLessThan(viewer.pipeline.files.count, 8 + arrived)
        XCTAssertTrue(viewer.rescanPace.isWaiting)
        let still = viewer.paceClock(), from = Trace.now()
        viewer.paceClock = { still + Trace.now() - from }  // time goes on
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 8 + self.arrived && !viewer.rescanPace.isWaiting },
                      "the last photos were never listed")
    }

    /// A look at the pace that is due much later belongs to the folder browsed until now: a photo that comes into the next one, in the
    /// middle of a step, shows after the pause.
    func testAnotherFolderDoesNotWaitForTheOneBefore() throws {
        let (viewer, folder, _) = try watch(.folder), next = root.appendingPathComponent("next", isDirectory: true)
        viewer.rescanPace = RescanPace(interval: 100_000)
        arriveUntilItWaits(viewer, in: folder)
        writeSequence(8, in: next, width: 90, height: 60)
        openAndWait(viewer, [next], file: "img00.jpg")
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 8 && !viewer.isListingTree && !viewer.isListingAgainForTests })
        XCTAssertFalse(viewer.rescanPace.isWaiting)
        viewer.paceClock = Trace.now
        viewer.quietTime = 2
        viewer.perform(.next)
        arrive(in: next)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 9 }, "nobody looks")
    }

    /// A photo every few seconds, still warm (it is looked at once more), and in the order of capture (it is put in its place): each
    /// shows at once, though time stands still, as these listings of the viewer's own are not counted.
    func testTheViewersOwnListingsHoldNoPhotoBack() throws {
        defer { FolderScanner.order = .name }
        for order in ["name", "captured"] {
            let place = root.appendingPathComponent(order, isDirectory: true)
            for i in 0..<3 { arrive("a\(i).jpg", in: place, minute: 10 + i) }
            let viewer = try makeViewer(toml: "[general]\nsort = \"\(order)\"\n")
            openAndWait(viewer, [place], file: "a0.jpg")
            XCTAssertTrue(spin(30) { viewer.pipeline.isMetadataComplete && !viewer.isListingAgainForTests })
            spin(0.5)
            var config = viewer.pipeline.config
            config.tuning.settleMs = order == "name" ? 1_000 : 0
            viewer.pipeline.updateConfig(config)
            let now = Trace.now() + 3_600_000_000_000
            viewer.paceClock = { now }
            viewer.rescanPace = RescanPace(interval: 2)
            for i in 0..<RescanPace.atOnce {
                let compared = viewer.rescanStats.compared
                arrive("b\(i).jpg", in: place, minute: 5 - i)
                XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 4 + i }, "\(order): photo \(i + 1) waits")
                guard i < RescanPace.atOnce - 1 else { break }  // (what follows this one waits as another photo would)
                // It is listed once more, or in its place.
                XCTAssertTrue(spin(30) { viewer.rescanStats.compared >= compared + 2 && !viewer.isListingAgainForTests }, "\(order) \(i)")
                if order == "captured" { XCTAssertTrue(spin(30) { viewer.pipeline.files.first?.name == "b\(i).jpg" }, "\(i)") }
            }
            viewer.window?.close()
        }
    }

    /// A photo taken `minute` minutes after three comes into `folder`.
    private func arrive(_ name: String, in folder: URL, minute: Int) {
        let coming = root.appendingPathComponent("coming.jpg"), time = String(format: "2026:06:13 15:%02d:00", minute)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        writeImage(coming, width: 90, height: 60, gray: 0.3,
                   properties: [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time]])
        XCTAssertNoThrow(try FileManager.default.moveItem(at: coming, to: folder.appendingPathComponent(name)))
    }

    /// Somebody steps for ten seconds and never pauses: the photos come after a step, in a turn of their own. Near the end of the
    /// set they come with the first step there.
    func testSomebodyWhoNeverPausesGetsThePhotosAfterAStep() throws {
        writeSequence(30, width: 90, height: 60)
        let viewer = try makeViewer()
        openAndWait(viewer, [folder], file: "img00.jpg")
        var now = Trace.now() + 3_600_000_000_000
        viewer.paceClock = { now }
        viewer.rescanPace = RescanPace(interval: 2)
        viewer.quietTime = 1e6
        func comes(_ count: Int, after steps: Int, _ what: String) {
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, what)
            for _ in 1..<max(steps, 1) {
                viewer.perform(.next)
                drainMainQueue()
                XCTAssertTrue(viewer.rescanPace.isWaiting, "\(what): listed at photo \(viewer.pipeline.index + 1)")
            }
            if steps == 1 { now += 10_000_000_000 }
            viewer.perform(.next)
            XCTAssertTrue(viewer.rescanPace.isWaiting, "\(what): the step itself pays for the listing")
            XCTAssertTrue(spin(30) { viewer.pipeline.files.count == count }, what)
        }
        comes(31, after: 1, "ten seconds")
        now += 10_000_000_000
        viewer.perform(.jump(17))  // twelve photos follow
        drainMainQueue()
        comes(32, after: 2, "near the end")
        XCTAssertEqual(viewer.pipeline.index, 20)
    }

    /// A command of the user's own (`exec:`) that moves the photo away: only the watcher tells, and the next photo is there for the
    /// next press, however many photos came before, and right after a step (the pause never comes here, and time stands still).
    /// Then what comes in waits again, but for what a command did that has just ended.
    func testWhatACommandDidShowsAtOnce() throws {
        continueAfterFailure = false  // (each press needs the one before)
        for browsed in Browsed.allCases {
            let (viewer, folder, pass) = try watch(browsed)
            let away = root.appendingPathComponent("away\(browsed)"), wait = root.appendingPathComponent("wait\(browsed)")
            try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
            viewer.quietTime = 1e6
            viewer.perform(.next)
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, "\(browsed)")
            func shows(_ name: String, _ what: String) {
                XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == name }, "\(browsed), \(what): \(viewer.pipeline.currentFile?.name ?? "")")
            }
            var ended = 0
            let first = try XCTUnwrap(viewer.pipeline.currentFile?.name)
            let names = viewer.pipeline.files.map(\.name), at = try XCTUnwrap(names.firstIndex(of: first))
            for i in 1...RescanPace.atOnce + 1 {
                viewer.perform(.exec("mv {path} '\(away.path)/'"))
                if i == 1 {
                    let actions: FileActions = try XCTUnwrap(property(viewer, "fileActionsMade")), end = actions.onCommandEnded
                    actions.onCommandEnded = {
                        end?()
                        ended += 1
                    }
                }
                shows(names[at + i], "press \(i)")
            }
            XCTAssertTrue(spin(30) { ended > RescanPace.atOnce && !viewer.isListingAgainForTests && !viewer.rescanPace.isWaiting }, "\(browsed)")
            // A long one, which does something at its beginning and at its end, with photos that come meanwhile.
            pass(5)
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, "\(browsed)")
            let last = names[at + RescanPace.atOnce + 3]
            viewer.perform(.exec("mv {path} '\(away.path)/'; while [ ! -e '\(wait.path)' ]; do sleep 0.05; done; "
                                     + "mv '\(folder.path)/\(names[at + RescanPace.atOnce + 2])' '\(away.path)/'"))
            shows(names[at + RescanPace.atOnce + 2], "a long command begins")
            XCTAssertTrue(spin(30) { !viewer.isListingAgainForTests && !viewer.rescanPace.isWaiting }, "\(browsed)")
            pass(5)
            arrive(in: folder)
            XCTAssertTrue(spin(30) { viewer.rescanPace.isWaiting }, "\(browsed)")
            viewer.listChanges()
            drainMainQueue()
            XCTAssertTrue(viewer.rescanPace.isWaiting, "\(browsed): listed without a pause")
            XCTAssertTrue(FileManager.default.createFile(atPath: wait.path, contents: nil))
            shows(last, "a long command ends")
            viewer.window?.close()
        }
    }

    /// The watcher of a folder that never rests tells up to a second later, here in an hour: once a command has ended it does now.
    func testACommandDoesNotWaitForTheFolderToRest() throws {
        let (viewer, folder, _) = try watch(.folder), wait = root.appendingPathComponent("wait")
        viewer.folderWatcher = FolderWatcher(directory: folder, debounce: 3600, longestWait: 3600) { [weak viewer] in viewer?.folderChanged() }
        var isTold = false
        let watcher = try XCTUnwrap(FolderWatcher(directory: folder, debounce: 0.3) { isTold = true })
        defer { watcher.cancel() }
        viewer.perform(.exec("mv {path} {dir}/.gone; while [ ! -e '\(wait.path)' ]; do sleep 0.05; done"))
        XCTAssertTrue(spin(30) { isTold })
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        XCTAssertTrue(FileManager.default.createFile(atPath: wait.path, contents: nil))
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "img01.jpg" }, "the photo it moved away stays")
    }

    /// A listing that started before a file action must not put the moved file back into the browsing set.
    func testFileMovedWhileTheFolderIsListedStaysOut() throws {
        let viewer = try makeViewer()
        // Enough entries that a listing takes a while: the window in which the move happens.
        for i in 0..<12_000 {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(String(format: "x%05d.jpg", i)).path, contents: nil)
        }
        let opened = writeImage(folder.appendingPathComponent("x06000.jpg"), width: 900, height: 600, gray: 0.5)
        openAndWait(viewer, [opened])
        let started = Trace.now()
        _ = try FolderScanner.scan(folder)
        let scanSeconds = Trace.ms(since: started) / 1000

        var reinserted: [String] = []
        for attempt in 0..<6 {
            let moved = try XCTUnwrap(viewer.pipeline.currentFile)
            // A change in the folder starts a (debounced) rescan, and the image is moved away while it lists.
            FileManager.default.createFile(atPath: folder.appendingPathComponent("new\(attempt).jpg").path, contents: nil)
            spin(0.05 + 0.4 * scanSeconds)
            viewer.perform(.move("./_keep"))
            XCTAssertFalse(viewer.pipeline.files.contains(moved), "the move did not remove \(moved.name)")
            // Until the rescans settle, the moved file must never be listed again.
            let deadline = Date().addingTimeInterval(max(0.8, 6 * scanSeconds))
            while Date() < deadline {
                if viewer.pipeline.files.contains(moved) {
                    reinserted.append(moved.name)
                    break
                }
                spin(0.003)
            }
        }
        XCTAssertEqual(reinserted, [], "moved files came back into the browsing set")
    }
}
