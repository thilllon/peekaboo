import Foundation

/// When what changed in the folders on screen is listed (#131). Another app may fill them for minutes, five or twenty photos a
/// second from a card, and the set would be made anew with every one, next to somebody who steps through the first. So a
/// change waits for a pause of the user, and while changes keep coming there is one listing every `interval`. Those of a hand
/// (a photo deleted in Finder, and another one) are fewer: the first are listed at once, one by one.
///
/// All times are given: `Trace.now()`, which stands still while the Mac sleeps.
struct RescanPace {
    /// So many seconds lie between two listings, on average. 0: every change is listed at once (headless viewers, but for the
    /// tests that say otherwise).
    var interval: TimeInterval
    /// So many listings come at once before the interval counts, and again once as many intervals went by without one.
    static let atOnce = 3
    /// Somebody may step without a pause for minutes (a key held, a slideshow of half a second): a change that has waited this
    /// long is listed right after a step, when the next one is farthest.
    static let patience: TimeInterval = 10
    /// Or at the first step so near the end of the set that it is reached before the listing after it, at three steps a second.
    static let nearEnd = 10

    /// When the first change came that is not listed yet.
    private var waitingSince: UInt64?
    /// When a listing would begin now had none come early.
    private var due: UInt64 = 0

    init(interval: TimeInterval) { self.interval = interval }

    var isWaiting: Bool { waitingSince != nil }

    /// Something changed.
    mutating func changed(at now: UInt64) {
        if waitingSince == nil { waitingSince = now }
    }

    /// So many seconds what waits is not listed yet (0: now; nil: nothing waits). `pause`: how long it is until the user has
    /// not stepped for long enough.
    func wait(at now: UInt64, pause: TimeInterval) -> TimeInterval? {
        guard isWaiting else { return nil }
        return interval > 0 ? max(0, early(at: now), pause) : 0
    }

    /// The user has just made a step, which leaves `photosLeft` photos the way it went: what waits is listed now all the same.
    func isDueAfterStep(at now: UInt64, photosLeft: Int) -> Bool {
        guard let waitingSince, early(at: now) <= 0 else { return false }
        return photosLeft <= Self.nearEnd || Double(now - waitingSince) / 1e9 >= Self.patience
    }

    /// What waits is listed from now on.
    mutating func begins(at now: UInt64) {
        waitingSince = nil
        due = max(due, now) + UInt64(interval * 1e9)
    }

    /// A listing begins that somebody asked for, which shows what waits as well.
    mutating func covered() { waitingSince = nil }

    /// The user began something of their own that may change the folder: that shows at once.
    mutating func startOver() { due = 0 }

    /// The seconds until a listing may begin, negative once it may.
    private func early(at now: UInt64) -> TimeInterval {
        (Double(due) - Double(now)) / 1e9 - Double(Self.atOnce - 1) * interval
    }
}
