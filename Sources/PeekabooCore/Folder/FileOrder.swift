import Foundation

/// `[general] sort` (#118): the order a folder's images are browsed in, by name (Finder order), modification date, size
/// or capture time (#119), ascending or descending. A folder is listed in Finder order first (RAW+JPEG pairs and sidecars
/// are found in it, `FolderScanner.images`), then arranged: equal dates or sizes keep Finder order, and a descending order
/// is the ascending one reversed. The listing already holds every date and size (`getattrlistbulk`): no file is read for
/// it. The capture times come from the metadata sweep (`CaptureTimes`, `FolderScanner.captures`): until it has read the
/// whole set a capture-time order is name order, and photos without a capture time follow the others, in name order,
/// either way. The set of several folders and a tree keep their folders where they are and arrange each folder's images,
/// unless a capture-time order merges them (`BrowseSet.isMerged`, #205).
public enum FileOrder: String, Sendable, CaseIterable {
    case name
    case nameDescending = "name-desc"
    case modified
    case modifiedDescending = "modified-desc"
    case size
    case sizeDescending = "size-desc"
    case captured
    case capturedDescending = "captured-desc"

    public var isDescending: Bool {
        self == .nameDescending || self == .modifiedDescending || self == .sizeDescending || self == .capturedDescending
    }

    /// By capture time (#119): the order follows the metadata sweep and the cameras' clock offsets.
    public var isByCapture: Bool { self == .captured || self == .capturedDescending }

    /// `files`, in Finder order, in this order: as they are for `.name`, reversed for `.nameDescending`, else one sort of
    /// their dates, sizes or capture times (ties by their Finder order). Off the main thread but at launch, with the
    /// listing; a capture-time order reads `FolderScanner.captures` here only.
    public func arrange(_ files: [ImageFile]) -> [ImageFile] {
        switch self {
        case .name: return files
        case .nameDescending: return files.reversed()
        case .modified, .modifiedDescending: return Self.arranged(files, isDescending) { $0.modified }
        case .size, .sizeDescending: return Self.arranged(files, isDescending) { Double($0.byteSize) }
        case .captured, .capturedDescending: return arrange(files, captures: FolderScanner.captures)
        }
    }

    /// `files` in Finder order by `captures` (#119): the photos with a known capture time in its order (ties in Finder
    /// order, the reverse for `.capturedDescending`), then the others in Finder order. Without `captures`, as they are.
    func arrange(_ files: [ImageFile], captures: CaptureTimes?) -> [ImageFile] {
        guard let captures else { return files }
        var pairs: [(key: Double, index: Int)] = []
        pairs.reserveCapacity(files.count)
        var rest: [Int] = []
        for i in files.indices {
            if let time = captures.time(of: files[i]) { pairs.append((time, i)) } else { rest.append(i) }
        }
        guard !pairs.isEmpty else { return files }
        pairs.sort { $0.key < $1.key || ($0.key == $1.key && $0.index < $1.index) }
        if isDescending { pairs.reverse() }
        var arranged = pairs.map { files[$0.index] }
        arranged.reserveCapacity(files.count)
        for i in rest { arranged.append(files[i]) }
        return arranged
    }

    /// `files` in any order, in this order (Finder order first, then `arrange`).
    public func sort(_ files: [ImageFile]) -> [ImageFile] { arrange(NaturalSort.sort(files, by: \.name)) }

    /// `a` comes before `b` in this order: where a file goes back among a listing in it (a binary search).
    public func precedes(_ a: ImageFile, _ b: ImageFile) -> Bool {
        switch self {
        case .name: return NaturalSort.precedes(a.name, b.name)
        case .nameDescending: return NaturalSort.precedes(b.name, a.name)
        case .modified: return a.modified < b.modified || (a.modified == b.modified && NaturalSort.precedes(a.name, b.name))
        case .modifiedDescending: return FileOrder.modified.precedes(b, a)
        case .size: return a.byteSize < b.byteSize || (a.byteSize == b.byteSize && NaturalSort.precedes(a.name, b.name))
        case .sizeDescending: return FileOrder.size.precedes(b, a)
        case .captured, .capturedDescending: return precedes(a, b, captures: FolderScanner.captures)
        }
    }

    /// `precedes` of a capture-time order by `captures`: photos with a capture time first, in its order, then the others
    /// by name.
    func precedes(_ a: ImageFile, _ b: ImageFile, captures: CaptureTimes?) -> Bool {
        switch (captures?.time(of: a), captures?.time(of: b)) {
        case let (x?, y?):
            if x != y { return (x < y) != isDescending }
            return isDescending ? NaturalSort.precedes(b.name, a.name) : NaturalSort.precedes(a.name, b.name)
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return NaturalSort.precedes(a.name, b.name)
        }
    }

    /// `files` by `key`, ties in their order; reversed when `descending`. One sort of (key, index) pairs: the key beside
    /// its index, not looked up through it, sorts 50,000 files in 3.1 ms instead of 4.4 (shuffled dates, M4 Pro).
    private static func arranged(_ files: [ImageFile], _ descending: Bool, key: (ImageFile) -> Double) -> [ImageFile] {
        var pairs: [(key: Double, index: Int)] = []
        pairs.reserveCapacity(files.count)
        for i in files.indices { pairs.append((key(files[i]), i)) }
        pairs.sort { $0.key < $1.key || ($0.key == $1.key && $0.index < $1.index) }
        if descending { pairs.reverse() }
        return pairs.map { files[$0.index] }
    }
}

/// What a capture-time order (`FileOrder.captured`, #119) sorts by: the capture times the metadata sweep read for the
/// browsing set (`CaptureIndex`), each corrected by its camera's clock offset (`view.sync_clock`, in memory only). The
/// moment a photo was taken is the UTC one when every photo of the index with a capture time gives its offset from UTC
/// (`OffsetTimeOriginal`), else every photo's clock time: a camera that writes no offset and one that does, both set to
/// the local time, line up out of the box, and so do cameras in different time zones that all write it. A value, made
/// on the main thread once the sweep has read the whole set and handed to the listings' threads.
public struct CaptureTimes: Sendable {
    public private(set) var index: CaptureIndex
    /// Seconds added to each camera's capture times, by `CaptureMetadata.camera` ("" for photos that name no camera), in
    /// the basis the times compare in (`usesUTC`).
    public let offsets: [String: Double]
    /// Every photo with a capture time gives its offset from UTC: they compare by the UTC moment.
    public let usesUTC: Bool

    /// One walk of the index (5,000 photos: ~0.1 ms). `offsets` line the cameras' clock times up, `utcOffsets` their UTC
    /// moments (the same `offsets` when not given): an offset between two cameras in different time zones differs by
    /// their zones' difference in the two, and which one applies is known only here, as one photo without
    /// `OffsetTimeOriginal` added to the folder turns the whole index to clock times.
    public init(index: CaptureIndex, offsets: [String: Double] = [:], utcOffsets: [String: Double]? = nil) {
        self.index = index
        func givesUTC(_ metadata: CaptureMetadata) -> Bool { metadata.time.map { $0.offsetMinutes != nil } ?? true }
        let usesUTC = index.entries.values.allSatisfy { givesUTC($0.metadata) } && index.outdated.values.allSatisfy(givesUTC)
        self.usesUTC = usesUTC
        self.offsets = usesUTC ? utcOffsets ?? offsets : offsets
    }

    /// These times for files renamed since (#125; `old`: new URL to old), which keep their place. O(1), as
    /// `CaptureIndex.follow`.
    public func following(_ old: [URL: URL]) -> CaptureTimes {
        var times = self
        times.index.follow(old)
        return times
    }

    /// When `file` was taken, corrected by its camera's offset; nil when the index does not know it (not read) or it has no
    /// capture time. One written since keeps its time until it is read again. One hash of its URL.
    public func time(of file: ImageFile) -> Double? { index.lastMetadata(of: file).flatMap(time(of:)) }

    /// When a photo of `metadata` was taken, as `time(of:)` counts it.
    public func time(of metadata: CaptureMetadata) -> Double? {
        guard let time = metadata.time else { return nil }
        return (usesUTC ? time.utc ?? time.local : time.local) + (offsets[metadata.camera ?? ""] ?? 0)
    }
}
