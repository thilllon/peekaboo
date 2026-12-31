import Foundation

/// The config.toml Peekaboo writes: every setting active at its built-in default, with its comment, then the whole
/// default keymap (`[keymap] defaults = false`: the file is the keymap). It is generated from `AppConfig.default` and
/// `Keymap.defaultGroups`, so the file and the code never disagree (`ConfigFileTests` parses it back). Lines that are not
/// defaults (slots, apps, more bindings, `"none"`) are commented-out examples; settings that are planned but not read
/// yet are only named in prose.
///
/// Later versions: every setting and default binding carries the file generation that added it. A full file records its
/// own in `[keymap] generation`, and gets the newer ones appended once (`ConfigStore.upgradeFile`, docs/CONFIG.md ›
/// Later versions).
public enum ConfigFile {
    /// One setting of the file: where it lives, its comment, the generation that added it, and its value in a config
    /// as the file spells it (the inverse of `ConfigReader`; `ConfigFileTests` round-trips every one).
    struct Setting: Sendable {
        let table: String
        let key: String
        let comment: String
        let generation: Int
        let value: @Sendable (AppConfig) -> TOMLValue

        init(_ table: String, _ key: String, _ comment: String, generation: Int = 1,
             _ value: @escaping @Sendable (AppConfig) -> TOMLValue) {
            self.table = table
            self.key = key
            self.comment = comment
            self.generation = generation
            self.value = value
        }

        var path: [String] { [table, key] }
    }

    /// Every setting, in file order (`keymap.defaults` and `keymap.generation` describe the file itself and are written
    /// with the keymap). A setting added later gets the next generation, so that full files written before get it
    /// appended; `ConfigFileTests.testGenerationOneIsFrozen` fails for one that does not.
    static let settings: [Setting] = [
        // Generation 6 (#120): full files written before get it appended once, in a [general] table of its own.
        Setting("general", "recursive", "a folder opened alone shows the photos of its subfolders too", generation: 6) {
            .bool($0.recursive)
        },
        // Generation 13 (#107): full files written before get it appended once, at the end of [general].
        Setting("general", "pair_raw_jpeg",
                "a RAW and a JPEG of the same name are one photo, shown as the JPEG; moves, copies and the Trash take the RAW along",
                generation: 13) {
            .bool($0.pairRawJPEG)
        },
        // Generation 18 (#118): full files written before get them appended once, at the end of [general].
        Setting("general", "sort",
                "name | modified | size | captured (oldest, smallest first), each with -desc for the reverse: \"modified-desc\" is newest first",
                generation: 18) {
            .string($0.sort.rawValue)
        },
        Setting("general", "wrap", "next on the last photo goes to the first, previous on the first to the last",
                generation: 18) {
            .bool($0.wrap)
        },
        // Generation 26 (#205): full files written before get it appended once, at the end of [general].
        Setting("general", "merge_folders",
                "with sort = \"captured\", the photos of all the folders opened are one timeline, not folder after folder",
                generation: 26) {
            .bool($0.mergeFolders)
        },
        Setting("view", "background", "black | gray | checker   (cycle with b)") { .string($0.background) },
        Setting("view", "keep_zoom", "keep zoom and pan when moving to another image (toggle: shift+z)") { .bool($0.keepZoom) },
        Setting("view", "zoom_step", "factor of one zoom.in / zoom.out step") { .float($0.zoomStep) },
        Setting("view", "refine_delay_ms", "pause after a zoom gesture before the high-quality re-render") {
            .integer($0.refineDelayMs)
        },
        // Generation 3 (#100): full files written before get it appended once.
        Setting("view", "resume", "a folder opens at the photo last shown in it (a file opens as itself)", generation: 3) {
            .bool($0.resume)
        },
        // Generation 9 (#112): full files written before get it appended once, at the end of [view].
        Setting("view", "pixel_grid", "draw the pixel grid at 800 % and beyond, not at fit or fill (toggle: ')",
                generation: 9) {
            .bool($0.pixelGrid)
        },
        // Generation 10 (#113): full files written before get it appended once, at the end of [view].
        Setting("view", "fit", "always (smaller photos are enlarged to the window) | shrink (they show at 100 %)",
                generation: 10) {
            .string($0.fit.rawValue)
        },
        // Generation 12 (#114): full files written before get them appended once, at the end of [view].
        Setting("view", "resample_filter", "lanczos3 | crisp | soft   (kernel of the sharp re-render, zoomed out or in)",
                generation: 12) {
            .string($0.resampleFilter.rawValue)
        },
        Setting("view", "sharpness", "-2 ... 2: that kernel narrower (sharper) or wider (softer)", generation: 12) {
            .float($0.sharpness)
        },
        Setting("view", "anti_ringing", "keep that kernel's halos at hard edges within the neighbouring pixels", generation: 12) {
            .bool($0.antiRinging)
        },
        // Generation 14 (#105): full files written before get it appended once, at the end of [view].
        Setting("view", "face_zoom", "find faces in the background, for the face zoom (shift+f: 100 % on a face, again: the next)",
                generation: 14) {
            .bool($0.faceZoom)
        },
        // Generation 22 (#116): full files written before get it appended once, at the end of [view].
        Setting("view", "exposure_boost",
                "0.25 ... 4: stops the exposure boost brightens the view by (opt+e; the file never changes)", generation: 22) {
            .float($0.exposureBoost)
        },
        Setting("fullscreen", "mode", "instant (borderless, no Space animation) | native (macOS Space)") {
            .string($0.fullscreen.rawValue)
        },
        Setting("fullscreen", "avoid_notch", "keep the image below the camera housing on notched displays") {
            .bool($0.avoidNotch)
        },
        Setting("hud", "mode", "off | minimal | full   (cycle with i)") { .string($0.hud.rawValue) },
        // Generation 28 (#128): full files written before get it appended once, at the end of [hud].
        Setting("hud", "font_size", "9 ... 36: points of the info line; toasts, messages and the help follow in proportion",
                generation: 28) {
            .float($0.hudFontSize)
        },
        Setting("cache", "memory_mb", "decoded-image budget in MB, or \"auto\" (derived from installed memory)") {
            $0.cacheBudgetMB.map(TOMLValue.integer) ?? .string("auto")
        },
        Setting("rating", "storage", "finder-tags | none") { .string($0.ratingStorage.rawValue) },
        Setting("rating", "star", "3 stars -> Finder tag \"★★★\"") { .string($0.starCharacter) },
        Setting("rating", "auto_advance", "true: plain 0-9 / p / x / u also go to the next image (shift+key always does)") {
            .bool($0.autoAdvance)
        },
        // Generation 17 (#108): full files written before get it appended once, at the end of [rating].
        Setting("rating", "xmp", "count camera and XMP sidecar ratings; write rating, label, flag to RAW sidecars (.xmp)",
                generation: 17) {
            .bool($0.ratingXMP)
        },
        // The cull counter (#99): generation 4, so a full file of 1 to 3 gets them once.
        Setting("cull", "target", "the picks to cull down to: the HUD shows Picks 37/40 (0: no target)", generation: 4) {
            .integer($0.cullTarget)
        },
        Setting("cull", "min_rating", "the HUD counts the photos rated this or more: ★3+ 112 (0: no count)", generation: 4) {
            .integer($0.cullMinRating)
        },
        // Generation 16 (#106): full files written before get it appended once, at the end of [cull].
        Setting("cull", "burst_gap",
                "seconds: photos one camera took this close together are a burst (opt+right / opt+left, shift+b)",
                generation: 16) {
            .float($0.burstGap)
        },
        // Generation 19 (#123): full files written before get them appended once, in a [slideshow] table of their own.
        Setting("slideshow", "interval", "seconds each photo stays on screen (cmd+shift+f starts and stops it)",
                generation: 19) {
            .float($0.slideshowInterval)
        },
        Setting("slideshow", "loop", "after the last photo, start again at the first (false: stop there)", generation: 19) {
            .bool($0.slideshowLoop)
        },
        Setting("slideshow", "shuffle", "play the photos browsed in a random order", generation: 19) {
            .bool($0.slideshowShuffle)
        },
        // Generation 32 (#131): full files written before get them appended once, in an [import] table of their own.
        Setting("import", "to", "where the import window (cmd+shift+i) copies photos to", generation: 32) { .string($0.importTo) },
        Setting("import", "folder",
                "the folder it makes there: {date} {year} {month} {day} {card}; / for one inside another (\"\": none)", generation: 32) {
            .string($0.importFolder)
        },
        // Generation 35 (#131): full files written before get it appended once, at the end of [import].
        Setting("import", "backup", "a second folder, best on another disk, that every photo is copied to as well (\"\": none)",
                generation: 35) {
            .string($0.importBackup)
        },
        // Generation 36 (#131): full files written before get it appended once, at the end of [import].
        Setting("import", "open_on_card", "open the import window when a card is put in while Peekaboo runs", generation: 36) {
            .bool($0.importOpenOnCard)
        },
        Setting("decode", "hdr", "gain-map and PQ / HLG photos in HDR (10-15x the SDR decode time; PEEKABOO_HDR=1 forces it)") {
            .bool($0.decodeHDR)
        },
        Setting("decode", "fast_path", "ImageIO's private IOSurface path (false: public path only; PEEKABOO_NO_IOSURFACE_SPI=1)") {
            .bool($0.fastPath)
        },
        // Generation 8 (#97): full files written before get it appended once, at the end of [decode].
        Setting("decode", "embedded_jpeg", "a RAW at 100 % shows the camera's full-size JPEG when it has one (j: its RAW decode)",
                generation: 8) {
            .bool($0.embeddedJPEG)
        },
        Setting("debug", "trace", "timestamped trace lines on stderr (PEEKABOO_TRACE=1 forces it)") { .bool($0.trace) },
        Setting("updates", "check", "look for a new release when online (never during launch, at most hourly)") {
            .bool($0.updates.check)
        },
        Setting("updates", "auto_install", "download it in the background and install it when Peekaboo quits") {
            .bool($0.updates.autoInstall)
        },
        Setting("keymap", "vim", "add the vim layer (h j k l, g g, G, d d, y y, y p ...) on keys [keys] leaves free") {
            .bool($0.vimKeys)
        },
    ]

    /// The generation a file written now records: the newest of the settings' and default bindings'. A literal, so that
    /// reading a file of this generation (at launch) never builds the tables; `ConfigFileTests` checks it. Raise it
    /// with the generation of a new setting or default binding. 2: the image list's `t` (`view.image_list`, #93). 3:
    /// `view.resume` (#100). 4: the cull counter's `[cull]` (#99) and auto-advance's `a` (`meta.auto_advance`, #101). 5:
    /// the filter's `shift+v` (`view.filter:same`, #98). 6: `general.recursive` and the next and previous folder's
    /// `opt+down` / `opt+up` (#120). 7: every reject to the Trash's `cmd+shift+backspace` (`file.trash_rejects`, #109).
    /// 8: `decode.embedded_jpeg` and the RAW decode's `j` (`view.raw`, #97).
    /// 9: the pixel grid's `[view] pixel_grid` and its `'` (`view.pixel_grid`, #112). 10: `view.fit` (#113). 11: 100 % while
    /// held's `` ` `` (`zoom.hold`, #110).
    /// 12: the high-quality pass's `[view] resample_filter`, `sharpness` and `anti_ringing` (#114).
    /// 13: RAW+JPEG pairs' `[general] pair_raw_jpeg` (#107).
    /// 14: the face zoom's `[view] face_zoom` and its `shift+f` (`zoom.face`, #105).
    /// 15: compare's `shift+s` and `shift+d` (`view.compare:2`, `view.compare:4`, #104).
    /// 16: the bursts' `cull.burst_gap`, `opt+right` / `opt+left` (`nav.next_burst`, `nav.prev_burst`) and `shift+b`
    /// (`view.bursts`, #106).
    /// 17: `rating.xmp` (#108). 18: `general.sort` and `general.wrap` (#118).
    /// 19: the slideshow's `[slideshow]` and its `cmd+shift+f` (`view.slideshow`, #123).
    /// 20: the share sheet's `cmd+shift+s` (`file.share`, #122).
    /// 21: the camera clock's `shift+o` (`view.sync_clock`, #119).
    /// 22: the inspection overlays' `opt+h`, `opt+c`, `opt+f` and `opt+e` (`view.histogram`, `view.clipping`,
    /// `view.focus_peaking`, `view.exposure_boost`) and `[view] exposure_boost` (#116).
    /// 23: the metadata window's `cmd+i` (`view.metadata`, #121).
    /// 24: the AF point zoom's `shift+a` (`zoom.af_point`, #117).
    /// 25: renaming's `f2` (`file.rename`) and `shift+f2` (`batch.picks:file.rename`, #125).
    /// 26: `general.merge_folders` (#205).
    /// 27: the photo on screen in HDR, `opt+d` (`view.hdr`, #130).
    /// 28: the HUD's text size, `hud.font_size` (#128).
    /// 29: printing's `cmd+p` (`file.print`) and `cmd+shift+p` (`batch.picks:file.print`, #133).
    /// 30: the thumbnail grid's `shift+t` (`view.grid`, #115).
    /// 31: saving the rotation on screen into the JPEG, `cmd+s` (#126).
    /// 32: the import window's `[import] to` and `folder` and its `cmd+shift+i` (`app.import`, #131).
    /// 33: exporting's `cmd+e` (`file.export`) and `cmd+shift+e` (`batch.picks:file.export`, #127).
    /// 34: the thumbnail grid's selection, `cmd+a`, `cmd+shift+a`, `cmd+opt+i` and `cmd+opt+a` (`select.all`, `select.none`,
    /// `select.invert`, `select.again`, #115).
    /// 35: the second place of an import, `[import] backup` (#131).
    /// 36: the import window that opens by itself, `[import] open_on_card` (#131).
    public static let generation = 36

    /// The full file of the built-in configuration (what `app.config_file` creates, and what a Settings change starts
    /// from when there is no file).
    public static let defaultText = text()

    /// The full file for `schema` up to `generation` (default: the schema's), with the settings of `config`.
    static func text(_ schema: ConfigSchema = .current, generation: Int? = nil, settings config: AppConfig = .default) -> String {
        let generation = generation ?? schema.generation
        var lines = header
        func table(_ name: String, comment: String? = nil) {
            lines.append("")
            lines.append(commented("[\(name)]", comment))
        }
        let settings = schema.settings.filter { $0.generation <= generation }
        // A table whose settings came later (`[cull]` in a file of generation 2) is not written either.
        for name in settingTables where settings.contains(where: { $0.table == name }) {
            table(name)
            for setting in settings where setting.table == name { lines.append(line(setting, config)) }
        }
        table("slots", comment: "destinations for file.move:<slot> / file.copy:<slot>; opt+N moves, opt+shift+N copies")
        lines += slotExamples
        table("apps", comment: "for file.open_with:<name>: a bundle id, an app name or a path")
        lines += appExamples
        table("keymap")
        lines.append(commented("defaults = false", "false: [keys] below is the whole keymap (true: the built-in one, with [keys] on top)"))
        for setting in settings where setting.table == "keymap" { lines.append(line(setting, config)) }
        lines.append(commented("generation = \(generation)", "the default keys and settings of later versions this file has"))
        return lines.joined(separator: "\n") + "\n\n" + keysText(schema, generation: generation)
    }

    /// The `[keys]` and `[keys.zoomed]` sections of the full file: the default bindings of `generation`, in their groups,
    /// then examples (Reset All in Settings writes them anew).
    static func keysText(_ schema: ConfigSchema = .current, generation: Int? = nil) -> String {
        let generation = generation ?? schema.generation
        var lines: [String] = []
        for (context, name, comment, examples) in [
            (KeyContext.normal, "keys", "the whole keymap: delete a key to unbind it, change it to move the binding", keyExamples),
            (.zoomed, "keys.zoomed", "while zoomed in beyond fit; keys not bound here work as in [keys]", zoomedExamples),
        ] {
            if !lines.isEmpty { lines.append("") }
            lines.append(commented("[\(name)]", comment))
            for group in schema.keyGroups {
                let bindings = group.bindings.filter { $0.context == context && $0.generation <= generation }
                guard !bindings.isEmpty else { continue }
                lines.append("# " + group.title)
                lines += bindings.flatMap(Self.lines)
            }
            lines += examples
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The tables of settings, in file order (`[keymap]` comes with the keys).
    private static let settingTables = ["general", "view", "fullscreen", "hud", "cache", "rating", "cull", "slideshow",
                                        "import", "decode", "debug", "updates"]

    private static let header = [
        "# Peekaboo configuration: every setting at its built-in default, and the whole keymap.",
        "# Saving this file applies it at once. An error shows as a toast with its line number, and the",
        "# previous configuration stays active; an unknown key is skipped with a warning, and the rest",
        "# applies. Reference: docs/CONFIG.md in the Peekaboo repository.",
        "# A setting you delete keeps its built-in default; a key you delete from [keys] is unbound.",
        "# Settings and default keys that later versions add are appended once, with their defaults.",
        "#",
        "# Planned, not read yet (skipped with a warning if set): general.include_hidden,",
        "# general.open_multiple, general.keep_running, general.escape,",
        "# the [loading] table, view.actual, fullscreen.hide_cursor_ms, hud.position, hud.autohide_ms,",
        "# hud.toast_ms, cache.prefetch_ahead, cache.prefetch_behind and cache.preview_count.",
    ]

    private static let slotExamples = [
        "# 1 = \"~/Pictures/Keep\"",
        "# 2 = \"~/Pictures/Later\"",
        commented("# 3 = \"./_rejects\"", "relative = next to the current image"),
        "# keep = \"~/Pictures/Keep\"",
    ]

    private static let appExamples = [
        commented("# editor = \"com.pixelmatorteam.pixelmator.x\"", "e opens the app named editor", column: 46),
        "# preview = \"com.apple.Preview\"",
    ]

    private static let keyExamples = [
        "",
        "# More keys, as examples (a key is bound once per table; an action may have several):",
        commented("# \"file.move:keep\" = \"s\"", "one-key keep (needs the keep slot above)", column: 46),
        commented("# \"o\" = \"file.open_with:preview\"", "needs the preview app above", column: 46),
        commented("# \"ctrl+x o\" = \"exec:open -a ImageOptim {path}\"", "a sequence: ctrl+x, then o", column: 56),
        commented("# \"ctrl+x p\" = \"exec:open -a 'Pixelmator Pro' {path}\"", "{path} is passed safely quoted",
                  column: 56),
        commented("# \"ctrl+x w\" = \"file.export:size=2048 to=./Web\"", "a smaller JPEG without the location", column: 56),
        commented("# \"d d\" = \"none\"", "with vim = true: \"none\" unbinds a key of the vim layer", column: 46),
    ]

    private static let zoomedExamples = [
        "",
        commented("# \"space\" = \"pan.down\"", "an example: space pans down instead of going to the next image",
                  column: 46),
    ]

    /// `setting` with `config`'s value and its comment.
    private static func line(_ setting: Setting, _ config: AppConfig) -> String {
        commented(TOMLEditor.spelling(key: setting.key, quoted: false) + " = " + setting.value(config).tomlText,
                  setting.comment)
    }

    /// The file's lines of a default binding: `"action" = key(s)` for one action, one `"key" = [actions]` per key for
    /// an action list (the parser reads both).
    static func lines(_ binding: Keymap.DefaultBinding) -> [String] {
        if binding.actions.count == 1 {
            let keys: TOMLValue = binding.keys.count == 1 ? .string(binding.keys[0]) : .array(binding.keys.map(TOMLValue.string))
            return [TOMLValue.string(binding.actions[0].id).tomlText + " = " + keys.tomlText]
        }
        let actions = TOMLValue.array(binding.actions.map { .string($0.id) }).tomlText
        return binding.keys.map { TOMLValue.string($0).tomlText + " = " + actions }
    }

    /// `text` with `# comment` at `column` (at least one space before it), or `text` alone.
    static func commented(_ text: String, _ comment: String?, column: Int = 30) -> String {
        guard let comment else { return text }
        return text + String(repeating: " ", count: max(1, column - text.count)) + "# " + comment
    }
}

/// What a full config file holds, each part with the file generation that added it. `.current` is this version's
/// (`ConfigFile.settings`, `Keymap.defaultGroups`); tests make others to play later versions.
struct ConfigSchema: Sendable {
    let settings: [ConfigFile.Setting]
    let keyGroups: [Keymap.DefaultGroup]
    /// The newest generation of its settings and bindings: what a file written now records.
    let generation: Int

    init(settings: [ConfigFile.Setting], keyGroups: [Keymap.DefaultGroup]) {
        self.settings = settings
        self.keyGroups = keyGroups
        let bindings = keyGroups.flatMap(\.bindings)
        generation = max(1, settings.map(\.generation).max() ?? 1, bindings.map(\.generation).max() ?? 1)
    }

    var bindings: [Keymap.DefaultBinding] { keyGroups.flatMap(\.bindings) }

    static let current = ConfigSchema(settings: ConfigFile.settings, keyGroups: Keymap.defaultGroups)
}
