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
        private var pictures: [Weak] = []
        private var most = 0
        private var inFlight = 0
        private var overlaps = 0
        let held: String?, late: String?
        let delay: TimeInterval

        private struct Weak { weak var pixels: PixelBuffer? }

        init(held: String? = nil, late: String? = nil, delay: TimeInterval = 0) {
            (self.held, self.late, self.delay) = (held, late, delay)
        }

        /// The photos read for paper, and how many of them beside a decode of the viewer's.
        var read: [String] { lock.withLock { noted } }
        var readBesideTheViewer: Int { lock.withLock { overlaps } }
        func read(into pool: PixelBufferPool) -> Bool { lock.withLock { pools.contains(ObjectIdentifier(pool)) } }
        /// The most photos read for paper that were in memory at a time.
        var mostHeld: Int { lock.withLock { most } }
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
            let picture = try base.reduced(url, longSide: longSide, pool: pool)
            lock.withLock {
                pictures = pictures.filter { $0.pixels != nil } + [Weak(pixels: picture.pixels)]
                most = max(most, pictures.count)
            }
            return picture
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

    /// Defaults that remember a print of several photos, one a page and without captions.
    private var onePage: ViewerUIState {
        let state = ViewerUIState.inMemory()
        state.setPrintLayout(true, SheetLayout())
        return state
    }

    /// `columns` by `rows`, with the files' names.
    private func sheet(_ columns: Int, _ rows: Int) -> SheetLayout {
        var layout = SheetLayout()
        (layout.columns, layout.rows, layout.names) = (columns, rows, true)
        return layout
    }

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
        let decoder = PaperDecoder(late: "img02.jpg"), viewer = try makeViewer(uiState: onePage, decoder: decoder), urls = try openPicks(viewer)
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
        let viewer = try makeViewer(uiState: onePage), begun = Locked<[Bool]>([])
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
        let viewer = try makeViewer(uiState: onePage), urls = writeSequence(26, width: 300, height: 200)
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
        let decoder = PaperDecoder(), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let decoder = PaperDecoder(held: held), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let decoder = PaperDecoder(), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let viewer = try makeViewer(uiState: onePage), urls = try openPicks(viewer)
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
        let decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let viewer = try makeViewer(uiState: onePage)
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
            FileActions.summary(of: .init(succeeded: succeeded, pages: pages, saved: nil, problem: nil, unread: unread, layout: SheetLayout()),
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
        let viewer = try makeViewer(uiState: onePage)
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

    /// While it prints, an undo of what changes no names goes through; one that renames photos waits, as every batch, a rename,
    /// a rotation to save (#126) and another print do.
    func testUndoWorksWhileItPrintsAndABatchWaits() throws {
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        XCTAssertTrue(spin(30) { viewer.displayedFile == viewer.pipeline.currentFile })
        viewer.perform(.rotateClockwise)
        for action in [picks, .print, .batch(.picks, .trash), .batch(.picks, .copy("ask")), .rename("x"), .rename(nil),
                       .saveRotation, .trashRejects] {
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

    /// A print waits for a rotation to be saved (#126), and while it runs the rotation is neither taken back nor saved again: the
    /// paper has the photos as they were on screen. (None of these can end before the main thread turns.)
    func testTheUndoAndRedoOfASavedRotationWait() throws {
        let viewer = try makeViewer(), urls = try openPicks(viewer), upright = try Data(contentsOf: urls[0])
        XCTAssertTrue(spin(30) { viewer.displayedFile == viewer.pipeline.currentFile })
        var prints = 0
        viewer.answerPrint = {
            prints += 1
            self.savePDF($0, $1)
        }
        viewer.perform(.rotateClockwise)
        viewer.perform(.saveRotation)
        for print in [Action.print, picks] {
            viewer.perform(print)
            XCTAssertEqual(toastText(viewer), "Still busy with the last photo: wait for it to finish", print.id)
        }
        waitForTheEnd(viewer)
        XCTAssertEqual(prints, 0)
        let turned = try Data(contentsOf: urls[0])
        XCTAssertNotEqual(turned, upright)
        for (action, before, after) in [(Action.undo, turned, upright), (.redo, upright, turned)] {
            XCTAssertTrue(spin(30) { self.can(viewer, self.picks) })
            viewer.perform(picks)
            viewer.perform(action)
            XCTAssertEqual(toastText(viewer), "Still printing: wait for it to finish", action.id)
            waitForTheEnd(viewer)
            XCTAssertEqual(try Data(contentsOf: urls[0]), before, action.id)
            viewer.perform(action)
            waitForTheEnd(viewer)
            XCTAssertEqual(try Data(contentsOf: urls[0]), after, action.id)
        }
    }

    /// No photo is read for paper beside a decode of the viewer's, and a step while it prints is shown long before it ends.
    func testBrowsingGoesFirst() throws {
        let decoder = PaperDecoder(delay: 0.03), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let viewer = try makeViewer(toml: "[view]\nface_zoom = false\n", uiState: onePage, decoder: decoder), urls = try openPicks(viewer)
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
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(uiState: onePage, decoder: decoder), go = DispatchSemaphore(value: 0)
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
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(uiState: onePage, decoder: decoder)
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
        let viewer = try makeViewer(uiState: onePage), held = Locked<[Int]>([])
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
    /// draws, the page it asks for first before the others. It is told of each page made, and no more.
    func testThePreviewMakesEachPageOnce() throws {
        let decoder = PaperDecoder(), viewer = try makeViewer(decoder: decoder)  // which fails a decode on the main thread
        let urls = writeSequence(5, width: 300, height: 200), photos = urls.map { SheetPhoto(url: $0, name: SheetName("")) }
        openAndWait(viewer, [urls[0]])
        let pages = PrintPages(photos, layout: SheetLayout(), pipeline: viewer.pipeline), area = CGRect(x: 0, y: 0, width: 150, height: 100)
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
        XCTAssertTrue(spin(30) { drawn.count == 5 })
        for (gray, i) in zip(try XCTUnwrap(drawn.last), 0...) {
            XCTAssertEqual(Double(gray), (Double(i) / 10 + 0.05) * 255, accuracy: 4, "page \(i + 1)")
        }
        XCTAssertNotEqual(drawn.first?.first, 235, "the page in sight is not the first")
        spin(0.3)
        XCTAssertEqual(drawn.count, 5, "the panel would draw for ever")
        XCTAssertEqual(decoder.read, photos.map(\.url.lastPathComponent))
        // Another size of picture is made anew.
        pages.layout.crops = true
        XCTAssertEqual(try draw(), Array(repeating: 235, count: 5))
        XCTAssertTrue(spin(30) { drawn.count == 10 })
        XCTAssertEqual(decoder.read.count, 10)
    }

    /// Runs `action` and gives the panel's section with its controls.
    private func section(_ viewer: ViewerWindowController, _ action: Action) throws
        -> (options: PrintOptions, pages: PrintPages, boxes: [NSButton], popUps: [NSPopUpButton]) {
        let print = try XCTUnwrap(asked(viewer, action))
        let options = try XCTUnwrap(print.operation.printPanel.accessoryControllers.first as? PrintOptions)
        func all(_ view: NSView) -> [NSButton] { view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? all($0) } }
        let controls = all(options.view)
        return (options, print.pages, controls.filter { !($0 is NSPopUpButton) }, controls.compactMap { $0 as? NSPopUpButton })
    }

    /// Chooses `number` in `popUp` as a click does.
    private func choose(_ number: Int, in popUp: NSPopUpButton) {
        popUp.selectItem(withTitle: "\(number)")
        popUp.sendAction(popUp.action, to: popUp.target)
    }

    /// One photo has a page of its own, so the section has no columns and rows for it, nor says how many there are.
    func testOnePhotoHasNoColumnsAndRows() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let one = try section(viewer, .print)
        XCTAssertEqual(one.boxes.map(\.title), ["File name", "Rating, flag and labels", "Crop to fill"])
        XCTAssertEqual(one.boxes.map(\.state), [.off, .off, .off])
        XCTAssertEqual(one.popUps, [])
        XCTAssertEqual(one.options.localizedSummaryItems(), [])
        one.boxes[0].performClick(nil)
        XCTAssertEqual([one.pages.layout.names, one.pages.layout.marks], [true, false])
    }

    /// A change goes to the pages, and the panel draws them again and asks for its summary, by the key paths it follows.
    func testAChangeRedrawsThePreviewAndTheSummary() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        let several = try section(viewer, picks), options = several.options, pages = several.pages
        XCTAssertEqual(several.boxes.map(\.title), ["File name", "Rating, flag and labels", "Crop to fill", "Turn to fit"])
        XCTAssertEqual(several.boxes.map(\.state), [.on, .off, .off, .off])
        XCTAssertEqual(several.popUps.map(\.itemTitles), Array(repeating: (1...12).map(String.init), count: 2))
        XCTAssertEqual(several.popUps.map(\.titleOfSelectedItem), ["4", "5"])
        XCTAssertEqual(several.popUps.map { $0.accessibilityLabel() }, ["Columns", "Rows"])
        XCTAssertGreaterThan(options.view.frame.height, 60)
        XCTAssertEqual(options.keyPathsForValuesAffectingPreview(), PrintOptions.keyPathsForValuesAffectingLocalizedSummaryItems())
        var changes = 0
        let observers = options.keyPathsForValuesAffectingPreview().map { path in
            KeyPathObserver(options, path) { changes += 1 }
        }
        func summary() -> String? { options.localizedSummaryItems().first?[.itemDescription] }
        XCTAssertEqual(summary(), "4 × 5")
        choose(3, in: several.popUps[0])
        choose(12, in: several.popUps[1])
        XCTAssertEqual([pages.layout.columns, pages.layout.rows], [3, 12])
        XCTAssertEqual(summary(), "3 × 12")
        for box in several.boxes { box.performClick(nil) }
        XCTAssertEqual([pages.layout.names, pages.layout.marks, pages.layout.crops, pages.layout.turns], [false, true, true, true])
        XCTAssertEqual(changes, 6)
        withExtendedLifetime(observers) {}
    }

    private final class KeyPathObserver: NSObject {
        private let object: NSObject, path: String, changed: () -> Void

        init(_ object: NSObject, _ path: String, _ changed: @escaping () -> Void) {
            (self.object, self.path, self.changed) = (object, path, changed)
            super.init()
            object.addObserver(self, forKeyPath: path, options: [], context: nil)
        }

        deinit { object.removeObserver(self, forKeyPath: path) }

        override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                                   context: UnsafeMutableRawPointer?) { changed() }
    }

    // MARK: Contact sheets

    /// Pixels of a page, two a point, rows from the top.
    private struct Bitmap {
        let context: CGContext

        init(_ size: CGSize, _ draw: (CGContext) -> Void) throws {
            context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8,
                                              bytesPerRow: Int(size.width) * 8, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            context.scaleBy(x: 2, y: 2)
            draw(context)
        }

        /// The first channel of the pixels in `rect` (points, y up).
        func values(in rect: CGRect) -> [Int] {
            guard let data = context.data else { return [] }
            let top = context.height - Int(rect.maxY * 2), left = Int(rect.minX * 2)
            return (top..<top + Int(rect.height * 2)).flatMap { y in
                (left..<left + Int(rect.width * 2)).map { Int(data.load(fromByteOffset: y * context.bytesPerRow + $0 * 4, as: UInt8.self)) }
            }
        }
    }

    /// Prints `count` photos, all picked, on sheets of 2 × 2, changed by `change` once the panel is open, and checks that each
    /// photo, or a grey box for those in `unread`, is over its own name.
    private func assertEachPhotoIsOverItsName(chosen: ClosedRange<Int>? = nil, unread: Set<Int> = [], line: UInt = #line,
                                              _ change: @escaping ([URL]) throws -> Void = { _ in }) throws {
        let layout = sheet(2, 2), state = ViewerUIState.inMemory(), decoder = PaperDecoder(), urls = writeSequence(9, width: 300, height: 200)
        state.setPrintLayout(true, layout)
        let viewer = try makeViewer(uiState: state, decoder: decoder)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(30) { (self.property(viewer, "picks") as PickSet?)?.count == 9 && self.can(viewer, self.picks) }, line: line)
        var area = CGRect.zero
        var changed: Result<Void, Error>?
        viewer.answerPrint = { operation, pages in
            changed = Result { try change(urls) }
            area = SheetLayout.area(paper: operation.printInfo.paperSize, imageable: operation.printInfo.imageablePageBounds)
            self.savePDF(operation, pages, chosen: chosen)
        }
        viewer.perform(picks)
        waitForTheEnd(viewer, line: line)
        try changed?.get()
        let document = try XCTUnwrap(CGPDFDocument(pdf as CFURL), line: line), chosen = chosen ?? 1...3
        XCTAssertEqual(document.numberOfPages, chosen.count, line: line)
        XCTAssertEqual(decoder.read, chosen.flatMap { layout.photos(on: $0 - 1, of: 9) }.filter { !unread.contains($0) }
            .map { urls[$0].lastPathComponent }, line: line)
        let place = layout.place(CGSize(width: 3, height: 2), in: layout.cell(0, in: area).size), names = urls.map(\.lastPathComponent)
        for (n, page) in chosen.enumerated() {
            let sheet = try XCTUnwrap(document.page(at: n + 1), line: line), size = sheet.getBoxRect(.mediaBox).size
            let drawn = try Bitmap(size) { $0.drawPDFPage(sheet) }
            for (k, i) in layout.photos(on: page - 1, of: 9).enumerated() {
                let cell = layout.cell(k, in: area)
                let photo = CGPoint(x: cell.midX + place.picture.width / 4, y: cell.midY + place.picture.midY - place.picture.height / 4)
                let gray = try XCTUnwrap(drawn.values(in: CGRect(origin: photo, size: CGSize(width: 1, height: 1))).first)
                XCTAssertEqual(Double(gray), unread.contains(i) ? 235 : (Double(i) / 10 + 0.05) * 255, accuracy: 4,
                               "photo \(i) on page \(page)", line: line)
                // The caption is more like that of its photo's name, drawn here, than like any other's.
                let caption = CGRect(x: cell.minX, y: cell.midY + place.picture.minY - place.font * 1.7, width: cell.width, height: place.font * 1.5)
                let there = drawn.values(in: caption)
                let differences = try names.map { name in
                    let expected = try Bitmap(size) { layout.draw(SheetPhoto(url: self.pdf, name: SheetName(name)), nil, in: cell, into: $0) }
                    return zip(expected.values(in: caption), there).map { abs($0 - $1) }.reduce(0, +)
                }
                XCTAssertEqual(differences.firstIndex(of: differences.min() ?? 0), i, "the name under photo \(i): \(differences)", line: line)
                XCTAssertGreaterThan(there.filter { $0 < 100 }.count, 50, "no name under photo \(i)", line: line)
            }
        }
    }

    /// Four to a sheet, in the order they are browsed; the last sheet has one.
    func testEachPhotoOfAContactSheetIsOverItsName() throws { try assertEachPhotoIsOverItsName() }

    /// Only some of the pages.
    func testEachPhotoOfTheChosenPagesIsOverItsName() throws { try assertEachPhotoIsOverItsName(chosen: 2...3) }

    /// A photo that cannot be read, one that went to the Trash and one that another app renamed after the panel opened keep their
    /// cells, grey over their names, and the toast names them.
    func testAPhotoThatCannotBeReadKeepsItsCell() throws {
        try assertEachPhotoIsOverItsName(unread: [2, 4, 5]) { [self] urls in
            try Data("no photo".utf8).write(to: urls[2])
            try FileManager.default.moveItem(at: urls[4], to: root.appendingPathComponent("img04.jpg"))
            try FileManager.default.moveItem(at: urls[5], to: folder.appendingPathComponent("zzz.jpg"))
        }
        XCTAssertEqual(viewer.flatMap(toastText), "Saved Page.pdf · 3 pages · 3 photos could not be read: img02.jpg (+2 more)")
    }

    /// A caption has the photo's marks as they were at ⌘P, and its name; two photos of one name, from two folders, have what
    /// tells their folders apart too, whether the folders were opened side by side or as one tree.
    func testTheCaptionsSayWhichPhotoItIs() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(30) { (self.property(viewer, "picks") as PickSet?)?.marks(of: viewer.pipeline.files[0]).stars == 3 })
        var photos = try XCTUnwrap(asked(viewer, .print)).pages.photos
        XCTAssertEqual(photos.map(\.name.text), ["img00.jpg"])
        XCTAssertEqual(photos.map(\.marks.stars), [3])
        XCTAssertEqual(photos.map(\.marks.pick), [false])
        photos = try XCTUnwrap(asked(viewer, picks)).pages.photos
        XCTAssertEqual(photos.map(\.name.text), ["img01.jpg", "img02.jpg", "img04.jpg"])
        XCTAssertEqual(photos.map(\.marks.pick), [true, true, true])
        let tree = root.appendingPathComponent("Wedding", isDirectory: true)
        let cards = ["Ceremony", "Party"].map { tree.appendingPathComponent($0 + "/100CANON", isDirectory: true) }
        try pick(writeSequence(2, in: cards[0], width: 300, height: 200) + writeSequence(3, in: cards[1], width: 300, height: 200))
        for opened in [cards, [tree]] {
            openAndWait(viewer, opened, file: "img00.jpg")
            XCTAssertTrue(spin(30) { (self.property(viewer, "picks") as PickSet?)?.count == 5 && self.can(viewer, self.picks) })
            photos = try XCTUnwrap(asked(viewer, picks)).pages.photos
            XCTAssertEqual(photos.map(\.name.text), ["Ceremony › img00.jpg", "Ceremony › img01.jpg", "Party › img00.jpg",
                                                     "Party › img01.jpg", "img02.jpg"])
            XCTAssertEqual(photos.map { $0.url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent },
                           ["Ceremony", "Ceremony", "Party", "Party", "Party"])
        }
    }

    /// A photo renamed a moment ago, which the viewer still lists by the name it had, prints by the one it has, with its marks.
    func testAPhotoRenamedAMomentAgoHasItsNewName() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.perform(.rate(3))
        XCTAssertTrue(spin(30) { (self.property(viewer, "picks") as PickSet?)?.marks(of: viewer.pipeline.files[0]).stars == 3 })
        var printed: SheetPhoto?, listed: String?
        viewer.answerPrint = { [unowned viewer] operation, pages in
            (printed, listed) = (pages.photos.first, viewer.pipeline.currentFile?.name)
            pages.printOperationDidRun(operation, success: false, contextInfo: nil)
        }
        viewer.onFileOperationsEnded = { [unowned viewer] in
            guard printed == nil, !FileActions.renamesInFlight.isEmpty else { return }
            viewer.perform(.print)
        }
        viewer.perform(.rename("W"))
        XCTAssertTrue(spin(30) { printed != nil })
        viewer.onFileOperationsEnded = nil
        XCTAssertEqual(listed, "img00.jpg", "the folder was listed before")
        XCTAssertEqual(printed?.url.lastPathComponent, "W.jpg")
        XCTAssertEqual(printed?.name.text, "W.jpg")
        XCTAssertEqual(printed?.marks.stars, 3)
        waitForTheEnd(viewer)
        XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "W.jpg" })
    }

    /// However many photos a print has, those before are let go of.
    func testAPrintHoldsOnePhotoAtATime() throws {
        let decoder = PaperDecoder(), viewer = try makeViewer(decoder: decoder), urls = writeSequence(30, width: 300, height: 200)
        try pick(urls)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(30) { (self.property(viewer, "picks") as PickSet?)?.count == 30 && self.can(viewer, self.picks) })
        viewer.answerPrint = { self.savePDF($0, $1) }
        viewer.perform(picks)
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 2 pages", "twenty on a page")
        XCTAssertEqual(decoder.read.count, 30)
        // (The decode's closure may outlive its answer by a moment.)
        XCTAssertLessThanOrEqual(decoder.mostHeld, 2)
    }

    /// The pages of `count` photos, as in the panel, whose preview is `previewArea`; the photos repeat the first ten.
    private func previewed(_ count: Int, _ layout: SheetLayout, _ viewer: ViewerWindowController) -> PrintPages {
        let urls = writeSequence(min(count, 10), width: 300, height: 200)
        openAndWait(viewer, [urls[0]])
        return PrintPages((0..<count).map { SheetPhoto(url: urls[$0 % 10], name: SheetName("\($0).jpg")) }, layout: layout,
                          pipeline: viewer.pipeline)
    }

    private let previewArea = CGRect(x: 0, y: 0, width: 400, height: 560)

    /// Draws `range` of the pages (nil: all of them) as the panel does for its preview, and gives the photos on them that are
    /// grey; every other one has its own colour.
    @discardableResult
    private func grey(_ pages: PrintPages, _ range: Range<Int>? = nil, line: UInt = #line) throws -> [Int] {
        let layout = pages.layout, count = pages.photos.count
        let place = layout.place(CGSize(width: 3, height: 2), in: layout.cell(0, in: previewArea).size)
        return try (range ?? 0..<layout.pages(of: count)).flatMap { page in
            let drawn = try Bitmap(previewArea.size) { XCTAssertTrue(pages.draw(page: page, in: previewArea, dpi: nil, into: $0)) }
            return layout.photos(on: page, of: count).enumerated().filter { k, i in
                let cell = layout.cell(k, in: previewArea)
                let there = drawn.values(in: CGRect(x: cell.midX + place.picture.width / 4, y: cell.midY + place.picture.midY
                                                        - place.picture.height / 4, width: 1, height: 1))[0]
                guard there != 235 else { return true }
                XCTAssertEqual(Double(there), (Double(i % 10) / 10 + 0.05) * 255, accuracy: 6, "photo \(i)", line: line)
                return false
            }.map(\.element)
        }
    }

    /// The preview of 30 photos, changed from 4 × 5 to 5 × 5, whose pictures have one size: every photo of the pages drawn gets
    /// its picture, and the panel is told once for each page.
    func testNoPhotoStaysGreyWhenTheGridChanges() throws {
        let viewer = try makeViewer(decoder: PaperDecoder()), pages = previewed(30, sheet(4, 5), viewer)
        var left: [[Int]] = []
        pages.onPreview = { (try? self.grey(pages)).map { left.append($0) } }
        XCTAssertEqual(try grey(pages), Array(0..<30))
        XCTAssertTrue(spin(30) { left.last == [] }, "\(left)")
        pages.layout.columns = 5
        XCTAssertEqual(try grey(pages), Array(0..<30), "a page is known by its photos")
        XCTAssertTrue(spin(30) { left.last == [] }, "\(left)")
        spin(0.3)
        XCTAssertEqual(left.count, 4, "the panel would draw for ever")
    }

    /// The grid changes twice while a page is being made, as it does on the way from 4 × 5 to 6 × 2: no photo is read any more
    /// for the grids before, and the panel is told as soon as the first page of the new one is made.
    func testAChangedGridIsMadeAtOnce() throws {
        let decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(decoder: decoder)
        let pages = previewed(30, sheet(4, 5), viewer)
        var told: [[Int]] = []
        pages.onPreview = { (try? self.grey(pages)).map { told.append($0) } }
        try grey(pages)
        XCTAssertTrue(spin(30) { decoder.read.last == "img02.jpg" })
        pages.layout.columns = 6
        try grey(pages)
        pages.layout.rows = 2
        XCTAssertEqual(try grey(pages), Array(0..<30))
        decoder.open()
        XCTAssertTrue(spin(30) { told.count == 3 }, "\(told)")
        XCTAssertEqual(told.first?.filter { $0 < 12 }, [], "the page in sight is not the first")
        XCTAssertEqual(told.last, [])
        let names = (0..<30).map { String(format: "img%02d.jpg", $0 % 10) }
        XCTAssertEqual(decoder.read, names.prefix(3) + names, "read for a grid that is gone")
    }

    /// The panel is scrolled while the pages it asked for before are made: the one in sight now goes before those left.
    func testThePageInSightIsMadeNext() throws {
        let decoder = PaperDecoder(held: "img01.jpg"), viewer = try makeViewer(decoder: decoder)
        let pages = previewed(10, sheet(1, 1), viewer)
        var told = 0
        pages.onPreview = { told += 1 }
        try grey(pages, 0..<5)
        XCTAssertTrue(spin(30) { told == 1 && decoder.read.count == 2 })
        try grey(pages, 7..<9)
        decoder.open()
        XCTAssertTrue(spin(30) { told == 7 })
        XCTAssertEqual(decoder.read, [0, 1, 7, 8, 2, 3, 4].map { "img0\($0).jpg" })
    }

    /// A page whose photo waited for the viewer when the grid changed is made once that grid is back: a photo given up is not
    /// one that cannot be read.
    func testAPhotoGivenUpIsMadeLater() throws {
        let decoder = PaperDecoder()
        // (The searches for faces wait as a page does.)
        let viewer = try makeViewer(toml: "[view]\nface_zoom = false\n", decoder: decoder)
        let pages = previewed(4, sheet(2, 2), viewer)
        var left: [[Int]] = []
        pages.onPreview = { (try? self.grey(pages)).map { left.append($0) } }
        XCTAssertTrue(spin(30) { viewer.pipeline.schedulerState.hasSuffix(" idle=0") }, viewer.pipeline.schedulerState)
        viewer.pipeline.holdsIdleWork = true
        try grey(pages)
        XCTAssertTrue(spin(30) { viewer.pipeline.schedulerState.hasSuffix(" idle=1") }, viewer.pipeline.schedulerState)
        pages.layout.columns = 1
        XCTAssertTrue(spin(30) { viewer.pipeline.schedulerState.hasSuffix(" idle=0") }, "it still waits")
        pages.layout.columns = 2
        XCTAssertEqual(try grey(pages), [0, 1, 2, 3])
        viewer.pipeline.holdsIdleWork = false
        XCTAssertTrue(spin(30) { !left.isEmpty })
        XCTAssertEqual(left, [[]])
        XCTAssertEqual(decoder.read, (0..<4).map { "img0\($0).jpg" })
    }

    /// A page is dropped while one of its photos is read, as 32 others were drawn since, and drawn again: the photo is not
    /// taken for its first one.
    func testAPageThatWasDroppedIsMadeAnew() throws {
        let decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(decoder: decoder)
        let pages = previewed(40, sheet(2, 2), viewer)
        var left: [Int]?
        pages.onPreview = { left = try? self.grey(pages, 0..<1) }
        try grey(pages, 0..<1)
        XCTAssertTrue(spin(30) { decoder.read.last == "img02.jpg" })
        pages.layout = sheet(1, 1)
        try grey(pages, 0..<32)
        pages.layout = sheet(2, 2)
        XCTAssertEqual(try grey(pages, 0..<1), [0, 1, 2, 3])
        decoder.open()
        XCTAssertTrue(spin(30) { left != nil })
        XCTAssertEqual(left, [])
        XCTAssertEqual(decoder.read, [0, 1, 2, 0, 1, 2, 3].map { "img0\($0).jpg" })
    }

    /// The panel is closed while a page of its preview is made, with Cancel or for the job: no photo is read for it any more.
    func testThePreviewEndsWithThePanel() throws {
        for prints in [false, true] {
            let decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(decoder: decoder), begun = Locked(false)
            _ = try openPicks(viewer)
            var isMaking = { true }
            viewer.answerPrint = { [unowned self] operation, pages in
                XCTAssertEqual((try? grey(pages))?.count, 3)
                XCTAssertTrue(spin(30) { decoder.read.last == "img02.jpg" })
                isMaking = { (self.property(pages, "isMaking") as Bool?) != false }
                let onBegin = pages.onBegin
                pages.onBegin = { total in
                    begun.mutate { $0 = true }
                    onBegin(total)
                }
                if prints { savePDF(operation, pages) } else { pages.printOperationDidRun(operation, success: false, contextInfo: nil) }
            }
            viewer.perform(picks)
            if prints { XCTAssertTrue(spin(30) { begun.value }) }
            decoder.open()
            waitForTheEnd(viewer)
            XCTAssertTrue(spin(30) { !isMaking() })
            XCTAssertEqual(decoder.read, ["img01.jpg", "img02.jpg"] + (prints ? ["img01.jpg", "img02.jpg", "img04.jpg"] : []))
            viewer.window?.close()
        }
    }

    /// A print starts as the last one that was made: one photo and several each as theirs, from another window too. One that was
    /// cancelled, or stopped, is forgotten.
    func testTheLayoutIsRememberedOnlyWhenPrinted() throws {
        let state = ViewerUIState.inMemory(), decoder = PaperDecoder(held: "img02.jpg"), viewer = try makeViewer(uiState: state, decoder: decoder)
        _ = try openPicks(viewer)
        func start(_ action: Action) throws -> SheetLayout { try XCTUnwrap(asked(viewer, action)).pages.layout }
        XCTAssertEqual(try start(.print), SheetLayout())
        XCTAssertEqual(try start(picks), sheet(4, 5))
        // Cancelled.
        choose(3, in: try section(viewer, picks).popUps[0])
        XCTAssertEqual(try start(picks), sheet(4, 5))
        func print(_ action: Action, _ change: @escaping (inout SheetLayout) -> Void) {
            viewer.answerPrint = { operation, pages in
                change(&pages.layout)
                self.savePDF(operation, pages)
            }
            viewer.perform(action)
        }
        print(picks) { $0.rows = 2 }
        XCTAssertTrue(spin(30) { decoder.read.contains("img02.jpg") })
        viewer.perform(.escape)
        decoder.open()
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Printing stopped")
        XCTAssertEqual(try start(picks), sheet(4, 5))
        print(picks) { ($0.columns, $0.rows, $0.marks) = (3, 12, true) }
        waitForTheEnd(viewer)
        print(.print) { $0.names = true }
        waitForTheEnd(viewer)
        XCTAssertEqual(toastText(viewer), "Saved Page.pdf · 1 page")
        var several = sheet(3, 12)
        several.marks = true
        XCTAssertEqual(try start(picks), several)
        XCTAssertEqual(try start(.print), sheet(1, 1))
        XCTAssertEqual([state.printLayout(true), state.printLayout(false)], [several, sheet(1, 1)])
    }
}

extension SheetName {
    /// The name of a photo printed alone.
    init(_ file: String) { self = SheetName.names(of: [file])[0] }

    /// All of the caption's text: `IMG_0043.jpg`, or `Card B › IMG_0043.jpg`.
    var text: String { CaptionName(self).text }
}
