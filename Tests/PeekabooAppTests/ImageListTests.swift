import AppKit
import Carbon.HIToolbox
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// Makes thumbnails instantly (or after `delay`) and records each one: the file, whether it was made on the main thread,
/// whether a tier of the viewer's came with it, whether it was made by decoding the file, and how many ran at once. Files
/// `needsDecode` names have no embedded preview: without a tier, their thumbnail is decoded (`Maker.decode`).
final class ThumbnailRecorder: @unchecked Sendable {
    struct Call {
        let name: String
        let onMainThread: Bool
        let fromTier: Bool
        let decoded: Bool
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var running = 0
    private var most = 0
    private let delay: TimeInterval
    private let needsDecode: @Sendable (String) -> Bool
    /// Called as each decode starts, on the thread that runs it (set before the viewer uses the recorder).
    var onDecode: (@Sendable (String) -> Void)?

    init(delay: TimeInterval = 0, needsDecode: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.delay = delay
        self.needsDecode = needsDecode
    }

    var maker: ThumbnailLoader.Maker {
        ThumbnailLoader.Maker(
            cheap: { [self] url, tier, size in
                if tier == nil, needsDecode(url.lastPathComponent) { return .needsDecode }
                return .made(make(url, size, fromTier: tier != nil, decoded: false))
            },
            decode: { [self] url, size in
                onDecode?(url.lastPathComponent)
                return make(url, size, fromTier: false, decoded: true)
            })
    }

    private func make(_ url: URL, _ size: Int, fromTier: Bool, decoded: Bool) -> CGImage {
        lock.lock()
        running += 1
        most = max(most, running)
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        let image = Self.image(min(size, 8))
        lock.lock()
        running -= 1
        calls.append(Call(name: url.lastPathComponent, onMainThread: Thread.isMainThread, fromTier: fromTier, decoded: decoded))
        lock.unlock()
        return image
    }

    var made: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var mostAtOnce: Int {
        lock.lock()
        defer { lock.unlock() }
        return most
    }

    func count(_ name: String) -> Int { made.filter { $0.name == name }.count }

    private static func image(_ side: Int) -> CGImage {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()!
    }
}

/// The viewer's decoder (ImageIO), counting the decodes in flight on the pipeline's decode lanes (not its sweep), each of
/// which takes `laneDelay` longer (as a large photo's would). The screen and full tiers of the files `failingSharp` names
/// fail, after `sharpFailureDelay`; their previews decode, after `previewDelay`. Set before the viewer uses it.
final class RecordingDecoder: ImageDecoder, @unchecked Sendable {
    private let base = ImageIODecoder()
    private let lock = NSLock()
    private var inFlight = 0
    var laneDelay: TimeInterval = 0
    var failingSharp: Set<String> = []
    var previewDelay: TimeInterval = 0
    var sharpFailureDelay: TimeInterval = 0

    /// Decodes running on the pipeline's decode lanes (the image on screen, its prefetch, a full resolution).
    var laneDecodesInFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlight
    }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { base.lane(for: url, info: info, tier: tier) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
        -> DecodedImage {
        let onLane = Thread.current.name?.hasPrefix("peekaboo.decode") == true
        if onLane { lock.lock(); inFlight += 1; lock.unlock() }
        defer { if onLane { lock.lock(); inFlight -= 1; lock.unlock() } }
        if onLane, laneDelay > 0 { Thread.sleep(forTimeInterval: laneDelay) }
        if failingSharp.contains(url.lastPathComponent) {
            if tier != .preview {
                if sharpFailureDelay > 0 { Thread.sleep(forTimeInterval: sharpFailureDelay) }
                throw DecodeError.unsupported("no sharp tier in this test")
            }
            if previewDelay > 0 { Thread.sleep(forTimeInterval: previewDelay) }
        }
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: partial)
    }
}

/// A maker (by default `ThumbnailLoader.standard`) counting its jobs per file, and the cheap ones given a tier.
final class CountingMaker: @unchecked Sendable {
    let cheap = Locked<[String: Int]>([:])
    let givenATier = Locked<[String: Int]>([:])
    let decodes = Locked<[String: Int]>([:])

    func maker(_ base: ThumbnailLoader.Maker = ThumbnailLoader.standard) -> ThumbnailLoader.Maker {
        ThumbnailLoader.Maker(
            cheap: { [self] url, tier, size in
                cheap.mutate { $0[url.lastPathComponent, default: 0] += 1 }
                if tier != nil { givenATier.mutate { $0[url.lastPathComponent, default: 0] += 1 } }
                return base.cheap(url, tier, size)
            },
            decode: { [self] url, size in
                decodes.mutate { $0[url.lastPathComponent, default: 0] += 1 }
                return base.decode(url, size)
            })
    }
}

/// A value shared with other threads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

/// The image list (`view.image_list`, `t`): built on first use only, kept open or closed across launches (in the
/// injected store, never the defaults), following navigation, the picks-only view, file operations and rescans, and
/// costing navigation nothing measurable. Headless viewers throughout.
final class ImageListTests: ViewerTestCase {
    private func panel(_ viewer: ViewerWindowController) -> ImageListPanel? { property(viewer, "imageList") }
    private func rootView(_ viewer: ViewerWindowController) -> ViewerRootView { property(viewer, "rootView")! }
    private func viewerView(_ viewer: ViewerWindowController) -> ViewerView { property(viewer, "viewerView")! }

    /// `count` files `IMG_0000.jpg`… in the folder: the first `real` of them small JPEGs, the rest empty (listed, and
    /// shown as "cannot open": enough for a list).
    @discardableResult
    private func writeFolder(_ count: Int, real: Int = 3) -> [URL] {
        (0..<count).map { i in
            let url = folder.appendingPathComponent(String(format: "IMG_%04d.jpg", i))
            if i < real {
                writeImage(url, width: 320, height: 240, gray: CGFloat(i % 10) / 10 + 0.05)
            } else {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            return url
        }
    }

    /// Lay out and display the window now (rows are made in the layout pass).
    private func display(_ viewer: ViewerWindowController) {
        viewer.window?.layoutIfNeeded()
        viewer.window?.displayIfNeeded()
    }

    /// The rows of the list on screen: what the user sees (`seenRect`), not the row on each side that the table holds too.
    private func rowsOnScreen(_ panel: ImageListPanel) -> Range<Int> {
        let range = panel.table.rows(in: panel.seenRect)
        return range.location..<(range.location + range.length)
    }

    private func isOnScreen(_ panel: ImageListPanel, _ row: Int) -> Bool {
        panel.seenRect.intersects(panel.table.rect(ofRow: row))
    }

    /// The user sees all of `row`, below the title bar.
    private func isWhollyInView(_ panel: ImageListPanel, _ row: Int) -> Bool {
        var seen = panel.seenRect
        let top = panel.scrollView.contentInsets.top
        seen.origin.y += top
        seen.size.height -= top
        return seen.contains(panel.table.rect(ofRow: row))
    }

    /// Where Core Animation draws `row`'s row view, in the scroll view's layer: with the clip view's scroll and the
    /// transform of its layer (nil: the table holds no row view for it).
    private func drawnFrame(_ panel: ImageListPanel, _ row: Int) -> CGRect? {
        guard let rowLayer = panel.table.rowView(atRow: row, makeIfNecessary: false)?.layer,
              let scrollLayer = panel.scrollView.layer else { return nil }
        return rowLayer.convert(rowLayer.bounds, to: scrollLayer)
    }

    /// The rows whose highlight shows (AppKit draws no selection: it is the row view's own layer).
    private func highlightedRows(_ panel: ImageListPanel) -> [Int] {
        var highlighted: [Int] = []
        panel.table.enumerateAvailableRowViews { rowView, index in
            let layer: CALayer? = self.property(rowView, "highlight")
            if layer?.isHidden == false { highlighted.append(index) }
        }
        return highlighted.sorted()
    }

    /// A step (`action`) from a row at the edge of the rows in view to `row`, just beyond it. In the navigation's turn
    /// (with the display pass and the commit) it changes layers alone: the table asks for no cell, changes no selection
    /// and the clip view does not scroll, yet the row is drawn wholly in view, moved there by the clip view's layer; the
    /// table made it ahead (it holds a row on each side of the rows on screen). In the next turn the clip view scrolls by
    /// as much and the layer stops moving the rows, so that the row is drawn where it was (no frame shows anything else),
    /// and the table makes the next row ahead, and no other row (nothing is reloaded); its selection follows once
    /// browsing pauses.
    private func stepPastTheEdge(_ viewer: ViewerWindowController, _ list: ImageListPanel, _ action: Action, to row: Int,
                                 line: UInt = #line) {
        XCTAssertTrue(spin(2) { list.shift == 0 }, "the clip view did not follow the step before", line: line)
        display(viewer)
        drainMainQueue()
        XCTAssertNotNil(list.table.rowView(atRow: row, makeIfNecessary: false), "row \(row) was not made ahead", line: line)
        XCTAssertTrue(spin(2) {
            (list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageListCell)?.needsThumbnail == false
        }, "row \(row) has no thumbnail yet", line: line)
        let clip = list.scrollView.contentView.bounds, cells = list.cellRequests, selected = list.table.selectedRow
        let reloads = list.reloadCount
        let before = drawnFrame(list, row)
        viewer.perform(action)
        display(viewer)
        CATransaction.flush()
        XCTAssertEqual(list.selectedRow, row, line: line)
        XCTAssertEqual(list.scrollView.contentView.bounds, clip, "the clip view scrolled in the navigation's turn", line: line)
        XCTAssertEqual(list.cellRequests, cells, "the table made a row in the navigation's turn", line: line)
        XCTAssertEqual(list.table.selectedRow, selected, "the table's selection changed in the navigation's turn", line: line)
        XCTAssertNotEqual(list.shift, 0, "the layers did not bring row \(row) into view", line: line)
        XCTAssertTrue(isWhollyInView(list, row), "row \(row) is not in view", line: line)
        XCTAssertEqual(highlightedRows(list), [row], line: line)
        let shown = drawnFrame(list, row)
        if let before, let shown, let clipLayer = list.scrollView.contentView.layer, let scrollLayer = list.scrollView.layer {
            let visible = clipLayer.convert(clipLayer.bounds, to: scrollLayer)
            XCTAssertTrue(visible.contains(shown), "row \(row) is drawn at \(shown), out of \(visible)", line: line)
            XCTAssertEqual(abs(shown.minY - before.minY), abs(list.shift), accuracy: 0.01, "the row moved by another amount",
                           line: line)
        } else {
            XCTFail("row \(row) has no layer", line: line)
        }
        XCTAssertTrue(spin(2) { list.shift == 0 }, "the clip view did not follow", line: line)
        XCTAssertLessThanOrEqual(list.cellRequests - cells, 1,
                                 "the clip view's scroll made more rows than the one ahead", line: line)
        XCTAssertEqual(list.reloadCount, reloads, "the rows were reloaded", line: line)
        XCTAssertNotEqual(list.scrollView.contentView.bounds.minY, clip.minY, "the clip view did not scroll", line: line)
        XCTAssertTrue(isWhollyInView(list, row), line: line)
        XCTAssertEqual(drawnFrame(list, row), shown, "the rows moved when the clip view followed", line: line)
        let ahead = action == .previous ? row - 1 : row + 1
        XCTAssertNotNil(list.table.rowView(atRow: ahead, makeIfNecessary: false), "row \(ahead) was not made ahead",
                        line: line)
        XCTAssertTrue(spin(viewer.titleQuietTime + 2) { list.table.selectedRow == row }, "the table's selection did not follow",
                      line: line)
    }

    private func cells(_ panel: ImageListPanel) -> [ImageListCell] {
        var cells: [ImageListCell] = []
        panel.table.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? ImageListCell { cells.append(cell) }
        }
        return cells
    }

    /// A click on `row` of the list (mouse down, in window coordinates).
    private func click(_ panel: ImageListPanel, row: Int, in viewer: ViewerWindowController) throws {
        let rect = panel.table.rect(ofRow: row)
        try click(panel, at: panel.table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: viewer)
    }

    /// A click at `point` (window coordinates).
    private func click(_ panel: ImageListPanel, at point: NSPoint, in viewer: ViewerWindowController) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: viewer.window?.windowNumber ?? 0, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        panel.table.mouseDown(with: event)
    }

    // MARK: Built on first use, kept across launches

    func testTheListIsBuiltOnFirstUseOnly() throws {
        let viewer = try makeViewer()
        let urls = writeFolder(20)
        openAndWait(viewer, [urls[0]])
        display(viewer)
        let root = rootView(viewer)
        XCTAssertNil(panel(viewer), "the list exists before it was opened")
        XCTAssertNil(root.sidebar)
        XCTAssertFalse(viewer.isImageListOpen)
        XCTAssertEqual(viewerView(viewer).frame.width, root.bounds.width, "the viewer does not have the whole width")

        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer), "view.image_list did not build the list")
        XCTAssertTrue(viewer.isImageListOpen)
        XCTAssertTrue(root.sidebar === list)
        XCTAssertFalse(list.isHidden)
        XCTAssertEqual(list.frame.width, ImageListPanel.width)
        XCTAssertEqual(list.frame.maxX, root.bounds.maxX)
        XCTAssertEqual(viewerView(viewer).frame.width, root.bounds.width - ImageListPanel.width)
        XCTAssertEqual(list.files.map(\.name), viewer.pipeline.files.map(\.name))
        XCTAssertEqual(list.selectedRow, 0)
        XCTAssertFalse(list.table.acceptsFirstResponder, "the list would take the keys")

        viewer.perform(.imageList)
        XCTAssertFalse(viewer.isImageListOpen)
        XCTAssertTrue(list.isHidden)
        XCTAssertTrue(panel(viewer) === list, "closing it dropped the list")
        XCTAssertEqual(viewerView(viewer).frame.width, root.bounds.width)
        // Closed, it no longer follows the viewer.
        viewer.perform(.next)
        XCTAssertEqual(list.selectedRow, 0)
        viewer.perform(.imageList)
        XCTAssertEqual(list.selectedRow, 1, "opened again, it shows the image on screen")
    }

    /// Whether the list is open is kept across launches in the injected store; at launch the viewer keeps the room for
    /// it (the first frame fits beside it) and builds it in the main-queue turn after.
    func testOpenOrClosedIsKeptAcrossLaunches() throws {
        let state = ViewerUIState.inMemory()
        let urls = writeFolder(10)
        // Large enough that its decode outlasts a main-queue turn: the list must still wait for it.
        writeImage(urls[0], width: 6000, height: 4000, gray: 0.4)
        let first = try makeViewer(uiState: state)
        openAndWait(first, [urls[0]])
        first.perform(.imageList)
        XCTAssertTrue(state.isImageListOpen())
        first.window?.close()
        spin(0.05)

        let second = try makeViewer(uiState: state)
        XCTAssertTrue(second.isImageListOpen)
        XCTAssertNil(panel(second), "built at launch")
        let root = rootView(second)
        XCTAssertEqual(root.sidebarWidth, ImageListPanel.width)
        XCTAssertEqual(viewerView(second).frame.width, root.bounds.width - ImageListPanel.width,
                       "the first frame would not fit beside the list")
        second.open([urls[0]])
        // Checked in the run-loop turn the list appears in: never before the image is sharp.
        var builtWhileDecoding = false
        XCTAssertTrue(spin(10) {
            guard self.panel(second) != nil else { return false }
            builtWhileDecoding = !(second.displayedFile?.name == "IMG_0000.jpg" && second.shownTierForTests.map { $0 >= .screen } == true)
            return true
        }, "the list was not built after the first frame")
        XCTAssertFalse(builtWhileDecoding, "the list was built before the image was sharp")
        let list = try XCTUnwrap(panel(second))
        XCTAssertFalse(list.isHidden)
        XCTAssertTrue(spin(10) { list.files.count == 10 }, "the list did not follow the folder's listing: \(list.files.count) rows")
        second.perform(.imageList)
        XCTAssertFalse(state.isImageListOpen())
        XCTAssertEqual(viewerView(second).frame.width, root.bounds.width)
    }

    /// A headless viewer without a store of its own keeps the state in memory: the test runner's defaults are not
    /// written.
    func testAHeadlessViewerNeverWritesTheDefaults() throws {
        let before = UserDefaults.standard.object(forKey: ViewerUIState.imageListKey) as? Bool
        let store = ConfigStore(url: root.appendingPathComponent("other.toml"))
        let viewer = ViewerWindowController(configStore: store, presentation: .headless)
        defer {
            viewer.window?.close()
            spin(0.05)
        }
        viewer.showEmpty(nil, ordersIn: true)
        viewer.perform(.imageList)
        XCTAssertTrue(viewer.isImageListOpen)
        viewer.perform(.imageList)
        viewer.perform(.imageList)
        XCTAssertEqual(UserDefaults.standard.object(forKey: ViewerUIState.imageListKey) as? Bool, before)
    }

    /// Launched without a document (the Dock, Spotlight), with the list open at the last quit: the empty window's first
    /// frame comes first, the list after it. The viewer is built in `applicationWillFinishLaunching` and the window shown
    /// in a main-queue turn after `applicationDidFinishLaunching`, so a build the viewer scheduled itself would run first.
    func testWithoutADocumentTheListIsBuiltAfterTheFirstFrame() throws {
        let viewer = try makeViewer(uiState: .inMemory(imageListOpen: true), thumbnailMaker: ThumbnailRecorder().maker)
        spin(0.2)
        XCTAssertNil(panel(viewer), "the list was built before the window was shown")
        XCTAssertEqual(rootView(viewer).sidebarWidth, ImageListPanel.width, "the first frame would not fit beside the list")
        viewer.showEmpty(nil, ordersIn: true)
        XCTAssertEqual(viewer.window?.isVisible, true)
        XCTAssertNil(panel(viewer), "the list was built in the turn of the first frame")
        XCTAssertTrue(spin(2) { self.panel(viewer) != nil }, "the list was not built after the first frame")
        XCTAssertEqual(panel(viewer)?.table.numberOfRows, 0)
        XCTAssertEqual(panel(viewer)?.isHidden, false)
    }

    /// The photo opened at launch has a preview but no sharp tier (its screen decode fails before or after the preview
    /// lands): the preview stays on screen, and the list open at the last quit is built all the same, its thumbnails
    /// not held back for a sharp tier that will not come.
    func testASharpTierThatFailsDoesNotHoldTheListBack() throws {
        for (name, previewDelay, sharpFailureDelay) in [("fails-first.jpg", 0.3, 0.0), ("fails-after.jpg", 0.0, 0.4)] {
            let decoder = RecordingDecoder()
            decoder.failingSharp = [name]
            decoder.previewDelay = previewDelay
            decoder.sharpFailureDelay = sharpFailureDelay
            let url = writeImage(folder.appendingPathComponent(name), width: 2400, height: 1600, gray: 0.4)
            // Written a minute ago: a failure is reported at once (one moments after a write waits for the file to settle).
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: url.path)
            let viewer = try makeViewer(uiState: .inMemory(imageListOpen: true), thumbnailMaker: ThumbnailRecorder().maker,
                                        decoder: decoder)
            viewer.open([url])
            XCTAssertTrue(spin(10) { viewer.pipeline.stats.failures > 0 && viewer.shownTierForTests == .preview }, name)
            XCTAssertTrue(spin(5) { self.panel(viewer) != nil }, "\(name): the list was never built")
            let list = try XCTUnwrap(panel(viewer))
            XCTAssertFalse(list.thumbnails.isPaused, "\(name): the list waits for a sharp tier that will not come")
            XCTAssertEqual(viewer.displayedFile?.name, name)
            XCTAssertEqual(viewer.shownTierForTests, .preview, "\(name): the preview left the screen")
            viewer.window?.close()
            spin(0.05)
            try FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Following the viewer

    func testTheSelectionFollowsNavigationAndStaysInView() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        viewer.titleQuietTime = 0.2
        let urls = writeFolder(400)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertEqual(list.table.numberOfRows, 400)
        for step in 1...3 {
            viewer.perform(.next)
            XCTAssertEqual(list.selectedRow, step)
        }
        // Down to the last row in view, then one beyond it, and back up past the top: see `stepPastTheEdge`.
        let edge = rowsOnScreen(list).upperBound - 1
        viewer.perform(.jump(edge - viewer.pipeline.index))
        XCTAssertTrue(spin(2) { self.isWhollyInView(list, edge) }, "row \(edge) is not in view")
        stepPastTheEdge(viewer, list, .next, to: edge + 1)
        stepPastTheEdge(viewer, list, .next, to: edge + 2)
        let top = rowsOnScreen(list).lowerBound + 1
        viewer.perform(.jump(top - viewer.pipeline.index))
        XCTAssertTrue(spin(2) { self.isWhollyInView(list, top) }, "row \(top) is not in view")
        stepPastTheEdge(viewer, list, .previous, to: top - 1)
        for action in [Action.last, .jump(-10), .first, .jump(10), .jump(10), .jump(10)] {
            let before = rowsOnScreen(list)
            viewer.perform(action)
            display(viewer)
            let row = viewer.pipeline.index
            XCTAssertEqual(list.selectedRow, row, action.id)
            // A row farther than one beyond the rows in view is not scrolled to in the navigation's turn, which would
            // tile a screenful of rows there: once the image is sharp (or cannot be opened), in a turn of its own.
            if row < before.lowerBound - 1 || row > before.upperBound {
                XCTAssertEqual(rowsOnScreen(list), before, "\(action.id): the list scrolled in the navigation's turn")
            }
            XCTAssertTrue(spin(5) { self.isOnScreen(list, row) }, "\(action.id): row \(row) is not in view (\(rowsOnScreen(list)))")
            // The table's own selection (VoiceOver's) follows once browsing pauses, as the window's title does.
            XCTAssertTrue(spin(viewer.titleQuietTime + 2) {
                list.table.selectedRow == row && list.table.numberOfSelectedRows == 1
            }, action.id)
            display(viewer)
            // The highlight is the row view's own layer (AppKit draws no selection): only the selected row shows it.
            var highlighted: [Int] = []
            list.table.enumerateAvailableRowViews { rowView, index in
                let layer: CALayer? = self.property(rowView, "highlight")
                if layer?.isHidden == false { highlighted.append(index) }
            }
            XCTAssertEqual(highlighted, [row], action.id)
        }
        // After a far jump the table holds no row beyond the rows on screen (it made a screenful), until the image on
        // screen comes next to their edge: steps back past the top edge then come into view with the layers alone too.
        viewer.perform(.last)
        XCTAssertTrue(spin(5) { self.isWhollyInView(list, viewer.pipeline.index) && list.shift == 0 }, "End was not followed")
        XCTAssertFalse(list.table.holdsMargin)
        let uncovered = list.seenRect.minY + list.scrollView.contentInsets.top
        let first = try XCTUnwrap(rowsOnScreen(list).first { list.table.rect(ofRow: $0).minY >= uncovered })
        let end = list.scrollView.contentView.bounds
        viewer.perform(.jump(first - viewer.pipeline.index))
        XCTAssertTrue(spin(2) { list.shift == 0 })
        XCTAssertEqual(list.scrollView.contentView.bounds, end, "row \(first) was not wholly in view")
        for row in stride(from: first - 1, through: first - 3, by: -1) { stepPastTheEdge(viewer, list, .previous, to: row) }
        XCTAssertTrue(list.table.holdsMargin)
        // Rows are reused: only about a screenful exists, of 400.
        var rowViews = 0
        list.table.enumerateAvailableRowViews { _, _ in rowViews += 1 }
        XCTAssertLessThan(rowViews, 2 * rowsOnScreen(list).count + 8, "\(rowViews) row views for \(rowsOnScreen(list).count) rows on screen")
    }

    func testAClickShowsThatImage() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(12, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        try click(list, row: 5, in: viewer)
        XCTAssertEqual(viewer.pipeline.index, 5)
        XCTAssertEqual(list.selectedRow, 5)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img05.jpg" }, "\(viewer.displayedFile?.name ?? "nothing") on screen")
        // Keys stay the viewer's.
        XCTAssertFalse(viewer.window?.firstResponder === list.table)
        let right = String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_RightArrow, characters: right)))
        XCTAssertEqual(viewer.pipeline.index, 6)
        XCTAssertEqual(list.selectedRow, 6)
    }

    /// A filter turned on in a run of steps at the edge of the rows in view reloads the rows: in that turn the table holds
    /// no row beyond the rows on screen, and the next turn makes the row ahead (nothing scrolls in it), so that the next
    /// step still comes into view with the layers alone.
    func testAfterAReloadAtTheEdgeTheNextStepStillMovesLayersAlone() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        viewer.titleQuietTime = 0.2
        let urls = writeSequence(60, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let edge = rowsOnScreen(list).upperBound - 1
        viewer.perform(.jump(edge - viewer.pipeline.index))
        XCTAssertTrue(spin(2) { self.isWhollyInView(list, edge) }, "row \(edge) is not in view")
        stepPastTheEdge(viewer, list, .next, to: edge + 1)
        XCTAssertTrue(list.table.holdsMargin)
        // Every photo is unflagged: the filter keeps them all, a set of its own.
        let reloads = list.reloadCount
        viewer.perform(.filter("unflagged"))
        XCTAssertEqual(list.reloadCount, reloads + 1, "the filter did not reload the rows")
        XCTAssertFalse(list.table.holdsMargin, "the reload's turn made rows beyond the rows on screen")
        XCTAssertTrue(isWhollyInView(list, edge + 1))
        stepPastTheEdge(viewer, list, .next, to: edge + 2)
    }

    /// A click right after a step at the edge of the rows in view, before the clip view made the scroll the layers show,
    /// shows the image of the row drawn under the pointer.
    func testAClickRightAfterAStepAtTheEdgeShowsTheRowUnderThePointer() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(60, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let edge = rowsOnScreen(list).upperBound - 1
        viewer.perform(.jump(edge - viewer.pipeline.index))
        XCTAssertTrue(spin(2) { self.isWhollyInView(list, edge) && list.shift == 0 }, "row \(edge) is not in view")
        display(viewer)
        viewer.perform(.next)
        XCTAssertNotEqual(list.shift, 0, "the step did not scroll by the layers")
        // Where the user sees row `edge - 2`: its layer as Core Animation draws it, in the window.
        let row = edge - 2
        let drawn = try XCTUnwrap(drawnFrame(list, row))
        let point = list.scrollView.convert(NSPoint(x: drawn.midX, y: drawn.midY), to: nil)
        try click(list, at: point, in: viewer)
        XCTAssertEqual(viewer.pipeline.index, row, "the click showed another row's image than the one under the pointer")
        XCTAssertEqual(list.selectedRow, row)
        XCTAssertEqual(list.shift, 0)
    }

    /// The table holds the row beyond each edge of the rows on screen only once the image on screen is next to that
    /// edge. A far jump (End, here, and a jump up past the rows in view) makes no row in the turns after its own while
    /// its image decodes: the list follows it with a screenful of its own once the image is sharp, which would throw
    /// away a row made beyond the rows where the list was. Nor does a reload while the user has scrolled the rows away
    /// from the image on screen. Once the list followed the jump into the middle of the set, the turn after holds the
    /// row beyond the edge, and the next step past it moves layers alone.
    func testOnlyTheImageOnScreenAtAnEdgeMakesTheRowBeyondIt() throws {
        let decoder = RecordingDecoder()
        // Every decode of the viewer's takes as long as a large photo's: a far jump's image decodes for a while.
        decoder.laneDelay = 0.5
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker, decoder: decoder)
        viewer.titleQuietTime = 0.2
        let urls = writeSequence(100, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        drainMainQueue()
        XCTAssertFalse(list.table.holdsMargin, "the first row, at the top: no row beyond the rows on screen")
        func farJump(_ action: Action, to row: Int, line: UInt = #line) {
            XCTAssertFalse(isOnScreen(list, row), line: line)
            let clip = list.scrollView.contentView.bounds, cells = list.cellRequests
            viewer.perform(action)
            display(viewer)
            XCTAssertEqual(list.selectedRow, row, line: line)
            XCTAssertTrue(list.thumbnails.isPaused, "row \(row)'s image is not decoding", line: line)
            spin(0.1)
            XCTAssertTrue(list.thumbnails.isPaused, "row \(row)'s image is decoded already", line: line)
            XCTAssertEqual(list.cellRequests, cells, "a row was made before the list followed the jump to row \(row)",
                           line: line)
            XCTAssertFalse(list.table.holdsMargin, line: line)
            XCTAssertEqual(list.scrollView.contentView.bounds, clip, line: line)
            XCTAssertTrue(spin(5) { !list.thumbnails.isPaused && self.isOnScreen(list, row) },
                          "the list did not follow the jump to row \(row)", line: line)
            drainMainQueue(line: line)
        }
        farJump(.last, to: 99)
        XCTAssertFalse(list.table.holdsMargin, "the last row: no row beyond the bottom edge, and the top edge is far")
        farJump(.jump(-50), to: 49)
        XCTAssertTrue(list.table.holdsMargin, "row 49 at the top edge of the rows in view: the row above was not made")
        stepPastTheEdge(viewer, list, .previous, to: 48)
        // The user scrolls the rows away from the image on screen, below it and then above it; another set (every photo
        // unflagged: the filter keeps them all, then all photos again) reloads them where they are.
        for away in [95, 0] {
            list.table.scrollRowToVisible(away)
            display(viewer)
            XCTAssertFalse(isOnScreen(list, 48))
            let reloads = list.reloadCount
            viewer.perform(.filter("unflagged"))
            display(viewer)
            XCTAssertEqual(list.reloadCount, reloads + 1, "the filter did not reload the rows")
            XCTAssertFalse(isOnScreen(list, 48), "the reload scrolled to the image on screen")
            let cells = list.cellRequests
            drainMainQueue()
            spin(0.1)
            XCTAssertEqual(list.cellRequests, cells, "the turn after the reload made a row beyond the rows on screen, "
                           + "row \(away) in view")
            XCTAssertFalse(list.table.holdsMargin)
        }
    }

    /// In the picks-only view the list shows the picks (with the photo on screen while it stays); flags follow P and U.
    func testThePicksOnlyViewListsThePicks() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(10, width: 320, height: 240)
        let ops = FileOperations()
        for i in [2, 5, 7] { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[i])), of: urls[i]) }
        guard FileOperations.isPicked(urls[2]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[2]])
        XCTAssertTrue(spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && picks?.count == 3
        }, "the picks were not read")
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let flagged = { Set(self.cells(list).filter(\.isPick).compactMap { $0.file?.name }) }
        XCTAssertEqual(flagged(), ["img02.jpg", "img05.jpg", "img07.jpg"])

        viewer.perform(.picksOnly)
        display(viewer)
        XCTAssertEqual(list.files.map(\.name), ["img02.jpg", "img05.jpg", "img07.jpg"])
        XCTAssertEqual(list.table.numberOfRows, 3)
        XCTAssertEqual(list.selectedRow, 0)
        viewer.perform(.next)
        XCTAssertEqual(list.selectedRow, 1)
        viewer.perform(.flag("none"))
        display(viewer)
        XCTAssertEqual(flagged(), ["img02.jpg", "img07.jpg"], "the un-picked photo still shows its flag")
        XCTAssertEqual(list.files.map(\.name), ["img02.jpg", "img05.jpg", "img07.jpg"], "it stays until the user moves on")
        // Moving on drops its row: the others keep theirs, none is made anew.
        let reloads = list.reloadCount
        viewer.perform(.next)
        display(viewer)
        XCTAssertEqual(list.files.map(\.name), ["img02.jpg", "img07.jpg"])
        XCTAssertEqual(list.table.numberOfRows, 2)
        XCTAssertEqual(list.selectedRow, 1)
        XCTAssertEqual(list.reloadCount, reloads, "moving on from an un-picked photo made every row anew")
        XCTAssertEqual(cells(list).compactMap { $0.file?.name }.sorted(), ["img02.jpg", "img07.jpg"])

        viewer.perform(.picksOnly)
        display(viewer)
        XCTAssertEqual(list.table.numberOfRows, 10)
        XCTAssertEqual(list.selectedRow, 7)
        viewer.perform(.previous)
        viewer.perform(.flag("pick"))
        XCTAssertEqual(flagged(), ["img02.jpg", "img06.jpg", "img07.jpg"], "P flags the row in the same turn")
    }

    /// Several folders opened together (#91): each row names its folder too, as the HUD and the title do, so the same name
    /// in two folders makes two rows one can tell apart. One folder's rows show the names alone.
    func testRowsOfSeveralFoldersNameTheirFolder() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let trip = root.appendingPathComponent("Trip", isDirectory: true)
        let home = root.appendingPathComponent("Home", isDirectory: true)
        writeSequence(2, in: trip, width: 320, height: 240)
        writeSequence(2, in: home, width: 320, height: 240)
        openAndWait(viewer, [trip, home], file: "img00.jpg")
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let names = {
            self.rowsOnScreen(list).compactMap {
                (list.table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? ImageListCell)?.accessibilityLabel()
            }
        }
        XCTAssertEqual(names(), ["Trip › img00.jpg", "Trip › img01.jpg", "Home › img00.jpg", "Home › img01.jpg"])
        openAndWait(viewer, [trip], file: "img00.jpg")
        display(viewer)
        XCTAssertEqual(names(), ["img00.jpg", "img01.jpg"])
    }

    /// The table prepares rows beyond the visible ones, which come on screen as they are: a pick that changes while such
    /// a row is out of view (here an undo of P on another photo) shows when it scrolls in.
    func testFlagsFollowInRowsPreparedOutOfView() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeFolder(60)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let below = rowsOnScreen(list).upperBound + 1
        viewer.perform(.jump(below))
        viewer.perform(.flag("pick"))
        guard spin(2, until: { FileOperations.isPicked(urls[below]) }) else { throw XCTSkip("volume does not store Finder tags") }
        viewer.perform(.first)
        // The list follows a far jump in a turn of its own.
        XCTAssertTrue(spin(5) { self.isOnScreen(list, 0) })
        display(viewer)
        XCTAssertFalse(isOnScreen(list, below))
        // As the table does on screen (responsive scrolling): the row below the visible ones is made ahead of time.
        XCTAssertNotNil(list.table.rowView(atRow: below, makeIfNecessary: true))
        let row = { self.cells(list).first { $0.file?.name == urls[below].lastPathComponent } }
        XCTAssertEqual(try XCTUnwrap(row(), "the row was not made").isPick, true)
        // The undo is synchronous: the row follows in the same turn.
        viewer.perform(.undo)
        XCTAssertFalse(FileOperations.isPicked(urls[below]), "the undo did not clear the flag")
        XCTAssertEqual(try XCTUnwrap(row(), "the row left the table").isPick, false, "the row out of view kept its old flag")
    }

    /// A change of image looks up no row's pick (it looked up every row's, at every step): the rows' flags are looked up
    /// anew, in the same turn, only when the picks change (P, U), not when the tags read for the photos shown and their
    /// neighbours find what was known.
    func testAStepLooksUpNoPick() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(30, width: 320, height: 240)
        try FileOperations().setTags(FileOperations.flag("pick", in: FileOperations.tags(of: urls[3])), of: urls[3])
        guard FileOperations.isPicked(urls[3]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(10) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && picks?.count == 1
        }, "the picks were not read")
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let flagged = { Set(self.cells(list).filter(\.isPick).compactMap { $0.file?.name }) }
        XCTAssertEqual(flagged(), ["img03.jpg"])
        let refreshes = list.pickRefreshes
        for _ in 0..<6 {
            viewer.perform(.next)
            // The tags of the photo shown and of its neighbours are read, off the main thread, and land.
            spin(0.2)
        }
        XCTAssertEqual(viewer.pipeline.index, 6)
        XCTAssertEqual(list.pickRefreshes, refreshes, "a step looked up the rows' picks")
        viewer.perform(.flag("pick"))
        XCTAssertEqual(list.pickRefreshes, refreshes + 1)
        XCTAssertEqual(flagged(), ["img03.jpg", "img06.jpg"], "P flags the row in the same turn")
        viewer.perform(.flag("none"))
        XCTAssertEqual(flagged(), ["img03.jpg"], "U clears the flag in the same turn")
        XCTAssertEqual(list.pickRefreshes, refreshes + 2)
        spin(0.3)
        viewer.perform(.previous)
        XCTAssertEqual(list.pickRefreshes, refreshes + 2, "a step looked up the rows' picks")
    }

    /// The rows follow a file operation, its undo, files another app adds, and a file saved anew (its thumbnail is made
    /// again, for its new version).
    func testRowsFollowFileOperationsAndRescans() throws {
        let thumbnails = ThumbnailRecorder()
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker)
        let urls = writeSequence(6, width: 320, height: 240)
        openAndWait(viewer, [urls[1]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let names = { list.files.map(\.name) }
        // The file operation and its undo move one row each: no row is made anew.
        let reloads = list.reloadCount
        viewer.perform(.move("./_out"))
        display(viewer)
        XCTAssertEqual(names(), ["img00.jpg", "img02.jpg", "img03.jpg", "img04.jpg", "img05.jpg"])
        XCTAssertEqual(list.table.numberOfRows, 5)
        XCTAssertEqual(list.selectedRow, 1)
        XCTAssertEqual(Set(cells(list).compactMap { $0.file?.name }), Set(names()), "rows of files that left remain")
        viewer.perform(.undo)
        display(viewer)
        XCTAssertEqual(names(), (0..<6).map { String(format: "img%02d.jpg", $0) })
        XCTAssertEqual(list.table.numberOfRows, 6)
        XCTAssertEqual(list.selectedRow, 1)
        XCTAssertEqual(list.reloadCount, reloads, "a file operation or its undo made every row anew")
        for row in rowsOnScreen(list) {
            XCTAssertEqual((list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageListCell)?.file?.name,
                           names()[row], "row \(row)")
        }

        writeImage(folder.appendingPathComponent("img02b.jpg"), width: 320, height: 240, gray: 0.3)
        XCTAssertTrue(spin(30) { names().contains("img02b.jpg") }, "a file another app added is not listed: \(names())")
        display(viewer)
        XCTAssertEqual(names()[3], "img02b.jpg")
        XCTAssertTrue(spin(5) { thumbnails.count("img02b.jpg") == 1 }, "the new row has no thumbnail")

        XCTAssertTrue(spin(10) { thumbnails.count("img03.jpg") >= 1 }, "img03's row has no thumbnail")
        spin(0.2)
        let made = thumbnails.count("img03.jpg")
        // Under memory pressure NSCache evicts on its own, and a row configured again makes its thumbnail again.
        if list.thumbnails.evicted == 0 { XCTAssertEqual(made, 1, "made again for the same version") }
        let before = try XCTUnwrap(list.files.first { $0.name == "img03.jpg" })
        atomicallyReplace(urls[3], width: 640, height: 480, gray: 0.9, type: .jpeg)
        XCTAssertTrue(spin(30) {
            guard let now = list.files.first(where: { $0.name == "img03.jpg" }), now.version != before.version else { return false }
            self.display(viewer)
            return self.cells(list).first { $0.file?.name == "img03.jpg" }
                .map { $0.key == ThumbnailLoader.key(now) && !$0.needsThumbnail } ?? false
        }, "the photo saved anew kept its old thumbnail")
        XCTAssertGreaterThan(thumbnails.count("img03.jpg"), made)
    }

    /// A file written in place (no event on its folder: the viewer restamps it with what `stat` sees when it reaches it)
    /// gets a thumbnail of its new version. The list tells that from the set's revision: it keeps no array of the set,
    /// which would make each restamp copy the whole set and free replaced sets on the main thread.
    func testAFileWrittenInPlaceGetsANewThumbnail() throws {
        let thumbnails = ThumbnailRecorder()
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker)
        let urls = writeSequence(4, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        // By type: an empty array of anything casts to `[ImageFile]`.
        XCTAssertFalse(Mirror(reflecting: list).children.contains {
            type(of: $0.value) == [ImageFile].self || type(of: $0.value) == [ImageFile]?.self
        }, "the list keeps an array of the set")
        XCTAssertTrue(spin(5) { thumbnails.count("img02.jpg") == 1 })
        let before = try XCTUnwrap(list.files.first { $0.name == "img02.jpg" })
        let other = writeImage(root.appendingPathComponent("other.jpg"), width: 640, height: 480, gray: 0.9)
        let handle = try FileHandle(forWritingTo: urls[2])
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: try Data(contentsOf: other))
        try handle.close()
        viewer.perform(.jump(2))
        XCTAssertTrue(spin(10) { list.files[2].version != before.version }, "not restamped")
        XCTAssertTrue(spin(10) {
            self.display(viewer)
            return thumbnails.count("img02.jpg") == 2
        }, "no thumbnail for the version written in place")
    }

    /// A new set with the same image on screen (files another app adds) leaves the rows the user scrolled to where they
    /// are, also when a file comes in above them: no jump back to the selected row, which a click would then miss. The
    /// selected row stays in view when it was in view.
    func testANewSetKeepsTheRowsTheUserScrolledTo() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeFolder(300)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        // The user scrolls down to row 200 (the trackpad: the image on screen stays).
        list.table.scrollRowToVisible(216)
        display(viewer)
        let top = { self.rowsOnScreen(list).lowerBound }
        let topName = { list.files[top()].name }
        let before = topName()
        XCTAssertGreaterThan(top(), 150)
        func rescan(adding name: String) {
            let count = list.files.count
            writeImage(folder.appendingPathComponent(name), width: 64, height: 48, gray: 0.5)
            XCTAssertTrue(spin(30) { list.files.count == count + 1 }, "\(name) was not listed")
            display(viewer)
        }
        // After the rows in view, then above them.
        rescan(adding: "IMG_0300.jpg")
        XCTAssertEqual(topName(), before, "the list jumped back to the image on screen")
        rescan(adding: "IMG_0005a.jpg")
        XCTAssertEqual(topName(), before, "a file above the rows in view moved them")
        XCTAssertEqual(list.selectedRow, 0)
        XCTAssertEqual(viewer.pipeline.index, 0)
        XCTAssertFalse(isOnScreen(list, 0))

        // The file of the top row in view (under the title bar) leaves the set, deleted or renamed by another app: the
        // other rows in view stay where they are.
        func rescan(removing name: String, renamingTo newName: String? = nil) throws {
            let count = list.files.count
            let url = folder.appendingPathComponent(name)
            if let newName {
                try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(newName))
            } else {
                try FileManager.default.removeItem(at: url)
            }
            XCTAssertTrue(spin(30) { list.files.count == count - (newName == nil ? 1 : 0) && !list.files.contains { $0.name == name } },
                          "\(name) is still listed")
            display(viewer)
        }
        for newName in [nil, "IMG_1999.jpg"] {
            let top = rowsOnScreen(list).lowerBound
            let shownNames = rowsOnScreen(list).map { list.files[$0].name }
            let second = list.files[top + 1].name
            let place = list.table.rect(ofRow: top + 1).minY - list.scrollView.contentView.bounds.minY
            try rescan(removing: list.files[top].name, renamingTo: newName)
            let row = try XCTUnwrap(list.files.firstIndex { $0.name == second })
            XCTAssertEqual(list.table.rect(ofRow: row).minY - list.scrollView.contentView.bounds.minY, place,
                           "\(newName == nil ? "a deletion" : "a rename") of the top row's file moved the rows in view "
                           + "(\(shownNames.prefix(3)) → \(rowsOnScreen(list).prefix(3).map { list.files[$0].name }))")
            XCTAssertFalse(isOnScreen(list, 0), "the list jumped back to the image on screen")
        }
        // Two new sets in one turn, without a layout between them: the first reload left no rows to read.
        let shownTop = topName()
        let revision = viewer.pipeline.filesRevision
        list.update(revision: revision &+ 1000, index: viewer.pipeline.index, viewerBusy: false, picks: 0)
        list.update(revision: revision &+ 1001, index: viewer.pipeline.index, viewerBusy: false, picks: 0)
        display(viewer)
        XCTAssertEqual(topName(), shownTop, "a second reload before a layout jumped back to the image on screen")
        XCTAssertFalse(isOnScreen(list, 0))

        // The image on screen in view: it stays in view, the rows with it.
        viewer.perform(.jump(205))
        display(viewer)
        let selected = list.selectedRow
        XCTAssertTrue(isOnScreen(list, selected))
        let shown = topName()
        rescan(adding: "IMG_0010a.jpg")
        XCTAssertEqual(list.selectedRow, selected + 1)
        XCTAssertTrue(isOnScreen(list, selected + 1), "the selected row left the view")
        XCTAssertEqual(topName(), shown)
    }

    /// A file operation on the photo on screen and its undo move one row, and make none anew: above the rows the user
    /// scrolled to, those stay where they are; in view, the rows below it move up or down, and the photo that takes its
    /// place is selected where it was. Every row shows its file.
    func testAFileOperationMovesOneRow() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(80, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let reloads = list.reloadCount
        func rowsShowTheirFiles(_ label: String) {
            for row in rowsOnScreen(list) {
                XCTAssertEqual((list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageListCell)?.file?.name,
                               list.files[row].name, "\(label): row \(row)")
            }
        }
        // The user scrolled down: the photo on screen (img00) is above the rows in view.
        list.table.scrollRowToVisible(50)
        display(viewer)
        let marker = list.files[rowsOnScreen(list).lowerBound + 3].name
        let place = { () -> CGFloat in
            let row = list.files.firstIndex { $0.name == marker } ?? 0
            return list.table.rect(ofRow: row).minY - list.scrollView.contentView.bounds.minY
        }
        let offset = place()
        viewer.perform(.move("./_out"))
        display(viewer)
        XCTAssertEqual(list.table.numberOfRows, 79)
        XCTAssertEqual(place(), offset, "the rows in view moved when a row above them left")
        XCTAssertEqual(list.files[0].name, "img01.jpg")
        XCTAssertEqual(list.selectedRow, 0)
        rowsShowTheirFiles("after the move")
        viewer.perform(.undo)
        display(viewer)
        XCTAssertEqual(list.table.numberOfRows, 80)
        XCTAssertEqual(place(), offset, "the rows in view moved when a row above them came back")
        XCTAssertEqual(list.selectedRow, 0)
        rowsShowTheirFiles("after the undo")
        // The photo back on screen is far from the rows in view: the list follows once it is sharp.
        XCTAssertTrue(spin(5) { self.isOnScreen(list, 0) }, "the list did not follow the photo on screen")
        display(viewer)

        // The photo on screen in view: the rows below its row move up, and the next photo is selected in its place.
        viewer.perform(.jump(5))
        display(viewer)
        let top = { list.table.rect(ofRow: 5).minY - list.scrollView.contentView.bounds.minY }
        let y = top()
        viewer.perform(.move("./_out"))
        display(viewer)
        XCTAssertEqual(list.files[5].name, "img06.jpg")
        XCTAssertEqual(list.selectedRow, 5)
        XCTAssertEqual(top(), y, "the list scrolled")
        rowsShowTheirFiles("after a move in view")
        viewer.perform(.undo)
        display(viewer)
        XCTAssertEqual(list.files[5].name, "img05.jpg")
        XCTAssertEqual(list.selectedRow, 5)
        XCTAssertEqual(top(), y, "the list scrolled")
        rowsShowTheirFiles("after its undo")
        XCTAssertEqual(list.reloadCount, reloads, "a file operation or its undo made every row anew")
    }

    /// Another folder, or a photo of it, opened while the list is open: its rows are made once the opened image is sharp,
    /// in a main-queue turn of their own, never in the open's turn nor in the turn of the image's first frame (delivered
    /// here as in a turn of its own); until then the rows show the set before, select nothing and take no click. A photo
    /// opened alone (its folder is listed after it) may show its own row before its folder's.
    func testAnOpenedFolderIsListedOnceItsImageIsSharp() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let mine = writeSequence(30, width: 320, height: 240)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(8, in: other, prefix: "o", width: 320, height: 240)
        openAndWait(viewer, [mine[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertEqual(list.table.numberOfRows, 30)
        var reloads = list.reloadCount
        // The folder is listed in open's own turn, as at launch.
        viewer.presentsSynchronously = true
        viewer.open([other])
        viewer.presentsSynchronously = false
        XCTAssertEqual(viewer.pipeline.files.count, 8)
        XCTAssertEqual(list.table.numberOfRows, 30, "the rows were made in the open's turn")
        XCTAssertTrue(viewer.pipeline.waitForCurrent(timeout: 5), "o00.jpg was not decoded")
        XCTAssertEqual(viewer.displayedFile?.name, "o00.jpg")
        XCTAssertEqual(list.table.numberOfRows, 30, "the rows were made in the turn of the first frame")
        XCTAssertEqual(list.reloadCount, reloads)
        display(viewer)
        XCTAssertEqual(list.selectedRow, 0, "a row of the folder before was selected")
        try click(list, row: 5, in: viewer)
        XCTAssertEqual(viewer.pipeline.index, 0, "a click on a row of the folder before navigated")
        XCTAssertTrue(spin(5) { list.table.numberOfRows == 8 }, "the rows never followed the opened folder")
        XCTAssertTrue(viewer.shownTierForTests.map { $0 >= .screen } ?? false, "the rows were made before the image was sharp")
        XCTAssertEqual(list.reloadCount, reloads + 1)
        display(viewer)
        XCTAssertEqual(list.selectedRow, 0)
        XCTAssertEqual(Set(cells(list).compactMap { $0.file?.name }), Set((0..<8).map { String(format: "o%02d.jpg", $0) }))
        try click(list, row: 5, in: viewer)
        XCTAssertEqual(viewer.pipeline.index, 5)

        // A photo of the first folder: its folder is listed after it, and the rows follow once, on its row.
        spin(0.3)
        reloads = list.reloadCount
        viewer.open([mine[20]])
        XCTAssertEqual(list.table.numberOfRows, 8, "the rows were made in the open's turn")
        XCTAssertTrue(viewer.pipeline.waitForCurrent(timeout: 5), "img20.jpg was not decoded")
        XCTAssertEqual(viewer.displayedFile?.name, "img20.jpg")
        XCTAssertEqual(list.table.numberOfRows, 8, "the rows were made in the turn of the first frame")
        XCTAssertEqual(list.reloadCount, reloads)
        XCTAssertTrue(spin(5) { list.table.numberOfRows == 30 && !viewer.isListingPendingForTests }, "the rows never followed")
        spin(0.3)
        XCTAssertLessThanOrEqual(list.reloadCount, reloads + 2, "the rows were made anew for every set the open went through")
        display(viewer)
        XCTAssertEqual(list.selectedRow, 20)
        XCTAssertTrue(isOnScreen(list, 20))
    }

    /// A far jump's row is scrolled to once the image is sharp. A new set with that image on screen before then (a file
    /// another app adds) keeps it waiting, and the list follows once it is. Closed with that scroll still to come, the
    /// list shows the selected row when it opens again, also after a new set came meanwhile.
    func testAFarJumpIsFollowedThroughANewSet() throws {
        let decoder = RecordingDecoder()
        let urls = writeFolder(200)
        // The last photo shows its preview at once; its sharp tier takes a while, then fails (the list follows then).
        let last = urls[199].lastPathComponent
        writeImage(urls[199], width: 320, height: 240, gray: 0.4)
        // Written a minute ago: the failure is reported at once (one moments after a write waits for the file to settle).
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: urls[199].path)
        decoder.failingSharp = [last]
        decoder.sharpFailureDelay = 1.5
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker, decoder: decoder)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        viewer.perform(.last)
        display(viewer)
        XCTAssertFalse(isOnScreen(list, 199), "the far jump scrolled in its turn")
        writeImage(folder.appendingPathComponent("IMG_0100a.jpg"), width: 64, height: 48, gray: 0.5)
        XCTAssertTrue(spin(5) { list.files.count == 201 }, "the new file was not listed")
        try XCTSkipUnless(list.thumbnails.isPaused, "\(last)'s sharp tier came before the new set")
        display(viewer)
        XCTAssertEqual(list.selectedRow, 200)
        XCTAssertFalse(isOnScreen(list, 200), "the new set scrolled to the photo on screen before it was sharp")
        XCTAssertTrue(spin(5) { self.isOnScreen(list, 200) }, "the list never followed the far jump")

        // Back to the first photo (sharp already: the list follows in the next turn), from rows far below it, the list
        // closed before that turn, a new set while it is closed, then opened again.
        list.table.scrollRowToVisible(list.table.numberOfRows - 1)
        display(viewer)
        XCTAssertFalse(isOnScreen(list, 0))
        viewer.perform(.first)
        viewer.perform(.imageList)
        spin(0.1)
        writeImage(folder.appendingPathComponent("IMG_0005a.jpg"), width: 64, height: 48, gray: 0.5)
        XCTAssertTrue(spin(5) { viewer.pipeline.files.count == 202 }, "the new file was not listed")
        viewer.perform(.imageList)
        display(viewer)
        XCTAssertEqual(list.selectedRow, 0)
        XCTAssertTrue(isOnScreen(list, 0), "opened again, the list did not show the photo on screen")
    }

    /// Opening the list shrinks the viewer view and the image refits to it, from the tier on screen: nothing is decoded
    /// again, either way.
    func testTheToggleRefitsWithoutDecodingAgain() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let url = writeImage(folder.appendingPathComponent("photo.jpg"), width: 1600, height: 1000, gray: 0.4)
        openAndWait(viewer, [url])
        XCTAssertTrue(spin(10) { viewer.shownTierForTests.map { $0 >= .screen } ?? false })
        // Until the pipeline has nothing left to decode (a preview of the photo may follow its screen tier).
        var last = -1
        for _ in 0..<30 {
            spin(0.3)
            let now = viewer.pipeline.stats.decodes
            if now == last, viewer.pipeline.queuedDecodes == 0 { break }
            last = now
        }
        let renderer = renderer(viewer)
        let decodes = viewer.pipeline.stats.decodes
        let shown = try XCTUnwrap(renderer.image)
        let fullScale = renderer.effectiveScale
        let width = viewerView(viewer).frame.width
        viewer.perform(.imageList)
        XCTAssertEqual(viewerView(viewer).frame.width, width - ImageListPanel.width)
        XCTAssertLessThan(renderer.effectiveScale, fullScale, "the image did not refit to the narrower view")
        let view = viewerView(viewer).bounds.size, backing = Double(viewer.window?.backingScaleFactor ?? 2)
        let fit = min(Double(view.width) * backing / 1600, Double(view.height) * backing / 1000)
        XCTAssertEqual(renderer.effectiveScale, fit, accuracy: 1e-6, "not fitted to the narrower view")
        XCTAssertTrue(renderer.image?.pixels === shown.pixels, "another tier is on screen")
        spin(0.3)
        viewer.perform(.imageList)
        XCTAssertEqual(renderer.effectiveScale, fullScale, accuracy: 1e-9)
        spin(0.3)
        XCTAssertEqual(viewer.pipeline.stats.decodes, decodes, "the toggle decoded again")
        XCTAssertTrue(renderer.image?.pixels === shown.pixels)
    }

    /// In both full-screen modes the list stays at the right edge (instant full screen: the window has the screen's
    /// size, off every screen when headless).
    func testFullScreenKeepsTheList() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(4, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        let window = try XCTUnwrap(viewer.window)
        display(viewer)
        // In a window the rows start below the (transparent) title bar.
        let titleBar = window.frame.height - window.contentLayoutRect.height
        XCTAssertGreaterThan(titleBar, 0)
        XCTAssertEqual(list.scrollView.contentInsets.top, titleBar)
        viewer.perform(.fullscreen)
        display(viewer)
        XCTAssertFalse(window.styleMask.contains(.titled), "not in instant full screen")
        let root = rootView(viewer)
        XCTAssertEqual(root.bounds.size, window.frame.size)
        XCTAssertEqual(list.frame.maxX, root.bounds.maxX)
        XCTAssertEqual(list.frame.width, ImageListPanel.width)
        XCTAssertEqual(list.frame.height, root.bounds.height - root.topInset)
        XCTAssertEqual(viewerView(viewer).frame.width, root.bounds.width - ImageListPanel.width)
        XCTAssertEqual(list.scrollView.contentInsets.top, 0, "a gap where the title bar was")
        viewer.perform(.next)
        XCTAssertEqual(list.selectedRow, 1)
        viewer.perform(.fullscreen)
        display(viewer)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertEqual(viewerView(viewer).frame.width, root.bounds.width - ImageListPanel.width)
        XCTAssertEqual(list.scrollView.contentInsets.top, titleBar)
        assertNothingOnScreen()
    }

    // MARK: Thumbnails

    /// Thumbnails are made off the main thread, two at a time at most, for the rows on screen only (the table holds no
    /// row beyond them while the image on screen is not next to their edge); rows that leave before theirs started take
    /// it with them, and those made are not made again.
    func testThumbnailsAreMadeOffTheMainThreadForTheRowsOnScreen() throws {
        let thumbnails = ThumbnailRecorder(delay: 0.02)
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker)
        let urls = writeFolder(500)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let firstScreen = Set(rowsOnScreen(list).map { list.files[$0].name })
        XCTAssertGreaterThan(firstScreen.count, 5)
        XCTAssertTrue(spin(10) { list.thumbnails.pendingCount == 0 }, "\(list.thumbnails.pendingCount) thumbnails still pending")
        let made = thumbnails.made
        XCTAssertFalse(made.contains { $0.onMainThread }, "a thumbnail was made on the main thread")
        XCTAssertEqual(Set(made.map(\.name)), firstScreen, "made for rows that are not on screen")
        XCTAssertLessThanOrEqual(thumbnails.mostAtOnce, ThumbnailLoader.lanes)
        XCTAssertTrue(cells(list).filter { firstScreen.contains($0.file?.name ?? "") }.allSatisfy { !$0.needsThumbnail })

        // Scroll far and back at once: the rows that left before their thumbnails started never get one.
        for row in [499, 0, 250] {
            list.table.scrollRowToVisible(row)
            display(viewer)
        }
        XCTAssertTrue(spin(10) { list.thumbnails.pendingCount == 0 })
        XCTAssertGreaterThan(list.thumbnails.cancelled, 0, "no job was dropped")
        let lastScreen = Set(rowsOnScreen(list).map { list.files[$0].name })
        XCTAssertTrue(lastScreen.isSubset(of: Set(thumbnails.made.map(\.name))))
        XCTAssertLessThan(thumbnails.made.count, firstScreen.count * 4, "thumbnails for rows passed over")
        // Back to the first screen by jumping far and back before the list followed (End, Home): only the first screen's
        // rows come into view, from the cache (unless memory pressure made NSCache let some go).
        let before = thumbnails.made.count
        viewer.perform(.last)
        viewer.perform(.first)
        XCTAssertTrue(spin(5) { self.isOnScreen(list, 0) }, "the list did not follow Home")
        display(viewer)
        spin(0.2)
        if list.thumbnails.evicted == 0 {
            XCTAssertEqual(thumbnails.made.count, before, "cached thumbnails were made again")
            for name in firstScreen { XCTAssertEqual(thumbnails.count(name), 1, name) }
        } else {
            print("image list: the cache evicted \(list.thumbnails.evicted) thumbnails (memory pressure), not checked")
        }
    }

    /// No thumbnail starts while the viewer decodes the image on screen; they follow once it is sharp.
    func testThumbnailsWaitForTheImageOnScreen() throws {
        let thumbnails = ThumbnailRecorder()
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker)
        let urls = writeSequence(40, width: 2400, height: 1600)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(10) { viewer.shownTierForTests.map { $0 >= .screen } ?? false })
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertTrue(spin(10) { list.thumbnails.pendingCount == 0 })
        // The last photo is far beyond the prefetch: its decode starts with the key press.
        viewer.perform(.last)
        // The photo before stays on screen until the last one has pixels.
        let sharp = { viewer.displayedFile?.name == "img39.jpg" && viewer.shownTierForTests.map { $0 >= .screen } == true }
        try XCTSkipIf(sharp(), "the last photo was decoded already")
        XCTAssertTrue(list.thumbnails.isPaused, "thumbnails may start beside the decode of the image on screen")
        let made = thumbnails.made.count
        display(viewer)
        XCTAssertEqual(thumbnails.made.count, made)
        XCTAssertTrue(spin(10, until: sharp))
        XCTAssertFalse(list.thumbnails.isPaused)
        XCTAssertTrue(spin(10) { thumbnails.count("img39.jpg") >= 1 }, "the rows on screen got no thumbnails")
    }

    /// While the window is closed (the app stays resident) nothing is made for the list: the pipeline decodes nothing
    /// ahead then, and a file the list would decode is for a window nobody sees. Reopened, the rows get theirs.
    func testNothingIsMadeForTheListWhileTheWindowIsClosed() throws {
        let thumbnails = ThumbnailRecorder()
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker)
        let urls = writeFolder(300)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertTrue(spin(10) { list.thumbnails.pendingCount == 0 && !thumbnails.made.isEmpty })
        viewer.window?.close()
        XCTAssertTrue(list.thumbnails.isPaused)
        // Rows come into the list's view while the window is closed (as a rescan's would).
        let made = thumbnails.made.count
        list.table.scrollRowToVisible(250)
        display(viewer)
        let far = Set(rowsOnScreen(list).map { list.files[$0].name })
        XCTAssertGreaterThan(far.count, 5)
        spin(0.3)
        XCTAssertEqual(thumbnails.made.count, made, "thumbnails were made while the window was closed")
        XCTAssertGreaterThan(list.thumbnails.pendingCount, 0, "the rows asked for nothing")
        viewer.reopen()
        XCTAssertFalse(list.thumbnails.isPaused)
        XCTAssertTrue(spin(10) { far.isSubset(of: Set(thumbnails.made.map(\.name))) }, "the rows got no thumbnails")
    }

    /// Each thumbnail comes from the cheapest source, decided when its job starts: a tier the viewer holds (also one that
    /// landed while the job waited), else the file's embedded preview, else a decode of the file, which is handed to the
    /// pipeline to run once it is idle (on the hardware lane for a HEIC). A tier that lands while that decode waits is
    /// used instead, and a pause (the viewer decodes the image on screen) holds the waiting decodes in the pipeline.
    func testThumbnailsComeFromTheCheapestSource() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        let pixels = try XCTUnwrap(pool.make(width: 64, height: 48, layout: .bgra8, alpha: .opaque,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        let tier = DecodedImage(pixels: pixels, tier: .screen, fullWidth: 640, fullHeight: 480, orientation: .up,
                                isHDR: false, decodeNanos: 0)
        let names = ["p0.jpg", "p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg", "p5.jpg", "d6.heic", "d7.heic", "d8.png"]
        let files = names.map { name in
            ImageFile(url: folder.appendingPathComponent(name), name: name, byteSize: 100, modified: 1, fileID: 0)
        }
        // Files named d… have no embedded preview.
        let thumbnails = ThumbnailRecorder(needsDecode: { $0.hasPrefix("d") })
        let loader = ThumbnailLoader(maxPixelSize: ImageListPanel.thumbnailPixels, maker: thumbnails.maker)
        var held: Set<String> = ["p0.jpg", "p3.jpg"]
        loader.tier = { file in held.contains(file.name) ? tier : nil }
        // The pipeline: idle only when the test says so.
        var idle: [(ticket: Int, lane: DecodeLane, work: @Sendable () -> Void)] = []
        var tickets = 0
        loader.whenIdle = { lane, work in
            tickets += 1
            idle.append((tickets, lane, work))
            return tickets
        }
        loader.cancelIdle = { ticket in
            guard let i = idle.firstIndex(where: { $0.ticket == ticket }) else { return false }
            idle.remove(at: i)
            return true
        }
        loader.isPaused = true
        for file in files { loader.request(file, key: ThumbnailLoader.key(file)) }
        held.insert("p5.jpg")  // landed while the jobs waited
        loader.isPaused = false
        XCTAssertTrue(spin(5) { loader.pendingCount == 3 && idle.count == 3 }, "\(loader.pendingCount) pending")
        XCTAssertEqual(Set(thumbnails.made.filter(\.fromTier).map(\.name)), ["p0.jpg", "p3.jpg", "p5.jpg"])
        XCTAssertEqual(Set(thumbnails.made.filter { !$0.fromTier }.map(\.name)), ["p1.jpg", "p2.jpg", "p4.jpg"])
        XCTAssertFalse(thumbnails.made.contains { $0.decoded }, "a file was decoded before the pipeline was idle")
        // HEIC decodes take the HEVC engine, the PNG's a core.
        XCTAssertEqual(idle.filter { $0.lane == .hardware }.count, 2)
        XCTAssertEqual(idle.filter { $0.lane == .cpu }.count, 1)
        XCTAssertEqual(loader.madeFromTiers, 3)

        // A tier of d6 lands while its decode waits: the thumbnail is drawn from it.
        held.insert("d6.heic")
        loader.tierLanded(files[6])
        XCTAssertTrue(spin(5) { thumbnails.count("d6.heic") == 1 })
        XCTAssertEqual(thumbnails.made.first { $0.name == "d6.heic" }?.fromTier, true)
        XCTAssertEqual(idle.count, 2)

        // The viewer decodes the image on screen again: the decodes that wait are held where they are, and let go after
        // it; none is taken back or handed to the pipeline again.
        var holds: [Bool] = []
        loader.holdIdle = { holds.append($0) }
        let handed = tickets
        loader.isPaused = true
        XCTAssertEqual(holds, [true], "the pipeline's idle work was not held")
        XCTAssertEqual(idle.count, 2, "a waiting decode was taken back")
        loader.isPaused = false
        XCTAssertEqual(holds, [true, false])
        XCTAssertEqual(idle.count, 2)
        XCTAssertEqual(tickets, handed, "waiting decodes were handed to the pipeline again")

        // The pipeline is idle: the decodes run, one after the other, off the main thread.
        var ran = 0
        while !idle.isEmpty {
            DispatchQueue.global(qos: .utility).async(execute: idle.removeFirst().work)
            ran += 1
            XCTAssertTrue(spin(5) { loader.madeByDecoding == ran })
        }
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(Set(thumbnails.made.filter(\.decoded).map(\.name)), ["d7.heic", "d8.png"])
        XCTAssertFalse(thumbnails.made.contains { $0.onMainThread })
        XCTAssertEqual(loader.made, names.count)

        // The list's loader asks the viewer's pipeline for the smallest tier it holds.
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeSequence(6, width: 1200, height: 800)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        XCTAssertTrue(spin(20) { viewer.pipeline.files.contains { viewer.pipeline.smallestTier(for: $0) != nil } },
                      "the pipeline holds no tier")
        for file in viewer.pipeline.files {
            XCTAssertTrue(list.thumbnails.tier(file)?.pixels === viewer.pipeline.smallestTier(for: file)?.pixels, file.name)
        }
    }

    /// The row of the photo on screen takes its thumbnail from the viewer's tier of it; rows of files the viewer holds
    /// nothing of have their files decoded, and never beside a decode of the viewer's (the image on screen, its
    /// prefetch, a full resolution).
    func testFilesAreDecodedForTheirThumbnailsOnlyWhenTheViewerIsIdle() throws {
        let decoder = RecordingDecoder()
        // The viewer's decodes take as long as a photo's (the files are small).
        decoder.laneDelay = 0.03
        // No file has an embedded preview, as the corpus's nav/ photos.
        let thumbnails = ThumbnailRecorder(needsDecode: { _ in true })
        let besideTheViewer = Locked<[String]>([])
        thumbnails.onDecode = { name in
            if decoder.laneDecodesInFlight > 0 { besideTheViewer.mutate { $0.append(name) } }
        }
        let viewer = try makeViewer(thumbnailMaker: thumbnails.maker, decoder: decoder)
        let urls = writeFolder(300, real: 40)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        viewer.perform(.jump(30))
        display(viewer)
        XCTAssertTrue(spin(10) { viewer.displayedFile?.name == "IMG_0030.jpg" && viewer.shownTierForTests.map { $0 >= .screen } == true })
        XCTAssertTrue(spin(10) { thumbnails.count("IMG_0030.jpg") > 0 })
        XCTAssertEqual(thumbnails.made.first { $0.name == "IMG_0030.jpg" }?.fromTier, true, "the photo on screen was decoded again")
        // Rows far from it (files the viewer cannot decode): theirs are decoded for the list.
        list.table.scrollRowToVisible(220)
        display(viewer)
        let far = Set(rowsOnScreen(list).map { list.files[$0].name })
        XCTAssertGreaterThan(far.count, 5)
        XCTAssertTrue(spin(30) { far.isSubset(of: Set(thumbnails.made.filter(\.decoded).map(\.name))) },
                      "rows without thumbnails: \(far.subtracting(thumbnails.made.map(\.name)).sorted())")
        XCTAssertEqual(besideTheViewer.value, [], "thumbnails decoded beside the viewer's decodes")
        XCTAssertTrue(spin(10) { list.thumbnails.pendingCount == 0 })
    }

    /// A tier no thumbnail can be drawn from (half floats, as OpenEXR and float TIFFs decode to, and the HDR screen tiers
    /// of `[decode] hdr`) counts as none: a file without an embedded preview gets one cheap job, then a decode handed to
    /// the pipeline, never cheap job after cheap job. Nor does a job that had a tier and made nothing go back to the cheap
    /// lanes.
    func testATierNoThumbnailCanBeDrawnFromCountsAsNone() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        func tier(_ layout: PixelLayout, hdr: Bool) throws -> DecodedImage {
            let space = CGColorSpace(name: layout == .rgba16f ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)!
            let pixels = try XCTUnwrap(pool.make(width: 64, height: 48, layout: layout,
                                                 alpha: layout == .rgba16f ? .premultiplied : .opaque, colorSpace: space))
            return DecodedImage(pixels: pixels, tier: .screen, fullWidth: 640, fullHeight: 480, orientation: .up,
                                isHDR: hdr, decodeNanos: 0)
        }
        let halfFloat = try tier(.rgba16f, hdr: false), hdr = try tier(.rgba16f, hdr: true), sdr = try tier(.bgra8, hdr: false)
        XCTAssertFalse(Thumbnail.canMake(from: halfFloat))
        XCTAssertFalse(Thumbnail.canMake(from: hdr))
        XCTAssertTrue(Thumbnail.canMake(from: sdr))
        // PNGs have no embedded preview.
        let files = ["float.png", "hdr.png"].map { name in
            let url = writeImage(folder.appendingPathComponent(name), width: 64, height: 48, gray: 0.5, type: .png)
            return ImageFile(url: url, name: name, byteSize: 100, modified: 1, fileID: 0)
        }
        let counts = CountingMaker()
        let loader = ThumbnailLoader(maxPixelSize: ImageListPanel.thumbnailPixels, maker: counts.maker())
        loader.tier = { $0.name == "float.png" ? halfFloat : hdr }
        var handed = 0
        loader.whenIdle = { _, _ in
            handed += 1
            return handed
        }
        for file in files { loader.request(file, key: ThumbnailLoader.key(file)) }
        XCTAssertTrue(spin(5) { handed == 2 }, "\(handed) decodes handed to the pipeline, cheap jobs: \(counts.cheap.value)")
        spin(0.3)
        XCTAssertEqual(counts.cheap.value, ["float.png": 1, "hdr.png": 1], "cheap jobs ran again")
        XCTAssertEqual(counts.givenATier.value, [:], "a tier no thumbnail can be drawn from was given to the maker")
        XCTAssertEqual(handed, 2)
        XCTAssertEqual(loader.made, 0)
        XCTAssertEqual(loader.pendingCount, 2, "the decodes no longer wait for the pipeline")

        // A maker that makes nothing from a tier it was given (here never anything): one cheap job, then the pipeline.
        let tries = Locked(0)
        let never = ThumbnailLoader.Maker(cheap: { _, _, _ in
            tries.mutate { $0 += 1 }
            return .needsDecode
        }, decode: { _, _ in nil })
        let stubborn = ThumbnailLoader(maxPixelSize: ImageListPanel.thumbnailPixels, maker: never)
        stubborn.tier = { _ in sdr }
        var decodes = 0
        stubborn.whenIdle = { _, _ in
            decodes += 1
            return decodes
        }
        stubborn.request(files[0], key: ThumbnailLoader.key(files[0]))
        XCTAssertTrue(spin(5) { decodes == 1 }, "\(tries.value) cheap jobs, no decode")
        spin(0.3)
        XCTAssertEqual(tries.value, 1, "a job that made nothing of its tier went back to the cheap lanes")
    }

    /// A folder of OpenEXR renders, which decode to half floats: no thumbnail can be drawn from the viewer's tiers of the
    /// photo on screen and its neighbours, so their rows get theirs as the others do, from a decode once the pipeline
    /// is idle (QuickLook, else ImageIO: 8-bit SDR), and the list settles.
    func testHalfFloatImagesGetThumbnailsAndTheListSettles() throws {
        let exr = try XCTUnwrap(UTType("com.ilm.openexr-image"))
        guard (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains(exr.identifier) == true else {
            throw XCTSkip("ImageIO cannot write OpenEXR here")
        }
        let urls = (0..<12).map { i in
            writeImage(folder.appendingPathComponent(String(format: "render%02d.exr", i)), width: 320, height: 240,
                       gray: CGFloat(i) / 12 + 0.05, type: exr)
        }
        let counts = CountingMaker()
        let viewer = try makeViewer(thumbnailMaker: counts.maker())
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(10) { viewer.shownTierForTests.map { $0 >= .screen } ?? false })
        let shown = try XCTUnwrap(viewer.pipeline.smallestTier(for: viewer.pipeline.files[0]))
        try XCTSkipIf(Thumbnail.canMake(from: shown), "ImageIO decoded the OpenEXR file to \(shown.pixels.layout)")
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertTrue(spin(30) { list.thumbnails.pendingCount == 0 && list.thumbnails.made == urls.count },
                      "\(list.thumbnails.pendingCount) pending, \(list.thumbnails.made) made; cheap jobs \(counts.cheap.value)")
        // At most a second one, drawing from an 8-bit preview the sweep took from QuickLook while the decode waited.
        XCTAssertTrue(counts.cheap.value.values.allSatisfy { $0 <= 2 }, "cheap jobs ran again: \(counts.cheap.value)")
        display(viewer)
        XCTAssertTrue(cells(list).allSatisfy { !$0.needsThumbnail }, "rows without thumbnails")
    }

    /// The real thumbnails reach the rows: small images, from the embedded previews or the viewer's.
    func testRowsShowTheirThumbnails() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(5, width: 900, height: 600)
        openAndWait(viewer, [urls[0]])
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        XCTAssertTrue(spin(10) { list.thumbnails.made >= 5 && self.cells(list).allSatisfy { !$0.needsThumbnail } },
                      "rows without thumbnails")
        XCTAssertEqual(cells(list).count, 5)
        for cell in cells(list) {
            let layer: CALayer = try XCTUnwrap(property(cell, "thumbnail"))
            let contents = try XCTUnwrap(layer.contents, cell.file?.name ?? "?")
            XCTAssertEqual(CFGetTypeID(contents as CFTypeRef), CGImage.typeID)
            let image = contents as! CGImage
            XCTAssertEqual(max(image.width, image.height), ImageListPanel.thumbnailPixels, cell.file?.name ?? "?")
            XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
        }
    }

    // MARK: The key, the menu, the help

    func testTheKeyTheMenuAndTheHelpShowTheList() throws {
        XCTAssertEqual(KeyLabels.menuChord(for: .imageList, in: Keymap.default), KeyChord(key: "t"))
        XCTAssertEqual(KeyLabels.title(.imageList), "Show Image List")
        let view = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "View" })
        XCTAssertTrue(view.lines.contains { $0.keys == "T" && $0.title == "Show Image List" }, "\(view.lines)")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let viewMenu = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        let item = try XCTUnwrap(viewMenu.items.first { ($0.representedObject as? ActionBox)?.action == .imageList })
        XCTAssertEqual(item.title, "Show Image List")
        XCTAssertEqual(item.keyEquivalent, "t")
        XCTAssertEqual(item.keyEquivalentModifierMask, [])

        // `t` toggles it in a viewer, and the menu item's check mark follows.
        let viewer = try makeViewer()
        let urls = writeSequence(2, width: 320, height: 240)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_T, characters: "t")))
        XCTAssertTrue(viewer.isImageListOpen)
        XCTAssertTrue(viewer.canPerform(.imageList, plainKeyEquivalent: false, keyWindow: nil))
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_T, characters: "t")))
        XCTAssertFalse(viewer.isImageListOpen)
    }

    // MARK: Speed

    /// Rule #1: with the list open a change of image costs the main thread what it costs without it. A step changes two
    /// rows' highlight layers; one at the edge of the rows in view (most steps of a run forward) scrolls one row with the
    /// clip view's layer, and the clip view follows in the next turn (`stepPastTheEdge`). A far jump (End and Home, `]`
    /// and `[` beyond the rows in view) only selects its row, and the list follows once the image is sharp, in a turn of
    /// its own. A file operation on the photo on screen, its undo, and a step on from an un-picked photo in the picks-only
    /// view move one row. Measured with the window's layout and display pass and the Core Animation commit.
    ///
    /// Measured so that a busy machine slows both sides alike (#153): in interleaved rounds, each action from the same
    /// settled state (`measureNavigation`). An action costs the best of its rounds in each of the two parts of the main
    /// thread's wall time that are its own: its CPU time, and the time it is blocked (waiting on a lock, a reply, a timer:
    /// `BlockedTime`), bounded where a navigation without the list is hardly ever blocked. A thread that a busy runner
    /// keeps waiting to run is charged for neither (the wall time is printed beside them). And the turn of every action
    /// with the list open is counted: the table asks for no cell in it (a reload of any rows, or a scroll that tiles
    /// rows, would ask for some), or for one in a one-row change, and the list looks up no row's pick (the picks did not
    /// change).
    func testNavigationCostsTheSameWithTheListOpen() throws {
        let viewer = try makeViewer()
        let urls = writeSequence(60, width: 1600, height: 1067)
        // Every photo a pick, for the picks-only view below (left out where the volume stores no Finder tags).
        let ops = FileOperations()
        for url in urls { try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url) }
        let tags = FileOperations.isPicked(urls[0])
        openAndWait(viewer, [urls[0]])
        if tags {
            XCTAssertTrue(spin(10) {
                let picks: PickSet? = self.property(viewer, "picks")
                return picks?.isReading == false && picks?.count == urls.count
            }, "the picks were not read")
        }
        // `]` and `[` from the row before the last one in view of the default window (17 rows): each lands beyond the
        // rows in view, but for the first step back. Forward from the first photo: 16 steps within the rows in view, 24
        // at their edge.
        var moves = [
            NavigationMove(name: "next / previous", start: 0, actions: [.next, .previous], rounds: 10),
            NavigationMove(name: "End / Home", start: 0, actions: [.last, .first], rounds: 10),
            NavigationMove(name: "] / [ at the edge", start: 15,
                           actions: Array(repeating: .jump(10), count: 4) + Array(repeating: .jump(-10), count: 4),
                           rounds: 10),
            NavigationMove(name: "40 × next from the first photo", start: 0, actions: Array(repeating: .next, count: 40),
                           rounds: 4),
            NavigationMove(name: "move to a folder and undo", start: 20, actions: [.move("./_out"), .undo], rounds: 10),
        ]
        if tags {
            moves.append(NavigationMove(name: "next from an un-picked photo, picks only", start: 0, view: .picksOnly,
                                        before: .flag("none"), actions: [.next], rounds: 10))
        }
        // Built and laid out before the first round, so that no round pays for that, once the image on screen is sharp:
        // the list opened while the viewer decodes that image holds idle work, and closed before it is sharp it keeps the
        // hold until it opens again.
        guard settleNavigation(viewer, "before the list is built") else { return }
        viewer.perform(.imageList)
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        viewer.perform(.imageList)
        guard !viewer.pipeline.holdsIdleWork else { return XCTFail("the closed list holds idle work") }
        func side(_ open: Int) { if viewer.isImageListOpen != (open == 1) { viewer.perform(.imageList) } }
        // Counted in each action's turn: the cells the table asks for, its reloads, and the look-ups of the rows' picks
        // (none with the list closed).
        guard let costs = measureNavigation(viewer, moves, sides: ("with the list closed", "with the list open"),
                                            side: side, counters: { [list.cellRequests, list.reloadCount,
                                                                     list.pickRefreshes] }) else {
            return
        }
        for (m, move) in moves.enumerated() {
            print(costs.report(m) + "; with the list open at most \(costs.most(0, m, 1)) cells asked for in a turn, "
                  + "\(costs.total(1, m, 1)) reloads, \(costs.total(2, m, 1)) look-ups of the rows' picks")
            // A row moved in or out (`removeRows` / `insertRows`, the rows' layout and the commit) costs about what the
            // navigation itself costs, on a slow machine as on a fast one: 1–2 ms of CPU time on an M4 Pro, 4 ms on its
            // efficiency cores. So a one-row change may cost 4× as much with the list open, or 4 ms more. The reload of
            // every row in view that it replaces costs 4–5× as much: the counts below catch that one. The list waits for
            // nothing in the turn (a lock or a queue it shares with its thumbnails or the text rasteriser, a sleep).
            let oneRow = move.before != nil || move.actions.contains(.undo)
            costs.assertBounds(m, factor: oneRow ? 4 : 2, plus: oneRow ? 4 : 1)
            XCTAssertEqual(costs.total(1, m, 1), 0, "\(move.name): the list reloaded its rows in the turn of a navigation")
            XCTAssertEqual(costs.total(2, m, 1), 0,
                           "\(move.name): the list looked up its rows' picks in the turn of a navigation")
            XCTAssertLessThanOrEqual(costs.most(0, m, 1), oneRow ? 1 : 0,
                                     "\(move.name): the table asked for cells in the navigation's turn")
        }
    }

    /// The list opens quickly (built, then a screenful of rows) on 5,000 images, and toggles (a resize and a refit)
    /// in a few milliseconds.
    func testOpeningAndTogglingTheListIsQuick() throws {
        let viewer = try makeViewer(thumbnailMaker: ThumbnailRecorder().maker)
        let urls = writeFolder(5000)
        openAndWait(viewer, [urls[0]])
        display(viewer)
        spin(0.5)
        let window = try XCTUnwrap(viewer.window)
        var started = Trace.now()
        viewer.perform(.imageList)
        window.displayIfNeeded()
        CATransaction.flush()
        let firstMs = Trace.ms(since: started)
        let list = try XCTUnwrap(panel(viewer))
        XCTAssertEqual(list.table.numberOfRows, 5000)
        var toggles: [Double] = []
        for _ in 0..<10 {
            spin(0.1)
            started = Trace.now()
            viewer.perform(.imageList)
            window.displayIfNeeded()
            CATransaction.flush()
            toggles.append(Trace.ms(since: started))
        }
        // From the first image to the last: one row selected and scrolled into view, the rows reused.
        spin(0.1)
        started = Trace.now()
        viewer.perform(.last)
        window.displayIfNeeded()
        CATransaction.flush()
        let lastMs = Trace.ms(since: started)
        var rowViews = 0
        list.table.enumerateAvailableRowViews { _, _ in rowViews += 1 }
        print(String(format: "image list on 5,000 images: first open %.2f ms, toggle median %.2f ms (min %.2f, max %.2f), "
                     + "first → last image %.2f ms, %d row views", firstMs, toggles.sorted()[toggles.count / 2],
                     toggles.min() ?? 0, toggles.max() ?? 0, lastMs, rowViews))
        XCTAssertLessThan(firstMs, 250, "a regression guard: ~10 ms on an M4 Pro")
        XCTAssertLessThan(toggles.sorted()[toggles.count / 2], 100)
        XCTAssertLessThan(rowViews, 100)
        XCTAssertEqual(list.selectedRow, 4999)
    }

    /// A scroll of the list by a screenful draws every row's name in its commit, on the main thread, and waits for no
    /// other thread there (#201). Drawn asynchronously, a large enough text layer (a row's name at 2×: 304 × 30 pixels)
    /// went to Core Animation's drawing queue, and the commit waited for it (`CABackingStoreGetFrontTexture`): 1.5 ms
    /// blocked per screenful (median) on an M4 Pro. At 1× (CI) the names were drawn inline and nothing waited, so the
    /// rows' text layers are checked too. Measured with the window's layout and display pass and the commit
    /// (`measureTurn`); the median of 12 scrolls, so that a busy machine's odd wait does not count.
    func testScrollingAScreenfulWaitsForNoOtherThread() throws {
        let viewer = try makeViewer(uiState: .inMemory(imageListOpen: true))
        let urls = writeFolder(400)
        openAndWait(viewer, [urls[0]])
        // Built once the image on screen is sharp.
        guard settleNavigation(viewer, "before the scrolls") else { return }
        let list = try XCTUnwrap(panel(viewer))
        display(viewer)
        let window = try XCTUnwrap(viewer.window)
        var texts: [CATextLayer] = []
        list.table.enumerateAvailableRowViews { row, _ in
            for case let cell as ImageListCell in row.subviews {
                texts += (cell.layer?.sublayers ?? []).compactMap { $0 as? CATextLayer }
            }
        }
        XCTAssertFalse(texts.isEmpty)
        XCTAssertFalse(texts.contains { $0.drawsAsynchronously }, "a row's text is drawn on another thread")
        let meter = BlockedTime()
        defer { meter.stop() }
        let clip = list.scrollView.contentView
        var commits: [Double] = [], blocked: [Double] = []
        for _ in 0..<12 {
            let parts = measureTurn(window, meter) {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + clip.bounds.height))
                list.scrollView.reflectScrolledClipView(clip)
            }
            blocked.append(parts[NavigationCosts.Part.blocked.rawValue])
            commits.append(parts[NavigationCosts.Part.blockedInCommit.rawValue])
            drainMainQueue()
            spin(0.05)
        }
        let median = { (values: [Double]) in values.sorted()[values.count / 2] }
        print(String(format: "image list, a scroll by a screenful at %.0f×: blocked %.3f ms median "
                     + "(in the commit %.3f)", window.backingScaleFactor, median(blocked), median(commits)))
        XCTAssertLessThan(median(commits), 0.2, "the commit of a scroll waits for another thread")
    }
}
