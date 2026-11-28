import Foundation

/// What a folder-wide read of the picks found (`FileOperations.readPicks`).
public struct PicksRead: Sendable, Equatable {
    /// The picks of the listing, and its rejects and ratings for the cull counter, counted off the main thread.
    public var marks: PickSet
    /// The listing read, with its files' sizes, dates and inodes as they were: the next read of the folder compares
    /// with it to read only what changed.
    public var listing: [ImageFile]
    /// How many files the read looked at (the others were known from an earlier read).
    public var read: Int

    public init(marks: PickSet, listing: [ImageFile], read: Int) {
        self.marks = marks
        self.listing = listing
        self.read = read
    }

    /// The picked files of the listing.
    public var picks: Set<URL> { marks.urls }
}

/// What the cull counter knows of a file from its Finder tags: the flags Pick and Reject and the rating (1–5 stars;
/// 0: none).
public struct CullMarks: Equatable, Hashable, Sendable {
    public var pick: Bool
    public var reject: Bool
    public var rating: Int

    public init(pick: Bool = false, reject: Bool = false, rating: Int = 0) {
        self.pick = pick
        self.reject = reject
        self.rating = rating
    }

    /// No flag and no rating.
    public var isEmpty: Bool { !pick && !reject && rating == 0 }
}

/// The photos of the browsing set flagged Pick (the Finder tag "Pick" that `meta.flag:pick` writes), for the
/// picks-only view, the pick counter and copying every pick; and what the cull counter counts besides (#99): the
/// photos flagged Reject and the rated ones. No database: the tags live on the files. The viewer reads them off the
/// main thread once per listing (`FileOperations.readPicks`) and applies every change it makes or reads at once; every
/// count is kept as files change, so reading one is O(1).
///
/// A folder-wide read can predate a change made while it ran (the user picks a photo meanwhile): `beginRead()` starts
/// noting changes, and `finishRead(_:)` applies the read except to the files changed since, which keep their newer
/// state. Main thread only (a value the viewer owns).
public struct PickSet: Equatable, Sendable {
    /// The picked files (the picks-only view filters by it).
    public private(set) var urls: Set<URL> = []
    /// The marks of every file that has any: one lookup tells a file's marks.
    private var marked: [URL: CullMarks] = [:]
    /// The files flagged Reject.
    public private(set) var rejectCount = 0
    /// How many files have each rating: `rated[n]` for n stars (`rated[0]` is unused).
    private var rated = [Int](repeating: 0, count: 6)
    /// Files set since the folder-wide read in flight began, with their marks; nil when no read is in flight.
    private var changedDuringRead: [URL: CullMarks]?

    public init() {}

    /// The marks a folder-wide read found, each file once and none of them empty: the collections are sized once, and no
    /// file is looked up first (3,750 marked files of 5,000: 0.45 ms, against 2.1 ms one `set` at a time, on the read's
    /// utility queue).
    init(read entries: [(url: URL, marks: CullMarks)]) {
        marked.reserveCapacity(entries.count)
        urls.reserveCapacity(entries.reduce(0) { $1.marks.pick ? $0 + 1 : $0 })
        for (url, marks) in entries {
            marked[url] = marks
            if marks.pick { urls.insert(url) }
            tally(marks, 1)
        }
    }

    public var count: Int { urls.count }
    public var isEmpty: Bool { urls.isEmpty }
    public func contains(_ file: ImageFile) -> Bool { urls.contains(file.url) }
    /// A folder-wide read is in flight: not every pick is known yet.
    public var isReading: Bool { changedDuringRead != nil }

    /// The files rated `stars` or more (0 for fewer than one star).
    public func ratedCount(atLeast stars: Int) -> Int {
        guard stars >= 1, stars <= 5 else { return 0 }
        return rated[stars...].reduce(0, +)
    }

    /// What is known of one file.
    public func marks(of url: URL) -> CullMarks { marked[url] ?? CullMarks() }

    /// The counts with `marks` added (`sign` 1) or taken away (-1).
    private mutating func tally(_ marks: CullMarks, _ sign: Int) {
        if marks.reject { rejectCount += sign }
        if (1...5).contains(marks.rating) { rated[marks.rating] += sign }
    }

    /// A folder-wide read starts (a later one replaces a read still in flight, whose result is then dropped).
    public mutating func beginRead() { changedDuringRead = [:] }

    /// The result of the read begun last, which replaces the marks: files set since it began keep their state.
    public mutating func finishRead(_ read: PicksRead) {
        let changed = changedDuringRead ?? [:]
        self = read.marks
        for (url, marks) in changed { apply(url, marks) }
        changedDuringRead = nil
    }

    /// One file's marks, as just written, read, or cleared (the file left the set). Returns the marks it had before.
    @discardableResult
    public mutating func set(_ url: URL, marks: CullMarks) -> CullMarks {
        changedDuringRead?[url] = marks
        return apply(url, marks)
    }

    @discardableResult
    private mutating func apply(_ url: URL, _ marks: CullMarks) -> CullMarks {
        let before = self.marks(of: url)
        guard marks != before else { return before }
        if marks.pick != before.pick {
            if marks.pick { urls.insert(url) } else { urls.remove(url) }
        }
        tally(before, -1)
        tally(marks, 1)
        marked[url] = marks.isEmpty ? nil : marks
        return before
    }

    /// The picks among `files`, in their order, plus `keeping` (an un-picked photo on screen: it stays in the picks-only
    /// view until the user moves on). Hashes every file's URL: 0.75 ms for 5,000 files, 18 ms for 50,000.
    public func filter(_ files: [ImageFile], keeping: ImageFile? = nil) -> [ImageFile] {
        guard let keeping else { return files.filter { urls.contains($0.url) } }
        return files.filter { urls.contains($0.url) || $0 == keeping }
    }

    /// `filter(files, keeping:)` found through `index` (the position of a URL in `files`, e.g. the pipeline's lookup by
    /// name): it costs the picks, not the folder (0.03 ms for 100 picks of 5,000 files, 0.55 ms for 1,000 of 50,000).
    /// Falls back to `filter` when `index` does not find every pick.
    public func view(of files: [ImageFile], keeping: ImageFile?, index: (URL) -> Int?) -> [ImageFile] {
        var positions: [Int] = []
        positions.reserveCapacity(urls.count + 1)
        func add(_ url: URL) -> Bool {
            guard let i = index(url), files.indices.contains(i), files[i].url == url else { return false }
            positions.append(i)
            return true
        }
        for url in urls {
            guard add(url) else { return filter(files, keeping: keeping) }
        }
        if let keeping, !urls.contains(keeping.url), !add(keeping.url) { return filter(files, keeping: keeping) }
        positions.sort()
        return positions.map { files[$0] }
    }

    /// Put the entries of `view` (a subsequence of `all`, such as the picks-only view the pipeline browses) back into
    /// `all`, in place: the pipeline restamps a file that changed on disk, and handing it the older stamp again would make
    /// it decode the file again. Returns where each entry of `view` is in `all`. One walk, comparing names before URLs.
    @discardableResult
    public static func merge(_ view: [ImageFile], into all: inout [ImageFile]) -> [Int] {
        var positions: [Int] = []
        positions.reserveCapacity(view.count)
        var i = 0
        while i < all.count, positions.count < view.count {
            let entry = view[positions.count]
            if all[i].name == entry.name, all[i] == entry {
                if all[i].byteSize != entry.byteSize || all[i].modified != entry.modified { all[i] = entry }
                positions.append(i)
            }
            i += 1
        }
        return positions
    }
}
