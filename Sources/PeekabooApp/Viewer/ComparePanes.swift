import AppKit
import PeekabooCore
import PeekabooRender
import QuartzCore

/// Compare mode (#104): 2 or 4 photos of the browsing set side by side, each pane a `CAMetalLayer` with a renderer of
/// its own, above the viewer's layer and below the HUD. Made when the mode begins, never at launch; the single view's
/// renderer stays as it was meanwhile and draws nothing.
///
/// The panes show consecutive photos: the selected one is the photo on screen (the pipeline's current file), so the
/// arrows move the selection, and past the last or the first pane the panes move on by one. A pane keeps its renderer
/// while its photo stays in view (its texture, pyramid and canvas with it) and only moves; a photo that comes into view
/// takes the renderer of one that left. Each renderer keeps one GPU image (`Renderer.preparedLimit`), so the panes
/// never evict each other's, nor the single view's neighbours.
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

        init() {
            renderer = Renderer(layer: layer, monitorsMemoryPressure: false)
            renderer.preparedLimit = 1
        }

        /// Show `image` (nil: nothing) of `file` under `key` (the viewer's: another key is another image to the renderer).
        func show(_ image: DecodedImage?, of file: ImageFile?, key: AnyHashable?) {
            renderer.setImage(image, key: key)
            self.file = file
            tier = image?.tier
            approximate = image?.isApproximate ?? false
            rawSource = image?.rawSource
        }

        /// Whether `image` of its photo is better than what it shows (`ViewerWindowController.improves`).
        func wants(_ image: DecodedImage) -> Bool {
            guard let tier else { return true }
            return ViewerWindowController.improves(image, on: tier, approximate: approximate, rawSource: rawSource)
        }
    }

    /// 2 or 4.
    let count: Int
    /// In screen order: left to right, then top to bottom.
    private(set) var panes: [Pane]
    /// Position in the browsing set of the first pane's photo.
    private(set) var first = 0
    /// The pane of the photo on screen.
    private(set) var selected = 0
    /// The HUD's boxes, placed for the whole view: the selected pane draws them, moved into it (`sync`).
    var overlay: [Renderer.OverlayBox] = []
    /// Black behind the panes (the gaps between them), above the single view's last frame.
    private let container = CALayer()
    /// Marks the selected pane.
    private let border = CALayer()
    private var frames: [CGRect] = []
    private var size = CGSize(width: 1, height: 1)
    private var scale: CGFloat = 2

    /// Points between two panes.
    static let gap: CGFloat = 2

    /// `count` panes in `view`: their layers go below its overlay layer (the HUD), the border into the overlay layer.
    init(count: Int, in view: ViewerView) {
        self.count = count
        panes = (0..<count).map { _ in Pane() }
        let none: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "sublayers": NSNull(),
                                        "contents": NSNull(), "hidden": NSNull()]
        container.actions = none
        container.backgroundColor = NSColor.black.cgColor
        container.isOpaque = true
        border.actions = none
        border.borderWidth = 2
        border.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        for pane in panes {
            pane.layer.actions = none
            container.addSublayer(pane.layer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.metalLayer.insertSublayer(container, below: view.overlayLayer)
        view.overlayLayer.insertSublayer(border, at: 0)
        CATransaction.commit()
    }

    /// Take the layers away (the mode ends); the renderers let go of their images when the panes go.
    func remove() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.removeFromSuperlayer()
        border.removeFromSuperlayer()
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
        }
        border.frame = frames[selected]
        CATransaction.commit()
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

    /// The first pane's position that shows `index` among `files` photos: the panes stay where they are while it is in
    /// view, and move on just far enough to show it otherwise; never past the end of the set.
    static func first(for index: Int, from current: Int, panes: Int, files: Int) -> Int {
        var first = current
        if index < first { first = index } else if index >= first + panes { first = index - panes + 1 }
        return max(0, min(first, files - panes))
    }

    /// Show the photos of `files` from where `index` puts the panes on, `index` selected: `image` gives each photo's
    /// pixels and `key` its renderer key. A photo that stays in view keeps its pane (which moves, if it must); one that
    /// comes into view takes a pane whose photo left. Every pane then shows `view` (the selected pane's before: the
    /// zoom and pan stay with the selection). `starting`: the panes begin at `index` (as far as the end of the set lets
    /// them). True when a pane moved or shows another photo.
    @discardableResult
    func update(files: [ImageFile], index: Int, starting: Bool = false, view: Renderer.SharedView,
                image: (ImageFile) -> DecodedImage?, key: (ImageFile) -> AnyHashable) -> Bool {
        first = Self.first(for: index, from: starting ? index : first, panes: count, files: files.count)
        let wanted: [ImageFile?] = (0..<count).map { files.indices.contains(first + $0) ? files[first + $0] : nil }
        var free = panes
        var placed: [Pane?] = Array(repeating: nil, count: count)
        for (k, file) in wanted.enumerated() {
            guard let file, let i = free.firstIndex(where: { $0.file?.url == file.url }) else { continue }
            let pane = free.remove(at: i)
            // The same photo, listed anew (its size or date): its pixels as the pipeline has them now.
            if pane.file != file { pane.show(image(file), of: file, key: key(file)) }
            placed[k] = pane
        }
        var changed = false
        for k in 0..<count where placed[k] == nil {
            let pane = free.removeFirst()
            if pane.file != wanted[k] || wanted[k] == nil && pane.renderer.image != nil {
                pane.show(wanted[k].flatMap(image), of: wanted[k], key: wanted[k].map(key))
                changed = true
            }
            placed[k] = pane
        }
        let moved = zip(placed, panes).contains { $0 !== $1 }
        panes = placed.map { $0! }
        let before = selected
        selected = min(max(index - first, 0), count - 1)
        for pane in panes { pane.renderer.follow(view, interacting: false) }
        if moved || changed || selected != before {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (k, pane) in panes.enumerated() where pane.layer.frame != frames[k] { pane.layer.frame = frames[k] }
            border.frame = frames[selected]
            CATransaction.commit()
        }
        return moved || changed
    }

    /// Show `image` (nil: its error) of `file`, the photo on screen, in its pane.
    func show(_ image: DecodedImage?, of file: ImageFile, key: AnyHashable) {
        let pane = panes.first { $0.file?.url == file.url } ?? panes[selected]
        pane.show(image, of: file, key: key)
    }

    /// A tier of `file` landed: its pane shows it if it is better than what it shows. True when it did.
    func offer(_ image: DecodedImage, of file: ImageFile, key: AnyHashable) -> Bool {
        guard let pane = panes.first(where: { $0.file?.url == file.url }), pane.wants(image) else { return false }
        pane.show(image, of: file, key: key)
        return true
    }

    // MARK: Frames

    /// Before each frame: every other pane follows the selected one (zoom, pan, a gesture in progress, the render
    /// settings and the fit), and the selected pane draws the HUD's boxes, moved from the view's bottom-left corner to
    /// its own.
    func sync() {
        let master = panes[selected].renderer
        let view = master.sharedView
        let interacting = master.isInteracting
        for (k, pane) in panes.enumerated() {
            let renderer = pane.renderer
            if k != selected {
                if renderer.settings != master.settings { renderer.settings = master.settings }
                if renderer.fit != master.fit { renderer.fit = master.fit }
                if renderer.keepZoom != master.keepZoom { renderer.keepZoom = master.keepZoom }
                renderer.follow(view, interacting: interacting)
                if !renderer.overlay.isEmpty { renderer.overlay = [] }
            }
        }
        let frame = frames.indices.contains(selected) ? frames[selected] : CGRect(origin: .zero, size: size)
        let dx = -frame.minX * scale, dy = -(size.height - frame.maxY) * scale
        master.overlay = overlay.map { box in
            Renderer.OverlayBox(text: box.text, rect: box.rect.offsetBy(dx: dx, dy: dy), cornerRadius: box.cornerRadius,
                                boxAlpha: box.boxAlpha, isColor: box.isColor, textScale: box.textScale)
        }
    }

    /// Encode and present a frame of every pane; `tag` marks their drawables for the frame tracking (the first
    /// presented reports it).
    func render(tag: Int?) {
        sync()
        for pane in panes {
            if let tag { pane.layer.nextTag = tag }
            pane.renderer.render()
        }
    }

    /// Reports each pane's presented drawables (`PresentationTrackingLayer.onPresented`).
    var onPresented: ((Int, CFTimeInterval) -> Void)? {
        didSet { for pane in panes { pane.layer.onPresented = onPresented } }
    }

    /// The GPU time of every pane's last frame together (ms; tests and the trace).
    var lastFrameGPUms: Double { panes.reduce(0) { $0 + $1.renderer.lastFrameGPUms } }
}
