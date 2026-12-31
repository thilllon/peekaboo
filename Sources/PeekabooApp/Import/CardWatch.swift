import AppKit
import PeekabooCore

/// `[import] open_on_card` (#131): hears of cards that are put in while Peekaboo runs, and says so to the app, which opens the import
/// window, or does not (`AppDelegate.cameIn`). It is made only while the setting is on, a second after launch at the earliest.
///
/// macOS mounts the same card again after the Mac slept and when its reader is plugged in again: nobody put it in then. So each
/// card is remembered until Peekaboo quits, with the drive it was in (the reader's slot). One that comes back is news when it is the
/// same drive's, which never went, and the Mac has not slept since; or when its newest photo is another one. A card that was not
/// in before is always news.
///
/// All of it is on a utility queue. The main thread has the notification, which hands it on, and the answer.
final class CardWatch {
    /// What it asks of the system besides the import's hooks; as made here, nothing.
    struct Hooks {
        /// What tells a volume from others of its name, wherever it is mounted.
        var id: (URL) -> String? = { _ in nil }
        /// How many seconds the Mac has slept since it was started.
        var slept: () -> Double = { 0 }
        /// This user's session is the one on the screen.
        var isOnScreen: () -> Bool = { true }
        /// A card is looked at this many seconds after it came: one that is pulled at once is none, and two are one news.
        var delay = 1.0
        /// Asked again this many seconds after the app had no time for the news.
        var again = 0.5

        static let live = Hooks(id: { ResumePositions.uuid(ofVolumeAt: $0.path) }, slept: {
            (Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) / 1e9
        }, isOnScreen: { (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey as String] as? Bool ?? true })
    }

    private struct Known {
        let drives: Set<UInt64>
        let slept: Double
        /// The path on it and the size of its newest photo; empty when it has none.
        var newest: String?
    }

    private let mac: ImportWindowController.Hooks
    private let hooks: Hooks
    /// On the main thread, the names of the cards that came: false when that is to be said again later.
    private let cameIn: ([String]) -> Bool
    private let queue = DispatchQueue(label: "peekaboo.cards", qos: .utility)

    // On `queue`.
    private var center: NotificationCenter?
    private var observer: NSObjectProtocol?
    private var known: [String: Known] = [:]
    /// Volumes mounted since the last look, and cards nobody was told of yet.
    private var arrived: Set<String> = [], news: [ImportSource] = []
    private var isTelling = false

    init(mac: ImportWindowController.Hooks, hooks: Hooks, cameIn: @escaping ([String]) -> Bool) {
        (self.mac, self.hooks, self.cameIn) = (mac, hooks, cameIn)
    }

    deinit { if let observer { center?.removeObserver(observer) } }

    /// The cards that are in are known, and no news.
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let center = mac.notifications()
            self.center = center
            observer = center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: nil) { [weak self] note in
                guard let self, let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                queue.async { [weak self] in self?.mounted(volume.standardizedFileURL.path) }
            }
            for card in cards() {
                _ = wasPutIn(card)
                _ = hasNewPhotos(card)
            }
        }
    }

    private func cards() -> [ImportSource] { ImportSource.cards(in: mac.volumes(), under: mac.mounts, disk: mac.disk) }

    private func mounted(_ volume: String) {
        if arrived.isEmpty { queue.asyncAfter(deadline: .now() + hooks.delay) { [weak self] in self?.look() } }
        arrived.insert(volume)
    }

    private func look() {
        let came = cards().filter { arrived.contains($0.root.path) }, putIn = came.filter(wasPutIn)
        arrived = []
        news += putIn + came.filter { !putIn.contains($0) && hasNewPhotos($0) }
        tell()
        // To know them the next time: listing a card takes the longest.
        for card in putIn { _ = hasNewPhotos(card) }
    }

    private func id(_ card: ImportSource) -> String { hooks.id(card.root) ?? card.name }

    /// `card` is another one than those before, or comes from the drive that it was in, which never went, while the Mac did not sleep:
    /// somebody has put it in. Remembers where it is now.
    private func wasPutIn(_ card: ImportSource) -> Bool {
        let id = id(card), before = known[id], drives = mac.destination(card.root)?.drives ?? [], slept = hooks.slept()
        known[id] = Known(drives: drives, slept: slept, newest: before?.newest)
        return before.map { !drives.isEmpty && $0.drives == drives && slept - $0.slept < 1 } ?? true
    }

    /// The newest photo of `card` is not the one it had. Remembers it.
    private func hasNewPhotos(_ card: ImportSource) -> Bool {
        guard let files = try? card.list()?.files else { return false }
        let id = id(card), before = known[id]?.newest, newest = files.max { $0.modified < $1.modified }.map {
            "\($0.url.path.dropFirst(card.root.path.count)) \($0.byteSize)"  // (it may be mounted elsewhere the next time)
        } ?? ""
        known[id]?.newest = newest
        return before != nil && before != newest
    }

    /// Say what came, unless it went meanwhile or somebody else is at the Mac; again until the app has had time for it.
    private func tell() {
        guard !isTelling else { return }
        let there = Set(mac.volumes().map(\.url))
        news.removeAll { !there.contains($0.root) }
        guard !news.isEmpty else { return }
        guard hooks.isOnScreen() else { return news = [] }
        isTelling = true
        let names = news.map(\.name)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let isDone = cameIn(names)
            queue.async { [weak self] in
                guard let self else { return }
                if isDone { news.removeAll { names.contains($0.name) } }
                queue.asyncAfter(deadline: .now() + (isDone ? 0 : hooks.again)) { [weak self] in
                    self?.isTelling = false
                    self?.tell()
                }
            }
        }
    }
}
