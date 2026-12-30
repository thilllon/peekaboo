import AppKit
import PeekabooCore
import PeekabooRender
import Metal
import QuartzCore

/// Compare mode (#104): 2 or 4 photos of the browsing set side by side, each pane a `CAMetalLayer` with a renderer of
/// its own, above the viewer's layer and below the HUD. Made when the mode begins, never at launch; the single view's
/// renderer stays as it was meanwhile and draws nothing.
///
/// The panes show consecutive photos of the set, of those selected in the thumbnail grid if these are compared (#115), or
/// of the bursts where those go by one camera's photos (`Order`): the selected pane's is the photo on screen (the
/// pipeline's current file), so the arrows move the selection, and past the last or the first pane the panes move on by
/// one. A pane keeps its renderer while its photo stays in view (its texture,
/// pyramid and canvas with it) and only moves; a photo that comes into view takes the renderer of one that left. Each
/// renderer keeps two GPU images (`Renderer.preparedLimit`): the one it shows and the one the next slide by one would
/// bring into it (`prepareIncoming`), so the panes never evict each other's, nor the single view's neighbours.
///
/// The selected pane's renderer is the one the viewer zooms, pans and asks (`selectedRenderer`); the others follow it
/// before each frame (`sync`): the same zoom mode and the same point of each picture relative to its size at the
/// centre, and a gesture's cheap path and refinement with it. Main-thread only.
final class ComparePanes {
    final class Pane {
        let layer = PresentationTrackingLayer()
        let renderer: Renderer
        /// The photo it shows (nil: none, past the end of the browsing set).
        private(set) var file: ImageFile?
        /// What it shows of it (nil: nothing yet, or its error), as the viewer records the photo on screen.
        private(set) var tier: Tier?
        private(set) var approximate = false
        private(set) var rawSource: RAWSource?
        /// Why its photo cannot be shown, over the pane (made the first time one fails, never otherwise).
        private var failureLabel: CATextLayer?
        /// What it draws changed since its last frame: the next frame draws it (the selected pane's always does). A pane
        /// that only moved keeps its last drawable on screen.
        var needsFrame = true

        init() {
            renderer = Renderer(layer: layer, monitorsMemoryPressure: false)
            renderer.preparedLimit = 2
            renderer.onPresent = { [layer] in layer.track($0) }
        }

        /// Show `image` (nil: nothing) of `file` under `key` (the viewer's: another key is another image to the renderer).
        func show(_ image: DecodedImage?, of file: ImageFile?, key: AnyHashable?) {
            // Another version of the photo is another image too, as in the single view (`setShown`).
            if let file, showsOldVersion(of: file) { renderer.setImage(nil, key: nil) }
            renderer.setImage(image, key: key)
            needsFrame = true
            if image != nil || file?.url != self.file?.url { setFailure(nil) }
            self.file = file
            tier = image?.tier
            approximate = image?.isApproximate ?? false
            rawSource = image?.rawSource
        }

        /// It shows this very version of its photo: one opened before its folder was listed had no size and date.
        fileprivate func listed(as file: ImageFile) { self.file = file }

        /// Its photo was renamed to `file`: it shows it as before.
        fileprivate func rename(to file: ImageFile, key: AnyHashable) {
            self.file = file
            renderer.rename(key: key)
        }

        /// The size of that text (`[hud] font_size`).
        var textStyle = HUDStyle() { didSet { if textStyle != oldValue { layoutFailure() } } }

        /// Say why its photo cannot be shown (nil: take that away).
        func setFailure(_ reason: String?) {
            guard let reason, let file else {
                failureLabel?.isHidden = true
                return
            }
            let label = failureLabel ?? Self.makeFailureLabel(in: layer)
            failureLabel = label
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            label.string = "Cannot open “\(file.name)”\n\(reason)"
            label.isHidden = false
            layoutFailure()
            CATransaction.commit()
        }

        /// The reason in the middle of the pane, at its scale (after a resize too) and at the text's size, or smaller
        /// where that is too tall for the pane; above its bottom row, which is the info line's, where they would meet.
        func layoutFailure() {
            guard let label = failureLabel, !label.isHidden, let text = label.string as? String else { return }
            let pane = layer.bounds.height
            // The room is the same at every setting (what the largest info line leaves, or half of a small pane), so that a
            // larger setting never ends in a smaller reason.
            let room = max(pane - 2 * HUD.lineRow(HUDStyle(fontSize: HUDStyle.largest)), pane / 2)
            func height(_ style: HUDStyle) -> CGFloat {
                let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: style.scaled(13))])
                return HUDBox.textSize(string, maxWidth: layer.bounds.width, paddingWidth: 16).size.height
            }
            var style = textStyle, needed = height(style)
            while needed > room, let smaller = style.smaller {
                style = smaller
                needed = height(style)
            }
            label.fontSize = style.scaled(13)
            label.contentsScale = layer.contentsScale
            needed = max(needed, style.scaled(44))
            label.frame = CGRect(x: 16, y: max(min((pane - needed) / 2, pane - HUD.lineRow(textStyle) - needed), 0),
                                 width: max(layer.bounds.width - 32, 0), height: min(needed, pane))
        }

        var showsFailure: Bool { failureLabel.map { !$0.isHidden } ?? false }

        private static func makeFailureLabel(in layer: CALayer) -> CATextLayer {
            let label = CATextLayer()
            label.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull()]
            label.font = NSFont.systemFont(ofSize: 13)
            label.foregroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
            label.alignmentMode = .center
            label.isWrapped = true
            label.truncationMode = .middle
            layer.addSublayer(label)
            return label
        }

        /// `file`, its photo, was saved anew since what it shows was decoded.
        func showsOldVersion(of file: ImageFile) -> Bool {
            guard let shown = self.file, shown.url == file.url, let old = FileStamp(shown), let new = FileStamp(file) else { return false }
            return old != new
        }

        /// Whether `image` of `file`, its photo, is better than what it shows (`ViewerWindowController.improves`), or newer.
        func wants(_ image: DecodedImage, of file: ImageFile) -> Bool {
            guard let tier, !showsOldVersion(of: file) else { return true }
            return ViewerWindowController.improves(image, on: tier, approximate: approximate, rawSource: rawSource)
        }
    }

    /// The order the panes show the photos in: they hold consecutive places of it. A photo's place is its position in the
    /// set, or among the photos compared if these are some of it (`ImagePipeline.subset`), or in the burst view of folders
    /// merged into one timeline (#239) burst after burst (`Bursts`), as in a folder of its camera's alone.
    struct Order {
        let files: [ImageFile]
        /// Of which set (`ImagePipeline.filesRevision`) it is the order, or that of some of its photos, which change with it;
        /// nil: of none, it goes by bursts.
        fileprivate let revision: Int?
        private let subset: PhotoSubset?
        private let bursts: Bursts?
        /// While the bursts are being made again (`held`), the positions of the photos whose order is known, and whether
        /// others follow them.
        private let known: [Int]?
        fileprivate var isHeld: Bool { known != nil }
        fileprivate let goesOn: Bool
        /// How many places there are.
        let count: Int

        /// `subset`: of these photos alone.
        init(_ files: [ImageFile], subset: PhotoSubset? = nil, revision: Int) {
            self.init(files, revision: revision, subset: subset, bursts: nil)
        }
        init(_ files: [ImageFile], bursts: Bursts) { self.init(files, revision: nil, subset: nil, bursts: bursts) }

        private init(_ files: [ImageFile], revision: Int?, subset: PhotoSubset?, bursts: Bursts?) {
            self.files = files
            self.revision = revision
            self.subset = subset
            self.bursts = bursts
            known = nil
            goesOn = false
            count = subset?.count ?? files.count
        }

        /// `room`: as many places without a photo after those known, if others follow them.
        fileprivate init(_ files: [ImageFile], known: [Int], goesOn: Bool, room: Int) {
            self.files = files
            revision = nil
            subset = nil
            bursts = nil
            self.known = known
            self.goesOn = goesOn
            count = known.count + (goesOn ? room : 0)
        }

        /// The place of the photo at position `i` of the set (nil: not known, or not one of them).
        func place(of i: Int) -> Int? {
            if let subset { return subset.contains(i) ? subset.place(of: i) : nil }
            if let known { return known.firstIndex(of: i) }
            return bursts?.place(of: i) ?? i
        }

        /// The position in the set of the photo at `place` (nil: none there, or not known).
        func photo(at place: Int) -> Int? {
            if let subset { return subset.photo(at: place) }
            if let known { return known.indices.contains(place) ? known[place] : nil }
            guard files.indices.contains(place) else { return nil }
            return bursts?.photo(at: place) ?? place
        }

        /// Where browsing goes on when photo `i` leaves the set, with those `leaves` names: to the one beside it that stays,
        /// the next one or (`backward`) the one before, else the other way.
        func next(from i: Int, backward: Bool, leaves: (Int) -> Bool) -> Int? {
            guard let place = place(of: i) else { return nil }
            func staying(_ places: some Sequence<Int>) -> Int? {
                for place in places { if let j = photo(at: place), !leaves(j) { return j } }
                return nil
            }
            func after() -> Int? { staying(stride(from: place + 1, to: count, by: 1)) }
            func before() -> Int? { staying(stride(from: place - 1, through: 0, by: -1)) }
            return backward ? before() ?? after() : after() ?? before()
        }
    }

    /// 2 or 4.
    let count: Int
    /// In screen order: left to right, then top to bottom.
    private(set) var panes: [Pane]
    /// The first pane's place in the order they were given last.
    private(set) var first = 0
    /// The pane of the photo on screen.
    private(set) var selected = 0
    /// The HUD's boxes, placed for the whole view: the selected pane draws them, moved into it (`sync`).
    var overlay: [Renderer.OverlayBox] = []
    /// Black behind the panes (the gaps between them), above the single view's last frame.
    private let container = CALayer()
    /// Where a photo is in the set now (nil: it left).
    private let position: (ImageFile) -> Int?
    /// The set whose own order they were given last (`Order.revision`).
    private var revision: Int?
    /// A part of an order: photos in it one after another, and whether others follow them.
    private struct Stretch {
        var files: [ImageFile] = []
        var goesOn = false
    }
    /// The photos in the panes and as many before and after them as there are panes, as the bursts had them last (`held`).
    /// Empty while the order is the set's.
    private var around = Stretch()
    /// The photos of `around` that left the set, the last one last, each with what was around it: an undo brings it back
    /// there (`held`), also once the burst view was off for a while. The oldest go.
    private var left: [(file: ImageFile, around: Stretch)] = []
    private static let leftLimit = 64
    /// Marks the selected pane: four boxes of white at 75 % along its edges, drawn in its frame with the HUD's (a step
    /// that moves the selection commits no Core Animation layer). Made for the pane size by `layout`.
    private var border: [Renderer.OverlayBox] = []
    /// Its width (points).
    static let borderWidth: CGFloat = 2
    private(set) var frames: [CGRect] = []
    private var size = CGSize(width: 1, height: 1)
    private var scale: CGFloat = 2

    /// Points between two panes.
    static let gap: CGFloat = 2

    /// A pane's renderer wants a frame (a pyramid level built, a refine due): its pane is drawn in the next one.
    var onNeedsDisplay: (() -> Void)?

    /// The size of the HUD's text (`[hud] font_size`), which the panes' reasons follow.
    var textStyle = HUDStyle() {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for pane in panes { pane.textStyle = textStyle }
            CATransaction.commit()
        }
    }

    /// Every pane draws its next frame (`ViewerWindowController.redraw`).
    func invalidate() { for pane in panes { pane.needsFrame = true } }

    /// `count` panes in `view`: their layers go below its overlay layer (the HUD). `position`: where a photo is in the set.
    init(count: Int, in view: ViewerView, position: @escaping (ImageFile) -> Int?) {
        self.count = count
        self.position = position
        panes = (0..<count).map { _ in Pane() }
        let none: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "sublayers": NSNull(),
                                        "contents": NSNull(), "hidden": NSNull()]
        container.actions = none
        container.backgroundColor = NSColor.black.cgColor
        container.isOpaque = true
        for pane in panes {
            pane.layer.actions = none
            container.addSublayer(pane.layer)
            pane.renderer.onNeedsDisplay = { [weak self, weak pane] in
                pane?.needsFrame = true
                self?.onNeedsDisplay?()
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.metalLayer.insertSublayer(container, below: view.overlayLayer)
        CATransaction.commit()
    }

    /// Take the layers away (the mode ends); the renderers let go of their images when the panes go.
    func remove() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.removeFromSuperlayer()
        CATransaction.commit()
    }

    var selectedRenderer: Renderer { panes[selected].renderer }
    var renderers: [Renderer] { panes.map(\.renderer) }

    /// The photos on screen, the selected one included.
    var files: [ImageFile] { panes.compactMap(\.file) }

    // MARK: Layout

    /// The panes' frames in a view of `size` points (origin top-left): side by side, or one above the other in a
    /// view taller than wide; four in two rows of two. Whole points, `gap` apart.
    static func frames(count: Int, in size: CGSize, gap: CGFloat = gap) -> [CGRect] {
        let columns = count == 2 ? (size.width >= size.height ? 2 : 1) : 2
        let rows = (count + columns - 1) / columns
        let w = max(((size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down), 1)
        let h = max(((size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)).rounded(.down), 1)
        return (0..<count).map { k in
            CGRect(x: CGFloat(k % columns) * (w + gap), y: CGFloat(k / columns) * (h + gap), width: w, height: h)
        }
    }

    /// The view is `size` points at `scale` (its backing scale): every pane's renderer gets its pane's size.
    func layout(size: CGSize, scale: CGFloat, flipped: Bool) {
        self.size = size
        self.scale = scale
        frames = Self.frames(count: count, in: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.isGeometryFlipped = flipped
        container.frame = CGRect(origin: .zero, size: size)
        for (k, pane) in panes.enumerated() {
            pane.layer.frame = frames[k]
            pane.renderer.setViewSize(frames[k].size, backingScale: scale)
            pane.needsFrame = true
            pane.layoutFailure()
        }
        CATransaction.commit()
        border = Self.border(pane: frames.first?.size ?? size, scale: scale)
    }

    /// The selection's boxes for a pane of `pane` points at `scale`: top, bottom, left, right (drawable pixels), their
    /// "text" a coverage of 75 % (white at 75 %, as the border layer it replaces), over no box.
    static func border(pane: CGSize, scale: CGFloat) -> [Renderer.OverlayBox] {
        let w = Int((pane.width * scale).rounded()), h = Int((pane.height * scale).rounded())
        let b = max(Int((borderWidth * scale).rounded()), 1)
        guard w > 2 * b, h > 2 * b else { return [] }
        func coverage(_ width: Int, _ height: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .shared
            guard let texture = RenderContext.shared.device.makeTexture(descriptor: d) else { return nil }
            let bytes = [UInt8](repeating: 191, count: width * height)
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width)
            return texture
        }
        guard let across = coverage(w, b), let down = coverage(b, h - 2 * b) else { return [] }
        func box(_ texture: MTLTexture, _ x: Int, _ y: Int) -> Renderer.OverlayBox {
            Renderer.OverlayBox(text: texture, rect: CGRect(x: x, y: y, width: texture.width, height: texture.height),
                                cornerRadius: 0, boxAlpha: 0)
        }
        return [box(across, 0, 0), box(across, 0, h - b), box(down, 0, b), box(down, w - b, b)]
    }

    /// Size of one pane (points).
    var paneSize: CGSize { frames.first?.size ?? size }

    /// The pane at `point` of the view and the point in it (nil: a gap or outside).
    func pane(at point: CGPoint) -> (index: Int, local: CGPoint)? {
        guard let k = frames.firstIndex(where: { $0.contains(point) }) else { return nil }
        return (k, CGPoint(x: point.x - frames[k].minX, y: point.y - frames[k].minY))
    }

    /// `point` of the view in its pane, clamped into the nearest pane when in a gap (a zoom anchor).
    func local(_ point: CGPoint) -> CGPoint {
        if let hit = pane(at: point) { return hit.local }
        let s = paneSize
        return CGPoint(x: min(max(point.x, 0), s.width), y: min(max(point.y, 0), s.height))
    }

    // MARK: Photos

    /// The first pane's place that shows the photo at place `index` of `files`: the panes stay where they are while it is
    /// in view, and move on just far enough to show it otherwise; never past the end.
    static func first(for index: Int, from current: Int, panes: Int, files: Int) -> Int {
        var first = current
        if index < first { first = index } else if index >= first + panes { first = index - panes + 1 }
        return max(0, min(first, files - panes))
    }

    /// `first(for:from:panes:files:)` for the photo at position `index` of the set, in `order`. The panes are where they
    /// were in the set they show (one comparison), and while the first and the selected one's photos have the places they
    /// had (two looks). Otherwise the set or the order changed: the photo on screen keeps its pane; when another one is on
    /// screen now (that one left the set, or an undo brought one back), the first of the panes' photos that is still there
    /// comes first.
    private func first(for index: Int, in order: Order) -> Int {
        let place = order.place(of: index) ?? 0
        func isInPlace(_ k: Int) -> Bool {
            guard let file = panes[k].file, let i = order.photo(at: first + k) else { return false }
            return order.files[i].url == file.url
        }
        var from = first
        if order.revision == nil || order.revision != revision, !isInPlace(selected) || selected > 0 && !isInPlace(0) {
            if let shown = panes[selected].file, order.files.indices.contains(index), order.files[index].url == shown.url {
                from = place - selected
            } else {
                from = panes.lazy.compactMap { $0.file.flatMap(self.position).flatMap(order.place) }.first ?? place
            }
        }
        return Self.first(for: place, from: from, panes: count, files: order.count)
    }

    /// The order while the bursts are being made again (the set changed, or their gap), a few milliseconds: that of the
    /// photos around the panes by the last bursts, those still in the set, with the photo at position `index` among them.
    /// So a pane keeps its photo, and one whose photo left the set goes on to the next of its burst, until the new bursts
    /// are there; one with none known stays empty meanwhile. A photo an undo brings back is among those it left (`left`). A
    /// few lookups by name.
    func held(_ files: [ImageFile], showing index: Int) -> Order {
        var around = around.files.isEmpty ? Stretch(files: self.files, goesOn: true) : around
        var known = around.files.compactMap(position)
        if !known.contains(index), let before = left.last(where: { $0.file.url == files[index].url }) {
            around = before.around
            known = around.files.compactMap(position)
        }
        if !known.contains(index) {
            // Gone to, or back after many others left: where its position in the set fits, nearest to the photo on screen
            // before.
            let near = panes[selected].file.flatMap(position).flatMap(known.firstIndex) ?? 0
            let fits = (0...known.count).filter {
                ($0 == 0 || known[$0 - 1] < index) && ($0 == known.count || index < known[$0])
            }
            known.insert(index, at: fits.min { abs($0 - near) < abs($1 - near) } ?? 0)
        }
        return Order(files, known: known, goesOn: around.goesOn, room: count)
    }

    /// Show the photos of `order` from where the one at position `index` of the set puts the panes on, that one selected:
    /// `image` gives each photo's pixels and `key` its renderer key. A photo that stays in view keeps its pane (which
    /// moves, if it must); one that comes into view takes a pane whose photo left. Every pane then shows `view` (the
    /// selected pane's before: the zoom and pan stay with the selection). The first time, the panes begin at that photo
    /// (as far as the end lets them). True when a pane moved or shows another photo.
    @discardableResult
    func update(_ order: Order, index: Int, view: Renderer.SharedView,
                image: (ImageFile) -> DecodedImage?, key: (ImageFile) -> AnyHashable,
                failure: (ImageFile) -> String? = { _ in nil }) -> Bool {
        first = first(for: index, in: order)
        revision = order.revision
        if revision == nil {
            // The set has changed since `around` was made: the bursts are not there yet.
            if order.isHeld {
                for file in around.files where position(file) == nil { left.append((file, around)) }
                if left.count > Self.leftLimit { left.removeFirst(left.count - Self.leftLimit) }
            }
            around.files = (max(first - count, 0)..<first + 2 * count).compactMap(order.photo).map { order.files[$0] }
            around.goesOn = order.goesOn || first + 2 * count < order.count
        } else if !around.files.isEmpty {
            around = Stretch()
        }
        let wanted = (first..<first + count).map { order.photo(at: $0).map { order.files[$0] } }
        var free = panes
        var placed: [Pane?] = Array(repeating: nil, count: count)
        for (k, file) in wanted.enumerated() {
            guard let file, let i = free.firstIndex(where: { $0.file?.url == file.url }) else { continue }
            let pane = free.remove(at: i)
            placed[k] = pane
            // Of a new version the old picture stays until that is decoded (`offer`).
            if !pane.showsOldVersion(of: file) { pane.listed(as: file) }
        }
        var changed = false
        for k in 0..<count where placed[k] == nil {
            let pane = free.removeFirst()
            if pane.file != wanted[k] || wanted[k] == nil && pane.renderer.image != nil {
                let shown = wanted[k].flatMap(image)
                pane.show(shown, of: wanted[k], key: wanted[k].map(key))
                // A photo without pixels that failed before says so (one lookup, only then).
                pane.setFailure(shown == nil ? wanted[k].flatMap(failure) : nil)
                changed = true
            }
            placed[k] = pane
        }
        let moved = zip(placed, panes).contains { $0 !== $1 }
        let wasSelected = selected
        selected = min(max((order.place(of: index) ?? 0) - first, 0), count - 1)
        // The bursts were made again and every pane shows its photo: a gesture in progress goes on.
        guard moved || changed || selected != wasSelected else { return false }
        panes = placed.map { $0! }
        for pane in panes { pane.renderer.follow(view, interacting: false) }
        // Only a pane that moved changes a layer (the selection is drawn in the frame).
        if moved {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (k, pane) in panes.enumerated() where pane.layer.frame != frames[k] { pane.layer.frame = frames[k] }
            CATransaction.commit()
        }
        return moved || changed
    }

    /// Photos were renamed (#125; old URL to new): each stays in its pane, at its zoom and turned as it is.
    func follow(_ renames: [URL: URL], key: (ImageFile) -> AnyHashable) {
        for pane in panes {
            guard let file = pane.file, renames[file.url] != nil else { continue }
            let renamed = file.following(renames)
            pane.rename(to: renamed, key: key(renamed))
        }
        func following(_ stretch: Stretch) -> Stretch {
            Stretch(files: stretch.files.map { $0.following(renames) }, goesOn: stretch.goesOn)
        }
        around = following(around)
        left = left.map { ($0.file, following($0.around)) }
    }

    /// The file of a photo took a rotation, or gave it back (#126), and is `file` now: its pane shows it as before. True when the
    /// picture of a pane turns with that (`Renderer.imageTook`): it wants a frame.
    func take(_ turned: FileOperations.Turned, as file: ImageFile) -> Bool {
        var turns = false
        for pane in panes {
            guard let shown = pane.file, shown.url == file.url, FileStamp(shown) == turned.was else { continue }
            pane.listed(as: file)
            guard pane.renderer.imageTook(turned.by) else { continue }
            pane.needsFrame = true
            turns = true
        }
        return turns
    }

    /// The photos a slide by one brings in, next and previous: each prepared (its GPU image and fit canvas, off the main
    /// thread) in the renderer that will show it, the first pane's for the next photo and the last pane's for the
    /// previous one (`update` gives a photo coming in the pane whose photo left), so that the step that slides makes
    /// none of it. `image`: a photo's sharp tier, if decoded.
    func prepareIncoming(showing index: Int, in order: Order, image: (ImageFile) -> DecodedImage?) {
        if let next = incoming(1, showing: index, in: order), let pixels = image(order.files[next]) {
            panes[0].renderer.prepare(pixels)
        }
        if let previous = incoming(-1, showing: index, in: order), let pixels = image(order.files[previous]) {
            panes[count - 1].renderer.prepare(pixels)
        }
    }

    /// The photos the panes show once the one at position `index` of the set is selected (`update`'s), in pane order.
    func files(showing index: Int, in order: Order) -> [ImageFile] {
        let start = first(for: index, in: order)
        return (start..<start + count).compactMap { order.photo(at: $0).map { order.files[$0] } }
    }

    /// The position in the set of the photo that slides by one bring in, with the one at position `index` selected: the next
    /// (`offset` 1), the previous (−1), or one farther that way; nil when there is none.
    func incoming(_ offset: Int, showing index: Int, in order: Order) -> Int? {
        order.photo(at: first(for: index, in: order) + (offset > 0 ? count - 1 : 0) + offset)
    }

    /// Show `image` (nil: its error) of `file`, the photo on screen, in its pane.
    func show(_ image: DecodedImage?, of file: ImageFile, key: AnyHashable) {
        let pane = panes.first { $0.file?.url == file.url } ?? panes[selected]
        pane.show(image, of: file, key: key)
    }

    /// `file` cannot be decoded: its pane says why. True when a pane shows it.
    func failed(_ file: ImageFile, reason: String) -> Bool {
        guard let pane = panes.first(where: { $0.file?.url == file.url }) else { return false }
        if pane.showsOldVersion(of: file) { pane.show(nil, of: file, key: nil) }
        guard pane.renderer.image == nil else { return false }
        pane.setFailure(reason)
        return true
    }

    /// A tier of `file` landed: its pane shows it if it is better than what it shows. True when it did.
    func offer(_ image: DecodedImage, of file: ImageFile, key: AnyHashable) -> Bool {
        guard let pane = panes.first(where: { $0.file?.url == file.url }), pane.wants(image, of: file) else { return false }
        pane.show(image, of: file, key: key)
        return true
    }

    // MARK: Frames

    /// Before each frame: every other pane follows the selected one (zoom, pan, a gesture in progress, the render
    /// settings and the fit), and the selected pane draws the HUD's boxes at its own bottom-left corner and the selection
    /// along its edges.
    func sync() {
        let master = panes[selected].renderer
        let view = master.sharedView
        let interacting = master.isInteracting
        for (k, pane) in panes.enumerated() {
            let renderer = pane.renderer
            if k != selected {
                var changed = false
                if renderer.settings != master.settings { renderer.settings = master.settings; changed = true }
                if renderer.fit != master.fit { renderer.fit = master.fit; changed = true }
                if renderer.keepZoom != master.keepZoom { renderer.keepZoom = master.keepZoom }
                let before = (renderer.sharedView, renderer.effectiveScale, renderer.isInteracting)
                renderer.follow(view, interacting: interacting)
                if !renderer.overlay.isEmpty { renderer.overlay = []; changed = true }
                if changed || !before.0.matches(renderer.sharedView, tolerance: 0) || before.1 != renderer.effectiveScale
                    || before.2 != renderer.isInteracting { pane.needsFrame = true }
            }
        }
        master.overlay = Self.overlay(overlay, in: frames.indices.contains(selected) ? frames[selected].size : size,
                                      of: size, scale: scale) + border
    }

    /// The HUD's `boxes`, placed for a view of `size` points (the line at its bottom-left corner, the details above it;
    /// top-left drawable pixels at `scale`), as a pane of `pane` points draws them: at its own bottom-left corner. A
    /// pane's drawable starts at its own top-left corner, so only the height between the two bottoms moves them.
    static func overlay(_ boxes: [Renderer.OverlayBox], in pane: CGSize, of size: CGSize,
                        scale: CGFloat) -> [Renderer.OverlayBox] {
        let dy = (pane.height - size.height) * scale
        guard dy != 0 else { return boxes }
        return boxes.map { box in
            Renderer.OverlayBox(text: box.text, rect: box.rect.offsetBy(dx: 0, dy: dy), cornerRadius: box.cornerRadius,
                                boxAlpha: box.boxAlpha, isColor: box.isColor, textScale: box.textScale)
        }
    }

    /// Encode and present a frame of every pane; `tag` marks their drawables for the frame tracking (the first
    /// presented reports it). At most `Renderer.canvasesPerFrame` panes re-rasterise their canvas in it, the selected
    /// one first, then those held back before: the others draw the gesture path, and true says that a frame should
    /// follow for them (next vsync), so that four panes settling at once never take more GPU time in one frame than the
    /// single view's settle (#104).
    @discardableResult
    func render(tag: Int?) -> Bool {
        sync()
        var rasterised = 0, deferred = false
        // The selected pane, then those held back last frame (so that none waits for long), then the others.
        let others = panes.indices.filter { $0 != selected }
        for k in [selected] + others.filter({ panes[$0].renderer.deferredRaster })
            + others.filter({ !panes[$0].renderer.deferredRaster }) {
            let pane = panes[k]
            // A pane that only moved, or nothing at all, keeps its last frame on screen: no drawable, no GPU work.
            guard k == selected || pane.needsFrame || pane.renderer.deferredRaster else { continue }
            pane.needsFrame = false
            if let tag { pane.layer.nextTag = tag }
            pane.renderer.defersRaster = rasterised >= Renderer.canvasesPerFrame
            pane.renderer.render()
            pane.renderer.defersRaster = false
            if pane.renderer.lastFrameRasterised { rasterised += 1 }
            if pane.renderer.deferredRaster { deferred = true }
        }
        return deferred
    }

    /// Reports each pane's presented drawables (`PresentationTrackingLayer.onPresented`).
    var onPresented: ((Int, CFTimeInterval) -> Void)? {
        didSet { for pane in panes { pane.layer.onPresented = onPresented } }
    }

    /// The GPU time of every pane's last frame together (ms; tests and the trace).
    var lastFrameGPUms: Double { panes.reduce(0) { $0 + $1.renderer.lastFrameGPUms } }
}
