import AppKit
import ImageIO
import JavaScriptCore
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The commands of other apps (#134), on a headless viewer: `run action` runs any action id as a key does, but no `exec:`
/// and nothing with a folder or an app that config.toml does not name, and is answered with its toast once what it began
/// has ended, an error for whatever did not happen; `list photos` gives the photos browsed. No Apple event is sent, so
/// macOS asks nothing: the tests call what the command classes call, and a script stands in for `osascript`. The Trash is a
/// folder of the test's, and no app is ever opened.
final class CommandTests: ViewerTestCase {
    private var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    private var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    /// `out` by its name: another app gives no other folder.
    private var slots: String { "[slots]\nout = \"\(out.path)\"\n" }
    private var delegate: AppDelegate?

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = trash
    }

    override func tearDown() {
        FileOperations.afterTrashing = nil
        FileOperations.beforeRenaming = nil
        FileOperations.afterCopyingForMove = nil
        FileOperations.movesByCopying = false
        FileOperations.trashFolder = nil
        closeWindows(of: delegate)
        delegate = nil
        super.tearDown()
    }

    // MARK: Helpers

    private final class Answer { var value: CommandAnswer? }

    private func send(_ viewer: ViewerWindowController, _ id: String) -> Answer {
        let answer = Answer()
        viewer.run(id) {
            XCTAssertNil(answer.value, "\(id) was answered twice")
            answer.value = $0
        }
        return answer
    }

    private func list(_ viewer: ViewerWindowController, _ criteria: String? = nil) -> Answer {
        let answer = Answer()
        viewer.list(criteria) { answer.value = $0 }
        return answer
    }

    private func wait(_ answer: Answer) -> CommandAnswer? {
        spin(30) { answer.value != nil }
        return answer.value
    }

    private func run(_ viewer: ViewerWindowController, _ id: String) -> CommandAnswer? { wait(send(viewer, id)) }

    private func run(_ viewer: ViewerWindowController, picks criteria: String) -> CommandAnswer? { wait(list(viewer, criteria)) }

    private func names(_ answer: CommandAnswer?) -> [String]? {
        guard case .files(let files)? = answer else { return nil }
        return files.map(\.lastPathComponent)
    }

    private func names(_ viewer: ViewerWindowController) -> [String] { viewer.pipeline.files.map(\.name) }

    private func listing(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Eight photos, 1, 2, 4, 6 and 7 picked, 2 and 6 red too; open on 0. Skips where the volume stores no tags.
    private func openPicks(_ viewer: ViewerWindowController) throws -> [URL] {
        let urls = writeSequence(8, width: 300, height: 200)
        for k in [1, 2, 4, 6, 7] {
            var tags = FileOperations.flag("pick", in: FileOperations.tags(of: urls[k]))
            if k == 2 || k == 6 { tags = FileOperations.label("red", in: tags, labelNames: NSWorkspace.shared.fileLabels) }
            try FileOperations.write(tags, to: urls[k])
        }
        guard FileOperations.isPicked(urls[1]) else { throw XCTSkip("volume does not store Finder tags") }
        viewer.open([urls[0]])
        return urls
    }

    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        return try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
    }

    /// A small JPEG the camera rated `rating`, taken `second` seconds after midnight.
    @discardableResult
    private func writePhoto(_ name: String, rating: Int? = nil, second: Int? = nil) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        var properties: [CFString: Any] = [:]
        if let rating { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCStarRating: rating] }
        if let second {
            let time = String(format: "2026:06:13 %02d:%02d:%02d", second / 3600, second / 60 % 60, second % 60)
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: time]
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Maker", kCGImagePropertyTIFFModel: "Body"]
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// `body` in one turn of the main queue, which stands still meanwhile, as while a question is open: a command is
    /// looked at if `body` spins, and nothing another thread hands over lands.
    private func inOneTurn(_ body: @escaping () -> Void) {
        var ended = false
        DispatchQueue.main.async {
            body()
            ended = true
        }
        XCTAssertTrue(spin(20) { ended })
    }

    /// `body` in the turn the metadata sweep ends in, once: what the viewer makes of it off the main thread is not there.
    private func whenTheSweepEnds(_ viewer: ViewerWindowController, _ body: @escaping () -> Void) {
        let landed = viewer.pipeline.onCaptureMetadata
        viewer.pipeline.onCaptureMetadata = { [weak viewer] in
            landed?()
            guard let viewer, viewer.pipeline.isMetadataComplete else { return }
            viewer.pipeline.onCaptureMetadata = landed
            body()
        }
    }

    /// The metadata sweep waits, as while a large folder opens, or reads on.
    private func holdSweep(_ viewer: ViewerWindowController, _ hold: Bool) {
        var config = viewer.pipeline.config
        config.tuning.metadataSweep = !hold
        config.tuning.sweepEnabled = !hold  // the decodes of every preview would read the metadata too
        viewer.pipeline.updateConfig(config)
    }

    /// Holds the first photo a batch trashes, or a rename is about to rename, until `open` is signalled.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let open = DispatchSemaphore(value: 0)
        var reached: Int { lock.withLock { count } }

        init(renames: Bool = false) {
            if renames {
                FileOperations.beforeRenaming = { [self] _, _ in pass() }
            } else {
                FileOperations.afterTrashing = { [self] _ in pass() }
            }
        }

        private func pass() {
            let first = lock.withLock { count += 1; return count == 1 }
            if first { _ = open.wait(timeout: .now() + 20) }
        }
    }

    /// No file operation runs, and the names after the last rename are listed.
    private func idle(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && FileActions.renamesInFlight.isEmpty }, "still busy", line: line)
    }

    // MARK: Answers

    /// What the action's toast says, nothing for an action without one; the end of the folder is an answer, not an error.
    func testAnActionAnswersWithItsToast() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        viewer.open([urls[0]])
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertEqual(run(viewer, "nav.last"), .text(""))
        XCTAssertEqual(run(viewer, "nav.next"), .text("Last image"))
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg"])
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Move to Trash"))
        XCTAssertEqual(names(viewer), ["img00.jpg", "img01.jpg", "img02.jpg"])
        XCTAssertEqual(run(viewer, "view.filter:none"), .text(""), "no filter to clear")
    }

    /// The answer is the batch's summary, once it has ended: not its first toast, another action's or the failure of
    /// other work meanwhile. A view action runs while it does.
    func testABatchAnswersOnceItHasEnded() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        // Older work of the user's fails while the question is up.
        let actions = try fileActions(viewer)
        viewer.confirm = { _, _, _ in
            actions.onLateResult?(.failed("Cannot copy old.jpg"))
            return true
        }
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o555])
        let gate = Gate()
        let batch = send(viewer, "batch.picks:file.trash")
        XCTAssertTrue(spin(20) { gate.reached == 1 }, "the first photo was not trashed")
        XCTAssertNil(batch.value, "answered while it runs")
        // The user's own copy, right after the command began its work.
        viewer.perform(.copy(locked.path))
        XCTAssertTrue(spin(10) { self.toastText(viewer)?.hasPrefix("Cannot copy") == true }, toastText(viewer) ?? "-")
        XCTAssertNil(batch.value)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img03.jpg")
        guard case .failed("Still moving the picks to the Trash: wait for it to finish")? = run(viewer, "app.undo") else {
            return XCTFail("an undo during the batch")
        }
        gate.open.signal()
        XCTAssertEqual(wait(batch), .text("Moved 5 picks to the Trash · ⌘Z"))
        XCTAssertEqual(listing(trash), [1, 2, 4, 6, 7].map { urls[$0].lastPathComponent })
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Move 5 photos to the Trash"))
        XCTAssertEqual(names(wait(list(viewer))), names(viewer), "listed again first")
        XCTAssertEqual(viewer.pipeline.files.count, 8)
    }

    /// Marks for every pick, or every photo of a filter (#115), ask nothing and name no folder: another app sets them, and hears
    /// how many got them once the last one has; the command after it goes by the new marks. An error says what did not happen.
    func testABatchOfMarksAnswersWithItsSummary() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        viewer.confirm = { _, _, _ in XCTFail("it asks"); return false }
        XCTAssertEqual(run(viewer, "batch.picks:meta.rate:3"), .text("★★★ on 5 picks · ⌘Z"))
        XCTAssertEqual(names(run(viewer, picks: "rating:3")), [1, 2, 4, 6, 7].map { urls[$0].lastPathComponent })
        XCTAssertEqual(run(viewer, "batch.picks:meta.rate:3"), .text("5 picks had ★★★ already"))
        XCTAssertEqual(run(viewer, "batch.filtered:meta.label:blue"), .failed("No filter on: View › Filter chooses one"))
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        XCTAssertEqual(run(viewer, "batch.filtered:meta.flag:reject"), .text("Reject on 2 photos · ⌘Z"))
        XCTAssertEqual(names(run(viewer, picks: "picks")), [1, 4, 7].map { urls[$0].lastPathComponent })
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Tags of 2 photos"))
        XCTAssertEqual(names(run(viewer, picks: "picks"))?.count, 5)
        chmod(urls[4].path, 0o444)
        if getuid() != 0 {
            XCTAssertEqual(run(viewer, "batch.picks:meta.rate:0"),
                           .failed("Rating cleared on 4 of 5 picks · 1 failed: Cannot tag img04.jpg: Permission denied · ⌘Z"))
        }
        chmod(urls[4].path, 0o644)
        XCTAssertEqual(run(viewer, "batch.picks:meta.flag:none"), .text("Flag cleared on 5 picks · ⌘Z"))
        XCTAssertEqual(run(viewer, "batch.picks:meta.flag:none"), .failed("No picks: P picks the photo on screen"))
    }

    /// Work that fails after the action's toast makes the answer an error: a copy into a folder it may not write, an
    /// app that cannot open the photo.
    func testAFailureThatComesLateIsAnError() throws {
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        let app = root.appendingPathComponent("Viewer.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let viewer = try makeViewer(toml: slots + "locked = \"\(locked.path)\"\n[apps]\nviewer = \"\(app.path)\"\n")
        let urls = writeSequence(2)
        openAndWait(viewer, [urls[0]])
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o555])
        guard case .failed(let text)? = run(viewer, "file.copy:locked") else { return XCTFail("a copy that failed") }
        XCTAssertTrue(text.hasPrefix("Cannot copy img00.jpg"), text)
        XCTAssertEqual(run(viewer, "file.copy:out"), .text("Copied to out · ⌘Z"))
        XCTAssertEqual(listing(out), ["img00.jpg"], "answered once it is there")

        XCTAssertEqual(run(viewer, "file.open_with:viewer"), .text("Opening in Viewer"))
        try fileActions(viewer).openFiles = { _, _, completion in
            DispatchQueue.global().async { completion(CocoaError(.fileNoSuchFile)) }
        }
        guard case .failed(let refusal)? = run(viewer, "file.open_with:viewer") else { return XCTFail("an open that failed") }
        XCTAssertTrue(refusal.hasPrefix("Cannot open in Viewer: "), refusal)
    }

    /// What an action refuses is an error with the reason, and nothing happens.
    func testARefusalIsAnError() throws {
        let viewer = try makeViewer(toml: "[view]\nface_zoom = false\n[apps]\ngone = \"/nowhere/Gone.app\"\n" + slots)
        let urls = writeSequence(2)
        viewer.open([urls[0]])
        for (id, text) in [
            ("batch.picks:file.trash", "No picks: P picks the photo on screen"),
            ("batch.filtered:file.trash", "No filter on: View › Filter chooses one"),
            ("file.copy_picks:out", "No picks to copy yet: P picks the photo on screen"),
            ("file.copy_filtered:out", "No filter on: View › Filter chooses one"),
            ("file.trash_rejects", "No rejects: X rejects the photo on screen"),
            ("file.share_picks", "No picks: P picks the photo on screen"),
            ("view.picks_only", "No picks yet: P picks the photo on screen"),
            ("view.filter:label:red", "No photos match Red"),
            ("file.move_rejects:out", "No rejects: X rejects the photo on screen"),
            ("file.open_with:gone", "App not found: /nowhere/Gone.app"),
            ("app.undo", "Nothing to undo"),
            ("app.redo", "Nothing to redo"),
            ("view.raw", "Not a RAW file"),
            ("view.play_pause", "Not an animation"),
            ("zoom.face", "Face zoom is off ([view] face_zoom)"),
            ("view.sync_clock", "No capture time in this photo"),
        ] {
            XCTAssertEqual(run(viewer, id), .failed(text), id)
            XCTAssertEqual(toastText(viewer), text, "the window says it too")
        }
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg"])
        XCTAssertEqual(run(viewer, "nav.next"), .text(""), "the next command starts afresh")
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
        XCTAssertEqual(run(viewer, "view.compare:2"), .failed("Compare: needs two photos or more"))
        XCTAssertEqual(run(viewer, "view.slideshow"), .failed("Slideshow: only one photo"))
    }

    /// Without Finder tags there are no picks, filters or ratings: errors.
    func testWithoutTagsMarksAndFiltersAreErrors() throws {
        let viewer = try makeViewer(toml: "[rating]\nstorage = \"none\"\n")
        viewer.open([writeSequence(2)[0]])
        XCTAssertEqual(run(viewer, "meta.rate:5"), .failed("Ratings are off ([rating] storage = \"none\")"))
        XCTAssertEqual(run(viewer, "view.filter:rating:3"), .failed("Filters are off ([rating] storage = \"none\")"))
        XCTAssertEqual(run(viewer, "batch.picks:file.trash"),
                       .failed("Picks and filters are off ([rating] storage = \"none\")"))
        XCTAssertEqual(wait(list(viewer, "picks")), .failed("Picks and filters are off ([rating] storage = \"none\")"))
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg"])
    }

    /// A batch stopped with Esc (a command's too) is an error that says how far it came.
    func testAStoppedBatchIsAnError() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.confirm = { _, _, _ in true }
        let gate = Gate()
        let batch = send(viewer, "batch.picks:file.trash")
        XCTAssertTrue(spin(20) { gate.reached == 1 }, "the first photo was not trashed")
        XCTAssertEqual(run(viewer, "app.escape"), .text("Stopping…"))
        gate.open.signal()
        XCTAssertEqual(wait(batch), .failed("Moved 1 of 5 picks to the Trash · stopped: 4 left as they are · ⌘Z"))
        XCTAssertEqual(listing(trash).count, 1)
    }

    /// The user said no, or closed the picker: neither an error nor an answer, whatever toast showed meanwhile.
    func testADismissedQuestionIsCancelled() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "meta.flag:reject"), .text("Reject"))
        viewer.confirm = { [weak viewer] _, _, _ in
            viewer?.toast("Peekaboo 2 is ready")
            return false
        }
        for id in ["file.delete", "file.move:ask", "file.copy:ask", "file.copy_picks:ask", "file.trash_rejects",
                   "file.move_rejects:ask", "batch.picks:file.trash", "batch.picks:file.move:ask", "batch.picks:file.copy:ask"] {
            XCTAssertEqual(run(viewer, id), .cancelled, id)
        }
        XCTAssertEqual(listing(folder).count, 8)
    }

    /// A zoom that waits for the faces or the AF point is answered once it is there, or with why it is not: not before,
    /// with `Looking for faces…`, and the next command comes after it.
    func testAZoomThatWaitsAnswersOnceItLands() throws {
        let viewer = try makeViewer()
        let area = CGRect(x: 0.4, y: 0.4, width: 0.05, height: 0.05)
        viewer.detectFaces = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return [area]
        }
        viewer.readAFPoint = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return area
        }
        openAndWait(viewer, [writeSequence(3, width: 3000, height: 2000)[0]])
        for (id, toast) in [("zoom.face", "Face"), ("zoom.af_point", "AF point")] {
            var zoomed: [Bool] = []
            viewer.run(id) {
                XCTAssertEqual($0, .text(toast))
                zoomed.append(self.renderer(viewer).isZoomedBeyondFit)
            }
            viewer.run("nav.next") { _ in zoomed.append(viewer.pipeline.index == 1) }
            XCTAssertTrue(spin(10) { zoomed.count == 2 }, id)
            XCTAssertEqual(zoomed, [true, true], "\(id): on the photo it was sent for, then the next")
            XCTAssertEqual(run(viewer, "nav.first"), .text(""))
            XCTAssertEqual(run(viewer, "zoom.fit"), .text(""))
        }
    }

    /// The same for a photo with neither.
    func testAZoomThatFindsNothingIsAnError() throws {
        let viewer = try makeViewer()
        viewer.detectFaces = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return []
        }
        viewer.readAFPoint = { _ in nil }
        openAndWait(viewer, [writeSequence(1, width: 3000, height: 2000)[0]])
        XCTAssertEqual(run(viewer, "zoom.face"), .failed("No faces found"))
        XCTAssertEqual(run(viewer, "zoom.af_point"), .failed("No AF point recorded"))
    }

    /// A zoom the user's next key drops, or whose file never answers, did not happen: an error, never no answer.
    func testAZoomThatNeverLandsIsAnError() throws {
        let viewer = try makeViewer()
        let read = DispatchSemaphore(value: 0), reads = Locked(0)
        viewer.readAFPoint = { _ in
            reads.mutate { $0 += 1 }
            _ = read.wait(timeout: .now() + 20)
            return CGRect(x: 0.4, y: 0.4, width: 0.05, height: 0.05)
        }
        defer { for _ in 0..<3 { read.signal() } }
        openAndWait(viewer, [writeSequence(3, width: 3000, height: 2000)[0]])
        let dropped = send(viewer, "zoom.af_point")
        XCTAssertTrue(spin(10) { reads.value == 1 })
        XCTAssertNil(dropped.value)
        viewer.perform(.next)
        XCTAssertEqual(wait(dropped), .failed("Another action came first: nothing done"))
        XCTAssertFalse(renderer(viewer).isZoomedBeyondFit)
        XCTAssertTrue(spin(10) { viewer.shownTierForTests != nil && viewer.displayedFile?.name == "img01.jpg" })
        viewer.commandPatience = 0.3
        XCTAssertEqual(run(viewer, "zoom.af_point"), .failed("Still reading the photo: try again in a moment"))
        XCTAssertEqual(run(viewer, "nav.next"), .text(""), "nothing waits for it any more")
    }

    /// Only the photo's preview decodes: there is nothing sharp to look for faces in, and the key and the command say so once
    /// the decode has failed.
    func testAFaceZoomWithoutASharpTierIsAnError() throws {
        let decoder = HeldDecoder("img00.jpg", previewOnly: true)
        defer { decoder.open() }
        let viewer = try makeViewer(decoder: decoder)
        viewer.open([writeSequence(1, width: 3000, height: 2000)[0]])
        let zoom = send(viewer, "zoom.face")
        XCTAssertTrue(spin(5) { self.toastText(viewer) == "Looking for faces…" }, "the preview shows, the sharp tier decodes")
        XCTAssertNil(zoom.value)
        decoder.open()
        XCTAssertEqual(wait(zoom), .failed("No faces found"))
        XCTAssertEqual(toastText(viewer), "No faces found")
    }

    /// A photo that cannot be opened has no pixels to zoom, turn or develop: an error with the reason, as the window says
    /// it. Its file can still be moved.
    func testAPhotoThatCannotBeOpenedIsAnError() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        try Data("nothing".utf8).write(to: urls[0])
        viewer.open([urls[0]])
        XCTAssertTrue(spin(10) { self.hudMessage(viewer) != nil })
        for id in ["zoom.actual", "zoom.in", "zoom.set:2", "zoom.face", "zoom.af_point", "pan.left", "view.rotate_cw", "view.raw",
                   "view.play_pause"] {
            guard case .failed(let why)? = run(viewer, id) else { XCTFail("\(id) did nothing"); continue }
            XCTAssertTrue(why.hasPrefix("Cannot open “img00.jpg”: "), "\(id): \(why)")
        }
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
    }

    // MARK: What does not run

    /// Numbers far past the set or the zoom go to its end, as a key's would.
    func testNumbersPastEveryEnd() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(3)[1]])
        XCTAssertEqual(run(viewer, "nav.jump:\(Int.max)"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertEqual(run(viewer, "nav.jump:\(Int.max)"), .text("Last image"))
        XCTAssertEqual(run(viewer, "nav.jump:\(Int.min)"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        XCTAssertEqual(run(viewer, "nav.jump:\(Int.min)"), .text("First image"))
        for zoom in ["1e-310", "5e-324", "1e308", "1"] {
            XCTAssertEqual(run(viewer, "zoom.set:\(zoom)"), .text(""), zoom)
            spin(0.05)  // it draws
        }
        XCTAssertEqual(KeyLabels.title(.jump(.min)), "Back 9223372036854775808")
    }

    /// A text longer than any id or filter is refused unread, and not sent back.
    func testATextOfAnyLengthIsAnswered() throws {
        let viewer = try makeViewer()
        viewer.open([writeSequence(1)[0]])
        let path = "exec:" + String(repeating: "a", count: ViewerWindowController.longestCommand - 5)
        XCTAssertEqual(run(viewer, path), .failed("exec: does not run for another app: run the command yourself"))
        XCTAssertEqual(run(viewer, path + "a"), .failed("Unknown action: longer than 4096 bytes"))
        XCTAssertEqual(run(viewer, String(repeating: "batch.picks:", count: 200_000)), .failed("Unknown action: longer than 4096 bytes"))
        XCTAssertEqual(wait(list(viewer, String(repeating: "picks,", count: 200_000))), .failed("Unknown filter: longer than 4096 bytes"))
    }

    func testAnUnknownActionSuggestsOne() throws {
        let viewer = try makeViewer()
        viewer.open([writeSequence(1)[0]])
        XCTAssertEqual(run(viewer, "nav.nxt"), .failed("Unknown action \"nav.nxt\" (did you mean \"nav.next\"?)"))
        XCTAssertEqual(run(viewer, "meta.rate:9"), .failed("Unknown action \"meta.rate:9\" (check its argument)"))
        guard case .failed? = run(viewer, "") else { return XCTFail("no id") }
    }

    /// A command never runs a shell command: another app would borrow Peekaboo's access to folders.
    func testExecIsRefused() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        for id in ["exec:", "batch.picks:exec:", "batch.filtered:exec:"] {
            XCTAssertEqual(run(viewer, id + "touch {dir}/../ran"),
                           .failed("exec: does not run for another app: run the command yourself"), id)
        }
        spin(0.3)
        XCTAssertEqual(listing(root), ["images"])
    }

    /// Nor does it print (#133): its panel is macOS's, where the Return the user types for the viewer prints.
    func testPrintIsRefused() throws {
        let viewer = try makeViewer()
        viewer.answerPrint = { _, _ in XCTFail("a print began") }
        let refused = { (id: String) in
            CommandAnswer.failed("\(id) does not run for another app: press its key, as Return prints in the panel it opens")
        }
        XCTAssertEqual(run(viewer, "file.print"), refused("file.print"), "with nothing open")
        _ = try openPicks(viewer)
        for id in ["file.print", "batch.picks:file.print", "batch.filtered:file.print"] {
            XCTAssertEqual(run(viewer, id), refused(id))
        }
        XCTAssertFalse(viewer.isRunningFileOperation)
    }

    /// Nor does it open the import window (#131), where that Return imports.
    func testImportIsRefused() throws {
        let viewer = try makeViewer()
        viewer.onImport = { XCTFail("the window opened") }
        XCTAssertEqual(run(viewer, "app.import"),
                       .failed("app.import does not run for another app: press its key, as Return imports in the window it opens"))
    }

    /// Nor does an export without a recipe (#127), whose sheet Return would answer: the error says how one runs.
    func testAnExportThatAsksIsRefused() throws {
        let viewer = try makeViewer(toml: slots)
        _ = try openPicks(viewer)
        viewer.answerExport = { _ in
            XCTFail("asked")
            return nil
        }
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        for id in ["file.export", "batch.picks:file.export", "batch.filtered:file.export"] {
            XCTAssertEqual(run(viewer, id), .failed("\(id) does not run for another app, as it asks in a sheet: say what to make and a slot "
                                                    + "to put it in, as in \(id):size=2048 to=web"))
        }
        XCTAssertFalse(viewer.isRunningFileOperation)
    }

    private static let folderActions = ["file.move:", "file.copy:", "file.copy_picks:", "file.copy_filtered:", "file.move_rejects:",
                                        "batch.picks:file.move:", "batch.picks:file.copy:", "batch.filtered:file.move:",
                                        "batch.filtered:file.copy:", "file.export:to="]
    private static let appActions = ["file.open_with:", "batch.picks:file.open_with:", "batch.filtered:file.open_with:"]

    /// Each of `ids` with `name` is refused.
    private func assertRefused(_ viewer: ViewerWindowController, _ ids: [String], _ name: String, _ table: String,
                               line: UInt = #line) {
        for id in ids {
            XCTAssertEqual(run(viewer, id + name),
                           .failed("\(id)\(name) does not run for another app: name \(table) in config.toml"), line: line)
        }
    }

    /// Nor a move or a copy to a folder that is not under [slots], in any form, whether its name is a path or nothing: the
    /// other app would find photos there that only Peekaboo may read. A slot, even one named like a path, and `ask` are the
    /// user's choice, and a key takes a path and `last`.
    func testOnlyAFolderOfTheConfigIsTaken() throws {
        let odd = root.appendingPathComponent("odd", isDirectory: true), other = root.appendingPathComponent("other")
        let viewer = try makeViewer(toml: slots + "\"./odd\" = \"\(odd.path)\"\nlast = \"\(out.path)\"\n")
        let table = "a folder by its full path under [slots]"
        // With nothing open first: no folder outside the test's gets a photo, whatever happens.
        for name in ["~/other", "~", "../other", "a/b", ".", "nowhere", "3", "Out", "last"] {
            assertRefused(viewer, Self.folderActions, name, table)
        }
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "meta.flag:reject"), .text("Reject"))
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        for name in [other.path, ".", "nowhere"] { assertRefused(viewer, Self.folderActions, name, table) }
        spin(0.3)
        XCTAssertEqual(listing(root), ["config.toml", "images"])
        XCTAssertEqual(listing(folder).count, 8)

        XCTAssertEqual(run(viewer, "file.copy:out"), .text("Copied to out · ⌘Z"))
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        assertRefused(viewer, Self.folderActions, "last", table)
        XCTAssertEqual(run(viewer, "file.copy:out"), .text("Copied to out · ⌘Z"))
        XCTAssertEqual(listing(out), ["img00.jpg", "img02.jpg"])
        XCTAssertEqual(run(viewer, "batch.picks:file.copy:./odd"), .text("Copied 5 picks to odd · ⌘Z"))
        XCTAssertEqual(listing(odd).count, 5)
        XCTAssertEqual(run(viewer, "file.copy:ask"), .cancelled)
        viewer.perform(.copy(other.path))
        XCTAssertTrue(spin(10) { self.listing(other).count == 1 }, "a key takes a path")
        viewer.perform(.copy("last"))
        XCTAssertTrue(spin(10) { self.listing(other).count == 2 }, "and the last folder")
    }

    /// An export to a slot (#127) is answered once the file is there, with its name; one to the folder next to the photo, where a
    /// key puts it, is refused.
    func testAnExportGoesToASlot() throws {
        let viewer = try makeViewer(toml: slots)
        let urls = writeSequence(2)
        XCTAssertEqual(run(viewer, "file.export:to=out"), .failed("No image is open"))
        openAndWait(viewer, [urls[0]])
        guard case .text(let text)? = run(viewer, "file.export:size=300 to=out") else { return XCTFail("not exported") }
        XCTAssertTrue(text.hasPrefix("Exported img00.jpg to out · ") && text.hasSuffix(" KB · ⌘Z"), text)
        XCTAssertEqual(listing(out), ["img00.jpg"])
        XCTAssertEqual(run(viewer, "file.export:size=300 to=out"), .failed("img00.jpg is in out already"))
        XCTAssertEqual(run(viewer, "file.export:size=300"), .failed("file.export:size=300 does not run for another app: "
                                                                   + "name a folder by its full path under [slots] in config.toml"))
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Export img00.jpg"))
        XCTAssertEqual(listing(out), [])
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg"])
    }

    /// Every pick, or every photo of the filter: answered once the last one is there, with the summary; one that failed or was not
    /// reached makes it an error. Only a slot with a full path takes them, as for one photo.
    func testABatchOfExportsAnswersWithItsSummary() throws {
        let viewer = try makeViewer(toml: slots)
        let urls = try openPicks(viewer)
        func said(_ id: String) -> CommandAnswer? {
            let text = { (text: String) in
                text.replacingOccurrences(of: "· [0-9.,]+ (bytes|KB|MB)", with: "· N KB", options: .regularExpression)
            }
            return switch run(viewer, id) {
            case .text(let answer)?: .text(text(answer))
            case .failed(let answer)?: .failed(text(answer))
            case let other: other
            }
        }
        XCTAssertEqual(said("batch.picks:file.export:size=150 to=out"), .text("Exported 5 picks to out · N KB · ⌘Z"))
        XCTAssertEqual(listing(out).count, 5)
        XCTAssertEqual(said("batch.picks:file.export:size=150 to=out"), .text("All 5 picks are already in out"))
        XCTAssertEqual(said("app.undo"), .text("Undo: Export 5 photos to out"))
        XCTAssertEqual(said("batch.filtered:file.export:size=150 to=out"), .failed("No filter on: View › Filter chooses one"))
        XCTAssertEqual(said("view.filter:label:red"), .text("Filter: Red · 2"))
        try Data("no photo".utf8).write(to: urls[6])
        XCTAssertEqual(said("batch.filtered:file.export:size=150 to=out"),
                       .failed("Exported 1 of 2 photos to out · N KB · 1 failed: Cannot export img06.jpg: Unsupported format · ⌘Z"))
        for target in ["", " to=./Web", " to=\(root.path)", " to=last"] {
            let id = "batch.picks:file.export:size=150" + target
            XCTAssertEqual(run(viewer, id), .failed("\(id) does not run for another app: name a folder by its full path under [slots] "
                                                    + "in config.toml"))
        }
        XCTAssertEqual(listing(out), ["img02.jpg"])
    }

    /// Nor a slot with a relative path, in any form: its folder is next to a photo, on the path the other app opened that by.
    /// Through a link in a folder of its own, `../Selects` is in that folder; with a photo of its own on screen, the copies
    /// of all photos go next to that one.
    func testAFolderNextToAPhotoIsNotTaken() throws {
        let viewer = try makeViewer(toml: slots + "up = \"../Selects\"\nsel = \" ./sel\"\n")
        let all = root.appendingPathComponent("all", isDirectory: true)
        let own = all.appendingPathComponent("own", isDirectory: true)
        let shoot = all.appendingPathComponent("shoot", isDirectory: true)
        for url in writeSequence(3, in: shoot) {
            let picked = FileOperations.flag("pick", in: FileOperations.tags(of: url))
            try FileOperations.write(FileOperations.label("red", in: picked, labelNames: NSWorkspace.shared.fileLabels), to: url)
            guard FileOperations.isPicked(url) else { throw XCTSkip("volume does not store Finder tags") }
        }
        let hidden = own.appendingPathComponent(".own.jpg"), link = own.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try Data(contentsOf: shoot.appendingPathComponent("img00.jpg")).write(to: hidden)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: shoot)
        // The link, then a tree that does not list the photo of its own on screen.
        for opened in [[link], [all, hidden]] {
            for url in opened {
                viewer.open([url])
                XCTAssertEqual(names(wait(list(viewer, "label:red"))), ["img00.jpg", "img01.jpg", "img02.jpg"])
            }
            XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 3"))
            for slot in ["up", "sel"] {
                assertRefused(viewer, Self.folderActions, slot, "a folder by its full path under [slots]")
            }
            spin(0.3)
            XCTAssertEqual([listing(all), listing(own), listing(shoot)],
                           [["own", "shoot"], ["link"], ["img00.jpg", "img01.jpg", "img02.jpg"]])
        }
        XCTAssertEqual(run(viewer, "batch.picks:file.copy:out"), .text("Copied 3 picks to out · ⌘Z"))
        viewer.perform(.copy("up"))
        XCTAssertTrue(spin(10) { self.listing(all) == ["Selects", "own", "shoot"] }, "a key takes it")
    }

    /// Nor an app that is not under [apps], installed or not: one the user allowed could name itself and be handed the photos.
    /// A key takes any.
    func testOnlyAnAppOfTheConfigIsTaken() throws {
        let app = root.appendingPathComponent("Viewer.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let viewer = try makeViewer(toml: "[apps]\nviewer = \"\(app.path)\"\n\"./odd\" = \"\(app.path)\"\n")
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        var opened: [String] = []
        viewer.openedInApp = { urls, app in opened.append("\(urls.count) in \(app.lastPathComponent)") }
        for name in [app.path, "~/Viewer.app", "./Viewer.app", "Viewer.app", "Viewer", "com.example.viewer", "Preview",
                     "com.apple.Preview"] {
            assertRefused(viewer, Self.appActions, name, "an app under [apps]")
        }
        XCTAssertEqual(opened, [])
        XCTAssertEqual(run(viewer, "file.open_with:viewer"), .text("Opening in Viewer"))
        XCTAssertEqual(run(viewer, "batch.picks:file.open_with:./odd"), .text("Opening 5 picks in Viewer"))
        XCTAssertEqual(run(viewer, "batch.filtered:file.open_with:viewer"), .text("Opening 2 photos in Viewer"))
        viewer.perform(.openWith(app.path))
        XCTAssertEqual(opened, ["1 in Viewer.app", "5 in Viewer.app", "2 in Viewer.app", "1 in Viewer.app"])
    }

    /// The names are the config's as the command runs: one taken out while it waited is no name any more, but a path.
    func testANameTakenOutOfTheConfigIsRefused() throws {
        let viewer = try makeViewer(toml: "[slots]\n\"./odd\" = \"\(out.path)\"\n")
        _ = try openPicks(viewer)
        XCTAssertEqual(names(wait(list(viewer)))?.count, 8)
        let copy = send(viewer, "file.copy:./odd")
        try Data().write(to: root.appendingPathComponent("config.toml"))
        viewer.perform(.reloadConfig)
        XCTAssertEqual(wait(copy), .failed("file.copy:./odd does not run for another app: "
                                         + "name a folder by its full path under [slots] in config.toml"))
        spin(0.3)
        XCTAssertEqual(listing(root), ["config.toml", "images"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("odd").path))
    }

    /// `app.config_file` opens the file as `file.open_with` opens a photo, so that no test opens the user's editor.
    func testTheConfigFileOpensInAnApp() throws {
        let viewer = try makeViewer(toml: "")
        var opened: [String] = []
        viewer.openedInApp = { urls, _ in opened += urls.map(\.lastPathComponent) }
        guard case .text(let text)? = run(viewer, "app.config_file") else { return XCTFail("not opened") }
        XCTAssertTrue(text.hasPrefix("Opened ") && text.hasSuffix("/config.toml"), text)
        XCTAssertEqual(opened, ["config.toml"])
        try fileActions(viewer).openFiles = { _, _, completion in completion(CocoaError(.fileNoSuchFile)) }
        guard case .failed(let refusal)? = run(viewer, "app.config") else { return XCTFail("an open that failed") }
        XCTAssertTrue(refusal.hasPrefix("Cannot open in "), refusal)
    }

    /// Without a photo on screen, a photo's action is an error; a closed window keeps its photo, and nothing happens to it.
    func testNothingOpenOrAClosedWindowIsAnError() throws {
        let viewer = try makeViewer()
        let nothing = CommandAnswer.failed("No image is open")
        for id in ["nav.next", "file.trash", "meta.rate:5", "batch.picks:file.trash", "view.filter:none", "view.fullscreen"] {
            XCTAssertEqual(run(viewer, id), nothing, id)
        }
        XCTAssertEqual(wait(list(viewer)), nothing)
        let urls = writeSequence(2)
        openAndWait(viewer, [urls[0]])
        viewer.window?.close()
        for id in ["nav.next", "file.trash", "meta.rate:5", "view.filter:none", "app.close"] {
            XCTAssertEqual(run(viewer, id), nothing, id)
        }
        XCTAssertEqual(wait(list(viewer)), nothing)
        XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg"])
        var asked = 0
        viewer.onOpenSettings = { asked += 1 }
        XCTAssertEqual(run(viewer, "app.config"), .text(""), "the app's own actions run")
        XCTAssertEqual(asked, 1)
    }

    /// With no photo to read, what needs the capture times or the ratings in the files does not wait for them.
    func testNothingToReadIsAnsweredAtOnce() throws {
        for toml in ["[general]\nsort = \"captured\"\n", "[rating]\nxmp = true\n"] {
            let viewer = try makeViewer(toml: toml)
            viewer.confirm = { _, _, _ in true }
            func check(_ answer: CommandAnswer, _ story: String) {
                XCTAssertEqual(wait(list(viewer)), answer, "\(story), \(toml)")
                for id in ["view.filter:rating:4", "nav.next_burst"] { XCTAssertEqual(run(viewer, id), answer, "\(story), \(id)") }
            }
            let nothing = CommandAnswer.failed("No image is open")
            check(nothing, "nothing opened")
            let gone = root.appendingPathComponent("gone", isDirectory: true)
            viewer.open([gone])
            check(.failed("Peekaboo cannot read “gone”\nNo such file or directory"), "a missing folder")
            // The only photo leaves before the first look at the metadata.
            let one = root.appendingPathComponent("one-\(toml.count)", isDirectory: true)
            viewer.open([writeSequence(1, in: one)[0]])
            XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
            check(nothing, "its only photo in the Trash")
            viewer.window?.close()
        }
    }

    /// A folder Peekaboo may not list says why, as the window does.
    func testARefusedFolderSaysWhy() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == nil else {
            throw XCTSkip("the folder lists whatever its permissions say")
        }
        viewer.open([folder])
        XCTAssertTrue(spin(10) { self.hudMessage(viewer) != nil })
        let message = try XCTUnwrap(hudMessage(viewer))
        guard case .failed(let refusal)? = wait(list(viewer)) else { return XCTFail("a refused folder") }
        XCTAssertTrue(message.contains(refusal), "\(refusal) is not in \(message)")
        XCTAssertNotEqual(refusal, "No image is open")
        XCTAssertEqual(run(viewer, "file.trash"), .failed(refusal))
        // One of its photos opened alone: it is all there is to browse, and not a list of the folder.
        viewer.open([urls[0]])
        guard case .failed? = wait(list(viewer)) else { return XCTFail("a list of a refused folder") }
        guard case .failed? = run(viewer, "nav.next") else { return XCTFail("no next photo is known") }
    }

    // MARK: Lists

    /// The photos browsed, or those the criteria keep, in the folder's order, whatever filter is on; a shuffled show, which
    /// holds the set in another order, stops, a plain one goes on.
    func testAListHasTheFilteredFilesInOrder() throws {
        let viewer = try makeViewer(toml: "[slideshow]\nshuffle = true\n")
        let urls = try openPicks(viewer)
        let all = urls.map(\.lastPathComponent)
        XCTAssertEqual(names(wait(list(viewer))), all)
        XCTAssertEqual(names(wait(list(viewer, "picks"))), [1, 2, 4, 6, 7].map { all[$0] })
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        XCTAssertEqual(names(wait(list(viewer))), all, "whatever filter is on")
        XCTAssertEqual(names(wait(list(viewer, "picks, label:red"))), [all[2], all[6]])
        XCTAssertEqual(wait(list(viewer, "rejects")), .files([]))
        XCTAssertEqual(run(viewer, "view.filter:none"), .text("All photos: 8"))
        viewer.perform(.slideshow)
        XCTAssertTrue(viewer.isSlideshowPlaying)
        XCTAssertNotEqual(names(viewer), all, "8! orders")
        XCTAssertEqual(names(wait(list(viewer))), all)
        XCTAssertFalse(viewer.isSlideshowPlaying)
        let show = send(viewer, "view.slideshow"), after = list(viewer)
        guard case .text? = wait(show) else { return XCTFail("no slideshow") }
        XCTAssertEqual(names(wait(after)), all, "a show that began before its turn")
        for criteria in ["", "pick", "picks,rejects", "rating:9"] {
            guard case .failed(let text)? = wait(list(viewer, criteria)) else { return XCTFail(criteria) }
            XCTAssertTrue(text.hasPrefix("Unknown filter \"\(criteria)\": use picks, unflagged,"), text)
        }
    }

    /// A part of what was opened is no list of it: a folder that does not list, whatever the reason, or a tree past its
    /// bounds.
    func testAPartOfTheFoldersIsNoList() throws {
        let viewer = try makeViewer()
        let a = root.appendingPathComponent("a", isDirectory: true), b = root.appendingPathComponent("b", isDirectory: true)
        writeSequence(2, in: a, prefix: "a")
        writeSequence(2, in: b, prefix: "b")
        XCTAssertEqual(chmod(b.path, 0o311), 0)
        defer { _ = chmod(b.path, 0o755) }
        guard (try? FileManager.default.contentsOfDirectory(atPath: b.path)) == nil else {
            throw XCTSkip("the folder lists whatever its permissions say")
        }
        viewer.open([a, b])
        XCTAssertEqual(wait(list(viewer)),
                       .failed(try XCTUnwrap(ViewerWindowController.accessDeniedToast(POSIXError(.EACCES), folder: b))))
        guard case .failed? = wait(list(viewer, "rejects")) else { return XCTFail("a filtered part") }
        XCTAssertEqual(run(viewer, "nav.next"), .text(""), "the others are browsed")
        XCTAssertEqual(chmod(b.path, 0o755), 0)
        viewer.open([a, b])
        XCTAssertEqual(names(wait(list(viewer))), ["a00.jpg", "a01.jpg", "b00.jpg", "b01.jpg"])

        // One that is not there (a card, a share) beside one that is refused, until both list; the window says the same.
        let gone = root.appendingPathComponent("gone", isDirectory: true)
        let missing = "Peekaboo cannot read “gone”\nNo such file or directory"
        XCTAssertEqual(chmod(b.path, 0o311), 0)
        viewer.open([b, a, gone])
        guard case .failed(let first)? = wait(list(viewer)) else { return XCTFail("a part of three") }
        XCTAssertTrue(first.hasPrefix("Peekaboo cannot read “b”\nIts permissions"), first)
        XCTAssertEqual(chmod(b.path, 0o755), 0)
        let becomesKey = Notification(name: NSWindow.didBecomeKeyNotification, object: viewer.window)
        viewer.windowDidBecomeKey(becomesKey)
        XCTAssertEqual(wait(list(viewer)), .failed(missing))
        writeSequence(1, in: gone, prefix: "g")
        viewer.windowDidBecomeKey(becomesKey)
        XCTAssertEqual(names(wait(list(viewer))), ["b00.jpg", "b01.jpg", "a00.jpg", "a01.jpg", "g00.jpg"])
        let loop = root.appendingPathComponent("loop", isDirectory: true)
        XCTAssertEqual(symlink(loop.path, loop.path), 0)
        viewer.open([a, loop])
        let endless = "Peekaboo cannot read “loop”\nToo many levels of symbolic links"
        XCTAssertEqual(wait(list(viewer)), .failed(endless))
        XCTAssertEqual(toastText(viewer), endless)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""), "the others are browsed")
        // A photo opened alone, whose folder does not list: it is not all there is.
        viewer.open([a])  // no set any more, which the photo would be shown in
        XCTAssertEqual(names(wait(list(viewer))), ["a00.jpg", "a01.jpg"])
        viewer.open([loop.appendingPathComponent("x.jpg")])
        XCTAssertEqual(wait(list(viewer)), .failed(endless))

        let tree = root.appendingPathComponent("tree", isDirectory: true)
        writeSequence(1, in: tree)
        for name in ["A", "B"] { writeSequence(2, in: tree.appendingPathComponent(name)) }
        viewer.treeBounds = (images: 3, folders: 100)
        viewer.open([tree])
        guard case .failed(let text)? = wait(list(viewer)) else { return XCTFail("a part of a tree") }
        XCTAssertTrue(viewer.treeStats.capped)
        XCTAssertTrue(text.hasPrefix("“tree” holds more than Peekaboo lists at once: "), text)
        viewer.treeBounds = (images: 100, folders: 100)
        viewer.open([tree])
        XCTAssertEqual(names(wait(list(viewer)))?.count, 5)
    }

    /// An answer macOS would drop (past 25 MB of it) says how many photos fit instead.
    func testAListTooLongForOneAnswerSaysSo() throws {
        func files(_ count: Int, _ folder: String) -> [URL] { (0..<count).map { URL(fileURLWithPath: "\(folder)/a\($0).jpg") } }
        let folder = "/Volumes/Photos/" + String(repeating: "x", count: 80)
        XCTAssertNil(ViewerCommand.tooMany([]))
        XCTAssertNil(ViewerCommand.tooMany(files(25_000, folder)))
        XCTAssertEqual(ViewerCommand.tooMany(files(40_000, folder))?.hasPrefix("40000 photos are too many for one answer (about 2"), true)
        // The path counts, and a letter of another script more in the URL: 15,476 of these were the most macOS sent.
        XCTAssertNotNil(ViewerCommand.tooMany(files(15_400, "/Volumes/Photos/" + String(repeating: "\u{AC00}", count: 80))))

        // As the command that a script waits for is answered.
        let previous = NSApp.delegate
        defer { NSApp.delegate = previous }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        NSApp.delegate = delegate
        delegate.application(NSApp, open: [writeSequence(1)[0]])
        let command = LongListCommand(commandDescription: try commandDescription("list photos", "PeekabooListPhotos", "List"))
        command.files = files(40_000, folder)
        _ = command.performDefaultImplementation()
        XCTAssertTrue(spin(10) { command.scriptErrorNumber != 0 }, "answered with files that never arrive")
        XCTAssertEqual(command.scriptErrorString, ViewerCommand.tooMany(command.files))
    }

    /// A list of `files`, whatever is open.
    private final class LongListCommand: ViewerCommand {
        var files: [URL] = []
        override func run(in viewer: ViewerWindowController, done: @escaping (CommandAnswer) -> Void) { done(.files(files)) }
    }

    // MARK: Waiting

    /// Ratings the camera put in the photos (`[rating] xmp`) count once the metadata sweep has read every photo: a list or a
    /// filter by them waits for it, and a batch of the filtered photos too, or is refused; none has half of them.
    func testWhatNeedsTheRatingsInThePhotosWaitsForThem() throws {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n" + slots)
        viewer.capturedRatingsOnMainThread = 0  // as many ratings are compared
        for i in 0..<12 { try writePhoto(String(format: "s%02d.jpg", i), rating: i < 10 ? 5 : 1) }
        holdSweep(viewer, true)
        viewer.open([folder])
        XCTAssertEqual(names(wait(list(viewer, "picks"))), [], "a list of the picks needs none")
        viewer.commandPatience = 0.2
        let refusal = CommandAnswer.failed("Still reading the photos' ratings and capture times: try again in a moment")
        XCTAssertEqual(wait(list(viewer, "rating:4")), refusal)
        XCTAssertEqual(run(viewer, "view.filter:rating:4"), refusal)
        XCTAssertEqual(names(viewer).count, 12, "no filter is on")

        viewer.commandPatience = 60
        let rated = list(viewer, "rating:4"), filter = send(viewer, "view.filter:rating:4")
        let copy = send(viewer, "file.copy_filtered:out")
        spin(0.3)
        XCTAssertNil(rated.value)
        holdSweep(viewer, false)
        XCTAssertEqual(names(wait(rated))?.count, 10)
        XCTAssertEqual(wait(filter), .text("Filter: ★4+ · 10"))
        XCTAssertEqual(wait(copy), .text("Copied 10 photos to out · ⌘Z"))
        XCTAssertEqual(listing(out).count, 10)
    }

    /// In capture order a list waits for the capture times, and has that order; so does a burst step, which would go to the
    /// next photo else.
    func testWhatNeedsTheCaptureTimesWaitsForThem() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        // Three bursts of two, the last by name taken first.
        for i in 0..<6 { try writePhoto("s\(i).jpg", second: 1000 - 100 * (i / 2) + i % 2) }
        let order = ["s4.jpg", "s5.jpg", "s2.jpg", "s3.jpg", "s0.jpg", "s1.jpg"]
        holdSweep(viewer, true)
        viewer.commandPatience = 0.2
        viewer.open([folder.appendingPathComponent("s4.jpg")])
        let refusal = CommandAnswer.failed("Still reading the photos' ratings and capture times: try again in a moment")
        XCTAssertEqual(wait(list(viewer)), refusal)
        XCTAssertEqual(run(viewer, "nav.next_burst"), refusal)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "s4.jpg")

        viewer.commandPatience = 60
        let all = list(viewer), step = send(viewer, "nav.next_burst")
        spin(0.3)
        XCTAssertNil(all.value)
        XCTAssertNil(step.value)
        holdSweep(viewer, false)
        XCTAssertEqual(names(wait(all)), order)
        XCTAssertEqual(wait(step), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "s2.jpg", "it is there when it is answered")
        XCTAssertEqual(run(viewer, "nav.next_burst"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "s0.jpg")
        XCTAssertEqual(run(viewer, "nav.next_burst"), .text("Last burst"))
        XCTAssertEqual(run(viewer, "nav.prev_burst"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "s2.jpg")
    }

    /// A batch that moves photos holds the rescan that puts the set in capture order: a list waits for its end.
    func testAListWaitsForABatchThatMovesPhotos() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        for i in 0..<6 {
            let url = try writePhoto("s\(i).jpg", second: 1000 - 100 * i)
            if i < 2 { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        }
        holdSweep(viewer, true)
        openAndWait(viewer, [folder.appendingPathComponent("s4.jpg")])
        viewer.confirm = { _, _, _ in true }
        let gate = Gate()
        let batch = send(viewer, "batch.picks:file.trash")
        XCTAssertTrue(spin(20) { gate.reached == 1 }, "the first photo was not trashed")
        let all = list(viewer)
        holdSweep(viewer, false)
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete })
        spin(0.2)
        XCTAssertNil(all.value)
        XCTAssertNil(batch.value)
        gate.open.signal()
        XCTAssertEqual(wait(batch), .text("Moved 2 picks to the Trash · ⌘Z"))
        XCTAssertEqual(names(wait(all)), ["s5.jpg", "s4.jpg", "s3.jpg", "s2.jpg"])
    }

    /// The sweep of a folder just listed has not begun, and the photo opened is on screen already: that the sweep was
    /// through with the folder before says nothing of this one.
    func testTheMetadataOfTheFolderBeforeDoesNotCount() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\nrecursive = false\n[rating]\nstorage = \"none\"\n",
                                    resumeStore: ResumeMemory().store())
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        for i in 0..<3 { try writePhoto("s\(i).jpg", second: 100 - i) }
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.copyItem(at: folder, to: other)
        openAndWait(viewer, [other], file: "s0.jpg")
        XCTAssertEqual(names(wait(list(viewer))), ["s2.jpg", "s1.jpg", "s0.jpg"])
        let listed = DispatchSemaphore(value: 0)
        viewer.volumeIdentifier = .init { _ in
            _ = listed.wait(timeout: .now() + 20)
            return nil
        }
        let photo = folder.appendingPathComponent("s0.jpg")
        viewer.open([photo])
        XCTAssertTrue(spin(10) { viewer.displayedFile?.url == photo && viewer.isListingPendingForTests })
        listed.signal()
        Thread.sleep(forTimeInterval: 0.3)  // the listing lands in the main queue's next turn, before the one below
        var all: Answer?
        inOneTurn {
            all = self.list(viewer)
            self.spin(0.2)
            XCTAssertNil(all?.value)
        }
        XCTAssertEqual(names(wait(try XCTUnwrap(all))), ["s2.jpg", "s1.jpg", "s0.jpg"])
    }

    /// The sweep has read every photo, and what the viewer makes of it off the main thread is still to land: ratings
    /// compared with the marks, the bursts made again.
    func testWhatIsMadeOfTheMetadataIsWaitedFor() throws {
        var viewer = try makeViewer(toml: "[rating]\nxmp = false\n")
        viewer.capturedRatingsOnMainThread = 0  // compared as those of a large folder are
        for i in 0..<12 { try writePhoto(String(format: "s%02d.jpg", i), rating: i < 10 ? 5 : 1, second: 0) }
        let first = folder.appendingPathComponent("s00.jpg")
        openAndWait(viewer, [first])
        XCTAssertTrue(spin(60) { viewer.pipeline.isMetadataComplete })
        XCTAssertEqual(names(wait(list(viewer, "rating:4"))), [])
        // The ratings of all the photos join the marks at once.
        var rated: Answer?
        whenTheSweepEnds(viewer) {
            rated = self.list(viewer, "rating:4")
            self.spin(0.2)
        }
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore"))
        try Data("[rating]\nxmp = true\n".utf8).write(to: root.appendingPathComponent("config.toml"))
        store.load()
        viewer.apply(store.config)
        XCTAssertTrue(spin(60) { rated != nil })
        XCTAssertEqual(names(wait(try XCTUnwrap(rated)))?.count, 10)
        viewer.window?.close()

        // All one burst, which the photo read last ends.
        viewer = try makeViewer(toml: "[rating]\nxmp = false\n")
        holdSweep(viewer, true)
        openAndWait(viewer, [first])
        viewer.perform(.nextBurst)  // by the few times known: a photo not read yet is a burst of its own
        XCTAssertTrue(spin(10) { viewer.burstsForTests != nil })
        viewer.perform(.first)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "s00.jpg" })
        var step: Answer?
        whenTheSweepEnds(viewer) {
            step = self.send(viewer, "nav.next_burst")
            self.spin(0.2)
        }
        holdSweep(viewer, false)
        XCTAssertTrue(spin(60) { step != nil })
        XCTAssertEqual(wait(try XCTUnwrap(step)), .text("Last burst"))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "s00.jpg")
    }

    /// An action after a burst step is about the photo that brings, also when the bursts are made first.
    func testAnActionAfterABurstStepIsAboutItsPhoto() throws {
        let viewer = try makeViewer()
        for i in 0..<6 { try writePhoto("s\(i).jpg", second: 100 * (i / 2) + i % 2) }
        openAndWait(viewer, [folder.appendingPathComponent("s0.jpg")])
        XCTAssertNil(viewer.burstsForTests)
        let step = send(viewer, "nav.next_burst"), trash = send(viewer, "file.trash")
        XCTAssertEqual(wait(step), .text(""))
        XCTAssertEqual(wait(trash), .text("Moved to Trash · ⌘Z"))
        XCTAssertEqual(listing(self.trash), ["s2.jpg"])
    }

    /// A closed window reads nothing: what needs the metadata is answered at once, and a zoom that waits, a key's too, holds
    /// no command up any more.
    func testAClosedWindowDoesNotWaitForTheMetadata() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n")
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        for i in 0..<2 { try writePhoto("s\(i).jpg", second: i) }
        holdSweep(viewer, true)
        openAndWait(viewer, [folder.appendingPathComponent("s0.jpg")])
        viewer.window?.close()
        let start = Date()
        XCTAssertEqual(wait(list(viewer)), .failed("No image is open"))
        XCTAssertEqual(run(viewer, "nav.next_burst"), .failed("No image is open"))
        viewer.reopen()
        let read = DispatchSemaphore(value: 0)
        defer { for _ in 0..<2 { read.signal() } }
        viewer.readAFPoint = { _ in
            _ = read.wait(timeout: .now() + 20)
            return nil
        }
        let zoom = send(viewer, "zoom.af_point")
        spin(0.3)
        XCTAssertNil(zoom.value)
        viewer.window?.close()
        XCTAssertEqual(wait(zoom), .failed("Another action came first: nothing done"))
        XCTAssertEqual(run(viewer, "nav.next"), .failed("No image is open"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
    }

    /// What waits is about the folder that was open when it came: another one opened meanwhile, nothing happens to its
    /// photos, nor are they listed as the first one's.
    func testACommandIsAboutTheFolderThatWasOpen() throws {
        let viewer = try makeViewer(toml: slots)
        viewer.onOpenSettings = {}
        let held = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = held
        held.suspend()
        var folders: [URL] = []
        for name in ["A", "B"] {
            folders.append(root.appendingPathComponent(name, isDirectory: true))
            for url in writeSequence(3, in: folders[folders.count - 1], prefix: name) {
                try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
            }
        }
        viewer.open([folders[0]])
        let batch = send(viewer, "batch.picks:file.move:out"), after = list(viewer), settings = send(viewer, "app.config")
        spin(0.2)
        XCTAssertNil(batch.value)
        viewer.open([folders[1]])
        held.resume()
        let refusal = CommandAnswer.failed("A folder was opened first: nothing done")
        XCTAssertEqual(wait(batch), refusal)
        XCTAssertEqual(wait(after), refusal)
        XCTAssertEqual(wait(settings), .text(""), "the app's own actions are about no folder")
        XCTAssertEqual(folders.map { listing($0).count }, [3, 3])
        XCTAssertEqual(listing(out), [])
        XCTAssertEqual(names(wait(list(viewer))), ["B00.jpg", "B01.jpg", "B02.jpg"])
    }

    /// A copy that asks where to is about the folder it asked for, as a move is: another one opened while the question is up,
    /// listed by then or not, has none of its photos copied, and its tags are read as ever.
    func testACopyIsAboutTheFolderItAskedFor() throws {
        let viewer = try makeViewer(toml: slots + "[rating]\nxmp = true\n")
        let other = root.appendingPathComponent("other", isDirectory: true)
        let urls = try (0..<3).map { try writePhoto("a\($0).jpg", rating: $0 == 1 ? 4 : nil) } + writeSequence(3, in: other)
        for k in [1, 3, 5] {
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: urls[k])), to: urls[k])
        }
        let actions = try fileActions(viewer)
        for (id, noun) in [("batch.picks:file.copy:ask", "pick"), ("file.copy_picks:ask", "pick"),
                           ("batch.filtered:file.copy:ask", "photo"), ("file.copy_filtered:ask", "photo")] {
            for isListed in [true, false] {
                viewer.open([folder])
                if noun == "photo" { XCTAssertEqual(run(viewer, "view.filter:rating:4"), .text("Filter: ★4+ · 1")) }
                var title: String?
                actions.pickDestination = { [unowned self, unowned viewer] menu in
                    title = menu.title
                    viewer.open([other])
                    let picks: () -> PickSet? = { self.property(viewer, "picks") }
                    if isListed { XCTAssertTrue(self.spin(10) { picks()?.count == 2 && picks()?.isReading == false }) }
                    return menu.items.first { $0.title.hasPrefix("out ") }?.tag
                }
                XCTAssertEqual(run(viewer, id), .text("Copied 1 \(noun) to out · ⌘Z"), id)
                XCTAssertEqual(title, "Copy 1 \(noun.capitalized) to…")
                XCTAssertEqual(listing(out), ["a1.jpg"], id)
                XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img00.jpg", "img02.jpg"], id)
                try? FileManager.default.removeItem(at: out)
            }
        }
    }

    /// An action on the photo on screen is about the one that was there when its turn came: the user's step meanwhile, or
    /// an open, does not hand it another one. What the commands before it bring on screen is what it means.
    func testAnActionIsAboutThePhotoThatWasOnScreen() throws {
        let decoder = HeldDecoder("img11.jpg")
        defer { decoder.open() }
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, [writeSequence(12)[0]])
        let step = send(viewer, "nav.last"), trash = send(viewer, "file.trash"), zoom = send(viewer, "zoom.actual")
        XCTAssertEqual(wait(step), .text(""))
        spin(0.1)
        XCTAssertNil(trash.value, "the photo does not show yet")
        viewer.perform(.previous)
        XCTAssertEqual(wait(trash), .failed("Another photo came on screen first: nothing done"))
        decoder.open()  // the held photo may keep every decode lane
        XCTAssertEqual(wait(zoom), .text(""), "its turn came after the step")
        XCTAssertEqual(listing(folder).count, 12)
        let next = send(viewer, "nav.first"), first = send(viewer, "file.trash"), second = send(viewer, "file.trash")
        XCTAssertEqual([wait(next), wait(first), wait(second)], [.text(""), .text("Moved to Trash · ⌘Z"), .text("Moved to Trash · ⌘Z")])
        XCTAssertEqual(listing(self.trash), ["img00.jpg", "img01.jpg"])
    }

    /// Right after an open the photo is the one opened, once the folder is listed: not the one of the folder before, and the
    /// JPEG of a RAW+JPEG pair opened by its RAW.
    func testAnActionRightAfterAnOpenIsAboutThePhotoOpened() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(2)
        openAndWait(viewer, [urls[0]])
        let other = root.appendingPathComponent("other", isDirectory: true)
        let pair = writeSequence(3, in: other, prefix: "p")
        let raw = other.appendingPathComponent("p01.nef")
        try Data("RAW".utf8).write(to: raw)
        viewer.open([other])
        XCTAssertEqual(run(viewer, "meta.rate:4"), .text("★★★★"))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "p00.jpg")
        viewer.open([raw])
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash with p01.nef · ⌘Z"))
        XCTAssertEqual(listing(self.trash), [raw.lastPathComponent, pair[1].lastPathComponent].sorted())
        XCTAssertEqual(listing(folder).count, 2)
    }

    /// A folder just opened: a batch waits until its tags are read, and a list sent after it comes after it. An action on
    /// the photo on screen does not wait for them: the user may have moved on by then.
    func testCommandsWaitForTheTagsInTheirOrder() throws {
        let viewer = try makeViewer(toml: slots)
        let held = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = held
        held.suspend()
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "meta.rate:3"), .text("★★★"))
        let batch = send(viewer, "batch.picks:file.move:out"), after = list(viewer)
        XCTAssertTrue(spin(10) { !viewer.isListingPendingForTests })
        spin(0.2)
        XCTAssertNil(batch.value)
        XCTAssertNil(after.value, "it came after the batch")
        held.resume()
        XCTAssertEqual(wait(batch), .text("Moved 5 picks to out (new folder) · ⌘Z"))
        XCTAssertEqual(names(wait(after)), ["img00.jpg", "img03.jpg", "img05.jpg"])
    }

    /// The folder is still being listed once a command's patience is over, and the window has the photo of the folder before:
    /// every command is refused, and no photo of either is touched. They work once it is listed.
    func testNothingRunsOnAFolderThatIsNotListed() throws {
        let viewer = try makeViewer(toml: slots, resumeStore: ResumeMemory().store())
        let listed = DispatchSemaphore(value: 0), waits = Locked(0)
        let other = root.appendingPathComponent("other", isDirectory: true)
        viewer.volumeIdentifier = .init { url in
            guard url.lastPathComponent == "other" else { return nil }
            waits.mutate { $0 += 1 }
            _ = listed.wait(timeout: .now() + 30)
            return nil
        }
        defer { for _ in 0..<2 { listed.signal() } }
        for (k, url) in (writeSequence(3) + writeSequence(4, in: other, prefix: "o")).enumerated() {
            try FileOperations.write(FileOperations.flag(k % 2 == 0 ? "pick" : "reject", in: FileOperations.tags(of: url)), to: url)
        }
        let raw = other.appendingPathComponent("o00.nef")
        try Data("RAW".utf8).write(to: raw)
        viewer.confirm = { _, _, _ in true }
        viewer.onOpenSettings = {}
        openAndWait(viewer, [folder], file: "img00.jpg")
        XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img00.jpg", "img02.jpg"])
        func tags() -> [FileOperations.Tags] {
            [folder, other].flatMap { folder in listing(folder).map { FileOperations.tags(of: folder.appendingPathComponent($0)) } }
        }
        let before = tags(), files = [listing(folder), listing(other)]
        let ids = ["file.trash", "file.delete", "file.move:out", "file.copy:out", "meta.rate:5", "meta.flag:reject",
                   "batch.picks:file.trash", "batch.picks:file.move:out", "file.copy_picks:out", "file.move_rejects:out",
                   "file.trash_rejects", "nav.next", "zoom.actual", "view.picks_only"]
        // The folder, then the RAW of a pair of it, which shows alone until its folder lists.
        for opened in [other, raw] {
            viewer.commandPatience = 0.1
            viewer.open([opened])
            for id in ids { XCTAssertEqual(run(viewer, id), .failed("Still reading the folder: try again in a moment"), id) }
            XCTAssertEqual(wait(list(viewer)), .failed("Still reading the folder: try again in a moment"))
            XCTAssertEqual(run(viewer, "app.config"), .text(""), "the app's own wait for nothing")
            XCTAssertTrue(viewer.isListingPendingForTests && waits.value > 0)
            viewer.commandPatience = 60
            let rating = send(viewer, "meta.rate:\(opened == raw ? 4 : 5)")
            XCTAssertEqual([listing(folder), listing(other)], files)
            XCTAssertEqual(tags(), before)
            XCTAssertEqual(listing(trash) + listing(out), [])
            listed.signal()
            XCTAssertEqual(wait(rating), .text(opened == raw ? "★★★★" : "★★★★★"))
            try FileOperations.write(before[3], to: other.appendingPathComponent("o00.jpg"))
            viewer.open([folder])
            XCTAssertEqual(names(wait(list(viewer)))?.count, 3)
        }
        listed.signal()
        viewer.open([other])
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash with o00.nef · ⌘Z"))
        XCTAssertEqual(run(viewer, "file.move:out"), .text("Moved to out (new folder) · ⌘Z"))
        XCTAssertEqual(run(viewer, "batch.picks:file.trash"), .text("Moved 1 pick to the Trash · ⌘Z"))
        XCTAssertEqual(run(viewer, "file.delete"), .text("Deleted o02.jpg"))
        XCTAssertEqual([listing(folder), listing(other)], [files[0], []])
        XCTAssertEqual(listing(trash), ["o00.jpg", "o00.nef", "o03.jpg"])
    }

    /// Nor on the whole set while its subfolders are being listed. An action on the file of the photo on screen needs none.
    func testOnlyTheWholeSetWaitsForItsSubfolders() throws {
        let viewer = try makeViewer()
        writeSequence(2)
        writeSequence(1, in: folder.appendingPathComponent("sub", isDirectory: true), prefix: "s")
        var rated: Answer?, all: Answer?, picked: Answer?
        inOneTurn {
            viewer.presentsSynchronously = true  // listed in this turn, as at launch; the subfolders later
            viewer.open([self.folder])
            viewer.presentsSynchronously = false
            XCTAssertTrue(viewer.isListingTree)
            viewer.commandPatience = 0.1
            rated = self.send(viewer, "meta.rate:5")
            all = self.list(viewer)
            picked = self.send(viewer, "view.picks_only")
            self.spin(0.4)
        }
        XCTAssertEqual(wait(try XCTUnwrap(rated)), .text("★★★★★"))
        XCTAssertEqual(wait(try XCTUnwrap(all)), .failed("Still reading the folder: try again in a moment"))
        XCTAssertEqual(wait(try XCTUnwrap(picked)), .failed("Still reading the folder: try again in a moment"))
        viewer.commandPatience = 60
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "s00.jpg"])
    }

    /// Nor on a photo that does not show, or while photos are being moved, for a list.
    func testNothingRunsOnWhatIsStillToCome() throws {
        let decoder = HeldDecoder("img11.jpg")
        defer { decoder.open() }
        let viewer = try makeViewer(decoder: decoder)
        let urls = writeSequence(12)
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: urls[0])), to: urls[0])
        openAndWait(viewer, [urls[0]])
        XCTAssertEqual(run(viewer, "nav.last"), .text(""))
        viewer.commandPatience = 0.2
        for id in ["file.trash", "meta.rate:5", "zoom.actual", "nav.prev"] {
            XCTAssertEqual(run(viewer, id), .failed("Still reading the photo: try again in a moment"), id)
        }
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img11.jpg")
        XCTAssertEqual(listing(folder).count, 12)
        decoder.open()
        viewer.commandPatience = 60
        XCTAssertEqual(run(viewer, "nav.prev"), .text(""))

        viewer.confirm = { _, _, _ in true }
        let gate = Gate()
        let batch = send(viewer, "batch.picks:file.trash")
        XCTAssertTrue(spin(20) { gate.reached == 1 }, "the photo was not trashed")
        viewer.commandPatience = 0.2
        XCTAssertEqual(wait(list(viewer)), .failed("Still reading the folder: try again in a moment"))
        XCTAssertEqual(run(viewer, "nav.prev"), .text(""), "an action does not wait for the batch")
        gate.open.signal()
        XCTAssertEqual(wait(batch), .text("Moved 1 pick to the Trash · ⌘Z"))
        viewer.commandPatience = 60
        XCTAssertEqual(names(wait(list(viewer)))?.count, 11)
    }

    /// Nor without the folder's tags: a list is never half a list, a filter would end by itself once they are read. Those of
    /// the photo on screen are enough for an action on its file.
    func testNothingRunsOnHalfTheTags() throws {
        let viewer = try makeViewer()
        viewer.commandPatience = 0.2
        let held = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = held
        held.suspend()
        defer { held.resume() }
        _ = try openPicks(viewer)
        let refusal = CommandAnswer.failed("Still reading the folder's tags: try again in a moment")
        XCTAssertEqual(wait(list(viewer)), refusal)
        for id in ["batch.picks:file.trash", "view.filter:label:red", "view.filter:rejects", "view.picks_only"] {
            XCTAssertEqual(run(viewer, id), refusal, id)
        }
        XCTAssertEqual(viewer.menuState(for: .picksOnly), .off)
        XCTAssertEqual(names(viewer).count, 8, "no filter is on")
        XCTAssertEqual(run(viewer, "meta.rate:3"), .text("★★★"))
        XCTAssertEqual(listing(folder).count, 8)
    }

    /// The tags of a photo that an undo brings back are read again: what needs them waits, and has it.
    func testACommandAfterAnUndoHasThePhotoThatCameBack() throws {
        let viewer = try makeViewer(toml: slots)
        let held = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = held
        _ = try openPicks(viewer)
        let picks = ["img01.jpg", "img02.jpg", "img04.jpg", "img06.jpg", "img07.jpg"]
        XCTAssertEqual(names(wait(list(viewer, "picks"))), picks)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        for (id, undone) in [("file.trash", "Undo: Move to Trash"), ("file.move:out", "Undo: Move to out")] {
            _ = run(viewer, id)
            XCTAssertEqual(names(wait(list(viewer, "picks"))), Array(picks.dropFirst()), id)
            held.suspend()
            let undo = send(viewer, "app.undo"), step = send(viewer, "nav.last")
            let picked = list(viewer, "picks"), copy = send(viewer, "batch.picks:file.copy:out")
            XCTAssertEqual(wait(undo), .text(undone))
            spin(0.2)
            XCTAssertNil(step.value, "a step waits for the tags after \(id)")
            XCTAssertNil(picked.value, "the picks are not known yet after \(id)")
            held.resume()
            XCTAssertEqual(names(wait(picked)), picks, id)
            XCTAssertEqual(wait(copy), .text("Copied 5 picks to out · ⌘Z"))
            XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Copy 5 photos to out"))
            idle(viewer)
            viewer.perform(.first)
            XCTAssertEqual(run(viewer, "nav.next"), .text(""))
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        }
    }

    /// Nor does it lose the rating the camera put in its file (`[rating] xmp`), which no tag has.
    func testAPhotoAnUndoBringsBackKeepsTheRatingInItsFile() throws {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n" + slots)
        for i in 0..<6 { try writePhoto("s\(i).jpg", rating: i < 4 ? 5 : nil) }
        viewer.open([folder.appendingPathComponent("s1.jpg")])
        let rated = ["s0.jpg", "s1.jpg", "s2.jpg", "s3.jpg"]
        XCTAssertEqual(names(wait(list(viewer, "rating:4"))), rated)
        for (id, undone) in [("file.trash", "Undo: Move to Trash"), ("file.move:out", "Undo: Move to out")] {
            _ = run(viewer, id)
            XCTAssertEqual(names(wait(list(viewer, "rating:4"))), ["s0.jpg", "s2.jpg", "s3.jpg"], id)
            XCTAssertEqual(run(viewer, "app.undo"), .text(undone))
            XCTAssertEqual(names(wait(list(viewer, "rating:4"))), rated, id)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "s1.jpg", id)
        }
        viewer.perform(.filter("rating:4"))
        XCTAssertEqual(toastText(viewer), "Filter: ★4+ · 4", "a key counts it too")
    }

    /// A filter by the ratings in the files stays on when an undo reads the folder's tags again, which say nothing of these:
    /// also when every photo it keeps has left the folder once before.
    func testAFilterByTheRatingsInTheFilesOutlivesAnUndo() throws {
        let viewer = try makeViewer(toml: "[rating]\nxmp = true\n" + slots)
        for i in 0..<8 { try writePhoto("p\(i).jpg", rating: i % 2 == 0 ? 5 : nil) }
        viewer.confirm = { _, _, _ in true }
        viewer.open([folder.appendingPathComponent("p0.jpg")])
        let rated = ["p0.jpg", "p2.jpg", "p4.jpg", "p6.jpg"]
        XCTAssertEqual(names(wait(list(viewer, "rating:4"))), rated)
        viewer.perform(.filter("rating:4"))
        XCTAssertEqual(names(viewer), rated)
        XCTAssertEqual(run(viewer, "batch.filtered:file.trash"), .text("Moved 4 photos to the Trash · ⌘Z"))
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Move 4 photos to the Trash"))
        XCTAssertEqual(names(wait(list(viewer, "rating:4"))), rated)
        viewer.perform(.first)
        viewer.perform(.filter("rating:4"))
        XCTAssertEqual(toastText(viewer), "Filter: ★4+ · 4")
        for _ in 0..<2 {
            viewer.perform(.trash)
            XCTAssertEqual(names(viewer).count, 3)
            viewer.perform(.undo)
            XCTAssertEqual(names(wait(list(viewer, "rating:4"))), rated)
            XCTAssertEqual(toastText(viewer), "Undo: Move to Trash")
            XCTAssertEqual(names(viewer), rated, "the filter is still on")
        }
    }

    /// The only photo of a folder, gone and back: its tags are known again, for a command and for a key.
    func testTheOnlyPhotoOfAFolderComesBackWithItsTags() throws {
        let viewer = try makeViewer(toml: slots)
        let url = writeSequence(1)[0]
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
        guard FileOperations.isPicked(url) else { throw XCTSkip("volume does not store Finder tags") }
        viewer.commandPatience = 5
        viewer.open([url])
        XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img00.jpg"])
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
        XCTAssertEqual(names(viewer), [])
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Move to Trash"))
        XCTAssertEqual(run(viewer, "file.copy_picks:out"), .text("Copied 1 pick to out · ⌘Z"))

        viewer.perform(.trash)
        XCTAssertEqual(names(viewer), [])
        viewer.perform(.undo)
        XCTAssertEqual(names(viewer), ["img00.jpg"])
        XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img00.jpg"])
        viewer.confirm = { _, _, _ in true }
        viewer.perform(.batch(.picks, .trash))
        XCTAssertTrue(spin(10) { self.toastText(viewer) == "Moved 1 pick to the Trash · ⌘Z" }, toastText(viewer) ?? "no toast")
        XCTAssertEqual(listing(folder), [])
    }

    /// Brought back while the folder or its subfolders still list, it is read with the others once they are all there:
    /// the tags of a part of them would pass for the folder's.
    func testAnUndoReadsNoTagsBeforeTheFolderIsListed() throws {
        let viewer = try makeViewer(resumeStore: ResumeMemory().store())
        let listed = DispatchSemaphore(value: 0)
        defer { listed.signal() }
        writeSequence(2)
        writeSequence(1, in: folder.appendingPathComponent("sub", isDirectory: true), prefix: "s")
        let others = writeSequence(2, in: root.appendingPathComponent("other", isDirectory: true), prefix: "o")
        func bringBack(_ name: String, line: UInt = #line) throws {
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
            viewer.perform(.trash)
            XCTAssertNotEqual(viewer.pipeline.currentFile?.name, name, line: line)
            viewer.perform(.undo)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, name, line: line)
            let picks: PickSet = try XCTUnwrap(property(viewer, "picks"), line: line)
            XCTAssertFalse(picks.isReading, line: line)
        }
        viewer.presentsSynchronously = true  // listed in this turn, as at launch; the subfolders later
        viewer.open([folder])
        viewer.presentsSynchronously = false
        XCTAssertTrue(viewer.isListingTree)
        try bringBack("img00.jpg")
        XCTAssertTrue(viewer.isListingTree)
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "s00.jpg"])

        // One gone before its folder is opened: the Trash waits for the folder now (#217), an undo does not.
        openAndWait(viewer, [others[1]])
        viewer.perform(.trash)
        XCTAssertEqual(names(wait(list(viewer))), ["o00.jpg"])
        openAndWait(viewer, [folder], file: "img00.jpg")
        viewer.volumeIdentifier = .init { _ in
            _ = listed.wait(timeout: .now() + 20)
            return nil
        }
        viewer.open([others[0]])
        XCTAssertTrue(viewer.isListingPendingForTests)
        viewer.perform(.undo)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "o01.jpg")
        let picks: PickSet = try XCTUnwrap(property(viewer, "picks"))
        XCTAssertFalse(picks.isReading)
        XCTAssertTrue(viewer.isListingPendingForTests)
        listed.signal()
        XCTAssertEqual(names(wait(list(viewer))), ["o00.jpg", "o01.jpg"])
    }

    /// A photo another app just added is in the list: a rescan on its way comes first.
    func testACommandWaitsForARescan() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        XCTAssertEqual(names(wait(list(viewer)))?.count, 3)
        writeImage(folder.appendingPathComponent("img09.jpg"), width: 300, height: 200, gray: 0.5)
        viewer.rescanFolder()
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "img02.jpg", "img09.jpg"])
    }

    /// Nor for one of what was open before: not one held until its tree is listed, which another open ends, and not one
    /// that takes long (a share that sleeps).
    func testACommandDoesNotWaitForTheRescansOfTheFolderBefore() throws {
        let viewer = try makeViewer(toml: slots)
        viewer.commandPatience = 10
        let tree = root.appendingPathComponent("tree", isDirectory: true)
        let photos = writeSequence(2, in: tree, prefix: "t")
        writeSequence(1, in: tree.appendingPathComponent("sub", isDirectory: true), prefix: "s")
        writeSequence(3)
        inOneTurn {
            viewer.presentsSynchronously = true  // listed in this turn, as at launch; the subfolders later
            viewer.open([tree])
            viewer.presentsSynchronously = false
            viewer.open([photos[1]])
            XCTAssertTrue(viewer.isListingTree)
            viewer.open([self.folder])
        }
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "img02.jpg"])
        XCTAssertEqual(run(viewer, "file.copy:out"), .text("Copied to out · ⌘Z"))
        XCTAssertEqual(run(viewer, "nav.last"), .text(""))

        openAndWait(viewer, [folder], file: "img00.jpg")
        XCTAssertEqual(names(wait(list(viewer)))?.count, 3)
        var rated: Answer?
        inOneTurn {
            viewer.rescanFolder()  // it ends in a later turn
            viewer.presentsSynchronously = true
            viewer.open([self.folder])
            viewer.presentsSynchronously = false
            XCTAssertFalse(viewer.isListingPendingForTests)
            viewer.commandPatience = 1
            let answer = self.send(viewer, "meta.rate:5")
            rated = answer
            self.spin(3) { answer.value != nil }
            // The one open now is listed again at once, and that is waited for.
            viewer.commandPatience = 10
            self.writeImage(self.folder.appendingPathComponent("img09.jpg"), width: 300, height: 200, gray: 0.5)
            viewer.rescanFolder()
        }
        XCTAssertEqual(rated?.value, .text("★★★★★"))
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "img02.jpg", "img09.jpg"])

        // Nor does what such a rescan found join the photos of the folder open now.
        for (k, before) in [[folder!], [folder!, out]].enumerated() {
            viewer.open(before)
            XCTAssertEqual(names(wait(list(viewer)))?.count, 4 + 2 * k)
            spin(0.2)  // what the folder's watcher still asks for
            inOneTurn {
                self.writeImage(self.folder.appendingPathComponent("new\(k).jpg"), width: 300, height: 200, gray: 0.5)
                viewer.rescanFolder()
                viewer.presentsSynchronously = true
                viewer.open([tree])
                viewer.presentsSynchronously = false
            }
            spin(0.3)
            XCTAssertEqual(names(wait(list(viewer))), ["t00.jpg", "t01.jpg", "s00.jpg"])
        }
    }

    /// An action on a photo that does not show yet waits for it: before, `view.raw` cannot tell what the photo is and
    /// would do nothing, which is no success.
    func testACommandWaitsForThePhotoToShow() throws {
        let decoder = HeldDecoder("img11.jpg")
        defer { decoder.open() }
        let viewer = try makeViewer(decoder: decoder)
        openAndWait(viewer, [writeSequence(12)[0]])
        let step = send(viewer, "nav.last"), raw = send(viewer, "view.raw")
        XCTAssertEqual(wait(step), .text(""))
        spin(0.2)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img11.jpg")
        XCTAssertNil(raw.value)
        decoder.open()
        XCTAssertEqual(wait(raw), .failed("Not a RAW file"))
    }

    // MARK: Questions and menus

    /// A command that comes while a question is open is answered then, not once the user has answered; the app's own
    /// question of another command included.
    func testACommandDuringAQuestionIsAnswered() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        let asking = CommandAnswer.failed("Peekaboo is asking something: answer it first")
        // A sheet of the viewer's window, out of sight as the window is.
        let window = try XCTUnwrap(viewer.window)
        let sheet = HiddenPanel()
        window.beginSheet(sheet)
        XCTAssertTrue(window.attachedSheet === sheet)
        for id in ["nav.next", "file.trash", "app.quit"] { XCTAssertEqual(run(viewer, id), asking, id) }
        window.endSheet(sheet)
        sheet.orderOut(nil)
        XCTAssertTrue(spin(5) { window.attachedSheet == nil })
        // The question another command asks (the alert's stand-in runs the modal loop as an alert does).
        var meanwhile: [CommandAnswer?] = []
        viewer.confirm = { [unowned self, unowned viewer] _, _, _ in
            let panel = HiddenPanel()
            let first = self.send(viewer, "file.trash"), second = self.send(viewer, "nav.next")
            let deadline = Date(timeIntervalSinceNow: 5)
            let end = Timer(timeInterval: 0.02, repeats: true) { timer in
                guard second.value != nil || Date() > deadline else { return }
                timer.invalidate()
                NSApp.stopModal()
            }
            RunLoop.main.add(end, forMode: .common)
            NSApp.runModal(for: panel)
            panel.orderOut(nil)
            meanwhile = [first.value, second.value]
            return false
        }
        let batch = send(viewer, "batch.picks:file.trash"), after = send(viewer, "nav.last")
        XCTAssertEqual(wait(batch), .cancelled)
        XCTAssertEqual(meanwhile, [asking, asking])
        XCTAssertEqual(wait(after), asking, "it was waiting already")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertEqual(listing(folder).count, 8)
    }

    /// `app.open` is answered once the open panel is closed: with nothing chosen, nothing happened. While it is up, whoever
    /// opened it, no action runs, and there is one panel only.
    func testTheOpenPanelIsAQuestion() throws {
        let delegate = try makeDelegate(toml: "")  // the app's own launch, with a config file of the test's
        self.delegate = delegate
        var panels: [OpenPanelStandIn] = [], chosen: ([URL]) -> Void = { _ in }
        delegate.beginOpenPanel = {
            chosen = $0
            panels.append(OpenPanelStandIn())
            return panels[panels.count - 1]
        }
        let urls = writeSequence(2)
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.application(NSApp, open: [urls[0]])
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let viewer = try XCTUnwrap(delegate.commandedViewer)
        let asking = CommandAnswer.failed("Peekaboo is asking something: answer it first")
        let cancelled = send(viewer, "app.open")
        XCTAssertTrue(spin(10) { panels.count == 1 })
        for id in ["file.trash", "app.open"] { XCTAssertEqual(run(viewer, id), asking, id) }
        XCTAssertNil(cancelled.value)
        delegate.showOpenPanel()
        XCTAssertEqual(panels.map(\.timesBroughtForward), [1], "⌘O again brings it forward")
        chosen([])
        XCTAssertEqual(wait(cancelled), .cancelled)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))

        let opened = send(viewer, "app.open")
        XCTAssertTrue(spin(10) { panels.count == 2 })
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(3, in: other, prefix: "o")
        chosen([other])
        XCTAssertEqual(wait(opened), .text(""))
        XCTAssertEqual(names(wait(list(viewer)))?.count, 3)

        viewer.perform(.open)
        XCTAssertEqual(panels.count, 3)
        XCTAssertEqual(run(viewer, "file.trash"), asking, "the user's own")
        chosen([])
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
    }

    /// The alert a command raises comes unasked: a Return typed for the viewer must not delete a photo. A key's is as before.
    /// It is built, never shown.
    func testNoKeyConfirmsAQuestionOfACommand() throws {
        let actions = try fileActions(makeViewer())
        let key = actions.question("Delete “a.jpg” permanently?", "", "Delete")
        XCTAssertEqual(key.buttons.map(\.title), ["Delete", "Cancel"])
        XCTAssertEqual(key.buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
        var command: NSAlert?
        actions.follow { command = actions.question("Delete “a.jpg” permanently?", "", "Delete", .critical) }
        let alert = try XCTUnwrap(command)
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"])
        alert.layout()
        XCTAssertNil(alert.window.defaultButtonCell)
        XCTAssertNil(actions.followed)
    }

    /// Nor does a key pick a folder in the picker a command raised, in any form: neither Return the last one, nor a slot's
    /// its own. The picker of a key has them.
    func testNoKeyAnswersThePickerOfACommand() throws {
        let viewer = try makeViewer(toml: slots + "1 = \"./_keep\"\n")
        _ = try openPicks(viewer)
        XCTAssertEqual(run(viewer, "meta.flag:reject"), .text("Reject"))
        XCTAssertEqual(run(viewer, "view.filter:label:red"), .text("Filter: Red · 2"))
        XCTAssertEqual(run(viewer, "file.copy:out"), .text("Copied to out · ⌘Z"))
        var keys: [String: String]?
        try fileActions(viewer).pickDestination = { menu in
            keys = Dictionary(uniqueKeysWithValues: menu.items.filter { $0.action != nil }.map { ($0.title, $0.keyEquivalent) })
            return nil
        }
        viewer.perform(.copy("ask"))
        XCTAssertEqual(keys, ["Last: out": "\r", "1   _keep  (./_keep)": "1", "out   out  (\(out.path))": "", "Other Folder…": "o"])
        for id in Self.folderActions {
            keys = nil
            XCTAssertEqual(run(viewer, id + "ask"), .cancelled)
            XCTAssertEqual(keys?.count, 4, id)
            XCTAssertEqual(keys?.values.filter { !$0.isEmpty }, [], id)
        }
    }

    // MARK: Renames (#125)

    /// A rename with a template runs like a rating, and is answered once it has ended: the photo or the batch, which the next
    /// command has by the new names. One that is refused or fails is an error with its toast.
    func testARenameIsAnsweredOnceItHasEnded() throws {
        let viewer = try makeViewer(toml: slots)
        _ = try openPicks(viewer)
        let gate = Gate(renames: true)
        let rename = send(viewer, "file.rename:Wedding"), all = list(viewer), copy = send(viewer, "file.copy:out")
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        spin(0.1)
        XCTAssertNil(rename.value, "answered while it runs")
        XCTAssertNil(all.value)
        gate.open.signal()
        XCTAssertEqual(wait(rename), .text("Renamed to Wedding.jpg · ⌘Z"))
        XCTAssertEqual(names(wait(all)), (1..<8).map { "img0\($0).jpg" } + ["Wedding.jpg"], "the names they have now")
        XCTAssertEqual(wait(copy), .text("Copied to out · ⌘Z"), "the photo it was sent for, by its new name")
        XCTAssertEqual(listing(out), ["Wedding.jpg"])

        XCTAssertEqual(run(viewer, "batch.picks:file.rename:Day1-{index:2}"), .text("Renamed 5 picks · ⌘Z"))
        XCTAssertEqual(names(run(viewer, picks: "picks")), (1...5).map { "Day1-0\($0).jpg" })
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Rename 5 photos"))
        XCTAssertEqual(names(run(viewer, picks: "picks")), [1, 2, 4, 6, 7].map { "img0\($0).jpg" })
        let before = listing(folder)
        for (id, error) in [
            ("file.rename:img03", "Cannot rename Wedding.jpg: img03.jpg is taken"),
            ("file.rename:.hidden", nil),
            ("batch.picks:file.rename:same", "Nothing renamed: img01.jpg and img02.jpg would both be named same (+3 more) · "
                + "{index} numbers them"),
            ("batch.picks:file.rename:{stem}", "No pick renamed · 5 had those names already"),
            ("batch.filtered:file.rename:W{index}", "No filter on: View › Filter chooses one"),
        ] {
            guard case .failed(let why)? = run(viewer, id) else { XCTFail(id); continue }
            if let error { XCTAssertEqual(why, error) }
            XCTAssertEqual(toastText(viewer), why, id)
        }
        guard case .failed(let unknown)? = run(viewer, "file.rename:{nope}") else { return XCTFail("a placeholder there is not") }
        XCTAssertTrue(unknown.hasPrefix("Unknown action \"file.rename:{nope}\" (") && unknown.contains("{index}"), unknown)
        XCTAssertEqual(listing(folder), before)
    }

    /// Without a template a rename asks in its sheet, and is answered once that is and the rename has ended: Cancel, or Return
    /// on the name as it is, is a no. An answer for a photo or a folder no longer there renames nothing, which is an error.
    func testARenameThatAsksIsAnsweredOnceItHasEnded() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        XCTAssertNotNil(names(wait(list(viewer, "picks"))))
        var questions: [FileActions.RenameQuestion] = [], sheet: ((String?) -> Void)?
        try fileActions(viewer).askRename = { question, _, answer in
            questions.append(question)
            sheet = answer
        }
        /// The answer to `id` once its sheet is answered with `text`, which waits until then.
        func run(_ id: String, _ text: String?, _ meanwhile: () -> Void = {}) -> CommandAnswer? {
            sheet = nil
            let answer = send(viewer, id)
            XCTAssertTrue(spin(10) { sheet != nil }, id)
            spin(0.1)
            XCTAssertNil(answer.value, "\(id) was answered while its sheet is up")
            meanwhile()
            sheet?(text)
            return wait(answer)
        }
        let before = listing(folder)
        XCTAssertEqual(run("file.rename", nil), .cancelled)
        XCTAssertEqual(run("file.rename", "img00"), .cancelled, "the name it has")
        XCTAssertEqual(run("batch.picks:file.rename", nil), .cancelled)
        XCTAssertEqual(questions.map(\.title), ["Rename “img00.jpg”", "Rename “img00.jpg”", "Rename 5 Picks"])
        XCTAssertEqual(run("file.rename", "img01"), .failed("Cannot rename img00.jpg: img01.jpg is taken"))
        XCTAssertEqual(listing(folder), before)
        XCTAssertEqual(run("file.rename", "W"), .text("Renamed to W.jpg · ⌘Z"))
        XCTAssertEqual(run("batch.picks:file.rename", "Day{index}"), .text("Renamed 5 picks · ⌘Z"))
        idle(viewer)
        let renamed = listing(folder)
        XCTAssertEqual(renamed.filter { $0.hasPrefix("Day") }.count, 5)

        XCTAssertEqual(run("file.rename", "V") { viewer.perform(.previous) }, .failed("Nothing renamed: another photo is on screen now"))
        let other = root.appendingPathComponent("other", isDirectory: true)
        let photo = writeSequence(1, in: other)[0]
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: photo)), to: photo)
        XCTAssertEqual(run("file.rename", "V") { viewer.open([photo]) }, .failed("Still reading the folder: try again in a moment"))
        // The picks of the folder open now are not those it asked about; nor when that is the same one, opened again.
        for _ in 0..<2 {
            XCTAssertNotNil(names(wait(list(viewer, "picks"))))
            XCTAssertEqual(run("batch.picks:file.rename", "V{index}") {
                viewer.open([self.folder])
                XCTAssertTrue(self.spin(20) { !viewer.isListingPendingForTests })
                self.spin(0.3)
            }, .failed("Nothing renamed: a folder was opened first"))
        }
        idle(viewer)
        XCTAssertEqual(listing(folder), renamed)
        XCTAssertEqual(listing(other), ["img00.jpg"])
    }

    /// The sheet a command raises has no button that Return, typed for the viewer, presses. A key's has. Built, never shown.
    func testNoKeyRenamesInTheSheetOfACommand() throws {
        let actions = try fileActions(makeViewer())
        let question = FileActions.RenameQuestion(title: "Rename “a.jpg”", informative: "", text: "a")
        let key = actions.renameSheet(question)
        XCTAssertEqual(key.alert.buttons.map(\.title), ["Rename", "Cancel"])
        XCTAssertEqual(key.alert.buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
        var command: (alert: NSAlert, field: NSTextField)?
        actions.follow { command = actions.renameSheet(question) }
        let sheet = try XCTUnwrap(command)
        XCTAssertEqual(sheet.alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"])
        sheet.alert.layout()
        XCTAssertNil(sheet.alert.window.defaultButtonCell)
        XCTAssertEqual(sheet.field.stringValue, "a")
    }

    /// In capture order `{index}` counts in that order: a batch rename waits for the capture times, another batch does not.
    func testARenameThatNumbersInCaptureOrderWaitsForTheTimes() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n" + slots)
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        var ids: [UInt64] = []
        for i in 0..<4 {
            let url = try writePhoto("s\(i).jpg", second: 1000 - 100 * i)
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
            ids.append(FileOperations.imageFile(at: url).fileID)
        }
        holdSweep(viewer, true)
        viewer.open([folder.appendingPathComponent("s3.jpg")])
        XCTAssertEqual(run(viewer, "batch.picks:file.copy:out"), .text("Copied 4 picks to out · ⌘Z"))
        let rename = send(viewer, "batch.picks:file.rename:W{index}")
        spin(0.3)
        XCTAssertNil(rename.value)
        holdSweep(viewer, false)
        XCTAssertEqual(wait(rename), .text("Renamed 4 picks · ⌘Z"))
        XCTAssertEqual((1...4).map { FileOperations.imageFile(at: folder.appendingPathComponent("W\($0).jpg")).fileID }, ids.reversed())
    }

    /// So does a batch of exports whose names count the photos, and no other.
    func testExportsNumberedInCaptureOrderWaitForTheTimes() throws {
        let viewer = try makeViewer(toml: "[general]\nsort = \"captured\"\n" + slots)
        defer {
            FolderScanner.order = .name
            FolderScanner.captures = nil
        }
        for i in 0..<4 {
            let url = try writePhoto("s\(i).jpg", second: 1000 - 100 * i)
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url)
        }
        holdSweep(viewer, true)
        viewer.open([folder.appendingPathComponent("s3.jpg")])
        guard case .text(let text)? = run(viewer, "batch.picks:file.export:to=out"), text.hasPrefix("Exported 4 picks to out · ") else {
            return XCTFail("those without a number wait for nothing")
        }
        let numbered = send(viewer, "batch.picks:file.export:to=out name={index}_{stem}")
        spin(0.3)
        XCTAssertNil(numbered.value)
        holdSweep(viewer, false)
        guard case .text? = wait(numbered) else { return XCTFail("not exported") }
        XCTAssertEqual(listing(out), ["1_s3.jpg", "2_s2.jpg", "3_s1.jpg", "4_s0.jpg", "s0.jpg", "s1.jpg", "s2.jpg", "s3.jpg"])
    }

    /// While the user's rename runs, a command that goes by names waits for its end and the listing after it, and is about its
    /// photo by the name that one has then. What goes by none does not wait. After a minute it is told what for.
    func testWhatGoesByNamesWaitsForARename() throws {
        let viewer = try makeViewer(toml: slots)
        _ = try openPicks(viewer)
        XCTAssertNotNil(names(wait(list(viewer, "picks"))))
        var gate = Gate(renames: true)
        viewer.perform(.batch(.picks, .rename("W{index}")))
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        viewer.commandPatience = 0.2
        let refusal = CommandAnswer.failed("Still renaming the picks: wait for it to finish")
        XCTAssertEqual(run(viewer, "batch.picks:file.copy:out"), refusal)
        XCTAssertEqual(wait(list(viewer, "picks")), refusal)
        XCTAssertEqual(run(viewer, "app.undo"), refusal, "in line for the rename, and out of it again")
        viewer.commandPatience = 60
        XCTAssertEqual(run(viewer, "nav.next"), .text(""), "on a photo it renames")
        let copy = send(viewer, "file.copy:out"), picks = list(viewer, "picks")
        spin(0.2)
        XCTAssertNil(copy.value)
        gate.open.signal()
        XCTAssertEqual(wait(copy), .text("Copied to out · ⌘Z"))
        XCTAssertEqual(run(viewer, "batch.picks:file.copy:out"), .text("Copied 4 of 5 picks to out · 1 already there · ⌘Z"))
        XCTAssertEqual(names(wait(picks)), (1...5).map { "W\($0).jpg" })
        XCTAssertEqual(listing(out), (1...5).map { "W\($0).jpg" })
        XCTAssertEqual(Set(listing(folder)), Set(names(viewer)), "the undo that was refused did nothing")

        gate = Gate(renames: true)
        viewer.perform(.rename("X"))
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        let other = send(viewer, "file.rename:Y")
        spin(0.1)
        XCTAssertNil(other.value)
        viewer.perform(.next)
        XCTAssertEqual(wait(other), .failed("Another photo came on screen first: nothing done"))
        viewer.perform(.previous)
        let trashed = send(viewer, "file.trash")
        spin(0.1)
        XCTAssertNil(trashed.value)
        gate.open.signal()
        XCTAssertEqual(wait(trashed), .text("Moved to Trash · ⌘Z"))
        XCTAssertEqual(listing(trash), ["X.jpg"])
    }

    /// The Trash of a pair fails while another pair is on its way there, which holds the folder's listing: until that is made,
    /// the photo that came back may lack its RAW (#229). A command that takes photos waits for it, where the key is refused, and
    /// then does its work with the RAW. An undo and the slideshow do not need it, and go ahead as their keys do.
    func testWhatTakesPhotosWaitsForTheListingOfOneThatCameBack() throws {
        let pair = ["img00.CR3", "img00.jpg"], last = ["img02.CR3", "img02.jpg"]
        let done: [(id: String, says: String, leaves: [String])] = [
            ("file.trash", "Moved to Trash with img00.CR3 · ⌘Z", last),
            ("file.copy:out", "Copied to out with img00.CR3 · ⌘Z", pair + last),
            ("file.rename:W", "Renamed to W.jpg with img00.CR3 · ⌘Z", ["W.CR3", "W.jpg"] + last),
            ("file.copy_picks:out", "Copied 1 pick to out · ⌘Z", pair + last),
            ("batch.picks:file.move:out", "Moved 1 pick to out · ⌘Z", last),
            ("meta.rate:3", "★★★", pair + ["img00.xmp"] + last + ["img02.xmp"]),  // the RAWs' own
        ]
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        defer { chmod(trash.path, 0o755) }
        for (id, says, leaves) in done {
            let viewer = try makeViewer(toml: slots + "[slideshow]\nshuffle = true\ninterval = 60\n[rating]\n"
                                        + "xmp = \(id == "meta.rate:3")\n")
            let urls = writeSequence(3)
            for url in urls { try Data("RAW".utf8).write(to: url.deletingPathExtension().appendingPathExtension("CR3")) }
            try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: urls[0])), to: urls[0])
            guard FileOperations.isPicked(urls[0]) else { throw XCTSkip("volume does not store Finder tags") }
            openAndWait(viewer, [urls[1]])
            XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img00.jpg"])
            let gate = Gate()
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { gate.reached == 1 })
            viewer.perform(.first)
            chmod(trash.path, 0o555)
            viewer.perform(.trash)
            XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot move img00.jpg to the Trash") == true },
                          toastText(viewer) ?? "-")
            chmod(trash.path, 0o755)
            viewer.perform(.last)
            viewer.perform(.flag("pick"))
            XCTAssertTrue(spin(20) { FileOperations.isPicked(urls[2]) })
            viewer.perform(.first)
            XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")

            viewer.commandPatience = 0.2
            XCTAssertEqual(run(viewer, id), .failed("Still busy with the last photo: wait for it to finish"), id)
            XCTAssertEqual(run(viewer, "view.slideshow"), .text("Slideshow: 60 s · shuffled · any key stops it"))
            XCTAssertEqual(run(viewer, "view.slideshow"), .text("Slideshow stopped"), "which would hold the listing for good")
            XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Tags"))
            XCTAssertFalse(FileOperations.isPicked(urls[2]))
            viewer.commandPatience = 60
            let answer = send(viewer, id)
            spin(0.2)
            XCTAssertNil(answer.value, id)
            gate.open.signal()
            XCTAssertEqual(wait(answer), .text(says), id)
            idle(viewer)
            XCTAssertTrue(spin(20) { self.listing(self.folder) == leaves }, "\(id): \(listing(folder))")
            viewer.close()
            for folder in [folder!, out, trash] {
                for name in listing(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// A slideshow holds the listing after a rename until it stops, and would show names that no file has: it waits as well.
    func testASlideshowWaitsForARename() throws {
        let viewer = try makeViewer(toml: "[slideshow]\nshuffle = true\ninterval = 60\n")
        openAndWait(viewer, [writeSequence(3)[0]])
        let gate = Gate(renames: true)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        let show = send(viewer, "view.slideshow")
        spin(0.1)
        XCTAssertNil(show.value)
        gate.open.signal()
        XCTAssertEqual(wait(show), .text("Slideshow: 60 s · shuffled · any key stops it"))
        XCTAssertEqual(Set(names(viewer)), ["W.jpg", "img01.jpg", "img02.jpg"])
    }

    /// An undo of the user's that waits for another is one more change of names: a command that goes by them waits for it, in
    /// place of `Still undoing the last change`.
    func testWhatGoesByNamesWaitsForTheUndosThatWait() throws {
        let viewer = try makeViewer(toml: slots)
        let urls = writeSequence(3)
        try Data("RAW".utf8).write(to: urls[1].deletingPathExtension().appendingPathExtension("CR3"))
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: urls[2])), to: urls[2])
        guard FileOperations.isPicked(urls[2]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[0]])
        XCTAssertEqual(run(viewer, "file.rename:X"), .text("Renamed to X.jpg · ⌘Z"))
        XCTAssertEqual(run(viewer, "nav.first"), .text(""))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        FileOperations.movesByCopying = true
        XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash with img01.CR3 · ⌘Z"))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        XCTAssertEqual(run(viewer, "file.rename:Y"), .text("Renamed to Y.jpg · ⌘Z"))
        idle(viewer)
        let restoring = Locked(false), go = DispatchSemaphore(value: 0)
        defer { go.signal() }
        FileOperations.afterCopyingForMove = { _ in
            FileOperations.afterCopyingForMove = nil
            restoring.mutate { $0 = true }
            _ = go.wait(timeout: .now() + 20)
        }
        for _ in 0..<3 { viewer.perform(.undo) }
        XCTAssertTrue(spin(20) { restoring.value }, "the pair does not come back")
        let undo = send(viewer, "app.undo"), copy = send(viewer, "batch.picks:file.copy:out"), all = list(viewer)
        spin(0.2)
        for answer in [undo, copy, all] { XCTAssertNil(answer.value) }
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), "Still undoing the last change: wait for it to finish", "and ends none that waits")
        go.signal()
        XCTAssertEqual(wait(undo), .failed("Nothing to undo"), "it came after the three")
        XCTAssertEqual(wait(copy), .text("Copied 1 pick to out · ⌘Z"))
        XCTAssertEqual(listing(out), ["img02.jpg"], "by the name it has now")
        XCTAssertEqual(names(wait(all)), ["img00.jpg", "img01.jpg", "img02.jpg"])
    }

    /// An undo sent while a rename runs waits in the line of the keys, and is answered with what it did, or why it did
    /// nothing: another action, another folder or a change that failed came before it.
    func testAnUndoThatWaitsForARenameIsAnswered() throws {
        let viewer = try makeViewer()
        let other = writeSequence(1, in: root.appendingPathComponent("other", isDirectory: true))[0]
        let urls = writeSequence(3)
        openAndWait(viewer, [urls[0]])
        /// The answers of `ids`, sent while the photo on screen is renamed to `name`, with what happens before that ends.
        func undoing(_ name: String, _ ids: [String] = ["app.undo", "app.redo"], _ meanwhile: () -> Void) -> [CommandAnswer?] {
            let gate = Gate(renames: true)
            viewer.perform(.rename(name))
            XCTAssertTrue(spin(20) { gate.reached == 1 }, name)
            let answers = ids.map { send(viewer, $0) }
            XCTAssertTrue(spin(10) { self.toastText(viewer) == "Redo waits for the last rename" }, name)
            for answer in answers { XCTAssertNil(answer.value, name) }
            meanwhile()
            gate.open.signal()
            defer { idle(viewer) }
            return answers.map(wait)
        }
        // One that finds nothing to undo ends none of those after it.
        XCTAssertEqual(undoing("W", ["app.undo", "app.undo", "app.redo"]) {},
                       [.text("Undo: Rename to W.jpg"), .failed("Nothing to undo"), .text("Redo: Rename to W.jpg")])
        XCTAssertEqual(listing(folder), ["W.jpg", "img01.jpg", "img02.jpg"])
        let superseded = CommandAnswer.failed("Another action came first: nothing done")
        // Sent once the files have their names, before they are listed by them: in that line too.
        let actions = try fileActions(viewer), onLate = actions.onLateResult
        var undo: Answer?
        actions.onLateResult = { [unowned self] result in
            actions.onLateResult = onLate
            onLate?(result)
            undo = send(viewer, "app.undo")
            spin(5) { self.toastText(viewer) == "Undo waits for the last rename" }
            viewer.perform(.rate(3))
        }
        viewer.perform(.rename("T"))
        XCTAssertTrue(spin(20) { undo != nil })
        XCTAssertEqual(wait(try XCTUnwrap(undo)), superseded)
        idle(viewer)
        XCTAssertEqual(undoing("X") { viewer.perform(.rate(3)) }, [superseded, superseded])
        XCTAssertEqual(listing(folder), ["X.jpg", "img01.jpg", "img02.jpg"])
        // Another file has that name: nothing is renamed, and the rename before it stays.
        FileOperations.beforeRenaming = nil
        let failed = CommandAnswer.failed("The change before it failed: nothing done")
        XCTAssertEqual(undoing("Y") { try? Data().write(to: self.folder.appendingPathComponent("Y.jpg")) }, [failed, failed])
        XCTAssertEqual(listing(folder), ["X.jpg", "Y.jpg", "img01.jpg", "img02.jpg"])
        // The window is closed, which ends no rename.
        XCTAssertEqual(undoing("Z") { viewer.window?.close() }, [.text("Undo: Rename to Z.jpg"), .text("Redo: Rename to Z.jpg")])
        openAndWait(viewer, [folder.appendingPathComponent("Z.jpg")])
        let elsewhere = CommandAnswer.failed("A folder was opened first: nothing done")
        XCTAssertEqual(undoing("V") { viewer.open([other]) }, [elsewhere, elsewhere])
    }

    /// What did half of it, or what no undo waits for, is an error for a script, and leaves the undo that waits: ⌘Z takes
    /// back the half. An undo that has to wait is one too.
    func testAFailureInPartLeavesTheUndosThatWait() throws {
        let viewer = try makeViewer()
        try Data("RAW".utf8).write(to: folder.appendingPathComponent("img03.CR3"))
        let urls = try openPicks(viewer)
        XCTAssertNotNil(names(wait(list(viewer, "picks"))))
        let before = listing(folder)
        XCTAssertEqual(chflags(urls[2].path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(urls[2].path, 0) }
        var gate = Gate(renames: true)
        let rename = send(viewer, "batch.picks:file.rename:W{index}")
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        viewer.perform(.undo)
        gate.open.signal()
        guard case .failed(let why)? = wait(rename) else { return XCTFail("a batch that left one out") }
        XCTAssertTrue(why.hasPrefix("Renamed 4 of 5 picks · "), why)
        XCTAssertTrue(spin(20) { self.listing(self.folder) == before }, "\(listing(folder))")
        idle(viewer)
        XCTAssertEqual(toastText(viewer), "Undo: Rename 4 photos")

        // The copy of another photo that began before the rename fails while the undo waits for that.
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o555])
        gate = Gate(renames: true)
        let copy = send(viewer, "file.copy:ask")
        try fileActions(viewer).pickDestination = { _ in nil }
        XCTAssertEqual(wait(copy), .cancelled)
        viewer.perform(.next)
        viewer.perform(.copy(locked.path))
        viewer.perform(.previous)
        viewer.perform(.rename("W"))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy") == true }, toastText(viewer) ?? "-")
        gate.open.signal()
        XCTAssertTrue(spin(20) { self.toastText(viewer) == "Undo: Rename to W.jpg" }, toastText(viewer) ?? "-")
        idle(viewer)
        XCTAssertEqual(listing(folder), before)

        // An undo does wait for the copy of a photo with its RAW, which it may have been meant for: it goes with that one.
        gate = Gate(renames: true)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        for _ in 0..<3 { viewer.perform(.next) }
        XCTAssertEqual(viewer.pipeline.currentFile?.companions, ["img03.CR3"])
        viewer.perform(.copy(locked.path))
        viewer.perform(.undo)
        XCTAssertTrue(spin(20) { self.toastText(viewer)?.hasPrefix("Cannot copy") == true }, toastText(viewer) ?? "-")
        gate.open.signal()
        idle(viewer)
        XCTAssertTrue(listing(folder).contains("W.jpg"), "\(listing(folder))")
    }

    /// A rename waits for another one, and is refused while anything else changes files: a photo that goes with its RAW, the
    /// undo of a batch.
    func testARenameWhileAnotherChangeRunsIsAnError() throws {
        let viewer = try makeViewer(toml: slots)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("RAW".utf8).write(to: folder.appendingPathComponent("img00.CR3"))
        _ = try openPicks(viewer)
        XCTAssertNotNil(names(wait(list(viewer, "picks"))))
        FileOperations.movesByCopying = true
        let go = DispatchSemaphore(value: 0)
        defer { go.signal() }
        /// `id`, held while it moves its first file.
        func hold(_ id: String) -> Answer {
            let moving = Locked(false)
            FileOperations.afterCopyingForMove = { _ in
                FileOperations.afterCopyingForMove = nil
                moving.mutate { $0 = true }
                _ = go.wait(timeout: .now() + 20)
            }
            let answer = send(viewer, id)
            XCTAssertTrue(spin(20) { moving.value }, id)
            return answer
        }
        for (id, busy, end) in [
            ("file.move:out", "Still busy with the last photo: wait for it to finish", "Moved to out · ⌘Z"),
            ("app.undo", "Still undoing the last change: wait for it to finish", "Undo: Move 5 photos to out"),
        ] {
            if id == "app.undo" { XCTAssertEqual(run(viewer, "batch.picks:file.move:out"), .text("Moved 5 picks to out · ⌘Z")) }
            let answer = hold(id), before = listing(folder)
            XCTAssertEqual(run(viewer, "file.rename:X"), .failed(busy))
            XCTAssertEqual(run(viewer, "batch.picks:file.rename:X{index}"), .failed(busy))
            XCTAssertEqual(listing(folder), before, id)
            XCTAssertNil(answer.value, id)
            go.signal()
            XCTAssertEqual(wait(answer), .text(end))
            idle(viewer)
        }
        XCTAssertEqual(listing(folder), (1..<8).map { "img0\($0).jpg" })
    }

    /// A move that ends as a copy, since another app saved a new version of the photo meanwhile, has not moved it.
    func testAMoveThatLeavesThePhotoIsAnError() throws {
        let viewer = try makeViewer(toml: slots)
        let urls = writeSequence(4)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("RAW".utf8).write(to: folder.appendingPathComponent("img02.CR3"))
        openAndWait(viewer, [urls[0]])
        FileOperations.movesByCopying = true
        FileOperations.afterCopyingForMove = { [unowned self] source in
            if source.pathExtension == "jpg" { atomicallyReplace(source, width: 300, height: 200, gray: 0.9, type: .jpeg) }
        }
        for k in [0, 2] {  // alone, and with its RAW
            let name = urls[k].lastPathComponent
            openAndWait(viewer, [urls[k]])
            XCTAssertEqual(run(viewer, "file.move:out"),
                           .failed("\(name) changed during the move: copied to out, original left as it is · ⌘Z"))
            idle(viewer)
            XCTAssertTrue(listing(folder).contains(name) && listing(out).contains(name), "\(listing(folder)), \(listing(out))")
        }
    }

    /// A photo that goes, or comes back, without its RAW is half of a move: an error that says so.
    func testACompanionLeftBehindIsAnError() throws {
        let viewer = try makeViewer(toml: slots)
        let urls = writeSequence(2)
        let raw = folder.appendingPathComponent("img00.CR3"), moved = out.appendingPathComponent("img00.CR3")
        try Data("RAW".utf8).write(to: raw)
        defer { for url in [raw, moved] { chflags(url.path, 0) } }
        openAndWait(viewer, [urls[0]])
        XCTAssertEqual(chflags(raw.path, UInt32(UF_IMMUTABLE)), 0)
        guard case .failed(let why)? = run(viewer, "file.move:out") else { return XCTFail("the RAW cannot go") }
        XCTAssertTrue(why.contains("img00.CR3"), why)
        XCTAssertEqual(listing(out), ["img00.jpg"])
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Move to out"))
        chflags(raw.path, 0)

        openAndWait(viewer, [urls[0]])  // listed again: the pair is one photo
        guard case .text? = run(viewer, "file.move:out") else { return XCTFail("both go") }
        XCTAssertEqual(listing(out), ["img00.CR3", "img00.jpg"])
        XCTAssertEqual(chflags(moved.path, UInt32(UF_IMMUTABLE)), 0)
        guard case .failed(let left)? = run(viewer, "app.undo") else { return XCTFail("the RAW cannot come back") }
        XCTAssertTrue(left.hasPrefix("Undo: ") && left.contains("img00.CR3"), left)
        XCTAssertEqual(listing(out), ["img00.CR3"])
    }

    /// A RAW that keeps its name is told, and the rename is done. One that leaves the photo split is an error, and the undo that
    /// waits puts the photo together.
    func testARenameThatSplitsAPhotoIsAnError() throws {
        let viewer = try makeViewer()
        let raw = folder.appendingPathComponent("img00.CR3")
        let urls = writeSequence(2)
        try Data("RAW".utf8).write(to: raw)
        openAndWait(viewer, urls)  // as files: no listing pairs them
        XCTAssertEqual(run(viewer, "file.rename:W"), .text("Renamed to W.jpg · ⌘Z · img00.CR3 keeps its name"))
        XCTAssertEqual(run(viewer, "app.undo"), .text("Undo: Rename to W.jpg"))

        openAndWait(viewer, [urls[0]])
        let locked = [folder.appendingPathComponent("W.jpg"), raw]
        defer { for url in locked + [urls[0]] { chflags(url.path, 0) } }
        FileOperations.beforeRenaming = { url, _ in
            guard url.lastPathComponent == raw.lastPathComponent else { return }
            FileOperations.beforeRenaming = nil
            for url in locked { chflags(url.path, UInt32(UF_IMMUTABLE)) }
        }
        // The undo pressed while it runs comes after the listing, once the files are free.
        let onLate = try fileActions(viewer).onLateResult
        try fileActions(viewer).onLateResult = {
            for url in locked { chflags(url.path, 0) }
            onLate?($0)
        }
        let rename = send(viewer, "file.rename:W")
        // In the turn that began it: a Mac that stops for a moment begins and ends it before `spin` looks again.
        asSoonAs({ viewer.isRunningFileOperation }) { viewer.perform(.undo) }
        guard case .failed(let why)? = wait(rename) else { return XCTFail("the photo is split") }
        XCTAssertTrue(why.contains("img00.jpg is split"), why)
        XCTAssertTrue(spin(20) { self.listing(self.folder) == ["img00.CR3", "img00.jpg", "img01.jpg"] }, "\(listing(folder))")
        idle(viewer)
    }

    /// A zoom that waits for the faces of a photo that a rename gives another name asks for them again, by that one: its
    /// command is answered once it has zoomed.
    func testAZoomThatWaitsThroughARenameIsAnswered() throws {
        let viewer = try makeViewer()
        let read = DispatchSemaphore(value: 0), reads = Locked<[String]>([])
        defer { for _ in 0..<3 { read.signal() } }
        viewer.readAFPoint = { url in
            reads.mutate { $0.append(url.lastPathComponent) }
            if reads.value.count == 1 { _ = read.wait(timeout: .now() + 20) }
            return CGRect(x: 0.4, y: 0.4, width: 0.05, height: 0.05)
        }
        openAndWait(viewer, [writeSequence(2, width: 3000, height: 2000)[0]])
        let gate = Gate(renames: true)
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(20) { gate.reached == 1 })
        let zoom = send(viewer, "zoom.af_point")
        XCTAssertTrue(spin(10) { reads.value.count == 1 }, "a zoom does not wait for the rename")
        gate.open.signal()
        XCTAssertEqual(wait(zoom), .text("AF point"))
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "W.jpg")
        XCTAssertTrue(renderer(viewer).isZoomedBeyondFit)
    }

    /// A command is about the photo that was on screen, never about another one that got its name: here the user renames it,
    /// steps to the other photo and gives that one the name the first had, faster than the command is looked at.
    func testACommandIsNotAboutAnotherPhotoThatGotTheName() throws {
        let viewer = try makeViewer(toml: slots)
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 300, height: 200, gray: 0.2)])
        writeImage(folder.appendingPathComponent("b.jpg"), width: 300, height: 200, gray: 0.8)
        XCTAssertTrue(spin(20) { self.names(viewer).count == 2 })
        for round in 0..<12 {
            let shown = try XCTUnwrap(viewer.pipeline.currentFile), photo = try Data(contentsOf: shown.url)
            XCTAssertEqual(shown.name, "a.jpg")
            viewer.perform(.rename("n\(round)"))
            let copy = send(viewer, "file.copy:out")
            XCTAssertTrue(spin(20) { self.names(viewer).contains("n\(round).jpg") })
            viewer.perform(viewer.pipeline.index == 0 ? .last : .first)
            viewer.perform(.rename("a"))
            guard let answer = wait(copy) else { return XCTFail("no answer") }
            idle(viewer)
            if answer != .failed("Another photo came on screen first: nothing done") {
                XCTAssertEqual(answer, .text("Copied to out · ⌘Z"))
            }
            for name in listing(out) {
                XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(name)), photo, "round \(round): the other photo went out")
                try FileManager.default.removeItem(at: out.appendingPathComponent(name))
            }
            if viewer.pipeline.currentFile?.name != "a.jpg" { viewer.perform(viewer.pipeline.index == 0 ? .last : .first) }
        }
    }

    /// While a menu is open nothing runs: it was opened on the photo on screen, and its Move to Trash means that one.
    func testNoCommandRunsWhileAMenuIsOpen() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeSequence(3)[0]])
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        func trackMenu(_ seconds: TimeInterval) {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end { RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.01)) }
        }
        let next = send(viewer, "nav.next")
        trackMenu(0.2)
        XCTAssertNil(next.value)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg")
        XCTAssertEqual(wait(next), .text(""), "once it is closed")
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img02.jpg")
        viewer.commandPatience = 0.1
        let previous = send(viewer, "nav.prev")
        trackMenu(0.3)
        XCTAssertEqual(previous.value, .failed("A menu of Peekaboo is open: close it first"))
    }

    // MARK: The app

    private func commandDescription(_ name: String, _ named: String, _ code: String) throws -> NSScriptCommandDescription {
        try XCTUnwrap(NSScriptCommandDescription(suiteName: "Peekaboo Suite", commandName: name, dictionary: [
            "CommandClass": named, "AppleEventClassCode": "Pkbo", "AppleEventCode": code,
        ]))
    }

    /// `run action` as Cocoa Scripting makes and performs it, without an Apple event to reply to.
    private func performCommand(_ id: String) throws -> RunActionCommand {
        let command = RunActionCommand(commandDescription: try commandDescription("run action", "PeekabooRunAction", "RunA"))
        command.directParameter = id
        _ = command.performDefaultImplementation()
        return command
    }

    /// Before the viewer is there (Peekaboo installs itself) a command is answered, and so is one that still waits when the
    /// app quits.
    func testACommandAtLaunchAndAtQuitIsAnswered() throws {
        let previous = NSApp.delegate
        defer { NSApp.delegate = previous }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        NSApp.delegate = delegate
        let early = try performCommand("nav.next")
        XCTAssertEqual(early.scriptErrorNumber, errAEEventFailed)
        XCTAssertEqual(early.scriptErrorString, "Peekaboo is not ready")

        let urls = writeSequence(2)
        delegate.application(NSApp, open: [urls[0]])
        let viewer = try XCTUnwrap(delegate.commandedViewer)
        let next = try performCommand("nav.next")
        XCTAssertTrue(spin(10) { viewer.pipeline.currentFile?.name == "img01.jpg" })
        XCTAssertEqual(next.scriptErrorNumber, 0)
        let held = DispatchQueue(label: "peekaboo.tests.picks")
        viewer.picksReadQueue = held
        held.suspend()
        defer { held.resume() }
        delegate.application(NSApp, open: [writeSequence(2, in: root.appendingPathComponent("other"))[0]])
        let waiting = try performCommand("nav.next")
        spin(0.2)
        XCTAssertEqual(waiting.scriptErrorNumber, 0, "it waits for the tags")
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(waiting.scriptErrorNumber, errAEEventFailed)
        XCTAssertEqual(waiting.scriptErrorString, "Peekaboo quit before it ended")
        XCTAssertEqual(next.scriptErrorNumber, 0, "answered before")
    }

    /// AppleScript's `open POSIX file "/…/Wedding"` comes without the slash that says it is a folder.
    func testAFolderWithoutItsSlashOpensAsAFolder() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        writeSequence(3)
        let folder = URL(fileURLWithPath: self.folder.path, isDirectory: false)
        XCTAssertFalse(folder.hasDirectoryPath)
        delegate.application(NSApp, open: [folder])
        let viewer = try XCTUnwrap(delegate.commandedViewer)
        XCTAssertEqual(names(wait(list(viewer))), ["img00.jpg", "img01.jpg", "img02.jpg"])
        XCTAssertNil(hudMessage(viewer))
    }

    /// So does one whose name is a photo's (`Smith.RAW`), with the folder it is in open or not: what a script does next is
    /// about its photos, never about the folder itself or the photos beside it.
    func testAFolderNamedAsAPhotoOpensAsAFolder() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        func flag(_ flag: String, _ url: URL) throws {
            try FileOperations.write(FileOperations.flag(flag, in: FileOperations.tags(of: url)), to: url)
        }
        try flag("pick", writeSequence(3)[1])
        for (name, prefix) in [("Smith.RAW", "s"), ("Trip.jpg", "t")] {
            let named = folder.appendingPathComponent(name, isDirectory: true)
            let urls = writeSequence(4, in: named, prefix: prefix)
            try flag("pick", urls[0])
            try flag("reject", urls[1])
            let url = URL(fileURLWithPath: named.path, isDirectory: false)
            XCTAssertFalse(url.hasDirectoryPath)
            delegate.application(NSApp, open: [url])
            let viewer = try XCTUnwrap(delegate.commandedViewer)
            viewer.confirm = { _, _, _ in true }
            XCTAssertEqual(names(wait(list(viewer))), urls.map(\.lastPathComponent))
            XCTAssertEqual(run(viewer, "file.trash_rejects"), .text("Moved 1 reject to the Trash · ⌘Z"))
            XCTAssertEqual(run(viewer, "batch.picks:file.trash"), .text("Moved 1 pick to the Trash · ⌘Z"))
            XCTAssertEqual(run(viewer, "file.trash"), .text("Moved to Trash · ⌘Z"))
            XCTAssertEqual(listing(trash), ["00", "01", "02"].map { "\(prefix)\($0).jpg" })
            XCTAssertEqual(listing(folder), ["img00.jpg", "img01.jpg", "img02.jpg", name].sorted())
            try FileManager.default.removeItem(at: trash)
            try FileManager.default.removeItem(at: named)
            delegate.application(NSApp, open: [folder])  // the next one is in the folder that is open
            XCTAssertEqual(names(wait(list(viewer)))?.count, 3)
        }
    }

    /// A folder that is not there (a typo, a card pulled out) is one that does not list, alone and beside another: nothing
    /// happens to the photos of the folder it would be in, and no list is without it. A photo that is not there has its
    /// folder browsed.
    func testAFolderThatIsNotThereIsAnError() throws { try openMissingFolders(recursive: true) }

    /// The same with `[general] recursive = false`, where another listing opens the folder.
    func testAFolderThatIsNotThereIsAnErrorWithoutSubfolders() throws { try openMissingFolders(recursive: false) }

    private func openMissingFolders(recursive: Bool) throws {
        let delegate = try makeDelegate(toml: "[general]\nrecursive = \(recursive)\n")
        self.delegate = delegate
        let urls = writeSequence(3)
        try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: urls[1])), to: urls[1])
        let gone = URL(fileURLWithPath: folder.path + "/Weding", isDirectory: false)
        XCTAssertFalse(gone.hasDirectoryPath)
        delegate.application(NSApp, open: [gone])
        let viewer = try XCTUnwrap(delegate.commandedViewer)
        viewer.confirm = { _, _, _ in true }
        let refusal = CommandAnswer.failed("Peekaboo cannot read “Weding”\nNo such file or directory")
        XCTAssertEqual(wait(list(viewer)), refusal)
        XCTAssertEqual(hudMessage(viewer), "Peekaboo cannot read “Weding”\nNo such file or directory")
        for id in ["batch.picks:file.trash", "file.trash", "nav.next"] { XCTAssertEqual(run(viewer, id), refusal, id) }
        let card = folder.appendingPathComponent("Card", isDirectory: true)
        writeSequence(1, in: card)
        for photos in [1, 0] {  // as it is, and once it has gone
            if photos == 0 { try FileManager.default.removeItem(at: card) }
            delegate.application(NSApp, open: [card])
            XCTAssertEqual(names(wait(list(viewer)))?.count, photos == 0 ? nil : 1)
        }
        XCTAssertEqual(run(viewer, "batch.picks:file.trash"),
                       .failed("Peekaboo cannot read “Card”\nNo such file or directory"))
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(2, in: other, prefix: "o")
        delegate.application(NSApp, open: [URL(fileURLWithPath: other.path, isDirectory: false), gone])
        XCTAssertEqual(wait(list(viewer)), refusal)
        XCTAssertEqual(names(viewer), ["o00.jpg", "o01.jpg"], "browsed all the same")
        XCTAssertEqual(listing(folder).count, 3)
        XCTAssertEqual(listing(trash), [])

        let photo = folder.appendingPathComponent("gone.jpg")
        delegate.application(NSApp, open: [photo])
        XCTAssertEqual(names(wait(list(viewer, "picks"))), ["img01.jpg"])
        // Opened with others it is one of them. A folder that goes away once it is listed keeps its photos. The list says
        // what the window has.
        delegate.application(NSApp, open: [other, photo])
        XCTAssertEqual(names(wait(list(viewer))), ["o00.jpg", "o01.jpg", "gone.jpg"])
        try FileManager.default.moveItem(at: other, to: root.appendingPathComponent("elsewhere"))
        spin(0.3)
        XCTAssertEqual(names(wait(list(viewer))), ["o00.jpg", "o01.jpg", "gone.jpg"])
        XCTAssertEqual(names(viewer), ["o00.jpg", "o01.jpg", "gone.jpg"])
    }

    /// Every open of a script is one, the same photo again within a second too: the action after it is about that photo.
    func testTheSameOpenAgainBringsItsPhotoBack() throws {
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        let urls = writeSequence(4)
        delegate.application(NSApp, open: [urls[0]])
        let viewer = try XCTUnwrap(delegate.commandedViewer)
        XCTAssertEqual(run(viewer, "nav.next"), .text(""))
        for _ in 0..<2 {
            delegate.application(NSApp, open: [urls[0]])
            _ = run(viewer, "file.trash")
        }
        XCTAssertEqual(listing(trash), ["img00.jpg"], "the second time it was gone")
    }

    /// The repository this test file is in.
    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Info.plist names the dictionary, the app task puts it in the bundle, and the classes it names are there.
    func testTheDictionaryNamesTheClasses() throws {
        let resources = repository.appendingPathComponent("Resources")
        guard let sdef = try? XMLDocument(contentsOf: resources.appendingPathComponent("Peekaboo.sdef")) else {
            throw XCTSkip("no sources in \(repository.path)")
        }
        var classes: [String: AnyClass] = [:]
        for command in try sdef.nodes(forXPath: "//command") {
            let name = try XCTUnwrap(command.nodes(forXPath: "@name").first?.stringValue)
            let named = try XCTUnwrap(command.nodes(forXPath: "cocoa/@class").first?.stringValue)
            classes[name] = NSClassFromString(named)
        }
        XCTAssertTrue(classes["run action"] == RunActionCommand.self)
        XCTAssertTrue(classes["list photos"] == ListPhotosCommand.self)
        XCTAssertEqual(try sdef.nodes(forXPath: "//command/@code").map(\.stringValue), ["PkboRunA", "PkboList"])
        let info = try XCTUnwrap(NSDictionary(contentsOf: resources.appendingPathComponent("Info.plist")))
        XCTAssertEqual(info["NSAppleScriptEnabled"] as? Bool, true)
        XCTAssertEqual(info["OSAScriptingDefinition"] as? String, "Peekaboo.sdef")
        let task = try String(contentsOf: repository.appendingPathComponent(".mise/tasks/app"), encoding: .utf8)
        XCTAssertTrue(task.contains(#"cp Resources/Peekaboo.sdef "$APP/Contents/Resources/Peekaboo.sdef""#))
    }

    /// `peekaboo --run` sends each id by itself, as it is, and stops at the first that fails; `--list` sends its one filter,
    /// an empty one too, which is an error and never every photo.
    func testTheLauncherSendsActionsAndFilters() throws {
        let launcher = repository.appendingPathComponent("Resources/peekaboo")
        guard FileManager.default.fileExists(atPath: launcher.path) else { throw XCTSkip("no launcher in \(repository.path)") }
        let bin = root.appendingPathComponent("bin"), log = root.appendingPathComponent("sent.txt")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let standIn = """
            #!/bin/bash
            sent=() script= language=AppleScript
            while [ $# -gt 0 ]; do
              case "$1" in
                -l) language="$2"; shift ;;
                -e) script="$script$2 "; shift ;;
                --) shift; sent=("$@"); break ;;
              esac
              shift
            done
            case "$script" in *'«event PkboRunA»'*) kind=run ;; *listPhotos*) kind=list ;; *) kind=? ;; esac
            printf '%s' "$script" > "$LOG.script"
            printf '%s %s %d' "$kind" "$language" "${#sent[@]}" >> "$LOG"
            printf ' <%s>' "${sent[@]}" >> "$LOG"
            echo >> "$LOG"
            case "${sent[0]-}" in fails*) echo "No picks" >&2; exit 1 ;; esac
            """
        for tool in ["osascript", "open"] {
            let url = bin.appendingPathComponent(tool)
            try Data((tool == "open" ? "#!/bin/bash\necho \"open $*\" >> \"$LOG\"\n" : standIn).utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        func launch(_ arguments: [String]) throws -> (status: Int32, sent: String, said: String) {
            try? FileManager.default.removeItem(at: log)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [launcher.path] + arguments
            process.environment = ["PATH": "\(bin.path):/usr/bin:/bin", "LOG": log.path]
            process.standardError = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let said = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, (try? String(contentsOf: log, encoding: .utf8)) ?? "",
                    String(decoding: said, as: UTF8.self))
        }
        var result = try launch(["--run", "meta.rate:5", "batch.picks:file.copy:my album", "fails", "nav.next"])
        XCTAssertEqual(result.sent, """
            run AppleScript 1 <meta.rate:5>
            run AppleScript 1 <batch.picks:file.copy:my album>
            run AppleScript 1 <fails>

            """)
        XCTAssertEqual(result.status, 1)
        result = try launch(["--run", "nav.next"])
        XCTAssertEqual(result.status, 0)
        result = try launch(["--list"])
        XCTAssertEqual(result.sent, "list JavaScript 0 <>\n")
        result = try launch(["--list", "rating:4,label:red"])
        XCTAssertEqual(result.sent, "list JavaScript 1 <rating:4,label:red>\n")
        result = try launch(["--list", ""])
        XCTAssertEqual(result.sent, "list JavaScript 1 <>\n")
        // Its script, with a stand-in for the app: the filter as it is, an empty one included, and a path per line.
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
            var asked = [], photos = []
            function Application(id) { return { listPhotos: (options) => { asked.push([id, options]); return photos } } }
            """)
        context.evaluateScript(try String(contentsOf: URL(fileURLWithPath: log.path + ".script"), encoding: .utf8))
        XCTAssertEqual(context.evaluateScript("run([]) === undefined && run(['']) === undefined")?.toBool(), true, "no photo, no line")
        context.evaluateScript("photos = ['/a b.jpg', '/c.jpg']")
        XCTAssertEqual(context.evaluateScript("run(['picks'])")?.toString(), "/a b.jpg\n/c.jpg")
        // A path with a line break would read as two photos, one of them not listed at all.
        let split = context.evaluateScript("""
            photos = ['/c.jpg', '/a\\n/b.jpg'], (() => { try { return run(['picks']) } catch (error) { return 'refused: ' + error.message } })()
            """)
        XCTAssertEqual(split?.toString(), #"refused: a line break in the path of a photo: "/a\n/b.jpg""#)
        XCTAssertEqual(context.evaluateScript("JSON.stringify(asked)")?.toString(),
                       #"[["com.thilllon.Peekaboo",{}],["com.thilllon.Peekaboo",{"filter":""}],"#
                       + #"["com.thilllon.Peekaboo",{"filter":"picks"}],["com.thilllon.Peekaboo",{"filter":"picks"}]]"#)
        for arguments in [["--run"], ["--list", "picks", "rating:4"]] {
            result = try launch(arguments)
            XCTAssertEqual(result.sent, "", "\(arguments)")
            XCTAssertEqual(result.status, 64)
        }
        for argument in ["--help", "-h"] {
            result = try launch([argument])
            XCTAssertEqual(result.sent, "", "help opens nothing")
            XCTAssertEqual(result.status, 0)
            for word in ["--run", "--list", "--version", "batch.picks:file.copy:album", "[slots]"] {
                XCTAssertTrue(result.said.contains(word), word)
            }
        }
        result = try launch(["/a folder"])
        XCTAssertEqual(result.sent, "open -a Peekaboo /a folder\n")
    }
}

/// ImageIO, but the file named `held` is neither probed nor decoded before `open`; or (`previewOnly`) only its preview
/// decodes, and every other tier fails after `open`.
private final class HeldDecoder: ImageDecoder, @unchecked Sendable {
    private let base = ImageIODecoder()
    private let held: String
    private let previewOnly: Bool
    private let gate = DispatchGroup()
    private let lock = NSLock()
    private var isOpen = false

    init(_ held: String, previewOnly: Bool = false) {
        self.held = held
        self.previewOnly = previewOnly
        gate.enter()
    }

    func open() {
        lock.withLock {
            if !isOpen { gate.leave() }
            isOpen = true
        }
    }

    private func pass(_ url: URL, _ tier: Tier?) throws {
        guard url.lastPathComponent == held, !previewOnly || !(tier == nil || tier == .preview) else { return }
        _ = gate.wait(timeout: .now() + 20)
        if previewOnly { throw DecodeError.unsupported("no sharp tier in this test") }
    }

    func probe(_ url: URL) throws -> ImageInfo {
        try pass(url, nil)
        return try base.probe(url)
    }

    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { base.lane(for: url, info: info, tier: tier) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
        -> DecodedImage {
        try pass(url, tier)
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: partial)
    }
}

/// The open panel of a test: it is never ordered in, only asked to come forward.
private final class OpenPanelStandIn: NSPanel {
    var timesBroughtForward = 0
    override func makeKeyAndOrderFront(_ sender: Any?) { timesBroughtForward += 1 }
}

/// A window nobody sees that never takes the keyboard.
final class HiddenPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: -30_000, y: -30_000, width: 10, height: 10), styleMask: .borderless,
                   backing: .buffered, defer: true)
        alphaValue = 0
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { false }
    override func center() {}
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
