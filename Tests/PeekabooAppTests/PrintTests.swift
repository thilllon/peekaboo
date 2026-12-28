import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Printing (#133) on a headless viewer: `file.print` and `batch.*:file.print`. No test shows the print panel or reaches a
/// printer: a headless viewer has neither, and `savePDF` alone runs a print, to a file in the test's folder.
final class PrintTests: ViewerTestCase {
    /// ImageIO, but a photo read for paper is noted, never on the main thread, and the one `held` waits until `open`, as does the
    /// viewer for the photo `late`; the viewer's own decodes take `delay` longer.
    private final class PaperDecoder: ImageDecoder, @unchecked Sendable {
        private let base = ImageIODecoder()
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var noted: [String] = []
        private var pools: Set<ObjectIdentifier> = []
        private var inFlight = 0
        private var overlaps = 0
        let held: String?, late: String?
        let delay: TimeInterval

        init(held: String? = nil, late: String? = nil, delay: TimeInterval = 0) {
            (self.held, self.late, self.delay) = (held, late, delay)
        }

        /// The photos read for paper, and how many of them beside a decode of the viewer's.
        var read: [String] { lock.withLock { noted } }
        var readBesideTheViewer: Int { lock.withLock { overlaps } }
        func read(into pool: PixelBufferPool) -> Bool { lock.withLock { pools.contains(ObjectIdentifier(pool)) } }
        func open() { gate.signal() }
        private func waitForOpen() {
            _ = gate.wait(timeout: .now() + 30)
            gate.signal()  // for the others that wait
        }

        func reduced(_ url: URL, longSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            XCTAssertFalse(Thread.isMainThread)
            lock.withLock {
                noted.append(url.lastPathComponent)
                pools.insert(ObjectIdentifier(pool))
                overlaps += inFlight > 0 ? 1 : 0
            }
            if url.lastPathComponent == held { waitForOpen() }
            return try base.reduced(url, longSide: longSide, pool: pool)
        }

        func probe(_ url: URL) throws -> ImageInfo {
            if url.lastPathComponent == late { waitForOpen() }
            return try base.probe(url)
        }
        func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { base.lane(for: url, info: info, tier: tier) }
        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
            try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil)
        }
        func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
            -> DecodedImage {
            let onLane = Thread.current.name?.hasPrefix("peekaboo.decode") == true
            if onLane {
                lock.withLock { inFlight += 1 }
                Thread.sleep(forTimeInterval: delay)
            }
            defer { if onLane { lock.withLock { inFlight -= 1 } } }
            if url.lastPathComponent == late { waitForOpen() }
            return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: partial)
        }
    }

    private var pdf: URL { root.appendingPathComponent("Page.pdf") }

    /// Runs `operation` as the panel's Save as PDF does, to `url`; the only place a test runs a print. `chosen`: the pages the
    /// panel would name.
    private func savePDF(_ operation: NSPrintOperation, _ pages: PrintPages, chosen: ClosedRange<Int>? = nil) {
        let url = pdf, info = operation.printInfo
        XCTAssertFalse(operation.showsProgressPanel, "a sheet on the window, which takes the menu's keys")
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        if let chosen {
            info.dictionary()[NSPrintInfo.AttributeKey.allPages] = false
            info.dictionary()[NSPrintInfo.AttributeKey.firstPage] = chosen.lowerBound
            info.dictionary()[NSPrintInfo.AttributeKey.lastPage] = chosen.upperBound
        }
        guard let window = viewer?.window else { return XCTFail("no window") }
        precondition(!operation.showsPrintPanel && info.jobDisposition == .save && url.path.hasPrefix(root.path),
                     "a test must not print")
        operation.runModal(for: window, delegate: pages,
                           didRun: #selector(PrintPages.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    /// The PDF has a page for each of `photos` (the numbers of `writeSequence`), in their order and each with its own gray, in
    /// the lower right quarter of the photo, past its mark.
    private func assertPages(are photos: [Int], line: UInt = #line) throws {
        let document = try XCTUnwrap(CGPDFDocument(pdf as CFURL), "no PDF", line: line)
        XCTAssertEqual(document.numberOfPages, photos.count, line: line)
        for (i, photo) in photos.enumerated() {
            let page = try XCTUnwrap(document.page(at: i + 1), line: line), box = page.getBoxRect(.mediaBox)
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            context.translateBy(x: -(box.midX + box.width / 4), y: -(box.midY - box.height / 16))
            context.drawPDFPage(page)
            let gray = Int(try XCTUnwrap(context.data).load(as: UInt8.self))
            XCTAssertEqual(Double(gray), (Double(photo % 10) / 10 + 0.05) * 255, accuracy: 4, "page \(i + 1)", line: line)
        }
    }

    /// Flag `urls` Pick; skips the test where the volume stores no tags.
    private func pick(_ urls: [URL]) throws {
        for url in urls { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard urls.allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
    }

    /// Five photos open on the first, 1, 2 and 4 picked; the folder's tags read.
    private func openPicks(_ viewer: ViewerWindowController) throws -> [URL] {
        let urls = writeSequence(5, width: 300, height: 200)
        try pick([1, 2, 4].map { urls[$0] })
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(30) {
            let picks: PickSet? = self.property(viewer, "picks"), listing: [ImageFile]? = self.property(viewer, "picksListing")
            return picks?.isReading == false && listing?.isEmpty == false
        }, "the folder's tags were not read")
        return urls
    }

    private func waitForTheEnd(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(60) { !viewer.isRunningFileOperation }, "the print did not end", line: line)
        let actions: FileActions? = property(viewer, "fileActionsMade")
        XCTAssertNil(actions?.busyBatch, line: line)
    }

    private let picks = Action.batch(.picks, .print)

    /// The menu item of `action` is enabled.
    private func can(_ viewer: ViewerWindowController, _ action: Action) -> Bool {
        viewer.canPerform(action, plainKeyEquivalent: false)
    }

    /// Runs `action` and gives what it would show in the print panel, which is cancelled.
    private func asked(_ viewer: ViewerWindowController, _ action: Action) -> (operation: NSPrintOperation, pages: PrintPages)? {
        var asked: (NSPrintOperation, PrintPages)?
        viewer.answerPrint = { operation, pages in
            asked = (operation, pages)
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        viewer.perform(action)
        waitForTheEnd(viewer)
        return asked
    }

    // MARK: What is printed

    /// The photo on screen as it is turned there; right after a step the next one, not turned as the one before. A pick is
    /// turned too when it is the photo on screen, the others are not.
    func testPrintIsOfThePhotoOnScreen() throws {
        let decoder = PaperDecoder(late: "img02.jpg"), viewer = try makeViewer(decoder: decoder), urls = try openPicks(viewer)
        viewer.perform(.next)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "img01.jpg" })
        viewer.perform(.rotateClockwise)
        var print = try XCTUnwrap(asked(viewer, .print))
        XCTAssertEqual(print.pages.photos.map(\.url), [urls[1]])
        XCTAssertEqual(print.pages.photos.map(\.turn), [.right])
        XCTAssertEqual(print.operation.jobTitle, "img01")
        print = try XCTUnwrap(asked(viewer, picks))
        XCTAssertEqual(print.pages.photos.map(\.url), [1, 2, 4].map { urls[$0] })
        XCTAssertEqual(print.pages.photos.map(\.turn), [.right, .up, .up])
        XCTAssertEqual(print.operation.jobTitle, "images", "the folder's name")
        viewer.perform(.next)
        XCTAssertEqual(viewer.displayedFile?.name, "img01.jpg", "the photo before is still on screen")
        print = try XCTUnwrap(asked(viewer, .print))
        decoder.open()
        XCTAssertEqual(print.pages.photos.map(\.url), [urls[2]])
        XCTAssertEqual(print.pages.photos.map(\.turn), [.up], "turned as the photo before")
    }

    /// One photo prints on paper on its side when it is a landscape one as it is turned on screen; several do not turn it.
    func testALandscapePhotoGetsALandscapePage() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        func orientation(_ action: Action) throws -> NSPrintInfo.PaperOrientation {
            let info = try XCTUnwrap(asked(viewer, action)).operation.printInfo
            XCTAssertEqual(info.paperSize.width > info.paperSize.height, info.orientation == .landscape)
            return info.orientation
        }
        XCTAssertEqual(try orientation(.print), .landscape)
        XCTAssertEqual(try orientation(picks), .portrait)
        viewer.perform(.rotateClockwise)
        XCTAssertEqual(try orientation(.print), .portrait)
    }

    /// Off the main thread, a page each, in their order; the toasts tell how far it is and what it made.
    func testPicksBecomeAPDFInTheBackground() throws {
        let viewer = try makeViewer(), begun = Locked<[Bool]>([])
        _ = try openPicks(viewer)
        viewer.answerPrint = { operation, pages in
            let onBegin = pages.onBegin, onPage = pages.onPage
            pages.onBegin = { begun.mutate { $0.append(Thread.isMainThread) }; onBegin($0) }
            pages.onPage = { page in begun.mutate { $0.append(Thread.isMainThread) }; onPage(page) }
            self.savePDF(operation, pages)
        }
        viewer.perform(picks)
        XCTAssertTrue(viewer.isRunningFileOperation)
        waitForTheEnd(viewer)
        XCTAssertEqual(begun.value, [false, false, false, false], "on the main thread")
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 3 pages")
        try assertPages(are: [1, 2, 4])
        XCTAssertTrue(PrintPages.isWhole(pdf))
    }

    /// The photos of a filter, and 25 pages: none stays blank.
    func testEveryFilteredPhotoIsOnAPage() throws {
        let viewer = try makeViewer(), urls = writeSequence(26, width: 300, height: 200)
        try pick([urls[25]])
        openAndWait(viewer, [urls[0]])
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(.filter("unflagged"))
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 25 }, "not filtered: \(toastText(viewer) ?? "")")
        viewer.perform(.batch(.filtered, .print))
        waitForTheEnd(viewer)
        try assertPages(are: Array(0..<25))
    }

    /// The panel's range of pages: only its photos are read.
    func testOnlyTheChosenPagesAreDrawn() throws {
        let decoder = PaperDecoder(), viewer = try makeViewer(decoder: decoder)
        _ = try openPicks(viewer)
        viewer.answerPrint = { self.savePDF($0, $1, chosen: 2...3) }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        XCTAssertEqual(decoder.read, ["img02.jpg", "img04.jpg"])
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 2 pages")
        try assertPages(are: [2, 4])
    }

    // MARK: How it ends

    /// Prints the picks and calls `act` while the photo `held` is read.
    private func stopping(while held: String, line: UInt = #line, _ act: (ViewerWindowController) -> Void) throws {
        let decoder = PaperDecoder(held: held), viewer = try makeViewer(decoder: decoder)
        _ = try openPicks(viewer)
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { decoder.read.contains(held) }, "\(held) was not read", line: line)
        act(viewer)
        decoder.open()
        waitForTheEnd(viewer, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdf.path), "a stopped print left its PDF", line: line)
        XCTAssertEqual(toastText(viewer), "Printing stopped", line: line)
    }

    func testEscLeavesNoFile() throws {
        try stopping(while: "img02.jpg") { viewer in
            XCTAssertTrue(spin(30) { self.toastText(viewer) == "Printing page 2 of 3…" }, toastText(viewer) ?? "no toast")
            viewer.perform(.escape)
            XCTAssertEqual(toastText(viewer), "Stopping…")
        }
    }

    /// Its page would be the last, after which nothing looks whether to stop.
    func testEscDuringTheLastPhotoLeavesNoFile() throws {
        try stopping(while: "img04.jpg") { $0.perform(.escape) }
    }

    /// A quit waits for the print to stop, which needs nothing of the main thread.
    func testAQuitStopsThePrint() throws {
        try stopping(while: "img01.jpg") { viewer in
            let ended = DispatchSemaphore(value: 0)
            XCTAssertTrue(viewer.stopFileOperationsForQuit { ended.signal() })
            (viewer.pipeline.decoder as? PaperDecoder)?.open()
            XCTAssertEqual(ended.wait(timeout: .now() + 30), .success, "the quit waits for ever")
        }
    }

    /// A photo that the viewer keeps from being read (its own decodes come first) is not waited for once Esc was pressed.
    func testEscDoesNotWaitForTheViewer() throws {
        let decoder = PaperDecoder(), viewer = try makeViewer(decoder: decoder)
        _ = try openPicks(viewer)
        viewer.pipeline.holdsIdleWork = true
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { self.toastText(viewer) == "Printing page 1 of 3…" })
        viewer.perform(.escape)
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Printing stopped")
        XCTAssertEqual(decoder.read, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdf.path))
    }

    /// Cancelled in the panel, as every print of a headless viewer that a test does not answer: nothing is said, and the next
    /// print can start.
    func testCancelSaysNothing() throws {
        let viewer = try makeViewer(), urls = writeSequence(2, width: 300, height: 200)
        openAndWait(viewer, [urls[0]])
        for _ in 0..<2 {
            viewer.perform(.print)
            waitForTheEnd(viewer)
            XCTAssertNil(toastText(viewer))
        }
        XCTAssertNotNil(asked(viewer, .print))
    }

    /// A photo that went meanwhile is a grey box, and the toast names it.
    func testAPhotoThatIsGoneIsNamed() throws {
        let viewer = try makeViewer(), urls = try openPicks(viewer)
        viewer.answerPrint = { operation, pages in
            for url in [urls[2], urls[4]] { XCTAssertEqual(unlink(url.path), 0) }
            self.savePDF(operation, pages)
        }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 3 pages · 2 photos could not be read: img02.jpg (+1 more)")
        XCTAssertEqual(try XCTUnwrap(CGPDFDocument(pdf as CFURL)).numberOfPages, 3)
    }

    /// The folder is gone (a card pulled out): the print ends there, rather than fill the paper with grey boxes.
    func testAFolderThatIsGoneStopsThePrint() throws {
        let decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(decoder: decoder)
        _ = try openPicks(viewer)
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { decoder.read.contains("img02.jpg") })
        try FileManager.default.removeItem(at: folder)
        decoder.open()
        waitForTheEnd(viewer)
        XCTAssertEqual(decoder.read, ["img01.jpg", "img02.jpg"])
        XCTAssertEqual(toastText(viewer), "Printing stopped: images is no longer there")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdf.path))
    }

    /// AppKit calls a PDF that a full disk cut short a success: one that ends too early, or lacks bytes in the middle, is not
    /// whole, and the toast says so in its place.
    func testADamagedPDFIsNoticed() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        let whole = try Data(contentsOf: pdf)
        XCTAssertTrue(PrintPages.isWhole(pdf))
        var damaged: [Data] = [Data(), whole.prefix(whole.count / 2), whole.dropLast(8),
                               whole.prefix(whole.count / 4) + whole.suffix(whole.count / 2)]
        // So few bytes that the place named for the table is still in it, on a digit mostly, or on the word at the file's end.
        let table = try XCTUnwrap(whole.range(of: Data("xref".utf8))).lowerBound
        let word = try XCTUnwrap(whole.range(of: Data("xref".utf8), options: .backwards)).lowerBound
        damaged += [5, 10, 50, 512, word - table].map { whole.prefix(whole.count / 2) + whole.dropFirst(whole.count / 2 + $0) }
        for bytes in damaged {
            try bytes.write(to: pdf)
            XCTAssertFalse(PrintPages.isWhole(pdf), "\(bytes.count) of \(whole.count) bytes")
        }
        // As the job ends, before the toast.
        viewer.answerPrint = { operation, pages in
            let onEnd = pages.onEnd
            pages.onEnd = { end in
                XCTAssertNil(end.problem)
                XCTAssertEqual(truncate(self.pdf.path, off_t(whole.count / 2)), 0)
                pages.onEnd = onEnd
                pages.printOperationDidRun(operation, success: true, contextInfo: nil)
            }
            self.savePDF(operation, pages)
        }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Page.pdf is damaged: is the disk full?")
    }

    func testTheEndSaysWhatHappened() {
        func toast(_ succeeded: Bool, _ pages: Int?, stopped: Bool = false, unread: [String] = []) -> String? {
            FileActions.summary(of: .init(succeeded: succeeded, pages: pages, saved: nil, problem: nil, unread: unread),
                                isStopped: stopped).toast
        }
        XCTAssertEqual(toast(true, 1), "Printing finished · 1 page")
        XCTAssertEqual(toast(true, 12, unread: ["a.jpg"]), "Printing finished · 12 pages · 1 photo could not be read: a.jpg")
        XCTAssertEqual(toast(false, 3), "Printing failed")
        XCTAssertEqual(toast(false, 3, stopped: true), "Printing stopped")
        XCTAssertNil(toast(false, nil), "cancelled, or AppKit has said why")
    }

    /// The pages, the operation with its panel and the section in it are let go of.
    func testNothingIsHeldAfterAPrint() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        weak var pages: PrintPages?
        weak var operation: NSPrintOperation?
        weak var options: PrintOptions?
        viewer.answerPrint = { [unowned self] running, its in
            (operation, pages) = (running, its)
            options = running.printPanel.accessoryControllers.first as? PrintOptions
            XCTAssertNotNil(options)
            savePDF(running, its)
        }
        try autoreleasepool {
            viewer.perform(picks)
            waitForTheEnd(viewer)
            try assertPages(are: [1, 2, 4])
        }
        XCTAssertTrue(spin(10) { pages == nil && options == nil && operation == nil },
                      "held: \([pages == nil, options == nil, operation == nil])")
    }

    // MARK: Meanwhile

    /// While it prints, an undo of what changes no names goes through; one that renames photos waits, as every batch, a rename
    /// and another print do.
    func testUndoWorksWhileItPrintsAndABatchWaits() throws {
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(decoder: decoder)
        let urls = try openPicks(viewer), trash = root.appendingPathComponent("Trash", isDirectory: true)
        FileOperations.trashFolder = trash
        defer { FileOperations.trashFolder = nil }
        viewer.answerRename = { _ in "img00-new" }
        viewer.perform(.rename(nil))
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "img00-new.jpg" && !viewer.isRunningFileOperation })
        viewer.perform(.last)
        viewer.perform(.trash)
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 4 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[4].path))
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { !decoder.read.isEmpty })
        let waits = "Still printing: wait for it to finish"
        for action in [picks, .print, .batch(.picks, .trash), .batch(.picks, .copy("ask")), .rename("x"), .rename(nil),
                       .trashRejects] {
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), waits, action.id)
        }
        viewer.perform(.undo)
        XCTAssertTrue(spin(30) { FileManager.default.fileExists(atPath: urls[4].path) }, "the trash was not undone")
        XCTAssertNotEqual(toastText(viewer), waits)
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), waits, "a rename was undone")
        decoder.open()
        waitForTheEnd(viewer)
        XCTAssertEqual(decoder.read, ["img01.jpg", "img02.jpg"])
        try assertPages(are: [1, 2])
        viewer.perform(.undo)
        XCTAssertTrue(spin(30) { FileManager.default.fileExists(atPath: urls[0].path) })
        // Its redo, once the folder is listed again, waits as well: this print cannot end before the main thread turns.
        XCTAssertTrue(spin(30) {
            FileActions.renamesInFlight.isEmpty && !viewer.isRunningFileOperation && self.can(viewer, self.picks)
        })
        viewer.perform(picks)
        viewer.perform(.redo)
        XCTAssertEqual(toastText(viewer), waits, "a rename was done again")
        waitForTheEnd(viewer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path))
        viewer.perform(.redo)
        XCTAssertTrue(spin(30) { !FileManager.default.fileExists(atPath: urls[0].path) })
    }

    /// No photo is read for paper beside a decode of the viewer's, and a step while it prints is shown long before it ends.
    func testBrowsingGoesFirst() throws {
        let decoder = PaperDecoder(delay: 0.03), viewer = try makeViewer(decoder: decoder)
        let urls = writeSequence(40, width: 300, height: 200)
        try pick(Array(urls[10..<30]))
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(30) { self.can(viewer, self.picks) && (self.property(viewer, "picks") as PickSet?)?.count == 20 })
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        for i in 1...12 {
            viewer.perform(.next)
            XCTAssertTrue(spin(30) { viewer.displayedFile?.name == urls[i].lastPathComponent }, "photo \(i)")
        }
        waitForTheEnd(viewer)
        XCTAssertEqual(decoder.read, urls[10..<30].map(\.lastPathComponent))
        XCTAssertEqual(decoder.readBesideTheViewer, 0)
        XCTAssertFalse(decoder.read(into: viewer.pipeline.pool), "its buffers took the place of the viewer's sizes")
    }

    /// A thumbnail that waits is made before a page that waited first.
    func testAThumbnailGoesBeforeAPage() throws {
        let decoder = PaperDecoder(), read = Locked<[String]?>(nil)
        // (The searches for faces wait as a page does.)
        let viewer = try makeViewer(toml: "[view]\nface_zoom = false\n", decoder: decoder), urls = try openPicks(viewer)
        viewer.pipeline.holdsIdleWork = true
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { viewer.pipeline.schedulerState.hasSuffix(" idle=1") }, viewer.pipeline.schedulerState)
        viewer.pipeline.runWhenIdle(lane: decoder.lane(for: urls[0], info: nil, tier: .screen)) { read.mutate { $0 = decoder.read } }
        viewer.pipeline.holdsIdleWork = false
        waitForTheEnd(viewer)
        XCTAssertEqual(read.value, [], "read before the thumbnail")
        XCTAssertEqual(decoder.read.count, 3)
    }

    /// The redo of a batch beside a print: the toasts tell how far the redo is, and the print's do not come in between.
    func testTheToastsOfAPrintAndARedoDoNotTakeTurns() throws {
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(decoder: decoder), go = DispatchSemaphore(value: 0)
        _ = try openPicks(viewer)
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { (FileOperations.trashFolder, FileOperations.afterTrashing) = (nil, nil) }
        viewer.confirm = { _, _, _ in true }
        for step in [Action.first, .jump(3)] {
            viewer.perform(step)
            viewer.perform(.flag("reject"))
        }
        viewer.perform(.trashRejects)
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 3 }, toastText(viewer) ?? "")
        viewer.perform(.undo)
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && viewer.pipeline.files.count == 5 && self.can(viewer, self.picks) })
        FileOperations.afterTrashing = { _ in _ = go.wait(timeout: .now() + 30) }
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { self.toastText(viewer) == "Printing page 1 of 3…" }, toastText(viewer) ?? "no toast")
        let actions: FileActions = try XCTUnwrap(property(viewer, "fileActionsMade")), report = actions.onLateResult
        var progress: [String] = []
        actions.onLateResult = { result in
            if result.progress != nil { progress.append(result.toast ?? "") }
            report?(result)
        }
        viewer.perform(.redo)
        // Each has a timer of its own, of one length: the print's has come round in between.
        XCTAssertTrue(spin(30) { progress.filter { $0 == "Redo: 0 of 2 photos…" }.count == 3 }, "\(progress)")
        XCTAssertEqual(Set(progress), ["Redo: 0 of 2 photos…"])
        XCTAssertEqual(toastText(viewer), "Redo: 0 of 2 photos…")
        for _ in 0..<2 { go.signal() }
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 3 && self.toastText(viewer)?.hasSuffix("…") == false })
        XCTAssertTrue(viewer.isRunningFileOperation, "the print ended")
        decoder.open()
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 3 pages")
    }

    /// The image list holds its thumbnails back while the window is closed, and nothing else: a print goes on.
    func testClosingTheWindowLetsThePrintGoOn() throws {
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(decoder: decoder)
        _ = try openPicks(viewer)
        viewer.perform(.imageList)
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        XCTAssertTrue(spin(30) { !decoder.read.isEmpty })
        viewer.window?.close()
        XCTAssertFalse(viewer.pipeline.holdsIdleWork)
        decoder.open()
        waitForTheEnd(viewer)
        try assertPages(are: [1, 2, 4])
        viewer.reopen()
        XCTAssertTrue(spin(30) { viewer.displayedFile != nil })
    }

    /// The panel is a sheet: without the window there is no print, from the menu or a key.
    func testPrintNeedsAWindow() throws {
        let viewer = try makeViewer(), urls = try openPicks(viewer)
        var asked = 0
        viewer.answerPrint = { operation, pages in
            asked += 1
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        XCTAssertTrue(can(viewer, .print) && can(viewer, picks))
        viewer.window?.close()
        XCTAssertFalse(can(viewer, .print) || can(viewer, picks) || can(viewer, .batch(.filtered, .print)))
        viewer.perform(.print)
        viewer.perform(picks)
        XCTAssertEqual(asked, 0)
        viewer.reopen()
        openAndWait(viewer, [urls[0]])
        viewer.perform(.print)
        XCTAssertEqual(asked, 1)
        waitForTheEnd(viewer)
    }

    /// The menu's keys do not reach the photo behind the panel (⌘⌫ would trash it), nor do the swipes and mouse buttons bound
    /// like keys, which AppKit brings to the window all the same; the app's own keys do.
    func testKeysAndMouseButtonsDoNothingBehindThePanel() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        defer { FileOperations.trashFolder = nil }
        let viewer = try makeViewer(toml: "[keys]\n\"file.trash\" = \"mouse4\"\n\"nav.next\" = \"swipe_left\"\n")
        _ = try openPicks(viewer)
        let window = try XCTUnwrap(viewer.window), view: ViewerView = try XCTUnwrap(property(viewer, "viewerView"))
        let pressed = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero,
                                            mouseButton: XCTUnwrap(CGMouseButton(rawValue: 3))))
        pressed.flags = []  // not the keys held on the Mac now
        let button = try XCTUnwrap(NSEvent(cgEvent: pressed))
        let swipe = { viewer.viewer(view, pointer: KeyChord(key: "swipe_left")) }
        XCTAssertTrue(swipe())
        XCTAssertEqual(viewer.pipeline.index, 1)
        let panel = NSPanel(contentRect: NSRect(x: -30_000, y: -30_000, width: 10, height: 10), styleMask: .borderless,
                            backing: .buffered, defer: true)
        panel.alphaValue = 0
        panel.isReleasedWhenClosed = false
        let actions: [Action] = [.trash, .print, picks, .undo, .next, .batch(.picks, .trash)]
        XCTAssertEqual(actions.filter { !can(viewer, $0) }.map(\.id), [])
        window.beginSheet(panel)
        XCTAssertTrue(window.attachedSheet === panel)
        XCTAssertEqual(actions.filter { can(viewer, $0) }.map(\.id), [])
        XCTAssertTrue(can(viewer, .quit))
        XCTAssertTrue(swipe(), "it would go on to another view")
        view.otherMouseDown(with: button)
        XCTAssertEqual(viewer.pipeline.index, 1)
        XCTAssertEqual(viewer.pipeline.files.count, 5)
        window.endSheet(panel)
        panel.orderOut(nil)
        XCTAssertTrue(spin(10) { window.attachedSheet == nil })
        XCTAssertTrue(can(viewer, .trash))
        view.otherMouseDown(with: button)
        XCTAssertEqual(viewer.pipeline.files.count, 4)
    }

    // MARK: The panel

    /// What the panel and the job are set up with. AppKit's progress panel would be a sheet on the window for all of the job,
    /// behind which no key reaches the photo; margins would move the photo off the middle of the paper.
    func testThePanelAndItsJob() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        for action in [Action.print, picks] {
            let operation = try XCTUnwrap(asked(viewer, action)).operation, info = operation.printInfo
            XCTAssertFalse(operation.showsProgressPanel)
            XCTAssertTrue(operation.canSpawnSeparateThread)
            XCTAssertTrue(operation.printPanel.options.isSuperset(of: [.showsCopies, .showsPageRange, .showsPreview,
                                                                       .showsPaperSize, .showsOrientation]))
            XCTAssertEqual([info.leftMargin, info.rightMargin, info.topMargin, info.bottomMargin], [0, 0, 0, 0])
        }
    }

    /// The File menu has the three, with their keys, and the help overlay lists them.
    func testTheMenuAndTheHelpNameThePrints() throws {
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        for (action, title, modifiers) in [(Action.print, "Print…", [.command]), (picks, "All Picks: Print…", [.command, .shift]),
                                           (.batch(.filtered, .print), "Filtered Photos: Print…", nil)]
            as [(Action, String, NSEvent.ModifierFlags?)] {
            let item = try XCTUnwrap(file.items.first { ($0.representedObject as? ActionBox)?.action == action }, title)
            XCTAssertEqual(item.title, title)
            XCTAssertEqual(item.keyEquivalent, modifiers == nil ? "" : "p", title)
            if let modifiers { XCTAssertEqual(item.keyEquivalentModifierMask, modifiers, title) }
        }
        for (section, keys, title) in [("File", "⌘P", "Print…"), ("Rate, Label & Pick", "⇧⌘P", "All Picks: Print…")] {
            let lines = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == section }).lines
            XCTAssertTrue(lines.contains { $0.keys == keys && $0.title == title }, "\(lines)")
        }
    }

    /// The pictures of the preview are let go of as the job begins: it makes its own.
    func testTheJobHoldsNoPreview() throws {
        let viewer = try makeViewer(), held = Locked<[Int]>([])
        _ = try openPicks(viewer)
        viewer.answerPrint = { operation, pages in
            guard let lock: NSLock = self.property(pages, "lock") else { return XCTFail("no lock") }
            func previews() -> Int {
                lock.withLock { (self.property(pages, "previews") as Any?).map { Mirror(reflecting: $0).children.count } ?? -1 }
            }
            let context = CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8, bytesPerRow: 120,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            _ = pages.draw(page: 0, in: CGRect(x: 0, y: 0, width: 30, height: 20), dpi: nil, into: context)
            XCTAssertTrue(self.spin(30) { previews() == 1 })
            let onBegin = pages.onBegin
            pages.onBegin = { total in
                held.mutate { $0.append(previews()) }
                onBegin(total)
            }
            self.savePDF(operation, pages)
        }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        XCTAssertEqual(held.value, [0])
    }

    /// The panel draws its pages on the main thread: grey until their pictures are made elsewhere, each once however often it
    /// draws, and it is told twice in all, after the first and after the last.
    func testThePreviewMakesEachPageOnce() throws {
        let decoder = PaperDecoder(), viewer = try makeViewer(decoder: decoder)  // which fails a decode on the main thread
        let urls = writeSequence(5, width: 300, height: 200), photos = urls.map { SheetPhoto(url: $0) }
        openAndWait(viewer, [urls[0]])
        let pages = PrintPages(photos, pipeline: viewer.pipeline), area = CGRect(x: 0, y: 0, width: 150, height: 100)
        /// The colour in the lower right quarter of each page, as the panel would draw it.
        func draw() throws -> [Int] {
            try photos.indices.map { page in
                let context = try XCTUnwrap(CGContext(data: nil, width: 150, height: 100, bitsPerComponent: 8, bytesPerRow: 600,
                                                      space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                XCTAssertTrue(pages.draw(page: page, in: area, dpi: nil, into: context))
                return Int(try XCTUnwrap(context.data).load(fromByteOffset: 75 * 600 + 110 * 4, as: UInt8.self))
            }
        }
        var drawn: [[Int]] = []
        pages.onPreview = { (try? draw()).map { drawn.append($0) } }
        XCTAssertEqual(try draw(), Array(repeating: 235, count: 5), "grey")
        XCTAssertTrue(spin(30) { drawn.count == 2 })
        for (gray, i) in zip(try XCTUnwrap(drawn.last), 0...) {
            XCTAssertEqual(Double(gray), (Double(i) / 10 + 0.05) * 255, accuracy: 4, "page \(i + 1)")
        }
        spin(0.3)
        XCTAssertEqual(drawn.count, 2, "the panel would draw for ever")
        XCTAssertEqual(decoder.read.sorted(), photos.map(\.url.lastPathComponent))
        // Another size of picture is made anew.
        pages.layout.crops = true
        XCTAssertEqual(try draw(), Array(repeating: 235, count: 5))
        XCTAssertTrue(spin(30) { drawn.count == 4 })
        XCTAssertEqual(decoder.read.count, 10)
    }

    /// The section: how one photo lies on its page, or many; a change goes to the pages and has the panel draw again.
    func testTheSectionOfThePanel() throws {
        let viewer = try makeViewer(), urls = try openPicks(viewer)
        func boxes(_ action: Action) throws -> (options: PrintOptions, pages: PrintPages, boxes: [NSButton]) {
            let print = try XCTUnwrap(asked(viewer, action))
            let options = try XCTUnwrap(print.operation.printPanel.accessoryControllers.first as? PrintOptions)
            func all(_ view: NSView) -> [NSButton] { view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? all($0) } }
            return (options, print.pages, all(options.view))
        }
        XCTAssertEqual(urls.count, 5)
        let one = try boxes(.print)
        XCTAssertEqual(one.boxes.map(\.title), ["Crop to fill"])
        let several = try boxes(picks)
        XCTAssertEqual(several.boxes.map(\.title), ["Crop to fill", "Turn to fit"])
        XCTAssertEqual(several.boxes.map(\.state), [.off, .off])
        XCTAssertGreaterThan(several.options.view.frame.height, 20)
        let revision = several.options.revision
        several.boxes[1].performClick(nil)
        XCTAssertEqual(several.pages.layout.turns, true)
        XCTAssertEqual(several.pages.layout.crops, false)
        XCTAssertGreaterThan(several.options.revision, revision)
        XCTAssertEqual(several.options.keyPathsForValuesAffectingPreview(), ["revision"])
    }
}
