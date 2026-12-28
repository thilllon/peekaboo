import XCTest
@testable import PeekabooCore

final class KeymapTests: XCTestCase {
    private func seq(_ spec: String) -> [KeyChord] { KeyChord.sequence(spec: spec)! }

    private func resolve(_ map: Keymap, _ spec: String, _ context: KeyContext = .normal) -> KeymapResult {
        map.resolve(seq(spec), context: context)
    }

    private func config(_ text: String) throws -> AppConfig { try AppConfig(toml: text) }

    func testDefaultLayerMatchesTheResearchTable() {
        let map = Keymap.default
        let expected: [(String, [Action])] = [
            ("right", [.next]), ("down", [.next]), ("space", [.next]), ("pagedown", [.next]),
            ("left", [.previous]), ("up", [.previous]), ("shift+space", [.previous]), ("backspace", [.previous]),
            ("pageup", [.previous]), ("home", [.first]), ("cmd+up", [.first]), ("end", [.last]), ("cmd+down", [.last]),
            ("[", [.jump(-10)]), ("]", [.jump(10)]), ("opt+down", [.nextFolder]), ("opt+up", [.previousFolder]),
            ("opt+right", [.nextBurst]), ("opt+left", [.previousBurst]),
            ("z", [.zoomToggle]), ("cmd+0", [.zoomFit]), ("cmd+9", [.zoomFit]),
            ("cmd+1", [.zoomActual]), ("cmd+2", [.zoomSet(2)]), ("cmd+4", [.zoomSet(4)]), ("cmd+shift+0", [.zoomFill]),
            ("=", [.zoomIn]), ("+", [.zoomIn]), ("cmd+=", [.zoomIn]), ("-", [.zoomOut]), ("cmd+-", [.zoomOut]),
            ("shift+z", [.zoomKeep]), ("j", [.raw]), ("f", [.fullscreen]), ("return", [.fullscreen]), ("ctrl+cmd+f", [.fullscreen]),
            ("esc", [.escape]), ("i", [.hud]), ("tab", [.hudHide]), ("b", [.background]),
            ("r", [.rotateClockwise]), ("cmd+r", [.rotateClockwise]), (">", [.rotateClockwise]),
            ("shift+r", [.rotateCounterClockwise]), ("cmd+l", [.rotateCounterClockwise]), ("<", [.rotateCounterClockwise]),
            ("|", [.flipHorizontal]), ("_", [.flipVertical]),
            ("k", [.playPause]), (".", [.frameNext]), (",", [.framePrevious]),
            ("cmd+backspace", [.trash]), ("forwarddelete", [.trash]), ("cmd+shift+backspace", [.trashRejects]),
            ("cmd+z", [.undo]), ("cmd+shift+z", [.redo]),
            ("m", [.move("ask")]), ("c", [.copy("ask")]), ("opt+1", [.move("1")]), ("opt+9", [.move("9")]),
            ("opt+shift+1", [.copy("1")]), ("opt+shift+9", [.copy("9")]),
            ("cmd+shift+r", [.reveal]), ("cmd+c", [.copyImage]), ("opt+cmd+c", [.copyPath]),
            ("e", [.openWith("editor")]), ("shift+e", [.openWithChooser]),
            ("0", [.rate(0)]), ("3", [.rate(3)]), ("5", [.rate(5)]), ("shift+3", [.rate(3), .next]), ("shift+0", [.rate(0), .next]),
            ("6", [.label("red")]), ("7", [.label("yellow")]), ("8", [.label("green")]), ("9", [.label("blue")]),
            ("shift+6", [.label("red"), .next]), ("shift+9", [.label("blue"), .next]),
            ("p", [.flag("pick")]), ("x", [.flag("reject")]), ("u", [.flag("none")]),
            ("shift+p", [.flag("pick"), .next]), ("shift+x", [.flag("reject"), .next]), ("shift+u", [.flag("none"), .next]),
            ("v", [.picksOnly]), ("shift+c", [.copyPicks("ask")]), ("shift+v", [.filter("same")]), ("t", [.imageList]),
            ("shift+t", [.grid]),
            ("'", [.pixelGrid]), ("shift+b", [.bursts]),
            ("opt+h", [.histogram]), ("opt+c", [.clipping]), ("opt+f", [.focusPeaking]), ("opt+e", [.exposureBoost]),
            ("cmd+,", [.config]), ("?", [.help]), ("cmd+/", [.help]), ("cmd+w", [.close]), ("q", [.close]),
            ("cmd+q", [.quit]), ("cmd+o", [.open]),
        ]
        for (spec, actions) in expected {
            XCTAssertEqual(resolve(map, spec), .actions(actions), spec)
        }
        XCTAssertTrue(map.conflicts().isEmpty)
        // The reserved system chords stay free.
        for spec in ["ctrl+space", "cmd+space", "ctrl+left", "cmd+tab", "cmd+h", "cmd+m", "cmd+shift+3", "ctrl+1"] {
            XCTAssertEqual(resolve(map, spec), .unbound, spec)
        }
    }

    func testZoomedContextPansAndFallsBack() {
        let map = Keymap.default
        XCTAssertEqual(resolve(map, "left", .zoomed), .actions([.pan(.left)]))
        XCTAssertEqual(resolve(map, "down", .zoomed), .actions([.pan(.down)]))
        XCTAssertEqual(resolve(map, "shift+up", .zoomed), .actions([.panEdge(.top)]))
        XCTAssertEqual(resolve(map, "shift+right", .zoomed), .actions([.panEdge(.right)]))
        // Space, backspace and page keys keep navigating; everything else falls back to normal.
        XCTAssertEqual(resolve(map, "space", .zoomed), .actions([.next]))
        XCTAssertEqual(resolve(map, "backspace", .zoomed), .actions([.previous]))
        XCTAssertEqual(resolve(map, "pagedown", .zoomed), .actions([.next]))
        XCTAssertEqual(resolve(map, "3", .zoomed), .actions([.rate(3)]))
        XCTAssertEqual(resolve(map, "shift+up"), .unbound)
    }

    func testVimLayerAddsSequences() throws {
        let map = try config("[keymap]\nvim = true\n").keymap
        XCTAssertEqual(resolve(map, "l"), .actions([.next]))
        XCTAssertEqual(resolve(map, "k"), .actions([.previous]))
        XCTAssertEqual(resolve(map, "shift+n"), .actions([.previous]))
        XCTAssertEqual(resolve(map, "g"), .pending)
        XCTAssertEqual(resolve(map, "g g"), .actions([.first]))
        XCTAssertEqual(resolve(map, "G"), .actions([.last]))
        XCTAssertEqual(resolve(map, "d"), .pending)
        XCTAssertEqual(resolve(map, "d d"), .actions([.trash]))
        XCTAssertEqual(resolve(map, "y p"), .actions([.copyPath]))
        XCTAssertEqual(resolve(map, "y y"), .actions([.copyImage]))
        XCTAssertEqual(resolve(map, "y q"), .unbound)
        XCTAssertEqual(resolve(map, "w"), .actions([.zoomFit]))
        XCTAssertEqual(resolve(map, "h", .zoomed), .actions([.pan(.left)]))
        XCTAssertEqual(resolve(map, "shift+j", .zoomed), .actions([.panEdge(.bottom)]))
        // The default layer stays, the picks keys included.
        XCTAssertEqual(resolve(map, "right"), .actions([.next]))
        XCTAssertEqual(resolve(map, "v"), .actions([.picksOnly]))
        XCTAssertEqual(resolve(map, "shift+c"), .actions([.copyPicks("ask")]))
        XCTAssertTrue(map.conflicts().isEmpty)
        XCTAssertEqual(resolve(Keymap.default, "g"), .unbound)
    }

    func testOverridesUnbindingAndActionLists() throws {
        let map = try config("""
        [slots]
        keep = "~/Pictures/Keep"
        [keys]
        "space" = "zoom.toggle"
        "tab" = "none"
        "k" = "file.move:keep"
        "shift+3" = ["meta.rate:3", "nav.next", "nav.next"]
        "ctrl+x o" = "exec:open -a ImageOptim {path}"
        [keys.zoomed]
        "left" = "none"
        "s" = "pan.center"
        """).keymap
        XCTAssertEqual(resolve(map, "space"), .actions([.zoomToggle]))
        XCTAssertEqual(resolve(map, "tab"), .unbound)
        XCTAssertEqual(resolve(map, "k"), .actions([.move("keep")]))
        XCTAssertEqual(resolve(map, "shift+3"), .actions([.rate(3), .next, .next]))
        XCTAssertEqual(resolve(map, "ctrl+x"), .pending)
        XCTAssertEqual(resolve(map, "ctrl+x o"), .actions([.exec("open -a ImageOptim {path}")]))
        // "none" in [keys.zoomed] removes the zoomed binding, so the key falls back to [keys].
        XCTAssertEqual(resolve(map, "left", .zoomed), .actions([.previous]))
        XCTAssertEqual(resolve(map, "s", .zoomed), .actions([.panCenter]))
        XCTAssertEqual(resolve(map, "s"), .unbound)
        // Untouched defaults remain.
        XCTAssertEqual(resolve(map, "right"), .actions([.next]))
        XCTAssertEqual(map.sequences(for: .zoomToggle).map { KeyChord.spec(of: $0) }, ["space", "z"])
    }

    func testActionKeyedEntriesBindSeveralKeys() throws {
        let map = try config("""
        [keys]
        "nav.next" = ["n", "ctrl+f"]
        "file.trash" = "d d"
        "none" = ["tab", "b"]
        "exec:open -R {path}" = "ctrl+r"
        [keys.zoomed]
        "pan.left" = "a"
        """).keymap
        XCTAssertEqual(resolve(map, "n"), .actions([.next]))
        XCTAssertEqual(resolve(map, "ctrl+f"), .actions([.next]))
        XCTAssertEqual(resolve(map, "d"), .pending)
        XCTAssertEqual(resolve(map, "d d"), .actions([.trash]))
        XCTAssertEqual(resolve(map, "tab"), .unbound)
        XCTAssertEqual(resolve(map, "b"), .unbound)
        XCTAssertEqual(resolve(map, "ctrl+r"), .actions([.exec("open -R {path}")]))
        XCTAssertEqual(resolve(map, "a", .zoomed), .actions([.pan(.left)]))
        XCTAssertThrowsError(try config("[keys]\n\"nav.next\" = [\"n\", \"bogus\"]\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages, ["config.toml:2: \"bogus\": unknown key \"bogus\""])
        }
        XCTAssertThrowsError(try config("[keys]\n\"n\" = \"nav.next\"\n\"nav.prev\" = \"n\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages, ["config.toml:3: \"n\" is already bound on line 2"])
        }
        XCTAssertThrowsError(try config("[keys]\n\"file.move:keep\" = \"k\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages, ["config.toml:2: unknown slot \"keep\" (add it under [slots])"])
        }
        XCTAssertThrowsError(try config("[keys]\n\"k\" = \"file.copy_picks:selects\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages, ["config.toml:2: unknown slot \"selects\" (add it under [slots])"])
        }
        let picks = try config("[slots]\nselects = \"~/Selects\"\n[keys]\n\"k\" = \"file.copy_picks:selects\"\n").keymap
        XCTAssertEqual(resolve(picks, "k"), .actions([.copyPicks("selects")]))
        XCTAssertThrowsError(try config("[keys]\n\"k\" = \"file.move_rejects:rejects\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages, ["config.toml:2: unknown slot \"rejects\" (add it under [slots])"])
        }
        XCTAssertThrowsError(try config("[keys]\n\"k\" = \"file.move_reject:./_rejects\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).messages,
                           ["config.toml:2: unknown action \"file.move_reject:./_rejects\" (did you mean \"file.move_rejects\"?)"])
        }
        let rejects = try config("[keys]\n\"k\" = \"file.move_rejects:./_rejects\"\n\"j\" = \"file.trash_rejects\"\n").keymap
        XCTAssertEqual(resolve(rejects, "k"), .actions([.moveRejects("./_rejects")]))
        XCTAssertEqual(resolve(rejects, "j"), .actions([.trashRejects]))
    }

    /// `t` (the image list) is bound once, in the default layer: no other layer or context uses it, alone or to start a
    /// sequence (vim, auto-advance, the zoomed table, which falls back to it; `shift+t`, the thumbnail grid's, #115, is
    /// another key). It is generation 2, and the keymap of
    /// generation 1 leaves it free with every layer, so a full file of generation 1 gets it (docs/CONFIG.md › Later
    /// versions). The full file lists it once, and none of its examples uses it.
    func testTheImageListKeyIsFreeInEveryLayer() throws {
        let t = seq("t")
        let generationOne = Keymap.defaultBindings.filter { $0.generation == 1 }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(t, context: .normal), .actions([.imageList]), layer)
            XCTAssertEqual(map.resolve(t, context: .zoomed), .actions([.imageList]), layer)
            XCTAssertNil(map.bindings[.zoomed]?[t], layer)
            let others = map.bindings.values.flatMap { $0 }
                .filter { $0.value != [.imageList] && $0.key.contains(t[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertEqual(map.sequences(for: .imageList), [t], layer)
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(generationOne, vim: vim, autoAdvance: autoAdvance).leavesFree(t), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(t, context: .normal),
                           .actions([.imageList]), layer)
        }
        XCTAssertEqual(Keymap.build(defaults: false, vim: true, autoAdvance: false).resolve(t, context: .normal), .unbound)
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.imageList] }.map(\.generation), [2])
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"t\"").count, 2, "the full file names t once")
        XCTAssertTrue(full.contains("\n\"view.image_list\" = \"t\"\n"))
        XCTAssertEqual(try config(full).keymap.resolve(t, context: .normal), .actions([.imageList]))
    }

    /// `shift+t` (the thumbnail grid, #115), beside the list's `t`: bound once, in the default layer, for the zoomed context
    /// too, and free in every layer of the generations before it, so a full file of those gets it. The full file lists it
    /// once, in the View group.
    func testTheGridKeyIsFreeInEveryLayer() throws {
        let key = seq("shift+t")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.grid] })
        XCTAssertEqual(binding.keys, ["shift+t"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertEqual(binding.generation, 30)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.grid]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.grid]), layer)
            XCTAssertEqual(map.sequences(for: .grid), [key], layer)
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
        }
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"view.grid\"").count, 2, "the full file names it once")
        XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([.grid]))
    }

    /// `a` (auto-advance on and off, #101) is bound once, in the default layer: no other layer or context uses it, alone
    /// or to start a sequence (`shift+a`, the AF point zoom's, #117, is another key), and the keymaps of the generations
    /// before it leave it free, so a full file of those gets it (docs/CONFIG.md › Later versions). The full file lists it
    /// once.
    func testTheAutoAdvanceKeyIsFreeInEveryLayer() throws {
        let a = seq("a")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.autoAdvance] })
        XCTAssertEqual(binding.keys, ["a"])
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(a, context: .normal), .actions([.autoAdvance]), layer)
            XCTAssertEqual(map.resolve(a, context: .zoomed), .actions([.autoAdvance]), layer)
            let others = map.bindings.values.flatMap { $0 }
                .filter { $0.value != [.autoAdvance] && $0.key.contains(a[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(a), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(a, context: .normal),
                           .actions([.autoAdvance]), layer)
        }
        XCTAssertEqual(ConfigFile.defaultText.components(separatedBy: "\"a\"").count, 2, "the full file names a once")
        XCTAssertTrue(ConfigFile.defaultText.contains("\n\"meta.auto_advance\" = \"a\"\n"))
    }

    /// `shift+v` (the filter by the photo on screen's label, #98) is bound once, in the default layer: no other layer or
    /// context uses it, alone or to start a sequence, it is no culling key that auto-advance steps on from, and the
    /// keymaps of the generations before it leave it free, so a full file of those gets it. It came with generation 5
    /// (read from the binding: a renumbering is a change of it and of `ConfigFile.generation` alone). The full file
    /// lists it once, and none of its examples uses it.
    func testTheFilterKeyIsFreeInEveryLayer() throws {
        let key = seq("shift+v")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.filter("same")] })
        XCTAssertEqual(binding.keys, ["shift+v"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 4)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.filter("same")]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.filter("same")]), layer)
            XCTAssertNil(map.bindings[.zoomed]?[key], layer)
            let others = map.bindings.values.flatMap { $0 }
                .filter { $0.value != [.filter("same")] && $0.key.contains(key[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertEqual(map.sequences(for: .filter("same")), [key], layer)
            XCTAssertEqual(map.autoAdvance([.filter("same")], of: key, context: .normal, on: !autoAdvance), [.filter("same")])
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .normal),
                           .actions([.filter("same")]), layer)
        }
        // `v` stays the picks-only view's, and the other criteria of the filter have no key of their own.
        XCTAssertEqual(resolve(Keymap.default, "v"), .actions([.picksOnly]))
        let filterKeys = Keymap.defaultBindings.filter { binding in
            binding.actions.contains { if case .filter = $0 { return true } else { return false } }
        }
        XCTAssertEqual(filterKeys.map(\.keys), [["shift+v"]])
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"shift+v\"").count, 2, "the full file names shift+v once")
        XCTAssertTrue(full.contains("\n\"view.filter:same\" = \"shift+v\"\n"))
        XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([.filter("same")]))
    }

    /// `opt+down` and `opt+up` (the next and previous folder of the set, #120) are bound once each, in the default layer:
    /// no other layer or context uses them (vim, auto-advance, the zoomed table, where the arrows pan and fall back to
    /// these), and the keymaps of the generations before leave them free, so a full file of those gets them. They came
    /// after the filter's `shift+v`. The full file lists each once, in the Navigate group.
    func testTheFolderKeysAreFreeInEveryLayer() throws {
        for (spec, action) in [("opt+down", Action.nextFolder), ("opt+up", .previousFolder)] {
            let key = seq(spec)
            let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [action] })
            XCTAssertEqual(binding.keys, [spec])
            XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
            XCTAssertGreaterThan(binding.generation, 5)
            let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
            for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
                let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
                let layer = "\(spec), vim \(vim), auto-advance \(autoAdvance)"
                XCTAssertEqual(map.resolve(key, context: .normal), .actions([action]), layer)
                XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([action]), layer)
                XCTAssertNil(map.bindings[.zoomed]?[key], layer)
                let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [action] && $0.key.contains(key[0]) }
                XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
                XCTAssertEqual(map.sequences(for: action), [key], layer)
                XCTAssertTrue(map.conflicts().isEmpty, layer)
                XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
                XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .normal),
                               .actions([action]), layer)
            }
            XCTAssertEqual(ConfigFile.defaultText.components(separatedBy: "\"\(spec)\"").count, 2, "the full file names \(spec) once")
            XCTAssertTrue(ConfigFile.defaultText.contains("\n\"\(action.id)\" = \"\(spec)\"\n"))
        }
        XCTAssertEqual(Action(id: "nav.next_folder"), .nextFolder)
        XCTAssertEqual(Action(id: "nav.prev_folder"), .previousFolder)
        // The plain arrows keep navigating, and panning when zoomed in.
        XCTAssertEqual(resolve(Keymap.default, "down"), .actions([.next]))
        XCTAssertEqual(resolve(Keymap.default, "up", .zoomed), .actions([.pan(.up)]))
    }

    /// `cmd+shift+backspace` (every reject to the Trash, #109) is bound once, in the default layer: no other layer or
    /// context uses it, alone or to start a sequence, it is no culling key that auto-advance steps on from, and the keymaps
    /// of the generations before leave it free, so a full file of those gets it. It came with generation 7 (read from the
    /// binding), after the folder keys. ⌘⌫ stays the photo on screen's, and moving every reject has no key of its own.
    /// The full file lists it once, in the Files group.
    func testTheTrashRejectsKeyIsFreeInEveryLayer() throws {
        let key = seq("cmd+shift+backspace")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.trashRejects] })
        XCTAssertEqual(binding.keys, ["cmd+shift+backspace"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 6)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.trashRejects]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.trashRejects]), layer)
            XCTAssertNil(map.bindings[.zoomed]?[key], layer)
            let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.trashRejects] && $0.key.contains(key[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertEqual(map.sequences(for: .trashRejects), [key], layer)
            XCTAssertEqual(map.autoAdvance([.trashRejects], of: key, context: .normal, on: !autoAdvance), [.trashRejects])
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .normal),
                           .actions([.trashRejects]), layer)
        }
        XCTAssertEqual(resolve(Keymap.default, "cmd+backspace"), .actions([.trash]))
        XCTAssertFalse(Keymap.defaultBindings.contains { binding in
            binding.actions.contains { if case .moveRejects = $0 { return true } else { return false } }
        })
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"cmd+shift+backspace\"").count, 2, "the full file names it once")
        XCTAssertTrue(full.contains("\n\"file.trash\" = [\"cmd+backspace\", \"forwarddelete\"]\n"
                                    + "\"file.trash_rejects\" = \"cmd+shift+backspace\"\n"), "in the Files group")
        XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([.trashRejects]))
    }

    /// `j` (a RAW's RAW decode at 100 %, #97, FastRawViewer's J) is bound once, in the default layer, for the normal and
    /// the zoomed context alike, and the keymaps of the generations before leave it free, so a full file of those gets
    /// it; it came with generation 8 (read from the binding), after the trash-rejects key. The vim layer has its own `j`:
    /// on top of the built-in keymap (`defaults = true`) the vim layer's wins, under the full file the file's line wins in
    /// `[keys]` and the vim layer pans down when zoomed in (as with `k`). The full file lists it once, in the Zoom group.
    func testTheRAWKeyIsFreeButForTheVimLayer() throws {
        let j = seq("j")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.raw] })
        XCTAssertEqual(binding.keys, ["j"])
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 7)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for autoAdvance in [false, true] {
            let map = Keymap.build(defaults: true, vim: false, autoAdvance: autoAdvance)
            XCTAssertEqual(map.resolve(j, context: .normal), .actions([.raw]))
            XCTAssertEqual(map.resolve(j, context: .zoomed), .actions([.raw]), "at 100 % too")
            XCTAssertNil(map.bindings[.zoomed]?[j])
            let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.raw] && $0.key.contains(j[0]) }
            XCTAssertTrue(others.isEmpty, "\(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertTrue(map.conflicts().isEmpty)
            XCTAssertTrue(Keymap.build(earlier, vim: false, autoAdvance: autoAdvance).leavesFree(j))
            XCTAssertEqual(Keymap.written(vim: false, autoAdvance: autoAdvance).resolve(j, context: .normal), .actions([.raw]))
            XCTAssertEqual(Keymap.build(defaults: true, vim: true, autoAdvance: autoAdvance).resolve(j, context: .normal),
                           .actions([.next]))
            let written = Keymap.written(vim: true, autoAdvance: autoAdvance)
            XCTAssertEqual(written.resolve(j, context: .normal), .actions([.raw]))
            XCTAssertEqual(written.resolve(j, context: .zoomed), .actions([.pan(.down)]))
        }
        XCTAssertFalse(Keymap.build(earlier, vim: true, autoAdvance: false).leavesFree(j))
        XCTAssertEqual(Action(id: "view.raw"), .raw)
        XCTAssertEqual(ConfigFile.defaultText.components(separatedBy: "\"j\"").count, 2, "the full file names j once")
        XCTAssertTrue(ConfigFile.defaultText.contains("\n\"zoom.keep\" = \"shift+z\"\n\"view.raw\" = \"j\"\n"))
    }

    /// `'` (the pixel grid on and off, #112: the grid key of graphics apps) is bound once, in the default layer: no other
    /// layer or context uses it, alone, with a modifier or to start a sequence (vim, auto-advance, the zoomed table, which
    /// falls back to it), it is no culling key that auto-advance steps on from, and the keymaps of the generations before
    /// leave it free, so a full file of those gets it. It came with generation 9 (read from the binding), after the
    /// RAW decode's `j`. The full file lists it once, in the View group, and none of its examples uses it.
    func testThePixelGridKeyIsFreeInEveryLayer() throws {
        let key = seq("'")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.pixelGrid] })
        XCTAssertEqual(binding.keys, ["'"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 8)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.pixelGrid]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.pixelGrid]), layer)
            XCTAssertNil(map.bindings[.zoomed]?[key], layer)
            let others = map.bindings.values.flatMap { $0 }
                .filter { $0.value != [.pixelGrid] && $0.key.contains { $0.key == "'" } }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertEqual(map.sequences(for: .pixelGrid), [key], layer)
            XCTAssertEqual(map.autoAdvance([.pixelGrid], of: key, context: .normal, on: !autoAdvance), [.pixelGrid])
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .normal),
                           .actions([.pixelGrid]), layer)
        }
        XCTAssertEqual(Action(id: "view.pixel_grid"), .pixelGrid)
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"'\"").count, 2, "the full file names ' once")
        XCTAssertTrue(full.contains("\n\"view.image_list\" = \"t\"\n\"view.pixel_grid\" = \"'\"\n"), "in the View group")
        XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([.pixelGrid]))
    }

    /// `` ` `` (100 % while held, `zoom.hold`, #110; Preview's loupe key) is bound once, in the default layer, for the
    /// normal and the zoomed context alike; no keymap of an earlier generation uses it, nor does the vim layer, so a full
    /// file of those gets it, vim or not. It came with generation 11 (read from the binding), after the pixel grid's 9.
    /// ⌘` (the system's next window) stays free. The full file lists it once, in the Zoom group.
    func testTheHoldKeyIsFree() throws {
        let key = seq("`")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.zoomHold] })
        XCTAssertEqual(binding.keys, ["`"])
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 8)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for vim in [false, true] {
            for autoAdvance in [false, true] {
                let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
                XCTAssertEqual(map.resolve(key, context: .normal), .actions([.zoomHold]))
                XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.zoomHold]), "zoomed in too")
                XCTAssertEqual(map.resolve(seq("cmd+`"), context: .normal), .unbound)
                let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.zoomHold] && $0.key.contains(key[0]) }
                XCTAssertTrue(others.isEmpty, "\(others.map { KeyChord.spec(of: $0.key) })")
                XCTAssertTrue(map.conflicts().isEmpty)
                XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key))
                XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .zoomed),
                               .actions([.zoomHold]))
            }
        }
        XCTAssertEqual(Action(id: "zoom.hold"), .zoomHold)
        XCTAssertEqual(Action.zoomHold.id, "zoom.hold")
        XCTAssertEqual(ConfigFile.defaultText.components(separatedBy: "\"`\"").count, 2, "the full file names ` once")
        XCTAssertTrue(ConfigFile.defaultText.contains("\n\"view.raw\" = \"j\"\n\"zoom.hold\" = \"`\"\n"))
    }

    /// The AF point zoom's `shift+a` (#117) is free in every layer (vim, auto-advance, the zoomed table, which falls back
    /// to it) and in the keymaps of the generations before, so a full file of those gets it; `a` stays auto-advance.
    func testTheAFPointZoomKeyIsFreeInEveryLayer() throws {
        let key = seq("shift+a")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.zoomAFPoint] })
        XCTAssertEqual(binding.keys, ["shift+a"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.zoomAFPoint]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.zoomAFPoint]), layer)
            let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.zoomAFPoint] && $0.key.contains(key[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
        }
        XCTAssertEqual(resolve(Keymap.default, "a"), .actions([.autoAdvance]))
        XCTAssertEqual(ConfigFile.defaultText.components(separatedBy: "\"shift+a\"").count, 2, "the full file names it once")
    }

    /// `shift+f` (the face zoom, #105) is bound once, in the default layer: no other layer or context uses it, alone or to
    /// start a sequence (vim, auto-advance, the zoomed table, which falls back to it, so that it goes on to the next face),
    /// it is no culling key, and the keymaps of the generations before leave it free, so a full file of those gets it.
    /// It came after the pixel grid's `'` (read from the binding). `f` stays full screen. The full file lists it once, in
    /// the Zoom group.
    func testTheFaceZoomKeyIsFreeInEveryLayer() throws {
        let key = seq("shift+f")
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.zoomFace] })
        XCTAssertEqual(binding.keys, ["shift+f"])
        XCTAssertEqual(binding.context, .normal)
        XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
        XCTAssertGreaterThan(binding.generation, 9)
        let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
            let layer = "vim \(vim), auto-advance \(autoAdvance)"
            XCTAssertEqual(map.resolve(key, context: .normal), .actions([.zoomFace]), layer)
            XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.zoomFace]), layer)
            XCTAssertNil(map.bindings[.zoomed]?[key], layer)
            let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.zoomFace] && $0.key.contains(key[0]) }
            XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
            XCTAssertEqual(map.sequences(for: .zoomFace), [key], layer)
            XCTAssertEqual(map.autoAdvance([.zoomFace], of: key, context: .normal, on: !autoAdvance), [.zoomFace])
            XCTAssertTrue(map.conflicts().isEmpty, layer)
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
            XCTAssertEqual(Keymap.written(vim: vim, autoAdvance: autoAdvance).resolve(key, context: .normal),
                           .actions([.zoomFace]), layer)
        }
        XCTAssertEqual(resolve(Keymap.default, "f"), .actions([.fullscreen]))
        let full = ConfigFile.defaultText
        XCTAssertEqual(full.components(separatedBy: "\"shift+f\"").count, 2, "the full file names shift+f once")
        XCTAssertTrue(full.contains("\n\"zoom.hold\" = \"`\"\n\"zoom.face\" = \"shift+f\"\n"), "in the Zoom group")
        XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([.zoomFace]))
    }

    /// The bursts' keys (#106: `opt+right` / `opt+left` beside the folders' `opt+down` / `opt+up`, `shift+b` for the burst
    /// view) are bound once each, in the default layer: no other layer or context uses them, alone or to start a sequence
    /// (vim, auto-advance, the zoomed table, which falls back to them), they are no culling keys, and the keymaps of the
    /// generations before leave them free, so a full file of those gets them. The full file lists each once.
    func testTheBurstKeysAreFreeInEveryLayer() throws {
        let bound: [(key: String, action: Action)] = [("opt+right", .nextBurst), ("opt+left", .previousBurst),
                                                      ("shift+b", .bursts)]
        let full = ConfigFile.defaultText
        for (spec, action) in bound {
            let key = seq(spec)
            let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [action] })
            XCTAssertEqual(binding.keys, [spec])
            XCTAssertEqual(binding.context, .normal)
            XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
            XCTAssertGreaterThan(binding.generation, 11)
            let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
            for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
                let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
                let layer = "\(spec), vim \(vim), auto-advance \(autoAdvance)"
                XCTAssertEqual(map.resolve(key, context: .normal), .actions([action]), layer)
                XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([action]), layer)
                let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [action] && $0.key.first == key[0] }
                XCTAssertTrue(others.isEmpty, "\(layer): \(others.map { KeyChord.spec(of: $0.key) })")
                XCTAssertEqual(map.sequences(for: action), [key], layer)
                XCTAssertEqual(map.autoAdvance([action], of: key, context: .normal, on: !autoAdvance), [action])
                XCTAssertTrue(map.conflicts().isEmpty, layer)
                XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key), layer)
            }
            XCTAssertEqual(Action(id: action.id), action)
            XCTAssertEqual(full.components(separatedBy: "= \"\(spec)\"").count, 2, "the full file names \(spec) once")
            XCTAssertEqual(try config(full).keymap.resolve(key, context: .normal), .actions([action]))
        }
    }

    /// Auto-advance turned on or off for the session gives a plain rating, label or flag key its step, or takes it away;
    /// Compare's `shift+s` and `shift+d` (`view.compare:2` and `view.compare:4`, #104) are bound once, in
    /// the default layer, for the normal and the zoomed context alike; no keymap of an earlier generation uses them, nor
    /// does the vim layer, so a full file of those gets them, vim or not. They came with generation 15 (read from the
    /// bindings), after 100 % while held's 11. The ids take 2 and 4 only.
    func testTheCompareKeysAreFree() throws {
        for (spec, panes) in [("shift+s", 2), ("shift+d", 4)] {
            let key = seq(spec)
            let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.compare(panes)] })
            XCTAssertEqual(binding.keys, [spec])
            XCTAssertLessThanOrEqual(binding.generation, ConfigFile.generation)
            XCTAssertGreaterThan(binding.generation, 11)
            let earlier = Keymap.defaultBindings.filter { $0.generation < binding.generation }
            for vim in [false, true] {
                for autoAdvance in [false, true] {
                    let map = Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance)
                    XCTAssertEqual(map.resolve(key, context: .normal), .actions([.compare(panes)]))
                    XCTAssertEqual(map.resolve(key, context: .zoomed), .actions([.compare(panes)]), "zoomed in too")
                    let others = map.bindings.values.flatMap { $0 }.filter { $0.value != [.compare(panes)] && $0.key.contains(key[0]) }
                    XCTAssertTrue(others.isEmpty, "\(others.map { KeyChord.spec(of: $0.key) })")
                    XCTAssertTrue(map.conflicts().isEmpty)
                    XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(key))
                }
            }
            XCTAssertEqual(Action(id: "view.compare:\(panes)"), .compare(panes))
            XCTAssertEqual(Action.compare(panes).id, "view.compare:\(panes)")
        }
        for id in ["view.compare", "view.compare:1", "view.compare:3", "view.compare:x"] { XCTAssertNil(Action(id: id), id) }
        XCTAssertTrue(ConfigFile.defaultText.contains("\n\"view.compare:2\" = \"shift+s\"\n\"view.compare:4\" = \"shift+d\"\n"))
    }

    /// Auto-advance turned on or off for the session gives a plain rating, label or flag key its step, or takes it away;
    /// every other key (shift+key, a moved culling action, navigation) runs what the keymap says.
    func testTheSessionAutoAdvanceChangesOnlyThePlainCullingKeys() throws {
        let off = Keymap.default, on = Keymap.build(defaults: true, vim: false, autoAdvance: true)
        func run(_ map: Keymap, _ spec: String, _ enabled: Bool, _ context: KeyContext = .normal) -> [Action] {
            guard case .actions(let actions) = map.resolve(seq(spec), context: context) else { return [] }
            return map.autoAdvance(actions, of: seq(spec), context: context, on: enabled)
        }
        for spec in ["0", "3", "6", "9", "p", "x", "u"] {
            let mark = try XCTUnwrap(off.bindings[.normal]?[seq(spec)]?.first)
            for context in [KeyContext.normal, .zoomed] {
                XCTAssertEqual(run(off, spec, true, context), [mark, .next], spec)
                XCTAssertEqual(run(on, spec, false, context), [mark], spec)
                XCTAssertEqual(run(off, spec, false, context), [mark], spec)
                XCTAssertEqual(run(on, spec, true, context), [mark, .next], spec)
            }
        }
        for map in [off, on] {
            for enabled in [false, true] {
                XCTAssertEqual(run(map, "shift+x", enabled), [.flag("reject"), .next])
                XCTAssertEqual(run(map, "right", enabled), [.next])
                XCTAssertEqual(run(map, "a", enabled), [.autoAdvance])
            }
        }
        // A culling action on another key, or another action on a culling key, is not a culling key.
        XCTAssertEqual(off.autoAdvance([.rate(3)], of: seq("s"), context: .normal, on: true), [.rate(3)])
        XCTAssertEqual(off.autoAdvance([.zoomFit], of: seq("3"), context: .normal, on: true), [.zoomFit])
        XCTAssertEqual(on.autoAdvance([.rate(3), .zoomFit], of: seq("3"), context: .normal, on: false),
                       [.rate(3), .zoomFit])
        XCTAssertTrue(off.autoAdvanceExempt.isEmpty && on.autoAdvanceExempt.isEmpty)
    }

    /// `meta.auto_advance` makes every key run what it would with the config's other `[rating] auto_advance`: for the
    /// built-in keymap, for a file of overrides (its own keys stay as they are either way), for the full file Peekaboo
    /// writes with a list of the user's that ends in `nav.next` (it keeps its step either way), with the built-in
    /// keymap under it or not, and for an older full file; in both contexts.
    func testTheSessionAutoAdvanceDoesWhatTheSettingDoes() throws {
        func line(_ text: String) -> String { text.replacingOccurrences(of: "'", with: "\"") + "\n" }
        let full = ConfigFile.defaultText
            .replacingOccurrences(of: "auto_advance = false", with: "auto_advance = AUTO")
            .replacingOccurrences(of: line("'meta.label:blue' = '9'"), with: line("'9' = ['meta.label:purple', 'nav.next']"))
            .replacingOccurrences(of: line("'meta.rate:3' = '3'"), with: line("'meta.rate:3' = 's'") + line("'3' = 'zoom.fit'"))
            .replacingOccurrences(of: "[keys.zoomed]", with: "[keys.zoomed]\n" + line("'5' = 'meta.rate:4'"))
        XCTAssertEqual(full.components(separatedBy: "AUTO").count, 2)
        for edited in ["'9' = [", "'3' = 'zoom.fit'", "'5' = 'meta.rate:4'"] {
            XCTAssertTrue(full.contains(edited.replacingOccurrences(of: "'", with: "\"")), edited)
        }
        let overrides = """
        [rating]
        auto_advance = AUTO
        [keys]
        "9" = "meta.label:purple"
        "8" = ["meta.label:green", "nav.next"]
        "s" = "meta.rate:3"
        "x" = "file.trash"
        [keys.zoomed]
        "3" = "meta.rate:3"

        """
        let generation = "generation = \(ConfigFile.generation)"
        let files = [
            ("the built-in keymap", "[rating]\nauto_advance = AUTO\n"),
            ("a file of overrides", overrides),
            ("an older file of overrides with a generation", overrides + "[keymap]\ngeneration = 1\n"),
            ("the full file", full),
            ("the full file over the built-in keymap",
             full.replacingOccurrences(of: "defaults = false", with: "defaults = true")),
            ("the full file of generation 1", full.replacingOccurrences(of: generation, with: "generation = 1")),
        ]
        for (name, text) in files {
            let off = try config(text.replacingOccurrences(of: "AUTO", with: "false")).keymap
            let on = try config(text.replacingOccurrences(of: "AUTO", with: "true")).keymap
            let sequences = Set([off, on].flatMap { $0.bindings.values.flatMap(\.keys) })
            XCTAssertGreaterThan(sequences.count, 60, name)
            for sequence in sequences {
                for context in [KeyContext.normal, .zoomed] {
                    let spec = "\(name): \(KeyChord.spec(of: sequence)), \(context)"
                    let withOff = off.resolve(sequence, context: context)
                    let withOn = on.resolve(sequence, context: context)
                    guard case .actions(let actionsOff) = withOff, case .actions(let actionsOn) = withOn else {
                        XCTAssertEqual(withOff, withOn, spec)
                        continue
                    }
                    XCTAssertEqual(off.autoAdvance(actionsOff, of: sequence, context: context, on: true), actionsOn,
                                   spec)
                    XCTAssertEqual(on.autoAdvance(actionsOn, of: sequence, context: context, on: false), actionsOff,
                                   spec)
                }
            }
        }
        // The cases of the review: an override's own key never advances; the user's list always does.
        let override = try config(overrides.replacingOccurrences(of: "AUTO", with: "false")).keymap
        XCTAssertEqual(override.autoAdvance([.label("purple")], of: seq("9"), context: .normal, on: true),
                       [.label("purple")])
        let list = try config(full.replacingOccurrences(of: "AUTO", with: "true")).keymap
        XCTAssertEqual(list.resolve(seq("9"), context: .normal), .actions([.label("purple"), .next]))
        XCTAssertEqual(list.autoAdvance([.label("purple"), .next], of: seq("9"), context: .normal, on: false),
                       [.label("purple"), .next])
        XCTAssertEqual(list.autoAdvanceExempt, [seq("9")])
        // The file Peekaboo writes, with auto-advance off, needs no exemptions: nothing more is built at launch.
        XCTAssertTrue(try config(ConfigFile.defaultText).keymap.autoAdvanceExempt.isEmpty)
    }

    func testDefaultsOffStartsEmpty() throws {
        let map = try config("[keymap]\ndefaults = false\n[keys]\n\"n\" = \"nav.next\"\n").keymap
        XCTAssertEqual(resolve(map, "n"), .actions([.next]))
        XCTAssertEqual(resolve(map, "right"), .unbound)
        XCTAssertEqual(resolve(map, "left", .zoomed), .unbound)
    }

    func testAutoAdvance() throws {
        let map = try config("[rating]\nauto_advance = true\n").keymap
        XCTAssertEqual(resolve(map, "4"), .actions([.rate(4), .next]))
        XCTAssertEqual(resolve(map, "p"), .actions([.flag("pick"), .next]))
        XCTAssertEqual(resolve(map, "shift+4"), .actions([.rate(4), .next]))
    }

    func testSequencePrefixConflictsAreErrors() {
        XCTAssertThrowsError(try config("[keys]\n\"z z\" = \"zoom.fit\"\n")) { error in
            let error = error as! ConfigError
            XCTAssertEqual(error.errors.first?.line, 2)
            XCTAssertTrue(error.description.contains("\"z z\" conflicts with \"z\""), error.description)
        }
        // Unbinding the prefix resolves it.
        XCTAssertNoThrow(try config("[keys]\n\"z\" = \"none\"\n\"z z\" = \"zoom.fit\"\n"))
        XCTAssertThrowsError(try config("[keymap]\nvim = true\n[keys.zoomed]\n\"g\" = \"pan.center\"\n")) { error in
            XCTAssertEqual((error as! ConfigError).errors.first?.line, 4)
        }
    }

    func testResolveIsCheap() throws {
        let map = try config("[keymap]\nvim = true\n").keymap
        let hit = seq("shift+3"), miss = seq("ctrl+opt+f19"), prefix = seq("g")
        let started = Trace.now()
        for _ in 0..<10_000 {
            _ = map.resolve(hit, context: .zoomed)
            _ = map.resolve(miss, context: .zoomed)
            _ = map.resolve(prefix, context: .normal)
        }
        let perCall = Trace.ms(since: started) * 1000 / 30_000
        print("Keymap.resolve: \(String(format: "%.2f", perCall)) µs per call (hit, miss and prefix mixed)")
        XCTAssertLessThan(perCall, 100)
    }

    func testResolveTreatsStoredNoneAsUnbound() {
        var map = Keymap.default
        map.bindings[.zoomed]?[seq("space")] = [.none]
        XCTAssertEqual(resolve(map, "space", .zoomed), .unbound)
        XCTAssertEqual(resolve(map, "space"), .actions([.next]))
    }
}
