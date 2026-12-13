import Foundation

/// `[general] sort` (#118): the order a folder's images are browsed in, by name (Finder order), modification date or
/// size, ascending or descending. A folder is listed in Finder order first (RAW+JPEG pairs and sidecars are found in it,
/// `FolderScanner.images`), then arranged: equal dates or sizes keep Finder order, and a descending order is the
/// ascending one reversed. The listing already holds every date and size (`getattrlistbulk`): no file is read for it.
/// The set of several folders and a tree keep their folders where they are and arrange each folder's images.
public enum FileOrder: String, Sendable, CaseIterable {
    case name
    case nameDescending = "name-desc"
    case modified
    case modifiedDescending = "modified-desc"
    case size
    case sizeDescending = "size-desc"

    public var isDescending: Bool { self == .nameDescending || self == .modifiedDescending || self == .sizeDescending }

    /// `files`, in Finder order, in this order: as they are for `.name`, reversed for `.nameDescending`, else one sort of
    /// their dates or sizes (ties by their Finder order). Off the main thread but at launch, with the listing.
    public func arrange(_ files: [ImageFile]) -> [ImageFile] {
        switch self {
        case .name: return files
        case .nameDescending: return files.reversed()
        case .modified, .modifiedDescending: return Self.arranged(files, by: files.map(\.modified), isDescending)
        case .size, .sizeDescending: return Self.arranged(files, by: files.map { Double($0.byteSize) }, isDescending)
        }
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
        }
    }

    /// `files` by `keys` (one per file), ties in their order; reversed when `descending`. One sort of indices.
    private static func arranged(_ files: [ImageFile], by keys: [Double], _ descending: Bool) -> [ImageFile] {
        var order = Array(files.indices)
        keys.withUnsafeBufferPointer { k in
            order.sort { k[$0] < k[$1] || (k[$0] == k[$1] && $0 < $1) }
        }
        if descending { order.reverse() }
        return order.map { files[$0] }
    }
}
