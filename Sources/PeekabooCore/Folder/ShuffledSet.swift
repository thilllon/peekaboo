import Foundation

/// The browsing set in a random order, for the slideshow's shuffle (#123), and the way back to its own order. The
/// shuffled set is an ordinary browsing set, put in that order in place (`ImagePipeline.permute(order)`), so `nav.next`
/// and its prefetch work on it unchanged; it starts with the photo that was on screen.
public struct ShuffledSet: Sendable {
    /// Where each photo of the shuffled set was: its `k`-th photo is `original[order[k]]` (`ImagePipeline.permute`).
    public let order: [Int]
    private let original: [ImageFile]

    /// The shuffled set (tests, and the way back when files left it).
    public var files: [ImageFile] { order.map { original[$0] } }

    /// The first photo of the set in its own order (the folder's position, `[view] resume`).
    public var firstInOrder: ImageFile? { original.first }

    /// `files` shuffled, with `files[first]` first. A walk of the positions: no file is touched or hashed.
    public init<R: RandomNumberGenerator>(_ files: [ImageFile], first: Int, using generator: inout R) {
        var order = Array(files.indices)
        if files.indices.contains(first) {
            order.swapAt(0, first)
            order[1...].shuffle(using: &generator)
        } else {
            order.shuffle(using: &generator)
        }
        self.order = order
        self.original = files
    }

    /// Shuffled with a generator seeded once from the system's: one system call, not one per photo (5,000 photos:
    /// 0.04–0.1 ms, against ~3 ms with `SystemRandomNumberGenerator` throughout).
    public init(_ files: [ImageFile], first: Int) {
        var seed = SystemRandomNumberGenerator()
        var generator = SplitMix64(state: seed.next())
        self.init(files, first: first, using: &generator)
    }

    /// The order that puts `current` (the shuffled set as the pipeline holds it now) back in its own order
    /// (`ImagePipeline.permute`); nil when `current` is no longer the shuffled set (a file left it meanwhile), which then
    /// goes back by `restored`. A walk of the set that compares names.
    public func unshuffling(_ current: [ImageFile]) -> [Int]? {
        guard current.count == order.count, zip(current, order).allSatisfy({ $0.name == original[$1].name }) else {
            return nil
        }
        var back = [Int](repeating: 0, count: order.count)
        for (k, i) in order.enumerated() { back[i] = k }
        return back
    }

    /// The set in its own order again, from `current` (the shuffled set as the pipeline holds it now, with the stamps
    /// it read since), and where its photo at `index` is in it, by a lookup of each: the files that left meanwhile (a
    /// filter that no longer keeps the photo it moved on from) stay out. When none left, `unshuffling` is the way back.
    public func restored(_ current: [ImageFile], index: Int) -> (files: [ImageFile], index: Int) {
        var still: [URL: ImageFile] = [:]
        still.reserveCapacity(current.count)
        for file in current { still[file.url] = file }
        let files = original.compactMap { still[$0.url] }
        let shown = current.indices.contains(index) ? current[index].url : nil
        return (files, shown.flatMap { url in files.firstIndex { $0.url == url } } ?? 0)
    }
}

/// A small, fast generator (SplitMix64), seeded from the system's: good enough to shuffle photos.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
