import AppKit
import Metal
import PeekabooCore
import PeekabooRender
import QuartzCore

/// What the info overlay shows for the current image.
struct HUDContent: Equatable {
    /// `name · index/count · ★3+ N · ✗ N · Picks N/T · dims · zoom % · rating/label` (`name · Picks index/count · …` in
    /// the picks-only view, `name · Yellow index/count · …` with another filter on)
    var line = ""
    /// Full-mode rows (label, value).
    var details: [Row] = []
    /// A state that holds until it is turned off, at the other end of the line's row (`Auto-advance →`); nil: none. It
    /// shows with the line, which keeps clear of it, and is measured again only when its text changes.
    var badge: String?
    struct Row: Hashable { var label: String; var value: String }
}

/// Removes implicit animations from a layer (the HUD changes in one frame, never fades in).
private let noActions: [String: CAAction] = [
    "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull(),
    "opacity": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "backgroundColor": NSNull(),
    "sublayers": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(), "contentsScale": NSNull(),
]

/// A rounded, translucent black box holding one `CATextLayer`: the badge, the toast and the message (and, in the tests,
/// the reference the info overlay's boxes are compared with: they were such boxes).
final class TextBox {
    let box = CALayer()
    let text = CATextLayer()
    var padding = CGSize(width: 9, height: 5)

    init(cornerRadius: CGFloat = 6, alpha: CGFloat = 0.55) {
        box.backgroundColor = CGColor(gray: 0, alpha: alpha)
        box.cornerRadius = cornerRadius
        box.actions = noActions
        text.actions = noActions
        text.isWrapped = true
        text.truncationMode = .end
        text.alignmentMode = .left
        // Drawn on the main thread in the commit (the layer's default). Drawn asynchronously, a text layer wider than
        // ~120 pixels (any toast on a Retina display, a toast of a filter's name and count at 1×) is drawn on Core
        // Animation's drawing queue, and the same commit waits for it there (`CABackingStoreGetFrontTexture`, a
        // `dispatch_sync`): 0.16–0.33 ms blocked on an M4 Pro, up to 2 ms on a small virtual machine, for a drawing that
        // costs the main thread less itself (a toast's commit 0.15–0.19 ms instead of 0.41–0.66, median).
        box.addSublayer(text)
        box.isHidden = true
    }

    /// Set the text and size the box to fit (at most `maxWidth` wide), measured as the info overlay's boxes are
    /// (`HUDBox.textSize`). Returns the box size.
    @discardableResult
    func set(_ string: NSAttributedString, maxWidth: CGFloat) -> CGSize {
        let (size, _, singleLine) = HUDBox.textSize(string, maxWidth: maxWidth, paddingWidth: padding.width)
        text.isWrapped = !singleLine
        text.string = string
        text.frame = CGRect(x: padding.width, y: padding.height, width: size.width, height: size.height)
        box.bounds = CGRect(x: 0, y: 0, width: size.width + 2 * padding.width, height: size.height + 2 * padding.height)
        return box.bounds.size
    }

    func setScale(_ scale: CGFloat) {
        box.contentsScale = scale
        text.contentsScale = scale
    }
}

/// The HUD. The info line and full mode's details are drawn in the Metal frame (`Renderer.overlay`): each box is
/// rasterised off the main thread, the lines of the neighbours the viewer prepares ahead of time (kept until they are no
/// neighbours), so that a navigation only swaps a prepared texture in, in the frame of the image, and commits no Core
/// Animation layer (a text change cost 0.7–0.9 ms to commit on an efficiency core, #147). A line not drawn yet (a
/// rating, a zoom %, a filter, a resize) keeps the one shown until it lands, and the host draws a frame for it then
/// (`onNeedsFrame`). The badge, toasts, progress line, centred message and help overlay are Core Animation layers above
/// the Metal layer (they change rarely), updated only when their content changes, always with actions disabled.
final class HUD {
    private let root = CALayer()
    /// The badge's box, with the text shown last (`laidOutBadge`).
    private var badge = TextBox()
    /// A second badge box, hidden, with the text shown before (`spareBadgeText`) still measured and drawn; nil until a
    /// second text shows. A badge that turns back and forth (`Auto-advance →` / `←` at each step of an A/B comparison)
    /// swaps the two boxes, two `isHidden` changes, instead of measuring and drawing its text again at every turn
    /// (~36 µs per HUD update with its commit).
    private var spareBadge: TextBox?
    private let toast = TextBox(cornerRadius: 8, alpha: 0.7)
    private let message = TextBox(cornerRadius: 10, alpha: 0.0)
    private let help = CALayer()
    private var helpColumns: [CATextLayer] = []
    private let progress = CALayer()
    private let progressBar = CALayer()

    private var size = CGSize(width: 100, height: 100)
    private var topInset: CGFloat = 0
    /// 0 until the first layout, so the text layers always receive the real backing scale.
    private var scale: CGFloat = 0
    private var content = HUDContent()
    /// The text the badge box was last set to.
    private var laidOutBadge: String?
    /// The text the spare badge box holds (nil: none, or one measured for another size).
    private var spareBadgeText: String?
    private(set) var toastGeneration = 0
    /// The last toast's text: what a command of another app is answered with (#134).
    private(set) var toastText = ""
    private var messageText: String?
    private var helpSections: [(title: String, lines: [(keys: String, title: String)])]?

    // The info overlay (drawn in the frame).
    private let device: MTLDevice
    /// Puts the overlay's boxes on the frame (the renderer's `overlay`).
    var onOverlay: (([Renderer.OverlayBox]) -> Void)?
    /// The overlay changed: a frame should show it (a navigation renders one right after anyway).
    var onNeedsFrame: (() -> Void)?
    /// The boxes drawn, by text and scale: `drawnLimit` and the `pinned` ones, the least recently used dropped first, never
    /// those shown or pinned (so a pinch's zoom percentages keep as many as before the neighbours' were pinned).
    private var drawn: [HUDBoxKey: HUDBox] = [:]
    private var drawnOrder: [HUDBoxKey] = []
    private static let drawnLimit = 16
    /// The boxes of the lines drawn ahead for the neighbours (the last pinning `prepare`): kept like the ones shown, so
    /// that a zoom gesture's lines (one per zoom %) cannot push them out before the step that shows one.
    private var pinned: [HUDBoxKey] = []
    /// The line of the same photo drawn before something every line shows changed (`setContent(_:frameFollows:interim:)`),
    /// shown while the content's own boxes are drawn.
    private var interim: (line: HUDBoxKey?, details: HUDBoxKey?)?
    /// Boxes being drawn off the main thread.
    private var drawing: Set<HUDBoxKey> = []
    /// What the content and the layout want on screen (nil: no such box), and what is there.
    private var wanted: (line: HUDBoxKey?, details: HUDBoxKey?)
    private var shown: (line: HUDBox?, details: HUDBox?)
    private static let drawQueue = DispatchQueue(label: "com.thilllon.peekaboo.hud", qos: .userInitiated)

    var mode: AppConfig.HUDMode = .minimal { didSet { if mode != oldValue { refreshInfo() } } }
    /// `view.hud_hide`: hide every overlay (the toast still confirms actions).
    var hidesAll = false { didSet { if hidesAll != oldValue { refreshInfo() } } }
    var isHelpVisible: Bool { helpSections != nil }
    /// The info line shows (not off, not hidden): the neighbours' lines are worth drawing ahead.
    var drawsInfo: Bool { !hidesAll && mode != .off }

    private static let badgeColor = NSColor(calibratedRed: 1, green: 0.84, blue: 0.45, alpha: 1)
    private static let toastFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let messageFont = NSFont.systemFont(ofSize: 15, weight: .medium)

    init(parent: CALayer, device: MTLDevice = RenderContext.shared.device) {
        self.device = device
        root.actions = noActions
        root.isGeometryFlipped = false
        parent.addSublayer(root)
        for layer in [badge.box, toast.box, message.box, help, progress] { root.addSublayer(layer) }
        help.backgroundColor = CGColor(gray: 0, alpha: 0.78)
        help.cornerRadius = 12
        help.actions = noActions
        help.isHidden = true
        progress.actions = noActions
        progress.isHidden = true
        progress.masksToBounds = true
        progressBar.backgroundColor = CGColor(gray: 1, alpha: 0.75)
        progressBar.actions = noActions
        progress.addSublayer(progressBar)
        message.padding = CGSize(width: 16, height: 10)
    }

    // MARK: Geometry

    func layout(size: CGSize, topInset: CGFloat, scale: CGFloat) {
        let scaleChanged = scale != self.scale
        let widthChanged = abs(size.width - self.size.width) >= 1
        self.size = size
        self.topInset = topInset
        self.scale = scale
        transaction {
            root.frame = CGRect(origin: .zero, size: size)
            if scaleChanged {
                for box in [badge, toast, message] { box.setScale(scale) }
                spareBadge?.setScale(scale)
                for column in helpColumns { column.contentsScale = scale }
            }
            progress.frame = CGRect(x: 0, y: size.height - 2, width: size.width, height: 2)
            progressBar.frame = CGRect(x: 0, y: 0, width: max(size.width * 0.22, 60), height: 2)
            layoutBadge()
            layoutMessage()
            layoutToast()
        }
        // The boxes on screen move with the size; the line truncates to the new width (and is drawn at a new scale).
        publishOverlay()
        if widthChanged || scaleChanged { refreshInfo(relayout: true) }
        if helpSections != nil { renderHelp() }
    }

    private static let margin: CGFloat = 12

    /// The badge at the other end of the info line's row.
    private func layoutBadge() {
        let badgeSize = badge.box.bounds.size
        badge.box.frame.origin = CGPoint(x: size.width - Self.margin - badgeSize.width,
                                         y: size.height - Self.margin - badgeSize.height)
    }

    private func layoutMessage() {
        let s = message.box.bounds.size
        message.box.frame.origin = CGPoint(x: ((size.width - s.width) / 2).rounded(), y: ((size.height - s.height) / 2).rounded())
    }

    private func layoutToast() {
        let s = toast.box.bounds.size
        toast.box.frame.origin = CGPoint(x: ((size.width - s.width) / 2).rounded(), y: max(topInset, 0) + 40)
    }

    // MARK: Info

    /// Show `new`. `frameFollows`: the caller renders a frame right after (a navigation), so a box drawn already asks
    /// for none. `interim`: the same photo's line as it was before something every line shows changed (a mark's counters
    /// just before the step a key makes with it): shown in the meantime if it is drawn, rather than the line of the photo
    /// left.
    func setContent(_ new: HUDContent, frameFollows: Bool = false, interim: HUDContent? = nil) {
        guard new != content else { return }
        content = new
        self.frameFollows = frameFollows
        defer { self.frameFollows = false }
        Trace.log("hud: \(new.line)\(new.badge.map { " | badge \($0)" } ?? "")\(new.details.isEmpty ? "" : " | " + new.details.map { "\($0.label)=\($0.value)" }.joined(separator: "; "))")
        refreshInfo(interim: interim)
    }

    /// Within `setContent(_:frameFollows:interim:)`: the caller's frame shows the boxes.
    private var frameFollows = false

    /// The caller's frame (a step's) shows `content`'s boxes if they are drawn (a lookup): the line of the photo it
    /// steps to as drawn before something every line shows changed in this turn (a move took the photo left out of the
    /// set), not the line of the photo left. The next `setContent` keeps them on screen until its own boxes are drawn.
    /// False if they are not drawn.
    @discardableResult
    func showMeanwhile(_ content: HUDContent) -> Bool {
        let keys = keys(for: content, showBadge: content.badge != nil)
        guard let line = keys.line.flatMap(box(for:)) else { return false }
        let details = keys.details.flatMap(box(for:))
        guard keys.details == nil || details != nil else { return false }
        guard shown.line !== line || shown.details !== details else { return true }
        shown = (line, details)
        frameFollows = true
        defer { frameFollows = false }
        publishOverlay()
        return true
    }

    /// `relayout`: the size or scale changed, so the badge is measured again even if it did not change. `interim`: see
    /// `setContent(_:frameFollows:interim:)`.
    private func refreshInfo(relayout: Bool = false, interim interimContent: HUDContent? = nil) {
        if relayout {
            laidOutBadge = nil
            spareBadgeText = nil
        }
        let showLine = !hidesAll && mode != .off && !content.line.isEmpty
        // The badge shows with the line, which keeps clear of it (a Core Animation box: it changes rarely).
        let showBadge = showLine && content.badge != nil
        let newBadge = showBadge && content.badge != laidOutBadge
        if newBadge || badge.box.isHidden == showBadge || relayout {
            transaction {
                if showBadge, let text = content.badge, text != laidOutBadge { setBadge(text) }
                if badge.box.isHidden == showBadge { badge.box.isHidden = !showBadge }
                layoutBadge()
            }
        }
        wanted = keys(for: content, showBadge: showBadge)
        interim = interimContent.map { keys(for: $0, showBadge: showBadge) }
        applyWanted()
    }

    /// The boxes `content` shows at the current layout (nil: none).
    private func keys(for content: HUDContent, showBadge: Bool) -> (line: HUDBoxKey?, details: HUDBoxKey?) {
        guard scale > 0, !hidesAll, mode != .off, !content.line.isEmpty else { return (nil, nil) }
        let badgeRoom = showBadge ? badge.box.bounds.width + 8 : 0
        let line = HUDBoxKey(text: .line(content.line), maxWidth: size.width - 24 - badgeRoom, scale: scale)
        guard mode == .full, !content.details.isEmpty else { return (line, nil) }
        return (line, HUDBoxKey(text: .details(content.details), maxWidth: min(size.width - 24, 560), scale: scale))
    }

    /// Draw ahead the boxes of `contents` that are not drawn (the neighbours' lines: a navigation to one only swaps its
    /// line in). `pin`: these are all the neighbours' lines now; their boxes are kept until the next pinning call.
    func prepare(_ contents: [HUDContent], pin: Bool = true) {
        guard drawsInfo else { return }
        var slots: [HUDBoxKey] = []
        func want(_ key: HUDBoxKey?) {
            guard let key else { return }
            let slot = Self.slot(key)
            // A pinned box stays whatever its place among the least recently used: a lookup, no reordering.
            if pin {
                slots.append(slot)
                if let box = drawn[slot], box.fits(key) { return }
            } else if box(for: key) != nil {
                return
            }
            draw(key)
        }
        for next in contents {
            let keys = keys(for: next, showBadge: next.badge != nil)
            want(keys.line)
            want(keys.details)
        }
        if pin { pinned = slots }
    }

    /// Where the box of `key` is kept: one per text and scale, whatever the width.
    private static func slot(_ key: HUDBoxKey) -> HUDBoxKey { HUDBoxKey(text: key.text, maxWidth: 0, scale: key.scale) }

    /// The box drawn for `key`: one of its text and scale whose width it fits (the same box at any width it fits in).
    private func box(for key: HUDBoxKey) -> HUDBox? {
        let slot = Self.slot(key)
        guard let box = drawn[slot], box.fits(key) else { return nil }
        if drawnOrder.last != slot, let i = drawnOrder.firstIndex(of: slot) {
            drawnOrder.remove(at: i)
            drawnOrder.append(slot)
        }
        return box
    }

    /// Show what is wanted once every box of it is drawn; draw the missing ones. Until then the boxes shown stay, or the
    /// interim's (the same photo's earlier line) show if they are drawn.
    private func applyWanted() {
        let line = wanted.line.flatMap(box(for:)), details = wanted.details.flatMap(box(for:))
        var missing = false
        for (key, box) in [(wanted.line, line), (wanted.details, details)] where key != nil && box == nil {
            missing = true
            draw(key!)
        }
        if missing {
            guard let interim, let interimLine = interim.line.flatMap(box(for:)) else { return }
            let interimDetails = interim.details.flatMap(box(for:))
            guard interim.details == nil || interimDetails != nil,
                  shown.line !== interimLine || shown.details !== interimDetails else { return }
            shown = (interimLine, interimDetails)
            publishOverlay()
            return
        }
        interim = nil
        guard shown.line !== line || shown.details !== details else { return }
        shown = (line, details)
        publishOverlay()
    }

    /// Draw `key` off the main thread; it joins the drawn boxes in a later turn (and shows if it is still wanted).
    private func draw(_ key: HUDBoxKey) {
        let slot = Self.slot(key)
        guard drawing.insert(slot).inserted else { return }
        let device = self.device
        Self.drawQueue.async { [weak self] in
            let box = HUDBox.draw(key, device: device)
            // The renderer's pipelines for it are made before it gets the box: the main thread only looks them up.
            RenderContext.shared.prepareOverlay(color: box?.isColor == true)
            DispatchQueue.main.async { self?.landed(box, slot: slot) }
        }
    }

    private func landed(_ box: HUDBox?, slot: HUDBoxKey) {
        drawing.remove(slot)
        guard let box else { return }
        boxesDrawn += 1
        if drawn.updateValue(box, forKey: slot) == nil {
            drawnOrder.append(slot)
            // The least recently used go, never a box shown or pinned (the pinned ones are on top of the limit), each looked
            // at once.
            var looked = 0
            while drawnOrder.count > Self.drawnLimit + pinned.count, looked < drawnOrder.count {
                looked += 1
                let old = drawnOrder.removeFirst()
                if drawn[old] !== shown.line, drawn[old] !== shown.details, !pinned.contains(old) {
                    drawn[old] = nil
                } else {
                    drawnOrder.append(old)
                }
            }
        } else if let i = drawnOrder.firstIndex(of: slot) {
            drawnOrder.remove(at: i)
            drawnOrder.append(slot)
        }
        // Wanted now and drawn for another width: the box wanted is drawn next.
        if wanted.line?.text == box.key.text || wanted.details?.text == box.key.text { applyWanted() }
    }

    /// The shown boxes on the frame: the line at the bottom left, the details above it. Boxes drawn for the backing
    /// scale before a change show scaled until the ones drawn for the new scale land (a frame or two later).
    private func publishOverlay() {
        var boxes: [Renderer.OverlayBox] = []
        if let line = shown.line {
            let y = size.height - Self.margin - line.size.height
            boxes.append(line.overlay(at: CGPoint(x: Self.margin, y: y), scale: scale))
            if let details = shown.details {
                boxes.append(details.overlay(at: CGPoint(x: Self.margin, y: y - 6 - details.size.height), scale: scale))
            }
        }
        onOverlay?(boxes)
        if !frameFollows { onNeedsFrame?() }
    }

    /// Boxes are being drawn off the main thread (tests).
    var isDrawing: Bool { !drawing.isEmpty }
    /// Boxes drawn so far (tests).
    private(set) var boxesDrawn = 0

    /// The text of the boxes on screen (tests): the line and the details, nil where none shows.
    var shownText: (line: String?, details: [HUDContent.Row]?) {
        var line: String?, details: [HUDContent.Row]?
        if case .line(let text)? = shown.line?.key.text { line = text }
        if case .details(let rows)? = shown.details?.key.text { details = rows }
        return (line, details)
    }

    /// Frames of the boxes on screen, in points (tests).
    var shownFrames: (line: CGRect?, details: CGRect?) {
        guard let line = shown.line else { return (nil, nil) }
        let y = size.height - Self.margin - line.size.height
        let lineFrame = CGRect(origin: CGPoint(x: Self.margin, y: y), size: line.size)
        return (lineFrame, shown.details.map { CGRect(origin: CGPoint(x: Self.margin, y: y - 6 - $0.size.height), size: $0.size) })
    }

    /// The badge shows `text` now: in the box shown if it holds nothing measured yet, else in the spare box (drawn
    /// there unless it holds `text` already), which swaps places with the box shown.
    private func setBadge(_ text: String) {
        defer { laidOutBadge = text }
        guard let shownText = laidOutBadge else {
            badge.set(Self.badgeString(text), maxWidth: size.width - 24)
            return
        }
        let shown = badge
        let spare = spareBadge ?? makeSpareBadge()
        if spareBadgeText != text { spare.set(Self.badgeString(text), maxWidth: size.width - 24) }
        shown.box.isHidden = true
        badge = spare
        spareBadge = shown
        spareBadgeText = shownText
    }

    private func makeSpareBadge() -> TextBox {
        let box = TextBox()
        box.setScale(scale)
        root.insertSublayer(box.box, above: badge.box)
        return box
    }

    private static func badgeString(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: HUDBox.lineFont, .foregroundColor: badgeColor])
    }

    // MARK: Toast

    /// The toast `showToast` returned `generation` for is still the one shown: no other toast replaced it.
    func isShowingToast(_ generation: Int) -> Bool { toastGeneration == generation }

    /// Show `text` for `seconds` (1.2 confirms an action) at the same spot (replaces the previous toast). Returns the
    /// toast's generation.
    @discardableResult
    func showToast(_ text: String, seconds: TimeInterval = 1.2) -> Int {
        Trace.log("toast: \(text)")
        toastGeneration += 1
        toastText = text
        let generation = toastGeneration
        transaction {
            toast.box.removeAllAnimations()
            toast.box.opacity = 1
            toast.box.isHidden = false
            toast.set(NSAttributedString(string: text, attributes: [
                .font: Self.toastFont, .foregroundColor: NSColor.white,
            ]), maxWidth: size.width - 40)
            layoutToast()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.toastGeneration == generation else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.18
            self.transaction {
                self.toast.box.opacity = 0
                self.toast.box.add(fade, forKey: "fade")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.toastGeneration == generation else { return }
                self.transaction { self.toast.box.isHidden = true }
            }
        }
        return generation
    }

    // MARK: Progress line

    /// 2-px indeterminate line along the bottom edge (shown when the target has no pixels after 150 ms).
    func setLoading(_ loading: Bool) {
        guard loading == progress.isHidden else { return }
        transaction {
            progress.isHidden = !loading
            if loading {
                let sweep = CABasicAnimation(keyPath: "position.x")
                let w = progressBar.bounds.width
                sweep.fromValue = -w / 2
                sweep.toValue = size.width + w / 2
                sweep.duration = 0.9
                sweep.repeatCount = .infinity
                progressBar.add(sweep, forKey: "sweep")
            } else {
                progressBar.removeAllAnimations()
            }
        }
    }

    // MARK: Centred message

    /// Centred hint or error (empty folder, nothing open, cannot decode). nil hides it.
    func setMessage(_ text: String?) {
        guard text != messageText else { return }
        messageText = text
        transaction {
            message.box.isHidden = text == nil
            if let text {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineSpacing = 3
                message.text.alignmentMode = .center
                message.set(NSAttributedString(string: text, attributes: [
                    .font: Self.messageFont, .foregroundColor: NSColor(white: 1, alpha: 0.72), .paragraphStyle: paragraph,
                ]), maxWidth: min(size.width - 40, 520))
                layoutMessage()
            }
        }
    }

    // MARK: Help

    func setHelp(_ sections: [(title: String, lines: [(keys: String, title: String)])]?) {
        helpSections = sections
        if sections == nil {
            transaction { help.isHidden = true }
        } else {
            renderHelp()
        }
    }

    private func renderHelp() {
        guard let sections = helpSections else { return }
        let keyFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        let titleFont = NSFont.systemFont(ofSize: 12, weight: .regular)
        let headFont = NSFont.systemFont(ofSize: 12.5, weight: .bold)
        let lineHeight: CGFloat = 17
        let available = max(size.height - 80, 200)
        let maxLines = max(Int(available / lineHeight), 8)
        // Greedy column fill; sections are not split unless one is taller than a column.
        var columns: [[(String, Bool, String)]] = [[]]
        for section in sections {
            let needed = section.lines.count + 2
            if !columns[columns.count - 1].isEmpty, columns[columns.count - 1].count + needed > maxLines { columns.append([]) }
            columns[columns.count - 1].append((section.title, true, ""))
            for line in section.lines {
                if columns[columns.count - 1].count >= maxLines { columns.append([]) }
                columns[columns.count - 1].append((line.keys, false, line.title))
            }
            columns[columns.count - 1].append(("", false, ""))
        }
        let keyWidth = min(sections.flatMap { $0.lines.map(\.keys.count) }.max() ?? 8, KeyLabels.helpKeyWidth)
        transaction {
            for column in helpColumns { column.removeFromSuperlayer() }
            helpColumns.removeAll()
            var x: CGFloat = 20
            var height: CGFloat = 0
            for column in columns where !column.isEmpty {
                let text = NSMutableAttributedString()
                for (keys, isHead, title) in column {
                    if isHead {
                        text.append(NSAttributedString(string: keys + "\n", attributes: [.font: headFont, .foregroundColor: NSColor.white]))
                    } else if keys.isEmpty && title.isEmpty {
                        text.append(NSAttributedString(string: "\n", attributes: [.font: titleFont]))
                    } else {
                        let padded = keys.count > keyWidth ? String(keys.prefix(keyWidth - 1)) + "…" : keys.padding(toLength: keyWidth, withPad: " ", startingAt: 0)
                        text.append(NSAttributedString(string: padded + "  ", attributes: [
                            .font: keyFont, .foregroundColor: NSColor(calibratedRed: 1, green: 0.84, blue: 0.45, alpha: 1),
                        ]))
                        text.append(NSAttributedString(string: title + "\n", attributes: [.font: titleFont, .foregroundColor: NSColor.white]))
                    }
                }
                let rect = text.boundingRect(with: CGSize(width: 520, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
                let layer = CATextLayer()
                layer.actions = noActions
                layer.contentsScale = scale
                layer.isWrapped = false
                layer.string = text
                layer.frame = CGRect(x: x, y: 18, width: ceil(rect.width) + 4, height: ceil(rect.height) + 2)
                help.addSublayer(layer)
                helpColumns.append(layer)
                x += ceil(rect.width) + 28
                height = max(height, ceil(rect.height) + 2)
            }
            let width = min(x - 8, size.width - 20)
            let h = min(height + 36, size.height - 20)
            help.frame = CGRect(x: ((size.width - width) / 2).rounded(), y: ((size.height - h) / 2).rounded(), width: width, height: h)
            help.isHidden = false
        }
    }

    // MARK: Helpers

    private func transaction(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
