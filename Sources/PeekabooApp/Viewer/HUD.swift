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

/// Removes implicit animations from a layer (what is shown changes in one frame, never fades in).
let noActions: [String: CAAction] = [
    "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull(),
    "opacity": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "backgroundColor": NSNull(),
    "sublayers": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(), "contentsScale": NSNull(),
]

/// Changes layers in one commit, without implicit animations.
private func transaction(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

/// A rounded, translucent black box holding one `CATextLayer`: the badge, the toast and the message (and, in the tests,
/// the reference the info overlay's boxes are compared with: they were such boxes).
class TextBox {
    let box = CALayer()
    let text = CATextLayer()
    /// At 12 points (`HUDStyle`).
    private let cornerRadius: CGFloat
    private let padding: CGSize

    init(cornerRadius: CGFloat = HUDBox.cornerRadius, alpha: CGFloat = 0.55, padding: CGSize = HUDBox.padding) {
        self.cornerRadius = cornerRadius
        self.padding = padding
        box.backgroundColor = CGColor(gray: 0, alpha: alpha)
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

    /// Set the text and size the box to fit, measured as the info overlay's boxes are (`HUDBox.textSize`): at most
    /// `maxWidth` wide, where it wraps (`wraps`: false for one line), and `maxHeight` tall, with smaller text than
    /// `style`'s where it would not fit.
    func set(style: HUDStyle = HUDStyle(), maxWidth: CGFloat, maxHeight: CGFloat = .infinity, wraps: Bool = true,
             _ string: (HUDStyle) -> NSAttributedString) {
        let padding = style.padding(padding)
        let (size, singleLine, text) = HUDBox.textSize(string(style), maxWidth: maxWidth, paddingWidth: padding.width)
        if size.height + 2 * padding.height > maxHeight || !wraps && !singleLine, let smaller = style.smaller {
            return set(style: smaller, maxWidth: maxWidth, maxHeight: maxHeight, wraps: wraps, string)
        }
        self.text.isWrapped = !singleLine
        self.text.string = text
        self.text.frame = CGRect(x: padding.width, y: padding.height, width: size.width, height: size.height)
        box.bounds = CGRect(x: 0, y: 0, width: size.width + 2 * padding.width, height: size.height + 2 * padding.height)
        box.cornerRadius = style.scaled(cornerRadius)
    }

    func setScale(_ scale: CGFloat) {
        box.contentsScale = scale
        text.contentsScale = scale
    }
}

/// A text that says what was just done, below the title bar, and fades after a while: the viewer's, or the thumbnail grid's
/// while that is in front (#115).
final class Toast: TextBox {
    private var string = "", fades = Date.distantPast
    private var size = CGSize.zero, y: CGFloat = 0, style = HUDStyle()
    /// Counts the texts shown: a fade belongs to one of them.
    private var generation = 0

    init() { super.init(cornerRadius: 8, alpha: 0.7) }

    /// Below `top`, the title bar's height, in a view of `size`, and clear of the info line's row.
    func layout(in size: CGSize, top: CGFloat, style: HUDStyle) {
        self.size = size
        self.style = style
        y = max(top, 0) + 40
        if !box.isHidden { layout() }
    }

    private func layout() {
        set(style: style, maxWidth: size.width - 40, maxHeight: size.height - y - HUD.lineRow(style)) { style in
            NSAttributedString(string: string, attributes: [
                .font: NSFont.systemFont(ofSize: style.scaled(13), weight: .semibold), .foregroundColor: NSColor.white,
            ])
        }
        box.frame.origin = CGPoint(x: ((size.width - box.bounds.width) / 2).rounded(), y: y)
    }

    func show(_ text: String, seconds: TimeInterval) {
        string = text
        fades = Date(timeIntervalSinceNow: seconds)
        generation += 1
        let generation = generation
        transaction {
            box.removeAllAnimations()
            box.opacity = 1
            box.isHidden = false
            layout()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == generation else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.18
            transaction {
                self.box.opacity = 0
                self.box.add(fade, forKey: "fade")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.generation == generation else { return }
                transaction { self.box.isHidden = true }
            }
        }
    }

    /// How long it still shows; 0 when it does not.
    var secondsLeft: TimeInterval { max(0, fades.timeIntervalSinceNow) }

    /// Shows nothing any more; returns what it said and for how much longer it would have, nil if nothing.
    func takeAway() -> (text: String, seconds: TimeInterval)? {
        let left = secondsLeft
        fades = .distantPast
        generation += 1
        transaction { box.isHidden = true }
        return left > 0 ? (string, left) : nil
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
    private let toast = Toast()
    /// The box toasts go to instead of the viewer's own (nil: none): the thumbnail grid's while it is in front (#115).
    var toastElsewhere: (() -> Toast?)?
    private let message = TextBox(cornerRadius: 10, alpha: 0.0, padding: CGSize(width: 16, height: 10))
    private let help = CALayer()
    private var helpColumns: [CATextLayer] = []
    /// The open help's lines as measured, and the panel they are laid out in.
    private var helpText: HelpText?
    private var helpPanel: HelpPanel?
    /// Panels laid out so far (tests).
    private(set) var helpLayouts = 0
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
    /// Told every toast but a batch's progress while VoiceOver runs (#128); nil: nobody listens.
    var onToast: ((_ text: String, _ seconds: TimeInterval) -> Void)?
    private(set) var messageText: String?
    private(set) var helpSections: HelpSections?
    typealias HelpSections = [(title: String, lines: [(keys: String, title: String)])]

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

    init(parent: CALayer, device: MTLDevice = RenderContext.shared.device) {
        self.device = device
        root.actions = noActions
        root.isGeometryFlipped = false
        parent.addSublayer(root)
        for layer in [badge.box, toast.box, message.box, help, progress] { root.addSublayer(layer) }
        help.backgroundColor = CGColor(gray: 0, alpha: 0.78)
        help.actions = noActions
        help.isHidden = true
        progress.actions = noActions
        progress.isHidden = true
        progress.masksToBounds = true
        progressBar.backgroundColor = CGColor(gray: 1, alpha: 0.75)
        progressBar.actions = noActions
        progress.addSublayer(progressBar)
        message.text.alignmentMode = .center
    }

    // MARK: Geometry

    /// The text's size (`[hud] font_size`): a change lays out and draws everything shown again.
    var style = HUDStyle() {
        didSet {
            guard style != oldValue else { return }
            transaction {
                layoutMessage()
                layoutToast()
            }
            refreshInfo(relayout: true)
            if helpSections != nil { renderHelp() }
        }
    }

    /// The size of a compare pane while there are some (#104): the info line and the details, which the selected pane
    /// draws, keep to it instead of the view's.
    var paneSize: CGSize? { didSet { if paneSize != oldValue { refreshInfo(relayout: true) } } }

    func layout(size: CGSize, topInset: CGFloat, scale: CGFloat) {
        let scaleChanged = scale != self.scale
        let widthChanged = abs(size.width - self.size.width) >= 1
        let heightChanged = size.height != self.size.height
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
        if widthChanged || scaleChanged { refreshInfo(relayout: true) } else if heightChanged { refreshInfo() }
        if helpSections != nil { renderHelp() }
    }

    private static let margin: CGFloat = 12
    /// Between the info line and the details above it.
    private static let detailsGap: CGFloat = 6
    /// Between the info line and the badge.
    private static let badgeGap: CGFloat = 8
    /// The row at the bottom of the view, or of a compare pane, that is the info line's, where something keeps clear of it
    /// (points): the margin, and a little more than its box takes.
    static func lineRow(_ style: HUDStyle) -> CGFloat { margin + style.whole(28) }
    /// What the info overlay is laid out in: the view, or a compare pane.
    private var infoSize: CGSize { paneSize ?? size }

    /// The badge at the other end of the info line's row.
    private func layoutBadge() {
        let badgeSize = badge.box.bounds.size
        badge.box.frame.origin = CGPoint(x: size.width - Self.margin - badgeSize.width,
                                         y: size.height - Self.margin - badgeSize.height)
    }

    /// The message in the middle, clear of the info line's row.
    private func layoutMessage() {
        guard let messageText else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        message.set(style: style, maxWidth: min(size.width - 40, style.scaled(520)),
                    maxHeight: size.height - 2 * Self.lineRow(style)) { style in
            paragraph.lineSpacing = style.scaled(3)
            return NSAttributedString(string: messageText, attributes: [
                .font: NSFont.systemFont(ofSize: style.scaled(15), weight: .medium),
                .foregroundColor: NSColor(white: 1, alpha: 0.72), .paragraphStyle: paragraph,
            ])
        }
        let s = message.box.bounds.size
        message.box.frame.origin = CGPoint(x: ((size.width - s.width) / 2).rounded(), y: ((size.height - s.height) / 2).rounded())
    }

    private func layoutToast() { toast.layout(in: size, top: topInset, style: style) }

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

    /// `relayout`: the width, the scale or the text's size changed, so the badge is measured again even if it did not
    /// change. `interim`: see `setContent(_:frameFollows:interim:)`.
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

    /// The boxes `content` shows at the current layout (nil: none). `underMessage`: with the message now in the middle, if
    /// there is one.
    private func keys(for content: HUDContent, showBadge: Bool,
                      underMessage: Bool = true) -> (line: HUDBoxKey?, details: HUDBoxKey?) {
        guard scale > 0, !hidesAll, mode != .off, !content.line.isEmpty else { return (nil, nil) }
        let width = infoSize.width - 2 * Self.margin
        let badgeRoom = showBadge ? badge.box.bounds.width + Self.badgeGap : 0
        let line = HUDBoxKey(text: .line(content.line), maxWidth: width - badgeRoom, scale: scale, style: style)
        guard mode == .full, !content.details.isEmpty else { return (line, nil) }
        // Between the title bar, or the message in the middle, and the line.
        let top = messageText == nil || !underMessage ? max(topInset, 0) + Self.margin
            : (size.height + message.box.bounds.height) / 2 + Self.detailsGap
        let height = infoSize.height - top - Self.detailsGap - Self.lineRow(style)
        // None in a window without room for a row each at the smallest text (8 points).
        guard height >= CGFloat(content.details.count + 1) * 8 else { return (line, nil) }
        return (line, HUDBoxKey(text: .details(content.details), maxWidth: min(width, style.scaled(560)), maxHeight: height,
                                scale: scale, style: style))
    }

    /// Draw ahead the boxes of `contents` that are not drawn (the neighbours' lines: a navigation to one only swaps its
    /// line in). `pin`: these are all the neighbours' lines now; their boxes are kept until the next pinning call. They
    /// are drawn for a view without the message now in the middle, which is the photo's on screen and goes with it (a
    /// neighbour that cannot be opened has one too, and so few details that they fit under it as they are).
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
            let keys = keys(for: next, showBadge: next.badge != nil, underMessage: false)
            want(keys.line)
            want(keys.details)
        }
        if pin { pinned = slots }
    }

    /// Where the box of `key` is kept: one per text, scale and text size, whatever the room.
    private static func slot(_ key: HUDBoxKey) -> HUDBoxKey {
        HUDBoxKey(text: key.text, maxWidth: 0, scale: key.scale, style: key.style)
    }

    /// The box drawn for `key`: one of its text, scale and text size whose room it fits (the same box in any it fits in).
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
    /// scale before a change show scaled until the ones drawn for the new scale land (a frame or two later); those of the
    /// text size before a change as they are.
    private func publishOverlay() {
        var boxes: [Renderer.OverlayBox] = []
        if let line = shown.line {
            let y = size.height - Self.margin - line.size.height
            boxes.append(line.overlay(at: CGPoint(x: Self.margin, y: y), scale: scale))
            if let details = shown.details {
                boxes.append(details.overlay(at: CGPoint(x: Self.margin, y: y - Self.detailsGap - details.size.height), scale: scale))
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
        return (lineFrame, shown.details.map {
            CGRect(origin: CGPoint(x: Self.margin, y: y - Self.detailsGap - $0.size.height), size: $0.size)
        })
    }

    /// The badge shows `text` now: in the box shown if it holds nothing measured yet, else in the spare box (drawn
    /// there unless it holds `text` already), which swaps places with the box shown.
    private func setBadge(_ text: String) {
        defer { laidOutBadge = text }
        guard let shownText = laidOutBadge else { return draw(text, in: badge) }
        let shown = badge
        let spare = spareBadge ?? makeSpareBadge()
        if spareBadgeText != text { draw(text, in: spare) }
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

    /// `text` in badge box `box`: one line, in half the info line's row at most (that of a compare pane too, whose line may
    /// be in the corner the badge is in), so that both always fit.
    private func draw(_ text: String, in box: TextBox) {
        box.set(style: style, maxWidth: ((infoSize.width - 2 * Self.margin - Self.badgeGap) / 2).rounded(.down), wraps: false) {
            NSAttributedString(string: text, attributes: [.font: $0.lineFont, .foregroundColor: Self.badgeColor])
        }
    }

    // MARK: Toast

    /// The toast `showToast` returned `generation` for is still the one shown: no other toast replaced it.
    func isShowingToast(_ generation: Int) -> Bool { toastGeneration == generation }

    /// Show `text` for `seconds` (1.2 confirms an action) at the same spot (replaces the previous toast). `isProgress`:
    /// how far a batch is, which VoiceOver leaves out. Returns the toast's generation.
    @discardableResult
    func showToast(_ text: String, seconds: TimeInterval = 1.2, isProgress: Bool = false) -> Int {
        Trace.log("toast: \(text)")
        if !isProgress { onToast?(text, seconds) }
        toastGeneration += 1
        toastText = text
        (toastElsewhere?() ?? toast).show(text, seconds: seconds)
        return toastGeneration
    }

    /// Something came of what the toast shown says: it goes on with `text`. `alone`: what is said when there is none.
    @discardableResult
    func addToToast(_ text: String, alone: String) -> Int {
        let left = (toastElsewhere?() ?? toast).secondsLeft
        return showToast(left > 0 && !toastText.isEmpty ? "\(toastText) · \(text)" : alone, seconds: max(left, 2.5))
    }

    /// The window of `other` closes: what it says is said here for as long as was left.
    func takeOver(_ other: Toast) {
        if let left = other.takeAway() { toast.show(left.text, seconds: left.seconds) }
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
            layoutMessage()
        }
        refreshInfo()  // the details keep clear of it
    }

    // MARK: Help

    /// Show `sections` over the view (nil: close the help). The same ones again change nothing.
    func setHelp(_ sections: HelpSections?) {
        if let sections, let shown = helpSections, sections.elementsEqual(shown, by: {
            $0.title == $1.title && $0.lines.elementsEqual($1.lines, by: ==)
        }) { return }
        helpSections = sections
        helpText = sections.map(HelpText.init)
        helpPanel = nil
        if sections == nil { transaction { help.isHidden = true } } else { renderHelp() }
    }

    /// The help in the middle of the view, at the text's size if every column fits the view, else at the largest that
    /// does, its keys' columns no wider than their keys. The size is found from the lines' widths, measured once: only
    /// that one is laid out (seldom the next one too), and a resize that leaves the columns as they are only moves the panel.
    private func renderHelp() {
        guard let text = helpText else { return }
        let room = CGSize(width: size.width - 20, height: size.height - 20)
        var style = style, tight = false
        func fits(_ panel: HelpPanel) -> Bool { panel.size.width <= room.width && panel.size.height <= room.height }
        /// The panel at that size, if it fits, or if nothing does.
        func panel(isLast: Bool) -> HelpPanel? {
            let columns = text.columns(style: style, height: room.height, tight: tight)
            guard isLast || text.width(of: columns, style: style, tight: tight) <= room.width else { return nil }
            if let helpPanel, helpPanel.isOf(columns, style: style, tight: tight), isLast || fits(helpPanel) { return helpPanel }
            helpLayouts += 1
            let panel = HelpPanel(columns, of: text, style: style, tight: tight)
            return isLast || fits(panel) ? panel : nil
        }
        var fitting = panel(isLast: false)
        while fitting == nil {
            if tight { style = style.smaller ?? style }
            tight = true
            fitting = panel(isLast: style.smaller == nil)
        }
        guard let panel = fitting else { return }
        transaction {
            if panel !== helpPanel {
                for column in helpColumns { column.removeFromSuperlayer() }
                helpColumns = panel.columns.map { text, frame in
                    let layer = CATextLayer()
                    layer.actions = noActions
                    layer.contentsScale = scale
                    layer.isWrapped = false
                    layer.string = text
                    layer.frame = frame
                    help.addSublayer(layer)
                    return layer
                }
                help.cornerRadius = style.scaled(12)
                helpPanel = panel
            }
            let width = min(panel.size.width, room.width), height = min(panel.size.height, room.height)
            help.frame = CGRect(x: ((size.width - width) / 2).rounded(), y: ((size.height - height) / 2).rounded(),
                                width: width, height: height)
            help.isHidden = false
        }
    }

    /// Where line `index` of the open help is in the view (each section's title, then its lines); nowhere, when it is outside
    /// the panel, which a very small window cuts.
    func helpLineFrame(_ index: Int) -> CGRect {
        guard let lines = helpPanel?.lines, lines.indices.contains(index) else { return .zero }
        let shown = lines[index].offsetBy(dx: help.frame.minX, dy: help.frame.minY).intersection(help.frame)
        return shown.isNull ? .zero : shown
    }

    /// The help's lines, with the widths a layout is chosen by.
    private struct HelpText {
        struct Line {
            var keys = "", title = ""
            var kind = Kind.line
            /// Characters of `keys`; the title's width at 12 points.
            var keyCount = 0, titleWidth: CGFloat = 0
            enum Kind { case head, line, blank }
        }

        private let sections: [[Line]]
        /// The width of a character of the keys at 12 points.
        private let character: CGFloat
        /// Characters the longest keys of all take.
        private let widest: Int
        /// The widest title: how much wider or narrower than its size says text is set, at each size.
        private let sample: Line

        init(_ sections: HelpSections) {
            let design = HUDStyle(fontSize: 12), font = design.helpTitleFont
            self.sections = sections.map { section in
                [Line(title: section.title, kind: .head)] + section.lines.map {
                    Line(keys: $0.keys, title: $0.title, keyCount: $0.keys.count, titleWidth: Self.width($0.title, font))
                }
            }
            character = Self.width("0", design.helpKeyFont)
            widest = Self.keyWidth(self.sections.joined())
            sample = self.sections.joined().max { $0.titleWidth < $1.titleWidth } ?? Line()
        }

        private static func width(_ text: String, _ font: NSFont) -> CGFloat {
            HUDBox.lineSize(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))).width
        }

        private static func keyWidth(_ lines: some Sequence<Line>) -> Int {
            min(lines.map(\.keyCount).max() ?? 8, KeyLabels.helpKeyWidth)
        }

        /// Characters the keys of `column` are set in. `tight`: as many as its own longest take, not the longest of all.
        func keyWidth(of column: [Line], tight: Bool) -> Int { tight ? Self.keyWidth(column) : widest }

        /// The lines in columns of a panel at most `room` points tall. Greedy; sections are not split unless one is taller
        /// than a column. `tight`: a column has as many lines as really fit.
        func columns(style: HUDStyle, height room: CGFloat, tight: Bool) -> [[Line]] {
            // Points of a section's title and of a line, and of a column of them; else lines.
            var head: CGFloat = 1, line: CGFloat = 1, limit = max(room - style.scaled(60), style.scaled(200)) / style.scaled(17)
            if tight {
                head = HelpPanel.lineHeight([style.helpHeadFont])
                line = HelpPanel.lineHeight([style.helpKeyFont, style.helpTitleFont])
                limit = room - style.whole(36) - 4
            }
            limit = max(limit, 8 * line)
            var columns: [[Line]] = [[]], height: CGFloat = 0
            func begin() {
                columns.append([])
                height = 0
            }
            for section in sections {
                let needed = head + CGFloat(section.count - 1) * line + (tight ? 0 : line)  // the blank line after it
                if height > 0, height + needed > limit { begin() }
                for text in section {
                    if height + line > limit { begin() }
                    columns[columns.count - 1].append(text)
                    height += text.kind == .head ? head : line
                }
                columns[columns.count - 1].append(Line(kind: .blank))
                height += line
            }
            return columns.filter { !$0.isEmpty }
        }

        /// About the width of a panel of `columns`.
        func width(of columns: [[Line]], style: HUDStyle, tight: Bool) -> CGFloat {
            let title = Self.width(sample.title, style.helpTitleFont) / max(sample.titleWidth, 1)
            return columns.reduce(style.whole(20) - style.whole(8)) { width, column in
                let keys = CGFloat(keyWidth(of: column, tight: tight) + 2) * character
                return width + ceil(style.scaled(keys) + title * (column.map(\.titleWidth).max() ?? 0)) + style.whole(28)
            }
        }
    }

    /// The help's columns laid out in a panel.
    private final class HelpPanel {
        /// Each column's text and its place in the panel.
        private(set) var columns: [(text: NSAttributedString, frame: CGRect)] = []
        private(set) var size = CGSize.zero
        /// Each line's place in the panel, but the blank ones'.
        private(set) var lines: [CGRect] = []
        private let style: HUDStyle, tight: Bool, counts: [Int]

        /// It is the panel of these columns of the same text.
        func isOf(_ columns: [[HelpText.Line]], style: HUDStyle, tight: Bool) -> Bool {
            style == self.style && tight == self.tight && counts == columns.map(\.count)
        }

        init(_ columns: [[HelpText.Line]], of help: HelpText, style: HUDStyle, tight: Bool) {
            (self.style, self.tight, counts) = (style, tight, columns.map(\.count))
            let keyFont = style.helpKeyFont, titleFont = style.helpTitleFont, headFont = style.helpHeadFont
            // TextKit's lines are whole points apart: the room the columns were designed with.
            let designed: (NSFont) -> CGFloat = tight ? { _ in 0 } : NSLayoutManager().defaultLineHeight(for:)
            let headRoom = designed(headFont), titleRoom = designed(titleFont), lineRoom = max(designed(keyFont), titleRoom)
            let blankHeight = Self.lineHeight([titleFont])
            let top = style.whole(18)
            var x = style.whole(20)
            var height: CGFloat = 0
            for column in columns {
                let keyWidth = help.keyWidth(of: column, tight: tight)
                let text = NSMutableAttributedString()
                // The text layer sets the lines one below the other, each as tall as its fonts say.
                var width: CGFloat = 0, y: CGFloat = 0, room = titleRoom
                for line in tight && column.last?.kind == .blank ? column.dropLast() : column[...] {
                    let row = NSMutableAttributedString()
                    switch line.kind {
                    case .blank:
                        text.append(NSAttributedString(string: "\n", attributes: [.font: titleFont]))
                        y += blankHeight
                        room += titleRoom
                        continue
                    case .head:
                        row.append(NSAttributedString(string: line.title, attributes: [.font: headFont, .foregroundColor: NSColor.white]))
                        room += headRoom
                    case .line:
                        let keys = line.keyCount > keyWidth ? line.keys.prefix(keyWidth - 1) + "…"
                            : line.keys + String(repeating: " ", count: keyWidth - line.keyCount)
                        row.append(NSAttributedString(string: keys + "  ", attributes: [.font: keyFont, .foregroundColor: badgeColor]))
                        row.append(NSAttributedString(string: line.title, attributes: [.font: titleFont, .foregroundColor: NSColor.white]))
                        room += lineRoom
                    }
                    let (rowWidth, rowHeight) = HUDBox.lineSize(CTLineCreateWithAttributedString(row))
                    lines.append(CGRect(x: x, y: top + y, width: rowWidth, height: rowHeight))
                    width = max(width, rowWidth)
                    y += rowHeight
                    row.mutableString.append("\n")
                    text.append(row)
                }
                let size = CGSize(width: ceil(width) + 4, height: ceil(max(y, room)) + 2)
                self.columns.append((text, CGRect(origin: CGPoint(x: x, y: top), size: size)))
                x += ceil(width) + style.whole(28)
                height = max(height, size.height)
            }
            size = CGSize(width: x - style.whole(8), height: height + style.whole(36))
        }

        /// Points from one line of a text layer in `fonts` to the next.
        static func lineHeight(_ fonts: [NSFont]) -> CGFloat {
            fonts.map(\.ascender).max()! - fonts.map(\.descender).min()! + fonts.map(\.leading).max()!
        }
    }
}
