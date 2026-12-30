import AppKit
import PeekabooCore

/// Wraps an `Action` for `NSMenuItem.representedObject`.
final class ActionBox: NSObject {
    let action: Action
    init(_ action: Action) { self.action = action }
}

/// Programmatic main menu (no nib), built from the live keymap: every item calls the same
/// `perform(_:)` as its key and shows the action's preferred chord. Keys never reach the
/// menu while the viewer window is key (the local key monitor consumes them first); the
/// equivalents matter for display, for mouse use, and for ⌘ shortcuts in other windows.
enum MainMenu {
    /// The app-menu item that offers an available update.
    static let updateItem = NSUserInterfaceItemIdentifier("update")

    /// `target` must implement `performMenuAction(_:)`, `showAbout(_:)`, `checkForUpdates(_:)` and `performUpdate(_:)`;
    /// `openRecent` makes File › Open Recent (none without it); `windowMenu` is the Window menu's delegate (the caller
    /// keeps it: a menu's delegate is weak).
    static func make(keymap: Keymap, target: AnyObject, openRecent: OpenRecentMenu? = nil,
                     windowMenu delegate: NSMenuDelegate? = nil) -> NSMenu {
        let selector = #selector(AppDelegate.performMenuAction(_:))
        func item(_ action: Action, _ title: String? = nil) -> NSMenuItem {
            Self.item(action, title, keymap: keymap, target: target, selector: selector)
        }

        let main = NSMenu()

        let appMenu = NSMenu(title: "Peekaboo")
        appMenu.addItem(withTitle: "About Peekaboo", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: "").target = target
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
            .target = target
        // "Update to 20261126-ab2342…" / "Restart to Update to …": shown while an update is available (`UpdateController`).
        let update = appMenu.addItem(withTitle: "Update", action: #selector(AppDelegate.performUpdate(_:)), keyEquivalent: "")
        update.target = target
        update.identifier = updateItem
        update.isHidden = true
        appMenu.addItem(.separator())
        appMenu.addItem(item(.config))
        appMenu.addItem(item(.configFile))
        appMenu.addItem(item(.reloadConfig))
        appMenu.addItem(item(.makeDefault))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Peekaboo", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.option, .command]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item(.quit, "Quit Peekaboo"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)

        var recent: [NSMenuItem] = []
        if let openRecent {
            let holder = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
            holder.submenu = openRecent.makeMenu()
            recent.append(holder)
        }
        main.addItem(submenu("File", [item(.open)] + recent + [
            item(.importPhotos), item(.openWithChooser), item(.share), item(.print), .separator(),
            item(.rename(nil)), item(.export(nil)), item(.saveRotation), item(.trash), item(.reveal), .separator(),
            item(.sharePicks), item(.copyPicks("ask")), item(.copyFiltered("ask")), item(.batch(.picks, .rename(nil))),
            item(.batch(.filtered, .rename(nil))), item(.batch(.picks, .export(nil))), item(.batch(.filtered, .export(nil))),
            item(.batch(.picks, .print)), item(.batch(.filtered, .print)), .separator(),
            item(.trashRejects), item(.moveRejects("ask")), .separator(),
            item(.close),
        ]))

        main.addItem(submenu("Edit", [
            item(.undo), item(.redo), .separator(),
            item(.copyImage), item(.copyPath), item(.copyName), .separator(),
            item(.selectAll), item(.selectNone), item(.selectInvert), item(.selectAgain), .separator(),
            submenu("Rating", (0...5).map { item(.rate($0)) }),
            submenu("Label", Action.labels.map { item(.label($0)) }),
            submenu("Flag", ["pick", "reject", "none"].map { item(.flag($0)) }),
            item(.autoAdvance),
        ]))

        // The filter (#98): every criterion, checked while it is on (`AppDelegate.validateMenuItem`), each group apart:
        // the flag (the picks are the picks-only view's key), the rating, the colours; then the photo on screen's label.
        func filterItem(_ criterion: String) -> NSMenuItem {
            item(.filter(criterion), KeyLabels.filterTitle(criterion))
        }
        let groups: [[String]] = [["unflagged", "rejects", "no_rejects"], (1...5).map { "rating:\($0)" } + ["unrated"],
                                  Action.labels.dropLast().map { "label:" + $0 }]
        var filters = [item(.picksOnly, "Picks")]
        for (i, group) in groups.enumerated() {
            if i > 0 { filters.append(.separator()) }
            filters += group.map(filterItem)
        }
        filters += [.separator(), filterItem("same"), filterItem("none")]

        main.addItem(submenu("View", [
            item(.hud, "Cycle Info Overlay"), item(.hudHide), item(.help), .separator(),
            submenu("Filter", filters), item(.bursts), item(.syncClock), item(.imageList), item(.grid), item(.metadata),
            item(.compare(2)), item(.compare(4)), item(.slideshow),
            .separator(),
            item(.zoomFit), item(.zoomFill), item(.zoomActual), item(.zoomSet(2)), item(.zoomIn), item(.zoomOut),
            item(.zoomToggle), item(.zoomKeep), item(.zoomFace), item(.zoomAFPoint), item(.raw), item(.hdr), item(.pixelGrid),
            .separator(),
            item(.histogram), item(.clipping), item(.focusPeaking), item(.exposureBoost), .separator(),
            item(.rotateClockwise), item(.rotateCounterClockwise), item(.flipHorizontal), item(.flipVertical), .separator(),
            item(.playPause), item(.frameNext), item(.framePrevious), .separator(),
            item(.background), .separator(),
            item(.fullscreen, "Enter Full Screen"), item(.fullscreenNative, "Enter Native Full Screen"),
        ]))

        let jumps = Set((keymap.bindings[.normal] ?? [:]).values.flatMap { $0 }.compactMap { action -> Int? in
            if case .jump(let n) = action { return n }
            return nil
        }).sorted()
        main.addItem(submenu("Go", [
            item(.next), item(.previous), item(.first), item(.last), .separator(),
            item(.nextFolder), item(.previousFolder), .separator(),
            item(.nextBurst), item(.previousBurst),
        ] + (jumps.isEmpty ? [] : [.separator()] + jumps.map { item(.jump($0)) })))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.delegate = delegate
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item(.help))
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        helpItem.submenu = helpMenu
        main.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        return main
    }
}

extension MainMenu {
    /// A menu item that runs `action` (`selector` on `target`, with the action as its `ActionBox`), showing the action's
    /// preferred chord in `keymap`.
    static func item(_ action: Action, _ title: String? = nil, keymap: Keymap, target: AnyObject,
                     selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title ?? KeyLabels.title(action), action: selector, keyEquivalent: "")
        item.target = target
        item.representedObject = ActionBox(action)
        if let chord = KeyLabels.menuChord(for: action, in: keymap),
           let (key, mods) = KeyLabels.menuKeyEquivalent(chord) {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = mods
        }
        return item
    }

    static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        for item in items { menu.addItem(item) }
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }
}

/// The Window menu's delegate: the viewer's title follows the photo on screen only at a pause (#147), so the menu has
/// the window titled with it before it shows.
final class WindowMenuTitles: NSObject, NSMenuDelegate {
    private let beforeShowing: () -> Void

    init(_ beforeShowing: @escaping () -> Void) { self.beforeShowing = beforeShowing }

    func menuNeedsUpdate(_ menu: NSMenu) { beforeShowing() }
}
