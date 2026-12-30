import Foundation

/// Some photos of the browsing set, in its order, that the steps go through and no others (`ImagePipeline.subset`): those
/// selected in the thumbnail grid, while they are compared (#115). A bit per position of the set (`PhotoSelection`), and how
/// many photos come before each 64 positions: a photo's place among them is one sum, the photo at a place a binary search,
/// among 50,000 as among six. Made anew when the set changes, never at a step.
///
/// A photo is the file of its name, whatever version of it is there: these photos are to be looked at, and a look shows the
/// file as it is. (What is done to many at once is another matter: `ImagePipeline.selection`.) Where its name is nobody's, or
/// another photo's, it is the same version of the file under another one: renamed in Finder or by another app.
public struct PhotoSubset: Sendable {
    private var photos: PhotoSelection
    /// How many of the photos come before each word of their bits.
    private var before: [Int32] = []
    /// Those that the set does not have now: it may again (an undo, a filter that goes). `hasName`: no other photo of the set
    /// has taken its name, and a new file of that name is this one, saved anew.
    private var away: [(photo: ImageFile, hasName: Bool)] = []

    init(_ photos: PhotoSelection) {
        self.photos = photos.bare
        settle()
    }

    /// How many of them the set has.
    public var count: Int { photos.count }

    public func contains(_ photo: Int) -> Bool { photos.contains(photo) }

    /// Which one of them, from 0, photo `i` is; of another photo, the first one after it (`count`: there is none).
    public func place(of i: Int) -> Int {
        guard !before.isEmpty, i > 0 else { return 0 }
        guard i / 64 < before.count else { return count }
        let below = photos.words[i / 64] & (1 << UInt64(i % 64) - 1)
        return Int(before[i / 64]) + below.nonzeroBitCount
    }

    /// The position in the set of the one at `place`; nil past an end.
    public func photo(at place: Int) -> Int? {
        guard place >= 0, place < count else { return nil }
        // The last word that no more than `place` photos come before.
        var low = 0, high = before.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if Int(before[mid]) <= place { low = mid } else { high = mid - 1 }
        }
        var word = photos.words[low]
        for _ in 0..<place - Int(before[low]) { word &= word - 1 }
        return low * 64 + word.trailingZeroBitCount
    }

    /// Photo `i` of the set, or the first one after it that is of them.
    func first(from i: Int) -> Int? { photo(at: place(of: i)) }

    /// Photo `i` of the set, or the last one before it that is of them.
    func last(upTo i: Int) -> Int? { photo(at: place(of: i + 1) - 1) }

    /// How many steps it is from photo `i` to photo `j`. One that is not of them is past them all, the farther in the set the
    /// farther: no step goes there.
    func steps(from i: Int, to j: Int) -> Int {
        contains(j) || i == j ? place(of: j) - place(of: i) : j - i + (j < i ? -count : count)
    }

    // MARK: The set changed

    /// The set `old` was replaced by `files`, among which those that the app `renamed` have other names. `find`: where the file
    /// of a photo's name is now; `position`: where the photo was in `old`, nil for one that had left before.
    mutating func moved(from old: [ImageFile], to files: [ImageFile], renamed: [URL: URL],
                        _ find: (ImageFile, _ position: Int?) -> Int?) {
        lazy var known = Set(old.map(\.fileID))
        /// Whether the file of its name is `photo`: the same one, or saved anew. One that the set had before was another photo,
        /// which took the name since.
        func isStill(_ photo: ImageFile, _ hasName: Bool, at place: Int) -> Bool {
            let id = files[place].fileID
            return id == photo.fileID && id != 0 || hasName && (id == 0 || !known.contains(id))
        }
        var gone: [(photo: ImageFile, hasName: Bool)] = []
        photos.moved(count: files.count) { i in
            let place = find(old[i], i)
            if let place, isStill(old[i], true, at: place) { return place }
            gone.append((old[i], place == nil))
            return nil
        }
        var back: [Int] = []
        for (photo, hasName) in away {
            if let place = find(photo, nil) {
                if isStill(photo, hasName, at: place) { back.append(place) } else { gone.append((photo, false)) }
            } else {
                gone.append((hasName ? photo.following(renamed) : photo, hasName))
            }
        }
        // Under other names: one pass over the set, with a lookup for one photo in 64 while a single one is gone.
        var sought: [UInt64: Int] = [:], bits: UInt64 = 0
        for k in gone.indices where gone[k].photo.fileID != 0 {
            sought[gone[k].photo.fileID] = k
            bits |= 1 << (gone[k].photo.fileID % 64)
        }
        if bits != 0 {
            var found: Set<Int> = []
            for i in files.indices where bits >> (files[i].fileID % 64) & 1 == 1 {
                guard let k = sought[files[i].fileID], let now = FileStamp(files[i]), now == FileStamp(gone[k].photo)
                else { continue }
                back.append(i)
                found.insert(k)
            }
            if !found.isEmpty { gone = gone.indices.filter { !found.contains($0) }.map { gone[$0] } }
        }
        away = gone
        photos.insert(back)
        settle()
    }

    /// The set is in another order: photo `i` is at `to(i)`.
    mutating func permuted(_ to: (Int) -> Int) {
        photos.moved(count: photos.size, to)
        settle()
    }

    mutating func removed(_ file: ImageFile, at i: Int) {
        if contains(i) { away.append((file, true)) }
        photos.removed(at: i)
        settle()
    }

    mutating func appended(_ count: Int) {
        photos.appended(count)
        settle()
    }

    private mutating func settle() {
        var sum: Int32 = 0
        before = photos.words.map { word in
            defer { sum += Int32(word.nonzeroBitCount) }
            return sum
        }
    }
}
