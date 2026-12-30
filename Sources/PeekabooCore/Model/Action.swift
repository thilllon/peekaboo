import Foundation

/// Everything a key, gesture or menu item can trigger. The keymap maps chords
/// (or chord sequences) to one action or a list of actions; the app executes them.
///
/// Config ids follow `namespace.verb[:arg]` (see `Action(id:)`), e.g. `nav.next`,
/// `nav.jump:+10`, `zoom.set:2`, `file.move:keep`, `meta.rate:3`, `exec:open -R {path}`.
public enum Action: Hashable, Sendable {
    // nav
    case next, previous, first, last
    /// Relative jump, e.g. +10 / -10.
    case jump(Int)
    /// The first image of the next / previous folder of the browsing set: a subfolder of the folder opened (#120), or
    /// another folder opened with it.
    case nextFolder, previousFolder
    /// The first photo of the next / previous burst of the browsing set (#106): photos one camera took close together
    /// (`[cull] burst_gap`).
    case nextBurst, previousBurst
    // zoom
    case zoomFit, zoomFill, zoomActual, zoomIn, zoomOut, zoomToggle, zoomKeep
    /// 100 % around the pointer while its key is held, the zoom and pan before it again once the key is let go (#110).
    /// Run within a list of actions (or `PEEKABOO_ACTIONS`), where no key is held, it shows 100 % and, run again, goes
    /// back; another photo ends it.
    case zoomHold
    /// Absolute magnification (1 = one image pixel per device pixel).
    case zoomSet(Double)
    /// 100 % on the first face of the photo, left to right (or the zoom that fits a face too large for that); again, on
    /// the next face, round to the first (#105, `[view] face_zoom`).
    case zoomFace
    /// 100 % on the AF point the camera focused with, from its maker notes (Canon, Nikon, Sony) or EXIF's subject area
    /// (iPhones) (#117).
    case zoomAFPoint
    // pan
    case pan(Direction), panEdge(Edge), panCenter
    // view
    case fullscreen, fullscreenNative, hud, hudHide, background, help
    case rotateClockwise, rotateCounterClockwise, flipHorizontal, flipVertical
    /// Animations (GIF, APNG, WebP, HEICS, AVIS): play / pause, and pause then step one frame.
    case playPause, frameNext, framePrevious
    /// Toggle the picks-only view: browse only the photos flagged Pick (the folder's order). It is the filter's flag
    /// criterion `picks` (`BrowseFilter`).
    case picksOnly
    /// The filter (#98): turn one of its criteria on or off (`unflagged`, `rejects`, `no_rejects`, `rating:1`…`rating:5`
    /// (that many stars or more), `unrated`, `label:<colour>`), filter by the photo on screen (`same`: its colours, else
    /// its flag; again: every photo) or clear it (`none`). `Action.filters` lists them.
    case filter(String)
    /// Turn the burst view on or off (#106): next, previous, Home, End and the jumps stay within the burst on screen;
    /// `nextBurst` and `previousBurst` go to the others. The browsing set stays as it is.
    case bursts
    /// Open or close the image list at the right edge of the window (every image of the browsing set).
    case imageList
    /// The thumbnail grid (#115), a window of its own with every photo of the browsing set: open it, bring it to the front,
    /// or, when it is in front, the viewer.
    case grid
    /// Show a camera RAW on screen at full resolution from its RAW data, or from the full-size JPEG the camera embedded
    /// in it again (`[decode] embedded_jpeg`, #97): camera sharpening can make focus look better than it is.
    case raw
    /// Show the photo on screen in HDR, or in SDR again (#130): the other range than `[decode] hdr` gives every photo, for this
    /// one until the user leaves it.
    case hdr
    /// Turn the pixel grid (`[view] pixel_grid`: lines between the image's pixels at a zoom of 800 % and beyond, never
    /// at fit or fill) on or off for the session. The config file is not written.
    case pixelGrid
    /// The inspection overlays (#116), each on or off for the session: the histogram of the image on screen, clipped
    /// highlights and shadows, focus peaking, and the exposure boost (`[view] exposure_boost` stops brighter). All are
    /// computed from the displayed image; the file never changes, and the config file is not written.
    case histogram, clipping, focusPeaking, exposureBoost
    /// Compare 2 or 4 photos side by side (#104): the photo on screen and the ones after it, each in a pane, with zoom and
    /// pan locked across the panes. The selected pane is the photo on screen: the arrows move the selection (past the
    /// last pane the panes move on by one), a click selects a pane, and ratings, labels and flags apply to it. Run again
    /// (or Esc), it goes back to one photo; with the other count, to that many panes.
    case compare(Int)
    /// Start or stop the slideshow (#123): a timer steps through whatever is browsed (a filter, the picks-only view, the
    /// burst view) as `next` does, every `[slideshow] interval` seconds, looping and shuffled as `[slideshow]` says. Any
    /// key or click stops it.
    case slideshow
    /// Line a camera's clock up with another's, for the capture-time order (#119, `[general] sort = "captured"`): run on a
    /// photo, it takes that photo's capture time as the reference; run on a photo of another camera taken at the same
    /// moment, it sets that camera's clock offset so that both times agree. Run twice on one photo, it clears the offset
    /// of its camera. Offsets live in memory only, for the session.
    case syncClock
    /// Open or close the metadata window (#121): every EXIF, IPTC and XMP field of the photo on screen, and a map where
    /// it has GPS. It follows the photo on screen once browsing pauses.
    case metadata
    // file
    case trash, delete, reveal, copyPath, copyName, copyImage, openWithChooser
    /// Move / copy the current file: a slot name, a path (`~` and `./relative` allowed), `ask` or `last`.
    case move(String), copy(String)
    /// Share the photo on screen, or every picked photo of the browsing set, with the macOS share sheet (#122).
    case share, sharePicks
    /// Copy every picked photo of the browsing set to a folder (the targets of `copy`).
    case copyPicks(String)
    /// Copy every photo of the browsing set the filter keeps to a folder (the targets of `copy`).
    case copyFiltered(String)
    /// Move every photo of the browsing set flagged Reject to the Trash, after a confirmation that says how many
    /// (`trashRejects`), or to a folder (`moveRejects`: the targets of `move`, a relative one next to each photo): one
    /// undo puts them all back.
    case trashRejects
    case moveRejects(String)
    /// Open with an app slot, bundle id, app name or path.
    case openWith(String)
    /// Rename the photo on screen (#125) in a sheet prefilled with its name (nil: `file.rename`), or after a template
    /// without asking (`file.rename:<template>`: `RenameTemplate`'s placeholders); its extension stays, and its companions
    /// (#107) take the new name along. Run as a batch (`batch.picks:file.rename`), every photo with one template.
    case rename(String?)
    /// Make a new JPEG or HEIC from the photo on screen (#127), as it is turned there: the size, the quality, the metadata, the
    /// folder and the name that its recipe says (`ExportRecipe`), or a sheet that asks for them (nil: `file.export`).
    case export(String?)
    /// Write the rotation and flips on screen into the photo's JPEG (#126): its orientation changes, by what its header says, and
    /// no pixel is compressed again. Nothing else writes to a photo.
    case saveRotation
    /// Print the photo on screen (#133), or as a batch (`batch.picks:file.print`) every photo, one a page, on paper or as a
    /// PDF: in the print panel, a sheet on the window, whose PDF menu saves one.
    case print
    /// The selection of the thumbnail grid (#115): every photo of the browsing set, none, those that are not selected in place of
    /// those that are, and the photos that were selected before something took them all out at once, or let others in.
    case selectAll, selectNone, selectInvert, selectAgain
    /// Run a file action or an `exec:` template on every photo of the browsing set flagged Pick (`batch.picks:<id>`), of the
    /// filter's result (`batch.filtered:<id>`) or of the grid's selection (`batch.selected:<id>`, #115), in its order, in the
    /// background (#124): `file.trash`,
    /// `file.move:<target>`, `file.copy:<target>`, `file.open_with:<app>`, `file.export` (#127), `file.print`,
    /// `exec:<command>`, or a rating, a label or a flag for all of them (#115; `Action.isBatchable`). Of the grid's selection also
    /// what hands files to other apps (`Action.handsOut`).
    indirect case batch(BatchScope, Action)
    // meta (stored as Finder tags)
    case rate(Int)
    case label(String)
    case flag(String)
    /// Turn `[rating] auto_advance` on or off for the session: a plain rating, label or flag key also goes on to the
    /// next image (in the direction of travel). The config file is not written.
    case autoAdvance
    // app (`config` opens the Settings window, `configFile` the file in an editor)
    case undo, redo, config, configFile, reloadConfig, escape, close, quit, open, makeDefault
    /// Open the window that copies photos from cards into a folder (#131).
    case importPhotos
    /// Shell template with `{path} {dir} {name} {stem} {ext} {index} {count}` placeholders; each becomes a quoted
    /// `${PEEKABOO_*}` reference and the values travel through the environment, never through the shell string.
    case exec(String)
    /// Explicitly unbound.
    case none

    public enum Direction: String, Sendable, CaseIterable { case left, right, up, down }
    /// The photos a batch runs on: the picks, the photos the filter keeps, or those selected in the thumbnail grid.
    public enum BatchScope: String, Sendable, CaseIterable { case picks, filtered, selected }
    public enum Edge: String, Sendable, CaseIterable { case left, right, top, bottom }

    private static let simple: [String: Action] = [
        "nav.next": .next, "nav.prev": .previous, "nav.first": .first, "nav.last": .last,
        "nav.next_folder": .nextFolder, "nav.prev_folder": .previousFolder,
        "nav.next_burst": .nextBurst, "nav.prev_burst": .previousBurst,
        "zoom.fit": .zoomFit, "zoom.fill": .zoomFill, "zoom.actual": .zoomActual, "zoom.in": .zoomIn,
        "zoom.out": .zoomOut, "zoom.toggle": .zoomToggle, "zoom.keep": .zoomKeep,
        "zoom.hold": .zoomHold, "zoom.face": .zoomFace, "zoom.af_point": .zoomAFPoint,
        "pan.left": .pan(.left), "pan.right": .pan(.right), "pan.up": .pan(.up), "pan.down": .pan(.down),
        "pan.center": .panCenter,
        "view.fullscreen": .fullscreen, "view.fullscreen_native": .fullscreenNative, "view.hud": .hud,
        "view.hud_hide": .hudHide, "view.background": .background, "view.help": .help,
        "view.rotate_cw": .rotateClockwise, "view.rotate_ccw": .rotateCounterClockwise,
        "view.flip_h": .flipHorizontal, "view.flip_v": .flipVertical,
        "view.play_pause": .playPause, "view.frame_next": .frameNext, "view.frame_prev": .framePrevious,
        "view.picks_only": .picksOnly, "view.bursts": .bursts, "view.image_list": .imageList, "view.grid": .grid,
        "view.raw": .raw,
        "view.hdr": .hdr,
        "view.pixel_grid": .pixelGrid, "view.slideshow": .slideshow, "view.sync_clock": .syncClock,
        "view.histogram": .histogram, "view.clipping": .clipping, "view.focus_peaking": .focusPeaking,
        "view.exposure_boost": .exposureBoost,
        "view.metadata": .metadata,
        "select.all": .selectAll, "select.none": .selectNone, "select.invert": .selectInvert, "select.again": .selectAgain,
        "meta.auto_advance": .autoAdvance,
        "file.trash": .trash, "file.delete": .delete, "file.reveal": .reveal, "file.copy_path": .copyPath,
        "file.copy_name": .copyName, "file.copy_image": .copyImage, "file.open_with_chooser": .openWithChooser,
        "file.trash_rejects": .trashRejects, "file.share": .share, "file.share_picks": .sharePicks,
        "file.rename": .rename(nil), "file.export": .export(nil), "file.save_rotation": .saveRotation, "file.print": .print,
        "app.undo": .undo, "app.redo": .redo, "app.config": .config, "app.config_file": .configFile,
        "app.reload_config": .reloadConfig,
        "app.escape": .escape, "app.close": .close, "app.quit": .quit, "app.open": .open,
        "app.import": .importPhotos, "app.make_default": .makeDefault,
        "none": .none,
    ]

    /// Parse a config id. Returns nil for unknown ids or invalid arguments.
    public init?(id raw: String) { self.init(id: raw, inBatch: false) }

    /// `inBatch`: the action of a batch, which is no batch itself. An id another app sends (#134) may nest thousands.
    private init?(id raw: String, inBatch: Bool) {
        // The config parses a hundred ids (and chords, which are not ids) at launch: trim only when there is something
        // to trim, and look for the colon only when the bytes have one.
        let id = Self.hasOuterWhitespace(raw) ? raw.trimmingCharacters(in: .whitespaces) : raw
        if let action = Action.simple[id] { self = action; return }
        if id.hasPrefix("exec:") {
            let command = String(id.dropFirst(5))
            guard !command.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            self = .exec(command); return
        }
        // An ASCII colon always starts a character: its UTF-8 index is a character index.
        guard let colon = id.utf8.firstIndex(of: UInt8(ascii: ":")) else { return nil }
        let name = String(id[..<colon])
        let arg = String(id[id.index(after: colon)...])
        guard !arg.isEmpty else { return nil }
        switch name {
        case "nav.jump":
            guard let n = Int(arg.hasPrefix("+") ? String(arg.dropFirst()) : arg), n != 0 else { return nil }
            self = .jump(n)
        case "zoom.set":
            guard let f = Double(arg), f > 0, f.isFinite else { return nil }
            self = .zoomSet(f)
        case "view.compare":
            guard let n = Int(arg), Action.comparePanes.contains(n) else { return nil }
            self = .compare(n)
        case "pan.edge":
            guard let edge = Edge(rawValue: arg) else { return nil }
            self = .panEdge(edge)
        case "file.move": self = .move(arg)
        case "file.copy": self = .copy(arg)
        case "file.copy_picks": self = .copyPicks(arg)
        case "file.copy_filtered": self = .copyFiltered(arg)
        case "file.move_rejects": self = .moveRejects(arg)
        case "view.filter":
            guard Action.filters.contains(arg) else { return nil }
            self = .filter(arg)
        case "file.open_with": self = .openWith(arg)
        case "file.rename":
            guard (try? RenameTemplate(arg)) != nil else { return nil }
            self = .rename(arg)
        case "file.export":
            guard (try? ExportRecipe(arg)) != nil else { return nil }
            self = .export(arg)
        case "meta.rate":
            guard let n = Int(arg), (0...5).contains(n) else { return nil }
            self = .rate(n)
        case "meta.label":
            guard Action.labels.contains(arg) else { return nil }
            self = .label(arg)
        case "meta.flag":
            guard ["pick", "reject", "none"].contains(arg) else { return nil }
            self = .flag(arg)
        default:
            guard !inBatch, let scope = Action.batchScope(of: name), let action = Action(id: arg, inBatch: true),
                  action.runs(on: scope) else { return nil }
            self = .batch(scope, action)
        }
    }

    /// The scope of the batch ids that begin with `name`: `batch.picks`, `batch.filtered`, `batch.selected`.
    static func batchScope(of name: String) -> BatchScope? {
        name.hasPrefix("batch.") ? BatchScope(rawValue: String(name.dropFirst(6))) : nil
    }

    /// `raw` starts or ends with what `trimmingCharacters(in: .whitespaces)` removes.
    private static func hasOuterWhitespace(_ raw: String) -> Bool {
        func isWhitespace(_ scalar: Unicode.Scalar?) -> Bool {
            guard let scalar else { return false }
            return scalar.isASCII ? scalar == " " || scalar == "\t" : CharacterSet.whitespaces.contains(scalar)
        }
        return isWhitespace(raw.unicodeScalars.first) || isWhitespace(raw.unicodeScalars.last)
    }

    /// The pane counts of `view.compare`.
    public static let comparePanes = [2, 4]

    public static let labels = ["red", "orange", "yellow", "green", "blue", "purple", "gray", "none"]

    /// The arguments of `view.filter`, in View › Filter's order: the flag criteria (the picks are `view.picks_only`),
    /// the ratings, the colours, then filtering by the photo on screen and clearing the filter.
    public static let filters = ["unflagged", "rejects", "no_rejects"] + (1...5).map { "rating:\($0)" } + ["unrated"]
        + labels.dropLast().map { "label:" + $0 } + ["same", "none"]

    /// Canonical config id (round-trips through `init(id:)`).
    public var id: String {
        switch self {
        case .jump(let n): return "nav.jump:\(n > 0 ? "+" : "")\(n)"
        case .zoomSet(let f): return "zoom.set:\(f.formatted(.number.grouping(.never)))"
        case .panEdge(let edge): return "pan.edge:\(edge.rawValue)"
        case .compare(let n): return "view.compare:\(n)"
        case .move(let target): return "file.move:\(target)"
        case .copy(let target): return "file.copy:\(target)"
        case .copyPicks(let target): return "file.copy_picks:\(target)"
        case .copyFiltered(let target): return "file.copy_filtered:\(target)"
        case .moveRejects(let target): return "file.move_rejects:\(target)"
        case .filter(let criterion): return "view.filter:\(criterion)"
        case .openWith(let app): return "file.open_with:\(app)"
        case .rename(let template?): return "file.rename:\(template)"
        case .export(let recipe?): return "file.export:\(recipe)"
        case .rate(let n): return "meta.rate:\(n)"
        case .label(let color): return "meta.label:\(color)"
        case .flag(let flag): return "meta.flag:\(flag)"
        case .exec(let command): return "exec:\(command)"
        case .batch(let scope, let action): return "batch.\(scope.rawValue):\(action.id)"
        default: return Action.simple.first { $0.value == self }!.key
        }
    }

    /// Every parameterless id, for validation messages and the help overlay.
    public static var simpleIDs: [String] { simple.keys.sorted() }

    /// The namespace of the id (`nav`, `zoom`, …, `exec`), for grouping actions.
    public var namespace: String {
        let id = self.id
        return String(id.prefix { $0 != "." && $0 != ":" })
    }

    /// What `batch.picks:`, `batch.filtered:` and `batch.selected:` can run on many photos: a trash, a move, a copy, an open with, a rename, an
    /// export, a print, an `exec:`, a rating, a label or a flag.
    public var isBatchable: Bool {
        switch self {
        case .trash, .move, .copy, .openWith, .rename, .export, .print, .exec: return true
        default: return marks
        }
    }

    /// Gives other apps the photo on screen, or all those selected in the thumbnail grid (`batch.selected:`, #115), and changes no
    /// file: the share picker, Finder, the pasteboard, the menu of apps.
    public var handsOut: Bool {
        switch self {
        case .share, .reveal, .copyImage, .copyPath, .copyName, .openWithChooser: return true
        default: return false
        }
    }

    /// It can be done to many photos, to those of `scope`.
    public func runs(on scope: BatchScope) -> Bool { isBatchable || scope == .selected && handsOut }

    /// The destination a move, a copy or an export names (a slot, a path, `ask` or `last`), a batch's too: what the config
    /// checks.
    public var target: String? {
        switch self {
        case .move(let target), .copy(let target), .copyPicks(let target), .copyFiltered(let target),
             .moveRejects(let target):
            return target
        case .export(let recipe?): return (try? ExportRecipe(recipe))?.folder
        case .batch(_, let action): return action.target
        default: return nil
        }
    }

    /// A rating, a label or a flag: what marking a photo while culling writes.
    public var marks: Bool {
        switch self {
        case .rate, .label, .flag: return true
        default: return false
        }
    }

    /// Goes to another photo of the browsing set: in the thumbnail grid, with Shift, it takes the photos on the way into the
    /// selection (#115).
    public var moves: Bool {
        switch self {
        case .next, .previous, .first, .last, .jump, .nextFolder, .previousFolder, .nextBurst, .previousBurst: return true
        default: return false
        }
    }

    /// About how the viewer shows the photo, or what is saved of that: run from the thumbnail grid (#115), it is done in the
    /// viewer, which comes to the front.
    public var concernsPicture: Bool {
        switch self {
        case .zoomFit, .zoomFill, .zoomActual, .zoomIn, .zoomOut, .zoomToggle, .zoomKeep, .zoomHold, .zoomSet, .zoomFace,
             .zoomAFPoint, .pan, .panEdge, .panCenter, .fullscreen, .fullscreenNative, .hud, .hudHide, .background, .help,
             .rotateClockwise, .rotateCounterClockwise, .flipHorizontal, .flipVertical, .saveRotation, .playPause, .frameNext,
             .framePrevious, .imageList, .raw, .hdr, .pixelGrid, .histogram, .clipping, .focusPeaking, .exposureBoost,
             .compare, .slideshow:
            return true
        default: return false
        }
    }

    /// `actions` (one key's list) going on in the direction of travel: a list of marks, then steps to the next image
    /// (`shift+x` rejects, then runs `nav.next`; so do the plain keys with `[rating] auto_advance`), steps back instead
    /// while the user browses backwards (`direction` < 0, `NavModel.direction`). Any other list is left as it is.
    public static func inDirectionOfTravel(_ actions: [Action], direction: Int) -> [Action] {
        guard direction < 0, let last = actions.last, last == .next, actions[0].marks,
              let firstStep = actions.firstIndex(of: .next), actions[..<firstStep].allSatisfy(\.marks),
              actions[firstStep...].allSatisfy({ $0 == .next }) else { return actions }
        return actions.map { $0 == .next ? .previous : $0 }
    }
}

/// Modifier set of a key chord.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let control = KeyModifiers(rawValue: 1 << 2)
    public static let shift = KeyModifiers(rawValue: 1 << 3)
}

/// A physical key press, independent of AppKit and of the active input method.
///
/// `key` is the *unshifted* character of the key in the current ASCII-capable
/// layout ("a", "1", "/", "=") or a named key ("left", "right", "up", "down",
/// "space", "return", "tab", "esc", "backspace", "forwarddelete", "home", "end",
/// "pageup", "pagedown", "f1"…"f20", "kp0"…"kp9", "kp+", "kp-", "kp*", "kp/",
/// "kp.", "kpenter"). Shift is always a modifier: `?` is `shift+/`, `G` is
/// `shift+g`. Matching on the physical key keeps bindings working while a
/// non-Latin input method (e.g. Korean 2-Set) is active. A swipe, a click or a
/// mouse button is a key too (`KeyChord.pointerEvents`).
public struct KeyChord: Hashable, Sendable {
    public let key: String
    public let modifiers: KeyModifiers

    public init(key: String, modifiers: KeyModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }
}
