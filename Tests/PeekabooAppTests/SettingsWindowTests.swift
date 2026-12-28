import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The Settings window: built only on first use, quickly; its controls write config.toml (a temporary file, never
/// the user's) and follow the file; the shortcut editor records keys and moves taken ones on a second press.
final class SettingsWindowTests: ViewerTestCase {
    private var store: ConfigStore!
    private var controller: SettingsWindowController?
    private var configURL: URL { root.appendingPathComponent("config.toml") }

    override func tearDown() {
        controller?.window?.close()
        controller = nil
        store = nil
        super.tearDown()
    }

    /// `updateStatus`: what `AppDelegate.updateStatus` would say (nil: no updater, as in a development build).
    private func makeController(toml: String? = nil, updateStatus: @escaping () -> String? = { nil }) throws
        -> SettingsWindowController {
        if let toml { try Data(toml.utf8).write(to: configURL) }
        store = ConfigStore(url: configURL)
        store.load()
        let controller = SettingsWindowController(store: store, updateStatus: updateStatus, presentation: .headless) {}
        self.controller = controller
        return controller
    }

    private func fileText() -> String { (try? String(contentsOf: configURL, encoding: .utf8)) ?? "" }

    /// Every control of `type` below `view`.
    private func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] } + view.subviews.flatMap { controls(type, in: $0) }
    }

    private func checkbox(_ title: String, in view: NSView) throws -> NSButton {
        try XCTUnwrap(controls(NSButton.self, in: view).first { $0.title == title }, "no checkbox “\(title)”")
    }

    private func key(_ window: NSWindow?, _ keyCode: Int, _ characters: String,
                     modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: UInt16(keyCode))!
    }

    // MARK: Launch cost and opening time

    /// Launch builds no part of the window, nor does the work it queued; ⌘, builds it then, in well under 100 ms on an
    /// idle Mac, and shows it again in a few (the bounds are loose: the test machine may be busy). The first-open bound
    /// is on that one ⌘, alone: no other open pays for what is built or loaded on first use. The re-open bound is on
    /// the best of three re-opens, each through `showSettings` as ⌘, once the window exists: a busy machine stretches
    /// some of them, a re-open that became slow is slow in all three.
    func testTheWindowIsBuiltOnFirstUseOnlyAndOpensFast() throws {
        try Data("[view]\nbackground = \"gray\"\n".utf8).write(to: configURL)
        let previous = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        setenv("PEEKABOO_CONFIG", configURL.path, 1)
        defer { if let previous { setenv("PEEKABOO_CONFIG", previous, 1) } else { unsetenv("PEEKABOO_CONFIG") } }
        let arguments = CommandLine.arguments
        CommandLine.arguments = [arguments.first ?? "Peekaboo"]
        defer { CommandLine.arguments = arguments }
        let delegate = AppDelegate()
        delegate.presentation = .headless
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { closeWindows(of: delegate) }
        let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
        // Launched without a document, the app shows its drop hint in the next main-queue turn: let it run now, so that
        // it never shows the viewer again once the test has closed it.
        drainMainQueue()
        XCTAssertTrue(viewer.window?.isVisible == true, "the drop hint shows the viewer")
        XCTAssertNil(delegate.settings, "nothing of the Settings window exists after launch")

        let started = Trace.now()
        viewer.perform(.config)
        let firstMs = Trace.ms(since: started)
        let settings = try XCTUnwrap(delegate.settings, "app.config opens the Settings window")
        XCTAssertTrue(settings.window?.isVisible == true)
        XCTAssertEqual(settings.model.store.url.path, configURL.path)
        var againMs: [Double] = []
        for _ in 0..<3 {
            settings.window?.close()
            let again = Trace.now()
            delegate.showSettings()
            againMs.append(Trace.ms(since: again))
        }
        XCTAssertTrue(delegate.settings === settings, "built once")
        var paneMs: [String] = []
        for pane in SettingsWindowController.Pane.allCases {
            let t = Trace.now()
            settings.select(pane)
            settings.window?.displayIfNeeded()
            paneMs.append("\(pane.rawValue) \(String(format: "%.1f", Trace.ms(since: t)))")
        }
        let reopens = againMs.map { String(format: "%.1f", $0) }.joined(separator: " / ")
        print(String(format: "settings window: first open %.1f ms, re-open %@ ms; panes: %@", firstMs, reopens,
                     paneMs.joined(separator: ", ")))
        XCTAssertLessThan(firstMs, 400, "first open")
        XCTAssertLessThan(againMs.min() ?? .infinity, 100, "re-open \(reopens) ms")
    }

    /// General and Updates show the version line the About panel uses (`BuildInfo.versionLine`, from Info.plist).
    func testTheWindowShowsTheVersion() throws {
        let controller = try makeController()
        for pane in [SettingsWindowController.Pane.general, .updates] {
            controller.select(pane)
            let labels = controls(NSTextField.self, in: controller.pane(pane).view).map(\.stringValue)
            XCTAssertTrue(labels.contains(BuildInfo.versionLine), "\(pane): \(labels)")
        }
    }

    // MARK: Writing and following the file

    func testControlsWriteTheFileAndFollowItsChanges() throws {
        let controller = try makeController(toml: "# mine\n[view]\nbackground = \"gray\"   # keep\n")
        controller.select(.performance)
        let view = controller.pane(.performance).view
        let hdr = try checkbox("Decode HDR photos in HDR (gain maps, PQ / HLG)", in: view)
        XCTAssertEqual(hdr.state, .off)
        XCTAssertTrue(controls(NSTextField.self, in: view).contains { $0.stringValue.contains("⌥D switches the photo on screen") },
                      "the key for one photo (#130)")
        hdr.performClick(nil)
        XCTAssertTrue(spin(3) { self.store.config.decodeHDR }, "the click was written and applied")
        XCTAssertEqual(fileText(), "# mine\n[view]\nbackground = \"gray\"   # keep\n\n[decode]\nhdr = true\n")

        // A save in another editor shows in the window.
        try Data("# mine\n[decode]\nhdr = false\n[debug]\ntrace = true\n".utf8).write(to: configURL)
        store.load()
        XCTAssertEqual(hdr.state, .off)
        XCTAssertEqual(try checkbox("Trace logging (timestamped lines on stderr)", in: view).state, .on)

        // Viewer pane: a pop-up writes its key.
        controller.select(.viewer)
        let popup = try XCTUnwrap(controls(NSPopUpButton.self, in: controller.pane(.viewer).view).first { $0.itemTitles.contains("Checkerboard") })
        popup.selectItem(withTitle: "Checkerboard")
        _ = popup.target?.perform(popup.action, with: popup)
        XCTAssertTrue(spin(3) { self.store.config.background == "checker" })
        XCTAssertTrue(fileText().contains("[view]\nbackground = \"checker\"\n"), fileText())
    }

    /// Settings › Files: the cull counter's target and rating (#99) write `[cull]`, refuse a value out of range, and
    /// follow the file.
    func testTheCullingFieldsWriteTheirTable() throws {
        let controller = try makeController(toml: "# mine\n")
        controller.select(.files)
        let fields = controls(NSTextField.self, in: controller.pane(.files).view).filter(\.isEditable)
        let target = try XCTUnwrap(fields.first { $0.stringValue == "0" }, "\(fields.map(\.stringValue))")
        let rating = try XCTUnwrap(fields.first { $0.stringValue == "3" }, "\(fields.map(\.stringValue))")
        func commit(_ field: NSTextField, _ text: String) throws {
            field.stringValue = text
            try XCTUnwrap(field.delegate as? FieldCommitter)
                .controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }
        try commit(target, "40")
        XCTAssertTrue(spin(3) { self.store.config.cullTarget == 40 })
        try commit(rating, "4")
        XCTAssertTrue(spin(3) { self.store.config.cullMinRating == 4 })
        XCTAssertTrue(fileText().hasPrefix("# mine\n"), fileText())
        XCTAssertTrue(fileText().contains("[cull]\ntarget = 40\nmin_rating = 4\n"), fileText())
        try commit(rating, "6")
        spin(0.3)
        XCTAssertEqual(store.config.cullMinRating, 4, "out of range: not written")
        XCTAssertEqual(rating.textColor, .systemRed)
        // A save in another editor shows in the fields.
        try Data("[cull]\ntarget = 12\n".utf8).write(to: configURL)
        store.load()
        XCTAssertEqual(target.stringValue, "12")
        XCTAssertEqual(rating.stringValue, "3")
    }

    func testAFileWithAnErrorShowsItAndEditsWait() throws {
        let broken = "[view]\nbackground = \"pink\"\n"
        let controller = try makeController(toml: broken)
        XCTAssertNotNil(store.lastError)
        XCTAssertNotNil(controller.model.problem)
        controller.select(.viewer)
        let banner = controls(NSTextField.self, in: try XCTUnwrap(controller.window?.contentView))
            .first { $0.stringValue.contains("view.background must be one of") }
        XCTAssertNotNil(banner, "the error is shown above the panes")
        controller.model.set("keep_zoom", in: "view", to: .bool(true))
        XCTAssertTrue(spin(3) { controller.model.problem?.contains("view.background") == true && self.fileText() == broken })
        spin(0.2)
        XCTAssertEqual(fileText(), broken, "not written while the file has an error")
    }

    /// A refused edit wrote nothing, so its control shows the file's value again; fixing the file clears the banner.
    func testARefusedEditRevertsItsControlAndTheFixedFileClearsTheBanner() throws {
        let controller = try makeController(toml: "[view]\nbackground = \"pink\"\n")
        controller.select(.viewer)
        let keep = try checkbox("Keep zoom and position when moving to another image", in: controller.pane(.viewer).view)
        keep.performClick(nil)
        XCTAssertEqual(keep.state, .on, "clicked")
        XCTAssertTrue(spin(3) { keep.state == .off }, "the edit was refused: the checkbox shows the file's value again")
        try Data("[view]\nbackground = \"gray\"\n".utf8).write(to: configURL)
        store.load()
        XCTAssertNil(controller.model.problem)

        // A refusal of a valid file (the slot does not exist) is shown until the file loads again.
        controller.model.edit { try $0.bind([KeyChord(key: "y")], to: [.move("nowhere")], context: .normal) }
        XCTAssertTrue(spin(3) { controller.model.problem?.contains("unknown slot") == true }, "\(String(describing: controller.model.problem))")
        XCTAssertTrue(controller.model.problem?.hasPrefix("This change was not saved") == true)
        try Data("[view]\nbackground = \"checker\"\n".utf8).write(to: configURL)
        store.load()
        XCTAssertNil(controller.model.problem, "no stale message once the file loaded")
    }

    /// While a Settings text field is being edited, the menu leaves it the keys text editing uses: ⌘⌫ deletes text
    /// there instead of trashing the image in the viewer, ⌘↑ moves the caret instead of going to the first image.
    func testTypingInSettingsKeepsTheViewersMenuKeysAway() throws {
        let viewer = try makeViewer()
        openAndWait(viewer, [writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)])
        let controller = try makeController()
        controller.select(.files)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: window), "nothing is being typed")
        let field = try XCTUnwrap(controls(NSTextField.self, in: controller.pane(.files).view).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(window.firstResponder is NSText, "the field is being edited")
        XCTAssertFalse(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: window))
        XCTAssertFalse(viewer.canPerform(.first, plainKeyEquivalent: false, keyWindow: window))
        XCTAssertTrue(viewer.canPerform(.quit, plainKeyEquivalent: false, keyWindow: window))
        XCTAssertTrue(viewer.canPerform(.config, plainKeyEquivalent: false, keyWindow: window))
        XCTAssertTrue(viewer.canPerform(.trash, plainKeyEquivalent: false, keyWindow: viewer.window), "the viewer in front")
    }

    /// The rows of [slots] are not rebuilt while one of their fields is being edited: a rename keeps the value just
    /// written in the same row, and the row then edits the renamed entry.
    func testRenamingASlotKeepsTheValueJustWritten() throws {
        let controller = try makeController(toml: "[slots]\n1 = \"~/A\"\n")
        controller.select(.files)
        let view = controller.pane(.files).view
        func field(_ text: String) throws -> NSTextField {
            try XCTUnwrap(controls(NSTextField.self, in: view).first { $0.isEditable && $0.stringValue == text }, text)
        }
        func commit(_ field: NSTextField, _ text: String) throws {
            field.stringValue = text
            try XCTUnwrap(field.delegate as? FieldCommitter)
                .controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }
        let name = try field("1")
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.makeFirstResponder(name), "a field of the rows is being edited")
        try commit(field("~/A"), "~/B")
        XCTAssertTrue(spin(3) { self.store.config.slots == ["1": "~/B"] })
        window.makeFirstResponder(nil)  // the name field ends editing unchanged: nothing loads, the rows stay
        try commit(name, "keep")
        XCTAssertTrue(spin(3) { self.store.config.slots["keep"] != nil })
        XCTAssertEqual(store.config.slots, ["keep": "~/B"], "the rename kept the new value")
        try commit(field("~/B"), "~/C")
        XCTAssertTrue(spin(3) { self.store.config.slots == ["keep": "~/C"] }, "\(store.config.slots)")
    }

    /// The memory budget applies at once: it is written when editing ends, never a value typed on the way.
    func testTheMemoryFieldWritesWhenEditingEnds() throws {
        let controller = try makeController(toml: "[cache]\nmemory_mb = 4096\n")
        controller.select(.performance)
        let field = try XCTUnwrap(controls(NSTextField.self, in: controller.pane(.performance).view)
            .first { $0.isEditable && $0.stringValue == "4096" })
        let committer = try XCTUnwrap(field.delegate as? FieldCommitter)
        field.stringValue = "409"
        committer.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        spin(0.9)
        XCTAssertEqual(store.config.cacheBudgetMB, 4096, "not written while typing")
        committer.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        XCTAssertTrue(spin(3) { self.store.config.cacheBudgetMB == 409 })
    }

    /// `[updates]` is read like every table (no unknown-key warning); the pane shows the updater's status when it opens
    /// and each one it posts after, and Check Now asks the updater through its notification.
    func testUpdatesPaneFollowsTheUpdater() throws {
        let controller = try makeController(toml: "", updateStatus: { "Peekaboo 20261125-000025 · checks for updates automatically" })
        controller.select(.updates)
        let pane = try XCTUnwrap(controller.pane(.updates) as? UpdatesPane)
        XCTAssertEqual(pane.status.stringValue, "Peekaboo 20261125-000025 · checks for updates automatically", "the status now")
        try checkbox("Check for updates automatically", in: pane.view).performClick(nil)
        XCTAssertTrue(spin(3) { !self.store.config.updates.check }, "written and applied")
        XCTAssertEqual(fileText(), "[updates]\ncheck = false\n")
        XCTAssertNil(store.lastWarning)
        XCTAssertEqual(try checkbox("Check for updates automatically", in: pane.view).state, .off)
        let checked = expectation(forNotification: Updater.checkNowNotification, object: nil)
        let checkNow = try XCTUnwrap(pane.checkNow)
        XCTAssertTrue(checkNow.isEnabled)
        checkNow.performClick(nil)
        wait(for: [checked], timeout: 1)
        NotificationCenter.default.post(name: Updater.statusNotification, object: nil, userInfo: ["status": "Up to date (20261125-000025)"])
        XCTAssertEqual(pane.status.stringValue, "Up to date (20261125-000025)")
    }

    /// Without an updater (a development build) Check Now is off; the updater's first status turns it on (it starts a
    /// second after launch, so the window may have opened before it).
    func testWithoutAnUpdaterCheckNowWaits() throws {
        let controller = try makeController(toml: "")
        controller.select(.updates)
        let pane = try XCTUnwrap(controller.pane(.updates) as? UpdatesPane)
        XCTAssertEqual(pane.status.stringValue, UpdatesPane.noUpdater)
        XCTAssertEqual(pane.checkNow?.isEnabled, false)
        NotificationCenter.default.post(name: Updater.statusNotification, object: nil, userInfo: ["status": "Checking for updates…"])
        XCTAssertEqual(pane.status.stringValue, "Checking for updates…")
        XCTAssertEqual(pane.checkNow?.isEnabled, true)
        controller.select(.general)
        controller.select(.updates)
        XCTAssertEqual(pane.status.stringValue, "Checking for updates…", "a status heard stays")
    }

    /// Settings › Updates against a real updater (a fake Peekaboo.app and a manifest file, no network): the status when
    /// the pane opens, Check Now, and the outcome.
    func testCheckNowRunsTheUpdatersCheck() throws {
        try publishManifest(in: root, version: releaseVersion(25))
        defer { unsetenv("PEEKABOO_UPDATE_URL") }
        let updater = try XCTUnwrap(Updater(settings: AppConfig.Updates(check: false), bundle: try fakePeekabooApp(in: root, version: releaseVersion(25)),
                                            cache: root.appendingPathComponent("cache")))
        let updates = UpdateController(updater: updater) { nil }
        let controller = try makeController(toml: "[updates]\ncheck = false\n", updateStatus: { updater.status })
        controller.select(.updates)
        let pane = try XCTUnwrap(controller.pane(.updates) as? UpdatesPane)
        XCTAssertEqual(pane.status.stringValue, "Peekaboo 20261125-000025 · automatic update checks are off")
        try XCTUnwrap(pane.checkNow).performClick(nil)
        XCTAssertTrue(spin(10) { pane.status.stringValue == "Up to date (20261125-000025)" }, pane.status.stringValue)
        XCTAssertEqual(updater.phase, .upToDate)
        withExtendedLifetime(updates) {}
    }

    // MARK: Shortcut editor

    private func shortcuts(_ controller: SettingsWindowController) -> ShortcutsPane {
        controller.select(.keyboard)
        return controller.pane(.keyboard) as! ShortcutsPane
    }

    /// "Keys in use are named; pressing them again moves them."
    func testATakenKeyIsNamedAndMovesOnTheSecondPress() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        pane.record([.copyName])
        let f = key(controller.window, kVK_ANSI_F, "f")
        pane.recorded(f)
        XCTAssertEqual(pane.pendingMove?.sequence, [KeyChord(key: "f")])
        XCTAssertTrue(pane.status.stringValue.contains("F is used by “Full Screen”"), pane.status.stringValue)
        XCTAssertEqual(store.config.keymap.resolve([KeyChord(key: "f")], context: .normal), .actions([.fullscreen]), "nothing moved yet")
        pane.recorded(f)
        XCTAssertNil(pane.recording)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve([KeyChord(key: "f")], context: .normal) == .actions([.copyName]) })
        XCTAssertEqual(fileText(), "[keys]\n\"f\" = \"file.copy_name\"\n")
        XCTAssertTrue(pane.status.stringValue.contains("moved from “Full Screen”"), pane.status.stringValue)
        XCTAssertEqual(store.config.keymap.resolve([KeyChord(key: "return")], context: .normal), .actions([.fullscreen]))
    }

    func testAFreeKeyIsBoundAtOnceAndEscCancels() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_Escape, "\u{1b}"))
        XCTAssertNil(pane.recording, "Esc cancels")
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_ANSI_Y, "y", modifiers: [.command, .shift]))
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve(try! KeyChord.parseSequence("cmd+shift+y"), context: .normal) == .actions([.copyName]) })
        XCTAssertTrue(fileText().contains("\"cmd+shift+y\" = \"file.copy_name\"\n"), fileText())
        // The row lists it, marked as changed.
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.copyName] })
        XCTAssertEqual(row.sequences, [try KeyChord.parseSequence("cmd+shift+y")])
        XCTAssertTrue(row.modified)
        // Reset gives the action its built-in keys (none) again.
        pane.reset(row)
        XCTAssertTrue(spin(3) { self.store.config.keymap == Keymap.default })
    }

    func testRemovingABuiltInKeyWritesNone() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.hudHide] })
        XCTAssertEqual(row.sequences, [[KeyChord(key: "tab")]])
        pane.remove([KeyChord(key: "tab")], from: row)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve([KeyChord(key: "tab")], context: .normal) == .unbound })
        XCTAssertTrue(fileText().contains("\"tab\" = \"none\"\n"), fileText())
    }

    /// The file Peekaboo writes lists the keymap: its untouched lines are not "changed", removing a key deletes it from
    /// its line, Change… puts the new key in the old one's place, ↺ and Reset All write the default lines back.
    func testTheShortcutEditorEditsAFileThatListsTheKeymapInPlace() throws {
        let controller = try makeController(toml: ConfigFile.defaultText)
        let pane = shortcuts(controller)
        XCTAssertEqual(pane.rows().filter(\.modified).map(\.id), [], "the defaults as written are the built-in keys")
        let hide = try XCTUnwrap(pane.rows().first { $0.actions == [.hudHide] })
        pane.remove([KeyChord(key: "tab")], from: hide)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve([KeyChord(key: "tab")], context: .normal) == .unbound })
        XCTAssertEqual(fileText(), ConfigFile.defaultText.replacingOccurrences(of: "\"view.hud_hide\" = \"tab\"\n", with: ""))
        XCTAssertTrue(try XCTUnwrap(pane.rows().first { $0.actions == [.hudHide] }).modified)

        pane.record([.fullscreen], replacing: [KeyChord(key: "f")])
        pane.recorded(key(controller.window, kVK_ANSI_G, "g"))
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve([KeyChord(key: "g")], context: .normal) == .actions([.fullscreen]) })
        XCTAssertTrue(fileText().contains("\"view.fullscreen\" = [\"g\", \"return\", \"ctrl+cmd+f\"]\n"), fileText())
        XCTAssertEqual(store.config.keymap.resolve([KeyChord(key: "f")], context: .normal), .unbound)

        pane.reset(try XCTUnwrap(pane.rows().first { $0.actions == [.fullscreen] }))
        XCTAssertTrue(spin(3) { self.fileText().contains("\"view.fullscreen\" = [\"f\", \"return\", \"ctrl+cmd+f\"]\n") }, fileText())
        controller.model.edit { try $0.resetBindings() }
        XCTAssertTrue(spin(3) { self.fileText() == ConfigFile.defaultText && self.store.config.keymap == Keymap.default }, fileText())
    }

    /// With `auto_advance` and the built-in shortcuts under the file Peekaboo writes, its culling keys advance as the
    /// built-in ones do: no row is "changed".
    func testAFullFileWithBuiltInShortcutsAndAutoAdvanceChangesNoRow() throws {
        var editor = ConfigEditor(text: ConfigFile.defaultText)
        try editor.set("auto_advance", in: "rating", to: .bool(true))
        try editor.set("defaults", in: "keymap", to: .bool(true))
        let pane = shortcuts(try makeController(toml: editor.text))
        XCTAssertEqual(store.config.keymap.resolve([KeyChord(key: "3")], context: .normal), .actions([.rate(3), .next]))
        XCTAssertEqual(pane.rows().filter(\.modified).map(\.id), [])
    }

    /// Without a file the built-in shortcuts are on; unticking them writes the full file, whose keys are the keymap.
    func testTurningTheBuiltInShortcutsOffWithoutAFileWritesTheFullFile() throws {
        let pane = shortcuts(try makeController())
        let box = try checkbox("Add built-in shortcuts config.toml does not list", in: pane.view)
        XCTAssertEqual(box.state, .on)
        box.performClick(nil)
        XCTAssertTrue(spin(3) { !self.store.config.keymapDefaults }, "written and applied")
        XCTAssertEqual(fileText(), ConfigFile.defaultText)
        XCTAssertEqual(store.config.keymap, Keymap.default)
        XCTAssertTrue(spin(1) { box.state == .off })
    }

    /// Rows are every parameterless action plus whatever the keymap binds (parameterized ones, action lists), so new
    /// actions appear without a hard-coded list.
    func testRowsListEveryActionDynamically() throws {
        let controller = try makeController(toml: "[keys]\n\"ctrl+x o\" = \"exec:open -a Preview {path}\"\n")
        let rows = shortcuts(controller).rows()
        let ids = Set(rows.map(\.id))
        for id in Action.simpleIDs where id != "none" { XCTAssertTrue(ids.contains(id), id) }
        XCTAssertTrue(ids.contains("nav.jump:+10"))
        XCTAssertTrue(ids.contains("meta.rate:3 + nav.next"))
        let exec = try XCTUnwrap(rows.first { $0.id == "exec:open -a Preview {path}" })
        XCTAssertEqual(exec.group, "exec")
        XCTAssertEqual(exec.sequences, [try KeyChord.parseSequence("ctrl+x o")])
        XCTAssertEqual(ShortcutsPane.label(exec.sequences[0]), "⌃X O")
    }

    /// Another mouse button is recorded like a key (#129), from the press as the app gets it: it joins its action's line,
    /// and is named when it is taken. A swipe written in the file is listed, and removed like a key.
    func testMouseButtonsAreRecordedAndSwipesListed() throws {
        let line = "\"nav.next\" = [\"right\", \"down\", \"space\", \"pagedown\""
        let controller = try makeController(toml: ConfigFile.defaultText.replacingOccurrences(of: line + "]", with: line + ", \"swipe_left\"]"))
        let pane = shortcuts(controller)
        controller.show()
        let made = NSEvent.mouseEvent(with: .otherMouseDown, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: 0,
                                      windowNumber: try XCTUnwrap(controller.window).windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)
        let event = try XCTUnwrap(made?.cgEvent)
        event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        let press = try XCTUnwrap(NSEvent(cgEvent: event))
        XCTAssertTrue(press.window === controller.window)
        let mouse4 = [KeyChord(key: "mouse4")]
        pane.record([.next])
        XCTAssertTrue(pane.status.stringValue.hasPrefix("Press the new keys or a mouse button for"), pane.status.stringValue)
        NSApp.sendEvent(press)
        XCTAssertNil(pane.recording)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve(mouse4, context: .normal) == .actions([.next]) })
        XCTAssertTrue(fileText().contains(line + ", \"swipe_left\", \"mouse4\"]\n"), fileText())
        pane.record([.previous])
        pane.recorded(press)
        XCTAssertTrue(pane.status.stringValue.contains("Mouse 4 is used by “Next Image”"), pane.status.stringValue)
        pane.cancelRecording()
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.next] })
        let swipe = [KeyChord(key: "swipe_left")]
        XCTAssertTrue(row.sequences.contains(swipe))
        XCTAssertEqual(ShortcutsPane.label(swipe), "Swipe ←")
        pane.remove(swipe, from: row)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve(swipe, context: .normal) == .unbound })
        XCTAssertTrue(fileText().contains(line + ", \"mouse4\"]\n"), fileText())
    }

    /// The keys a row has no room for are under its … cap, each with its own menu; a row that has room has none.
    func testKeysWithoutRoomAreUnderOneCap() throws {
        let line = "\"nav.prev\" = [\"left\", \"up\", \"shift+space\", \"backspace\", \"pageup\""
        let toml = ConfigFile.defaultText.replacingOccurrences(of: line + "]", with: line + ", \"swipe_right\", \"g p\", \"mouse4\"]")
        XCTAssertNotEqual(toml, ConfigFile.defaultText)
        let controller = try makeController(toml: toml)
        let pane = shortcuts(controller)
        controller.window?.layoutIfNeeded()
        func labels(_ id: String) throws -> (cell: ShortcutCell, caps: [String]) {
            let title = try XCTUnwrap(pane.rows().first { $0.id == id }).title
            var found: ShortcutCell?
            for row in 0..<pane.table.numberOfRows {
                guard let cell = pane.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ShortcutCell else { continue }
                cell.frame.size = pane.table.rect(ofRow: row).size
                cell.layout()
                if cell.accessibilityLabel() == title { found = cell; break }
            }
            let cell = try XCTUnwrap(found, "no row \(id)")
            return (cell, (cell.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() })
        }
        let (cell, caps) = try labels("nav.prev")
        let sequences = try XCTUnwrap(pane.rows().first { $0.id == "nav.prev" }).sequences
        XCTAssertEqual(sequences.count, 8)
        let shown = caps.filter { $0.hasPrefix("Previous Image: ") }.count
        XCTAssertGreaterThan(shown, 3)
        XCTAssertLessThan(shown, 7, "the test needs a row too narrow for the last two")
        let rest = sequences.dropFirst(shown)
        XCTAssertTrue(caps.contains("More keys for Previous Image: " + rest.map { KeyChord.spec(of: $0) }.joined(separator: ", ")), "\(caps)")
        XCTAssertEqual(caps.last, "Add keys for Previous Image")
        let menu = cell.moreMenu(from: shown)
        XCTAssertEqual(menu.items.map(\.title), rest.map(ShortcutsPane.label))
        // Each has the menu it has as a cap: a sequence cannot be changed here, whatever the row's other keys are.
        XCTAssertTrue(rest.contains { $0.count == 2 })
        XCTAssertEqual(menu.items.map { $0.submenu?.items.first?.title },
                       rest.map { $0.count == 1 ? "Change…" : "Sequences are changed in config.toml" })
        // However wide the row is, no cap is over another: the keys, … and +, then ↺.
        for width in stride(from: 340, through: 900, by: 4) {
            cell.frame.size.width = CGFloat(width)
            cell.layout()
            let caps = (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            let reset = try XCTUnwrap(caps.first { $0.accessibilityLabel()?.hasPrefix("Reset ") == true })
            let add = try XCTUnwrap(caps.last)
            XCTAssertEqual(add.accessibilityLabel(), "Add keys for Previous Image")
            let frames = (caps.filter { $0 !== reset } + [reset]).map { $0.accessibilityFrameInParentSpace() }
            XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX < $1.minX }, "\(width) pt: \(frames)")
        }
        // Remove takes the key the item names.
        let remove = try XCTUnwrap(menu.items.last?.submenu?.items.last)
        XCTAssertEqual(remove.title, "Remove")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(remove.action), to: remove.target, from: remove))
        let removed = try XCTUnwrap(rest.last)
        XCTAssertTrue(spin(3) { self.store.config.keymap.resolve(removed, context: .normal) == .unbound })
        XCTAssertFalse(try labels("nav.next").caps.contains { $0.hasPrefix("More keys") })
    }

    /// The animation actions are listed under View with their built-in keys, and a key they use is named when it is
    /// recorded for another action.
    func testAnimationActionsAreListedWithTheirKeys() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        for (action, key) in [(Action.playPause, "k"), (.frameNext, "."), (.framePrevious, ",")] {
            let row = try XCTUnwrap(pane.rows().first { $0.actions == [action] }, action.id)
            XCTAssertEqual(row.group, "view", action.id)
            XCTAssertEqual(row.title, KeyLabels.title(action))
            XCTAssertEqual(row.sequences, [try KeyChord.parseSequence(key)], action.id)
            XCTAssertFalse(row.modified, action.id)
        }
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_ANSI_K, "k"))
        XCTAssertTrue(pane.status.stringValue.contains("K is used by “Play / Pause Animation”"), pane.status.stringValue)
        pane.cancelRecording()
    }

    /// The picks actions (#76) are listed with their built-in keys: the view under View, copying every pick and trashing
    /// every reject (#109) under Files.
    func testPicksActionsAreListedWithTheirKeys() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        for (action, group, key) in [(Action.picksOnly, "view", "v"), (.copyPicks("ask"), "file", "shift+c"),
                                     (.trashRejects, "file", "cmd+shift+backspace")] {
            let row = try XCTUnwrap(pane.rows().first { $0.actions == [action] }, action.id)
            XCTAssertEqual(row.group, group, action.id)
            XCTAssertEqual(row.title, KeyLabels.title(action))
            XCTAssertEqual(row.sequences, [try KeyChord.parseSequence(key)], action.id)
            XCTAssertFalse(row.modified, action.id)
        }
    }

    /// The image list's action is listed under View with its built-in key, and that key is named when it is recorded for
    /// another action.
    func testTheImageListActionIsListedWithItsKey() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.imageList] })
        XCTAssertEqual(row.group, "view")
        XCTAssertEqual(row.title, "Show Image List")
        XCTAssertEqual(row.id, "view.image_list")
        XCTAssertEqual(row.sequences, [try KeyChord.parseSequence("t")])
        XCTAssertFalse(row.modified)
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_ANSI_T, "t"))
        XCTAssertTrue(pane.status.stringValue.contains("T is used by “Show Image List”"), pane.status.stringValue)
        pane.cancelRecording()
    }

    /// So is the thumbnail grid's (#115).
    func testTheGridActionIsListedWithItsKey() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.grid] })
        XCTAssertEqual(row.group, "view")
        XCTAssertEqual(row.title, "Show Thumbnail Grid")
        XCTAssertEqual(row.sequences, [try KeyChord.parseSequence("shift+t")])
        XCTAssertFalse(row.modified)
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_ANSI_T, "T", modifiers: .shift))
        XCTAssertTrue(pane.status.stringValue.contains("⇧T is used by “Show Thumbnail Grid”"), pane.status.stringValue)
        pane.cancelRecording()
    }

    /// The pixel grid's action (#112) is listed under View with its built-in key, and that key is named when it is recorded
    /// for another action.
    func testThePixelGridActionIsListedWithItsKey() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.pixelGrid] })
        XCTAssertEqual(row.group, "view")
        XCTAssertEqual(row.title, "Show Pixel Grid")
        XCTAssertEqual(row.id, "view.pixel_grid")
        XCTAssertEqual(row.sequences, [try KeyChord.parseSequence("'")])
        XCTAssertFalse(row.modified)
        pane.record([.copyName])
        pane.recorded(key(controller.window, kVK_ANSI_Quote, "'"))
        XCTAssertTrue(pane.status.stringValue.contains("' is used by “Show Pixel Grid”"), pane.status.stringValue)
        pane.cancelRecording()
    }

    /// Viewer › Zoom: `[view] pixel_grid` (#112), on by default; turned off it is written in place in the full file, and
    /// a file of the generation before (no such line) gets it at the end of `[view]`.
    func testThePixelGridCheckboxWritesItsSetting() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "pixel_grid"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let grid = try checkbox("Show the pixel grid at 800 % and beyond", in: controller.pane(.viewer).view)
            XCTAssertEqual(grid.state, .on)
            grid.performClick(nil)
            XCTAssertTrue(spin(3) { !self.store.config.pixelGrid }, "the click was written and applied")
            let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("pixel_grid = ") }
            XCTAssertEqual(lines.count, 1, fileText())
            let line = try XCTUnwrap(lines.first)
            XCTAssertTrue(line.hasPrefix("pixel_grid = false ") && line.contains("# draw the pixel grid at 800 % and beyond"), line)
            XCTAssertTrue(fileText().contains("\nresume = true") && fileText().range(of: "\nresume = true")!.lowerBound
                          < fileText().range(of: "\npixel_grid = false")!.lowerBound, "in [view], after resume")
            controller.window?.close()
        }
    }

    /// Viewer › Display: the size of the HUD's text (#128), written in place in the full file (a file of the generation
    /// before gets it at the end of `[hud]`); a size out of 9…36 is not written.
    func testTheTextSizeFieldWritesItsSetting() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["hud", "font_size"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let view = controller.pane(.viewer).view
            let field = try XCTUnwrap(controls(NSTextField.self, in: view).first { $0.isEditable && $0.toolTip == "9–36" })
            XCTAssertEqual(field.stringValue, "12")
            func commit(_ text: String) throws {
                field.stringValue = text
                try XCTUnwrap(field.delegate as? FieldCommitter)
                    .controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            }
            try commit("18")
            XCTAssertTrue(spin(10) { self.store.config.hudFontSize == 18 }, "written and applied")
            try commit("40")
            XCTAssertFalse(spin(0.3) { self.store.config.hudFontSize != 18 }, "out of range: not written")
            let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("font_size = ") }
            XCTAssertEqual(lines.count, 1, fileText())
            XCTAssertTrue(lines.first?.hasPrefix("font_size = 18.0 ") ?? false, "\(lines)")
            let written = fileText()
            func place(_ line: String) throws -> String.Index { try XCTUnwrap(written.range(of: "\n" + line)).lowerBound }
            XCTAssertLessThan(try place("mode = \"minimal\""), try place("font_size"))
            XCTAssertLessThan(try place("font_size"), try place("[cache]"))
            controller.window?.close()
        }
    }

    /// Viewer › Zoom: the high-quality pass's kernel, sharpness and anti-ringing (#114), written in place in the full file
    /// (a file of the generation before gets them at the end of `[view]`); a sharpness out of −2…+2 is not written.
    func testTheResamplingControlsWriteTheirSettings() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "resample_filter"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let view = controller.pane(.viewer).view
            let popup = try XCTUnwrap(controls(NSPopUpButton.self, in: view).first { $0.itemTitles.contains("Lanczos-3") })
            XCTAssertEqual(popup.itemTitles, ["Lanczos-3", "Crisp (Magic Kernel Sharp)", "Soft (Mitchell)"])
            XCTAssertEqual(popup.titleOfSelectedItem, "Lanczos-3")
            popup.selectItem(withTitle: "Soft (Mitchell)")
            _ = popup.target?.perform(popup.action, with: popup)
            XCTAssertTrue(spin(3) { self.store.config.resampleFilter == .soft }, "the choice was written and applied")
            let ringing = try checkbox("Reduce ringing at hard edges", in: view)
            XCTAssertEqual(ringing.state, .on)
            ringing.performClick(nil)
            XCTAssertTrue(spin(3) { !self.store.config.antiRinging })
            let field = try XCTUnwrap(controls(NSTextField.self, in: view).first { $0.isEditable && $0.toolTip == "-2–2" })
            XCTAssertEqual(field.stringValue, "0")
            func commit(_ text: String) throws {
                field.stringValue = text
                try XCTUnwrap(field.delegate as? FieldCommitter)
                    .controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            }
            try commit("1.5")
            XCTAssertTrue(spin(3) { self.store.config.sharpness == 1.5 })
            try commit("-3")
            XCTAssertFalse(spin(0.3) { self.store.config.sharpness != 1.5 }, "out of range: not written")
            for (key, value) in [("resample_filter", "\"soft\""), ("sharpness", "1.5"), ("anti_ringing", "false")] {
                let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix(key + " = ") }
                XCTAssertEqual(lines.count, 1, fileText())
                XCTAssertTrue(lines.first?.hasPrefix("\(key) = \(value) ") ?? false, "\(lines)")
            }
            let file = fileText()
            XCTAssertTrue(file.range(of: "\npixel_grid = ")!.lowerBound < file.range(of: "\nresample_filter = ")!.lowerBound
                          && file.range(of: "\nanti_ringing = ")!.upperBound < file.range(of: "\n[fullscreen]")!.lowerBound,
                          "in [view], after pixel_grid")
            controller.window?.close()
        }
    }

    /// Viewer › Folders: the order and wrap (#118) write `[general] sort` and `wrap`, in place in the full file (a file
    /// of the generation before gets them at the end of `[general]`).
    func testTheSortAndWrapControlsWriteTheirSettings() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["general", "sort"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let view = controller.pane(.viewer).view
            let popup = try XCTUnwrap(controls(NSPopUpButton.self, in: view).first { $0.itemTitles.contains("Name, Z to A") })
            XCTAssertEqual(popup.titleOfSelectedItem, "Name")
            popup.selectItem(withTitle: "Date modified, newest first")
            _ = popup.target?.perform(popup.action, with: popup)
            XCTAssertTrue(spin(3) { self.store.config.sort == .modifiedDescending }, "the choice was written and applied")
            let wrap = try checkbox("Go from the last photo to the first", in: view)
            XCTAssertEqual(wrap.state, .off)
            wrap.performClick(nil)
            XCTAssertTrue(spin(3) { self.store.config.wrap })
            for (key, value) in [("sort", "\"modified-desc\""), ("wrap", "true")] {
                let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix(key + " = ") }
                XCTAssertEqual(lines.count, 1, fileText())
                XCTAssertTrue(lines.first?.hasPrefix("\(key) = \(value) ") ?? false, "\(lines)")
            }
            let file = fileText()
            XCTAssertTrue(file.range(of: "\npair_raw_jpeg = ")!.lowerBound < file.range(of: "\nsort = ")!.lowerBound
                          && file.range(of: "\nwrap = ")!.upperBound < file.range(of: "\n[view]")!.lowerBound,
                          "in [general], after pair_raw_jpeg")
            controller.window?.close()
        }
    }

    /// Viewer › Folders: merging the folders by capture time (#205), off by default, next to the order; turned on it is
    /// written in place in the full file, and a file of the generation before gets it at the end of `[general]`.
    func testTheMergeFoldersCheckboxWritesItsSetting() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["general", "merge_folders"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let merge = try checkbox("Merge the folders into one timeline when sorted by capture time",
                                     in: controller.pane(.viewer).view)
            XCTAssertEqual(merge.state, .off)
            merge.performClick(nil)
            XCTAssertTrue(spin(3) { self.store.config.mergeFolders }, "the click was written and applied")
            let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("merge_folders = ") }
            XCTAssertEqual(lines.count, 1, fileText())
            XCTAssertTrue(lines.first?.hasPrefix("merge_folders = true ") ?? false, "\(lines)")
            let file = fileText()
            XCTAssertTrue(file.range(of: "\nwrap = ")!.lowerBound < file.range(of: "\nmerge_folders = ")!.lowerBound
                          && file.range(of: "\nmerge_folders = ")!.upperBound < file.range(of: "\n[view]")!.lowerBound,
                          "in [general], after wrap")
            controller.window?.close()
        }
    }

    /// The face zoom's action (#105) is listed under Zoom with its built-in key.
    func testTheFaceZoomActionIsListedWithItsKey() throws {
        let controller = try makeController(toml: "")
        let pane = shortcuts(controller)
        let row = try XCTUnwrap(pane.rows().first { $0.actions == [.zoomFace] })
        XCTAssertEqual(row.group, "zoom")
        XCTAssertEqual(row.title, "Zoom to Next Face")
        XCTAssertEqual(row.id, "zoom.face")
        XCTAssertEqual(row.sequences, [try KeyChord.parseSequence("shift+f")])
        XCTAssertFalse(row.modified)
        controller.window?.close()
    }

    /// Viewer › Zoom: `[view] face_zoom` (#105), on by default; turned off it is written in place in the full file, and a
    /// file of the generation before (no such line) gets it at the end of `[view]`, after `fit`.
    func testTheFaceZoomCheckboxWritesItsSetting() throws {
        let generation = try XCTUnwrap(ConfigFile.settings.first { $0.path == ["view", "face_zoom"] }).generation
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let box = try checkbox("Find faces for the face zoom", in: controller.pane(.viewer).view)
            XCTAssertEqual(box.state, .on)
            box.performClick(nil)
            XCTAssertTrue(spin(3) { !self.store.config.faceZoom }, "the click was written and applied")
            let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("face_zoom = ") }
            XCTAssertEqual(lines.count, 1, fileText())
            let line = try XCTUnwrap(lines.first)
            XCTAssertTrue(line.hasPrefix("face_zoom = false ") && line.contains("# find faces in the background"), line)
            XCTAssertTrue(fileText().range(of: "\nfit = \"always\"")!.lowerBound
                          < fileText().range(of: "\nface_zoom = false")!.lowerBound, "in [view], after fit")
            controller.window?.close()
        }
    }

    /// Viewer › Folders: `[view] resume` (#100), on by default; turned off it is written in place in the full file.
    func testTheResumeCheckboxWritesItsSetting() throws {
        let controller = try makeController(toml: ConfigFile.defaultText)
        controller.select(.viewer)
        let resume = try checkbox("Open a folder at the photo last shown in it", in: controller.pane(.viewer).view)
        XCTAssertEqual(resume.state, .on)
        resume.performClick(nil)
        XCTAssertTrue(spin(3) { !self.store.config.resume }, "the click was written and applied")
        let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("resume = ") }
        XCTAssertEqual(lines.count, 1, fileText())
        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.hasPrefix("resume = false ") && line.contains("# a folder opens at the photo last shown in it"), line)
    }

    /// Viewer › Folders: `[general] recursive` (#120), on by default; turned off it is written in place in the full file,
    /// and a file of the generation before (no `[general]`) gets the table.
    func testTheSubfoldersCheckboxWritesItsSetting() throws {
        for text in [ConfigFile.defaultText, ConfigFile.text(.current, generation: ConfigFile.generation - 1)] {
            let controller = try makeController(toml: text)
            controller.select(.viewer)
            let recursive = try checkbox("Show the photos of a folder's subfolders too", in: controller.pane(.viewer).view)
            XCTAssertEqual(recursive.state, .on)
            recursive.performClick(nil)
            XCTAssertTrue(spin(3) { !self.store.config.recursive }, "the click was written and applied")
            let lines = fileText().components(separatedBy: "\n").filter { $0.hasPrefix("recursive = ") }
            XCTAssertEqual(lines.count, 1, fileText())
            XCTAssertTrue(fileText().contains("[general]\nrecursive = false"), fileText())
            controller.window?.close()
        }
    }

    /// The window handles text editing shortcuts itself (the app menu has no Edit › Paste), and ⌘W closes it rather
    /// than the viewer.
    func testCommandWClosesTheSettingsWindow() throws {
        let controller = try makeController()
        controller.show()
        let window = try XCTUnwrap(controller.window as? SettingsWindow)
        XCTAssertTrue(window.performKeyEquivalent(with: key(window, kVK_ANSI_W, "w", modifiers: .command)))
        XCTAssertFalse(window.isVisible)
    }
}
