import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The sizes of the cells in the thumbnail grid (#115): the keys, a pinch and the whole set in view, what stays where it was on
/// screen, and what a size costs in files read. 880 by 480 points are in view: five photos a row, three rows of them at first.
final class GridSizeTests: GridMouseCase {
    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    private func side(_ grid: GridWindowController) -> CGFloat { grid.tiles.layout.cell.height }
    private func y(_ grid: GridWindowController) -> CGFloat { grid.scroll.contentView.bounds.minY }

    private func scroll(_ grid: GridWindowController, to y: CGFloat) {
        grid.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        grid.scroll.reflectScrolledClipView(grid.scroll.contentView)
    }

    /// How far below the top edge of what is in view the middle of a photo's cell is.
    private func middle(_ grid: GridWindowController, of photo: Int) -> CGFloat { grid.tiles.layout.frame(of: photo).midY - y(grid) }

    private func isWhole(_ grid: GridWindowController, _ photo: Int) -> Bool {
        let row = grid.tiles.layout.frame(of: photo), view = grid.scroll.contentView.bounds
        return row.minY >= view.minY && row.maxY <= view.maxY
    }

    /// Two fingers moved apart by `amount` of their distance, over a point of the window.
    private func pinch(_ grid: GridWindowController, _ amounts: [CGFloat], at point: CGPoint = CGPoint(x: 1, y: 1)) {
        for (i, amount) in amounts.enumerated() {
            grid.page.magnify(with: Pinch(amount, i == 0 ? .began : .changed, point))
        }
        grid.page.magnify(with: Pinch(0, .ended, point))
    }

    /// A gesture cannot be made as other events are.
    private final class Pinch: NSEvent {
        private let amount: CGFloat, step: NSEvent.Phase, point: CGPoint
        init(_ amount: CGFloat, _ phase: NSEvent.Phase, _ point: CGPoint) {
            (self.amount, step, self.point) = (amount, phase, point)
            super.init()
        }
        required init?(coder: NSCoder) { fatalError("unused") }
        override var magnification: CGFloat { amount }
        override var phase: NSEvent.Phase { step }
        override var locationInWindow: NSPoint { point }
    }

    // MARK: Sizes

    /// `=` and `-` change the cells, in the grid alone: the viewer stays behind it and its photo as large as it was. At the ends
    /// nothing happens. The size chosen last is kept for the next grid; any other `zoom.*` is about the picture and shows it.
    func testTheKeysGoThroughTheSizes() throws {
        let state = ViewerUIState.inMemory(), urls = writeSequence(60, width: 120, height: 80)
        var viewer = try makeViewer(uiState: state)
        openAndWait(viewer, [urls[0]])
        waitForPhoto(viewer)
        var grid = try openGrid(viewer)
        let zoom = renderer(viewer).effectiveScale
        XCTAssertEqual(state.gridCellSide(), 0, "nothing was chosen")
        for (key, sides) in [("=", [200, 256, 320, 400, 512, 512]), ("-", [400, 320, 256, 200, 160, 128, 96, 96])] as [(String, [CGFloat])] {
            for (i, wanted) in sides.enumerated() {
                XCTAssertTrue(self.key(viewer, key == "=" ? kVK_ANSI_Equal : kVK_ANSI_Minus, key, isRepeat: i > 1))
                XCTAssertEqual(side(grid), wanted)
                XCTAssertEqual(grid.tiles.layout.perTile, Int(880 / wanted))
                XCTAssertEqual(state.gridCellSide(), Double(wanted))
                assertInStep(viewer, "\(wanted)")
            }
        }
        XCTAssertTrue(viewer.gridInFront)
        XCTAssertEqual(renderer(viewer).effectiveScale, zoom)
        viewer.run([.zoomIn])
        XCTAssertEqual(side(grid), 128)
        escape(viewer)
        viewer.run([.grid])
        XCTAssertEqual(side(grid), 128, "opened again")

        for (kept, wanted) in [(128, 128), (130, 128), (4000, 512), (-3, 160), (0, 160), (.nan, 160)] as [(Double, CGFloat)] {
            state.setGridCellSide(kept)
            viewer.window?.close()
            viewer = try makeViewer(uiState: state)
            openAndWait(viewer, [urls[0]])
            viewer.run([.grid])
            grid = try XCTUnwrap(viewer.grid)
            grid.window?.setContentSize(NSSize(width: 880, height: 481))
            XCTAssertEqual(side(grid), wanted, "\(kept) was kept")
            assertInStep(viewer)
        }
        for action in [Action.zoomActual, .zoomFill, .zoomToggle, .zoomSet(2)] {
            viewer.run([action])
            XCTAssertFalse(viewer.gridInFront, action.id)
            viewer.run([.grid])
        }
        XCTAssertEqual(side(grid), 160)
    }

    /// The photo with the border keeps its place as well as it can, whole in every size; however often the size changes, back
    /// at the first one the page is where it was: in the middle, at both ends, on half a point (where that is a pixel), and with the
    /// row cut off.
    func testThePhotoWithTheBorderStaysInEverySize() throws {
        let (viewer, grid) = try openFolder(200)
        let last = grid.tiles.layout.size.height - 480, half = grid.window?.backingScaleFactor == 1 ? 0 : 0.5
        for (photo, top) in [(0, 0), (4, 0), (12, 0), (100, 3120), (103, 3000 + half), (100, 3260), (102, 2800), (199, last), (190, last),
                             (180, last - 77)] as [(Int, CGFloat)] {
            viewer.run([.jump(photo - viewer.pipeline.index)])
            scroll(grid, to: top)
            let start = y(grid), before = middle(grid, of: photo)
            XCTAssertEqual(start, top)
            for (larger, times) in [(true, 1), (false, 1), (true, 5), (false, 7), (true, 2)] {
                for _ in 0..<times {
                    viewer.run([larger ? .zoomIn : .zoomOut])
                    assertInStep(viewer, "\(photo) from \(top) at \(side(grid))")
                    if side(grid) == 160 { continue }
                    if side(grid) < 480 { XCTAssertTrue(isWhole(grid, photo), "\(photo) from \(top) at \(side(grid))") }
                    // Farther from where it was only as far as an end of the page or of the window has it.
                    let row = grid.tiles.layout.frame(of: photo), end = grid.page.frame.height - 480
                    if row.midY - before > 0, row.midY - before < end, isWhole(at: before, side(grid)) {
                        XCTAssertEqual(middle(grid, of: photo), before, accuracy: 0.5, "\(photo) from \(top) at \(side(grid))")
                    }
                }
                if side(grid) == 160 { XCTAssertEqual(y(grid), start, "\(photo) from \(top)") }
            }
            XCTAssertEqual(side(grid), 160)
        }
    }

    /// A cell of `side` whose middle is there is in view as a whole.
    private func isWhole(at middle: CGFloat, _ side: CGFloat) -> Bool { middle >= side / 2 && middle <= 480 - side / 2 }

    /// With the border out of view the first photo in view stays; a scroll in between chooses another.
    func testTheFirstPhotoInViewStays() throws {
        let (viewer, grid) = try openFolder(300)
        scroll(grid, to: 160 * 30 + 50)
        let before = middle(grid, of: 150)
        XCTAssertEqual(before, 30)
        viewer.run([.zoomIn])
        XCTAssertEqual(middle(grid, of: 150), 100, "its row is whole now")
        viewer.run([.zoomIn])
        XCTAssertEqual(middle(grid, of: 150), 128)
        viewer.run([.zoomOut])
        viewer.run([.zoomOut])
        XCTAssertEqual(y(grid), 160 * 30 + 50)
        XCTAssertEqual(viewer.pipeline.index, 0)

        scroll(grid, to: 160 * 30 + 130)
        viewer.run([.zoomOut])
        XCTAssertEqual(middle(grid, of: 155), 110, "of the first row there is hardly anything to see")
        scroll(grid, to: y(grid) + 128 * 3)  // the page scrolls on by its momentum
        let first = grid.tiles.layout.index(at: CGPoint(x: 60, y: y(grid) + 64)) ?? 0
        viewer.run([.zoomIn])
        XCTAssertTrue(isWhole(grid, first))
        XCTAssertGreaterThan(y(grid), 160 * 32, "it went back to where it was before the scroll")
        // Nor back once the border has moved.
        viewer.run([.zoomOut])
        viewer.run([.jump(150)])
        viewer.run([.zoomIn])
        XCTAssertTrue(isWhole(grid, 150))
        // One of the sizes has the border in view: back again it is out of view as before.
        viewer.run([.jump(-146)])
        scroll(grid, to: 170)
        XCTAssertFalse(grid.shows(4))
        viewer.run([.zoomOut, .zoomOut])
        XCTAssertTrue(grid.shows(4))
        viewer.run([.zoomIn, .zoomIn])
        XCTAssertEqual(y(grid), 170)
    }

    /// The window gets another size between two sizes of the cells: both come back, and so does the page.
    func testTheWindowIsResizedMeanwhile() throws {
        let (viewer, grid) = try openFolder(200, at: 100)
        scroll(grid, to: 160 * 19 - 30)
        let start = y(grid)
        viewer.run([.zoomIn])
        for size in [NSSize(width: 1500, height: 481), NSSize(width: 700, height: 900), NSSize(width: 880, height: 481)] {
            grid.window?.setContentSize(size)
            assertInStep(viewer, "\(size)")
            XCTAssertTrue(isWhole(grid, 100), "\(size)")
        }
        viewer.run([.zoomOut])
        XCTAssertEqual(y(grid), start)
        // Narrower than a cell: that is as wide as the window, and larger again with it.
        for _ in 0..<5 { viewer.run([.zoomIn]) }
        grid.window?.setContentSize(NSSize(width: 340, height: 481))
        XCTAssertEqual(side(grid), 340)
        assertInStep(viewer, "narrow")
        viewer.run([.zoomIn])
        XCTAssertEqual(side(grid), 340)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        XCTAssertEqual(side(grid), 512)
        XCTAssertTrue(viewer.gridInFront)
    }

    /// A window made lower leaves the border out of view: the first photo there stays then, and no longer the border.
    func testABorderThatIsOutOfViewByNowDoesNotStay() throws {
        let (viewer, grid) = try openFolder(300, at: 130)
        grid.window?.setContentSize(NSSize(width: 880, height: 1121))
        scroll(grid, to: 160 * 20)
        XCTAssertTrue(isWhole(grid, 100) && grid.shows(130))
        viewer.run([.zoomIn, .zoomOut])
        XCTAssertEqual(y(grid), 160 * 20)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        XCTAssertEqual(y(grid), 160 * 20)
        XCTAssertFalse(grid.shows(130))
        viewer.run([.zoomIn])
        XCTAssertTrue(isWhole(grid, 100), "\(middle(grid, of: 100))")
        XCTAssertFalse(grid.shows(130), "the page jumped to the border")
        assertInStep(viewer)
    }

    /// The border comes into view with the whole set: it stays then, and no longer the photo that was the first in view before.
    func testABorderThatIsInViewByNowStays() throws {
        let (viewer, grid) = try openFolder(200, at: 1, pick: { $0 % 5 < 2 })
        scroll(grid, to: 160 * 20)
        viewer.run([.picksOnly])
        XCTAssertEqual(viewer.pipeline.files.count, 80)
        XCTAssertFalse(grid.shows(viewer.pipeline.index))
        grid.window?.setContentSize(NSSize(width: 1300, height: 901))
        viewer.run([.zoomFit])
        XCTAssertEqual(grid.tiles.photosInView.count, 80)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        viewer.run([.zoomIn, .zoomIn, .zoomIn])
        XCTAssertEqual(side(grid), 200)
        XCTAssertTrue(isWhole(grid, viewer.pipeline.index), "the border is out of view: \(middle(grid, of: viewer.pipeline.index))")
        assertInStep(viewer)
    }

    /// The page ends at its last row in every size, in windows as high as no number of rows: in and out again at the end it is as it
    /// was. The strip that keeps the last row clear of the number of photos selected is there in the size it came with alone.
    func testThePageEndsAtItsLastRow() throws {
        let (viewer, grid) = try openFolder(300, at: 299)
        let clip = grid.scroll.contentView
        func assertEnds(_ message: String, line: UInt = #line) {
            XCTAssertEqual(grid.page.frame.height, max(clip.bounds.height, grid.tiles.layout.size.height), message, line: line)
            XCTAssertLessThanOrEqual(clip.bounds.maxY, grid.page.frame.height, message, line: line)
            assertInStep(viewer, message, line: line)
        }
        func go(to wanted: CGFloat) { while side(grid) != wanted { viewer.run([side(grid) < wanted ? .zoomIn : .zoomOut]) } }
        for (height, border) in [(521, 299), (521, 280), (521, 0), (673, 299), (673, 270), (673, 0)] as [(CGFloat, Int)] {
            for first in [96, 128, 200] as [CGFloat] {
                let message = "\(first) in \(height), \(border)"
                scroll(grid, to: 0)
                grid.window?.setContentSize(NSSize(width: 895, height: height))
                go(to: first)
                viewer.run([.jump(border - viewer.pipeline.index)])
                scroll(grid, to: grid.page.frame.height - clip.bounds.height)
                let start = y(grid)
                assertEnds(message)
                for next in [128, 160, 128, 96, 256, 160, 96] as [CGFloat] {
                    go(to: next)
                    assertEnds("\(message), at \(next)")
                }
                go(to: first)
                XCTAssertEqual(y(grid), start, message)

                viewer.run([.selectAll])
                scroll(grid, to: grid.page.frame.height - clip.bounds.height)
                scroll(grid, to: grid.page.frame.height - clip.bounds.height)
                viewer.run([.selectNone])
                let below = y(grid)
                XCTAssertGreaterThan(below, start, "nothing jumps, \(message)")
                go(to: 160)
                assertEnds("\(message), nothing selected any more")
                go(to: first)
                XCTAssertEqual(y(grid), below, message)
            }
        }
    }

    // MARK: Scroll bars

    /// Scroll bars that take room (a mouse is attached, or they always show), in every window that has the rows in view without one
    /// and not beside one, or the other way round: the rows are laid out once, and there is one only if there is something to scroll.
    func testScrollBarsThatTakeRoom() throws {
        for (count, width, heights) in [(1, 320, 296...324), (2, 400, 760...804), (1, 500, 476...504)] as [(Int, CGFloat, ClosedRange<Int>)] {
            let (viewer, grid) = try openFolder(count)
            grid.scroll.scrollerStyle = .legacy
            for _ in 0..<5 { viewer.run([.zoomIn]) }
            var shown = 0
            grid.onShow = { shown += 1 }
            for height in heights {
                shown = 0
                grid.window?.setContentSize(NSSize(width: width, height: CGFloat(height)))
                let room = grid.scroll.bounds.height, layout = grid.tiles.layout, message = "\(count) in \(width) by \(height)"
                XCTAssertLessThanOrEqual(shown, 3, message)
                XCTAssertEqual(layout.cell.height, width - 17, message)
                let scrolls = layout.size.height > room
                XCTAssertEqual(grid.scroll.contentView.bounds.width, scrolls ? width - 17 : width, message)
                XCTAssertEqual(layout.size.width, grid.scroll.contentView.bounds.width, message)
                assertInStep(viewer, message)
            }
            viewer.window?.close()
        }
        // The rows are where they were in a page as wide as that, and every size has them all in the width there is.
        let (viewer, grid) = try openFolder(200, at: 100)
        grid.scroll.scrollerStyle = .legacy
        for action in [Action.zoomIn, .zoomIn, .zoomOut, .zoomOut, .zoomOut, .zoomFit, .zoomIn] {
            viewer.run([action])
            XCTAssertEqual(grid.page.frame.width, 863, action.id)
            XCTAssertEqual(grid.tiles.layout.perTile, Int(863 / side(grid)), action.id)
            assertInStep(viewer, action.id)
        }
    }

    /// The whole set is in view if it is without the scroll bar there was.
    func testTheWholeSetWhereThereWasAScrollBar() throws {
        // As large as the window allows, not as the width beside a scroll bar would.
        let (few, page) = try openFolder(10)
        page.scroll.scrollerStyle = .legacy
        few.run([.zoomIn, .zoomIn, .zoomIn])
        XCTAssertEqual(page.scroll.contentView.bounds.width, 863)
        few.run([.zoomFit])
        XCTAssertEqual(side(page), 176, "five in a row")
        assertInStep(few)
        few.window?.close()

        let (viewer, grid) = try openFolder(45, at: 44)
        grid.scroll.scrollerStyle = .legacy
        viewer.run([.zoomIn])
        XCTAssertEqual(grid.scroll.contentView.bounds.width, 863)
        viewer.run([.zoomFit])
        XCTAssertEqual(side(grid), 96)
        XCTAssertEqual(grid.tiles.photosInView.count, 45)
        XCTAssertEqual(grid.scroll.contentView.bounds.width, 880)
        XCTAssertFalse(toast(viewer).contains("fit"), toast(viewer))
        assertInStep(viewer)
    }

    // MARK: Pictures

    /// In the turn of the new size every photo in view shows the picture it had, under its own name, in a row that is painted;
    /// a larger one follows, made once. Back again nothing is read, and nothing waits.
    func testTheNewSizeShowsThePicturesOfTheOldOne() throws {
        let recorder = ThumbnailRecorder(), viewer = try makeViewer(thumbnailMaker: recorder.maker)
        openAndWait(viewer, [writeSequence(30, width: 120, height: 80)[0]])
        let grid = try openGrid(viewer), loader = grid.tiles.loader
        XCTAssertTrue(spin(20) { loader.pendingCount == 0 && grid.tiles.picturesInView.missing == 0 })
        let width = try XCTUnwrap(loader.picture(of: viewer.pipeline.files[0])?.width)
        recorder.hold()
        for (action, side) in [(Action.zoomIn, 200), (.zoomIn, 256), (.zoomOut, 200), (.zoomOut, 160), (.zoomOut, 128), (.zoomFit, 110),
                               (.zoomIn, 128), (.zoomIn, 160)] as [(Action, CGFloat)] {
            let before = grid.tiles.stats
            viewer.run([action])
            XCTAssertEqual(self.side(grid), side)
            let rows = grid.tiles.layout.tiles(in: grid.scroll.contentView.bounds)
            XCTAssertEqual(grid.tiles.stats.paintedInTurn - before.paintedInTurn, rows.count, "\(side)")
            assertInStep(viewer, "\(side)")
            XCTAssertEqual(loader.picture(of: viewer.pipeline.files[0])?.width, width, "\(side)")
            if side <= 160 { XCTAssertEqual(grid.tiles.picturesInView.missing, 0, "\(side)") }
        }
        recorder.release()
        XCTAssertTrue(spin(20) { loader.pendingCount == 0 })
        // (Two jobs were out for a larger size when it was over.)
        let reads = recorder.jobs.count
        for action in [Action.zoomOut, .zoomFit, .zoomIn, .zoomIn] { viewer.run([action]) }
        XCTAssertTrue(spin(20) { loader.pendingCount == 0 })
        XCTAssertEqual(self.side(grid), 160)
        XCTAssertEqual(recorder.jobs.count, reads, "smaller and back again files were read")
        viewer.run([.zoomIn])
        XCTAssertTrue(spin(20) {
            loader.pendingCount == 0 && grid.tiles.photosInView.allSatisfy { loader.picture(of: $0.file)?.width == loader.box.width }
        })
        XCTAssertGreaterThan(loader.box.width, width)
    }

    // MARK: The whole set

    /// `zoom.fit`: every photo in cells as large as that allows. It stays so: one goes, a filter keeps fewer, the window grows.
    /// Again it changes nothing, and `=` and `-` go on from there. It is never the size the next grid begins with.
    func testTheWholeSetStaysInView() throws {
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        let state = ViewerUIState.inMemory(), (viewer, grid) = try openFolder(22, at: 9, uiState: state, pick: { $0 < 6 })
        func assertWhole(_ side: CGFloat, _ message: String, line: UInt = #line) {
            XCTAssertEqual(self.side(grid), side, message, line: line)
            XCTAssertEqual(grid.tiles.photosInView.count, viewer.pipeline.files.count, message, line: line)
            XCTAssertEqual(y(grid), 0, message, line: line)
            assertInStep(viewer, message, line: line)
        }
        for name in ["at first", "again"] {
            XCTAssertTrue(key(viewer, kVK_ANSI_0, "0", .command))
            assertWhole(120, name)  // seven in a row, four rows
        }
        XCTAssertTrue(viewer.gridInFront)
        XCTAssertEqual(state.gridCellSide(), 0)
        let compared = viewer.rescanStats.compared
        viewer.run([.trash])
        waitForListing(after: "trash", in: viewer, since: compared)
        XCTAssertEqual(viewer.pipeline.files.count, 21)
        assertWhole(125, "one went: seven in a row, three rows")
        viewer.run([.undo])
        XCTAssertTrue(spin(20) { viewer.pipeline.files.count == 22 })
        assertWhole(120, "and came back")
        viewer.run([.first, .picksOnly])
        assertWhole(240, "six picks")
        viewer.run([.picksOnly])
        grid.window?.setContentSize(NSSize(width: 1300, height: 701))
        assertWhole(175, "a larger window: seven in a row, four rows")
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        assertWhole(120, "the window as it was")
        viewer.run([.zoomIn])
        XCTAssertEqual(side(grid), 128)
        viewer.run([.picksOnly])
        XCTAssertEqual(side(grid), 128, "a size that was chosen stays")
        viewer.run([.picksOnly])
        viewer.run([.zoomFit])
        viewer.run([.zoomOut])
        XCTAssertEqual(side(grid), 96)
        viewer.run([.zoomFit])
        escape(viewer)
        viewer.run([.grid])
        XCTAssertEqual(side(grid), 96, "closed and opened again: the size chosen last")
        XCTAssertEqual(state.gridCellSide(), 96)
        XCTAssertNil(toastText(viewer).flatMap { $0.contains("fit") ? $0 : nil })
    }

    /// One photo, none, and more than fit: the cells have a largest and a smallest size, and a toast says when that is too large.
    func testTheWholeSetOfOneAndOfMany() throws {
        let (viewer, grid) = try openFolder(1)
        grid.window?.setContentSize(NSSize(width: 1500, height: 901))
        viewer.run([.zoomFit])
        XCTAssertEqual(side(grid), 512)
        assertInStep(viewer)
        grid.window?.setContentSize(NSSize(width: 880, height: 481))
        XCTAssertEqual(side(grid), 480)
        XCTAssertFalse(toast(viewer).contains("fit"))
        viewer.window?.close()

        let (many, page) = try openFolder(46, at: 45)
        scroll(page, to: 1120)
        many.run([.zoomFit])
        XCTAssertEqual(side(page), 96)
        XCTAssertEqual(toast(many), "46 photos do not all fit in the window, even at the smallest size")
        XCTAssertTrue(isWhole(page, 45))
        assertInStep(many)
        // One less, and they do.
        page.window?.setContentSize(NSSize(width: 980, height: 481))
        XCTAssertEqual(page.tiles.photosInView.count, 46)
        XCTAssertEqual(y(page), 0)
    }

    func testTheWholeSetOfNone() throws {
        let viewer = try makeViewer()
        viewer.run([.grid])
        let grid = try XCTUnwrap(viewer.grid)
        for action in [Action.zoomFit, .zoomIn, .zoomOut, .zoomOut] { viewer.run([action]) }
        XCTAssertEqual(grid.tiles.layout.count, 0)
        XCTAssertFalse(toast(viewer).contains("fit"))
        pinch(grid, [0.5])
    }

    // MARK: Pinching

    /// A pinch goes through the same sizes, each once the fingers are there; a hand that trembles stays in one. It may go through
    /// several at once, and turns back at once at an end.
    func testAPinchGoesThroughTheSizes() throws {
        let state = ViewerUIState.inMemory(), (viewer, grid) = try openFolder(200, at: 100, uiState: state)
        pinch(grid, [0.05, 0.05, 0.05])  // 185 of 200
        XCTAssertEqual(side(grid), 160)
        pinch(grid, [0.05, 0.05, 0.05, 0.05, 0.04])  // 202
        XCTAssertEqual(side(grid), 200)
        XCTAssertEqual(state.gridCellSide(), 200)
        var sides: Set<CGFloat> = []
        grid.onSide = { sides.insert($0) }
        pinch(grid, [0.29] + (0..<20).map { $0 % 2 == 0 ? -0.05 : 0.05 })  // about 256, to and fro
        XCTAssertEqual(sides, [256], "it flickers")
        pinch(grid, [1])
        XCTAssertEqual(side(grid), 512, "from 256 past 320 and 400")
        XCTAssertEqual(sides, [256, 512])
        pinch(grid, [1, 1, 1, -0.22])
        XCTAssertEqual(side(grid), 400, "beyond the end nothing is counted")
        pinch(grid, [-0.5, -0.9])
        XCTAssertEqual(side(grid), 96)
        assertInStep(viewer)
        XCTAssertTrue(viewer.gridInFront)
    }

    /// The photo under the pointer stays under it, in and out again, and the border where it is; in the margin it is as with the
    /// keys. With a sheet on the window, or a rectangle being drawn, a pinch does nothing.
    func testAPinchKeepsThePhotoUnderThePointer() throws {
        let (viewer, grid) = try openFolder(300, at: 100)
        scroll(grid, to: 160 * 19 - 30)
        let start = y(grid), photo = 107  // the third in its row, whose top is 350 below the top edge
        let point = grid.page.convert(middle(grid, photo), to: nil), before = middle(grid, of: photo)
        XCTAssertEqual(before, 430)
        pinch(grid, [0.3], at: point)
        XCTAssertEqual(side(grid), 200)
        XCTAssertEqual(middle(grid, of: photo), 380, "whole, at the bottom edge")
        pinch(grid, [-0.4], at: point)
        XCTAssertEqual(side(grid), 128)
        XCTAssertEqual(middle(grid, of: photo), 416, "whole, at the bottom edge")
        pinch(grid, [0.3], at: point)
        XCTAssertEqual(y(grid), start)
        XCTAssertEqual(viewer.pipeline.index, 100)
        // In the margin beside the photos.
        let place = middle(grid, of: 100)
        pinch(grid, [-0.3], at: grid.page.convert(CGPoint(x: 5, y: start + 300), to: nil))
        XCTAssertEqual(side(grid), 128)
        XCTAssertEqual(middle(grid, of: 100), place)
        viewer.run([.zoomIn])

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        grid.window?.beginSheet(sheet)
        pinch(grid, [1])
        XCTAssertEqual(side(grid), 160)
        grid.window?.endSheet(sheet)

        let ground = CGPoint(x: 5, y: start + 200)
        mouse(grid, .leftMouseDown, at: ground)
        mouse(grid, .leftMouseDragged, at: CGPoint(x: 200, y: start + 300))
        XCTAssertTrue(grid.page.isDrawing)
        pinch(grid, [1])
        XCTAssertEqual(side(grid), 160)
        XCTAssertFalse(selected(viewer).isEmpty)
        // A key is about what the rectangle holds: it is done with, and the size changes.
        let photos = selected(viewer)
        viewer.run([.zoomIn])
        XCTAssertFalse(grid.page.isDrawing)
        XCTAssertEqual(side(grid), 200)
        XCTAssertEqual(selected(viewer), photos)
        assertInStep(viewer)
    }

    /// The mouse is pressed on the ground, the size changes, and then it is dragged: the rectangle begins where it was pressed.
    func testARectangleBegunBeforeTheSizeChanged() throws {
        let (viewer, grid) = try openFolder(200)
        scroll(grid, to: 160 * 20)
        mouse(grid, .leftMouseDown, at: CGPoint(x: 3, y: y(grid) + 200))
        viewer.run([.zoomOut])
        XCTAssertNotEqual(y(grid), 160 * 20)
        let first = grid.tiles.layout.index(at: CGPoint(x: 60, y: y(grid) + 200)) ?? 0
        mouse(grid, .leftMouseDragged, at: CGPoint(x: 60, y: y(grid) + 210))
        XCTAssertEqual(selected(viewer), [first])
        mouse(grid, .leftMouseUp, at: CGPoint(x: 60, y: y(grid) + 210))
    }
}
