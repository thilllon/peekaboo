import CoreGraphics
import Foundation
import IOSurface
import PeekabooCore
import QuartzCore
import os

/// Photos on a layer (#115): a layer per row of them ("tile") that shows a surface `TilePainter` painted, for the rows in
/// view and the next ones alone, whatever the number of photos. A scrolled frame moves nothing here and paints the rows that
/// come next on other threads; the main thread waits only for rows that are in view with nothing to show, all of them
/// painted at once on every core.
///
/// Main thread only, but for the painting.
final class PhotoTiles {
    /// For the layer of a flipped view, whose points are the layout's.
    let layer = CALayer()
    /// The browsing set, read when it is needed and within one turn. Never kept: with a second reference every photo that
    /// comes or goes copies the whole set.
    var files: () -> [ImageFile] = { [] }
    /// What a photo is called and its badge: asked for once in a set.
    var describe: (ImageFile) -> (name: String, badge: TileCell.Badge) = { ($0.name, .none) }
    var marks: (ImageFile) -> CullMarks = { _ in CullMarks() }
    /// Whether the photo at a position of `files` is selected.
    var isSelected: (Int) -> Bool = { _ in false }
    /// The bursts of `files`, asked for as tiles are painted, so never while nobody sees them; nil: they are not made yet, and
    /// `marksChanged` says when they are. Until then a photo keeps the number it had.
    var bursts: () -> Bursts? = { nil }
    let loader: ThumbnailLoader

    private(set) var layout = TileLayout.grid(count: 0, side: 1, width: 0)
    private var style = TileStyle.grid(side: 1)
    private var scale: CGFloat = 0
    private var painter: TilePainter?
    /// The part in view, and the way it moved last (1: down).
    private var rect = CGRect.zero, heading = 1
    /// Nothing scrolled for a second: fewer tiles beyond those in view are kept.
    private var rests = false
    /// The page jumps, by more than is in view: there is no tile beyond that until it stands (`landsSoon`), as the next jump
    /// would throw them away, and the surfaces they are painted into are those the next page needs.
    private var jumps = false, landingScheduled = false

    /// A row of photos.
    private final class Tile {
        let layer: CALayer
        /// What it shows, or will once it is painted: the photos and what of them.
        var files: [ImageFile] = [], cells: [TileCell] = []
        var surface: IOSurface?
        /// Of the painting begun last, over all tiles: an earlier one that lands is not shown.
        var painting = 0
        /// Its pictures were scaled in a turn, with hard edges: it is painted again right after.
        var isRough = false

        init(_ layer: CALayer) { self.layer = layer }
    }

    /// (Crosses to the queue and back; one thread has it at a time.)
    private struct Painting: @unchecked Sendable {
        let tile: Int, number: Int, cells: [TileCell], surface: IOSurface
    }

    private var tiles: [Int: Tile] = [:]
    /// Layers without a tile: hidden, with no surface.
    private var freeLayers: [CALayer] = []
    private var pool = SurfacePool()
    private let queue = DispatchQueue(label: "peekaboo.tiles", qos: .userInitiated, attributes: .concurrent)

    /// What may have changed since the tiles were made.
    private struct Change: OptionSet {
        let rawValue: Int
        /// Other photos, or other names; how a tile is painted; marks and what is selected; the pictures of the tiles in `landed`.
        static let photos = Change(rawValue: 1), painter = Change(rawValue: 2), marks = Change(rawValue: 4),
                   pictures = Change(rawValue: 8)
    }
    private var change: Change = []
    private var landed: Set<Int> = []
    private var updateScheduled = false, trimScheduled = false
    private var updatedAt: UInt64 = 0, movedAt: UInt64 = 0
    /// The rows in view when the loader was asked last, and the way they moved.
    private var pictured: (rows: Range<Int>, heading: Int) = (0..<0, 0)

    /// Around the photo on screen, above the tiles.
    private let border = CALayer()
    var borderColor: CGColor? {
        get { border.borderColor }
        set { border.borderColor = newValue }
    }

    /// What was done so far (tests, and what a scroll costs).
    private(set) var stats = (layers: 0, painted: 0, paintedInTurn: 0, cells: 0, stale: 0)
    /// The bytes of its surfaces, on screen, being painted and free.
    var surfaceBytes: Int { pool.bytes }

    init(loader: ThumbnailLoader) {
        self.loader = loader
        layer.actions = noActions
        border.actions = noActions
        border.borderWidth = 2
        border.cornerRadius = 5
        border.isHidden = true
        border.zPosition = 1
        layer.addSublayer(border)
        loader.wanted = { [weak self] in self?.wantedPictures() ?? ThumbnailLoader.Wanted() }
        loader.onLoaded = { [weak self] in self?.pictureLanded($0) }
    }

    // MARK: What to show

    /// Where the photos are and how they look. `isNewSet`: other photos than before, or other names. `show` is to follow in
    /// the same turn: until then the tiles have the places of the new layout and what they showed before.
    func set(layout: TileLayout, style: TileStyle, scale: CGFloat, isNewSet: Bool) {
        if isNewSet || layout.perTile != self.layout.perTile { change.insert(.photos) }
        self.layout = layout
        for (index, tile) in tiles { tile.layer.frame = layout.frame(ofTile: index) }
        if painter == nil || style != self.style || scale != self.scale {
            painter = TilePainter(style: style, scale: scale)
            self.style = style
            self.scale = scale
            change.insert(.painter)
            loader.box = PictureBox(width: Int((style.box.width * scale).rounded()),
                                    height: Int((style.box.height * scale).rounded()))
        }
        let tile = layout.frame(ofTile: 0).size
        let size = (width: Int((tile.width * scale).rounded()), height: Int((tile.height * scale).rounded()))
        if size != pool.size {
            pool.size = size
            change.insert(.painter)
        }
        placeBorder()
    }

    /// The part in view: what comes into it is there in this turn. `heading`: the way it moves (1: down).
    func show(_ rect: CGRect, heading: Int) {
        let before = layout.tiles(in: self.rect), now = layout.tiles(in: rect)
        jumps = !tiles.isEmpty && !now.isEmpty && !before.overlaps(now)
        self.rect = rect
        self.heading = heading < 0 ? -1 : 1
        movedAt = Trace.now()
        rests = false
        update()
        if jumps { landsSoon() }
    }

    /// The tiles beyond those in view come once the page has stood for two frames of the slowest screen.
    private func landsSoon() {
        guard !landingScheduled else { return }
        landingScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            guard let self else { return }
            self.landingScheduled = false
            guard self.jumps else { return }
            if Trace.ms(since: self.movedAt) < 33 { return self.landsSoon() }
            self.jumps = false
            self.update()
        }
    }

    /// Since the page was scrolled or laid out.
    var msSinceMoved: Double { Trace.ms(since: movedAt) }

    /// The photo on screen: only the border moves.
    private(set) var cursor: Int?
    func setCursor(_ photo: Int?) {
        guard photo != cursor else { return }
        cursor = photo
        placeBorder()
    }

    private func placeBorder() {
        guard let cursor, cursor < layout.count else { return border.isHidden = true }
        border.frame = layout.frame(of: cursor).insetBy(dx: 2, dy: 2)
        border.isHidden = false
    }

    /// Marks changed, the selection or the bursts: the tiles they are on are painted again, once in the next turn however much did.
    func marksChanged() { needsUpdate(.marks) }

    /// Nothing is painted: nobody sees the tiles, or `files` are others by now than the layout is made for. What changed
    /// meanwhile is painted after.
    var isPaused = false {
        didSet { if oldValue, !isPaused { needsUpdate([]) } }
    }

    /// The photo whose picture or caption is at `point`, as the tiles show it.
    func photo(at point: CGPoint) -> ImageFile? {
        guard let index = layout.index(at: point), let tile = tiles[index / layout.perTile] else { return nil }
        let column = index % layout.perTile, cell = layout.frame(of: index)
        guard tile.files.indices.contains(column) else { return nil }
        let pixels = tile.cells[column].picture.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        guard style.picture(pixels, in: cell).contains(point)
                || style.caption.offsetBy(dx: cell.minX, dy: cell.minY).contains(point) else { return nil }
        return tile.files[column]
    }

    /// The photos in view as the tiles show them, and how far down the page each one's cell begins.
    var photosInView: [(file: ImageFile, top: CGFloat)] {
        layout.tiles(in: rect).flatMap { index in
            let top = layout.frame(ofTile: index).minY
            return (tiles[index]?.files ?? []).map { ($0, top) }
        }
    }

    /// Whether a photo has a number in its burst, or will once its row is painted.
    var showsBursts: Bool { tiles.values.contains { $0.cells.contains { $0.burst != nil } } }

    /// The photos in view, and those of them that show, or will once their row is painted, neither a picture nor that they have
    /// none (the self-test).
    var picturesInView: (photos: Int, missing: Int) {
        layout.tiles(in: rect).reduce((0, 0)) { sum, index in
            let photos = layout.photos(on: index).count, tile = tiles[index]
            let shown = tile?.surface == nil ? 0 : tile?.cells.count { $0.picture != nil || $0.isUnreadable } ?? 0
            return (sum.0 + photos, sum.1 + photos - shown)
        }
    }

    /// Closed: no surface and no picture is kept, and no layer shows one.
    func close() {
        for index in Array(tiles.keys) { remove(index) }
        pool.size = (0, 0)
        pool.letGoOfOthers()
        painter = nil
        change = []
        pictured = (0..<0, 0)
        loader.clear()
    }

    /// Memory is short: what is in view is kept.
    func releaseMemory() {
        loader.trim()
        trim()
        pool.trim(to: 0)
    }

    /// Text is drawn 4 ms slower the first time in a process: done ahead on another thread, while the window is made.
    func warmUp(style: TileStyle, scale: CGFloat) {
        queue.async {
            let size = style.cell.applying(CGAffineTransform(scaleX: scale, y: scale))
            guard let surface = TilePainter.surface(width: Int(size.width), height: Int(size.height)) else { return }
            TilePainter(style: style, scale: scale).paint([TileCell(name: "IMG_0123456789.JPG", badge: .raw)], into: surface)
        }
    }

    // MARK: Updating

    private func needsUpdate(_ change: Change) {
        guard painter != nil else { return }
        self.change.formUnion(change)
        guard !updateScheduled, !isPaused, !self.change.isEmpty else { return }
        updateScheduled = true
        // Pictures land by the hundred: 8 ms apart, about a frame.
        let since = Trace.ms(since: updatedAt)
        let work = { [weak self] () -> Void in
            guard let self else { return }
            self.updateScheduled = false
            if !self.change.isEmpty { self.update() }
        }
        if change == .pictures, since < 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + (8 - since) / 1000, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// So many tiles beyond those in view are painted before a fast scroll comes to them: 320 points of them, two of the first
    /// size.
    private var tilesAhead: Int { max(1, Int((320 / layout.cell.height).rounded(.up))) }

    /// The tiles there should be: those in view, and beyond them `tilesAhead` the way it goes and one behind (`jumps`: none).
    private func wantedTiles(_ inView: Range<Int>) -> Range<Int> {
        let ahead = rests ? 1 : tilesAhead, up = heading > 0 ? 1 : ahead, down = heading > 0 ? ahead : 1
        guard !inView.isEmpty, !jumps else { return inView }
        return max(0, inView.lowerBound - up) ..< min(layout.tiles, inView.upperBound + down)
    }

    /// The one way anything gets to the screen: tiles go, come and are painted.
    private func update() {
        guard painter != nil else { return }
        guard !isPaused else { return self.change = change.union(.marks) }  // every tile is looked at then
        let change = change, inView = layout.tiles(in: rect), wanted = wantedTiles(inView), landed = landed
        self.change = []
        self.landed = []
        updatedAt = Trace.now()
        // Asked for once, by the first tile that needs them.
        var set: (files: [ImageFile], bursts: Bursts?)?, numbers: [ThumbnailLoader.Key: TileCell.Burst] = [:]
        if change.contains(.photos) {
            let bursts = bursts()
            set = (files(), bursts)
            if bursts == nil { numbers = self.numbers }
        }
        for index in tiles.keys where !wanted.contains(index) { remove(index) }
        var now: [Painting] = [], later: [Painting] = []
        /// Three pages: the one in view, and those of the frames before that the window server still shows. (In a low window
        /// a surface to show and one to paint for each row beyond.)
        let bound = max(3 * inView.count, inView.count + 2 * (tilesAhead + 1))
        for index in Array(inView) + wanted.filter({ !inView.contains($0) }) {
            let tile = tiles[index] ?? add(index), isInView = inView.contains(index)
            // (One whose painting is under way comes into view: it is painted here, not waited for.)
            let isBlank = tile.surface == nil && (isInView || tile.painting == 0)
            guard isBlank || !change.isSubset(of: .pictures) || landed.contains(index) else { continue }
            let asked = set ?? (files(), bursts())
            set = asked
            let cells = cells(of: index, on: tile, in: asked.files, asked.bursts, numbers, isNewSet: change.contains(.photos))
            guard isBlank || tile.isRough || change.contains(.painter) || cells != tile.cells else { continue }
            if change.contains(.photos), !isInView { clear(tile) }  // it may come into view before it is painted
            tile.cells = cells
            let isNow = isInView && (tile.surface == nil || change.contains(.photos))
            guard let surface = pool.take(upTo: isInView ? .max : bound) else {
                // Blank it is painted as it comes into view, or before that if a surface is free by then; with what it
                // showed until now it would pass for painted.
                clear(tile)
                self.landed.insert(index)
                continue
            }
            paintings += 1
            tile.painting = paintings
            tile.isRough = false
            let painting = Painting(tile: index, number: paintings, cells: cells, surface: surface)
            if isNow { now.append(painting) } else { later.append(painting) }
        }
        paint(now, later)
        if !self.landed.isEmpty { needsUpdate(.pictures) }
        if change.contains(.photos) || change.contains(.painter) || pictured != (inView, heading) {
            pictured = (inView, heading)
            loader.refresh()
        }
        if !rests { scheduleTrim() }
    }

    /// Paintings begun.
    private var paintings = 0

    /// The numbers in their bursts that the photos of the tiles show.
    private var numbers: [ThumbnailLoader.Key: TileCell.Burst] {
        var numbers: [ThumbnailLoader.Key: TileCell.Burst] = [:]
        for tile in tiles.values {
            for (file, cell) in zip(tile.files, tile.cells) where cell.burst != nil { numbers[ThumbnailLoader.Key(file)] = cell.burst }
        }
        return numbers
    }

    /// What the tile shows of each photo now. Names and badges stay as they are in the same set, and the numbers in a burst while
    /// there are no `bursts`: in another set (`numbers`) those of the one before.
    private func cells(of index: Int, on tile: Tile, in set: [ImageFile], _ bursts: Bursts?,
                       _ numbers: [ThumbnailLoader.Key: TileCell.Burst], isNewSet: Bool) -> [TileCell] {
        // (Until the layout follows a set that is shorter.)
        let photos = layout.photos(on: index).clamped(to: set.indices)
        let known = isNewSet || tile.files.count != photos.count ? nil : tile.cells
        if known == nil { tile.files = Array(set[photos]) }
        stats.cells += photos.count
        let first = index * layout.perTile
        return tile.files.enumerated().map { column, file in
            let (name, badge) = known.map { ($0[column].name, $0[column].badge) } ?? describe(file)
            let picture = loader.picture(of: file)
            var burst = known?[column].burst
            if let bursts {
                burst = TileCell.Burst(first + column, in: bursts)
            } else if !numbers.isEmpty {
                burst = numbers[ThumbnailLoader.Key(file)]
            }
            return TileCell(name: name, picture: picture, isUnreadable: picture == nil && loader.isUnreadable(file),
                            badge: badge, marks: marks(file), burst: burst, isSelected: isSelected(first + column))
        }
    }

    private func paint(_ now: [Painting], _ later: [Painting]) {
        guard let painter else { return }
        stats.painted += now.count + later.count
        if !now.isEmpty {
            stats.paintedInTurn += now.count
            var isRough = [Bool](repeating: false, count: now.count)
            isRough.withUnsafeMutableBufferPointer { isRough in
                DispatchQueue.concurrentPerform(iterations: now.count) {
                    isRough[$0] = painter.paint(now[$0].cells, into: now[$0].surface, roughly: true)
                }
            }
            finish(now)
            for (painting, isRough) in zip(now, isRough) where isRough {
                tiles[painting.tile]?.isRough = true
                landed.insert(painting.tile)
            }
        }
        guard !later.isEmpty else { return }
        queue.async { [weak self] in
            DispatchQueue.concurrentPerform(iterations: later.count) { painter.paint(later[$0].cells, into: later[$0].surface) }
            DispatchQueue.main.async { self?.finish(later) }
        }
    }

    /// Shows what was painted, all of it in one transaction, but for a tile that has gone or is painted anew since.
    private func finish(_ painted: [Painting]) {
        for painting in painted {
            guard let tile = tiles[painting.tile], tile.painting == painting.number else {
                stats.stale += 1
                pool.give(painting.surface)
                continue
            }
            if let surface = tile.surface { pool.give(surface) }
            tile.surface = painting.surface
            tile.layer.contents = painting.surface
        }
        pool.letGoOfOthers()
        scheduleTrim()
    }

    private func add(_ index: Int) -> Tile {
        let layer = freeLayers.popLast() ?? {
            let layer = CALayer()
            layer.actions = noActions
            layer.isOpaque = true
            self.layer.addSublayer(layer)
            stats.layers += 1
            return layer
        }()
        layer.frame = layout.frame(ofTile: index)
        layer.isHidden = false
        let tile = Tile(layer)
        tiles[index] = tile
        return tile
    }

    private func remove(_ index: Int) {
        guard let tile = tiles.removeValue(forKey: index) else { return }
        clear(tile)
        tile.layer.isHidden = true
        freeLayers.append(tile.layer)
    }

    /// A layer that is only hidden keeps its surface in use.
    private func clear(_ tile: Tile) {
        tile.layer.contents = nil
        if let surface = tile.surface { pool.give(surface) }
        tile.surface = nil
        tile.painting = 0
    }

    // MARK: At rest

    /// How many seconds after the last scroll the page rests. Internal for tests.
    var restsAfter = 1.0

    /// Then the surfaces of the rows gone by are let go, and later those that pictures which landed since were painted into.
    private func scheduleTrim(after seconds: Double? = nil) {
        guard !trimScheduled, !rests || pool.free > 1 else { return }
        trimScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (seconds ?? restsAfter)) { [weak self] in
            guard let self else { return }
            self.trimScheduled = false
            guard self.painter != nil else { return }
            let left = self.restsAfter - Trace.ms(since: self.movedAt) / 1000
            if left > 0 { self.scheduleTrim(after: left + 0.01) } else { self.trim() }
        }
    }

    /// One row on each side of those in view stays, and a surface to paint a mark into.
    func trim() {
        rests = true
        let wanted = wantedTiles(layout.tiles(in: rect))
        for index in tiles.keys where !wanted.contains(index) { remove(index) }
        pool.trim(to: 1)
    }

    // MARK: Pictures

    /// The photos in view, then a page the way it goes, then one behind: fewer rows of them where the loader could not keep so
    /// many pictures (large ones on a large screen).
    private func wantedPictures() -> ThumbnailLoader.Wanted {
        let files = files(), inView = layout.tiles(in: rect)
        let rows = loader.cacheBytes / max(1, layout.perTile * loader.box.width * loader.box.height * 4)
        let page = min(inView.count, max(1, (rows - inView.count) / 2))
        func photos(_ tiles: Range<Int>) -> Range<Int> {
            let tiles = tiles.clamped(to: 0..<layout.tiles)
            guard !tiles.isEmpty else { return 0..<0 }
            return (layout.photos(on: tiles.lowerBound).lowerBound ..< layout.photos(on: tiles.upperBound - 1).upperBound)
                .clamped(to: files.indices)
        }
        let after = photos(inView.upperBound ..< inView.upperBound + page)
        let before = photos(inView.lowerBound - page ..< inView.lowerBound)
        return ThumbnailLoader.Wanted(files: files,
                                      ranges: [photos(inView)] + (heading > 0 ? [after, before] : [before, after]))
    }

    private func pictureLanded(_ file: ImageFile) {
        for (index, tile) in tiles where tile.files.contains(where: { $0.fileID == file.fileID && $0 == file }) {
            landed.insert(index)
            needsUpdate(.pictures)
        }
    }
}

/// Surfaces of one size for the tiles. One that was given back is painted again once the window server has let it go, a few
/// milliseconds after the commit that took it off its layer.
private struct SurfacePool {
    private var surfaces: [IOSurface] = []
    /// Those a tile or a painting has.
    private var lent: Set<ObjectIdentifier> = []
    /// Those of another size that came back since `letGoOfOthers`.
    private var others: [IOSurface] = []

    /// Pixels. Those of another size are let go: the ones here now, the others when they come back.
    var size = (width: 0, height: 0) {
        didSet {
            guard size != oldValue else { return }
            letGo(surfaces.count)
            lent = []
        }
    }

    var free: Int { surfaces.count }
    var bytes: Int { (surfaces.count + lent.count) * size.width * size.height * 4 }

    /// nil: there are `limit` already, and none of them is free.
    mutating func take(upTo limit: Int) -> IOSurface? {
        var surface: IOSurface?
        if let index = surfaces.firstIndex(where: { !$0.isInUse }) {
            surface = surfaces.remove(at: index)
        } else if surfaces.count + lent.count < limit {
            surface = TilePainter.surface(width: size.width, height: size.height)
        }
        if let surface { lent.insert(ObjectIdentifier(surface)) }
        return surface
    }

    mutating func give(_ surface: IOSurface) {
        if lent.remove(ObjectIdentifier(surface)) != nil { surfaces.append(surface) } else { others.append(surface) }
    }

    mutating func trim(to limit: Int) { letGo(max(0, surfaces.count - limit)) }

    /// Once what is shown is of the size of now.
    mutating func letGoOfOthers() {
        free(others)
        others = []
    }

    private mutating func letGo(_ count: Int) {
        free(Array(surfaces.prefix(count)))
        surfaces.removeFirst(count)
    }

    /// To give back the memory of a page takes up to a millisecond: another thread does, once the turn that took them off their layers
    /// is over, and nothing here has them any more.
    private func free(_ old: [IOSurface]) {
        guard !old.isEmpty else { return }
        let last = OSAllocatedUnfairLock(initialState: old)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { last.withLock { $0 = [] } }
    }
}
