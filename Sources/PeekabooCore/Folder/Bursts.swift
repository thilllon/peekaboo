import Foundation

/// The bursts of a browsing set (#106): runs of photos next to each other in it that one camera took close together,
/// each no more than `gap` seconds after the one before it (`[cull] burst_gap`). Made from the capture times the metadata
/// sweep and the decodes' probes have read (`CaptureIndex`, #168), off the main thread: a walk of the set, one lookup per
/// photo. A photo whose capture time is not known (not read yet, or it has none: a screenshot, an export without EXIF) is
/// a burst of its own until it is known. The viewer moves between bursts (`nav.next_burst`, `nav.prev_burst`) and, in
/// the burst view, within the one on screen; on the main thread every question is a binary search.
public struct Bursts: Sendable {
    /// Where each burst begins in the set, ascending: the first is 0 (none for an empty set).
    public let starts: [Int]
    /// The size of the set they were made for.
    public let fileCount: Int
    /// The photos whose capture time was known when they were made, by position (the HUD says `Burst …` for the others).
    private let known: [Bool]

    /// The bursts of `files` (in their order) by the capture times `index` knows, at most `gap` seconds apart. A walk of
    /// the set, one hash of each photo's URL: ~1 ms for 5,000 photos, never on the main thread.
    public init(_ files: [ImageFile], index: CaptureIndex, gap: Double) {
        var starts: [Int] = []
        var known = [Bool](repeating: false, count: files.count)
        var previous: CaptureMetadata?
        for (i, file) in files.enumerated() {
            let metadata = index.metadata(of: file)
            known[i] = metadata != nil
            if i == 0 || !Self.joins(previous, metadata, gap: gap) { starts.append(i) }
            previous = metadata
        }
        self.starts = starts
        self.fileCount = files.count
        self.known = known
    }

    /// Bursts beginning at `starts` in a set of `fileCount` photos, every one known (tests).
    init(starts: [Int], fileCount: Int) {
        self.starts = starts
        self.fileCount = fileCount
        self.known = [Bool](repeating: true, count: fileCount)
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

    /// The same bursts, with the same photos known: what the HUD shows of them has not changed.
    public func isSame(as other: Bursts) -> Bool {
        fileCount == other.fileCount && starts == other.starts && known == other.known
    }

    /// Photo `i`'s capture time was known when the bursts were made.
    public func isKnown(_ i: Int) -> Bool { known.indices.contains(i) && known[i] }
}
