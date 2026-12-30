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
    /// The watchers tell what the user's own command did within this time, also in a folder that never rests: until then no
    /// change waits for a pause.
    static let ownTime: TimeInterval = 2
    /// So many looks in a row at a photo that is still being written are equally far apart (`untilNextLook`).
    static let evenLooks = 5

    /// When the first change came that is not listed yet.
    private var waitingSince: UInt64?
    /// A watcher reported some of what waits: its listing counts.
    private var isReported = false
    /// When a listing would begin now had none come early.
    private var due: UInt64 = 0
    /// The end of the `ownTime`.
    private var ownUntil: UInt64 = 0
    /// How many times in a row the folder was looked at once more without a report of a watcher in between.
    private var looks = 0

    init(interval: TimeInterval) { self.interval = interval }

    var isWaiting: Bool { waitingSince != nil }

    /// A watcher reports a change.
    mutating func changed(at now: UInt64) {
        if waitingSince == nil { waitingSince = now }
        isReported = true
        looks = 0
    }

    /// The viewer wants a listing after another one: to put the photos that came in their order, or to look once more (`isLook`) at
    /// one that was still being written. It waits as a change does and takes no other one's place: that shows as soon as without it.
    mutating func followUp(at now: UInt64, isLook: Bool = false) {
        if waitingSince == nil { waitingSince = now }
        if isLook { looks += 1 }
    }

    /// How long until the next look at a photo just written, when a photo is through after `settle` seconds without a write: an
    /// image that is written again for as long as the folder is open (a camera's live picture) is looked at less and less often.
    func untilNextLook(settle: TimeInterval) -> TimeInterval { settle * Double(max(1, looks - Self.evenLooks + 2)) }

    /// So many seconds what waits is not listed yet (0: now; nil: nothing waits). `pause`: how long it is until the user has
    /// not stepped for long enough.
    func wait(at now: UInt64, pause: TimeInterval) -> TimeInterval? {
        guard isWaiting else { return nil }
        return interval > 0 ? max(0, early(at: now), now < ownUntil ? 0 : pause) : 0
    }

    /// The user has just made a step, which leaves `photosLeft` photos the way it went: what waits is listed now all the same.
    func isDueAfterStep(at now: UInt64, photosLeft: Int) -> Bool {
        guard let waitingSince, early(at: now) <= 0 else { return false }
        return photosLeft <= Self.nearEnd || Double(now - waitingSince) / 1e9 >= Self.patience
    }

    /// What waits is listed from now on.
    mutating func begins(at now: UInt64) {
        if isReported { due = max(due, now) + UInt64(interval * 1e9) }
        covered()
    }

    /// A listing begins that somebody asked for, which shows what waits as well.
    mutating func covered() { (waitingSince, isReported) = (nil, false) }

    /// A command of the user's own began that may change the folder, or it has ended: what it did shows at once, also right
    /// after a step, as the next key may be meant for the photo that comes then.
    mutating func startOver(at now: UInt64) { (due, ownUntil) = (0, now + UInt64(Self.ownTime * 1e9)) }

    /// The seconds until a listing may begin, negative once it may.
    private func early(at now: UInt64) -> TimeInterval {
        (Double(due) - Double(now)) / 1e9 - Double(Self.atOnce - 1) * interval
    }
}

/// A call on the main thread that comes once. Asked for again before that, it comes at the earlier of the two times.
final class Reminder {
    private var pending: (time: DispatchTime, work: DispatchWorkItem)?

    func comes(in seconds: TimeInterval, _ call: @escaping () -> Void) {
        let time = DispatchTime.now() + seconds
        if let pending, pending.time <= time { return }
        cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pending = nil
            call()
        }
        pending = (time, work)
        DispatchQueue.main.asyncAfter(deadline: time, execute: work)
    }

    func cancel() {
        pending?.work.cancel()
        pending = nil
    }
}
