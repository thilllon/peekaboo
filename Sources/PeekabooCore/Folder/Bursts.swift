import Foundation

/// The bursts of a browsing set (#106): runs of photos next to each other in it that one camera took close together,
/// each no more than `gap` seconds after the one before it (`[cull] burst_gap`). Made from the capture times the metadata
/// sweep and the decodes' probes have read (`CaptureIndex`, #168), off the main thread: a walk of the set, one lookup per
/// photo. A photo whose capture time is not known (not read yet, or it has none: a screenshot, an export without EXIF) is
/// a burst of its own; `state(of:)` tells the two apart, since the burst view lets a step pass through both (one not read
/// yet may still join its neighbours, one without a time belongs to no burst). The viewer moves between bursts
/// (`nav.next_burst`, `nav.prev_burst`) and, in the burst view, within the one on screen; on the main thread every
/// question is a binary search.
public struct Bursts: Sendable {
    /// Where each burst begins in the set, ascending: the first is 0 (none for an empty set).
    public let starts: [Int]
    /// The size of the set they were made for.
    public let fileCount: Int
    /// What was known of each photo's capture time when they were made, by position.
    private let states: [State]

    /// What the bursts knew of a photo's capture time.
    public enum State: UInt8, Sendable {
        /// Not read yet: the HUD says `Burst …`, and the burst view does not stop a step at it.
        case unread
        /// Read, and the photo has none (or no camera clock to compare): it belongs to no burst.
        case timeless
        /// Read, with a capture time: grouped with its neighbours.
        case timed
    }

    /// The bursts of `files` (in their order) by the capture times `index` knows, at most `gap` seconds apart. A walk of
    /// the set, one hash of each photo's URL: ~1 ms for 5,000 photos, never on the main thread.
    public init(_ files: [ImageFile], index: CaptureIndex, gap: Double) {
        var starts: [Int] = []
        var states = [State](repeating: .unread, count: files.count)
        var previous: CaptureMetadata?
        for (i, file) in files.enumerated() {
            let metadata = index.metadata(of: file)
            if let metadata { states[i] = metadata.time == nil ? .timeless : .timed }
            if i == 0 || !Self.joins(previous, metadata, gap: gap) { starts.append(i) }
            previous = metadata
        }
        self.starts = starts
        self.fileCount = files.count
        self.states = states
    }

    /// Bursts beginning at `starts` in a set of `fileCount` photos, every one read with a capture time unless `states`
    /// says otherwise (tests).
    init(starts: [Int], fileCount: Int, states: [Int: State] = [:]) {
        self.starts = starts
        self.fileCount = fileCount
        var all = [State](repeating: .timed, count: fileCount)
        for (i, state) in states { all[i] = state }
        self.states = all
    }

    /// The bursts.
    public var count: Int { starts.count }

    /// Photo `b` follows photo `a` in their burst: one camera (the same name and serial, or neither says) took both,
    /// `b` at most `gap` seconds before or after `a`. By the UTC moment when both files give their offset, else by the
    /// camera's clock.
    static func joins(_ a: CaptureMetadata?, _ b: CaptureMetadata?, gap: Double) -> Bool {
        guard let a, let b, let ta = a.time, let tb = b.time, a.camera == b.camera else { return false }
        let delta: Double
        if let ua = ta.utc, let ub = tb.utc { delta = ub - ua } else { delta = tb.local - ta.local }
        return abs(delta) <= gap
    }

    /// Which burst photo `i` is in (0-based). A binary search.
    public func burst(containing i: Int) -> Int {
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= i { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }

    /// The positions of burst `b`.
    public func range(of b: Int) -> Range<Int> {
        starts[b]..<(b + 1 < starts.count ? starts[b + 1] : fileCount)
    }

    /// The positions of the burst photo `i` is in.
    public func range(containing i: Int) -> Range<Int> { range(of: burst(containing: i)) }

    /// The first photo of the burst after the one of photo `i`; nil in the last burst (`nav.next_burst`).
    public func start(after i: Int) -> Int? {
        let b = burst(containing: i) + 1
        return b < starts.count ? starts[b] : nil
    }

    /// The first photo of the burst before the one of photo `i`; nil in the first burst (`nav.prev_burst`).
    public func start(before i: Int) -> Int? {
        let b = burst(containing: i)
        return b > 0 ? starts[b - 1] : nil
    }

    /// Where a step of the burst view goes.
    public enum Step: Equatable, Sendable {
        /// To this photo.
        case go(Int)
        /// Nowhere: the step would leave the burst (`backward`: before its first photo). `soFar`: the photo across that
        /// end is not read yet, so the burst may go on once it is.
        case stay(backward: Bool, soFar: Bool)
    }

    /// A step of the burst view from photo `i` towards photo `target`: within `i`'s burst it goes; past its end it stays,
    /// or with `toEnd` (Home, End, a jump) goes as far as that end. A photo in no burst (not read yet, or without a capture
    /// time) keeps nothing: a step from it goes. A step to a neighbour not read yet goes too, since it may join the burst
    /// (with `toEnd` it stops at the end known so far): the arrows never stop at a guess. A binary search.
    public func step(from i: Int, to target: Int, toEnd: Bool) -> Step {
        guard state(of: i) == .timed else { return .go(target) }
        let burst = range(containing: i)
        guard !burst.contains(target) else { return .go(target) }
        let backward = target < burst.lowerBound
        let end = backward ? burst.lowerBound : burst.upperBound - 1
        if toEnd, end != i { return .go(end) }
        let across = backward ? burst.lowerBound - 1 : burst.upperBound
        let unread = across >= 0 && across < fileCount && state(of: across) == .unread
        if unread, !toEnd { return .go(target) }
        return .stay(backward: backward, soFar: unread)
    }

    /// The same bursts, with the same photos known: what the HUD shows of them has not changed.
    public func isSame(as other: Bursts) -> Bool {
        fileCount == other.fileCount && starts == other.starts && states == other.states
    }

    /// What was known of photo `i`'s capture time when the bursts were made (`.unread` outside the set).
    public func state(of i: Int) -> State { states.indices.contains(i) ? states[i] : .unread }

    /// Photo `i`'s capture time was read when the bursts were made (it may have none).
    public func isKnown(_ i: Int) -> Bool { state(of: i) != .unread }
}
