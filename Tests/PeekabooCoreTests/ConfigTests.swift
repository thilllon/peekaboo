import XCTest
@testable import PeekabooCore

final class ConfigTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func errors(_ text: String) -> [String] {
        do {
            _ = try AppConfig(toml: text)
            return []
        } catch let error as ConfigError {
            return error.messages
        } catch {
            return ["\(error)"]
        }
    }

    func testEmptyFileIsTheDefault() throws {
        XCTAssertEqual(try AppConfig(toml: ""), AppConfig.default)
        XCTAssertEqual(try AppConfig(toml: "# only comments\n\n"), AppConfig.default)
        // The starter file of earlier versions (all comments) changes nothing.
        XCTAssertEqual(LegacyConfigFiles.releasedStarter.utf8.count, 3650, "the fixture is the released file, byte for byte")
        XCTAssertEqual(try AppConfig(toml: LegacyConfigFiles.releasedStarter), AppConfig.default)
        XCTAssertEqual(try AppConfig(toml: LegacyConfigFiles.firstStarter), AppConfig.default)
    }

    func testMapsEveryKey() throws {
        let config = try AppConfig(toml: """
        [view]
        background = "checker"
        keep_zoom = true
        zoom_step = 1.5
        refine_delay_ms = 120
        fit = "shrink"
        [fullscreen]
        mode = "native"
        avoid_notch = false
        [hud]
        mode = "full"
        [cache]
        memory_mb = 2048
        [rating]
        storage = "none"
        star = "*"
        auto_advance = true
        [keymap]
        defaults = true
        vim = true
        [slots]
        1 = "~/Pictures/Keep"
        keep = "./_keep"
        [apps]
        editor = "com.pixelmatorteam.pixelmator.x"
        """)
        XCTAssertEqual(config.background, "checker")
        XCTAssertTrue(config.keepZoom)
        XCTAssertEqual(config.zoomStep, 1.5)
        XCTAssertEqual(config.refineDelayMs, 120)
        XCTAssertEqual(config.fit, .shrink)
        XCTAssertEqual(AppConfig.default.fit, .always, "fit enlarges by default, as before #113")
        XCTAssertEqual(errors("[view]\nfit = \"contain\"\n").count, 1, "fit is always or shrink")
        XCTAssertEqual(AppConfig.default.burstGap, 2, "bursts: 2 s apart at most")
        XCTAssertEqual(try AppConfig(toml: "[cull]\nburst_gap = 0.25\n").burstGap, 0.25)
        XCTAssertEqual(try AppConfig(toml: "[cull]\nburst_gap = 10\n").burstGap, 10, "an integer too")
        XCTAssertEqual(errors("[cull]\nburst_gap = -1\n").count, 1, "the gap is 0 to 3600 s")
        XCTAssertEqual(errors("[cull]\nburst_gap = 4000\n").count, 1, "the gap is 0 to 3600 s")
        XCTAssertEqual(config.fullscreen, .native)
        XCTAssertFalse(config.avoidNotch)
        XCTAssertEqual(config.hud, .full)
        XCTAssertEqual(config.cacheBudgetMB, 2048)
        XCTAssertEqual(config.ratingStorage, AppConfig.RatingStorage.none)
        XCTAssertEqual(config.starCharacter, "*")
        XCTAssertEqual(config.keymap.resolve(KeyChord.sequence(spec: "3")!, context: .normal), .actions([.rate(3), .next]))
        XCTAssertEqual(config.slots, ["1": "~/Pictures/Keep", "keep": "./_keep"])
        XCTAssertEqual(config.apps, ["editor": "com.pixelmatorteam.pixelmator.x"])
        XCTAssertEqual(config.keymap.resolve(KeyChord.sequence(spec: "g g")!, context: .normal), .actions([.first]))
        XCTAssertEqual(try AppConfig(toml: "[cache]\nmemory_mb = \"auto\"\n").cacheBudgetMB, nil)
    }

    func testDecodeAndDebugSwitches() throws {
        XCTAssertFalse(AppConfig.default.decodeHDR)
        XCTAssertTrue(AppConfig.default.fastPath)
        XCTAssertFalse(AppConfig.default.trace)
        let config = try AppConfig(toml: "[decode]\nhdr = true\nfast_path = false\n[debug]\ntrace = true\n")
        XCTAssertTrue(config.decodeHDR)
        XCTAssertFalse(config.fastPath)
        XCTAssertTrue(config.trace)
        XCTAssertEqual(errors("[decode]\nhdr = \"yes\"\n"), ["config.toml:2: decode.hdr must be true or false, got string"])
        XCTAssertEqual(errors("[view]\nhdr = true\n"), ["config.toml:2: unknown key \"view.hdr\" (it belongs under [decode])"])
        XCTAssertEqual(errors("[decode]\ntrace = true\n"), ["config.toml:2: unknown key \"decode.trace\" (it belongs under [debug])"])
        // The keymap layers are kept as set, next to the keymap built from them.
        let layers = try AppConfig(toml: "[keymap]\ndefaults = false\nvim = true\n[rating]\nauto_advance = true\n")
        XCTAssertFalse(layers.keymapDefaults)
        XCTAssertTrue(layers.vimKeys)
        XCTAssertTrue(layers.autoAdvance)
        XCTAssertEqual(layers.keymap, Keymap.build(defaults: false, vim: true, autoAdvance: true))
    }

    /// `[view] pixel_grid` (#112): on by default, a boolean, and a key of `[view]` only.
    func testThePixelGridSetting() throws {
        XCTAssertTrue(AppConfig.default.pixelGrid)
        XCTAssertFalse(try AppConfig(toml: "[view]\npixel_grid = false\n").pixelGrid)
        XCTAssertTrue(try AppConfig(toml: "[view]\npixel_grid = true\n").pixelGrid)
        XCTAssertEqual(errors("[view]\npixel_grid = \"on\"\n"), ["config.toml:2: view.pixel_grid must be true or false, got string"])
        XCTAssertEqual(errors("[hud]\npixel_grid = true\n"), ["config.toml:2: unknown key \"hud.pixel_grid\" (it belongs under [view])"])
    }

    /// `[hud] font_size` (#128): 12 points by default, a number of 9…36.
    func testTheHUDFontSize() throws {
        XCTAssertEqual(AppConfig.default.hudFontSize, 12)
        XCTAssertEqual(try AppConfig(toml: "[hud]\nfont_size = 14\n").hudFontSize, 14)
        XCTAssertEqual(try AppConfig(toml: "[hud]\nfont_size = 36\n").hudFontSize, 36)
        XCTAssertEqual(try AppConfig(toml: "[hud]\nfont_size = 9.0\n").hudFontSize, 9)
        for value in ["8.9", "36.5", "\"large\""] {
            XCTAssertEqual(errors("[hud]\nfont_size = \(value)\n"), ["config.toml:2: hud.font_size must be a number in 9.0…36.0"], value)
        }
    }

    /// `[view] exposure_boost` (#116): 1 stop by default, a number of 0.25…4 stops, and a key of `[view]` only.
    func testTheExposureBoostSetting() throws {
        XCTAssertEqual(AppConfig.default.exposureBoost, 1)
        XCTAssertEqual(try AppConfig(toml: "[view]\nexposure_boost = 2.5\n").exposureBoost, 2.5)
        XCTAssertEqual(try AppConfig(toml: "[view]\nexposure_boost = 3\n").exposureBoost, 3)
        XCTAssertEqual(errors("[view]\nexposure_boost = 5\n"), ["config.toml:2: view.exposure_boost must be a number in 0.25…4.0"])
        XCTAssertEqual(errors("[view]\nexposure_boost = 0\n"), ["config.toml:2: view.exposure_boost must be a number in 0.25…4.0"])
        XCTAssertEqual(errors("[hud]\nexposure_boost = 1\n"),
                       ["config.toml:2: unknown key \"hud.exposure_boost\" (it belongs under [view])"])
    }

    /// The high-quality pass's `[view] resample_filter`, `sharpness` and `anti_ringing` (#114): Lanczos-3, 0 and on by
    /// default; only the kernels that fit the GPU budget (no `flat`), a sharpness of −2…+2, keys of `[view]` only.
    func testTheResamplingSettings() throws {
        XCTAssertEqual(AppConfig.default.resampleFilter, .lanczos3)
        XCTAssertEqual(AppConfig.default.sharpness, 0)
        XCTAssertTrue(AppConfig.default.antiRinging)
        XCTAssertEqual(ResampleFilter.allCases.map(\.rawValue), ["lanczos3", "crisp", "soft"])
        for filter in ResampleFilter.allCases {
            XCTAssertEqual(try AppConfig(toml: "[view]\nresample_filter = \"\(filter.rawValue)\"\n").resampleFilter, filter)
        }
        let config = try AppConfig(toml: "[view]\nresample_filter = \"soft\"\nsharpness = -1.5\nanti_ringing = false\n")
        XCTAssertEqual(config.resampleFilter, .soft)
        XCTAssertEqual(config.sharpness, -1.5)
        XCTAssertFalse(config.antiRinging)
        XCTAssertEqual(try AppConfig(toml: "[view]\nsharpness = 2\n").sharpness, 2, "an integer")
        XCTAssertEqual(errors("[view]\nresample_filter = \"flat\"\n"),
                       ["config.toml:2: view.resample_filter must be one of \"lanczos3\", \"crisp\", \"soft\""])
        XCTAssertEqual(errors("[view]\nsharpness = 2.5\n"), ["config.toml:2: view.sharpness must be a number in -2.0…2.0"])
        XCTAssertEqual(errors("[view]\nanti_ringing = 1\n"), ["config.toml:2: view.anti_ringing must be true or false, got integer"])
        XCTAssertEqual(errors("[hud]\nsharpness = 1\n"), ["config.toml:2: unknown key \"hud.sharpness\" (it belongs under [view])"])
        // `view.upscale_filter`, which files before #114 listed as planned, stays an unknown key: a value guessed for it
        // is skipped with a warning and the rest of the file applies, whatever the value.
        for guess in ["lanczos", "reference", "flat", "soft"] {
            let (read, warnings) = try AppConfig.parse(toml: "[view]\nupscale_filter = \"\(guess)\"\nsharpness = 1\n")
            XCTAssertEqual(warnings, ["config.toml:2: ignored unknown key \"view.upscale_filter\""], guess)
            XCTAssertEqual(read.resampleFilter, .lanczos3, guess)
            XCTAssertEqual(read.sharpness, 1, guess)
        }
    }

    /// `[view] face_zoom` (#105): on by default, a boolean, and a key of `[view]` only.
    func testTheFaceZoomSetting() throws {
        XCTAssertTrue(AppConfig.default.faceZoom)
        XCTAssertFalse(try AppConfig(toml: "[view]\nface_zoom = false\n").faceZoom)
        XCTAssertTrue(try AppConfig(toml: "[view]\nface_zoom = true\n").faceZoom)
        XCTAssertEqual(errors("[view]\nface_zoom = 1\n"), ["config.toml:2: view.face_zoom must be true or false, got integer"])
        XCTAssertEqual(errors("[hud]\nface_zoom = true\n"), ["config.toml:2: unknown key \"hud.face_zoom\" (it belongs under [view])"])
    }

    func testErrorsNameTheLine() {
        let messages = errors("""
        [view]
        background = "pink"
        upscale_filter = "lanczos"
        keep_zoom = "yes"
        [loading]
        [keys]
        "right" = "nav.nxt"
        "hyper+k" = "nav.next"
        "j" = "file.move:nowhere"
        "+" = "zoom.in"
        "shift+=" = "zoom.out"
        "q" = []
        "w" = 3
        [keys.other]
        "a" = "nav.next"
        """)
        XCTAssertEqual(messages, [
            "config.toml:2: view.background must be one of \"black\", \"gray\", \"checker\"",
            "config.toml:3: unknown key \"view.upscale_filter\"",
            "config.toml:4: view.keep_zoom must be true or false, got string",
            "config.toml:5: unknown table [loading]",
            "config.toml:7: unknown action \"nav.nxt\" (did you mean \"nav.next\"?)",
            "config.toml:8: \"hyper+k\": unknown modifier \"hyper\" (use cmd, opt, ctrl or shift)",
            "config.toml:9: unknown slot \"nowhere\" (add it under [slots])",
            "config.toml:11: \"shift+=\" is already bound on line 10",
            "config.toml:12: empty action list (use \"none\" to unbind)",
            "config.toml:13: expected an action string or a list of actions, got integer",
            "config.toml:14: unknown table [keys.other]",
            "config.toml:15: unknown key \"keys.other.a\" (bindings go in [keys] or [keys.zoomed])",
        ])
        // A batch's move or copy names a destination too (#124).
        XCTAssertEqual(errors("[keys]\n\"j\" = \"batch.picks:file.copy:nowhere\"\n"),
                       ["config.toml:2: unknown slot \"nowhere\" (add it under [slots])"])
        XCTAssertEqual(errors("a = \n"), ["config.toml:1: expected a value"])
        XCTAssertEqual(errors("background = \"gray\"\n"), ["config.toml:1: unknown key \"background\" (it belongs under [view])"])
        XCTAssertEqual(errors("[hud]\nvim = true\n"), ["config.toml:2: unknown key \"hud.vim\" (it belongs under [keymap])"])
        XCTAssertEqual(errors("\"k\" = \"nav.next\"\n"), ["config.toml:1: unknown key \"k\" (key bindings go under [keys])"])
        XCTAssertEqual(errors("[keys]\n\"1\" = \"meta.rate:9\"\n"), ["config.toml:2: unknown action \"meta.rate:9\" (check its argument)"])
        // A batch of what no batch runs says what one can run; a near miss of its name is suggested (#124).
        XCTAssertEqual(errors("[keys]\n\"1\" = \"batch.picks:file.reveal\"\n"),
                       ["config.toml:2: unknown action \"batch.picks:file.reveal\" (a batch runs file.trash, "
                        + "file.move:<target>, file.copy:<target>, file.open_with:<app>, file.rename, file.export, file.print, "
                        + "meta.rate:<n>, meta.label:<colour>, meta.flag:<flag> or exec:<command>)"])
        XCTAssertEqual(errors("[keys]\n\"1\" = \"batch.selected:file.reveal\"\n"), [])
        XCTAssertTrue(errors("[keys]\n\"1\" = \"batch.selected:file.delete\"\n")[0].hasSuffix(
            "or exec:<command>; on those selected also file.share, file.reveal, file.copy_image, file.copy_path, "
                + "file.copy_name and file.open_with_chooser)"))
        // A rename's template with an unknown placeholder says which (#125).
        XCTAssertEqual(errors("[keys]\n\"1\" = \"file.rename:{foo}\"\n"),
                       ["config.toml:2: unknown action \"file.rename:{foo}\" (unknown placeholder {foo} ("
                        + RenameTemplate.placeholderList + "; {{ and }} for braces))"])
        // Of a batch too, and in the spelling of the file Peekaboo writes (the action first), as any mistyped action there.
        for line in ["\"1\" = \"batch.filtered:file.rename:W-{indx:3}\"", "\"batch.filtered:file.rename:W-{indx:3}\" = \"1\""] {
            XCTAssertEqual(errors("[keys]\n\(line)\n"),
                           ["config.toml:2: unknown action \"batch.filtered:file.rename:W-{indx:3}\" (unknown placeholder {indx:3} ("
                            + RenameTemplate.placeholderList + "; {{ and }} for braces))"])
        }
        XCTAssertEqual(errors("[keys]\n\"nav.nxt\" = \"right\"\n"),
                       ["config.toml:2: unknown action \"nav.nxt\" (did you mean \"nav.next\"?)"])
        XCTAssertEqual(errors("[keys]\n\"rihgt\" = \"nav.next\"\n"), ["config.toml:2: \"rihgt\": unknown key \"rihgt\""])
        XCTAssertEqual(errors("[keys]\n\"1\" = \"batch.pick:file.trash\"\n"),
                       ["config.toml:2: unknown action \"batch.pick:file.trash\" (did you mean \"batch.picks\"?)"])
        XCTAssertEqual(errors("[keys]\n\"1\" = \"batch.select:file.trash\"\n\"2\" = \"select.non\"\n"),
                       ["config.toml:2: unknown action \"batch.select:file.trash\" (did you mean \"batch.selected\"?)",
                        "config.toml:3: unknown action \"select.non\" (did you mean \"select.none\"?)"])
        XCTAssertEqual(errors("[keys]\n\"1\" = [\"none\", \"nav.next\"]\n"), ["config.toml:2: \"none\" cannot be part of an action list"])
    }

    func testUnknownKeysAreWarningsThatKeepTheRest() throws {
        // Keys from the research sample that are not implemented, mixed with real settings.
        let (config, warnings) = try AppConfig.parse(toml: """
        [general]
        sort_by = "name"
        [view]
        background = "gray"
        upscale_filter = "lanczos"
        [hud]
        mode = "full"
        position = "bottom-left"
        [rating]
        star_char = "*"
        [keys]
        "k" = "nav.next"
        [keys.other]
        "a" = "nav.next"
        """)
        XCTAssertEqual(config.background, "gray")
        XCTAssertEqual(config.hud, .full)
        XCTAssertEqual(config.keymap.resolve([KeyChord(key: "k")], context: .normal), .actions([.next]))
        XCTAssertEqual(warnings, [
            // [general] is read (`recursive`, `sort`); a key it does not have is not.
            "config.toml:2: ignored unknown key \"general.sort_by\"",
            "config.toml:5: ignored unknown key \"view.upscale_filter\"",
            "config.toml:8: ignored unknown key \"hud.position\"",
            "config.toml:10: ignored unknown key \"rating.star_char\"",
            "config.toml:13: ignored unknown table [keys.other]",
            "config.toml:14: ignored unknown key \"keys.other.a\" (bindings go in [keys] or [keys.zoomed])",
        ])
        // Anything else still rejects the whole file, listing the warnings' lines too.
        XCTAssertThrowsError(try AppConfig.parse(toml: "[view]\nupscale_filter = \"lanczos\"\nbackground = \"pink\"\n")) { error in
            XCTAssertEqual((error as? ConfigError)?.messages, [
                "config.toml:2: unknown key \"view.upscale_filter\"",
                "config.toml:3: view.background must be one of \"black\", \"gray\", \"checker\"",
            ])
        }
        // The strict initializer still rejects unknown keys.
        XCTAssertThrowsError(try AppConfig(toml: "[view]\nupscale_filter = \"lanczos\"\n"))
    }

    /// The file `app.config_file` creates is the full file, and the store loads it as the built-in configuration with
    /// zero errors and zero warnings.
    func testTheCreatedFileLoadsWithoutErrors() throws {
        let url = directory.appendingPathComponent("config.toml")
        let store = ConfigStore(url: url)
        XCTAssertTrue(try store.createDefaultFileIfMissing())
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(written, ConfigFile.defaultText)
        store.load()
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.warnings, [])
        XCTAssertEqual(store.config.keymap, Keymap.default)
        XCTAssertFalse(store.config.keymapDefaults)
    }

    func testStoreAppliesAFileWithUnknownKeysAndReportsThem() throws {
        let url = directory.appendingPathComponent("config.toml")
        try Data("[view]\nbackground = \"checker\"\nupscale_filter = \"lanczos\"\n[loading]\npreview_max_px = 1024\n".utf8).write(to: url)
        let store = ConfigStore(url: url)
        var messages: [String] = []
        var changes = 0
        store.onError = { messages.append($0) } // also gets warnings when onWarning is nil
        store.onChange = { _ in changes += 1 }
        store.load()
        XCTAssertEqual(store.config.background, "checker")
        XCTAssertEqual(changes, 1)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.warnings, [
            "config.toml:3: ignored unknown key \"view.upscale_filter\"",
            "config.toml:4: ignored unknown table [loading]",
            "config.toml:5: ignored unknown key \"loading.preview_max_px\"",
        ])
        XCTAssertEqual(messages, ["config.toml:3: ignored unknown key \"view.upscale_filter\" (+2 more)"])
        XCTAssertEqual(store.lastWarning, messages.first)
        // A clean file clears the warnings.
        try Data("[view]\nbackground = \"gray\"\n".utf8).write(to: url)
        store.load()
        XCTAssertEqual(store.warnings, [])
        XCTAssertNil(store.lastWarning)
        XCTAssertEqual(messages.count, 1)
    }

    func testErrorDescriptionFitsAToast() {
        let error = ConfigError(fileName: "config.toml", errors: [
            TOMLError(line: 9, column: 1, message: "second"), TOMLError(line: 2, column: 1, message: "first"),
        ])
        XCTAssertEqual(error.description, "config.toml:2: first (+1 more)")
    }

    // MARK: ConfigStore

    func testStoreLoadsKeepsPreviousConfigOnErrorAndReportsIt() throws {
        let url = directory.appendingPathComponent("config.toml")
        let store = ConfigStore(url: url)
        store.load()
        XCTAssertEqual(store.config, .default)
        XCTAssertNil(store.lastError)

        try Data("[hud]\nmode = \"off\"\n".utf8).write(to: url)
        var changes = 0
        var messages: [String] = []
        store.onChange = { _ in changes += 1 }
        store.onError = { messages.append($0) }
        store.load()
        XCTAssertEqual(store.config.hud, .off)
        XCTAssertEqual(changes, 1)

        try Data("[hud]\nmode = \"loud\"\n".utf8).write(to: url)
        store.load()
        XCTAssertEqual(store.config.hud, .off, "previous config stays active")
        XCTAssertEqual(messages, ["config.toml:2: hud.mode must be one of \"off\", \"minimal\", \"full\""])
        XCTAssertEqual(store.lastError, messages.first)
        XCTAssertEqual(changes, 1)
    }

    func testCreateDefaultFileWritesTheFullFile() throws {
        let url = directory.appendingPathComponent("nested/dir/config.toml")
        let store = ConfigStore(url: url)
        XCTAssertTrue(try store.createDefaultFileIfMissing())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), ConfigFile.defaultText)
        try Data("# mine\n".utf8).write(to: url)
        XCTAssertFalse(try store.createDefaultFileIfMissing())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# mine\n", "never overwrites")
        store.load()
        XCTAssertEqual(store.config, .default)
    }

    func testHotReloadSurvivesAtomicSavesAndInPlaceWrites() throws {
        let url = directory.appendingPathComponent("config.toml")
        try Data("[hud]\nmode = \"off\"\n".utf8).write(to: url)
        let store = ConfigStore(url: url)
        store.load()
        store.startWatching()
        defer { store.stopWatching() }

        func expectChange(_ check: @escaping (AppConfig) -> Bool, after write: () throws -> Void) throws {
            let changed = expectation(description: "reloaded")
            changed.assertForOverFulfill = false
            store.onChange = { config in if check(config) { changed.fulfill() } }
            try write()
            wait(for: [changed], timeout: 3)
        }

        // `load()` runs on the store's serial queue, so once it returns the watcher is armed.
        store.load()
        // Atomic save: a new inode renamed over the old file (vim, VS Code, …).
        try expectChange({ $0.hud == .full }) {
            try Data("[hud]\nmode = \"full\"\n".utf8).write(to: url, options: .atomic)
        }
        // In-place write to the (new) inode.
        try expectChange({ $0.hud == .minimal }) {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data("[hud]\nmode = \"minimal\"\n".utf8))
            try handle.close()
        }
        // An unknown key is a warning: the rest of the file applies.
        let warned = expectation(description: "warning")
        store.onWarning = { message in
            if message == "config.toml:2: ignored unknown key \"hud.modee\"" { warned.fulfill() }
        }
        try expectChange({ $0.hud == .off }) {
            try Data("[hud]\nmodee = \"full\"\nmode = \"off\"\n".utf8).write(to: url, options: .atomic)
        }
        wait(for: [warned], timeout: 3)
        // An error is reported and the config stays.
        let failed = expectation(description: "error")
        store.onError = { message in if message.contains("hud.mode must be one of") { failed.fulfill() } }
        try Data("[hud]\nmode = \"loud\"\n".utf8).write(to: url, options: .atomic)
        wait(for: [failed], timeout: 3)
        XCTAssertEqual(store.config.hud, .off)
        // Deleting the file returns to the defaults.
        try expectChange({ $0 == .default }) { try FileManager.default.removeItem(at: url) }
    }

    func testDefaultURLHonoursTheEnvironment() throws {
        // PEEKABOO_CONFIG / XDG_CONFIG_HOME are read at call time; without them it is ~/.config/peekaboo.
        let env = ProcessInfo.processInfo.environment
        guard env["PEEKABOO_CONFIG"] == nil, env["XDG_CONFIG_HOME"] == nil else { throw XCTSkip("config env set") }
        XCTAssertTrue(ConfigStore.defaultURL.path.hasSuffix("/.config/peekaboo/config.toml"))
    }

    /// The full file (every setting, the whole keymap) and the starter file of earlier versions load in well under a
    /// millisecond (loose bounds: the thread's own time in a debug build on slow cores, and the time that passes, so that a
    /// load that waits shows; `peekaboo-bench config` measures release builds).
    func testLoadIsFast() throws {
        for (name, text) in [("full file", ConfigFile.defaultText), ("released starter", LegacyConfigFiles.releasedStarter)] {
            let url = directory.appendingPathComponent("\(name).toml")
            try Data(text.utf8).write(to: url)
            let store = ConfigStore(url: url)
            store.load()
            var best = Double.infinity, bestPassed = Double.infinity
            for _ in 0..<20 {
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), wall = Trace.now()
                store.load()
                bestPassed = min(bestPassed, Trace.ms(since: wall))
                best = min(best, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e6)
            }
            XCTAssertNil(store.lastError)
            XCTAssertLessThan(best, 5)
            XCTAssertLessThan(bestPassed, 15)
            print("ConfigStore.load (\(name), \(text.utf8.count) B): best \(String(format: "%.3f", best)) ms")
        }
    }
}
