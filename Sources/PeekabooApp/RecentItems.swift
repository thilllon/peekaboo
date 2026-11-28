import AppKit
import PeekabooCore

/// The folders and files opened lately (#100): what File › Open Recent lists, and what the Dock menu and Apple menu ›
/// Recent Items show. The app's own list is macOS's, kept through `NSDocumentController` (Info.plist's document types
/// include folders); others keep theirs in memory.
///
/// `NSDocumentController` is main-thread only. Creating it costs 0.03 ms and a note 0.04–0.15 ms (it updates the list
/// later, on its own), so the app delegate notes an open's URLs at the viewer's next pause (`afterPause`), after the
/// open's first frame and never in a skim, and only as many as the list holds (`limit`): of 200 folders opened together,
/// the last 10. Reading the list costs 1.4–12 ms: only File › Open Recent does, when it opens.
struct RecentItems {
    var note: ([URL]) -> Void
    /// The one opened last first.
    var urls: () -> [URL]
    var clear: () -> Void
    /// How many items the list keeps: the ones noted before the last `limit` of a note are dropped from it at once.
    var limit: () -> Int = { 10 }

    /// macOS's list for the app, as long as System Settings › Desktop & Dock › Recent documents, apps, and servers sets
    /// (10 by default; none: nothing is noted).
    static let system = RecentItems(
        note: { urls in for url in urls { NSDocumentController.shared.noteNewRecentDocumentURL(url) } },
        urls: { NSDocumentController.shared.recentDocumentURLs },
        clear: { NSDocumentController.shared.clearRecentDocuments(nil) },
        limit: { NSDocumentController.shared.maximumRecentDocumentCount })

    /// A list that lives as long as the value (and its copies), at most `limit` items, as macOS keeps its own.
    static func inMemory(limit: Int = 10) -> RecentItems {
        final class Box { var urls: [URL] = [] }
        let box = Box()
        return RecentItems(note: { urls in
            for url in urls {
                box.urls.removeAll { $0.path == url.path }
                box.urls.insert(url, at: 0)
            }
            box.urls = Array(box.urls.prefix(limit))
        }, urls: { box.urls }, clear: { box.urls.removeAll() }, limit: { limit })
    }

    /// macOS's list for Peekaboo.app as the user runs it (`usesSystemList`), else one in memory.
    static func forApp(presentation: Presentation) -> RecentItems {
        usesSystemList(presentation: presentation) ? .system : .inMemory()
    }

    /// Not headless (tests), in scripted runs or outside an app bundle, where the system's list would be another
    /// program's or none.
    static func usesSystemList(presentation: Presentation, scripted: Bool = getenv("PEEKABOO_ACTIONS") != nil,
                               bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        presentation == .interactive && !scripted && bundleURL.pathExtension == "app"
    }

    /// What one open adds: the URL opened alone (a folder or a file), else the folders among several (the files
    /// dropped with them are a selection, not items to open again on their own).
    static func items(of urls: [URL]) -> [URL] {
        urls.count == 1 ? urls : urls.filter(\.hasDirectoryPath)
    }
}

/// File › Open Recent: the recent items, made when the submenu opens (never at launch): each with its name (and its
/// folder's when two share one) and its icon, then Clear Menu.
final class OpenRecentMenu: NSObject, NSMenuDelegate {
    private let urls: () -> [URL]
    private let open: (URL) -> Void
    private let clear: () -> Void

    init(urls: @escaping () -> [URL], open: @escaping (URL) -> Void, clear: @escaping () -> Void) {
        self.urls = urls
        self.open = open
        self.clear = clear
    }

    /// A new, empty submenu for the File menu (a menu belongs to one item, and the main menu is rebuilt when the keymap
    /// changes); its items are made by `menuNeedsUpdate`.
    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Open Recent")
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = self.urls()
        let names = urls.map { FileManager.default.displayName(atPath: $0.path) }
        let counts = names.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        for (url, name) in zip(urls, names) {
            let title = counts[name, default: 0] > 1 ? "\(name) — \(url.deletingLastPathComponent().lastPathComponent)" : name
            let item = NSMenuItem(title: title, action: #selector(openItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = (url.path as NSString).abbreviatingWithTildeInPath
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: urls.isEmpty ? nil : #selector(clearItems(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    /// The items have no key equivalents. Without this, AppKit may fill the menu to search it when a key goes to the
    /// main menu, which reads the recent items (1.4–12 ms).
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }

    @objc private func openItem(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open(url) }
    }

    @objc private func clearItems(_ sender: Any?) { clear() }
}
