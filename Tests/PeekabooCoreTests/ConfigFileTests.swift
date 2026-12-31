import XCTest
@testable import PeekabooCore

/// The config.toml Peekaboo writes (every setting active at its default, the whole keymap), its generations, and the
/// upgrade of the files earlier versions wrote. Files are temporary copies only: never the user's config.
final class ConfigFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-config-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func seq(_ spec: String) -> [KeyChord] { KeyChord.sequence(spec: spec)! }

    /// The lines an upgrade appended to `[keys]` of a full file: those after its last default line
    /// (`"app.open" = "cmd+o"`), in the order of the default groups, up to the examples.
    private func appendedKeys(_ upgraded: String) -> [String] {
        guard let open = upgraded.range(of: "\"app.open\" = \"cmd+o\"\n") else { return [] }
        return Array(upgraded[open.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { !$0.isEmpty && !$0.hasPrefix("#") }.map(String.init))
    }

    /// Every binding of a keymap, one sorted line each (`zoomed shift+left = pan.edge:left`), for readable diffs.
    private func lines(_ keymap: Keymap) -> [String] {
        [KeyContext.normal, .zoomed].flatMap { context in
            (keymap.bindings[context] ?? [:]).map { "\(context) \(KeyChord.spec(of: $0.key)) = \($0.value.map(\.id).joined(separator: ", "))" }
        }.sorted()
    }

    // MARK: The full file

    /// The issue's test: the written file parses to exactly the built-in configuration (`keymap.defaults` says the
    /// file lists the keymap) and exactly the built-in keymap, in both contexts.
    func testTheFullFileIsTheBuiltInConfiguration() throws {
        let (config, warnings) = try AppConfig.parse(toml: ConfigFile.defaultText)
        XCTAssertEqual(warnings, [])
        XCTAssertFalse(config.keymapDefaults, "the file is the whole keymap")
        var expected = AppConfig.default
        expected.keymapDefaults = false
        XCTAssertEqual(config, expected)
        XCTAssertEqual(lines(config.keymap), lines(Keymap.default))
        XCTAssertEqual(config.keymap.bindings[.normal], Keymap.default.bindings[.normal])
        XCTAssertEqual(config.keymap.bindings[.zoomed], Keymap.default.bindings[.zoomed])
        XCTAssertEqual(config.keymap, Keymap.default)
        XCTAssertEqual(try AppConfig.read(toml: ConfigFile.defaultText).generation, ConfigFile.generation)
        XCTAssertNoThrow(try AppConfig(toml: ConfigFile.defaultText), "strict parsing too")
    }

    /// Every setting is written, active (not commented out), with its comment; `[keymap]` says how to read the keys.
    func testEverySettingIsActive() throws {
        let document = try TOMLDocument(parsing: ConfigFile.defaultText)
        for setting in ConfigFile.settings {
            let entry = try XCTUnwrap(document.entries.first { $0.path == setting.path }, setting.path.joined(separator: "."))
            XCTAssertEqual(entry.value, setting.value(.default), setting.key)
            let line = ConfigFile.defaultText.split(separator: "\n").first { $0.hasPrefix(setting.key + " = ") && $0.contains("# " + setting.comment) }
            XCTAssertNotNil(line, "\(setting.key) has its comment")
        }
        XCTAssertEqual(document.value(["keymap", "defaults"]), .bool(false))
        XCTAssertEqual(document.value(["keymap", "generation"]), .integer(ConfigFile.generation))
        // The keys the parser reads as settings are exactly these (plus the two that describe the file).
        let settingPaths = Set(ConfigFile.settings.map(\.path) + [["keymap", "defaults"], ["keymap", "generation"]])
        let written = Set(document.entries.map(\.path).filter { !["keys", "slots", "apps"].contains($0[0]) })
        XCTAssertEqual(written, settingPaths)
        // Planned settings are named in prose only: nothing unknown is active.
        XCTAssertEqual(try AppConfig.parse(toml: ConfigFile.defaultText).warnings, [])
    }

    /// `Setting.value` is the inverse of the parser: a config with every setting changed, written, reads back the same.
    func testEverySettingRoundTrips() throws {
        var changed = AppConfig.default
        changed.background = "checker"
        changed.keepZoom = true
        changed.zoomStep = 1.5
        changed.refineDelayMs = 250
        changed.resume = false
        changed.pixelGrid = false
        changed.resampleFilter = .crisp
        changed.sharpness = -0.5
        changed.antiRinging = false
        changed.faceZoom = false
        changed.exposureBoost = 2.5
        changed.fullscreen = .native
        changed.avoidNotch = false
        changed.hud = .full
        changed.cacheBudgetMB = 2048
        changed.ratingStorage = .none
        changed.starCharacter = "*"
        changed.autoAdvance = true
        changed.cullTarget = 40
        changed.cullMinRating = 4
        changed.burstGap = 0.5
        changed.slideshowInterval = 5.5
        changed.slideshowLoop = false
        changed.slideshowShuffle = true
        changed.decodeHDR = true
        changed.fastPath = false
        changed.embeddedJPEG = false
        changed.trace = true
        changed.updates = AppConfig.Updates(check: false, autoInstall: false)
        changed.importTo = "/Volumes/Shoots/2026"
        changed.importFolder = ""
        changed.importBackup = "/Volumes/Backup/2026"
        changed.importOpenOnCard = true
        changed.vimKeys = true
        let read = try AppConfig(toml: ConfigFile.text(settings: changed))
        var expected = changed
        expected.keymapDefaults = false
        expected.keymap = read.keymap
        XCTAssertEqual(read, expected)
        XCTAssertEqual(read.keymap, Keymap.written(vim: true, autoAdvance: true))
        // Every field of AppConfig (and of its [updates]) is a setting of the file, but the keymap, the slots, the apps
        // and keymapDefaults.
        let fields = Mirror(reflecting: AppConfig.default).children.count - 1 + Mirror(reflecting: AppConfig.default.updates).children.count
        XCTAssertEqual(fields, ConfigFile.settings.count + 4, "a new AppConfig field needs a ConfigFile.Setting")
    }

    /// The examples (slots, apps, more keys, "none") are comments; each is valid with the others uncommented, and none
    /// takes a key of the default keymap.
    func testTheExamplesAreValidWhenUncommented() throws {
        var uncommented = 0
        let edited = ConfigFile.defaultText.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.hasPrefix("# "), let entry = try? TOMLDocument(parsing: String(line.dropFirst(2))),
                  entry.entries.count == 1, entry.tables.isEmpty else { return String(line) }
            uncommented += 1
            return String(line.dropFirst(2))
        }
        XCTAssertEqual(uncommented, 13, "4 slots, 2 apps, 6 more keys, 1 zoomed key: \(edited)")
        let (config, warnings) = try AppConfig.parse(toml: edited.joined(separator: "\n"))
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(config.slots.count, 4)
        XCTAssertEqual(config.apps["preview"], "com.apple.Preview")
        XCTAssertEqual(config.keymap.resolve(seq("s"), context: .normal), .actions([.move("keep")]))
        XCTAssertEqual(config.keymap.resolve(seq("ctrl+x p"), context: .normal), .actions([.exec("open -a 'Pixelmator Pro' {path}")]))
        XCTAssertEqual(config.keymap.resolve(seq("ctrl+x w"), context: .normal), .actions([.export("size=2048 to=./Web")]))
        XCTAssertEqual(config.keymap.resolve(seq("space"), context: .zoomed), .actions([.pan(.down)]))
        // Apart from the example keys, the keymap is still the default one.
        var keymap = config.keymap
        for spec in ["s", "o", "ctrl+x o", "ctrl+x p", "ctrl+x w"] { keymap.bind(seq(spec), to: [.none]) }
        keymap.bind(seq("space"), to: [.none], context: .zoomed)
        XCTAssertEqual(lines(keymap), lines(Keymap.default))
    }

    /// The file and the code's default layer are one table: `Keymap.default` is built from the groups the file lists.
    func testTheGroupsAreTheDefaultKeymap() throws {
        var keymap = Keymap.empty
        var seen = Set<String>()
        for binding in Keymap.defaultBindings {
            for (key, sequence) in zip(binding.keys, binding.sequences) {
                XCTAssertTrue(seen.insert("\(binding.context) \(KeyChord.spec(of: sequence))").inserted, "\(key) is bound twice")
                keymap.bind(sequence, to: binding.actions, context: binding.context)
            }
        }
        XCTAssertEqual(keymap, Keymap.default)
        // Each group is of one context, and [keys.zoomed] lists exactly the zoomed ones.
        for group in Keymap.defaultGroups { XCTAssertEqual(Set(group.bindings.map(\.context)).count, 1, group.title) }
        XCTAssertEqual(try AppConfig(toml: "[keymap]\ndefaults = false\n" + ConfigFile.keysText()).keymap, Keymap.default)
    }

    /// Generation 1 is the keymap and the settings of the first full file, frozen: a default binding or a setting added
    /// later gets the next generation (`.since(2)`, `Setting(…, generation: 2)`) and `ConfigFile.generation` is raised,
    /// so that full files written before get it appended (docs/CONFIG.md › Later versions). #93's new view action, for
    /// one: `n(.newAction, "x").since(2)` in its group, and `ConfigFile.generation = 2`.
    func testGenerationOneIsFrozen() throws {
        XCTAssertEqual(ConfigFile.generation, ConfigSchema.current.generation, "ConfigFile.generation is the newest generation")
        let generationOne = Keymap.defaultBindings.filter { $0.generation == 1 }.flatMap { binding in
            binding.keys.map { "\(binding.context == .normal ? "" : "zoomed ")\($0) = \(binding.actions.map(\.id).joined(separator: ", "))" }
        }
        XCTAssertEqual(generationOne, Self.generationOneKeys, "a default binding of a new action needs .since(\(ConfigFile.generation + 1))")
        XCTAssertEqual(ConfigFile.settings.filter { $0.generation == 1 }.map { "\($0.table).\($0.key)" }, [
            "view.background", "view.keep_zoom", "view.zoom_step", "view.refine_delay_ms", "fullscreen.mode",
            "fullscreen.avoid_notch", "hud.mode", "cache.memory_mb", "rating.storage", "rating.star", "rating.auto_advance",
            "decode.hdr", "decode.fast_path", "debug.trace", "updates.check", "updates.auto_install", "keymap.vim",
        ], "a new setting needs generation \(ConfigFile.generation + 1)")
        for binding in Keymap.defaultBindings { XCTAssertTrue((1...ConfigFile.generation).contains(binding.generation)) }
        for setting in ConfigFile.settings { XCTAssertTrue((1...ConfigFile.generation).contains(setting.generation)) }
    }

    /// The default keymap of generation 1, as config.toml lists it.
    private static let generationOneKeys = [
        "right = nav.next", "down = nav.next", "space = nav.next", "pagedown = nav.next",
        "left = nav.prev", "up = nav.prev", "shift+space = nav.prev", "backspace = nav.prev", "pageup = nav.prev",
        "home = nav.first", "cmd+up = nav.first", "end = nav.last", "cmd+down = nav.last",
        "[ = nav.jump:-10", "] = nav.jump:+10",
        "z = zoom.toggle", "cmd+0 = zoom.fit", "cmd+9 = zoom.fit", "cmd+1 = zoom.actual", "cmd+2 = zoom.set:2",
        "cmd+4 = zoom.set:4", "cmd+shift+0 = zoom.fill", "= = zoom.in", "+ = zoom.in", "cmd+= = zoom.in",
        "cmd+shift+= = zoom.in", "- = zoom.out", "cmd+- = zoom.out", "shift+z = zoom.keep",
        "f = view.fullscreen", "return = view.fullscreen", "ctrl+cmd+f = view.fullscreen", "esc = app.escape",
        "i = view.hud", "tab = view.hud_hide", "b = view.background", "r = view.rotate_cw", "cmd+r = view.rotate_cw",
        "> = view.rotate_cw", "shift+r = view.rotate_ccw", "cmd+l = view.rotate_ccw", "< = view.rotate_ccw",
        "| = view.flip_h", "_ = view.flip_v",
        "k = view.play_pause", ". = view.frame_next", ", = view.frame_prev",
        "cmd+backspace = file.trash", "forwarddelete = file.trash", "cmd+z = app.undo", "cmd+shift+z = app.redo",
        "m = file.move:ask", "c = file.copy:ask", "cmd+shift+r = file.reveal", "cmd+c = file.copy_image",
        "opt+cmd+c = file.copy_path", "e = file.open_with:editor", "shift+e = file.open_with_chooser",
    ] + (1...9).flatMap { ["opt+\($0) = file.move:\($0)", "opt+shift+\($0) = file.copy:\($0)"] } + [
        "0 = meta.rate:0", "1 = meta.rate:1", "2 = meta.rate:2", "3 = meta.rate:3", "4 = meta.rate:4", "5 = meta.rate:5",
        "6 = meta.label:red", "7 = meta.label:yellow", "8 = meta.label:green", "9 = meta.label:blue",
        "p = meta.flag:pick", "x = meta.flag:reject", "u = meta.flag:none",
        "shift+0 = meta.rate:0, nav.next", "shift+1 = meta.rate:1, nav.next", "shift+2 = meta.rate:2, nav.next",
        "shift+3 = meta.rate:3, nav.next", "shift+4 = meta.rate:4, nav.next", "shift+5 = meta.rate:5, nav.next",
        "shift+6 = meta.label:red, nav.next", "shift+7 = meta.label:yellow, nav.next", "shift+8 = meta.label:green, nav.next",
        "shift+9 = meta.label:blue, nav.next", "shift+p = meta.flag:pick, nav.next", "shift+x = meta.flag:reject, nav.next",
        "shift+u = meta.flag:none, nav.next",
        "v = view.picks_only", "shift+c = file.copy_picks:ask",
        "cmd+, = app.config", "? = view.help", "cmd+/ = view.help", "cmd+w = app.close", "q = app.close",
        "cmd+q = app.quit", "cmd+o = app.open",
        "zoomed left = pan.left", "zoomed right = pan.right", "zoomed up = pan.up", "zoomed down = pan.down",
        "zoomed shift+left = pan.edge:left", "zoomed shift+right = pan.edge:right", "zoomed shift+up = pan.edge:top",
        "zoomed shift+down = pan.edge:bottom",
    ]

    // MARK: Reading a file that lists the keymap

    /// Deleting a line unbinds its keys, changing a key moves the binding: nothing comes back from the code.
    func testTheFileIsTheWholeKeymap() throws {
        let deleted = ConfigFile.defaultText.replacingOccurrences(of: "\"view.hud_hide\" = \"tab\"\n", with: "")
        XCTAssertNotEqual(deleted, ConfigFile.defaultText)
        XCTAssertEqual(try AppConfig(toml: deleted).keymap.resolve(seq("tab"), context: .normal), .unbound)
        let moved = ConfigFile.defaultText.replacingOccurrences(of: "\"view.fullscreen\" = [\"f\",", with: "\"view.fullscreen\" = [\"g\",")
        let keymap = try AppConfig(toml: moved).keymap
        XCTAssertEqual(keymap.resolve(seq("f"), context: .normal), .unbound)
        XCTAssertEqual(keymap.resolve(seq("g"), context: .normal), .actions([.fullscreen]))
        let zoomed = ConfigFile.defaultText.replacingOccurrences(of: "\"pan.left\" = \"left\"\n", with: "")
        XCTAssertEqual(try AppConfig(toml: zoomed).keymap.resolve(seq("left"), context: .zoomed), .actions([.previous]),
                       "a zoomed key the file no longer binds falls back to [keys]")
    }

    /// `vim = true` adds the vim layer on the keys the file leaves free: the file's `k` (play / pause) stays.
    func testTheVimLayerGoesUnderTheFile() throws {
        let text = ConfigFile.defaultText.replacingOccurrences(of: "vim = false ", with: "vim = true  ")
        let keymap = try AppConfig(toml: text).keymap
        XCTAssertEqual(keymap, Keymap.written(vim: true, autoAdvance: false))
        XCTAssertEqual(keymap.resolve(seq("k"), context: .normal), .actions([.playPause]), "the file's line wins")
        XCTAssertEqual(keymap.resolve(seq("h"), context: .normal), .actions([.previous]))
        XCTAssertEqual(keymap.resolve(seq("g g"), context: .normal), .actions([.first]))
        XCTAssertEqual(keymap.resolve(seq("k"), context: .zoomed), .actions([.pan(.up)]))
        XCTAssertEqual(keymap.resolve(seq("j"), context: .normal), .actions([.raw]), "and so does the RAW decode's")
        XCTAssertTrue(keymap.conflicts().isEmpty)
        // Everything else is the vim layer on the default keymap.
        var builtIn = Keymap.build(defaults: true, vim: true, autoAdvance: false)
        builtIn.bind(seq("k"), to: [.playPause])
        builtIn.bind(seq("j"), to: [.raw])
        XCTAssertEqual(lines(keymap), lines(builtIn))
        // Deleting the line gives k to the vim layer; "none" removes a vim key.
        let free = text.replacingOccurrences(of: "\"view.play_pause\" = \"k\"\n", with: "")
            .replacingOccurrences(of: "# \"d d\" = \"none\"", with: "\"d d\" = \"none\"")
        let freed = try AppConfig(toml: free).keymap
        XCTAssertEqual(freed.resolve(seq("k"), context: .normal), .actions([.previous]))
        XCTAssertEqual(freed.resolve(seq("d d"), context: .normal), .unbound)
    }

    /// `auto_advance = true` makes the file's plain rating, label and flag keys advance, as it does the built-in ones.
    func testAutoAdvanceAppliesToTheFilesCullingKeys() throws {
        let text = ConfigFile.defaultText.replacingOccurrences(of: "auto_advance = false ", with: "auto_advance = true  ")
        let keymap = try AppConfig(toml: text).keymap
        XCTAssertEqual(keymap, Keymap.build(defaults: true, vim: false, autoAdvance: true))
        XCTAssertEqual(keymap, Keymap.written(vim: false, autoAdvance: true))
        XCTAssertEqual(keymap.resolve(seq("3"), context: .normal), .actions([.rate(3), .next]))
        XCTAssertEqual(keymap.resolve(seq("shift+3"), context: .normal), .actions([.rate(3), .next]))
        // A culling key moved to another key does not advance; another action on a culling key does.
        let moved = text.replacingOccurrences(of: "\"meta.rate:3\" = \"3\"", with: "\"meta.rate:3\" = \"s\"")
            .replacingOccurrences(of: "\"meta.label:blue\" = \"9\"", with: "\"meta.label:purple\" = \"9\"")
        let movedKeymap = try AppConfig(toml: moved).keymap
        XCTAssertEqual(movedKeymap.resolve(seq("s"), context: .normal), .actions([.rate(3)]))
        XCTAssertEqual(movedKeymap.resolve(seq("9"), context: .normal), .actions([.label("purple"), .next]))
        // An older file (the built-in keymap, its entries on top) is read as before: its own entries do not advance.
        let old = try AppConfig(toml: "[rating]\nauto_advance = true\n[keys]\n\"9\" = \"meta.label:purple\"\n").keymap
        XCTAssertEqual(old.resolve(seq("9"), context: .normal), .actions([.label("purple")]))
        XCTAssertEqual(old.resolve(seq("3"), context: .normal), .actions([.rate(3), .next]))
    }

    /// With the built-in keymap under the full file too (`defaults = true`: Settings' "Add built-in shortcuts config.toml
    /// does not list", or the line deleted), its culling lines still advance: they are the file's own bindings.
    func testAutoAdvanceAppliesToAFullFileWithTheBuiltInKeymapUnderIt() throws {
        var editor = ConfigEditor(text: ConfigFile.defaultText)
        try editor.set("auto_advance", in: "rating", to: .bool(true))
        try editor.set("defaults", in: "keymap", to: .bool(true))
        var deleted = editor
        try deleted.remove("defaults", in: "keymap")
        for text in [editor.text, deleted.text] {
            let config = try AppConfig(toml: text)
            XCTAssertTrue(config.keymapDefaults)
            XCTAssertEqual(config.keymap.resolve(seq("3"), context: .normal), .actions([.rate(3), .next]))
            XCTAssertEqual(config.keymap.resolve(seq("p"), context: .normal), .actions([.flag("pick"), .next]))
            XCTAssertEqual(config.keymap, Keymap.build(defaults: true, vim: false, autoAdvance: true))
        }
        // Another action on a culling key advances, as with defaults = false.
        let moved = editor.text.replacingOccurrences(of: "\"meta.label:blue\" = \"9\"", with: "\"meta.label:purple\" = \"9\"")
        XCTAssertNotEqual(moved, editor.text)
        XCTAssertEqual(try AppConfig(toml: moved).keymap.resolve(seq("9"), context: .normal), .actions([.label("purple"), .next]))
    }

    /// The default keys name the slots 1…9 whether they are set or not; another unknown slot is still an error.
    func testTheNumberedSlotsNeedNoEntry() throws {
        XCTAssertNoThrow(try AppConfig(toml: "[keys]\n\"file.move:4\" = \"opt+4\"\n\"x\" = \"file.copy:9\"\n"))
        XCTAssertThrowsError(try AppConfig(toml: "[keys]\n\"x\" = \"file.copy:10\"\n"))
        XCTAssertThrowsError(try AppConfig(toml: "[keys]\n\"x\" = \"file.move:keep\"\n"))
    }

    // MARK: Generations

    /// A later version: `y` for `file.copy_name` and `debug.trace` are generation 2, on the settings and keymap of
    /// generation 1 (this version's own generation 2, the image list's `t`, has a test of its own).
    private var later: ConfigSchema {
        let settings = ConfigFile.settings.filter { $0.generation == 1 }.map { setting in
            setting.path == ["debug", "trace"] ? ConfigFile.Setting(setting.table, setting.key, setting.comment, generation: 2, setting.value) : setting
        }
        let groups = Keymap.defaultGroups.map { group in
            Keymap.DefaultGroup(title: group.title, bindings: group.bindings.filter { $0.generation == 1 })
        }
        let added = Keymap.DefaultGroup(title: "Added", bindings: [
            Keymap.DefaultBinding(.normal, [.copyName], ["y"]).since(2),
            Keymap.DefaultBinding(.zoomed, [.panCenter], ["shift+m"]).since(2),
        ])
        return ConfigSchema(settings: settings, keyGroups: groups + [added])
    }

    /// The file of generation 1 that the later version would have written then.
    private var generationOne: String { ConfigFile.text(later, generation: 1) }

    func testALaterVersionReadsAnOlderFileWithItsNewDefaultKeys() throws {
        XCTAssertEqual(later.generation, 2)
        XCTAssertFalse(generationOne.contains("trace = "))
        XCTAssertFalse(generationOne.contains("file.copy_name"))
        let reading = try AppConfig.read(toml: generationOne, schema: later)
        XCTAssertEqual(reading.generation, 1)
        XCTAssertEqual(reading.config.keymap.resolve(seq("y"), context: .normal), .actions([.copyName]), "before the file is upgraded")
        XCTAssertEqual(reading.config.keymap.resolve(seq("shift+m"), context: .zoomed), .actions([.panCenter]))
        XCTAssertEqual(reading.added.map(\.keys), [["y"], ["shift+m"]])
        // Read by this version, which has no such keys, the same file leaves them unbound.
        XCTAssertEqual(try AppConfig.read(toml: generationOne).config.keymap.resolve(seq("y"), context: .normal), .unbound)
        // A key the file uses keeps the file's binding: bound, unbound with "none", or a prefix of a sequence.
        for (line, spec) in [("\"y\" = \"file.trash\"", "y"), ("\"y\" = \"none\"", "y"), ("\"y y\" = \"file.trash\"", "y y")] {
            let text = generationOne.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(line)\n\n[keys.zoomed]")
            let read = try AppConfig.read(toml: text, schema: later)
            XCTAssertEqual(read.added.map(\.keys), [["shift+m"]], line)
            XCTAssertEqual(read.config.keymap.resolve(seq(spec), context: .normal),
                           line.contains("none") ? .unbound : .actions([.trash]), line)
        }
        // A file of generation 2 gets nothing more.
        let current = try AppConfig.read(toml: ConfigFile.text(later), schema: later)
        XCTAssertEqual(current.added.map(\.keys), [])
        let deleted = ConfigFile.text(later).replacingOccurrences(of: "\"file.copy_name\" = \"y\"\n", with: "")
        XCTAssertEqual(try AppConfig.read(toml: deleted, schema: later).config.keymap.resolve(seq("y"), context: .normal),
                       .unbound, "a binding of generation 2 deleted from a file of generation 2 never comes back")
    }

    func testTheUpgradeAppendsTheLaterSettingsAndKeysOnce() throws {
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(generationOne, schema: later))
        XCTAssertEqual(upgrade, .appended(from: 1, to: 2))
        // The configuration in effect does not change.
        XCTAssertEqual(try AppConfig.read(toml: upgraded, schema: later).config, try AppConfig.read(toml: generationOne, schema: later).config)
        XCTAssertTrue(upgraded.contains("\n[debug]\n" + ConfigFile.commented("trace = false", "timestamped trace lines on stderr (PEEKABOO_TRACE=1 forces it)") + "\n"), upgraded)
        XCTAssertTrue(upgraded.contains("\"app.open\" = \"cmd+o\"\n\"file.copy_name\" = \"y\"\n"), "appended to [keys]")
        XCTAssertTrue(upgraded.contains("\"pan.edge:bottom\" = \"shift+down\"\n\"pan.center\" = \"shift+m\"\n"), "and to [keys.zoomed]")
        XCTAssertTrue(upgraded.contains(ConfigFile.commented("generation = 2", "the default keys and settings of later versions this file has")))
        let reading = try AppConfig.read(toml: upgraded, schema: later)
        XCTAssertEqual(reading.generation, 2)
        XCTAssertEqual(reading.added.map(\.keys), [])
        XCTAssertNil(ConfigStore.upgraded(upgraded, schema: later), "once")
        // Every other line is as it was.
        var lines = generationOne.components(separatedBy: "\n")
        for line in upgraded.components(separatedBy: "\n") { if let index = lines.firstIndex(of: line) { lines.remove(at: index) } }
        XCTAssertEqual(lines, [ConfigFile.commented("generation = 1", "the default keys and settings of later versions this file has")])

        // A key the user took meanwhile is not taken, and a setting the user set is kept (the file of generation 1 has no
        // [debug] table: the user added it).
        XCTAssertFalse(generationOne.contains("[debug]"))
        let mine = generationOne.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"y\" = \"file.trash\"\n\n[keys.zoomed]")
            + "\n[debug]\ntrace = true\n"
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine, schema: later))
        let keptConfig = try AppConfig.read(toml: kept, schema: later).config
        XCTAssertEqual(keptConfig.keymap.resolve(seq("y"), context: .normal), .actions([.trash]))
        XCTAssertTrue(keptConfig.trace)
        XCTAssertFalse(kept.contains("file.copy_name"))
    }

    /// A full file with the built-in keymap under it (`defaults = true`) gets the later keys appended too, as the file
    /// lists keys: nothing changes in effect (the built-in keymap has them), and the file has them when it is the whole
    /// keymap again. A key its own lines use is not taken.
    func testTheUpgradeAppendsTheLaterKeysWithTheBuiltInKeymapUnderTheFile() throws {
        var editor = ConfigEditor(text: generationOne)
        try editor.set("defaults", in: "keymap", to: .bool(true))
        let text = editor.text
        let reading = try AppConfig.read(toml: text, schema: later)
        XCTAssertEqual(reading.config.keymap.resolve(seq("y"), context: .normal), .actions([.copyName]), "the later version's built-in key")
        XCTAssertEqual(reading.added.map(\.keys), [["y"], ["shift+m"]])
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text, schema: later))
        XCTAssertEqual(upgrade, .appended(from: 1, to: 2))
        XCTAssertTrue(upgraded.contains("\"app.open\" = \"cmd+o\"\n\"file.copy_name\" = \"y\"\n"), upgraded)
        XCTAssertTrue(upgraded.contains("\"pan.edge:bottom\" = \"shift+down\"\n\"pan.center\" = \"shift+m\"\n"))
        XCTAssertTrue(upgraded.contains("\n[debug]\n" + ConfigFile.commented("trace = false", "timestamped trace lines on stderr (PEEKABOO_TRACE=1 forces it)") + "\n"))
        XCTAssertNil(ConfigStore.upgraded(upgraded, schema: later), "once")
        var off = ConfigEditor(text: upgraded)
        try off.set("defaults", in: "keymap", to: .bool(false))
        let whole = try AppConfig.read(toml: off.text, schema: later).config.keymap
        XCTAssertEqual(whole.resolve(seq("y"), context: .normal), .actions([.copyName]))
        XCTAssertEqual(whole.resolve(seq("shift+m"), context: .zoomed), .actions([.panCenter]))

        let mine = text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"y\" = \"file.trash\"\n\n[keys.zoomed]")
        XCTAssertEqual(try AppConfig.read(toml: mine, schema: later).added.map(\.keys), [["shift+m"]])
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine, schema: later))
        XCTAssertFalse(kept.contains("file.copy_name"), kept)
        XCTAssertEqual(try AppConfig.read(toml: kept, schema: later).config.keymap.resolve(seq("y"), context: .normal), .actions([.trash]))

        // A sequence of the file's own that a later key starts (y in [keys]; shift+m, a key of [keys.zoomed], under one
        // of [keys]): the built-in key gives way, as it is not appended, and the file loads the same once upgraded.
        for (line, sequence, context, free) in [("\"y y\" = \"file.trash\"", "y y", KeyContext.normal, "shift+m"),
                                                ("\"shift+m x\" = \"file.trash\"", "shift+m x", .zoomed, "y")] {
            let mine = text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(line)\n\n[keys.zoomed]")
            let reading = try AppConfig.read(toml: mine, schema: later)
            XCTAssertEqual(reading.added.flatMap(\.keys), [free], line)
            XCTAssertEqual(reading.config.keymap.resolve(seq(sequence), context: context), .actions([.trash]), line)
            let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine, schema: later), line)
            XCTAssertEqual(try AppConfig.read(toml: kept, schema: later).config, reading.config, line)
        }
    }

    /// A deleted binding of the file's own generation never comes back, whatever later versions add.
    func testADeletedBindingNeverComesBack() throws {
        let deleted = generationOne.replacingOccurrences(of: "\"view.hud\" = \"i\"\n", with: "")
        let (upgraded, _) = try XCTUnwrap(ConfigStore.upgraded(deleted, schema: later))
        XCTAssertFalse(upgraded.contains("\"view.hud\""))
        XCTAssertEqual(try AppConfig.read(toml: upgraded, schema: later).config.keymap.resolve(seq("i"), context: .normal), .unbound)
    }

    /// Generation 2: the image list's `t` (`view.image_list`, #93). A full file of generation 1, as the version before
    /// wrote it, has `t` at once, and in the file once the upgrade appends it to `[keys]` (nothing else changes in
    /// effect); a file whose own lines use `t` keeps them, and so does one whose vim layer is on. The upgrade brings the
    /// later generations too (`testAFileOfTheGenerationBeforeGetsTheCullCounterAndTheAutoAdvanceKey`).
    func testAFileOfGenerationOneGetsTheImageListKey() throws {
        XCTAssertGreaterThanOrEqual(ConfigFile.generation, 2)
        let generationOne = ConfigFile.text(.current, generation: 1)
        XCTAssertFalse(generationOne.contains("view.image_list"))
        XCTAssertTrue(generationOne.contains(ConfigFile.commented("generation = 1", "the default keys and settings of later versions this file has")))
        for vim in [false, true] {
            let text = vim ? generationOne.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : generationOne
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, 1)
            XCTAssertEqual(reading.config.keymap.resolve(seq("t"), context: .normal), .actions([.imageList]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == 2 }.map(\.keys), [["t"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: 1, to: ConfigFile.generation))
            XCTAssertTrue(appendedKeys(upgraded).contains("\"view.image_list\" = \"t\""), upgraded)
            XCTAssertTrue(upgraded.contains(ConfigFile.commented("generation = \(ConfigFile.generation)", "the default keys and settings of later versions this file has")))
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            // The current file's keymap, but for a later key on a key of the vim layer (the RAW decode's j, #97): the
            // vim layer keeps it in an older file.
            var written = Keymap.written(vim: vim, autoAdvance: false)
            if vim { written.bind(seq("j"), to: [.next]) }
            XCTAssertEqual(reading.config.keymap, written)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // A file whose own line binds t (or unbinds it, or starts a sequence with it) keeps it: nothing is appended, and
        // the file is only raised. The same with the built-in keymap under the file (`defaults = true`), where the
        // built-in t gives way to the file's sequence, before the upgrade and after it.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: generationOne)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            for line in ["\"t\" = \"file.trash\"", "\"t\" = \"none\"", "\"t t\" = \"file.trash\""] {
                let label = "\(line), defaults = \(defaults)"
                let mine = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(line)\n\n[keys.zoomed]")
                let reading = try AppConfig.read(toml: mine)
                XCTAssertEqual(reading.added.filter { $0.generation == 2 }.map(\.keys), [], label)
                XCTAssertNotEqual(reading.config.keymap.resolve(seq("t"), context: .normal), .actions([.imageList]), label)
                let (kept, upgrade) = try XCTUnwrap(ConfigStore.upgraded(mine), label)
                XCTAssertEqual(upgrade, .appended(from: 1, to: ConfigFile.generation), label)
                XCTAssertFalse(kept.contains("view.image_list"), label)
                XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config, label)
            }
        }
        // A file of overrides of an earlier version (no generation, the built-in keymap under it) with a sequence that
        // starts with t loaded before t was a default key, and still does: t gives way to it, in either table.
        for (table, context) in [("keys", KeyContext.normal), ("keys.zoomed", .zoomed)] {
            let text = "[\(table)]\n\"t t\" = \"file.trash\"\n"
            let keymap = try AppConfig.read(toml: text).config.keymap
            XCTAssertEqual(keymap.resolve(seq("t t"), context: context), .actions([.trash]), text)
            XCTAssertEqual(keymap.resolve(seq("t"), context: context), .pending, text)
            XCTAssertNil(ConfigStore.upgraded(text), "a file without a generation is the user's: \(text)")
        }
        // A key of the first generation still cannot start a sequence of the file's without being unbound.
        XCTAssertThrowsError(try AppConfig.read(toml: "[keys]\n\"z z\" = \"file.trash\"\n"))
    }

    /// `[view] resume` (#100), the setting of a generation after the image list's: a full file of the generation before
    /// it, as the version before wrote it, gets `resume = true` appended to `[view]` once, below `refine_delay_ms` where
    /// the file of this version has it (nothing changes in effect: it is the default), and a value the file sets
    /// already is kept. The test reads the generation from the setting, so that renumbering it is a change of the
    /// setting and of `ConfigFile.generation` alone.
    func testAFileOfTheGenerationBeforeGetsTheResumeSetting() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "resume"] }).generation
        XCTAssertGreaterThan(generation, 2)
        let line = ConfigFile.commented("resume = true", "a folder opens at the photo last shown in it (a file opens as itself)")
        let refine = ConfigFile.commented("refine_delay_ms = 90", "pause after a zoom gesture before the high-quality re-render")
        XCTAssertTrue(ConfigFile.defaultText.contains(refine + "\n" + line + "\n"), "in [view], after refine_delay_ms")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("resume"))
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.generation, generation - 1)
        XCTAssertTrue(reading.config.resume, "the default, before the file has it")
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertTrue(upgraded.contains(refine + "\n" + line + "\n"), upgraded)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        // A file of generation 1 gets it with the image list's key.
        let (fromOne, _) = try XCTUnwrap(ConfigStore.upgraded(ConfigFile.text(.current, generation: 1)))
        XCTAssertTrue(fromOne.contains(refine + "\n" + line + "\n"))
        XCTAssertTrue(fromOne.contains("\"view.image_list\" = \"t\"\n"))
        // A value of the file's own (written by hand before this version, a warning then) is kept.
        let mine = before.replacingOccurrences(of: refine + "\n", with: refine + "\nresume = false\n")
        XCTAssertFalse(try AppConfig.read(toml: mine).config.resume)
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertFalse(kept.contains(line), kept)
        XCTAssertFalse(try AppConfig.read(toml: kept).config.resume)
    }

    /// The generation of the cull counter's `[cull]` (#99) and auto-advance's `a` (`meta.auto_advance`, #101): 3, or the
    /// number it got when another change took 3 first (the test reads it from the settings, and the generations after it
    /// from the code). A full file of the generation before, as the version before wrote it, loads with `a` and the
    /// counter's defaults at once, and gets them once: `[cull]` as a new table at the end of the file, `a` at the end of
    /// `[keys]`; nothing changes in effect. A file whose own line uses `a` keeps it (also with the built-in keymap under
    /// it), and a value of `[cull]` the file already sets is kept.
    func testAFileOfTheGenerationBeforeGetsTheCullCounterAndTheAutoAdvanceKey() throws {
        // The counter's two (the bursts' gap came later, #106).
        let cull = Array(ConfigFile.settings.filter { $0.table == "cull" }.prefix(2))
        XCTAssertEqual(cull.map(\.key), ["target", "min_rating"])
        let generation = try XCTUnwrap(cull.first?.generation)
        XCTAssertEqual(cull.map(\.generation), [generation, generation])
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.autoAdvance] }.map(\.generation), [generation])
        XCTAssertGreaterThanOrEqual(ConfigFile.generation, generation)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("[cull]"))
        XCTAssertFalse(before.contains("meta.auto_advance"))
        let table = "\n[cull]\n" + cull.map { ConfigFile.commented("\($0.key) = \($0.value(.default).tomlText)", $0.comment) }
            .joined(separator: "\n") + "\n"
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("a"), context: .normal), .actions([.autoAdvance]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["a"]])
            XCTAssertEqual(reading.config.cullTarget, 0)
            XCTAssertEqual(reading.config.cullMinRating, 3)
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(appendedKeys(upgraded).contains("\"meta.auto_advance\" = \"a\""), upgraded)
            XCTAssertTrue(upgraded.contains(table), upgraded)
            XCTAssertGreaterThan(upgraded.range(of: table)!.lowerBound, upgraded.range(of: "\n[keys.zoomed]")!.lowerBound,
                                 "a table the file lacks goes at its end")
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // The file's own a, and a target it sets already: kept, before the upgrade and after it.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            try editor.set("target", in: "cull", to: .integer(40))
            let mine = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"a\" = \"file.trash\"\n\n[keys.zoomed]")
            let reading = try AppConfig.read(toml: mine)
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [], "defaults = \(defaults)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("a"), context: .normal), .actions([.trash]))
            XCTAssertEqual(reading.config.cullTarget, 40)
            let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
            XCTAssertFalse(kept.contains("meta.auto_advance"))
            XCTAssertTrue(kept.contains("target = 40"), kept)
            XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
        }
    }

    /// The generation of the filter's `shift+v` (`view.filter:same`, #98), read from the binding: a full file of the
    /// generation before, as the version before wrote it, loads with `shift+v` at once and gets it once, at the end of
    /// `[keys]`, with the vim layer on or off; nothing changes in effect. A file whose own line uses `shift+v` (or starts a
    /// sequence with it) keeps it, also with the built-in keymap under it; and so does a file of overrides.
    func testAFileOfTheGenerationBeforeGetsTheFilterKey() throws {
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.filter("same")] })
        let generation = binding.generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let line = "\"view.filter:same\" = \"shift+v\"\n"
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.copy_picks:ask\" = \"shift+c\"\n" + line), "in its group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("view.filter"))
        XCTAssertTrue(before.contains(ConfigFile.commented("generation = \(generation - 1)", "the default keys and settings of later versions this file has")))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+v"), context: .normal), .actions([.filter("same")]),
                           "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["shift+v"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(appendedKeys(upgraded).contains(String(line.dropLast())), upgraded)
            XCTAssertEqual(upgraded.components(separatedBy: "\"shift+v\"").count, 2)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            for mine in ["\"shift+v\" = \"file.trash\"", "\"shift+v\" = \"none\"", "\"shift+v v\" = \"file.trash\""] {
                let label = "\(mine), defaults = \(defaults)"
                let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(mine)\n\n[keys.zoomed]")
                let reading = try AppConfig.read(toml: text)
                XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [], label)
                XCTAssertNotEqual(reading.config.keymap.resolve(seq("shift+v"), context: .normal), .actions([.filter("same")]),
                                  label)
                let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text), label)
                XCTAssertFalse(kept.contains("view.filter"), label)
                XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config, label)
            }
        }
        let overrides = "[keys]\n\"shift+v\" = \"view.picks_only\"\n"
        XCTAssertEqual(try AppConfig.read(toml: overrides).config.keymap.resolve(seq("shift+v"), context: .normal),
                       .actions([.picksOnly]))
        XCTAssertNil(ConfigStore.upgraded(overrides), "a file without a generation is the user's")
    }

    /// The generation of `[general] recursive` and the folder keys (#120): 6, after the filter's `shift+v`, or the number
    /// it got when another change took it first (the test reads it from the setting). A full file of the generation
    /// before, as the version before wrote it, browses subfolders and has `opt+down` / `opt+up` at once, and gets them
    /// once: `[general]` as a new table at the end of the file, the keys at the end of `[keys]`; nothing changes in
    /// effect. A value the file sets already is kept, and so is a line of its own on one of the keys.
    func testAFileOfTheGenerationBeforeGetsRecursiveAndTheFolderKeys() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["general", "recursive"] })
        let generation = setting.generation
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.nextFolder] || $0.actions == [.previousFolder] }
            .map(\.generation), [generation, generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("[general]"))
        XCTAssertFalse(before.contains("nav.next_folder"))
        let line = ConfigFile.commented("recursive = true", setting.comment)
        XCTAssertTrue(ConfigFile.defaultText.contains("\n[general]\n" + line + "\n"), "the first table of the full file")
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertTrue(reading.config.recursive, "the default, before the file has it")
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+down"), context: .normal), .actions([.nextFolder]))
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+up"), context: .zoomed), .actions([.previousFolder]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["opt+down"], ["opt+up"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(Array(appendedKeys(upgraded).prefix(2)),
                           ["\"nav.next_folder\" = \"opt+down\"", "\"nav.prev_folder\" = \"opt+up\""], upgraded)
            let table = "\n[general]\n" + line + "\n"
            XCTAssertTrue(upgraded.contains(table), upgraded)
            XCTAssertGreaterThan(upgraded.range(of: table)!.lowerBound, upgraded.range(of: "\n[keys.zoomed]")!.lowerBound,
                                 "a table the file lacks goes at its end")
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // The file's own opt+down, and `recursive = false` it sets already (by hand, a warning then): kept.
        var editor = ConfigEditor(text: before)
        try editor.set("recursive", in: "general", to: .bool(false))
        let mine = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"opt+down\" = \"file.trash\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: mine)
        XCTAssertFalse(reading.config.recursive)
        XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["opt+up"]])
        XCTAssertEqual(reading.config.keymap.resolve(seq("opt+down"), context: .normal), .actions([.trash]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertFalse(kept.contains("nav.next_folder"))
        XCTAssertTrue(kept.contains("\"nav.prev_folder\" = \"opt+up\""))
        XCTAssertFalse(try AppConfig.read(toml: kept).config.recursive)
        XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
    }

    /// The generation of every reject to the Trash's `cmd+shift+backspace` (`file.trash_rejects`, #109), read from the
    /// binding: a full file of the generation before, as the version before wrote it, loads with the key at once and gets
    /// it once, at the end of `[keys]`, with the vim layer on or off; nothing changes in effect. A file whose own line uses
    /// the key (or starts a sequence with it) keeps it, also with the built-in keymap under it; and so does a file of
    /// overrides.
    func testAFileOfTheGenerationBeforeGetsTheTrashRejectsKey() throws {
        let binding = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.trashRejects] })
        let generation = binding.generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let key = "cmd+shift+backspace"
        let line = "\"file.trash_rejects\" = \"\(key)\"\n"
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.trash\" = [\"cmd+backspace\", \"forwarddelete\"]\n" + line),
                      "in its group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("file.trash_rejects"))
        XCTAssertTrue(before.contains(ConfigFile.commented("generation = \(generation - 1)", "the default keys and settings of later versions this file has")))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertEqual(reading.config.keymap.resolve(seq(key), context: .normal), .actions([.trashRejects]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [[key]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(appendedKeys(upgraded).contains(String(line.dropLast())), upgraded)
            XCTAssertEqual(upgraded.components(separatedBy: "\"\(key)\"").count, 2)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            for mine in ["\"\(key)\" = \"file.reveal\"", "\"\(key)\" = \"none\"", "\"\(key) x\" = \"file.reveal\""] {
                let label = "\(mine), defaults = \(defaults)"
                let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(mine)\n\n[keys.zoomed]")
                let reading = try AppConfig.read(toml: text)
                XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [], label)
                XCTAssertNotEqual(reading.config.keymap.resolve(seq(key), context: .normal), .actions([.trashRejects]), label)
                let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text), label)
                XCTAssertFalse(kept.contains("file.trash_rejects"), label)
                XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config, label)
            }
        }
        let overrides = "[keys]\n\"\(key)\" = \"file.reveal\"\n"
        XCTAssertEqual(try AppConfig.read(toml: overrides).config.keymap.resolve(seq(key), context: .normal), .actions([.reveal]))
        XCTAssertNil(ConfigStore.upgraded(overrides), "a file without a generation is the user's")
    }

    /// The generation of `[decode] embedded_jpeg` and the RAW decode's `j` (`view.raw`, #97): 8, after the trash-rejects
    /// key's 7, or the number it got when another change took it first (the test reads it from the setting). A full file
    /// of the generation before, as the version before wrote it, shows a RAW's full-size JPEG and has `j` at once, and
    /// gets both once: the setting in `[decode]` after `fast_path`, as the file of this version has it, `j` at the end of
    /// `[keys]` (not with the vim layer on, whose `j` it is); nothing changes in effect. A value the file sets already is
    /// kept, and so is a line of its own on `j`.
    func testAFileOfTheGenerationBeforeGetsEmbeddedJPEGAndTheRAWKey() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["decode", "embedded_jpeg"] })
        let generation = setting.generation
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.raw] }.map(\.generation), [generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("embedded_jpeg"))
        XCTAssertFalse(before.contains("view.raw"))
        let fastPath = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["decode", "fast_path"] })
        let after = ConfigFile.commented("fast_path = true", fastPath.comment) + "\n"
            + ConfigFile.commented("embedded_jpeg = true", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(after), "in [decode], after fast_path")
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertTrue(reading.config.embeddedJPEG, "the default, before the file has it")
            XCTAssertEqual(reading.config.keymap.resolve(seq("j"), context: .normal), .actions([vim ? .next : .raw]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), vim ? [] : [["j"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).contains("\"view.raw\" = \"j\""), !vim, upgraded)
            XCTAssertTrue(upgraded.contains(after), upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // The file's own j, and `embedded_jpeg = false` it sets already (by hand, a warning then): kept.
        var editor = ConfigEditor(text: before)
        try editor.set("embedded_jpeg", in: "decode", to: .bool(false))
        let mine = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"j\" = \"file.trash\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: mine)
        XCTAssertFalse(reading.config.embeddedJPEG)
        XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [])
        XCTAssertEqual(reading.config.keymap.resolve(seq("j"), context: .normal), .actions([.trash]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertFalse(kept.contains("view.raw"))
        XCTAssertFalse(try AppConfig.read(toml: kept).config.embeddedJPEG)
        XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
    }

    /// Generation 30: the thumbnail grid's `shift+t` (`view.grid`, #115). A full file of a version before it has the key at
    /// once, and in the file after the upgrade, once; nothing else changes in effect. A file whose own line uses the key
    /// keeps that.
    func testAFileOfAnEarlierVersionGetsTheGridKey() throws {
        let key = "\"view.grid\" = \"shift+t\""
        XCTAssertTrue(ConfigFile.defaultText.contains(key + "\n"))
        for generation in [28, 29] {
            let before = ConfigFile.text(.current, generation: generation)
            XCTAssertFalse(before.contains("view.grid"))
            for vim in [false, true] {
                let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
                let reading = try AppConfig.read(toml: text)
                XCTAssertEqual(reading.config.keymap.resolve(seq("shift+t"), context: .normal), .actions([.grid]), "vim \(vim)")
                XCTAssertEqual(reading.added.filter { $0.generation == 30 }.map(\.keys), [["shift+t"]])
                let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
                XCTAssertEqual(upgrade, .appended(from: generation, to: ConfigFile.generation))
                XCTAssertTrue(appendedKeys(upgraded).contains(key), upgraded)
                XCTAssertEqual(upgraded.components(separatedBy: "view.grid").count, 2)
                XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
                XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
            }
            let mine = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"shift+t\" = \"file.trash\"\n\n[keys.zoomed]")
            let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
            XCTAssertFalse(kept.contains("view.grid"))
            XCTAssertEqual(try AppConfig.read(toml: kept).config.keymap.resolve(seq("shift+t"), context: .normal),
                           .actions([.trash]))
        }
    }

    /// The generation of the pixel grid's `[view] pixel_grid` and its `'` (`view.pixel_grid`, #112), read from the
    /// setting: a full file of the generation before, as the version before wrote it, draws the grid and has `'` at once,
    /// and gets both once: the setting at the end of `[view]`, after `resume`, where the full file of this version has it,
    /// and the key at the end of `[keys]`, with the vim layer on or off; nothing changes in effect. A value the file sets
    /// already is kept, and so is a line of its own on the key (also with the built-in keymap under it); a file of
    /// overrides is the user's.
    func testAFileOfTheGenerationBeforeGetsThePixelGrid() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "pixel_grid"] })
        let generation = setting.generation
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.pixelGrid] }.map(\.generation), [generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        XCTAssertGreaterThan(generation, 8)
        let resume = ConfigFile.commented("resume = true", "a folder opens at the photo last shown in it (a file opens as itself)")
        let line = ConfigFile.commented("pixel_grid = true",
                                        "draw the pixel grid at 800 % and beyond, not at fit or fill (toggle: ')")
        XCTAssertTrue(ConfigFile.defaultText.contains(resume + "\n" + line + "\n"), "in [view], after resume")
        let key = "\"view.pixel_grid\" = \"'\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.image_list\" = \"t\"\n" + key + "\n"), "in the View group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("pixel_grid"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertTrue(reading.config.pixelGrid, "the default, before the file has it")
            XCTAssertEqual(reading.config.keymap.resolve(seq("'"), context: .normal), .actions([.pixelGrid]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["'"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(resume + "\n" + line + "\n"), upgraded)
            XCTAssertTrue(appendedKeys(upgraded).contains(key), upgraded)
            XCTAssertEqual(upgraded.components(separatedBy: "pixel_grid").count, 3, "the setting and the key, once each")
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // `pixel_grid = false` the file sets already (by hand, a warning then) and its own line on ': kept.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            try editor.set("pixel_grid", in: "view", to: .bool(false))
            for mine in ["\"'\" = \"file.reveal\"", "\"'\" = \"none\"", "\"' x\" = \"file.reveal\""] {
                let label = "\(mine), defaults = \(defaults)"
                let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(mine)\n\n[keys.zoomed]")
                let reading = try AppConfig.read(toml: text)
                XCTAssertFalse(reading.config.pixelGrid, label)
                XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [], label)
                XCTAssertNotEqual(reading.config.keymap.resolve(seq("'"), context: .normal), .actions([.pixelGrid]), label)
                let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text), label)
                XCTAssertFalse(kept.contains("view.pixel_grid"), label)
                XCTAssertFalse(kept.contains(line), label)
                XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config, label)
            }
        }
        let overrides = "[keys]\n\"'\" = \"file.reveal\"\n"
        XCTAssertEqual(try AppConfig.read(toml: overrides).config.keymap.resolve(seq("'"), context: .normal), .actions([.reveal]))
        XCTAssertNil(ConfigStore.upgraded(overrides), "a file without a generation is the user's")
    }

    /// The generation of the inspection overlays' `[view] exposure_boost` and their `opt+h`, `opt+c`, `opt+f` and `opt+e`
    /// (#116), read from the setting: a full file of the generation before, as the version before wrote it, has the keys at
    /// once and gets the setting and the keys once: the setting at the end of `[view]`, after `face_zoom`, where the full
    /// file of this version has it, the keys at the end of `[keys]`, with the vim layer on or off; nothing changes in
    /// effect. A value the file sets already, and a line of its own on one of the keys, are kept.
    func testAFileOfTheGenerationBeforeGetsTheInspectionOverlays() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "exposure_boost"] })
        let generation = setting.generation
        let actions: [Action] = [.histogram, .clipping, .focusPeaking, .exposureBoost]
        let chords = ["opt+h", "opt+c", "opt+f", "opt+e"]
        XCTAssertEqual(actions.map { a in Keymap.defaultBindings.filter { $0.actions == [a] }.map(\.generation) },
                       Array(repeating: [generation], count: 4))
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        XCTAssertGreaterThan(generation, 20)
        let faceZoom = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "face_zoom"] })
        let after = ConfigFile.commented("face_zoom = true", faceZoom.comment) + "\n"
            + ConfigFile.commented("exposure_boost = 1.0", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(after), "in [view], after face_zoom")
        let keys = zip(actions, chords).map { "\"\($0.id)\" = \"\($1)\"" }
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.sync_clock\" = \"shift+o\"\n" + keys.joined(separator: "\n") + "\n"),
                      "in the View group, after the camera clock's key")
        let before = ConfigFile.text(.current, generation: generation - 1)
        for name in ["exposure_boost", "\"opt+h\"", "\"opt+c\"", "\"opt+f\"", "\"opt+e\""] { XCTAssertFalse(before.contains(name), name) }
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertEqual(reading.config.exposureBoost, 1, "the default, before the file has it")
            for (action, chord) in zip(actions, chords) {
                XCTAssertEqual(reading.config.keymap.resolve(seq(chord), context: .normal), .actions([action]), "vim \(vim)")
                XCTAssertEqual(reading.config.keymap.resolve(seq(chord), context: .zoomed), .actions([action]), "vim \(vim)")
            }
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), chords.map { [$0] })
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(after), upgraded)
            XCTAssertEqual(appendedKeys(upgraded).filter { keys.contains($0) }, keys, upgraded)
            XCTAssertEqual(upgraded.components(separatedBy: "exposure_boost").count, 3, "the setting and the key, once each")
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // `exposure_boost = 2.0` the file sets already and its own line on opt+e: kept.
        var editor = ConfigEditor(text: before)
        try editor.set("exposure_boost", in: "view", to: .float(2))
        let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"opt+e\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: text)
        XCTAssertEqual(reading.config.exposureBoost, 2)
        XCTAssertEqual(reading.config.keymap.resolve(seq("opt+e"), context: .normal), .actions([.reveal]))
        XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["opt+h"], ["opt+c"], ["opt+f"]])
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text))
        XCTAssertFalse(kept.contains("view.exposure_boost"))
        XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
    }

    /// The generation of the high-quality pass's `[view] resample_filter`, `sharpness` and `anti_ringing` (#114), read
    /// from the settings: a full file of the generation before, as the version before wrote it, gets the three once, at
    /// the end of `[view]` after the setting before them, where the full file of this version has them; nothing changes in
    /// effect. A value the file sets already is kept.
    func testAFileOfTheGenerationBeforeGetsTheResamplingSettings() throws {
        let keys = ["resample_filter", "sharpness", "anti_ringing"]
        let settings = try keys.map { key in try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", key] }) }
        let generation = settings[0].generation
        XCTAssertEqual(settings.map(\.generation), [generation, generation, generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        XCTAssertGreaterThan(generation, 9)
        let index = try XCTUnwrap(ConfigFile.settings.firstIndex { $0.path == ["view", "resample_filter"] })
        let previous = ConfigFile.settings[index - 1]
        XCTAssertEqual(previous.table, "view")
        XCTAssertLessThan(previous.generation, generation)
        let lines = ([previous] + settings).map { ConfigFile.commented("\($0.key) = \($0.value(.default).tomlText)", $0.comment) }
        let block = lines.joined(separator: "\n") + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(block), "in [view], after \(previous.key)")
        let before = ConfigFile.text(.current, generation: generation - 1)
        for key in keys { XCTAssertFalse(before.contains(key), key) }
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.config.resampleFilter, .lanczos3, "the default, before the file has it")
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertTrue(upgraded.contains(block), upgraded)
        for key in keys { XCTAssertEqual(upgraded.components(separatedBy: "\n" + key + " = ").count, 2, "\(key) once") }
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        // `resample_filter = "soft"` the file sets already (by hand, a warning then): kept, the other two appended.
        var editor = ConfigEditor(text: before)
        try editor.set("resample_filter", in: "view", to: .string("soft"))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(editor.text))
        XCTAssertEqual(try AppConfig.read(toml: kept).config.resampleFilter, .soft)
        XCTAssertEqual(kept.components(separatedBy: "resample_filter = ").count, 2, kept)
        XCTAssertTrue(kept.contains(lines[2] + "\n" + lines[3] + "\n"), kept)
    }

    /// A full file written before both the RAW decode (#97) and the pixel grid (#112), as the version before #97 wrote
    /// it, gets the additions of both in one upgrade, each once: `[decode] embedded_jpeg` after `fast_path`, `[view]
    /// pixel_grid` after `resume`, `j`, 100 % while held's `` ` `` (#110), the AF point zoom's `shift+a` (#117), `'`,
    /// the thumbnail grid's `shift+t` (#115), compare's `shift+s` and `shift+d` (#104),
    /// the inspection overlays' `opt+h`, `opt+c`, `opt+f` and `opt+e` (#116), the metadata window's `cmd+i` (#121), the
    /// HDR key's `opt+d` (#130), the share sheet's `cmd+shift+s` (#122), the camera clock's `shift+o` (#119), renaming's
    /// `f2` and `shift+f2` (#125), the saved rotation's `cmd+s` (#126), printing's `cmd+p` and `cmd+shift+p` (#133), exporting's
    /// `cmd+e` and `cmd+shift+e` (#127), the grid's selection's four keys (#115), the import window's `cmd+shift+i` (#131) and the
    /// bursts' keys (#106) at the end of `[keys]`, and the current generation; nothing changes in effect, and a second launch
    /// changes nothing more.
    func testAFileOfTheGenerationBeforeTheRAWKeyGetsThePixelGridToo() throws {
        let raw = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["decode", "embedded_jpeg"] }).generation
        let grid = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "pixel_grid"] }).generation
        XCTAssertLessThan(raw, grid)
        let before = ConfigFile.text(.current, generation: raw - 1)
        for name in ["embedded_jpeg", "view.raw", "pixel_grid"] { XCTAssertFalse(before.contains(name), name) }
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.generation, raw - 1)
        XCTAssertTrue(reading.config.embeddedJPEG)
        XCTAssertTrue(reading.config.pixelGrid)
        // The face zoom's key comes too (#105: `testAFileOfTheGenerationBeforeGetsTheFaceZoom`), and the slideshow's (#123).
        XCTAssertEqual(reading.added.filter { $0.actions != [.zoomFace] }.map(\.keys),
                       [["opt+right"], ["opt+left"], ["j"], ["`"], ["shift+a"], ["'"], ["shift+t"], ["shift+s"], ["shift+d"],
                        ["cmd+shift+f"],
                        ["shift+o"], ["opt+h"], ["opt+c"], ["opt+f"], ["opt+e"], ["cmd+i"], ["opt+d"],
                        ["cmd+shift+s"], ["f2"], ["cmd+s"], ["cmd+p"], ["cmd+e"],
                        ["shift+b"], ["shift+f2"], ["cmd+shift+p"], ["cmd+shift+e"],
                        ["cmd+a"], ["cmd+shift+a"], ["cmd+opt+i"], ["cmd+opt+a"], ["cmd+shift+i"]],
                       "in the order of their groups")
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: raw - 1, to: ConfigFile.generation))
        XCTAssertEqual(appendedKeys(upgraded).filter { !$0.hasPrefix("\"zoom.face\"") },
                       ["\"nav.next_burst\" = \"opt+right\"", "\"nav.prev_burst\" = \"opt+left\"",
                        "\"view.raw\" = \"j\"", "\"zoom.hold\" = \"`\"", "\"zoom.af_point\" = \"shift+a\"",
                        "\"view.pixel_grid\" = \"'\"", "\"view.grid\" = \"shift+t\"",
                        "\"view.compare:2\" = \"shift+s\"", "\"view.compare:4\" = \"shift+d\"",
                        "\"view.slideshow\" = \"cmd+shift+f\"", "\"view.sync_clock\" = \"shift+o\"",
                        "\"view.histogram\" = \"opt+h\"", "\"view.clipping\" = \"opt+c\"", "\"view.focus_peaking\" = \"opt+f\"",
                        "\"view.exposure_boost\" = \"opt+e\"", "\"view.metadata\" = \"cmd+i\"", "\"view.hdr\" = \"opt+d\"",
                        "\"file.share\" = \"cmd+shift+s\"",
                        "\"file.rename\" = \"f2\"", "\"file.save_rotation\" = \"cmd+s\"", "\"file.print\" = \"cmd+p\"",
                        "\"file.export\" = \"cmd+e\"",
                        "\"view.bursts\" = \"shift+b\"",
                        "\"batch.picks:file.rename\" = \"shift+f2\"", "\"batch.picks:file.print\" = \"cmd+shift+p\"",
                        "\"batch.picks:file.export\" = \"cmd+shift+e\"",
                        "\"select.all\" = \"cmd+a\"", "\"select.none\" = \"cmd+shift+a\"",
                        "\"select.invert\" = \"cmd+opt+i\"", "\"select.again\" = \"cmd+opt+a\"",
                        "\"app.import\" = \"cmd+shift+i\""], upgraded)
        XCTAssertEqual(upgraded.components(separatedBy: "embedded_jpeg").count, 2, "the setting, once")
        XCTAssertEqual(upgraded.components(separatedBy: "pixel_grid").count, 3, "the setting and the key, once each")
        let after = try AppConfig.read(toml: upgraded)
        XCTAssertEqual(after.generation, ConfigFile.generation)
        XCTAssertEqual(after.config, reading.config)
        XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
    }

    /// The generation of `[view] fit` (#113): 10, or the number it got when another change took it first (the test reads
    /// it from the setting). A full file of the generation before, as the version before wrote it, fits as before and
    /// gets the setting once, at its default, in `[view]` after `pixel_grid`, as the file of this version has it; nothing
    /// changes in effect. A value the file sets already is kept.
    func testAFileOfTheGenerationBeforeGetsTheFit() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "fit"] })
        let generation = setting.generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("\nfit = "))
        let grid = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "pixel_grid"] })
        XCTAssertLessThan(grid.generation, generation)
        let after = ConfigFile.commented("pixel_grid = true", grid.comment) + "\n"
            + ConfigFile.commented("fit = \"always\"", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(after), "in [view], after pixel_grid")
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.config.fit, .always, "the default, before the file has it")
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertTrue(upgraded.contains(after), upgraded)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        // `fit = "shrink"` the file sets already (by hand, a warning then): kept.
        var editor = ConfigEditor(text: before)
        try editor.set("fit", in: "view", to: .string("shrink"))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(editor.text))
        XCTAssertEqual(kept.components(separatedBy: "\nfit = ").count, 2, kept)
        XCTAssertEqual(try AppConfig.read(toml: kept).config.fit, .shrink)
    }

    /// The bursts' generation (#106: `[cull] burst_gap`, `opt+right` / `opt+left` and `shift+b`), read from the setting:
    /// a full file of the generation before, as the version before wrote it, groups bursts at the default gap and has the
    /// keys at once, and gets them once: the gap at the end of `[cull]`, after `min_rating`, the keys at the end of
    /// `[keys]`, with the vim layer on or off; nothing changes in effect. A gap the file sets already is kept, and so is a
    /// line of its own on one of the keys (also with the built-in keymap under it).
    func testAFileOfTheGenerationBeforeGetsTheBursts() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["cull", "burst_gap"] })
        let generation = setting.generation
        XCTAssertEqual(Keymap.defaultBindings.filter { [[.nextBurst], [.previousBurst], [.bursts]].contains($0.actions) }
            .map(\.generation), [generation, generation, generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let minRating = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["cull", "min_rating"] })
        XCTAssertLessThan(minRating.generation, generation)
        let after = ConfigFile.commented("min_rating = 3", minRating.comment) + "\n"
            + ConfigFile.commented("burst_gap = 2.0", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(after), "in [cull], after min_rating")
        let keys = ["\"nav.next_burst\" = \"opt+right\"", "\"nav.prev_burst\" = \"opt+left\"", "\"view.bursts\" = \"shift+b\""]
        // The appended lines of this generation's bindings (`"view.bursts" = `), whatever later generations append.
        let ours = Keymap.defaultBindings.filter { $0.generation == generation }.flatMap { $0.actions.map { "\"\($0.id)\" = " } }
        let before = ConfigFile.text(.current, generation: generation - 1)
        for name in ["burst", "opt+right", "opt+left", "\"shift+b\""] { XCTAssertFalse(before.contains(name), name) }
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertEqual(reading.config.burstGap, 2, "the default, before the file has it")
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+right"), context: .normal), .actions([.nextBurst]))
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+left"), context: .zoomed), .actions([.previousBurst]))
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+b"), context: .normal), .actions([.bursts]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys),
                           [["opt+right"], ["opt+left"], ["shift+b"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(after), upgraded)
            // Among the keys of later generations, in the order of their groups.
            XCTAssertEqual(appendedKeys(upgraded).filter { line in ours.contains { line.hasPrefix($0) } }, keys, upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // A gap the file sets already (by hand, a warning then) and its own line on opt+right: kept.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            try editor.set("burst_gap", in: "cull", to: .float(0.5))
            let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]",
                                                        with: "\"opt+right\" = \"file.reveal\"\n\n[keys.zoomed]")
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.burstGap, 0.5)
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+right"), context: .normal), .actions([.reveal]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["opt+left"], ["shift+b"]])
            let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertFalse(kept.contains("nav.next_burst"), kept)
            XCTAssertEqual(kept.components(separatedBy: "\nburst_gap = ").count, 2, kept)
            XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
        }
    }

    /// The generation of 100 % while held's `` ` `` (`zoom.hold`, #110): 11, after the pixel grid's 9, or the number it
    /// got when another change took it first (the test reads it from the binding). A full file of the generation before,
    /// as the version before wrote it, has `` ` `` at once and gets it once, at the end of `[keys]`, vim layer or not;
    /// nothing changes in effect. A line of the file's own on `` ` `` is kept.
    func testAFileOfTheGenerationBeforeGetsTheHoldKey() throws {
        let generation = try XCTUnwrap(Keymap.defaultBindings.first { $0.actions == [.zoomHold] }).generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("zoom.hold"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("`"), context: .normal), .actions([.zoomHold]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["`"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(appendedKeys(upgraded).contains("\"zoom.hold\" = \"`\""), upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // The file's own `.
        let mine = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"`\" = \"file.trash\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: mine)
        XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [])
        XCTAssertEqual(reading.config.keymap.resolve(seq("`"), context: .normal), .actions([.trash]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertFalse(kept.contains("zoom.hold"))
        XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
    }

    /// The generation of the face zoom's `[view] face_zoom` and its `shift+f` (`zoom.face`, #105), read from the setting:
    /// a full file of the generation before, as the version before wrote it, looks for faces and has `shift+f` at once,
    /// and gets both once: the setting at the end of `[view]`, after the setting before it, where the full file of this
    /// version has it, and the key at the end of `[keys]`, with the vim layer on or off; nothing changes in effect. A
    /// value the file sets already is kept, and so is a line of its own on the key; a file of overrides is the user's.
    func testAFileOfTheGenerationBeforeGetsTheFaceZoom() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "face_zoom"] })
        let generation = setting.generation
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.zoomFace] }.map(\.generation), [generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        XCTAssertGreaterThan(generation, 9)
        let index = try XCTUnwrap(ConfigFile.settings.firstIndex { $0.path == ["view", "face_zoom"] })
        let neighbour = ConfigFile.settings[index - 1]
        XCTAssertEqual(neighbour.table, "view")
        XCTAssertLessThan(neighbour.generation, generation)
        let previous = ConfigFile.commented("\(neighbour.key) = \(neighbour.value(.default).tomlText)", neighbour.comment)
        let line = ConfigFile.commented("face_zoom = true", setting.comment)
        XCTAssertTrue(ConfigFile.defaultText.contains(previous + "\n" + line + "\n"), "in [view], after \(neighbour.key)")
        let key = "\"zoom.face\" = \"shift+f\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.raw\" = \"j\"\n\"zoom.hold\" = \"`\"\n" + key + "\n"),
                      "in the Zoom group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("face_zoom"))
        XCTAssertFalse(before.contains("zoom.face"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertTrue(reading.config.faceZoom, "the default, before the file has it")
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+f"), context: .normal), .actions([.zoomFace]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["shift+f"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(previous + "\n" + line + "\n"), upgraded)
            XCTAssertTrue(appendedKeys(upgraded).contains(key), upgraded)
            XCTAssertEqual(upgraded.components(separatedBy: "face_zoom").count, 2, "the setting, once")
            XCTAssertEqual(upgraded.components(separatedBy: "\"zoom.face\"").count, 2, "the key, once")
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // `face_zoom = false` the file sets already (by hand) and its own line on shift+f: kept.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            try editor.set("face_zoom", in: "view", to: .bool(false))
            for mine in ["\"shift+f\" = \"file.reveal\"", "\"shift+f\" = \"none\"", "\"shift+f x\" = \"file.reveal\""] {
                let label = "\(mine), defaults = \(defaults)"
                let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]", with: "\(mine)\n\n[keys.zoomed]")
                let reading = try AppConfig.read(toml: text)
                XCTAssertFalse(reading.config.faceZoom, label)
                XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [], label)
                XCTAssertNotEqual(reading.config.keymap.resolve(seq("shift+f"), context: .normal), .actions([.zoomFace]), label)
                let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text), label)
                XCTAssertFalse(kept.contains("zoom.face"), label)
                XCTAssertFalse(kept.contains(line), label)
                XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config, label)
            }
        }
        let overrides = "[keys]\n\"shift+f\" = \"file.reveal\"\n"
        XCTAssertEqual(try AppConfig.read(toml: overrides).config.keymap.resolve(seq("shift+f"), context: .normal),
                       .actions([.reveal]))
        XCTAssertNil(ConfigStore.upgraded(overrides), "a file without a generation is the user's")
    }

    /// The generation of compare's `shift+s` and `shift+d` (`view.compare:2`, `view.compare:4`, #104): 15, or the number they
    /// got when another change took it first (the test reads it from the bindings). A full file of the generation before,
    /// as the version before wrote it, has both keys at once and gets them once, at the end of `[keys]`, vim layer or not;
    /// nothing changes in effect. A line of the file's own on `shift+s` is kept, and only `shift+d` is added.
    func testAFileOfTheGenerationBeforeGetsTheCompareKeys() throws {
        let bindings = Keymap.defaultBindings.filter { if case .compare = $0.actions[0] { return true } else { return false } }
        XCTAssertEqual(bindings.map(\.keys), [["shift+s"], ["shift+d"]])
        let generation = bindings[0].generation
        XCTAssertEqual(bindings[1].generation, generation)
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        XCTAssertGreaterThan(generation, 11)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("view.compare"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+s"), context: .normal), .actions([.compare(2)]), "vim \(vim)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+d"), context: .zoomed), .actions([.compare(4)]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["shift+s"], ["shift+d"]])
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.hasPrefix("\"view.compare") },
                           ["\"view.compare:2\" = \"shift+s\"", "\"view.compare:4\" = \"shift+d\""], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // The file's own shift+s.
        let mine = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"shift+s\" = \"file.trash\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: mine)
        XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["shift+d"]])
        XCTAssertEqual(reading.config.keymap.resolve(seq("shift+s"), context: .normal), .actions([.trash]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertFalse(kept.contains("\"view.compare:2\""))
        XCTAssertTrue(kept.contains("\"view.compare:4\" = \"shift+d\""))
        XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
    }

    /// The metadata window's key (#121: `cmd+i`, `view.metadata`): a full file of the generation before has it at once
    /// and gets it once, at the end of `[keys]`, with the vim layer on or off; a line of its own on `cmd+i` is kept.
    func testAFileOfTheGenerationBeforeGetsTheMetadataKey() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.metadata] }
        XCTAssertEqual(bindings.map(\.keys), [["cmd+i"]])
        let generation = bindings[0].generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let key = "\"view.metadata\" = \"cmd+i\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.exposure_boost\" = \"opt+e\"\n" + key + "\n"), "in the View group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("view.metadata"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+i"), context: .normal), .actions([.metadata]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["cmd+i"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.hasPrefix("\"view.metadata\"") }, [key], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+i\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: own)
        XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+i"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains("view.metadata"), kept)
    }

    /// The HDR key (#130: `opt+d`, `view.hdr`): free in every layer, for the normal and the zoomed context alike. A full
    /// file of the generation before has it at once and gets it once, at the end of `[keys]`, with the vim layer on or off;
    /// a line of its own on `opt+d` is kept.
    func testAFileOfTheGenerationBeforeGetsTheHDRKey() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.hdr] }
        XCTAssertEqual(bindings.map(\.keys), [["opt+d"]])
        XCTAssertEqual(Action(id: "view.hdr"), .hdr)
        XCTAssertEqual(Action.hdr.id, "view.hdr")
        let generation = bindings[0].generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let earlier = Keymap.defaultBindings.filter { $0.generation < generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(seq("opt+d")))
            XCTAssertTrue(Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance).conflicts().isEmpty)
        }
        let key = "\"view.hdr\" = \"opt+d\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.metadata\" = \"cmd+i\"\n" + key + "\n"), "in the View group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("view.hdr"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+d"), context: .normal), .actions([.hdr]), "vim \(vim)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("opt+d"), context: .zoomed), .actions([.hdr]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["opt+d"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.hasPrefix("\"view.hdr\"") }, [key], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"opt+d\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: own)
        XCTAssertEqual(reading.config.keymap.resolve(seq("opt+d"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains("view.hdr"), kept)
    }

    /// The AF point zoom's key (#117: `shift+a`, `zoom.af_point`): a full file of the generation before has it at once
    /// and gets it once, at the end of `[keys]`, with the vim layer on or off; a line of its own on `shift+a` is kept.
    func testAFileOfTheGenerationBeforeGetsTheAFPointKey() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.zoomAFPoint] }
        XCTAssertEqual(bindings.map(\.keys), [["shift+a"]])
        let generation = bindings[0].generation
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let key = "\"zoom.af_point\" = \"shift+a\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"zoom.face\" = \"shift+f\"\n" + key + "\n"), "in the Zoom group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("zoom.af_point"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+a"), context: .normal), .actions([.zoomAFPoint]), "vim \(vim)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+a"), context: .zoomed), .actions([.zoomAFPoint]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["shift+a"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.hasPrefix("\"zoom.af_point\"") }, [key], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"shift+a\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: own)
        XCTAssertEqual(reading.config.keymap.resolve(seq("shift+a"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains("zoom.af_point"), kept)
    }

    /// Renaming's keys (#125: `f2`, `file.rename`; `shift+f2`, `batch.picks:file.rename`): a full file of the generation
    /// before has them at once and gets them once, at the end of `[keys]`, with the vim layer on or off; a line of its own
    /// on `f2` is kept.
    func testAFileOfTheGenerationBeforeGetsTheRenameKeys() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.rename(nil)] || $0.actions == [.batch(.picks, .rename(nil))] }
        XCTAssertEqual(bindings.map(\.keys), [["f2"], ["shift+f2"]])
        let generation = bindings[0].generation
        XCTAssertEqual(bindings[1].generation, generation)
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let keys = ["\"file.rename\" = \"f2\"", "\"batch.picks:file.rename\" = \"shift+f2\""]
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.share\" = \"cmd+shift+s\"\n" + keys[0] + "\n"), "in the Files group")
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.bursts\" = \"shift+b\"\n" + keys[1] + "\n"), "in the Picks group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("file.rename"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("f2"), context: .normal), .actions([.rename(nil)]), "vim \(vim)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("shift+f2"), context: .normal),
                           .actions([.batch(.picks, .rename(nil))]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["f2"], ["shift+f2"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("file.rename") }, keys, upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"f2\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: own)
        XCTAssertEqual(reading.config.keymap.resolve(seq("f2"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains("\"file.rename\" = \"f2\""), kept)
        XCTAssertTrue(kept.contains(keys[1]), kept)
    }

    /// Printing's keys (#133: `cmd+p`, `file.print`; `cmd+shift+p`, `batch.picks:file.print`): a full file of the generation
    /// before has them at once and gets them once, at the end of `[keys]`; a line of its own on `cmd+p` is kept.
    func testAFileOfTheGenerationBeforeGetsThePrintKeys() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.print] || $0.actions == [.batch(.picks, .print)] }
        XCTAssertEqual(bindings.map(\.keys), [["cmd+p"], ["cmd+shift+p"]])
        XCTAssertEqual(bindings.map(\.generation), [29, 29])
        XCTAssertLessThanOrEqual(29, ConfigFile.generation)
        let keys = ["\"file.print\" = \"cmd+p\"", "\"batch.picks:file.print\" = \"cmd+shift+p\""]
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.save_rotation\" = \"cmd+s\"\n" + keys[0] + "\n"), "in the Files group")
        XCTAssertTrue(ConfigFile.defaultText.contains("\"batch.picks:file.rename\" = \"shift+f2\"\n" + keys[1] + "\n"),
                      "in the Picks group")
        let before = ConfigFile.text(.current, generation: 28)
        XCTAssertFalse(before.contains("file.print"))
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+p"), context: .normal), .actions([.print]))
        XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+p"), context: .normal), .actions([.batch(.picks, .print)]))
        XCTAssertEqual(reading.added.filter { $0.generation == 29 }.map(\.keys), [["cmd+p"], ["cmd+shift+p"]])
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: 28, to: ConfigFile.generation))
        XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("file.print") }, keys, upgraded)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+p\" = \"file.reveal\"\n\n[keys.zoomed]")
        XCTAssertEqual(try AppConfig.read(toml: own).config.keymap.resolve(seq("cmd+p"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains(keys[0]), kept)
        XCTAssertTrue(kept.contains(keys[1]), kept)
    }

    /// Exporting's keys (#127: `cmd+e`, `file.export`; `cmd+shift+e`, `batch.picks:file.export`), free in every layer: a full file
    /// of the generation before has them at once and gets them once, at the end of `[keys]`, with the vim layer on or off; a line
    /// of its own on `cmd+e` is kept.
    func testAFileOfTheGenerationBeforeGetsTheExportKeys() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.export(nil)] || $0.actions == [.batch(.picks, .export(nil))] }
        XCTAssertEqual(bindings.map(\.keys), [["cmd+e"], ["cmd+shift+e"]])
        XCTAssertEqual(bindings.map(\.generation), [33, 33])
        XCTAssertLessThanOrEqual(33, ConfigFile.generation)
        let earlier = Keymap.defaultBindings.filter { $0.generation < 33 }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let before = Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance)
            XCTAssertTrue(before.leavesFree(seq("cmd+e")) && before.leavesFree(seq("cmd+shift+e")))
            XCTAssertTrue(Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance).conflicts().isEmpty)
        }
        let keys = ["\"file.export\" = \"cmd+e\"", "\"batch.picks:file.export\" = \"cmd+shift+e\""]
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.print\" = \"cmd+p\"\n" + keys[0] + "\n"), "in the Files group")
        XCTAssertTrue(ConfigFile.defaultText.contains("\"batch.picks:file.print\" = \"cmd+shift+p\"\n" + keys[1] + "\n"),
                      "in the Picks group")
        let before = ConfigFile.text(.current, generation: 32)
        XCTAssertFalse(before.contains("\"file.export\"") || before.contains("batch.picks:file.export"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            for context in [KeyContext.normal, .zoomed] {
                XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+e"), context: context), .actions([.export(nil)]), "vim \(vim)")
                XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+e"), context: context),
                               .actions([.batch(.picks, .export(nil))]), "vim \(vim)")
            }
            XCTAssertEqual(reading.added.filter { $0.generation == 33 }.map(\.keys), [["cmd+e"], ["cmd+shift+e"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: 32, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("file.export") }, keys, upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+e\" = \"file.reveal\"\n\n[keys.zoomed]")
        XCTAssertEqual(try AppConfig.read(toml: own).config.keymap.resolve(seq("cmd+e"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains(keys[0]), kept)
        XCTAssertTrue(kept.contains(keys[1]), kept)
    }

    /// The keys of the thumbnail grid's selection (#115: `cmd+a`, `cmd+shift+a`, `cmd+opt+i`, `cmd+opt+a`), free in every layer: a
    /// full file of the generation before has them at once and gets them once, in their group's order at the end of `[keys]`; a
    /// line of its own on `cmd+a` is kept.
    func testAFileOfTheGenerationBeforeGetsTheSelectionsKeys() throws {
        let actions = [Action.selectAll, .selectNone, .selectInvert, .selectAgain]
        let bindings = Keymap.defaultBindings.filter { $0.actions.count == 1 && actions.contains($0.actions[0]) }
        XCTAssertEqual(bindings.map { $0.actions[0] }, actions)
        XCTAssertEqual(bindings.map(\.keys), [["cmd+a"], ["cmd+shift+a"], ["cmd+opt+i"], ["cmd+opt+a"]])
        let generation = bindings[0].generation
        XCTAssertEqual(bindings.map(\.generation), Array(repeating: generation, count: 4))
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let lines = zip(actions, bindings).map { "\"\($0.id)\" = \"\($1.keys[0])\"" }
        XCTAssertTrue(ConfigFile.defaultText.contains("# Selection (in the thumbnail grid)\n" + lines.joined(separator: "\n") + "\n"))
        let earlier = Keymap.defaultBindings.filter { $0.generation < generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            let map = Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance)
            for binding in bindings { XCTAssertEqual(map.resolve(seq(binding.keys[0]), context: .normal), .unbound, binding.keys[0]) }
        }
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("select."))
        let reading = try AppConfig.read(toml: before)
        for binding in bindings {
            XCTAssertEqual(reading.config.keymap.resolve(seq(binding.keys[0]), context: .normal), .actions(binding.actions))
        }
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("select.") }, lines, upgraded)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+a\" = \"file.reveal\"\n\n[keys.zoomed]")
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertEqual(try AppConfig.read(toml: kept).config.keymap.resolve(seq("cmd+a"), context: .normal), .actions([.reveal]))
        XCTAssertFalse(kept.contains(lines[0]), kept)
        XCTAssertTrue(kept.contains(lines[1]), kept)
    }

    /// The saved rotation's key (#126: `cmd+s`, `file.save_rotation`), free in every layer: a full file of the generation
    /// before has it at once and gets it once, at the end of `[keys]`, with the vim layer on or off; a line of its own on
    /// `cmd+s` is kept.
    func testAFileOfTheGenerationBeforeGetsTheSaveRotationKey() throws {
        let bindings = Keymap.defaultBindings.filter { $0.actions == [.saveRotation] }
        XCTAssertEqual(bindings.map(\.keys), [["cmd+s"]])
        XCTAssertEqual(Action(id: "file.save_rotation"), .saveRotation)
        XCTAssertEqual(Action.saveRotation.id, "file.save_rotation")
        XCTAssertNil(Action(id: "batch.picks:file.save_rotation"), "one photo at a time")
        let generation = bindings[0].generation
        XCTAssertEqual(generation, 31)
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let earlier = Keymap.defaultBindings.filter { $0.generation < generation }
        for (vim, autoAdvance) in [(false, false), (true, false), (false, true), (true, true)] {
            XCTAssertTrue(Keymap.build(earlier, vim: vim, autoAdvance: autoAdvance).leavesFree(seq("cmd+s")))
            XCTAssertTrue(Keymap.build(defaults: true, vim: vim, autoAdvance: autoAdvance).conflicts().isEmpty)
        }
        let key = "\"file.save_rotation\" = \"cmd+s\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"file.rename\" = \"f2\"\n" + key + "\n"), "in the Files group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("save_rotation"))
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+s"), context: .normal), .actions([.saveRotation]), "vim \(vim)")
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+s"), context: .zoomed), .actions([.saveRotation]), "vim \(vim)")
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["cmd+s"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("save_rotation") }, [key], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+s\" = \"file.reveal\"\n\n[keys.zoomed]")
        let reading = try AppConfig.read(toml: own)
        XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+s"), context: .normal), .actions([.reveal]))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(own))
        XCTAssertFalse(kept.contains("save_rotation"), kept)
    }

    /// The generation of `[general] merge_folders` (#205), read from the setting: a full file of the generation before
    /// keeps the folders in place and gets the setting once, off, at the end of `[general]` after `wrap`; nothing changes in
    /// effect. A value the file sets already is kept.
    func testAFileOfTheGenerationBeforeGetsTheMergedFolders() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["general", "merge_folders"] })
        let wrap = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["general", "wrap"] })
        XCTAssertLessThanOrEqual(setting.generation, ConfigFile.generation)
        let line = ConfigFile.commented("merge_folders = false", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(ConfigFile.commented("wrap = false", wrap.comment) + "\n" + line))
        let before = ConfigFile.text(.current, generation: setting.generation - 1)
        XCTAssertFalse(before.contains("merge_folders"))
        let reading = try AppConfig.read(toml: before)
        XCTAssertFalse(reading.config.mergeFolders)
        let (upgraded, _) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgraded.components(separatedBy: line).count, 2, upgraded)
        XCTAssertLessThan(upgraded.range(of: line)!.lowerBound, upgraded.range(of: "\n[view]")!.lowerBound)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        var editor = ConfigEditor(text: before)
        try editor.set("merge_folders", in: "general", to: .bool(true))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(editor.text))
        XCTAssertEqual(kept.components(separatedBy: "\nmerge_folders = ").count, 2, kept)
        XCTAssertTrue(try AppConfig.read(toml: kept).config.mergeFolders)
        XCTAssertThrowsError(try AppConfig(toml: "[general]\nmerge_folders = \"yes\"\n"))
    }

    /// The generation of `[hud] font_size` (#128), read from the setting: a full file of the generation before keeps the
    /// size it had and gets the setting once, at the end of `[hud]` after `mode`; its header still names it as planned, a
    /// new file's does not. A value the file sets already is kept.
    func testAFileOfTheGenerationBeforeGetsTheHUDFontSize() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["hud", "font_size"] })
        let mode = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["hud", "mode"] })
        XCTAssertLessThanOrEqual(setting.generation, ConfigFile.generation)
        let line = ConfigFile.commented("font_size = 12.0", setting.comment) + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(ConfigFile.commented("mode = \"minimal\"", mode.comment) + "\n" + line))
        XCTAssertFalse(ConfigFile.defaultText.contains("hud.font_size"), "read now, not planned")
        let before = ConfigFile.text(.current, generation: setting.generation - 1)
        XCTAssertFalse(before.contains("font_size"))
        let reading = try AppConfig.read(toml: before)
        XCTAssertEqual(reading.config.hudFontSize, 12)
        let (upgraded, _) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgraded.components(separatedBy: line).count, 2, upgraded)
        XCTAssertLessThan(upgraded.range(of: line)!.lowerBound, upgraded.range(of: "\n[cache]")!.lowerBound)
        XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        var editor = ConfigEditor(text: before)
        try editor.set("font_size", in: "hud", to: .float(18.5))
        let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(editor.text))
        XCTAssertEqual(kept.components(separatedBy: "\nfont_size = ").count, 2, kept)
        XCTAssertEqual(try AppConfig.read(toml: kept).config.hudFontSize, 18.5)
    }

    /// The slideshow's generation (#123: `[slideshow] interval`, `loop`, `shuffle` and `cmd+shift+f`), read from the
    /// settings: a full file of the generation before, as the version before wrote it, plays at the defaults and has
    /// the key at once, and gets them once: `[slideshow]` as a new table at the end of the file, the key at the end of
    /// `[keys]`, with the vim layer on or off; nothing changes in effect. A value the file sets already is kept, and so
    /// is a line of its own on the key.
    func testAFileOfTheGenerationBeforeGetsTheSlideshow() throws {
        let settings = ConfigFile.settings.filter { $0.table == "slideshow" }
        XCTAssertEqual(settings.map(\.key), ["interval", "loop", "shuffle"])
        let generation = settings[0].generation
        XCTAssertEqual(settings.map(\.generation), [generation, generation, generation])
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.slideshow] }.map(\.generation), [generation])
        XCTAssertLessThanOrEqual(generation, ConfigFile.generation)
        let lines = settings.map { ConfigFile.commented("\($0.key) = \($0.value(.default).tomlText)", $0.comment) }
        XCTAssertEqual(lines.map { $0.prefix { $0 != " " } }, ["interval", "loop", "shuffle"])
        let table = "\n[slideshow]\n" + lines.joined(separator: "\n") + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(table), "after [cull]")
        let key = "\"view.slideshow\" = \"cmd+shift+f\""
        XCTAssertTrue(ConfigFile.defaultText.contains("\"view.compare:4\" = \"shift+d\"\n" + key + "\n"), "in the View group")
        let before = ConfigFile.text(.current, generation: generation - 1)
        for name in ["slideshow", "cmd+shift+f"] { XCTAssertFalse(before.contains(name), name) }
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.generation, generation - 1)
            XCTAssertEqual(reading.config.slideshowInterval, 3, "the default, before the file has it")
            XCTAssertTrue(reading.config.slideshowLoop)
            XCTAssertFalse(reading.config.slideshowShuffle)
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+f"), context: .normal), .actions([.slideshow]))
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+f"), context: .zoomed), .actions([.slideshow]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [["cmd+shift+f"]], "vim \(vim)")
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(table), upgraded)
            XCTAssertGreaterThan(upgraded.range(of: table)!.lowerBound, upgraded.range(of: "\n[keys.zoomed]")!.lowerBound,
                                 "a table the file lacks goes at its end")
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.hasPrefix("\"view.slideshow\"") }, [key], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertEqual(try AppConfig.parse(toml: upgraded).warnings, [])
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        // An interval the file sets already (by hand, a warning then) and its own line on cmd+shift+f: kept.
        for defaults in [false, true] {
            var editor = ConfigEditor(text: before)
            try editor.set("defaults", in: "keymap", to: .bool(defaults))
            try editor.set("interval", in: "slideshow", to: .float(10))
            let text = editor.text.replacingOccurrences(of: "\n[keys.zoomed]",
                                                        with: "\"cmd+shift+f\" = \"file.reveal\"\n\n[keys.zoomed]")
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.slideshowInterval, 10)
            XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+f"), context: .normal), .actions([.reveal]))
            XCTAssertEqual(reading.added.filter { $0.generation == generation }.map(\.keys), [])
            let (kept, _) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertFalse(kept.contains("view.slideshow"), kept)
            XCTAssertEqual(kept.components(separatedBy: "\ninterval = ").count, 2, kept)
            XCTAssertTrue(kept.contains("\nloop = true"), kept)
            XCTAssertEqual(try AppConfig.read(toml: kept).config, reading.config)
        }
        // Out of range: refused with its line, the rest applies.
        XCTAssertThrowsError(try AppConfig(toml: "[slideshow]\ninterval = 0.1\n"))
    }

    /// The generation of the import window's `[import] to` and `folder` and its `cmd+shift+i` (`app.import`, #131): a full file of
    /// the generation before has the key and the defaults at once and gets them once, the table at the end of the file and the
    /// key at the end of `[keys]`, with the vim layer on or off. A line of the file's own on the key is kept.
    func testAFileOfTheGenerationBeforeGetsTheImport() throws {
        // (The others came later: the tests below.)
        let settings = ConfigFile.settings.filter { $0.table == "import" }
        XCTAssertEqual(settings.map(\.key), ["to", "folder", "backup", "open_on_card"])
        let generation = settings[0].generation
        XCTAssertEqual(settings[1].generation, generation)
        XCTAssertEqual(Keymap.defaultBindings.filter { $0.actions == [.importPhotos] }.map(\.generation), [generation])
        let table = "\n[import]\n" + settings.map { ConfigFile.commented("\($0.key) = \($0.value(.default).tomlText)", $0.comment) }
            .joined(separator: "\n") + "\n"
        XCTAssertTrue(ConfigFile.defaultText.contains(table))
        let before = ConfigFile.text(.current, generation: generation - 1)
        for name in ["import", "cmd+shift+i"] { XCTAssertFalse(before.contains(name), name) }
        for vim in [false, true] {
            let text = vim ? before.replacingOccurrences(of: "vim = false ", with: "vim = true  ") : before
            let reading = try AppConfig.read(toml: text)
            XCTAssertEqual(reading.config.importTo, "~/Pictures")
            XCTAssertEqual(reading.config.importFolder, "{date}")
            for context in [KeyContext.normal, .zoomed] {
                XCTAssertEqual(reading.config.keymap.resolve(seq("cmd+shift+i"), context: context), .actions([.importPhotos]), "vim \(vim)")
            }
            let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text))
            XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
            XCTAssertTrue(upgraded.contains(table), upgraded)
            XCTAssertEqual(appendedKeys(upgraded).filter { $0.contains("app.import") }, ["\"app.import\" = \"cmd+shift+i\""], upgraded)
            XCTAssertEqual(try AppConfig.read(toml: upgraded).config, reading.config)
            XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        }
        let own = before.replacingOccurrences(of: "\n[keys.zoomed]", with: "\"cmd+shift+i\" = \"file.reveal\"\n\n[keys.zoomed]")
        XCTAssertEqual(try AppConfig.read(toml: own).config.keymap.resolve(seq("cmd+shift+i"), context: .normal), .actions([.reveal]))
        XCTAssertFalse(try XCTUnwrap(ConfigStore.upgraded(own)).0.contains("app.import"))
        // A folder Peekaboo cannot find is refused; an empty one inside To is To.
        for wrong in ["to = \"\"", "to = \"./Pictures\"", "to = 3", "folder = 3"] {
            XCTAssertThrowsError(try AppConfig(toml: "[import]\n\(wrong)\n"), wrong)
        }
        XCTAssertEqual(try AppConfig(toml: "[import]\nto = \"/Volumes/Shoots\"\nfolder = \"\"\n").importFolder, "")
    }

    /// The generation of the import's second place, `[import] backup` (#131): a full file of the generation before has none at once
    /// and gets the line once, at the end of `[import]`; one that names a second place already keeps it.
    func testAFileOfTheGenerationBeforeGetsTheSecondPlace() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["import", "backup"] }), generation = setting.generation
        XCTAssertEqual(setting.value(.default), .string(""))
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("backup"))
        let mine = before.replacingOccurrences(of: "to = \"~/Pictures\" ", with: "to = \"/Volumes/Shoots\" ")
        XCTAssertNotEqual(mine, before)
        XCTAssertEqual(try AppConfig(toml: mine).importBackup, "")
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(mine))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertTrue(upgraded.contains("\n" + ConfigFile.commented("backup = \"\"", setting.comment) + "\n"), upgraded)
        XCTAssertEqual(try AppConfig(toml: upgraded).importTo, "/Volumes/Shoots")
        XCTAssertEqual(try AppConfig(toml: upgraded).importBackup, "")
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        let own = before.replacingOccurrences(of: "\n[import]\n", with: "\n[import]\nbackup = \"/Volumes/Backup\"\n")
        XCTAssertNotEqual(own, before)
        XCTAssertEqual(try AppConfig(toml: try XCTUnwrap(ConfigStore.upgraded(own)).0).importBackup, "/Volumes/Backup")
        for right in ["", "~", "~/Backup", "/Volumes/Backup"] {
            XCTAssertEqual(try AppConfig(toml: "[import]\nbackup = \"\(right)\"\n").importBackup, right)
        }
        for wrong in ["\"Backup\"", "\"./Backup\"", "true"] {
            XCTAssertThrowsError(try AppConfig(toml: "[import]\nbackup = \(wrong)\n"), wrong)
        }
    }

    /// The generation of `[import] open_on_card` (#131): a full file of the generation before has it off and gets the line once, at the
    /// end of `[import]`; one that has it on already keeps it so.
    func testAFileOfTheGenerationBeforeGetsOpenOnCard() throws {
        let setting = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["import", "open_on_card"] }), generation = setting.generation
        XCTAssertEqual(generation, 36)
        let before = ConfigFile.text(.current, generation: generation - 1)
        XCTAssertFalse(before.contains("open_on_card"))
        XCTAssertFalse(try AppConfig(toml: before).importOpenOnCard)
        let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(before))
        XCTAssertEqual(upgrade, .appended(from: generation - 1, to: ConfigFile.generation))
        XCTAssertTrue(upgraded.contains("\n" + ConfigFile.commented("open_on_card = false", setting.comment) + "\n"), upgraded)
        XCTAssertEqual(try AppConfig(toml: upgraded), try AppConfig(toml: before))
        XCTAssertNil(ConfigStore.upgraded(upgraded), "once")
        let own = before.replacingOccurrences(of: "\n[import]\n", with: "\n[import]\nopen_on_card = true\n")
        XCTAssertNotEqual(own, before)
        XCTAssertTrue(try AppConfig(toml: try XCTUnwrap(ConfigStore.upgraded(own)).0).importOpenOnCard)
        XCTAssertThrowsError(try AppConfig(toml: "[import]\nopen_on_card = \"yes\"\n"))
    }

    // MARK: Upgrading the files of earlier versions

    /// Every starter file a version wrote, untouched, becomes the full file; a byte order mark, CRLF line ends and the
    /// line ends at the end of the file do not count.
    func testAnUntouchedStarterFileBecomesTheFullFile() throws {
        XCTAssertEqual(LegacyConfigFiles.starters.count, 5)
        for starter in LegacyConfigFiles.starters {
            for text in ["\u{FEFF}" + starter, starter.replacingOccurrences(of: "\n", with: "\r\n"), String(starter.dropLast()),
                         starter + "\n\n", starter] {
                let (upgraded, upgrade) = try XCTUnwrap(ConfigStore.upgraded(text), String(text.prefix(60)))
                XCTAssertEqual(upgrade, .rewroteStarter)
                XCTAssertEqual(upgraded, ConfigFile.defaultText)
            }
        }
    }

    /// Any file with an active line, or that is not a starter file exactly, is the user's: never rewritten. A starter
    /// file the user wrote in without changing what it applies keeps what they wrote.
    func testOtherFilesAreLeftAsTheyAre() throws {
        let starter = LegacyConfigFiles.releasedStarter
        let cases = [
            starter.replacingOccurrences(of: "# [view]\n# background = \"black\"", with: "[view]\nbackground = \"gray\""),
            starter.replacingOccurrences(of: "# [view]\n", with: "[view]\n"),  // a table, no setting
            "# my notes\n# [view]\n# background = \"gray\"\n",  // comments, not a starter file
            // The starter file with the user's notes, a binding of theirs commented out for now, a commented-out value
            // changed, a line deleted.
            starter + "# Slot 1 is the client folder.\n# \"s\" = \"file.move:keep\"   # my keep key, off for now\n",
            starter.replacingOccurrences(of: "# background = \"black\" ", with: "# background = \"gray\"  "),
            starter.replacingOccurrences(of: "# star = \"★\"                    # 3 stars -> Finder tag \"★★★\"\n", with: ""),
            "# Peekaboo configuration: my own\n",
            "",
            "\n\n",
            "[view]\nbackground = \"gray\"\n",
            "[keymap]\ndefaults = false\n[keys]\n\"n\" = \"nav.next\"\n",  // an empty-start keymap of the user's, no generation
            "[view]\nbackground = \"pink\"\n",  // an error: the user's to fix
            starter + "[view\n",
            ConfigFile.defaultText,  // this generation
            ConfigFile.defaultText.replacingOccurrences(of: "generation = 1 ", with: "generation = 7 "),  // a newer version's
        ]
        for text in cases {
            XCTAssertNotEqual(text, starter)
            XCTAssertNil(ConfigStore.upgraded(text), text)
        }
    }

    /// Through the store, as a second after launch: atomic, the link and the permissions kept, applied at once.
    func testTheStoreUpgradesAStarterFileInPlace() throws {
        let real = directory.appendingPathComponent("dotfiles/peekaboo.toml")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(LegacyConfigFiles.releasedStarter.utf8).write(to: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
        let link = directory.appendingPathComponent("config.toml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let store = ConfigStore(url: link)
        store.load()
        XCTAssertTrue(store.config.keymapDefaults)
        var notified = 0
        let observer = NotificationCenter.default.addObserver(forName: ConfigStore.didLoadNotification, object: store,
                                                              queue: nil) { _ in notified += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertEqual(upgrade(store), .rewroteStarter)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), real.path, "still a link")
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), ConfigFile.defaultText)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(store.config.keymapDefaults, "applied")
        XCTAssertEqual(store.config.keymap, Keymap.default)
        XCTAssertEqual(store.text, ConfigFile.defaultText)
        XCTAssertEqual(notified, 1)
        XCTAssertEqual(upgrade(store), .nothing, "nothing more to do")
        XCTAssertEqual(notified, 1)
    }

    func testTheStoreNeverCreatesOrTouchesAnotherFile() throws {
        let url = directory.appendingPathComponent("config.toml")
        let store = ConfigStore(url: url)
        XCTAssertEqual(upgrade(store), .nothing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "no file is created")
        let mine = Data("# mine\n[view]\nbackground = \"gray\"\n".utf8)
        try mine.write(to: url)
        let notUTF8 = Data(Array("# Peekaboo configuration caf".utf8) + [0xE9] + Array("\n".utf8))
        for bytes in [mine, notUTF8] {
            try bytes.write(to: url)
            let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            XCTAssertEqual(upgrade(store), .nothing)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, modified)
        }
    }

    /// `app.config_file`: the full file when there is none, the starter file brought up to date, a file of the user's
    /// as it is.
    func testPrepareFileForTheEditor() throws {
        let url = directory.appendingPathComponent("nested/config.toml")
        let store = ConfigStore(url: url)
        XCTAssertEqual(prepare(store), url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), ConfigFile.defaultText)
        XCTAssertFalse(store.config.keymapDefaults, "applied")
        try Data(LegacyConfigFiles.releasedStarter.utf8).write(to: url)
        XCTAssertEqual(prepare(store), url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), ConfigFile.defaultText)
        try Data("[view]\nbackground = \"gray\"\n".utf8).write(to: url)
        XCTAssertEqual(prepare(store), url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[view]\nbackground = \"gray\"\n")
    }

    /// A Settings change to an untouched starter file writes the full file with the change.
    func testAnEditOfAStarterFileWritesTheFullFile() throws {
        let url = directory.appendingPathComponent("config.toml")
        try Data(LegacyConfigFiles.releasedStarter.utf8).write(to: url)
        let store = ConfigStore(url: url)
        store.load()
        let done = expectation(description: "edited")
        store.edit({ try $0.set("background", in: "view", to: .string("gray")) }) { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text, ConfigFile.defaultText.replacingOccurrences(of: "background = \"black\"   ", with: "background = \"gray\"    "))
        XCTAssertEqual(store.config.background, "gray")
        XCTAssertEqual(store.config.keymap, Keymap.default)
    }

    private func upgrade(_ store: ConfigStore) -> ConfigStore.Upgrade? {
        let done = expectation(description: "upgraded")
        var result: ConfigStore.Upgrade?
        store.upgradeFile { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return result
    }

    private func prepare(_ store: ConfigStore) -> URL? {
        let done = expectation(description: "prepared")
        var url: URL?
        store.prepareFile { url = try? $0.get(); done.fulfill() }
        wait(for: [done], timeout: 5)
        return url
    }
}
