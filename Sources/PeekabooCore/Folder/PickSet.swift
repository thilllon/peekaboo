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
    /// The JPEGs that got the tags of their RAWs (`FileOperations.copyTags`): what else was read of them meanwhile may be from
    /// before.
    public var given: Set<URL>
    /// The RAWs that give their tags to no JPEG from now on (`FileOperations.readPicks`).
    public var settled: Set<URL>

    public init(marks: PickSet, listing: [ImageFile], read: Int, given: Set<URL> = [], settled: Set<URL> = []) {
        self.marks = marks
        self.listing = listing
        self.read = read
        self.given = given
        self.settled = settled
    }

    /// The picked files of the listing.
    public var picks: Set<URL> { marks.urls }
}

/// What the cull counter and the filter (#98) know of a file from its Finder tags: the flags Pick and Reject, the rating
/// (1–5 stars; 0: none) and the colours of its tags; with `[rating] xmp` (#108) also the rating the file itself carries.
public struct CullMarks: Equatable, Hashable, Sendable {
    public var pick: Bool
    public var reject: Bool
    /// Stored before the rating, so that the marks take 16 bytes.
    public var labels: ColorLabels
    /// `fileRating` is the XMP sidecar's (a camera RAW's `<stem>.xmp`, `XMPSidecar`), which the camera's rating does not
    /// replace: Lightroom and Capture One read a sidecar before the RAW.
    public var fromSidecar: Bool
    /// The rating the file itself carries (`[rating] xmp`, #108), 0–5: its XMP sidecar's, else the one the camera or an
    /// editor stored in it (`CaptureMetadata.rating`, read by the metadata sweep). 0 without the setting.
    public var fileRating: Int8
    /// The Finder tag's rating.
    public var rating: Int

    public init(pick: Bool = false, reject: Bool = false, rating: Int = 0, labels: ColorLabels = [], fileRating: Int8 = 0,
                fromSidecar: Bool = false) {
        self.pick = pick
        self.reject = reject
        self.labels = labels
        self.fromSidecar = fromSidecar
        self.fileRating = fileRating
        self.rating = rating
    }

    /// The stars the counter and the filter go by, and the HUD shows: the Finder tag's rating, else the file's own.
    public var stars: Int { rating > 0 ? rating : Int(fileRating) }

    /// No flag, no rating and no colour, and nothing the file carries.
    public var isEmpty: Bool { !pick && !reject && rating == 0 && labels.isEmpty && fileRating == 0 && !fromSidecar }

    /// These marks of the Finder tags once `edit` is in the file's XMP sidecar: its rating is the file's own.
    public func sidecarSays(_ edit: XMPSidecar.Edit) -> CullMarks {
        guard case .some(let rating?) = edit.rating else { return self }
        return sidecarRating(rating)
    }

    /// These marks with the rating a camera RAW's sidecar holds (0–5) as the file's own.
    public func sidecarRating(_ rating: Int) -> CullMarks {
        var marks = self
        marks.fileRating = Int8(clamping: max(0, min(rating, 5)))
        marks.fromSidecar = true
        return marks
    }

    /// These marks of the Finder tags, with what `known` says the file itself carries (a tag written or read again
    /// leaves the file's own rating as it was), unless they say it themselves (a sidecar just written).
    public func keepingFileRating(of known: CullMarks) -> CullMarks {
        guard fileRating == 0, !fromSidecar else { return self }
        var marks = self
        marks.fileRating = known.fileRating
        marks.fromSidecar = known.fromSidecar
        return marks
    }
}

/// The photos of the browsing set flagged Pick (the Finder tag "Pick" that `meta.flag:pick` writes), for the
/// picks-only view, the pick counter and copying every pick; what the cull counter counts besides (#99): the photos
/// flagged Reject and the rated ones; and every file's marks, colours included, for the filter (#98). No database: the
/// tags live on the files. The viewer reads them off the main thread once per listing (`FileOperations.readPicks`) and
/// applies every change it makes or reads at once; every count is kept as files change, so reading one is O(1).
///
/// A folder-wide read can predate a change made while it ran (the user picks a photo meanwhile): `beginRead()` starts
/// noting changes, and `finishRead(_:)` applies the read except to the files changed since, which keep their newer
/// state. Main thread only (a value the viewer owns).
public struct PickSet: Equatable, Sendable {
    /// The picked files (the picks-only view filters by it).
    public private(set) var urls: Set<URL> = []
    /// The marks of every file that has any, by name (`ImageFile.name`, its URL's last component), with its URL: a walk
    /// of the folder hashes each file's name, a fifth of what hashing its URL costs, and compares a URL only for a marked
    /// name. A file whose name a marked file of another folder has already (several folders open together) keeps its
    /// marks in `sharing`, by URL.
    private var marked: [String: Marked] = [:]
    private var sharing: [URL: CullMarks] = [:]
    /// The files flagged Reject.
    public private(set) var rejectCount = 0
    /// How many files have each rating: `rated[n]` for n stars (`rated[0]` is unused).
    private var rated = [Int](repeating: 0, count: 6)
    /// Files set since the folder-wide read in flight began, with their names and marks; nil when no read is in flight.
    private var changedDuringRead: [URL: Change]?

    private struct Marked: Equatable, Sendable {
        let url: URL
        var marks: CullMarks
    }

    private struct Change: Equatable, Sendable {
        let name: String
        /// Nil: the file left the set.
        let marks: CullMarks?
    }

    public init() {}

    /// The marks a folder-wide read found, each file once and none of them empty: the collections are sized once, and no
    /// file is looked up first (3,750 marked files of 5,000: 0.45 ms, against 2.1 ms one `set` at a time, on the read's
    /// utility queue).
    init(read entries: [(file: ImageFile, marks: CullMarks)]) {
        marked.reserveCapacity(entries.count)
        urls.reserveCapacity(entries.reduce(0) { $1.marks.pick ? $0 + 1 : $0 })
        for (file, marks) in entries {
            if let first = marked.updateValue(Marked(url: file.url, marks: marks), forKey: file.name) {
                marked[file.name] = first  // the first file of that name keeps it; later ones are found by URL
                sharing[file.url] = marks
            }
            if marks.pick { urls.insert(file.url) }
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

    /// What is known of one file: a hash of its name.
    public func marks(of file: ImageFile) -> CullMarks { marks(file.url, file.name) }

    /// What is known of the file at `url` (its name is taken from the URL, which `marks(of: ImageFile)` saves).
    public func marks(of url: URL) -> CullMarks { marks(url, url.lastPathComponent) }

    private func marks(_ url: URL, _ name: String) -> CullMarks {
        if let entry = marked[name], entry.url == url { return entry.marks }
        return sharing.isEmpty ? CullMarks() : sharing[url] ?? CullMarks()
    }

    /// Whether `filter` keeps `file`: one lookup.
    public func matches(_ file: ImageFile, _ filter: BrowseFilter) -> Bool { filter.matches(marks(of: file)) }

    /// The counts with `marks` added (`sign` 1) or taken away (-1).
    private mutating func tally(_ marks: CullMarks, _ sign: Int) {
        if marks.reject { rejectCount += sign }
        let stars = marks.stars
        if (1...5).contains(stars) { rated[stars] += sign }
    }

    /// A folder-wide read starts (a later one replaces a read still in flight, whose result is then dropped).
    public mutating func beginRead() { changedDuringRead = [:] }

    /// The result of the read begun last, which replaces the marks: files set since it began keep their state, but for
    /// the rating the file carries (#108), which the read found when the change did not say it (a tag read for a
    /// neighbour while the folder's read ran).
    public mutating func finishRead(_ read: PicksRead) {
        let changed = changedDuringRead ?? [:]
        self = read.marks
        for (url, change) in changed where !(read.given.contains(url) && change.marks?.isEmpty == true) {
            apply(url, change.name, change.marks?.keepingFileRating(of: marks(url, change.name)) ?? CullMarks())
        }
        changedDuringRead = nil
    }

    /// The ratings the files carry that `known` has from the metadata sweep (`[rating] xmp`, #108: the camera's or an
    /// editor's in the file, which a tag read never finds) for the files these marks know no such rating of, nor a
    /// sidecar's: a read that replaces the marks keeps them. O(the files `known` marks); off the main thread.
    public mutating func takeFileRatings(from known: PickSet) {
        func take(_ url: URL, _ name: String, _ theirs: CullMarks) {
            guard theirs.fileRating > 0, !theirs.fromSidecar else { return }
            var marks = self.marks(url, name)
            guard marks.fileRating == 0, !marks.fromSidecar else { return }
            marks.fileRating = theirs.fileRating
            apply(url, name, marks)
        }
        for (name, entry) in known.marked { take(entry.url, name, entry.marks) }
        for (url, marks) in known.sharing { take(url, url.lastPathComponent, marks) }
    }

    /// A file renamed (#125), from `fromName` at `from` to `toName` at `to`: its marks go with it. Two lookups by name.
    public mutating func rename(from: URL, fromName: String, to: URL, toName: String) {
        let marks = self.marks(from, fromName)
        guard !marks.isEmpty else { return }
        _ = set(from, fromName, CullMarks())
        _ = set(to, toName, marks)
    }

    /// A file left the set: its marks go with it, all of them. A read in flight that has met it brings none back, the rating
    /// in the file included (#266).
    public mutating func remove(_ file: ImageFile) {
        changedDuringRead?[file.url] = Change(name: file.name, marks: nil)
        apply(file.url, file.name, CullMarks())
    }

    /// One file's marks, as just written, read, or cleared. Returns the marks it had before.
    @discardableResult
    public mutating func set(_ file: ImageFile, marks: CullMarks) -> CullMarks { set(file.url, file.name, marks) }

    /// `set(_:marks:)` of the file at `url` (its name is taken from the URL).
    @discardableResult
    public mutating func set(_ url: URL, marks: CullMarks) -> CullMarks { set(url, url.lastPathComponent, marks) }

    private mutating func set(_ url: URL, _ name: String, _ marks: CullMarks) -> CullMarks {
        changedDuringRead?[url] = Change(name: name, marks: marks)
        return apply(url, name, marks)
    }

    @discardableResult
    private mutating func apply(_ url: URL, _ name: String, _ marks: CullMarks) -> CullMarks {
        let before = self.marks(url, name)
        guard marks != before else { return before }
        if marks.pick != before.pick {
            if marks.pick { urls.insert(url) } else { urls.remove(url) }
        }
        tally(before, -1)
        tally(marks, 1)
        let entry = marks.isEmpty ? nil : Marked(url: url, marks: marks)
        if let holder = marked[name] {
            if holder.url == url { marked[name] = entry } else { sharing[url] = entry?.marks }
        } else if !sharing.isEmpty, sharing[url] != nil {
            sharing[url] = entry?.marks
        } else if let entry {
            marked[name] = entry
        }
        return before
    }

    /// What `subset(of:by:keeping:index:)` keeps: the files, in their order, and where the photo kept on screen is in
    /// them (nil: not kept).
    public struct Subset: Equatable, Sendable {
        public var files: [ImageFile]
        public var kept: Int?
    }

    /// The files of `files` in `filter` (the picks by default), in their order, plus `keeping` (the photo on screen: one
    /// whose marks no longer match stays until the user moves on).
    public func filter(_ files: [ImageFile], by filter: BrowseFilter = .picks, keeping: ImageFile? = nil) -> [ImageFile] {
        subset(of: files, by: filter, keeping: keeping).files
    }

    /// `filter(files, by:, keeping:)`, and where `keeping` is in it. Without `index`, a walk of `files` that hashes each
    /// one's name. With `index` (the position in `files` of a URL, by its name: the pipeline's lookup), it costs the
    /// marked files, not the folder: the picks are looked up (0.03 ms for 100 picks of 5,000 files), and so are the
    /// marked files another filter keeps, or, for a filter that keeps unmarked files (unflagged, unrated, hiding the
    /// rejects), the marked ones it leaves out, and the others are copied in order without a lookup. It walks when more
    /// than half the folder is marked, and when `index` does not find one of the files.
    public func subset(of files: [ImageFile], by filter: BrowseFilter = .picks, keeping: ImageFile?,
                       index: ((URL, String) -> Int?)? = nil) -> Subset {
        guard let index else { return walk(files, filter, keeping) }
        var positions: [Int] = []
        func add(_ url: URL, _ name: String) -> Bool {
            guard let i = index(url, name), files.indices.contains(i), files[i].url == url else { return false }
            positions.append(i)
            return true
        }
        // Where the photo kept on screen is in `files`.
        var at: Int?
        if let keeping {
            guard let i = index(keeping.url, keeping.name), files.indices.contains(i), files[i].url == keeping.url else {
                return walk(files, filter, keeping)
            }
            at = i
        }
        // Whether the filter keeps an unmarked file: then `positions` are the marked files it leaves out (but the photo
        // on screen), else the marked files it keeps.
        let keeps = filter.matches(CullMarks())
        if filter == .picks {
            positions.reserveCapacity(urls.count + 1)
            for url in urls {
                guard add(url, url.lastPathComponent) else { return walk(files, filter, keeping) }
            }
        } else {
            // A lookup costs about twice a step of the walk: past half the folder marked, the walk is cheaper.
            guard (marked.count + sharing.count) * 2 <= files.count else { return walk(files, filter, keeping) }
            for (name, entry) in marked where filter.matches(entry.marks) != keeps {
                if keeps, name == keeping?.name, entry.url == keeping?.url { continue }
                guard add(entry.url, name) else { return walk(files, filter, keeping) }
            }
            for (url, marks) in sharing where filter.matches(marks) != keeps {
                if keeps, url == keeping?.url { continue }
                guard add(url, url.lastPathComponent) else { return walk(files, filter, keeping) }
            }
        }
        guard keeps else {
            if let at, let keeping, !matches(keeping, filter) { positions.append(at) }
            positions.sort()
            return Subset(files: positions.map { files[$0] }, kept: at.map { lowerBound(positions, $0) })
        }
        // Every file but the marked ones the filter leaves out (`positions`, in order).
        positions.sort()
        var set: [ImageFile] = []
        set.reserveCapacity(files.count - positions.count)
        var start = 0
        for i in positions {
            set += files[start..<i]
            start = i + 1
        }
        set += files[start...]
        return Subset(files: set, kept: at.map { $0 - lowerBound(positions, $0) })
    }

    /// The walk: each file's marks found by its name; `keeping` by its name, then its URL.
    private func walk(_ files: [ImageFile], _ filter: BrowseFilter, _ keeping: ImageFile?) -> Subset {
        var set: [ImageFile] = []
        var kept: Int?
        let keepingName = keeping?.name
        for file in files {
            if let keepingName, kept == nil, file.name == keepingName, file.url == keeping?.url {
                kept = set.count
                set.append(file)
            } else if filter.matches(marks(file.url, file.name)) {
                set.append(file)
            }
        }
        return Subset(files: set, kept: kept)
    }

    /// The first index of the sorted `values` whose value is `value` or more.
    private func lowerBound(_ values: [Int], _ value: Int) -> Int {
        var low = 0, high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Put the entries of `view` (a subsequence of `all`, such as the filtered set the pipeline browses) back into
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
                if FileStamp(all[i]) != FileStamp(entry) { all[i] = entry }
                positions.append(i)
            }
            i += 1
        }
        return positions
    }
}
