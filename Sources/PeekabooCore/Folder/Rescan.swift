import Foundation

/// A rescan's new listing, compared with the browsing set the viewer had when the listing began, on the thread that
/// listed it (#148). Comparing walks every file (0.6 ms for 10,000 here): on the main thread, with what it built and
/// freed there, it cost every change of the folder 7 ms for 5,000 files and 13 ms for 10,000 (release build, M4 Pro),
/// and the app's own moves, trashes and undos come back as folder events too. The main thread takes the result in
/// O(1): nothing when the set already lists these files in these versions, else the new set and where the photo on
/// screen is in it.
public struct Rescan: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// The browsing set lists the same files in the same versions, in the same order: nothing to do.
        case unchanged
        /// The new browsing set, and the place in it of the photo that was on screen when the listing began
        /// (`place(of:in:)`).
        case changed(files: [ImageFile], shown: Int?)
    }

    /// The new set, with the unlisted file (one the listing leaves out, which the set keeps while it is on screen) at
    /// its place, as the browsing set has it: the pipeline stamps it with the size and date it read once it decodes it,
    /// and comparing it with the placeholder's instead would make every rescan a new set.
    public let outcome: Outcome
    /// The new set without the unlisted file, for when the user has moved on from it: nil when there is none, or when
    /// the listing has it.
    public let withoutUnlisted: Outcome?
    /// The unlisted file as the listing of its own folder has it now (`named`): a file of the set like the others. Nil when it
    /// does not have it, or when there is none.
    public let unlistedNow: ImageFile?
    public var listsUnlisted: Bool { unlistedNow != nil }
    /// A set of several (`init(set:)`): the folders whose files were replaced, and those that could be listed, by item
    /// in item order. Empty for one folder.
    public let replaced: [Int]
    public let readable: [Int]
    /// A tree whose folders changed (#120, `init(tree:)`): its set now, which the viewer takes with the outcome (the
    /// items it lists by have moved); so is a set whose own files were renamed (#125), and one whose images were merged into
    /// one timeline (#205), or are no longer. Nil otherwise.
    public let set: BrowseSet?
    /// The comparison ran on the main thread, which it must not (#148): the viewer counts it, and tests check.
    public let comparedOnMainThread: Bool

    /// One folder's new `listing` (in `FolderScanner.scan`'s order) against `browsing`, the set as it was when the
    /// listing began. `unlisted`: the file of the set the listing may leave out (a hidden one, a type the scan skips),
    /// sorted in (`FolderScanner.order`) while it stays; `shown`: the photo on screen then. `always`: a new set even
    /// when nothing changed (a folder that may be read now; the app renamed files, #125, and two photos of one size and date
    /// may have each other's names).
    public init(folder listing: [ImageFile], browsing: [ImageFile], unlisted: ImageFile?, shown: ImageFile?,
                always: Bool = false) {
        comparedOnMainThread = Thread.isMainThread
        replaced = []
        readable = []
        set = nil
        func compared(_ files: [ImageFile]) -> Outcome {
            guard always || !Self.sameVersions(files, browsing) else { return .unchanged }
            return .changed(files: files, shown: Self.place(of: shown, in: files))
        }
        unlistedNow = unlisted.flatMap { Self.named($0, in: listing) }.map { listing[$0] }
        guard let unlisted, unlistedNow == nil else {
            outcome = compared(listing)
            withoutUnlisted = nil
            return
        }
        outcome = compared(FolderScanner.order.sort(listing + [browsing.first { $0 == unlisted } ?? unlisted]))
        withoutUnlisted = compared(listing)
    }

    /// New listings of some folders of `set` (by item) against `browsing`, the set's files as they were when the
    /// listing began (item after item): each replaces its folder's files where they changed (`BrowseSet.sameFiles`),
    /// the other folders keep theirs. A new set when any folder was replaced or one that was refused lists now. The
    /// unlisted file is a file of its folder only once that folder's listing has it: until then it stays among its
    /// folder's files (a listing of that folder is compared with it there), whichever folders this batch lists.
    /// `renamed`: files `set` opened on their own were renamed since the viewer's set (`BrowseSet.following`), and
    /// `browsing` names them as `set` does: a new set, whatever the listings say. `always`: as for one folder. `merges`: the
    /// new set is one timeline (#205), sorted anew by the capture times known now; the images of a set merged before are
    /// taken apart by item first.
    public init(set listed: [(item: Int, result: Result<[ImageFile], Error>)], browsing: [ImageFile], in set: BrowseSet,
                unlisted: ImageFile?, shown: ImageFile?, renamed: Bool = false, always: Bool = false, merges: Bool = false) {
        comparedOnMainThread = Thread.isMainThread
        let own = unlisted.flatMap { set.item(of: $0.url) }
        let wasMerged = set.isMerged
        var set = set.merged(false)
        var files = wasMerged ? set.apart(browsing) : browsing
        var replaced: [Int] = []
        var readable: [Int] = []
        var unlistedNow: ImageFile?
        for (k, result) in listed.reversed() {
            guard case .success(var listing) = result else { continue }  // still not readable: as it was
            readable.insert(k, at: 0)
            let range = set.range(of: k, in: files)
            if k == own, let unlisted {
                if let i = Self.named(unlisted, in: listing) {
                    unlistedNow = listing[i]
                } else if let i = set.insertionIndex(for: unlisted, in: listing) {
                    listing.insert(files[range].first { $0 == unlisted } ?? unlisted, at: i)
                }
            }
            guard !BrowseSet.sameFiles(files[range], listing) else { continue }
            files.replaceSubrange(range, with: listing)
            replaced.insert(k, at: 0)
        }
        self.replaced = replaced
        self.readable = readable
        self.unlistedNow = unlistedNow
        var changed = !replaced.isEmpty
        if merges {
            let timeline = set.timeline(files)
            files = timeline.files
            set = set.merged(true)
            let spans = set.tree == nil ? set.spansFolders : timeline.spansItems
            self.set = renamed || !wasMerged || spans != set.spansFolders ? set.spanning(spans) : nil
        } else {
            self.set = renamed || wasMerged ? set : nil
        }
        if merges || wasMerged { changed = !BrowseSet.sameFiles(browsing[...], files) }
        changed = changed || renamed || always || readable.contains(where: set.refused.contains)
        outcome = changed ? .changed(files: files, shown: Self.place(of: shown, in: files)) : .unchanged
        // Taking it out is a new set even when nothing else changed, as for one folder.
        guard unlistedNow == nil, let unlisted, let i = set.index(of: unlisted.url, in: files) else {
            withoutUnlisted = nil
            return
        }
        var without = files
        without.remove(at: i)
        withoutUnlisted = .changed(files: without, shown: Self.place(of: shown, in: without))
    }

    /// The photos of folders that cannot be listed after the app renamed files (`renames`, #125, old URL to new), and those
    /// opened as files: `files` by the names they have now, with their companions. One whose place another of them has now,
    /// without having been renamed itself, is gone (another app deleted it), and so is such a companion: listed by the same
    /// name, it would take the other one along to the Trash. In another letter case too, where the volume ignores it: that
    /// is all it is asked, once per such file. A new name whose file `files` do not have by the old one is that file's: they
    /// were listed since, while its batch ran. Linear in the files: off the main thread.
    public static func kept(_ files: [ImageFile], _ renames: [URL: URL]) -> [ImageFile] {
        let given = Dictionary(grouping: files.flatMap { [$0.url] + $0.companionURLs }.compactMap { renames[$0] }) {
            FileOperations.folded($0.lastPathComponent)
        }
        func isGone(_ url: URL, _ name: String) -> Bool {
            guard let new = given[FileOperations.folded(name)], renames[url] == nil else { return false }
            let folder = url.deletingLastPathComponent().path
            return new.contains {
                $0.deletingLastPathComponent().path == folder
                    && ($0.lastPathComponent == name || pathconf(folder, _PC_CASE_SENSITIVE) != 1)
            }
        }
        return files.compactMap { file in
            guard !isGone(file.url, file.name) else { return nil }
            guard !file.companions.isEmpty else { return file.following(renames) }
            let there = zip(file.companionURLs, file.companions).filter { !isGone($0, $1) }.map(\.1)
            return file.with(companions: there).following(renames)
        }
    }

    /// The result holds a new set: the main thread takes one over, and frees the rest off the main thread.
    public var holdsFiles: Bool {
        if case .changed = outcome { return true }
        if case .changed? = withoutUnlisted { return true }
        return set != nil
    }

    /// The folders, by path, with photos of the new set that were written less than `seconds` before `now`: the app that brings
    /// one may not be through with it. Linear in the files: off the main thread.
    public func folders(writtenWithin seconds: Double, now: Double) -> Set<String> {
        guard case .changed(let files, _) = outcome else { return [] }
        let written = files.lazy.filter { FileStamp($0)?.written(within: seconds, now: now) == true }
        return Set(written.map { $0.url.deletingLastPathComponent().path })
    }

    /// `a` and `b` list the same files (paths) in the same versions (`FileStamp`: also a file saved anew with the size and
    /// date it had is another one), with the same companions (#107: a RAW or a sidecar that came or went), in the same
    /// order: the test of a folder's listing.
    public static func sameVersions(_ a: [ImageFile], _ b: [ImageFile]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            FileStamp(x) == FileStamp(y) && (x.url == y.url || x.url.path == y.url.path) && x.companions == y.companions
        }
    }

    /// Where `file` is in `files` by its name: under its URL, else in the pair it is the RAW of (#107), when it was opened, or
    /// listed until now, on its own, or in another letter case, as it was opened (#217).
    static func named(_ file: ImageFile, in files: [ImageFile]) -> Int? {
        if let i = files.firstIndex(of: file) { return i }
        let folder = file.url.deletingLastPathComponent().path
        return files.firstIndex { $0.goes(by: file.name) && $0.url.deletingLastPathComponent().path == folder }
    }

    /// Where `file` is in `files`: by its name (`named`), else under a new one (renamed in Finder or by another app: the same
    /// file ID and size). Nil when it is gone, or nil.
    public static func place(of file: ImageFile?, in files: [ImageFile]) -> Int? {
        guard let file else { return nil }
        if let i = named(file, in: files) { return i }
        guard file.fileID != 0 else { return nil }
        return files.firstIndex { $0.fileID == file.fileID && $0.byteSize == file.byteSize }
    }
}
