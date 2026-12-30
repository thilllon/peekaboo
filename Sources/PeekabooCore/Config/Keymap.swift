/// Where a key press happens; `zoomed` bindings override `normal` while the image is larger than fit.
public enum KeyContext: Hashable, Sendable {
    case normal
    case zoomed
}

public enum KeymapResult: Equatable, Sendable {
    /// Run these actions in order.
    case actions([Action])
    /// The chords so far are a prefix of a longer sequence ("g" of "g g"); wait for more.
    case pending
    case unbound
}

/// Chord sequences → actions, per context.
///
/// `zoomed` falls back to `normal`. A stored binding of exactly `[.none]` resolves to `.unbound`
/// and hides the fallback (`bind(_:to:context:)` with `.none` removes the binding instead).
public struct Keymap: Sendable, Equatable {
    public var bindings: [KeyContext: [[KeyChord]: [Action]]]
    /// Plain rating, label and flag keys that `rating.auto_advance` leaves as they are, so that `meta.auto_advance`
    /// does too (`autoAdvance(_:of:context:on:)`): every such key of a file that only overrides the built-in keymap
    /// (`defaults = true` and no `generation`), and with `auto_advance` on, a list of the file's that ends in
    /// `nav.next` (which looks like the step the setting gives). Empty for the built-in keymap and for the file
    /// Peekaboo writes with `auto_advance` off: nothing more to build at launch.
    public internal(set) var autoAdvanceExempt: Set<[KeyChord]> = []

    public init(bindings: [KeyContext: [[KeyChord]: [Action]]]) {
        self.bindings = bindings
    }

    public func resolve(_ sequence: [KeyChord], context: KeyContext) -> KeymapResult {
        let contexts: [KeyContext] = context == .zoomed ? [.zoomed, .normal] : [.normal]
        for ctx in contexts {
            if let actions = bindings[ctx]?[sequence] {
                return actions == [.none] ? .unbound : .actions(actions)
            }
        }
        for ctx in contexts {
            if bindings[ctx]?.contains(where: { $0.key.count > sequence.count && $0.value != [.none]
                && $0.key.starts(with: sequence) }) == true {
                return .pending
            }
        }
        return .unbound
    }

    /// Bound sequences for `action` in the normal context (for menus and the help overlay).
    public func sequences(for action: Action) -> [[KeyChord]] {
        (bindings[.normal] ?? [:]).filter { $0.value == [action] }.keys.sorted {
            $0.count != $1.count ? $0.count < $1.count : KeyChord.spec(of: $0) < KeyChord.spec(of: $1)
        }
    }

    /// The pointer events (`KeyChord.pointerEvents`) any binding uses, in either context: every other one is told from
    /// them by one lookup (none by default: the set is empty).
    public var pointerChords: Set<KeyChord> {
        var chords: Set<KeyChord> = []
        for table in bindings.values {
            for sequence in table.keys { for chord in sequence where chord.isPointer { chords.insert(chord) } }
        }
        return chords
    }

    /// Bind a sequence; `[.none]` removes the binding from that context (`zoomed` then falls back to `normal`).
    public mutating func bind(_ sequence: [KeyChord], to actions: [Action], context: KeyContext = .normal) {
        if actions.count == 1, actions[0] == .none {
            bindings[context]?[sequence] = nil
        } else {
            bindings[context, default: [:]][sequence] = actions
        }
    }

    /// Sequence-prefix conflicts (`"z z"` while `"z"` is bound): `(longer, shorter)` pairs, sorted.
    /// `zoomed` is checked together with its `normal` fallback.
    public func conflicts() -> [(sequence: [KeyChord], prefix: [KeyChord])] {
        // Only a sequence of two chords or more can conflict (most keymaps have none: then no sets are built).
        guard bindings.values.contains(where: { $0.keys.contains { $0.count > 1 } }) else { return [] }
        var found: [(sequence: [KeyChord], prefix: [KeyChord])] = []
        func check(_ keys: Set<[KeyChord]>, against shorter: Set<[KeyChord]>) {
            for sequence in keys where sequence.count > 1 {
                for n in 1..<sequence.count where shorter.contains(Array(sequence.prefix(n))) {
                    found.append((sequence, Array(sequence.prefix(n))))
                }
            }
        }
        let normal = bindings[.normal] ?? [:]
        let zoomed = bindings[.zoomed] ?? [:]
        let normalKeys = Set(normal.filter { $0.value != [.none] }.keys)
        check(normalKeys, against: normalKeys)
        var merged = normalKeys
        for (sequence, actions) in zoomed {
            if actions == [.none] { merged.remove(sequence) } else { merged.insert(sequence) }
        }
        let zoomedKeys = Set(zoomed.filter { $0.value != [.none] }.keys)
        // Only report what the zoomed table itself introduces (normal-only conflicts are reported above).
        for sequence in merged where sequence.count > 1 {
            for n in 1..<sequence.count where merged.contains(Array(sequence.prefix(n))) {
                let prefix = Array(sequence.prefix(n))
                if zoomedKeys.contains(sequence) || zoomedKeys.contains(prefix) { found.append((sequence, prefix)) }
            }
        }
        var seen = Set<String>()
        return found.filter { seen.insert(KeyChord.spec(of: $0.sequence) + "|" + KeyChord.spec(of: $0.prefix)).inserted }
            .sorted { KeyChord.spec(of: $0.sequence) < KeyChord.spec(of: $1.sequence) }
    }

    // MARK: Built-in layers

    /// No bindings at all (`keymap.defaults = false`).
    public static let empty = Keymap(bindings: [.normal: [:], .zoomed: [:]])

    /// The default layer (docs/CONFIG.md): macOS conventions, then the viewer consensus, then Lightroom culling.
    public static let `default` = Keymap.build(defaults: true, vim: false, autoAdvance: false)

    /// One line of the default keymap: `actions` on each of `keys` in `context`. config.toml lists it as
    /// `"action" = key(s)` (one action) or one `"key" = [actions]` line per key (an action list).
    public struct DefaultBinding: Equatable, Sendable {
        public let context: KeyContext
        public let actions: [Action]
        public let keys: [String]
        /// The config file generation that added it (`ConfigFile.generation`; 1: the keymap of the first full file). A
        /// full file of an older generation gets it once, on each of its keys that the file does not use.
        public let generation: Int

        init(_ context: KeyContext, _ actions: [Action], _ keys: [String], generation: Int = 1) {
            self.context = context
            self.actions = actions
            self.keys = keys
            self.generation = generation
        }

        /// The same binding, added by `generation` (a new action's default key: `n(.newAction, "x").since(2)`).
        func since(_ generation: Int) -> DefaultBinding { DefaultBinding(context, actions, keys, generation: generation) }

        /// Its key sequences (the tables are static and covered by tests).
        var sequences: [[KeyChord]] { keys.map { try! KeyChord.parseSequence($0) } }
    }

    /// A heading of config.toml's keymap and the default bindings below it (all of one context).
    public struct DefaultGroup: Sendable {
        public let title: String
        public let bindings: [DefaultBinding]
    }

    /// The default layer in config.toml's order and groups. A default binding added later (a new action's key) gets the
    /// next file generation (`.since(n)`), so that full files written before get it appended (docs/CONFIG.md › Later
    /// versions); `ConfigFileTests.testGenerationOneIsFrozen` fails for one that does not.
    public static let defaultGroups: [DefaultGroup] = {
        func n(_ action: Action, _ keys: String...) -> DefaultBinding { DefaultBinding(.normal, [action], keys) }
        func z(_ action: Action, _ keys: String...) -> DefaultBinding { DefaultBinding(.zoomed, [action], keys) }
        // Culling (Lightroom): the key rates, labels or flags; shift+key does that and goes to the next image.
        let culling: [(key: String, action: Action)] = (0...5).map { ("\($0)", Action.rate($0)) }
            + [("6", .label("red")), ("7", .label("yellow")), ("8", .label("green")), ("9", .label("blue"))]
            + [("p", .flag("pick")), ("x", .flag("reject")), ("u", .flag("none"))]
        return [
            DefaultGroup(title: "Navigate", bindings: [
                n(.next, "right", "down", "space", "pagedown"),
                n(.previous, "left", "up", "shift+space", "backspace", "pageup"),
                n(.first, "home", "cmd+up"),
                n(.last, "end", "cmd+down"),
                n(.jump(-10), "["),
                n(.jump(10), "]"),
                // The next and previous folder of the set (#120): generation 6, so a full file of 1 to 5 gets them once.
                n(.nextFolder, "opt+down").since(6),
                n(.previousFolder, "opt+up").since(6),
                // The next and previous burst (#106), beside the folders' opt+down / opt+up: generation 16, so a full file
                // of 1 to 15 gets them once.
                n(.nextBurst, "opt+right").since(16),
                n(.previousBurst, "opt+left").since(16),
            ]),
            DefaultGroup(title: "Zoom", bindings: [
                n(.zoomToggle, "z"),
                n(.zoomFit, "cmd+0", "cmd+9"),
                n(.zoomActual, "cmd+1"),
                n(.zoomSet(2), "cmd+2"),
                n(.zoomSet(4), "cmd+4"),
                n(.zoomFill, "cmd+shift+0"),
                n(.zoomIn, "=", "+", "cmd+=", "cmd+shift+="),
                n(.zoomOut, "-", "cmd+-"),
                n(.zoomKeep, "shift+z"),
                // A RAW at 100 % from its RAW data rather than the camera's JPEG (#97, FastRawViewer's J): generation 8, so
                // a full file of 1 to 7 gets it once.
                n(.raw, "j").since(8),
                // 100 % around the pointer while held, back on release (#110, Preview's loupe key): generation 11, so a full
                // file of 1 to 10 gets it once.
                n(.zoomHold, "`").since(11),
                // 100 % on a face, then on the next one (#105): F for face, generation 14, so a full file of 1 to 13 gets it
                // once.
                n(.zoomFace, "shift+f").since(14),
                // 100 % on the camera's AF point (#117): A for AF, beside shift+f, generation 24, so a full file of 1 to 23
                // gets it once.
                n(.zoomAFPoint, "shift+a").since(24),
            ]),
            DefaultGroup(title: "View", bindings: [
                n(.fullscreen, "f", "return", "ctrl+cmd+f"),
                n(.escape, "esc"),
                n(.hud, "i"),
                n(.hudHide, "tab"),
                n(.background, "b"),
                // The image list at the right edge: generation 2 (#93), so a full file of generation 1 gets it once.
                n(.imageList, "t").since(2),
                // The pixel grid from 800 %, on graphics apps' grid key (#112): generation 9, so a full file of 1 to 8
                // gets it once.
                n(.pixelGrid, "'").since(9),
                // The thumbnail grid (#115), beside the image list's key: generation 30, so a full file of 1 to 29 gets it
                // once.
                n(.grid, "shift+t").since(30),
                // Compare 2 photos side by side and 4 (#104; neighbours on the keyboard, `s` and `o` left to the examples):
                // generation 15, so a full file of 1 to 14 gets them once.
                n(.compare(2), "shift+s").since(15),
                n(.compare(4), "shift+d").since(15),
                // The slideshow (#123), on Preview's key for it: generation 19, so a full file of 1 to 18 gets it once.
                n(.slideshow, "cmd+shift+f").since(19),
                // A camera's clock lined up with another's for the capture-time order (#119; O for its offset): generation 21,
                // so a full file of 1 to 20 gets it once.
                n(.syncClock, "shift+o").since(21),
                // The inspection overlays (#116), ⌥ and the initial of each (histogram, clipping, focus peaking, exposure):
                // generation 22, so a full file of 1 to 21 gets them once.
                n(.histogram, "opt+h").since(22),
                n(.clipping, "opt+c").since(22),
                n(.focusPeaking, "opt+f").since(22),
                n(.exposureBoost, "opt+e").since(22),
                // The metadata window (#121), on Preview's key for its inspector: generation 23, so a full file of 1 to 22
                // gets it once.
                n(.metadata, "cmd+i").since(23),
                // The photo on screen in HDR, or in SDR again (#130), with ⌥ as the overlays (D for its dynamic range):
                // generation 27, so a full file of 1 to 26 gets it once.
                n(.hdr, "opt+d").since(27),
                n(.rotateClockwise, "r", "cmd+r", ">"),
                n(.rotateCounterClockwise, "shift+r", "cmd+l", "<"),
                n(.flipHorizontal, "|"),
                n(.flipVertical, "_"),
            ]),
            // YouTube's keys: k plays and pauses, comma and period step a frame.
            DefaultGroup(title: "Animations", bindings: [
                n(.playPause, "k"),
                n(.frameNext, "."),
                n(.framePrevious, ","),
            ]),
            DefaultGroup(title: "Files", bindings: [
                n(.trash, "cmd+backspace", "forwarddelete"),
                // Every reject to the Trash, after a confirmation (#109): generation 7, so a full file of 1 to 6 gets it once.
                n(.trashRejects, "cmd+shift+backspace").since(7),
                n(.undo, "cmd+z"),
                n(.redo, "cmd+shift+z"),
                n(.move("ask"), "m"),
                n(.copy("ask"), "c"),
                n(.reveal, "cmd+shift+r"),
                n(.copyImage, "cmd+c"),
                n(.copyPath, "opt+cmd+c"),
                n(.openWith("editor"), "e"),
                n(.openWithChooser, "shift+e"),
                // The share sheet for the photo on screen (#122; no app has a standard key for it): generation 20, so a full
                // file of 1 to 19 gets it once.
                n(.share, "cmd+shift+s").since(20),
                // Rename the photo on screen (#125), on Lightroom's and XnView's rename key: generation 25, so a full file
                // of 1 to 24 gets it once.
                n(.rename(nil), "f2").since(25),
                // The rotation on screen into the JPEG (#126), on every app's key to save: generation 31, so a full file of 1 to
                // 30 gets it once.
                n(.saveRotation, "cmd+s").since(31),
                // The print panel for the photo on screen (#133), on every app's print key: generation 29, so a full file of 1
                // to 30 gets it once.
                n(.print, "cmd+p").since(29),
                // Export the photo on screen (#127), on Photos' and Photoshop's letter for it: generation 33, so a full file of
                // 1 to 32 gets it once.
                n(.export(nil), "cmd+e").since(33),
            ]),
            DefaultGroup(title: "Move to (opt+N) and copy to (opt+shift+N) the slots named 1 to 9",
                         bindings: (1...9).flatMap { [n(.move("\($0)"), "opt+\($0)"), n(.copy("\($0)"), "opt+shift+\($0)")] }),
            // a turns auto-advance on and off for the session: generation 4 (#101), so a full file of 1 to 3 gets it once.
            DefaultGroup(title: "Rate, label and flag (Lightroom culling)",
                         bindings: culling.map { n($0.action, $0.key) } + [n(.autoAdvance, "a").since(4)]),
            DefaultGroup(title: "The same, then go to the next image",
                         bindings: culling.map { DefaultBinding(.normal, [$0.action, .next], ["shift+" + $0.key]) }),
            // Then the picks alone: browse only them, copy them all to a folder. shift+v filters by the photo on screen's
            // colours (else its flag): generation 5 (#98), so a full file of 1 to 4 gets it once.
            DefaultGroup(title: "Picks and filters", bindings: [
                n(.picksOnly, "v"),
                n(.copyPicks("ask"), "shift+c"),
                n(.filter("same"), "shift+v").since(5),
                // The burst view (#106; b for bursts, as shift+v is the filter's): generation 16.
                n(.bursts, "shift+b").since(16),
                // Rename every pick with one template (#125), beside the photo's f2: generation 25.
                n(.batch(.picks, .rename(nil)), "shift+f2").since(25),
                // Print every pick (#133), beside the photo's cmd+p: generation 29.
                n(.batch(.picks, .print), "cmd+shift+p").since(29),
                // Export every pick (#127), beside the photo's cmd+e: generation 33.
                n(.batch(.picks, .export(nil)), "cmd+shift+e").since(33),
            ]),
            // The selection of the thumbnail grid (#115), on every app's keys for all and none: generation 34, so a full file of 1
            // to 33 gets them once.
            DefaultGroup(title: "Selection (in the thumbnail grid)", bindings: [
                n(.selectAll, "cmd+a").since(34),
                n(.selectNone, "cmd+shift+a").since(34),
                n(.selectInvert, "cmd+opt+i").since(34),
                n(.selectAgain, "cmd+opt+a").since(34),
            ]),
            DefaultGroup(title: "App", bindings: [
                n(.config, "cmd+,"),
                n(.help, "?", "cmd+/"),
                n(.close, "cmd+w", "q"),
                n(.quit, "cmd+q"),
                // The import window (#131), on Lightroom Classic's key for it: generation 32, so a full file of 1 to 31 gets it
                // once.
                n(.importPhotos, "cmd+shift+i").since(32),
                n(.open, "cmd+o"),
            ]),
            DefaultGroup(title: "Pan", bindings: Action.Direction.allCases.map { z(.pan($0), $0.rawValue) } + [
                z(.panEdge(.left), "shift+left"),
                z(.panEdge(.right), "shift+right"),
                z(.panEdge(.top), "shift+up"),
                z(.panEdge(.bottom), "shift+down"),
            ]),
        ]
    }()

    /// Every default binding, in config.toml's order.
    public static let defaultBindings: [DefaultBinding] = defaultGroups.flatMap(\.bindings)

    /// Build the built-in part of a keymap: the default layer, the optional vim layer on top, and
    /// `rating.auto_advance` (plain rating/label/flag keys also advance).
    public static func build(defaults: Bool, vim: Bool, autoAdvance: Bool) -> Keymap {
        build(defaults ? defaultBindings : [], vim: vim, autoAdvance: autoAdvance)
    }

    /// `layer` (a version's default bindings, or none), the optional vim layer on top, and `rating.auto_advance`.
    static func build(_ layer: [DefaultBinding], vim: Bool, autoAdvance: Bool) -> Keymap {
        var map = Keymap.empty
        func bind(_ context: KeyContext, _ actions: [Action], _ specs: [String]) {
            for spec in specs {
                // The tables below are static and covered by tests.
                map.bindings[context, default: [:]][try! KeyChord.parseSequence(spec)] = actions
            }
        }
        func normal(_ action: Action, _ specs: String...) { bind(.normal, [action], specs) }
        func zoomed(_ action: Action, _ specs: String...) { bind(.zoomed, [action], specs) }

        for binding in layer { bind(binding.context, binding.actions, binding.keys) }
        if vim {
            normal(.next, "l", "j", "n")
            normal(.previous, "h", "k", "shift+n")
            normal(.first, "g g")
            normal(.last, "shift+g")
            normal(.zoomFit, "w")
            normal(.zoomActual, "shift+w")
            normal(.trash, "d d")
            normal(.copyImage, "y y")
            normal(.copyPath, "y p")
            normal(.panCenter, "shift+m")
            zoomed(.pan(.left), "h")
            zoomed(.pan(.down), "j")
            zoomed(.pan(.up), "k")
            zoomed(.pan(.right), "l")
            zoomed(.panEdge(.left), "shift+h")
            zoomed(.panEdge(.bottom), "shift+j")
            zoomed(.panEdge(.top), "shift+k")
            zoomed(.panEdge(.right), "shift+l")
        }
        if autoAdvance { map.applyAutoAdvance() }
        return map
    }

    /// The keymap of a config.toml that lists the default keymap, as Peekaboo writes it (`[keymap] defaults = false`):
    /// the vim layer, when on, under the file's bindings (a key the file binds keeps the file's action: `k` stays
    /// play / pause), and `rating.auto_advance` applied to the file's plain rating, label and flag keys.
    public static func written(vim: Bool, autoAdvance: Bool) -> Keymap {
        if !vim, !autoAdvance { return .default }
        var map = build(defaults: false, vim: vim, autoAdvance: false)
        for binding in defaultBindings {
            for sequence in binding.sequences { map.bind(sequence, to: binding.actions, context: binding.context) }
        }
        if autoAdvance { map.applyAutoAdvance() }
        return map
    }

    /// `rating.auto_advance`: every plain rating, label and flag key also goes to the next image. Applied to the default
    /// layer (`build`), and to the file's bindings when it lists the keymap or Peekaboo wrote it (`ConfigReader`),
    /// once. A list of the file's on such a key that ends in `nav.next` stays as it is, exempt from the session's
    /// toggle.
    mutating func applyAutoAdvance() {
        for (sequence, actions) in bindings[.normal] ?? [:] where Self.isCullingKey(sequence) {
            guard actions.first?.marks == true else { continue }
            if actions.count == 1 {
                bindings[.normal]?[sequence] = actions + [.next]
            } else if actions.count == 2, actions[1] == .next {
                autoAdvanceExempt.insert(sequence)
            }
        }
    }

    /// A file that only overrides the built-in keymap: `rating.auto_advance` leaves its own keys (`sequences`) as they
    /// are, and so does the session's toggle.
    mutating func exemptFromAutoAdvance<S: Sequence>(_ sequences: S) where S.Element == [KeyChord] {
        for sequence in sequences where Self.isCullingKey(sequence) { autoAdvanceExempt.insert(sequence) }
    }

    /// The actions a press of `sequence` in `context` runs with `rating.auto_advance` turned `on` or off for the
    /// session (`meta.auto_advance`), from the `actions` this keymap resolved it to (built with the config's
    /// `auto_advance`): a plain rating, label or flag key that the setting applies to gets the step to the next image,
    /// or loses it, as the config with the other value would have it. Other keys run what the keymap says: shift+key, a
    /// key the setting leaves alone (`autoAdvanceExempt`), a key of `[keys.zoomed]`. A set lookup or two.
    public func autoAdvance(_ actions: [Action], of sequence: [KeyChord], context: KeyContext, on: Bool) -> [Action] {
        guard Self.isCullingKey(sequence), context == .normal || bindings[.zoomed]?[sequence] == nil,
              !autoAdvanceExempt.contains(sequence), actions.first?.marks == true else { return actions }
        if on { return actions.count == 1 ? actions + [.next] : actions }
        return actions.count == 2 && actions[1] == .next ? [actions[0]] : actions
    }

    /// `0`…`9`, `p`, `x` or `u` without a modifier, running one `meta.rate`, `meta.label` or `meta.flag` action.
    static func advancesAutomatically(_ sequence: [KeyChord], _ actions: [Action]) -> Bool {
        isCullingKey(sequence) && actions.count == 1 && actions[0].marks
    }

    /// `0`…`9`, `p`, `x` or `u` without a modifier.
    private static func isCullingKey(_ sequence: [KeyChord]) -> Bool {
        sequence.count == 1 && sequence[0].modifiers.isEmpty && cullingKeys.contains(sequence[0].key)
    }

    private static let cullingKeys: Set<String> = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "p", "x", "u"]

    /// No binding of either context uses `sequence`, starts with it or is the start of it: a default binding that a
    /// later version adds takes only such keys.
    func leavesFree(_ sequence: [KeyChord]) -> Bool {
        for table in bindings.values {
            for bound in table.keys where bound.starts(with: sequence) || sequence.starts(with: bound) { return false }
        }
        return true
    }
}
