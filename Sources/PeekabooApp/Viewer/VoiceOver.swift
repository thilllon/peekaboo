import Accessibility
import AppKit
import PeekabooCore

/// Speaks for the viewer while VoiceOver runs (#128): the photo on screen once stepping pauses, and the toasts. The
/// controller makes it when VoiceOver is turned on and drops it when it is turned off, so that a step costs one check
/// meanwhile. What VoiceOver reads when the user asks for it needs none of this: `ViewerView` works that out then.
/// Main-thread only.
final class VoiceOver {
    /// What is on screen: another photo, message or mode is worth saying.
    struct Scene {
        /// The photo on screen, and the message in the middle: why it cannot be shown, or what an empty view says.
        var photo: URL?, message: String?
        /// Compare mode's panes (0: off), and whether the help is open: with them the view's elements change.
        var panes = 0, help = false
        /// What the photo's words lack yet.
        var awaits: Awaited = []
        /// Counts the steps from photo to photo.
        var step: UInt64 = 0
        /// The cells of the thumbnail grid in view, if it is in front (#115): the elements of its page.
        var cells: GridWindowController.Cells?

        func shows(as other: Scene) -> Bool {
            photo == other.photo && message == other.message && panes == other.panes && help == other.help
        }
    }

    /// What of a photo is read or listed later than a pause may come: how many photos there are, its marks.
    struct Awaited: OptionSet {
        let rawValue: Int
        static let count = Awaited(rawValue: 1), marks = Awaited(rawValue: 2)
    }

    /// `focusMoved`: the photo with the border in the thumbnail grid is another one, which is the focus of its page: VoiceOver's
    /// cursor follows it there, so that a press or a menu is for the photo that is said.
    enum Event: Equatable { case announcement(String), layoutChanged, focusMoved }

    /// How long stepping, and toasts, must pause before anything is said: longer than a held key takes to repeat, so that
    /// a skim says the photo it ends on, and a toast shown at every repeat (`Last image`) is said once (tests on a busy
    /// machine wait longer).
    var quietTime: TimeInterval = 0.25

    /// The scene on screen now (nil: nobody sees it, the window is closed), its photo in words, and the milliseconds
    /// since the last step, or since the grid was scrolled.
    private let scene: () -> Scene?, photo: () -> String, sinceStep: () -> Double
    private let post: (Event) -> Void
    /// The scene as it was said last.
    private var said: Scene?
    /// What was said of its photo while something of it was still to come, which is said then (nil: nothing is; no words:
    /// it is said whatever comes).
    private var unfinished: (words: String?, awaits: Awaited)?
    /// The toast to say: when it showed and for how long, and the step it led to, if it did (nil: its turn is not over).
    private var toast: (text: String, time: UInt64, seconds: TimeInterval, step: UInt64?)?
    /// How many photos are selected in the thumbnail grid, to say.
    private var selection: String?
    private var checkScheduled = false

    /// The scene on screen counts as said: VoiceOver reads the window itself when it is turned on.
    init(scene: @escaping () -> Scene?, photo: @escaping () -> String, sinceStep: @escaping () -> Double,
         post: @escaping (Event) -> Void) {
        (self.scene, self.photo, self.sinceStep, self.post) = (scene, photo, sinceStep, post)
        said = scene()
        if let awaits = said?.awaits, !awaits.isEmpty { unfinished = (photo(), awaits) }
    }

    /// The scene may have changed: said once it rests.
    func sceneMayHaveChanged() {
        guard !checkScheduled else { return }
        checkScheduled = true
        schedule(after: quietTime)
    }

    /// A toast showed `text` (in words) for `seconds`: said once things pause, before a photo it led to. The last of
    /// several counts, as on screen.
    func toastShown(_ text: String, seconds: TimeInterval) {
        toast = (text, Trace.now(), seconds, nil)
        // A key that marks the photo and goes on does both in one turn, in either order.
        DispatchQueue.main.async { [weak self] in self?.toast?.step = self?.scene()?.step }
        sceneMayHaveChanged()
    }

    /// `text` says how many photos are selected in the thumbnail grid by now (#115): said after a toast, before the photo.
    func selectionChanged(_ text: String) {
        selection = text
        sceneMayHaveChanged()
    }

    /// The marks of the photo on screen changed in a way the toast does not tell (an undo): it is said once they are read.
    func marksChanged() {
        unfinished = (nil, .marks)
        sceneMayHaveChanged()
    }

    private func schedule(after seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.check() }
    }

    /// Say what is new in one announcement, unless a step or a toast came within `quietTime`: then a little later.
    private func check() {
        let quietMs = quietTime * 1000
        let since = min(sinceStep(), toast.map { Trace.ms(since: $0.time) } ?? .infinity)
        if since < quietMs { return schedule(after: (quietMs - since) / 1000 + 0.005) }
        checkScheduled = false
        let toast = toast, selection = selection
        self.toast = nil
        self.selection = nil
        guard let scene = scene() else { return }
        var parts: [String] = []
        if let toast {
            if toast.step == scene.step {
                parts.append(toast.text)
            } else if Trace.ms(since: toast.time) < toast.seconds * 1000 {
                // Steps came after it: not to be taken for the photo they ended on. (Gone from the screen, it is dropped.)
                parts.append("Earlier: \(toast.text)")
            }
        }
        if let selection { parts.append(selection) }
        let before = said, isNew = before.map { !scene.shows(as: $0) } ?? true
        said = scene
        if scene.panes != before?.panes || scene.help != before?.help || scene.cells != before?.cells { post(.layoutChanged) }
        // (Before its words, which are said in full whatever VoiceOver begins to say of what has the focus.)
        if scene.cells != nil, scene.photo != before?.photo { post(.focusMoved) }
        if scene.help, before?.help != true {
            parts.append("Keyboard shortcuts")
        } else if isNew || unfinished.map({ !$0.awaits.isSubset(of: scene.awaits) }) == true {
            let words = photo()
            if isNew || words != unfinished?.words { parts.append(words) }
            unfinished = scene.awaits.isEmpty ? nil : (words, scene.awaits)
        }
        if !parts.isEmpty { post(.announcement(parts.joined(separator: ". "))) }
    }

    /// Tell VoiceOver about `view`. An announcement cuts short the one before, of a photo left meanwhile.
    static func post(_ event: Event, of view: NSView) {
        switch event {
        case .layoutChanged:
            NSAccessibility.post(element: view, notification: .layoutChanged)
        case .focusMoved:
            guard let photo = view.accessibilityFocusedUIElement as? GridElement else { return }  // (out of view it has none)
            NSAccessibility.post(element: photo, notification: .focusedUIElementChanged)
        case .announcement(let text):
            guard let window = view.window else { return }
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// `text` of the HUD as it is said, its signs in words: `★★★ · ⌘Z` is `3 stars, Command Z`. `star`: the sign of the
    /// ratings (`[rating] star`). `counts`: a `3/40` in it is a count, `3 of 40`; elsewhere it may be a shutter speed or a
    /// folder's name.
    static func words(_ text: String, star: String, counts: Bool = false) -> String {
        var words = text.components(separatedBy: " ").map { word in
            guard (1...5).contains(word.count), let sign = word.first, String(sign) == star || sign == "★",
                  word.allSatisfy({ $0 == sign }) else { return word }
            return word.count == 1 ? "1 star" : "\(word.count) stars"
        }.joined(separator: " ")
        for (sign, word) in signs { words = words.replacingOccurrences(of: sign, with: word) }
        for (sign, patterns) in counters where words.contains(sign) {
            for (pattern, word) in patterns {
                words = words.replacingOccurrences(of: pattern, with: word, options: .regularExpression)
            }
        }
        if counts { words = words.replacingOccurrences(of: "(\\d)/(\\d)", with: "$1 of $2", options: .regularExpression) }
        return words
    }

    private static let signs = [
        ("  ·  ", ", "), (" · ", ", "), ("\n", ", "), ("⚑ ", ""), ("✗ Reject", "Reject"), ("● ", "label "),
        ("⌃", "Control "), ("⌥", "Option "), ("⇧", "Shift "), ("⌘", "Command "),
        ("←", "Left Arrow"), ("→", "Right Arrow"), ("↑", "Up Arrow"), ("↓", "Down Arrow"),
        ("↩", "Return"), ("⌤", "Enter"), ("⇥", "Tab"), ("⌫", "Delete"), ("⌦", "Forward Delete"),
    ]
    /// By a sign they all have: `★3+ 12` (the cull counter) and `★3+` (the filter); `✗ 12`; the two toasts with a count.
    private static let counters: [(sign: String, patterns: [(String, String)])] = [
        ("★", [("★(\\d)\\+ 1(?=,|$)", "1 photo with ★$1+"), ("★(\\d)\\+ (\\d+)(?=,|$)", "$2 photos with ★$1+"),
               ("★1\\+", "1 star or more"), ("★(\\d)\\+", "$1 stars or more")]),
        ("✗", [("✗ 1(?!\\d)", "1 reject"), ("✗ (\\d+)", "$1 rejects")]),
        ("/", [("^(Resumed at|Paused, frame) (\\d+)/(\\d+)", "$1 $2 of $3")]),
    ]

    /// The keys of a line of the help as they are said, `keys` as it shows them: `,  ⌘-` is `Comma or Command Minus`.
    static func keys(_ keys: String) -> String {
        keys.components(separatedBy: "  ").map { chords in
            words(chords.components(separatedBy: " ").map { chord in
                // The key comes last; one that is a punctuation mark may not be spoken at all.
                guard let mark = chord.last, let name = marks[mark] else { return chord }
                let before = String(chord.dropLast())
                return before + (before.last?.isLetter == true ? " " : "") + name  // `Num.`
            }.joined(separator: " "), star: "★")
        }.joined(separator: " or ")
    }

    private static let marks: [Character: String] = [
        ".": "Period", ",": "Comma", "'": "Apostrophe", "`": "Grave Accent", "-": "Minus", "=": "Equals", "+": "Plus",
        "/": "Slash", "\\": "Backslash", "[": "Left Bracket", "]": "Right Bracket", ";": "Semicolon", "*": "Asterisk",
    ]
}

/// A photo as VoiceOver reads it: `IMG_0042.JPG`, then `42 of 5,000, 3 stars, Pick`.
struct PhotoInWords: Equatable {
    var name: String
    var state = ""
    /// Compare mode: it is the selected one.
    var isSelected = false
    /// Where it is in the view.
    var frame = CGRect.zero

    var sentence: String { state.isEmpty ? name : "\(name), \(state)" }
}

/// What VoiceOver finds in the viewer: the photo, or each of compare mode's, and the lines of the help while it is open.
/// Nothing here is kept up to date: the delegate works it out when VoiceOver asks.
extension ViewerView: AXCustomContentProvider {
    /// An element inside the view.
    enum Part: Equatable {
        case pane(Int)
        /// A line of the help: which one, and what it says.
        case line(Int, String)
    }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? {
        delegate?.viewerParts(self).isEmpty == false ? .group : .image
    }

    override func accessibilityLabel() -> String? { delegate?.viewer(self, photoIn: nil).name }
    override func accessibilityValue() -> Any? { delegate?.viewer(self, photoIn: nil).state }

    /// The same elements as long as the parts are the same: VoiceOver's cursor stays on one.
    override func accessibilityChildren() -> [Any]? {
        let parts = delegate?.viewerParts(self) ?? []
        if parts != elements.map(\.part) { elements = parts.map { ViewerElement($0, in: self) } }
        return elements
    }

    /// VoiceOver's More Content: what the info line and full mode's details say, whatever the HUD shows.
    var accessibilityCustomContent: [AXCustomContent]! {
        get { (delegate?.viewerDetails(self) ?? []).map { AXCustomContent(label: $0.label, value: $0.value) } }
        set {}
    }
}

/// One `ViewerView.Part`: a pane of compare mode, an image as the view is with one photo, or a line of the help.
final class ViewerElement: NSAccessibilityElement {
    let part: ViewerView.Part
    private weak var view: ViewerView?

    init(_ part: ViewerView.Part, in view: ViewerView) {
        self.part = part
        self.view = view
        super.init()
        setAccessibilityParent(view)
    }

    private var photo: PhotoInWords? {
        guard case .pane(let pane) = part, let view else { return nil }
        return view.delegate?.viewer(view, photoIn: pane)
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        if case .line = part { return .staticText }
        return .image
    }

    override func accessibilityLabel() -> String? { photo?.name }

    override func accessibilityValue() -> Any? {
        if case .line(_, let text) = part { return text }
        return photo.map { $0.isSelected ? "selected, \($0.state)" : $0.state }
    }

    override func isAccessibilitySelected() -> Bool { photo?.isSelected ?? false }

    override func accessibilityFrame() -> NSRect {
        guard let view, let delegate = view.delegate else { return .zero }
        let frame: CGRect
        switch part {
        case .pane(let pane): frame = delegate.viewer(view, photoIn: pane).frame
        case .line(let line, _): frame = delegate.viewer(view, frameOfHelpLine: line)
        }
        return NSAccessibility.screenRect(fromView: view, rect: frame)
    }
}
