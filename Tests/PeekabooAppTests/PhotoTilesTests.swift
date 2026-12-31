import CoreGraphics
import IOSurface
import QuartzCore
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `PhotoTiles` on a bare layer: five photos of 160 points in a row at 1x, three rows of them in view, unless a test takes another
/// size. The pictures are the recorder's, held back unless a test lets them come. The page never rests unless a test says when: on a
/// slow core a second may pass within a look, and the rows it is about would go.
private final class Page {
    var side: CGFloat
    let recorder = ThumbnailRecorder()
    let tiles: PhotoTiles
    var files: [ImageFile]
    var marks: [String: CullMarks] = [:]
    var scale: CGFloat = 1
    /// How often a photo was asked what it is called, and what bursts there are.
    var described = 0, burstsAsked = 0
    var bursts: Bursts?
    private(set) var rect = CGRect(x: 0, y: 0, width: 800, height: 480)

    init(_ count: Int, side: CGFloat = 160, pictures: Bool = false, cacheBytes: Int = 32 << 20, restsAfter: Double = 3600) {
        self.side = side
        files = Self.files(count)
        tiles = PhotoTiles(loader: ThumbnailLoader(maker: recorder.maker, cacheBytes: cacheBytes))
        tiles.restsAfter = restsAfter
        if !pictures { recorder.hold() }
        tiles.files = { [unowned self] in self.files }
        tiles.describe = { [unowned self] in
            self.described += 1
            return ($0.name, $0.name.hasSuffix("7.jpg") ? .raw : .none)
        }
        tiles.marks = { [unowned self] in self.marks[$0.name] ?? CullMarks() }
        tiles.bursts = { [unowned self] in
            self.burstsAsked += 1
            return self.bursts
        }
        set(isNewSet: true)
    }

    /// Listed, not written: nobody looks at the files.
    static func files(_ count: Int, prefix: String = "p") -> [ImageFile] {
        (0..<count).map {
            let name = String(format: "\(prefix)%05d.jpg", $0)
            return ImageFile(url: URL(fileURLWithPath: "/nowhere/\(name)"), name: name, byteSize: 100, modified: 1,
                             fileID: UInt64($0 + 1) << 8 | UInt64(prefix.utf8.first!))
        }
    }

    /// The layout of `files` as they are now, shown where the page is.
    func set(isNewSet: Bool) {
        tiles.set(layout: .grid(count: files.count, side: side, width: rect.width), style: .grid(side: side),
                  scale: scale, isNewSet: isNewSet)
        tiles.show(rect, heading: 1)
    }

    func scroll(to y: CGFloat) {
        let heading = y < rect.minY ? -1 : 1
        rect.origin.y = y
        tiles.show(rect, heading: heading)
    }

    var rowsInView: Range<Int> { tiles.layout.tiles(in: rect) }

    /// The layers that show a row, or are to: none of those that wait to be used again.
    var layers: [CALayer] { (tiles.layer.sublayers ?? []).filter { !$0.isHidden && $0.borderWidth == 0 } }
    var hiddenLayers: [CALayer] { (tiles.layer.sublayers ?? []).filter { $0.isHidden && $0.borderWidth == 0 } }
    var border: CALayer? { tiles.layer.sublayers?.first { $0.borderWidth > 0 } }

    func layer(_ row: Int) -> CALayer? { layers.first { $0.frame == tiles.layout.frame(ofTile: row) } }
    func surface(_ row: Int) -> IOSurface? { layer(row)?.contents as? IOSurface }

    /// Whether the row's layer shows, pixel for pixel, the photos that belong there with their marks and pictures of now, and in
    /// their bursts the `numbers`, by position (nil: those of `bursts`). `roughly`: as a turn paints pictures of another size.
    func isRight(_ row: Int, numbers: [Int: String]? = nil, roughly: Bool = false) -> Bool {
        let photos = tiles.layout.photos(on: row)
        guard photos.upperBound <= files.count, let shown = surface(row),
              let wanted = TilePainter.surface(width: Int(tiles.layout.frame(ofTile: row).width * scale), height: Int(side * scale)),
              shown.width == wanted.width, shown.height == wanted.height else { return false }
        let cells = photos.map { i in
            let file = files[i]
            var burst = bursts.flatMap { TileCell.Burst(i, in: $0) }
            if let numbers {
                burst = numbers[i].map { $0.split(separator: "/").compactMap { Int($0) } }.map { TileCell.Burst(number: $0[0], count: $0[1]) }
            }
            return TileCell(name: file.name, picture: tiles.loader.picture(of: file),
                            badge: file.name.hasSuffix("7.jpg") ? .raw : .none, marks: marks[file.name] ?? CullMarks(), burst: burst)
        }
        TilePainter(style: .grid(side: side), scale: scale).paint(cells, into: wanted, roughly: roughly)
        shown.lock(options: .readOnly, seed: nil)
        wanted.lock(options: .readOnly, seed: nil)
        defer {
            shown.unlock(options: .readOnly, seed: nil)
            wanted.unlock(options: .readOnly, seed: nil)
        }
        return (0..<shown.height).allSatisfy {
            memcmp(shown.baseAddress + $0 * shown.bytesPerRow, wanted.baseAddress + $0 * wanted.bytesPerRow,
                   shown.width * 4) == 0
        }
    }

    /// Whether it does, whatever the size of its pictures.
    func isThere(_ row: Int) -> Bool { isRight(row) || isRight(row, roughly: true) }
}

/// The rows of the thumbnail grid (#115) without a window: which of them have a layer, what is painted when, and that a layer
/// never shows anything but its photos. Everything is counted, nothing timed.
final class PhotoTilesTests: XCTestCase {
    private func spin(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        spinMainRunLoop(to: giveUp(after: seconds), until: condition)
    }

    /// Until every row there is a layer for shows what it should.
    private func settle(_ page: Page, line: UInt = #line) {
        let rows = (0..<page.tiles.layout.tiles).filter { page.layer($0) != nil }
        XCTAssertEqual(rows.count, page.layers.count, "a layer where no row is", line: line)
        XCTAssertTrue(spin(20) { rows.allSatisfy { page.surface($0) != nil } && rows.allSatisfy { page.isRight($0) } },
                      "rows \(rows.filter { !page.isRight($0) }) are not right", line: line)
    }

    /// What `act` had painted, in its turn and in all, once it is done.
    private func painted(_ page: Page, line: UInt = #line, _ act: () -> Void) -> (inTurn: Int, all: Int) {
        let before = page.tiles.stats
        act()
        let ended = Locked(false)
        DispatchQueue.main.async { ended.mutate { $0 = true } }  // (after the update that `act` asked for)
        XCTAssertTrue(spin(20) { ended.value }, line: line)
        settle(page, line: line)
        let after = page.tiles.stats
        return (after.paintedInTurn - before.paintedInTurn, after.painted - before.painted)
    }

    // MARK: Layers and paintings

    /// The rows in view are there in the turn that shows them; two more follow, painted on another thread, and no others.
    func testARowIsALayerAndTwoWaitBelow() {
        let page = Page(100)
        XCTAssertEqual(page.layers.count, 5)
        for row in 0..<3 { XCTAssertTrue(page.isRight(row), "row \(row) is not there in its turn") }
        for row in 3..<5 { XCTAssertNil(page.surface(row), "row \(row) was painted in the turn of another") }
        XCTAssertEqual(page.tiles.stats.paintedInTurn, 3)
        settle(page)
        XCTAssertEqual(page.tiles.stats.painted, 5)
        XCTAssertEqual(page.tiles.stats.layers, 5)
    }

    /// A row further paints the one row that comes next, on another thread, into the layer of the one that goes.
    func testScrollingARowPaintsOneAndMakesNoLayer() {
        let page = Page(1000)
        page.scroll(to: 320)
        settle(page)
        let layers = page.tiles.stats.layers
        for y in stride(from: 480 as CGFloat, through: 1600, by: 160) {
            let cost = painted(page) { page.scroll(to: y) }
            XCTAssertEqual(cost.inTurn, 0)
            XCTAssertEqual(cost.all, 1)
        }
        XCTAssertEqual(page.tiles.stats.layers, layers)
        // The other way it is the two rows above that come next. Within a row, nothing.
        XCTAssertEqual(painted(page) { page.scroll(to: 1500) }.all, 2)
        XCTAssertEqual(painted(page) { page.scroll(to: 1460) }.all, 0)
        XCTAssertEqual(Set(page.layers.map { Int($0.frame.minY / 160) }), Set(7...13))
    }

    /// A page that jumps by more than is in view paints the rows in view and no others: the next jump would throw those away.
    /// They come once it stands, or with the first scroll by less.
    func testAJumpPaintsTheRowsInViewAlone() {
        let page = Page(3000)
        settle(page)
        var before = page.tiles.stats
        for jump in 1...30 {
            page.scroll(to: CGFloat(jump * 7 % 30) * 3200)
            page.tiles.marksChanged()
            XCTAssertEqual(page.layers.count, 3)
            XCTAssertTrue(page.rowsInView.allSatisfy { page.isRight($0) })
        }
        XCTAssertEqual(page.tiles.stats.painted - before.painted, 90)
        XCTAssertEqual(page.tiles.stats.paintedInTurn - before.paintedInTurn, 90)
        // The same with time between the jumps, less than makes a page stand (on a slow Mac it may be more).
        before = page.tiles.stats
        var at = Trace.now(), longest = 0.0
        for jump in 1...20 {
            page.scroll(to: CGFloat(jump * 7 % 30) * 3200)
            longest = max(longest, Trace.ms(since: at))
            at = Trace.now()
            _ = spin(0.004) { false }
        }
        if max(longest, Trace.ms(since: at)) < 30 { XCTAssertEqual(page.tiles.stats.painted - before.painted, 60) }
        XCTAssertTrue(spin(20) { page.layers.count > 3 }, "the rows beyond do not come")
        settle(page)
        before = page.tiles.stats
        page.scroll(to: 32_000)
        XCTAssertEqual(page.layers.count, 3)
        page.scroll(to: 32_010)
        XCTAssertEqual(page.layers.count, 7)  // four in view
        settle(page)
        XCTAssertEqual(page.tiles.stats.painted - before.painted, 7)
    }

    /// In every size as many rows wait below as a fast scroll goes in two frames: more small ones, and one of the largest. The
    /// surfaces are bounded with them.
    func testTheRowsThatWaitInEverySize() {
        for (side, inView, below) in [(96, 5, 4), (128, 4, 3), (160, 3, 2), (200, 3, 2), (256, 2, 2), (320, 2, 1), (400, 2, 1),
                                      (512, 1, 1)] as [(CGFloat, Int, Int)] {
            let page = Page(3000, side: side)
            XCTAssertEqual(page.layers.count, inView + below, "\(side)")
            settle(page)
            var most = 0
            for half in 1...24 {
                page.scroll(to: CGFloat(half) * side / 2)
                if half > 2 { XCTAssertEqual(page.layers.count, page.rowsInView.count + below + 1, "\(side), half \(half)") }
                most = max(most, page.rowsInView.count)
                settle(page)
            }
            let row = Int(page.tiles.layout.frame(ofTile: 0).width * side) * 4
            XCTAssertLessThanOrEqual(page.tiles.surfaceBytes / row, max(3 * most, most + 2 * (below + 1)), "\(side)")
        }
    }

    /// Large pictures are asked for as far ahead as there is room for them, and one row at least.
    func testPicturesAreAskedForAsFarAsThereIsRoom() {
        // A row of five at 1x: 148 by 128 pixels each, 0.38 MB together.
        for (megabytes, ranges) in [(32, [50..<65, 65..<80, 35..<50]), (3, [50..<65, 65..<75, 40..<50]), (1, [50..<65, 65..<70, 45..<50])] {
            let page = Page(300, cacheBytes: megabytes << 20)
            page.scroll(to: 1600)
            XCTAssertEqual(page.tiles.loader.wanted().ranges, ranges, "\(megabytes) MB")
        }
    }

    /// Another size of the cells, with as many of them in a row as before and with more or fewer: in that turn every row in view
    /// shows its own photos, with the pictures there are.
    func testAnotherSizeIsThereInItsTurn() {
        let page = Page(300, pictures: true)
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
        page.recorder.hold()
        for side in [150, 200, 512, 96, 130, 160] as [CGFloat] {
            page.side = side
            page.set(isNewSet: false)
            XCTAssertEqual(page.layers.count { page.tiles.layout.tiles(in: page.rect).map(page.tiles.layout.frame(ofTile:)).contains($0.frame) },
                           page.rowsInView.count, "\(side)")
            // (With as many in a row the row before is there, drawn larger or smaller, until it is painted.)
            if side != 150, side != 160 { XCTAssertTrue(page.rowsInView.allSatisfy { page.isThere($0) }, "\(side)") }
            XCTAssertTrue(page.rowsInView.allSatisfy { page.surface($0) != nil }, "\(side)")
            settle(page)
        }
        page.recorder.release()
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
    }

    /// The pictures of the size before are drawn roughly in that turn, and smoothly right after, on another thread and once.
    func testAScaledPictureIsPaintedAgainSmoothly() {
        let page = Page(300, pictures: true)
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
        page.recorder.hold()
        let before = page.tiles.stats
        page.side = 200
        page.set(isNewSet: false)
        XCTAssertEqual(page.tiles.stats.paintedInTurn - before.paintedInTurn, 3)
        XCTAssertTrue(page.rowsInView.allSatisfy { page.isRight($0, roughly: true) && !page.isRight($0) })
        settle(page)
        XCTAssertEqual(page.tiles.stats.paintedInTurn - before.paintedInTurn, 3)
        XCTAssertEqual(page.tiles.stats.painted - before.painted, 3 + 2 + 3, "in view, below, and in view again")
        _ = spinMainRunLoop(to: Date().addingTimeInterval(0.05))
        XCTAssertEqual(page.tiles.stats.painted - before.painted, 8)
        page.recorder.release()
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
    }

    /// Hundreds of frames of every length, back and forth, with photos that go and come, cells that grow and shrink and marks that
    /// change meanwhile: in the turn of each, every row in view shows its own photos.
    func testNoRowInViewIsEverBlankOrAnothers() {
        let page = Page(3000)
        var seed: UInt64 = 7
        func random(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % below
        }
        for frame in 0..<400 {
            let steps = [10, 80, 250, 700, 40_000], step = steps[random(steps.count)] * (random(3) == 0 ? -1 : 1)
            switch random(16) {
            case 0:
                page.files.remove(at: random(page.files.count))
                page.set(isNewSet: true)
            case 1:
                page.files.insert(Page.files(1, prefix: "n\(frame)-")[0], at: random(page.files.count))
                page.set(isNewSet: true)
            case 2, 3:
                page.side = [96, 128, 160, 200, 320, 512][random(6)]
                page.set(isNewSet: false)
            default: break
            }
            let bottom = page.tiles.layout.size.height - page.rect.height
            page.scroll(to: min(max(0, page.rect.minY + CGFloat(step)), bottom))
            for row in page.rowsInView where !page.isThere(row) { return XCTFail("frame \(frame): row \(row) is wrong") }
            if random(4) == 0 { _ = spinMainRunLoop(to: Date().addingTimeInterval(0.002)) }
        }
        settle(page)
    }

    /// Marks are asked for again, names and badges are not, and only the row whose marks changed is painted.
    func testAMarkPaintsItsRow() {
        let page = Page(100)
        settle(page)
        let described = page.described
        XCTAssertEqual(described, 25)
        XCTAssertEqual(painted(page) {
            page.marks["p00006.jpg"] = CullMarks(pick: true, rating: 3)
            page.tiles.marksChanged()
            page.tiles.marksChanged()
        }.all, 1)
        XCTAssertEqual(painted(page) { page.tiles.marksChanged() }.all, 0, "nothing changed")
        XCTAssertEqual(page.described, described)
    }

    func testAnUnchangedUpdatePaintsNothing() {
        let page = Page(100)
        settle(page)
        XCTAssertEqual(painted(page) { page.scroll(to: 0) }.all, 0)
        XCTAssertEqual(painted(page) { page.set(isNewSet: false) }.all, 0)
        XCTAssertEqual(painted(page) { page.set(isNewSet: true) }.all, 0, "the same photos again")
    }

    /// The number of a photo in its burst: not that of one alone. Bursts that come paint the rows whose numbers they change and no
    /// others, asked for once an update and not by a page that stands. While there are none, as they are being made again, each
    /// photo keeps its number, in another set too, wherever it is there.
    func testTheNumbersInABurst() {
        let page = Page(25)
        settle(page)
        XCTAssertGreaterThan(page.burstsAsked, 0)
        page.bursts = Bursts(starts: [0, 1, 2, 5, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24], fileCount: 25)
        page.burstsAsked = 0
        XCTAssertEqual(painted(page) { page.tiles.marksChanged() }.all, 2, "the rows with photos 2 to 4, and 10 and 11")
        XCTAssertEqual(page.burstsAsked, 1)
        let numbers = [2: "1/3", 3: "2/3", 4: "3/3", 10: "1/2", 11: "2/2"]
        for row in 0..<5 { XCTAssertTrue(page.isRight(row, numbers: numbers), "\(row)") }
        page.scroll(to: 10)
        XCTAssertEqual(page.burstsAsked, 1, "a page that scrolls within a row asks for nothing")

        page.bursts = nil
        page.tiles.marksChanged()
        spinMainQueue()
        for row in 0..<5 { XCTAssertTrue(page.isRight(row, numbers: numbers), "\(row)") }
        page.files.remove(at: 3)
        page.files.remove(at: 0)
        page.set(isNewSet: true)
        for row in page.rowsInView { XCTAssertTrue(page.isRight(row, numbers: [1: "1/3", 2: "3/3", 8: "1/2", 9: "2/2"]), "\(row)") }
        page.bursts = Bursts(starts: [0, 1] + Array(3...8) + Array(10..<23), fileCount: 23)
        let cost = painted(page) { page.tiles.marksChanged() }
        XCTAssertEqual(cost.all, 1, "one of three went: two are left, and the other burst is as it was")
        // Made for another set than the tiles show: nothing is read beyond its end.
        page.bursts = Bursts(starts: [0], fileCount: 3)
        page.tiles.marksChanged()
        spinMainQueue()
        for row in 0..<4 { XCTAssertTrue(page.isRight(row, numbers: [0: "1/3", 1: "2/3", 2: "3/3"]), "\(row)") }
    }

    /// What an update asked for is done and painted.
    private func spinMainQueue() {
        let ended = Locked(false)
        DispatchQueue.main.async { ended.mutate { $0 = true } }
        XCTAssertTrue(spin(20) { ended.value })
        let painted = Locked(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { painted.mutate { $0 = true } }
        XCTAssertTrue(spin(20) { painted.value })
    }

    /// A picture that lands paints the row its photo is on, and no other.
    func testAPictureThatLandsPaintsItsRow() {
        let page = Page(100)
        settle(page)
        for (name, row) in [("p00001.jpg", 0), ("p00000.jpg", 0), ("p00002.jpg", 0), ("p00003.jpg", 0), ("p00004.jpg", 0),
                            ("p00005.jpg", 1)] {
            let before = page.tiles.stats.painted, shown = page.surface(row)
            page.recorder.release(name)
            XCTAssertTrue(spin(20) { page.tiles.stats.painted > before && page.surface(row) !== shown }, name)
            settle(page)
            XCTAssertEqual(page.tiles.stats.painted, before + 1, name)
        }
        page.recorder.release()
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
        XCTAssertNotNil(page.tiles.loader.picture(of: page.files[12]))
    }

    /// Photos in view first, then a page the way the rows go, then one the other way.
    func testPicturesAreAskedForInTheOrderTheyComeIntoView() {
        let page = Page(300)
        page.scroll(to: 1600)  // rows 10 to 12
        XCTAssertEqual(page.tiles.loader.wanted().ranges, [50..<65, 65..<80, 35..<50])
        page.scroll(to: 1440)
        XCTAssertEqual(page.tiles.loader.wanted().ranges, [45..<60, 30..<45, 60..<75])
        page.scroll(to: 0)
        XCTAssertEqual(page.tiles.loader.wanted().ranges, [0..<15, 0..<0, 15..<30])
        page.scroll(to: 9120)  // the last three rows
        XCTAssertEqual(page.tiles.loader.wanted().ranges, [285..<300, 0..<0, 270..<285])
    }

    /// Two paintings for one row: the later one shows, though the earlier one lands after it.
    func testAPaintingOvertakenIsNotShown() {
        let page = Page(100)
        XCTAssertNil(page.surface(3), "its painting is under way")
        page.marks["p00015.jpg"] = CullMarks(reject: true)
        page.scroll(to: 160)  // painted here
        page.tiles.marksChanged()
        XCTAssertTrue(page.isRight(3))
        let shown = page.surface(3)
        XCTAssertTrue(spin(20) { page.tiles.stats.stale >= 1 }, "the first painting did not land")
        settle(page)
        XCTAssertTrue(page.surface(3) === shown, "it was painted over")
        // And one for a row that has gone.
        page.scroll(to: 480)
        page.scroll(to: 0)
        XCTAssertTrue(spin(20) { page.tiles.stats.stale >= 3 })
        settle(page)
    }

    /// Another set: the rows in view are its photos in that turn, and a row not in view shows none until it is painted.
    func testANewSetIsThereInItsTurn() {
        let page = Page(100)
        settle(page)
        page.files = Page.files(100, prefix: "q")
        page.set(isNewSet: true)
        for row in 0..<3 { XCTAssertTrue(page.isRight(row)) }
        for row in 3..<5 { XCTAssertNil(page.surface(row), "row \(row) still shows a photo of the set before") }
        settle(page)
        page.files = []
        page.set(isNewSet: true)
        XCTAssertEqual(page.layers.count, 0)
        XCTAssertTrue(page.hiddenLayers.allSatisfy { $0.contents == nil })
    }

    /// At another scale every row is painted anew, and what it showed stands in for it until then.
    func testANewScalePaintsEveryRowOnce() {
        let page = Page(100)
        settle(page)
        let shown = (0..<5).map { page.surface($0) }
        page.scale = 2
        let cost = painted(page) {
            page.set(isNewSet: false)
            for row in 0..<5 { XCTAssertTrue(page.surface(row) === shown[row], "row \(row) shows nothing meanwhile") }
        }
        XCTAssertEqual(cost.inTurn, 0)
        XCTAssertEqual(cost.all, 5)
        XCTAssertEqual(page.surface(0)?.width, 1600)
        XCTAssertEqual(page.tiles.surfaceBytes, 5 * 1600 * 320 * 4, "the surfaces of the scale before are kept")
    }

    /// As many layers, paintings and looks at a photo for 100,000 as for 100.
    func testThePhotosOutOfViewCostNothing() {
        let costs = [100, 100_000].map { count -> [Int] in
            let page = Page(count)
            settle(page)
            for y in [160, 320, 480, 640] as [CGFloat] {
                page.scroll(to: y)
                settle(page)
            }
            page.marks["p00020.jpg"] = CullMarks(rating: 5)
            XCTAssertEqual(painted(page) { page.tiles.marksChanged() }.all, 1)
            let stats = page.tiles.stats
            return [stats.layers, stats.painted, stats.paintedInTurn, stats.cells, page.described]
        }
        XCTAssertEqual(costs[0], costs[1])
    }

    // MARK: Paused

    /// Paused tiles paint nothing, and then what changed meanwhile once.
    func testPausedNothingIsPainted() {
        let page = Page(100)
        settle(page)
        page.tiles.isPaused = true
        page.marks["p00000.jpg"] = CullMarks(rating: 1)
        let before = page.tiles.stats.painted
        page.tiles.marksChanged()
        page.tiles.marksChanged()
        page.scroll(to: 320)  // (two rows of three: after a longer way those out of view would come again a moment later)
        XCTAssertFalse(spin(0.05) { page.tiles.stats.painted > before })
        page.scroll(to: 0)
        XCTAssertEqual(painted(page) { page.tiles.isPaused = false }.all, 1)
    }

    // MARK: Memory

    /// 500 jumps of any length, the first hundred before any painting has come back, keep no more surfaces than four pages
    /// take: three, and the one in view, which never waits for one. At rest there is one row more than in view on each side,
    /// and a surface to paint a mark into.
    func testSurfacesAreUsedAgain() {
        let page = Page(100_000, restsAfter: 1), row = 800 * 160 * 4
        var most = 0, jumpedTo = 0
        for jump in 0..<500 {
            jumpedTo = jump * 7919 % 19_990 * 160
            page.scroll(to: CGFloat(jumpedTo))
            most = max(most, page.tiles.surfaceBytes)
            if jump > 100, jump % 3 == 0 { _ = spinMainRunLoop(to: Date().addingTimeInterval(0.001)) }
        }
        XCTAssertLessThanOrEqual(most, 4 * 3 * row)
        XCTAssertTrue(spin(20) { page.layers.count == 5 && page.tiles.surfaceBytes <= 6 * row },
                      "\(page.layers.count) layers and \(page.tiles.surfaceBytes / row) surfaces are kept at rest")
        settle(page)
        XCTAssertTrue(page.hiddenLayers.allSatisfy { $0.contents == nil }, "a layer out of use keeps its surface")
        // Every row painted anew at rest, as pictures land: the surfaces they were in before are let go too.
        for round in 1...3 {
            for file in page.files[(jumpedTo / 32)..<(jumpedTo / 32 + 15)] { page.marks[file.name] = CullMarks(rating: round) }
            page.tiles.marksChanged()
            _ = spinMainRunLoop(to: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(spin(20) { page.tiles.surfaceBytes <= 6 * row }, "\(page.tiles.surfaceBytes / row) surfaces are kept")
    }

    /// The window server holds on to every surface: a row below the view that there is none for goes blank, and is there in
    /// the turn it comes into view, or before, as soon as a surface is free.
    func testARowWithoutASurfaceIsNotTakenForPainted() {
        let page = Page(100)
        settle(page)
        var held: [IOSurface] = []
        for round in 1...10 {
            for row in 3..<5 where page.surface(row) != nil {
                held.append(page.surface(row)!)
                held.last!.incrementUseCount()
            }
            for file in page.files[15..<25] { page.marks[file.name] = CullMarks(rating: round % 5 + 1) }
            page.tiles.marksChanged()
            XCTAssertTrue(spin(20) { (3..<5).allSatisfy { page.surface($0) == nil || page.isRight($0) } })
        }
        XCTAssertNil(page.surface(3), "there are more surfaces than there may be")
        page.scroll(to: 160)
        XCTAssertTrue(page.isRight(3), "it comes into view with what it showed before")
        held.forEach { $0.decrementUseCount() }
        settle(page)
    }

    /// Closed, also with paintings under way: no surface, no picture, and no layer that shows one.
    func testClosedNothingIsLeft() {
        let page = Page(100, pictures: true)
        weak var surface: IOSurface?
        autoreleasepool {  // (looking at a surface keeps it for as long as the pool)
            XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
            settle(page)
            page.scroll(to: 3000)
            surface = page.surface(18)
            XCTAssertNotNil(surface)
            page.tiles.close()
        }
        XCTAssertEqual(page.tiles.surfaceBytes, 0)
        XCTAssertEqual(page.tiles.loader.bytes, 0)
        XCTAssertEqual(page.layers.count, 0)
        XCTAssertTrue(page.hiddenLayers.allSatisfy { $0.contents == nil })
        XCTAssertTrue(spin(20) { surface == nil }, "a surface is held")
        XCTAssertFalse(spin(0.1) { page.tiles.surfaceBytes > 0 || page.tiles.loader.bytes > 0 })
        // And open again, elsewhere.
        page.files = Page.files(30, prefix: "r")
        page.scale = 2
        page.set(isNewSet: true)
        settle(page)
    }

    /// Short of memory only what is in view stays.
    func testShortOfMemoryTheRowsInViewStay() {
        let page = Page(1000)
        page.scroll(to: 1600)
        settle(page)
        page.tiles.releaseMemory()
        XCTAssertEqual(page.tiles.surfaceBytes, 5 * 800 * 160 * 4)
        for row in page.rowsInView { XCTAssertTrue(page.isRight(row)) }
    }

    // MARK: Photos on the page

    /// A click is for the photo whose picture or name it is on, as the tile shows it: not for the empty space beside a
    /// picture, nor for the photo that has the place by now.
    func testAPhotoIsFoundWhereItShows() {
        let page = Page(12, pictures: true)
        XCTAssertTrue(spin(20) { page.tiles.loader.pendingCount == 0 })
        settle(page)
        // Pictures 3 by 2: 148 x 99 in a box of 148 x 128 at (6, 6).
        XCTAssertEqual(page.tiles.photo(at: CGPoint(x: 80, y: 70))?.name, "p00000.jpg")
        XCTAssertNil(page.tiles.photo(at: CGPoint(x: 80, y: 10)), "above the picture")
        XCTAssertNil(page.tiles.photo(at: CGPoint(x: 2, y: 70)), "between two cells")
        XCTAssertEqual(page.tiles.photo(at: CGPoint(x: 20, y: 145))?.name, "p00000.jpg", "its name")
        XCTAssertEqual(page.tiles.photo(at: CGPoint(x: 240, y: 390))?.name, "p00011.jpg")
        XCTAssertNil(page.tiles.photo(at: CGPoint(x: 400, y: 390)), "after the last photo")
        page.files.removeFirst()
        XCTAssertEqual(page.tiles.photo(at: CGPoint(x: 80, y: 70))?.name, "p00000.jpg", "as it shows")
        XCTAssertEqual(page.tiles.photosInView.map(\.file.name).first, "p00000.jpg")
        page.set(isNewSet: true)
        XCTAssertEqual(page.tiles.photo(at: CGPoint(x: 80, y: 70))?.name, "p00001.jpg")
    }

    /// The border is a layer of its own around the photo's cell: moving it paints nothing.
    func testTheBorderMovesAlone() {
        let page = Page(100)
        settle(page)
        XCTAssertEqual(page.border?.isHidden, true)
        XCTAssertEqual(painted(page) {
            page.tiles.setCursor(7)
            XCTAssertEqual(page.border?.frame, CGRect(x: 322, y: 162, width: 156, height: 156))
            XCTAssertEqual(page.border?.isHidden, false)
            page.tiles.setCursor(99)
            XCTAssertEqual(page.border?.frame, CGRect(x: 642, y: 3042, width: 156, height: 156))
        }.all, 0)
        page.tiles.setCursor(nil)
        XCTAssertEqual(page.border?.isHidden, true)
    }
}
