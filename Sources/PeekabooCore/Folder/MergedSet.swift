import Foundation

// Folders merged into one timeline (#205, `[general] merge_folders` with a capture-time order): the images of a tree, or
// of several folders and files opened together, in one order by capture time instead of folder after folder. The items
// stay the set's: a rescan takes the images apart by item (`apart`), replaces the listed folders' and merges them again
// (`timeline`), off the main thread and without listing the others. What the main thread asks of a merged set is below;
// `range(of:in:)` and what is built on it are for images that lie item after item.
extension BrowseSet {
    /// This set, its images merged into one timeline or lying item after item. O(1).
    public func merged(_ on: Bool) -> BrowseSet {
        var set = self
        set.isMerged = on
        return set
    }

    /// `files`, in any order, item after item, each item's in their order there. One lookup per file: off the main thread.
    public func apart(_ files: [ImageFile]) -> [ImageFile] { byItem(files).flatMap { $0 } }

    /// `files`, in any order, as one timeline in `order` (by capture time), and whether they come from more than one item:
    /// photos of the same moment go in the order of their folders, then in Finder order; those without a capture time
    /// follow the others, folder after folder. One lookup of each file's folder and of its time, and one sort: off the
    /// main thread.
    func timeline(_ files: [ImageFile], order: FileOrder = FolderScanner.order) -> (files: [ImageFile], spansItems: Bool) {
        let items = byItem(files)
        return (order.arrange(items.flatMap { $0.count > 1 ? NaturalSort.sort($0, by: \.name) : $0 }), items.count > 1)
    }

    /// `files` by item, in item order, the items without any left out.
    private func byItem(_ files: [ImageFile]) -> [[ImageFile]] {
        var byItem: [Int: [ImageFile]] = [:]
        for file in files { byItem[item(of: file.url) ?? items.count, default: []].append(file) }
        return byItem.sorted { $0.key < $1.key }.map(\.value)
    }

    /// `a` comes before `b` in a merged set in `order`, as `timeline` sorts them.
    func precedes(_ a: ImageFile, _ b: ImageFile, order: FileOrder, captures: CaptureTimes?) -> Bool {
        let times = (captures?.time(of: a), captures?.time(of: b))
        switch times {
        case (nil, .some): return false
        case (.some, nil): return true
        case let (x?, y?) where x != y: return (x < y) != order.isDescending
        default: break
        }
        let i = item(of: a.url) ?? items.count, j = item(of: b.url) ?? items.count
        let before = i == j ? NaturalSort.precedes(a.name, b.name) : i < j
        // A descending order is the ascending one reversed, photos of the same moment too; not those without a time.
        return times.0 != nil && order.isDescending ? !before : before
    }

    /// The image nearest to `files[index]`, after it (`forward`) or before it, that is in another folder: what the next
    /// and previous folder are in a merged set (`nav.next_folder`, `nav.prev_folder`). Nil when there is none that way.
    /// A walk to it that compares the folder part of each file's URL as stored: 0.1 ms past 5,000 photos of one folder.
    /// `among`: the nearest of these photos of the set.
    public func otherFolder(from index: Int, forward: Bool, in files: [ImageFile], among photos: PhotoSubset? = nil) -> Int? {
        guard files.indices.contains(index), let k = item(of: files[index].url) else { return nil }
        let folder = self.folder(of: k)
        let prefix = Self.folderPart(files[index].url.absoluteString)
        var i = index + (forward ? 1 : -1)
        while files.indices.contains(i) {
            // The same spelling is the same folder; another one may be too (a file opened on its own through a link).
            if photos?.contains(i) != false, Self.folderPart(files[i].url.absoluteString) != prefix, let other = item(of: files[i].url),
               self.folder(of: other) != folder { return i }
            i += forward ? 1 : -1
        }
        return nil
    }

    /// `files` holds an image of tree item `k` or of one of its subfolders. Two binary searches, or in a merged set a walk
    /// that compares the start of each file's URL.
    public func holdsImages(under k: Int, in files: [ImageFile]) -> Bool {
        guard isMerged else { return !subtreeRange(of: k, in: files).isEmpty }
        let prefix = URL(fileURLWithPath: items[k].url.path, isDirectory: true).absoluteString
        return files.contains { $0.url.absoluteString.hasPrefix(prefix) }
    }

    /// `url` up to its last slash.
    private static func folderPart(_ url: String) -> Substring {
        guard let slash = url.utf8.lastIndex(of: UInt8(ascii: "/")) else { return url[...] }
        return url[...slash]
    }
}
