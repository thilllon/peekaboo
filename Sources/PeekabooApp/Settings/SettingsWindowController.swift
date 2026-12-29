import AppKit
import PeekabooCore

/// The Settings window (`app.config`, ⌘,): every option of config.toml, written to the file as it changes.
///
/// Nothing of it exists until it is first opened: the window and the selected pane are built then (measured with
/// `PEEKABOO_TRACE=1`: "settings window built"), the other panes when they are first selected. It follows the file:
/// any load of config.toml — an edit here, a save in an editor — refreshes the visible pane, and a file with an
/// error shows the error above the panes (edits wait until it is fixed).
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    enum Pane: String, CaseIterable {
        case general, viewer, keyboard, files, performance, updates

        var title: String {
            switch self {
            case .general: return "General"
            case .viewer: return "Viewer"
            case .keyboard: return "Keyboard"
            case .files: return "Files"
            case .performance: return "Performance"
            case .updates: return "Updates"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .viewer: return "photo"
            case .keyboard: return "keyboard"
            case .files: return "folder"
            case .performance: return "speedometer"
            case .updates: return "arrow.triangle.2.circlepath"
            }
        }
    }

    let model: SettingsModel
    private let updateStatus: () -> String?
    private let openConfigFile: () -> Void
    private var panes: [Pane: SettingsPane] = [:]
    private(set) var current: Pane = .general
    private let container = NSView()
    private let banner: ConfigProblemBanner
    private var observer: NSObjectProtocol?

    /// In front and key, or out of sight for tests (`.headless`).
    let presentation: Presentation
    private var offScreenObserver: NSObjectProtocol?

    /// `updateStatus`: the updater's status line now (`AppDelegate.updateStatus`; nil without an updater), shown when
    /// the Updates pane opens. `openConfigFile`: `app.config_file`.
    init(store: ConfigStore, updateStatus: @escaping () -> String?, presentation: Presentation = .interactive,
         openConfigFile: @escaping () -> Void) {
        model = SettingsModel(store: store)
        self.updateStatus = updateStatus
        self.presentation = presentation
        self.openConfigFile = openConfigFile
        banner = ConfigProblemBanner(openConfigFile)
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                                    styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.staysOffScreen = presentation == .headless
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        super.init(window: window)
        window.delegate = self
        let toolbar = NSToolbar(identifier: "PeekabooSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        let content = NSStackView(views: [banner, container])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 0
        banner.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        window.contentView = content

        observer = NotificationCenter.default.addObserver(forName: ConfigStore.didLoadNotification, object: store,
                                                          queue: .main) { [weak self] _ in self?.configLoaded() }
        model.onProblemChanged = { [weak self] in
            guard let self else { return }
            // A refused edit wrote nothing: the controls show what the file says again.
            if self.model.editError != nil { self.panes[self.current]?.refresh() }
            self.updateBanner()
        }
        select(.general)
        window.center()
        if presentation == .headless { offScreenObserver = window.keepOffScreen() }
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit {
        for observer in [observer, offScreenObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
    }

    /// Bring the window to the front, on `pane` if given; headless: order it in out of sight (`Presentation`).
    func show(_ pane: Pane? = nil) {
        if let pane, pane != current { select(pane) }
        if presentation == .headless {
            window?.orderInOutOfSight()
            return
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The pane object (built on first use).
    func pane(_ pane: Pane) -> SettingsPane {
        if let existing = panes[pane] { return existing }
        let made: SettingsPane
        switch pane {
        case .general: made = GeneralPane(model: model, openConfigFile: { [weak self] in self?.openConfigFile() })
        case .viewer: made = ViewerPane(model: model)
        case .keyboard: made = ShortcutsPane(model: model)
        case .files: made = FilesPane(model: model)
        case .performance: made = PerformancePane(model: model)
        case .updates: made = UpdatesPane(model: model, status: updateStatus)
        }
        panes[pane] = made
        return made
    }

    func select(_ pane: Pane) {
        (panes[current] as? ShortcutsPane)?.stopRecording()
        current = pane
        window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(pane.rawValue)
        window?.title = pane.title
        let object = self.pane(pane)
        let view = object.view
        object.refresh()
        container.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        updateBanner()
        window?.fitContent()
    }

    private func configLoaded() {
        model.fileLoaded()
        panes[current]?.refresh()
        updateBanner()
    }

    private func updateBanner() {
        if banner.show(model.problem) { window?.fitContent() }
    }

    // MARK: NSToolbarDelegate

    private var identifiers: [NSToolbarItem.Identifier] { Pane.allCases.map { NSToolbarItem.Identifier($0.rawValue) } }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = pane.title
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
        item.target = self
        item.action = #selector(toolbarItemClicked(_:))
        return item
    }

    @objc private func toolbarItemClicked(_ sender: NSToolbarItem) {
        guard let pane = Pane(rawValue: sender.itemIdentifier.rawValue), pane != current else { return }
        select(pane)
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        (panes[current] as? ShortcutsPane)?.stopRecording()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // The default apps may have changed in Finder meanwhile.
        if current == .general { panes[current]?.refresh() }
    }

    func windowDidResignKey(_ notification: Notification) {
        (panes[current] as? ShortcutsPane)?.cancelRecording()
    }
}

/// The top of a window that writes config.toml (Settings, the import window): what is wrong with the file, and a button that
/// opens it. Hidden while nothing is.
final class ConfigProblemBanner: NSStackView {
    private let text = NSTextField(wrappingLabelWithString: "")
    private let open: ControlAction

    init(_ openConfigFile: @escaping () -> Void) {
        open = ControlAction { _ in openConfigFile() }
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 0, right: 20)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    /// At the first problem: the symbol costs 4 ms.
    private func fill() {
        text.textColor = .systemRed
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.preferredMaxLayoutWidth = 470
        let warning = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Error")!)
        warning.contentTintColor = .systemRed
        let button = NSButton(title: "Open config.toml", target: open, action: #selector(ControlAction.fire(_:)))
        button.controlSize = .small
        for view in [warning, text, NSView(), button] { addArrangedSubview(view) }
    }

    /// True when it came or went: the window's height changes.
    func show(_ problem: String?) -> Bool {
        if problem != nil, arrangedSubviews.isEmpty { fill() }
        text.stringValue = problem ?? ""
        guard isHidden != (problem == nil) else { return false }
        isHidden = problem == nil
        return true
    }
}

extension NSWindow {
    /// The window's content size follows what is in it (top edge fixed), at once: an animated resize would hold the main
    /// thread for its 0.1–0.2 s.
    func fitContent() {
        guard let content = contentView else { return }
        content.layoutSubtreeIfNeeded()
        var frame = frameRect(forContentRect: NSRect(origin: .zero, size: content.fittingSize))
        frame.origin = NSPoint(x: self.frame.minX, y: self.frame.maxY - frame.height)
        setFrame(frame, display: isVisible, animate: false)
    }
}

/// Text fields get the standard editing shortcuts (`EditingKeys`), and ⌘W closes this window rather than the viewer.
final class SettingsWindow: NSWindow {
    /// Headless (tests): the frame stays where it is put, off every screen (`Presentation`).
    var staysOffScreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        staysOffScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let chord = KeyChord(event: event), chord.modifiers.contains(.command),
              chord.modifiers.isDisjoint(with: [.option, .control]) else { return super.performKeyEquivalent(with: event) }
        if chord.key == "w", !chord.modifiers.contains(.shift) {
            performClose(nil)
            return true
        }
        if EditingKeys.perform(event, in: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
