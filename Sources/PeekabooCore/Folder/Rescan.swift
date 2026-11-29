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
    /// its place.
    public let outcome: Outcome
    /// The new set without the unlisted file, for when the user has moved on from it: nil when there is none, or when
    /// the listing has it.
    public let withoutUnlisted: Outcome?
    /// The listing has the unlisted file now: it is a file of the set like the others.
    public let listsUnlisted: Bool
    /// A set of several (`init(set:)`): the folders whose files were replaced, and those that could be listed, by item
    /// in item order. Empty for one folder.
    public let replaced: [Int]
    public let readable: [Int]
    /// The comparison ran on the main thread, which it must not (#148): the viewer counts it, and tests check.
    public let comparedOnMainThread: Bool

    /// One folder's new `listing` (Finder order) against `browsing`, the set as it was when the listing began.
    /// `unlisted`: the file of the set the listing may leave out (a hidden one, a type the scan skips), sorted in by
    /// name while it stays; `shown`: the photo on screen then. `always`: a new set even when nothing changed (a folder
    /// that may be read now).
    public init(folder listing: [ImageFile], browsing: [ImageFile], unlisted: ImageFile?, shown: ImageFile?,
                always: Bool = false) {
        comparedOnMainThread = Thread.isMainThread
        replaced = []
        readable = []
        func compared(_ files: [ImageFile]) -> Outcome {
            guard always || !Self.sameVersions(files, browsing) else { return .unchanged }
            return .changed(files: files, shown: Self.place(of: shown, in: files))
        }
        guard let unlisted, !listing.contains(unlisted) else {
            listsUnlisted = unlisted != nil
            outcome = compared(listing)
            withoutUnlisted = nil
            return
        }
        listsUnlisted = false
        outcome = compared(NaturalSort.sort(listing + [unlisted], by: \.name))
        withoutUnlisted = compared(listing)
    }

    /// New listings of some folders of `set` (by item) against `browsing`, the set's files as they were when the
    /// listing began (item after item): each replaces its folder's files where they changed (`BrowseSet.sameFiles`),
    /// the other folders keep theirs. A new set when any folder was replaced or one that was refused lists now; the
    /// unlisted file goes back among its folder's files.
    public init(set listed: [(item: Int, result: Result<[ImageFile], Error>)], browsing: [ImageFile], in set: BrowseSet,
                unlisted: ImageFile?, shown: ImageFile?) {
        comparedOnMainThread = Thread.isMainThread
        var files = browsing
        var replaced: [Int] = []
        var readable: [Int] = []
        for (k, result) in listed.reversed() {
            guard case .success(let listing) = result else { continue }  // still not readable: as it was
            readable.insert(k, at: 0)
            let range = set.range(of: k, in: files)
            guard !BrowseSet.sameFiles(files[range], listing) else { continue }
            files.replaceSubrange(range, with: listing)
            replaced.insert(k, at: 0)
        }
        self.replaced = replaced
        self.readable = readable
        let changed = !replaced.isEmpty || readable.contains(where: set.refused.contains)
        func compared(_ files: [ImageFile]) -> Outcome {
            changed ? .changed(files: files, shown: Self.place(of: shown, in: files)) : .unchanged
        }
        guard changed, let unlisted, !files.contains(unlisted) else {
            listsUnlisted = changed && unlisted != nil
            outcome = compared(files)
            withoutUnlisted = nil
            return
        }
        listsUnlisted = false
        var kept = files
        if let i = set.insertionIndex(for: unlisted, in: files) {
            kept.insert(unlisted, at: i)  // among its folder's files: the rest of the set keeps its order
        } else {
            kept = NaturalSort.sort(files + [unlisted], by: \.name)
        }
        outcome = compared(kept)
        withoutUnlisted = compared(files)
    }

    /// The result holds a new set: the main thread takes one over, and frees the rest off the main thread.
    public var holdsFiles: Bool {
        if case .changed = outcome { return true }
        if case .changed? = withoutUnlisted { return true }
        return false
    }

    /// `a` and `b` list the same files (paths) in the same versions (size and modification time), in the same order:
    /// the test of a folder's listing (a file ID alone changing does not count).
    public static func sameVersions(_ a: [ImageFile], _ b: [ImageFile]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.byteSize == y.byteSize && x.modified == y.modified && (x.url == y.url || x.url.path == y.url.path)
        }
    }

    /// Where `file` is in `files`: under its URL, else under a new name (renamed in Finder or by another app: the same
    /// file ID and size). Nil when it is gone, or nil.
    public static func place(of file: ImageFile?, in files: [ImageFile]) -> Int? {
        guard let file else { return nil }
        if let i = files.firstIndex(of: file) { return i }
        guard file.fileID != 0 else { return nil }
        return files.firstIndex { $0.fileID == file.fileID && $0.byteSize == file.byteSize }
    }
}
