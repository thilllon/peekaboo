import Foundation

/// The bursts of a browsing set (#106): runs of photos next to each other in it that one camera took close together,
/// each no more than `gap` seconds after the one before it (`[cull] burst_gap`). Made from the capture times the metadata
/// sweep and the decodes' probes have read (`CaptureIndex`, #168), off the main thread: a walk of the set, one lookup per
/// photo. A photo whose capture time is not known (not read yet, or it has none: a screenshot, an export without EXIF) is
/// a burst of its own; `state(of:)` tells the two apart, since the burst view lets a step pass through both (one not read
/// yet may still join its neighbours, one without a time belongs to no burst); one saved again since it was read stays in
/// its burst until it is read anew (`CaptureIndex.lastMetadata`). The viewer moves between bursts
/// (`nav.next_burst`, `nav.prev_burst`) and, in the burst view, within the one on screen; on the main thread every
/// question is a binary search.
///
/// Folders merged into one timeline (`BrowseSet.isMerged`, #205) interleave their cameras: there a burst is what one
/// camera took close together whatever another took meanwhile (`interleaved`). Its photos need not be next to each
/// other, so the bursts keep their photos' positions burst after burst (`members`), in the order of their first photos,
/// and every question is asked of a photo's place there; for runs of neighbours that place is its position.
public struct Bursts: Sendable {
    /// Where each burst begins in the set (in `members`, when there are), ascending: the first is 0 (none for an empty set).
    public let starts: [Int]
    /// The photos' positions in the set burst after burst, and each photo's place there; nil for runs of neighbours.
    private let members: [Int]?
    private let places: [Int]?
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
    /// the set, one hash of each photo's URL: ~1 ms for 5,000 photos, never on the main thread. `interleaved`: a photo
    /// joins the last one its camera took, whatever other cameras took between them (one more hash of the camera's name).
    public init(_ files: [ImageFile], index: CaptureIndex, gap: Double, interleaved: Bool = false) {
        var starts: [Int] = []
        var states = [State](repeating: .unread, count: files.count)
        if interleaved {
            var bursts: [[Int]] = []
            // The last photo each camera took, and its burst.
            var last: [String?: (metadata: CaptureMetadata, burst: Int)] = [:]
            for (i, file) in files.enumerated() {
                guard let metadata = index.lastMetadata(of: file) else { bursts.append([i]); continue }
                states[i] = metadata.time == nil ? .timeless : .timed
                var burst = bursts.count
                if metadata.time != nil, let before = last[metadata.camera], Self.joins(before.metadata, metadata, gap: gap) {
                    burst = before.burst
                    bursts[burst].append(i)
                } else {
                    bursts.append([i])
                }
                if metadata.time != nil { last[metadata.camera] = (metadata, burst) }
            }
            var members: [Int] = []
            members.reserveCapacity(files.count)
            for burst in bursts {
                starts.append(members.count)
                members += burst
            }
            var places = [Int](repeating: 0, count: files.count)
            for (place, i) in members.enumerated() { places[i] = place }
            self.members = members
            self.places = places
        } else {
            var previous: CaptureMetadata?
            for (i, file) in files.enumerated() {
                let metadata = index.lastMetadata(of: file)
                if let metadata { states[i] = metadata.time == nil ? .timeless : .timed }
                if i == 0 || !Self.joins(previous, metadata, gap: gap) { starts.append(i) }
                previous = metadata
            }
            members = nil
            places = nil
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
        members = nil
        places = nil
        var all = [State](repeating: .timed, count: fileCount)
        for (i, state) in states { all[i] = state }
        self.states = all
    }

    /// The bursts.
    public var count: Int { starts.count }

    /// A burst's photos may have others between them (folders merged into one timeline).
    public var isInterleaved: Bool { members != nil }

    /// Photo `i`'s place burst after burst: its position, for runs of neighbours.
    public func place(of i: Int) -> Int {
        guard let places, places.indices.contains(i) else { return i }
        return places[i]
    }

    /// The photo at `place` burst after burst (outside the set, `place` itself: a step past an end).
    public func photo(at place: Int) -> Int {
        guard let members, members.indices.contains(place) else { return place }
        return members[place]
    }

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
        let i = place(of: i)
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= i { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }

    /// The places of burst `b`'s photos: their positions, for runs of neighbours.
    public func range(of b: Int) -> Range<Int> {
        starts[b]..<(b + 1 < starts.count ? starts[b + 1] : fileCount)
    }

    /// The places of the burst photo `i` is in.
    public func range(containing i: Int) -> Range<Int> { range(of: burst(containing: i)) }

    /// Which photo of its burst photo `i` is (1-based), and how many the burst has (the HUD's `Burst 3/7`).
    public func number(of i: Int) -> (number: Int, count: Int) {
        let burst = range(containing: i)
        return (place(of: i) - burst.lowerBound + 1, burst.count)
    }

    /// The first photo of the burst after the one of photo `i`; nil in the last burst (`nav.next_burst`). `among` some photos of
    /// the set: the first of these in the next burst that has one, a look at each photo on the way.
    public func start(after i: Int, among photos: PhotoSubset? = nil) -> Int? {
        let b = burst(containing: i) + 1
        guard b < starts.count else { return nil }
        guard let photos else { return photo(at: starts[b]) }
        return (starts[b]..<fileCount).lazy.map(photo).first(where: photos.contains)
    }

    /// The first photo of the burst before the one of photo `i`; nil in the first burst (`nav.prev_burst`). `among`: as above.
    public func start(before i: Int, among photos: PhotoSubset? = nil) -> Int? {
        let b = burst(containing: i)
        guard b > 0 else { return nil }
        guard let photos else { return photo(at: starts[b - 1]) }
        guard let last = (0..<starts[b]).reversed().lazy.map(photo).first(where: photos.contains) else { return nil }
        return range(containing: last).lazy.map(photo).first(where: photos.contains)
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
    /// (with `toEnd` it stops at the end known so far): the arrows never stop at a guess. Interleaved bursts' steps count
    /// places, from a photo in no burst too: one step back undoes the one that went to it. A binary search.
    public func step(from i: Int, to target: Int, toEnd: Bool) -> Step {
        let from = place(of: i)
        guard state(of: i) == .timed else { return .go(toEnd ? target : photo(at: from + target - i)) }
        let burst = range(containing: i)
        let target = from + target - i
        guard !burst.contains(target) else { return .go(photo(at: target)) }
        let backward = target < burst.lowerBound
        let end = backward ? burst.lowerBound : burst.upperBound - 1
        if toEnd, end != from { return .go(photo(at: end)) }
        let across = backward ? burst.lowerBound - 1 : burst.upperBound
        let unread = across >= 0 && across < fileCount && state(of: photo(at: across)) == .unread
        if unread, !toEnd { return .go(photo(at: target)) }
        return .stay(backward: backward, soFar: unread)
    }

    /// The photo a step of `offset` (±1, or ±2: the next but one) goes to in the burst view, to have it ready: in an
    /// interleaved burst it need not be near photo `i`. Where a step of one stays at the burst's end, the first photo of
    /// the next (previous) burst, where the burst keys go on; nil when there is none.
    public func neighbour(_ offset: Int, of i: Int) -> Int? {
        switch step(from: i, to: i + offset, toEnd: false) {
        case .go(let target): return target >= 0 && target < fileCount ? target : nil
        case .stay(let backward, _):
            guard abs(offset) == 1 else { return nil }
            return backward ? start(before: i) : start(after: i)
        }
    }

    /// Where the burst view of interleaved bursts goes on when photo `i` leaves the set, with those `leaves` names (#102): to
    /// the next photo of its burst that stays, past its end to the next burst, `backward` to the one before it, before its
    /// beginning to the first photo of the burst before, and the other way when none is left that way. Nil for a photo in
    /// no burst, and when none stays. It asks about photos only until one stays.
    public func next(from i: Int, backward: Bool, leaves: (Int) -> Bool) -> Int? {
        guard state(of: i) == .timed else { return nil }
        func staying(_ places: some Sequence<Int>) -> Int? { places.first { !leaves(photo(at: $0)) }.map(photo(at:)) }
        let from = place(of: i), b = burst(containing: i)
        func after() -> Int? { staying(from + 1..<fileCount) }
        func before() -> Int? {
            if let near = staying((starts[b]..<from).reversed()) { return near }
            for other in (0..<b).reversed() {
                if let first = staying(range(of: other)) { return first }
            }
            return nil
        }
        return backward ? before() ?? after() : after() ?? before()
    }

    /// The same bursts, with the same photos known: what the HUD shows of them has not changed.
    public func isSame(as other: Bursts) -> Bool {
        fileCount == other.fileCount && starts == other.starts && states == other.states && members == other.members
    }

    /// What was known of photo `i`'s capture time when the bursts were made (`.unread` outside the set).
    public func state(of i: Int) -> State { states.indices.contains(i) ? states[i] : .unread }

    /// Photo `i`'s capture time was read when the bursts were made (it may have none).
    public func isKnown(_ i: Int) -> Bool { state(of: i) != .unread }
}
