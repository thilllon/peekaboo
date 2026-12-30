/// The photos selected for an action on many (#115): one bit per position of the browsing set, so that a rectangle, a
/// Shift-click or Select All among 100,000 photos takes a microsecond. Which photo is at a position is not its business:
/// `ImagePipeline.selection` is the one of the set shown, and moves with it.
///
/// Shift and a rectangle change what was selected as they began (`begin(at:)`) and take back what they no longer reach,
/// until something else begins: that starts from what they left.
public struct PhotoSelection: Sendable {
    /// Positions of the set.
    private(set) var size: Int
    /// Photo `i` is bit `i % 64` of word `i / 64`. No words while nothing is selected, else as many as `size` takes, with
    /// no bit set beyond it.
    private(set) var words: [UInt64] = []
    /// What was selected when the extension or the rectangle began, in the same form.
    private var base: [UInt64] = []
    /// A rectangle was drawn since `begin(at:)`: an extension after it begins anew.
    private var hasRectangle = false
    /// Photos selected.
    public private(set) var count = 0
    /// The photo `extend(to:)` starts from. Nil before the first one, after `clear()`, and once it has left the set.
    public private(set) var anchor: Int?

    /// Nothing selected of a set of `size` photos.
    init(size: Int = 0) { self.size = size }

    public var isEmpty: Bool { count == 0 }

    public func contains(_ photo: Int) -> Bool {
        photo >= 0 && photo / 64 < words.count && words[photo / 64] >> UInt64(photo % 64) & 1 == 1
    }

    /// `body` for each photo selected, in the set's order.
    public func forEach(_ body: (Int) -> Void) {
        for (w, word) in words.enumerated() {
            var left = word
            while left != 0 {
                body(w * 64 + left.trailingZeroBitCount)
                left &= left - 1
            }
        }
    }

    /// The same photos, as if they had been selected in one go: without an anchor, and what begins next is on top of them all.
    var bare: PhotoSelection {
        var selection = PhotoSelection(size: size)
        (selection.words, selection.count) = (words, count)
        return selection
    }

    /// The same photos of the same set are selected.
    func hasSame(as other: PhotoSelection) -> Bool { count == other.count && words == other.words }

    /// How many of its photos are not selected in `other`, of the same set.
    func count(without other: PhotoSelection) -> Int {
        if isEmpty || other.isEmpty { return count }
        var count = 0
        for w in words.indices { count += (words[w] & ~other.words[w]).nonzeroBitCount }
        return count
    }

    // MARK: Selecting (positions the set does not have are ignored)

    /// Add `photo`, or take it out; what follows starts from it.
    public mutating func toggle(_ photo: Int) {
        guard photo >= 0, photo < size else { return }
        if words.isEmpty { words = blank }
        mark(photo..<photo + 1, flipping: true)
        settle()
        begin(at: photo)
    }

    /// An extension or a rectangle begins, on top of what is selected now. `photo` becomes the anchor; a rectangle from the
    /// ground (nil, or a position the set does not have) leaves the anchor as it is. Selects nothing itself.
    public mutating func begin(at photo: Int?) {
        if let photo, photo >= 0, photo < size { anchor = photo }
        base = words
        hasRectangle = false
    }

    /// Everything from the anchor to `photo`, on top of what was selected when the extensions from there began: what the one
    /// before this added and this one does not reach, goes. A rectangle drawn since stays as it is. Without an anchor,
    /// `photo` becomes it.
    public mutating func extend(to photo: Int) {
        guard photo >= 0, photo < size else { return }
        if anchor == nil || hasRectangle { begin(at: anchor ?? photo) }
        let from = anchor ?? photo
        put([min(from, photo)..<max(from, photo) + 1], flipping: false)
    }

    /// The rectangle that began last (`begin(at:)`) holds `ranges` now (`TileLayout.ranges(in:)`: none twice), on top of
    /// what was selected then: its photos are added, or with `toggling` those of them that were selected are taken out and
    /// the others added.
    public mutating func take(_ ranges: [Range<Int>], toggling: Bool) {
        hasRectangle = true
        put(ranges, flipping: toggling)
    }

    /// Every photo of the set.
    public mutating func selectAll() {
        words = blank
        mark(0..<size, flipping: false)
        settle()
        base = words
    }

    /// Nothing, and no anchor.
    public mutating func clear() { self = PhotoSelection(size: size) }

    /// The photos of the set that are not selected, in place of those that are.
    public mutating func invert() {
        if words.isEmpty { words = blank }
        mark(0..<size, flipping: true)
        settle()
        base = words
    }

    // MARK: The set changed (`ImagePipeline`): one test while there is nothing to move

    /// The set has `count` photos now, and the one at `i` is at `to(i)`, or not in it any more (nil). Asked once for each photo.
    mutating func moved(count: Int, _ to: (Int) -> Int?) {
        size = count
        guard !isIdle else { return }
        let none = [UInt64](repeating: 0, count: max(words.count, base.count))
        let selected = words.isEmpty ? none : words, begun = base.isEmpty ? none : base
        words = blank
        base = blank
        var from = anchor
        for w in none.indices {
            var left = selected[w] | begun[w]
            while left != 0 {
                let bit = left & (0 &- left), old = w * 64 + bit.trailingZeroBitCount, new = to(old)
                left ^= bit
                if old == from { (anchor, from) = (new, nil) }
                guard let photo = new else { continue }
                if selected[w] & bit != 0 { words[photo / 64] |= Self.bit(photo) }
                if begun[w] & bit != 0 { base[photo / 64] |= Self.bit(photo) }
            }
        }
        if let from { anchor = to(from) }
        settle()
    }

    /// Photos of the set that were selected before are again.
    mutating func insert(_ photos: [Int]) {
        guard !photos.isEmpty else { return }
        if words.isEmpty { words = blank }
        for photo in photos { words[photo / 64] |= Self.bit(photo) }
        settle()
    }

    /// The photo at `photo` left the set: those after it moved down one place.
    mutating func removed(at photo: Int) {
        size -= 1
        guard !isIdle else { return }
        Self.cut(photo, from: &words, leaving: size)
        Self.cut(photo, from: &base, leaving: size)
        if let from = anchor, from >= photo { anchor = from == photo ? nil : from - 1 }
        settle()
    }

    /// `count` photos joined the end of the set.
    mutating func appended(_ count: Int) {
        size += count
        guard !isIdle else { return }
        let more = repeatElement(UInt64(0), count: Self.length(size) - max(words.count, base.count))
        if !words.isEmpty { words += more }
        if !base.isEmpty { base += more }
    }

    /// Another photo is at `photo` now: it is not selected, nor by a rectangle that takes back what it added.
    mutating func replaced(at photo: Int) {
        guard !isIdle else { return }
        if !words.isEmpty { words[photo / 64] &= ~Self.bit(photo) }
        if !base.isEmpty { base[photo / 64] &= ~Self.bit(photo) }
        if anchor == photo { anchor = nil }
        settle()
    }

    // MARK: Bits

    /// Nothing is selected or begun: a change of the set has nothing to move. Internal for tests.
    var isIdle: Bool { words.isEmpty && base.isEmpty && anchor == nil }

    /// Words for the bits of `size` photos.
    private static func length(_ size: Int) -> Int { (size + 63) / 64 }
    private static func bit(_ photo: Int) -> UInt64 { 1 << UInt64(photo % 64) }
    private var blank: [UInt64] { [UInt64](repeating: 0, count: Self.length(size)) }

    /// What was selected as the extension or the rectangle began, with the bits of `ranges` set, or flipped.
    private mutating func put(_ ranges: [Range<Int>], flipping: Bool) {
        words = base.isEmpty ? blank : base
        for range in ranges { mark(range, flipping: flipping) }
        settle()
    }

    /// Set the bits of `range`, or flip them, as far as the set goes.
    private mutating func mark(_ range: Range<Int>, flipping: Bool) {
        let range = range.clamped(to: 0..<size)
        guard !range.isEmpty else { return }
        let first = range.lowerBound / 64, last = (range.upperBound - 1) / 64
        for w in first...last {
            var mask = UInt64.max
            if w == first { mask <<= UInt64(range.lowerBound % 64) }
            if w == last { mask &= .max >> UInt64(63 - (range.upperBound - 1) % 64) }
            if flipping { words[w] ^= mask } else { words[w] |= mask }
        }
    }

    /// Take bit `i` out of `bits`, which leaves `size` of them: the later ones move down one place.
    private static func cut(_ i: Int, from bits: inout [UInt64], leaving size: Int) {
        guard !bits.isEmpty else { return }
        let first = i / 64, below = bit(i) - 1
        bits[first] = bits[first] & below | bits[first] >> 1 & ~below
        for w in first + 1..<bits.count {
            bits[w - 1] |= bits[w] << 63
            bits[w] >>= 1
        }
        bits.removeLast(bits.count - length(size))
    }

    /// The bits changed: count them, and hold no words without any.
    private mutating func settle() {
        count = words.reduce(0) { $0 + $1.nonzeroBitCount }
        if count == 0 { words = [] }
        if !base.contains(where: { $0 != 0 }) { base = [] }
    }
}
