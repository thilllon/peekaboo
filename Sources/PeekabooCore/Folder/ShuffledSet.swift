import Foundation

/// The browsing set in a random order, for the slideshow's shuffle (#123), and the way back to its own order. The
/// shuffled set is an ordinary browsing set (`ImagePipeline.setFiles`), so `nav.next` and its prefetch work on it
/// unchanged; it starts with the photo that was on screen.
public struct ShuffledSet: Sendable {
    /// The shuffled set: `files[k]` is `original[order[k]]`.
    public let files: [ImageFile]
    private let order: [Int]
    private let original: [ImageFile]

    /// `files` shuffled, with `files[first]` first. A walk of the set, no hashing: 5,000 files in 0.7 ms (the
    /// `setFiles` that follows costs 3–4 ms).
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
        self.files = order.map { files[$0] }
    }

    public init(_ files: [ImageFile], first: Int) {
        var generator = SystemRandomNumberGenerator()
        self.init(files, first: first, using: &generator)
    }

    /// The set in its own order again, from `current` (the shuffled set as the pipeline holds it now, with the stamps
    /// it read since), and where its photo at `index` is in it. The same files: put back in place, one walk. Files
    /// that left meanwhile (a filter that no longer keeps the photo it moved on from): the original order of those
    /// still there, by a lookup of each. 0.9 ms for 5,000 files.
    public func restored(_ current: [ImageFile], index: Int) -> (files: [ImageFile], index: Int) {
        if current.count == order.count,
           zip(current, order).allSatisfy({ $0.name == original[$1].name }) {
            var files = original
            for (k, i) in order.enumerated() { files[i] = current[k] }
            return (files, current.indices.contains(index) ? order[index] : 0)
        }
        var still: [URL: ImageFile] = [:]
        still.reserveCapacity(current.count)
        for file in current { still[file.url] = file }
        let files = original.compactMap { still[$0.url] }
        let shown = current.indices.contains(index) ? current[index].url : nil
        return (files, shown.flatMap { url in files.firstIndex { $0.url == url } } ?? 0)
    }
}
