import AppKit
import PeekabooCore

/// `[import] open_on_card` (#131): hears of cards that are put in while Peekaboo runs, and says so to the app, which opens the import
/// window, or does not (`AppDelegate.cameIn`). It is made only while the setting is on, a second after launch at the earliest.
///
/// macOS mounts the same card again after the Mac slept and when its reader is plugged in again: nobody put it in then. So each
/// card is remembered until Peekaboo quits, with the drive it was in (the reader's slot). One that comes back is news when it is the
/// same drive's, which never went, and the Mac has not slept since; or when it has a newer photo. A card that was not in before is
/// always news.
///
/// The main thread has the notification, which hands it on, and the answer. All else is on a utility queue, but for what asks a card:
/// each is read on a thread of its own, as one may be slow, or never answer, and the others are news all the same. Nothing is read
/// of a card that is being ejected (`letGo`), nor when nobody listens any more.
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
        /// Asked again this many seconds after the app had no time for the news. Nor are cards that came with others waited for longer.
        var again = 0.5

        static let live = Hooks(id: { ResumePositions.uuid(ofVolumeAt: $0.path) }, slept: {
            (Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) / 1e9
        }, isOnScreen: { (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey as String] as? Bool ?? true })
    }

    /// The newest photo or clip of a card (`ImportSource.Listing.newest`).
    private struct Newest {
        /// Its path on the card, which may be mounted elsewhere the next time.
        var path = "", size: Int64 = 0
        var time = -Double.infinity
    }

    private struct Known {
        let drives: Set<UInt64>
        let slept: Double
        /// nil: it was not listed yet.
        var newest: Newest?
    }

    /// A volume that was mounted is looked at, and listed when it is a card.
    private final class Reading {
        let volume: URL
        let stop = ImportWindowController.Flag()
        /// Left once nothing is read there any more.
        let isOver = DispatchGroup()
        // On `queue`.
        var isLookedAt = false
        /// What is known of the card is kept under this name, once it is one; and whether nobody is to be told when it has newer photos.
        var id: String?, isToldOf = false

        init(_ volume: URL) { self.volume = volume }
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
    private var isLooking = false, isTelling = false
    private var readings: [Reading] = []
    /// The volumes that are being ejected.
    private var leaving: [URL]

    /// `leaving`: volumes that are being ejected already.
    init(mac: ImportWindowController.Hooks, hooks: Hooks, leaving: [URL] = [], cameIn: @escaping ([String]) -> Bool) {
        (self.mac, self.hooks, self.leaving, self.cameIn) = (mac, hooks, leaving, cameIn)
    }

    deinit {
        if let observer { center?.removeObserver(observer) }
        for reading in readings { reading.stop.raise() }
    }

    /// The cards that are in are known, and no news.
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let center = mac.notifications()
            self.center = center
            observer = center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: nil) { [weak self] note in
                guard let self, let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                queue.async { [weak self] in
                    self?.arrived.insert(volume.standardizedFileURL.path)
                    self?.lookSoon()
                }
            }
            for volume in mac.volumes() where !leaving.contains(volume.url) { read(volume, isNews: false) }
        }
    }

    /// `volumes` are about to be ejected: nothing is read there any more, until they stay after all (`ejected`). `done`, on the main
    /// thread, once that is so.
    func letGo(of volumes: [URL], _ done: @escaping () -> Void) {
        queue.async { [self] in
            leaving += volumes
            let all = DispatchGroup()
            for reading in readings where volumes.contains(reading.volume) {
                reading.stop.raise()
                all.enter()
                reading.isOver.notify(queue: queue) { all.leave() }
            }
            all.notify(queue: .main, execute: done)
        }
    }

    /// macOS is done with them, one way or the other: what is at their places by now may be looked at.
    func ejected(_ volumes: [URL]) {
        queue.async { [weak self] in
            self?.leaving.removeAll(where: volumes.contains)
            self?.lookSoon()
        }
    }

    private func lookSoon() {
        guard !isLooking, !arrived.isEmpty else { return }
        isLooking = true
        queue.asyncAfter(deadline: .now() + hooks.delay) { [weak self] in self?.look() }
    }

    private func look() {
        isLooking = false
        let came = mac.volumes().filter { arrived.contains($0.url.path) && !leaving.contains($0.url) }
        arrived.formIntersection(leaving.map(\.path))
        for volume in came { read(volume, isNews: true) }
        // One that does not answer is not waited for (`lookedAt`).
        queue.asyncAfter(deadline: .now() + hooks.again) { [weak self] in self?.tell() }
    }

    /// `isNews`: when it is a card that somebody has put in, or has newer photos.
    private func read(_ volume: AppInstall.Volume, isNews: Bool) {
        // (Where another one was read, that is no more.)
        for old in readings where old.volume == volume.url { old.stop.raise() }
        let reading = Reading(volume.url), stop = reading.stop
        readings.append(reading)
        reading.isOver.enter()
        DispatchQueue.global(qos: .utility).async { [weak self, queue, mac, hooks] in
            defer { reading.isOver.leave() }
            let card = stop.isUp ? nil : ImportSource.cards(in: [volume], under: mac.mounts, disk: mac.disk).first
            let id = card.map { hooks.id($0.root) ?? $0.name }, drives = card.flatMap { mac.destination($0.root)?.drives } ?? []
            queue.async { self?.lookedAt(reading, card, id, drives, isNews) }
            // To know it the next time: listing a card takes the longest.
            let listing = try? card?.list { stop.isUp }, newest = listing.map { listing in
                listing.newest.map { Newest(path: String($0.url.path.dropFirst(volume.url.path.count)), size: $0.byteSize, time: $0.modified) }
                    ?? Newest()
            }
            queue.async { self?.listed(reading, card, newest) }
        }
    }

    /// It is another card than those before, or comes from the drive that it was in, which never went, while the Mac did not sleep:
    /// somebody has put it in. Remembers where it is now.
    private func lookedAt(_ reading: Reading, _ card: ImportSource?, _ id: String?, _ drives: Set<UInt64>, _ isNews: Bool) {
        reading.isLookedAt = true
        if let card, let id, !reading.stop.isUp {
            let before = known[id], slept = hooks.slept()
            let wasPutIn = before.map { !drives.isEmpty && $0.drives == drives && slept - $0.slept < 1 } ?? true
            known[id] = Known(drives: drives, slept: slept, newest: before?.newest)
            (reading.id, reading.isToldOf) = (id, wasPutIn || !isNews)
            if isNews, wasPutIn { add(card) }
        }
        // (Two that came together are one news.)
        if readings.allSatisfy(\.isLookedAt) { tell() }
    }

    /// The newest photo of the card is newer than what it had, and another one: neither a photo that was deleted, nor what an app has
    /// written beside them, is news. (All times on a card change with the Mac's time zone.) Remembers it.
    private func listed(_ reading: Reading, _ card: ImportSource?, _ newest: Newest?) {
        readings.removeAll { $0 === reading }
        guard let card, let newest, let id = reading.id, !reading.stop.isUp else { return }
        let before = known[id]?.newest, isSame = before.map { $0.path == newest.path && $0.size == newest.size } ?? true
        guard isSame || newest.time > before!.time else { return }
        known[id]?.newest = newest
        guard !isSame, !reading.isToldOf else { return }
        add(card)
        tell()
    }

    /// (One that went and came again before there was time for it is one news.)
    private func add(_ card: ImportSource) {
        news.removeAll { $0.root == card.root }
        news.append(card)
    }

    /// Say what came, unless it went meanwhile or somebody else is at the Mac; again until the app has had time for it.
    private func tell() {
        guard !isTelling else { return }
        let there = Set(mac.volumes().map(\.url))
        news.removeAll { !there.contains($0.root) }
        guard !news.isEmpty else { return }
        guard hooks.isOnScreen() else { return news = [] }
        isTelling = true
        let told = news
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let isDone = cameIn(told.map(\.name))
            queue.async { [weak self] in
                guard let self else { return }
                if isDone { news.removeAll(where: told.contains) }
                queue.asyncAfter(deadline: .now() + (isDone ? 0 : hooks.again)) { [weak self] in
                    self?.isTelling = false
                    self?.tell()
                }
            }
        }
    }
}
