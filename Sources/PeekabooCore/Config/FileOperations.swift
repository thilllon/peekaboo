import Foundation

/// The file-system half of the file actions, free of AppKit so it can be tested on temp dirs:
/// trash / move / copy / Finder tags with a session-long undo stack, destination resolution
/// (slots, `~`, paths relative to the image's folder, "name 2.ext" on collisions) and `exec:`
/// templates. The app's `FileActions` adds the pasteboard, Finder and other-app parts.
///
/// Safety rules: an existing item is never replaced (a taken name becomes "name 2.ext", decided
/// atomically by an exclusive rename); a symbolic link is moved, copied or trashed as the link, never
/// its target; undo and redo refuse to touch a file that was replaced or edited since the action (a renamed one
/// may be edited: a name put back loses nothing); and failure messages name files, not their full paths.
///
/// Not thread-safe: use it from one thread (the main thread in the app). Every operation is a
/// rename, a copy or one `setxattr`, so it returns quickly on the same volume; what copies across
/// volumes runs elsewhere through `transfer` + `record`, and `takeSlowUndo`/`takeSlowRedo` + `perform` +
/// `finish`. So do the operations on many files (`trashAll`, `moveAll`, `copyAll`), which are one change on the
/// stack: one undo puts every file back, off the owning thread too.
public final class FileOperations {
    /// One undoable change.
    public enum Change: Equatable, Sendable {
        case trashed(original: URL, trashed: URL)
        case moved(from: URL, to: URL)
        case copied(from: URL, to: URL)
        case tagged(URL, before: Tags, after: Tags)
        /// Renamed in its folder (#125): never over another item, so undo and redo refuse a name taken meanwhile. A photo
        /// and its companions go together or not at all, either way.
        case renamed(from: URL, to: URL)
        /// Many files trashed, moved or copied by one action (every reject, every pick), in order: one undo puts them all
        /// back and one redo does it again, each file with the checks of its own change.
        case batch([Change])

        public var isBatch: Bool {
            if case .batch = self { return true }
            return false
        }
    }

    /// Finder tag names plus the colour label number (0 none, 1 gray, 2 green, 3 purple, 4 blue,
    /// 5 yellow, 6 red, 7 orange).
    public struct Tags: Equatable, Sendable {
        public var names: [String]
        public var label: Int
        /// Finder colour (label number) of the tags that have one, e.g. `["Red": 6]`.
        public var colors: [String: Int]
        public init(names: [String] = [], label: Int = 0, colors: [String: Int] = [:]) {
            self.names = names
            self.label = label
            self.colors = colors
        }
    }

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let message: String
        /// Trying again cannot succeed (the file is gone, or was replaced or edited): undo and redo drop the change.
        let permanent: Bool
        public init(_ message: String) { self.init(message, permanent: false) }
        init(_ message: String, permanent: Bool) {
            self.message = message
            self.permanent = permanent
        }
        public var description: String { message }
    }

    /// Changes that can be undone, oldest first.
    public var undoStack: [Change] { undoEntries.map(\.change) }
    /// Undone changes that can be redone, oldest first.
    public var redoStack: [Change] { redoEntries.map(\.change) }
    /// Undoing a copy moves the copy to the Trash, as Finder does; false deletes it (tests).
    public var trashesUndoneCopies = true
    /// How undo puts a copy in the Trash (tests stand in a volume without one).
    var trashCopy: (URL) throws -> Void = { url in
        if FileOperations.trashFolder != nil {
            _ = try FileOperations.performTrash(url)
        } else {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }
    /// Tests: runs right after a move across volumes copied `source`, before the original is checked and
    /// removed (stands in for another app saving the file meanwhile).
    nonisolated(unsafe) static var afterCopyingForMove: ((_ source: URL) -> Void)?
    /// Tests: every move, undo and redo included, copies and then deletes, as across volumes.
    nonisolated(unsafe) static var movesByCopying = false
    /// Tests: trashing moves the item into this folder instead of the Trash (under a free name, as the Trash keeps it),
    /// so that no test fills the user's Trash.
    nonisolated(unsafe) static var trashFolder: URL?
    /// Tests: runs right after a file went into `trashFolder` (only then), on the trashing thread (stands in for a slow
    /// Trash, so that a test can stop a batch between two files).
    nonisolated(unsafe) static var afterTrashing: ((_ original: URL) -> Void)?
    /// Tests: runs right before each file of a rename gets its new name, after every check, on the renaming thread (stands
    /// in for another app that takes a name, or for a slow card).
    nonisolated(unsafe) static var beforeRenaming: ((_ url: URL, _ name: String) -> Void)?
    /// Tests: runs right before the tags of a file are written, and again before its label (stands in for a rename that comes
    /// in between).
    nonisolated(unsafe) static var beforeTagging: ((_ url: URL) -> Void)?
    /// Tests: false renames as on a volume without exclusive renames.
    nonisolated(unsafe) static var renamesExclusively = true

    /// How an undo puts a copy away (`trashesUndoneCopies`, `trashCopy`), taken along by an undo that runs elsewhere.
    fileprivate struct CopyRemoval: @unchecked Sendable {
        let trashes: Bool
        let trash: (URL) throws -> Void
    }

    private var copyRemoval: CopyRemoval { CopyRemoval(trashes: trashesUndoneCopies, trash: trashCopy) }

    /// A change plus the identity of the item that its undo (or redo) acts on, so that neither touches a
    /// file that was replaced or edited since. A batch holds one such entry per file.
    fileprivate struct Entry: Equatable, Sendable {
        private(set) var change: Change
        private(set) var stamp: Stamp?
        /// What its file was before the change (nil: the same, only elsewhere): a move to another volume makes it a new file
        /// there. Undone (redone), the change gives that file back as a new one again (`NewFiles`).
        let was: Stamp?
        /// A batch's changes, each with its stamp (`change` is `.batch` of theirs).
        private(set) var parts: [Entry] = []
        /// What the change did to the file's companions (#107: a pair's RAW, the `.xmp` sidecars): undone and redone with
        /// it, each with its own checks.
        var companions: [Entry] = []
        /// A rename's (#125): the other files that were around the photo where it was (`StemIndex.files(around:)`: the RAW of
        /// a JPEG browsed apart, say), name to file ID. On its way back there it meets them again; any other file is told.
        var beside: [String: UInt64] = [:]
        /// A rename's that failed halfway and could not be taken back whole (`Split`): these files kept the new name. Its
        /// undo puts them back with the rest of their photo, and there is nothing to redo then. A batch's: all of its parts'.
        var rejoins = false

        init(change: Change, stamp: Stamp?, was: Stamp? = nil) {
            self.change = change
            self.stamp = stamp
            self.was = was
        }

        init(batch parts: [Entry]) {
            change = .batch(parts.map(\.change))
            stamp = nil
            was = nil
            self.parts = parts
            rejoins = !parts.isEmpty && parts.allSatisfy(\.rejoins)
        }

        var isBatch: Bool { change.isBatch }
        var isRename: Bool { renamed(back: false) != nil }

        /// A rename's file: the URL it leaves and the one it gets (`back`: undone).
        func renamed(back: Bool) -> (from: URL, to: URL)? {
            guard case .renamed(let from, let to) = change else { return nil }
            return back ? (to, from) : (from, to)
        }

        /// A renamed photo's files as `renamed(back:)`, the photo first.
        func files(back: Bool) -> [(from: URL, to: URL)] { ([self] + companions).compactMap { $0.renamed(back: back) } }

        /// What a rename (#125) did to the files of this entry, old URL to new, companions included (`back`: its undo).
        func addRenames(back: Bool, to renames: inout [URL: URL]) {
            for done in files(back: back) { renames[done.from] = done.to }
            for part in parts { part.addRenames(back: back, to: &renames) }
        }

        /// This entry for files renamed since it was made (old URL to new): a mark set, or a copy made, while a batch
        /// renamed them.
        func following(_ renames: [URL: URL]) -> Entry {
            guard !isBatch else { return Entry(batch: parts.map { $0.following(renames) }) }
            var entry = self
            switch change {
            case .tagged(let url, let before, let after):
                entry.change = .tagged(renames[url] ?? url, before: before, after: after)
            case .copied(let from, let to): entry.change = .copied(from: renames[from] ?? from, to: to)
            case .trashed, .moved, .renamed, .batch: break
            }
            entry.companions = companions.map { $0.following(renames) }
            return entry
        }

        /// It goes by what its files are now, those of `files` among them: they are the files they were.
        mutating func follow(_ files: NewFiles) {
            if let stamp {
                for (name, id) in beside { if let now = files.now(id, on: stamp.device) { beside[name] = now } }
                if let now = files.now(stamp, renamed: isRename) { self.stamp = now }
            }
            for i in companions.indices { companions[i].follow(files) }
            for i in parts.indices { parts[i].follow(files) }
        }
    }

    /// Files that an undo or a redo gave back as new ones, with another ID: copied back from another volume, or copied once
    /// more. What each was, by the ID it had, and what it is now, for the other changes on the stacks that name it.
    struct NewFiles: Sendable {
        private var files: [UInt64: [(was: Stamp, now: Stamp)]] = [:]
        var isEmpty: Bool { files.isEmpty }

        mutating func add(_ was: Stamp?, _ now: Stamp?) {
            guard let was, let now, now != was else { return }
            files[was.inode, default: []].append((was, now))
        }

        /// The file of `stamp` now, when it is one of these as its change would know it (`renamed`: a rename's, #125, which
        /// may have been edited since); nil for any other, one that replaced it included. On its volume only: a photo's copy on
        /// another one has its size and date, and may have its ID. (So a card put in again since, under another number, is
        /// another one here. And two photos of one size that had one ID in turn are one, for their renames: a nearly full card
        /// gives the ID of a photo that was moved away to the next one that comes back. An undo is refused then, for good.)
        func now(_ stamp: Stamp, renamed: Bool) -> Stamp? {
            files[stamp.inode]?.first {
                renamed ? stamp.isSameItem(as: $0.was) && stamp.isSameFile(as: $0.was) : stamp == $0.was
            }?.now
        }

        func now(_ id: UInt64, on device: Int64) -> UInt64? { files[id]?.first { $0.was.device == device }?.now.inode }
    }

    private var undoEntries: [Entry] = []
    private var redoEntries: [Entry] = []
    /// How many changes `record(_:)` has pushed (`finish(_:with:)` tells which came while it ran).
    private var recordedCount = 0

    public init() {}

    // MARK: Operations

    /// Move to the Trash (undo moves it back). A symbolic link is trashed itself, never its target.
    @discardableResult
    public func trash(_ url: URL) throws -> Change {
        let change = try Self.performTrash(url)
        record(change)
        return change
    }

    /// Move into `folder` (created if missing); a name collision becomes "name 2.ext".
    @discardableResult
    public func move(_ url: URL, toFolder folder: URL) throws -> Change {
        let moved = try Self.transfer(url, companions: [], toFolder: folder, copy: false)
        record(moved)
        return moved.change
    }

    /// Copy into `folder` (created if missing); a name collision becomes "name 2.ext".
    @discardableResult
    public func copy(_ url: URL, toFolder folder: URL) throws -> Change {
        let change = try Self.transfer(url, toFolder: folder, copy: true)
        record(change)
        return change
    }

    /// Replace the Finder tags and colour label. `before`: those just read, which its undo writes back (nil: read here).
    @discardableResult
    public func setTags(_ tags: Tags, of url: URL, before: Tags? = nil) throws -> Change {
        let before = before ?? Self.tags(of: url)
        try Self.write(tags, to: url, label: before.label != tags.label)
        let change = Change.tagged(url, before: before, after: tags)
        record(change)
        return change
    }

    /// Undo the most recent change. Returns the change as it now sits on the redo stack, with the
    /// restored location (a "name 2.ext" if the old name was taken meanwhile); nil when there is nothing
    /// to undo. Throws when it cannot: a change whose item is gone (e.g. the Trash was emptied) or was
    /// replaced or edited since the action is dropped, so that the next undo reaches the older changes;
    /// any other failure (a read-only folder, a full disk) keeps it for another try. A batch is undone here too, file
    /// after file (`takeSlowUndo` runs it off the owning thread instead): each file follows those rules, and the batch
    /// throws only when it put none back (`SlowResult.failures` says why for each file).
    public func undo() throws -> Change? {
        if let entry = undoEntries.last, entry.isBatch || entry.isRename, let slow = takeSlowUndo() {
            return try settleNow(slow)
        }
        guard let entry = undoEntries.popLast() else { return nil }
        let removal = copyRemoval
        var files = NewFiles(), failures: [String] = []
        let result = Result { try Self.undone(entry, removal, &files, failures: &failures) }
        follow(files)
        return try settle(entry, undo: true, result)
    }

    /// Redo the most recently undone change; returns the change as redone. Throws when it cannot, dropping
    /// the change when its file is gone or was replaced or edited since it was put back (as `undo()` does).
    public func redo() throws -> Change? {
        if let entry = redoEntries.last, entry.isBatch || entry.isRename, let slow = takeSlowRedo() {
            return try settleNow(slow)
        }
        guard let entry = redoEntries.popLast() else { return nil }
        var files = NewFiles(), failures: [String] = []
        let result = Result { try Self.redone(entry, &files, failures: &failures) }
        follow(files)
        return try settle(entry, undo: false, result)
    }

    /// A batch or a rename taken off its stack, undone or redone on this thread.
    private func settleNow(_ slow: SlowChange) throws -> Change {
        let result = Self.perform(slow)
        let change = try finish(slow, with: result)
        if case .batch(let done) = change, done.isEmpty, let first = result.failures.first { throw Failure(first) }
        return change
    }

    /// The file work of undoing one change (thread-safe: no stacks): the entry of its redo, with the identity of the item
    /// the redo acts on. `files`: those it gave back as new ones. `failures`: why each of its companions that could not
    /// follow it failed (#107).
    private static func undone(_ entry: Entry, _ removal: CopyRemoval, _ files: inout NewFiles, failures: inout [String]) throws -> Entry {
        let redo: Change
        switch entry.change {
        case .trashed(let original, let trashed):
            try check(entry.stamp, at: trashed, name: original.lastPathComponent,
                      missing: "is no longer in the Trash", since: "trashed")
            let restored = try restore(trashed, to: original)
            redo = .trashed(original: restored, trashed: trashed)
        case .moved(let from, let to):
            redo = try undoMove(from: from, to: to, stamp: entry.stamp)
        case .copied(let from, let to):
            try removeCopy(to, stamp: entry.stamp, removal)
            redo = .copied(from: from, to: to)
        case .tagged(let url, let before, let after):
            try requireItem(url)
            try write(before, to: url)
            redo = .tagged(url, before: before, after: after)
        case .renamed, .batch:
            throw Failure("Cannot undo this change here")
        }
        var done = Entry(change: redo, stamp: stamp(redoing: redo), was: entry.stamp)
        files.add(entry.was ?? entry.stamp, done.stamp)
        // The companions follow the file; one that cannot (gone from the Trash, say) stays where it is, and says why.
        for companion in entry.companions {
            do { done.companions.append(try undone(companion, removal, &files, failures: &failures)) } catch { failures.append("\(error)") }
        }
        return done
    }

    /// The file work of redoing one change (thread-safe: no stacks): the entry of its undo. The rest as `undone`'s.
    private static func redone(_ entry: Entry, _ files: inout NewFiles, failures: inout [String]) throws -> Entry {
        let redone: Change
        switch entry.change {
        case .trashed(let original, _):
            try check(entry.stamp, at: original, missing: "is no longer there", since: "put back")
            redone = try performTrash(original)
        case .moved, .copied:
            redone = try redoTransfer(entry.change, stamp: entry.stamp)
        case .tagged(let url, let before, let after):
            try requireItem(url)
            try write(after, to: url)
            redone = .tagged(url, before: before, after: after)
        case .renamed, .batch:
            throw Failure("Cannot redo this change here")
        }
        var done = Entry(change: redone, stamp: stamp(undoing: redone), was: entry.stamp)
        files.add(entry.was ?? entry.stamp, done.stamp)
        for companion in entry.companions {
            do { done.companions.append(try Self.redone(companion, &files, failures: &failures)) } catch { failures.append("\(error)") }
        }
        return done
    }

    /// Push a change made elsewhere (e.g. a cross-volume move finished on a background queue) onto the
    /// undo stack. Call it right after the change: it notes the identity of the file the undo will touch.
    public func record(_ change: Change) {
        if case .batch(let changes) = change {
            // Each file's identity is noted here, one `lstat` each: `trashAll`, `moveAll` and `copyAll` note them as they
            // go, off the owning thread (`record(_: Batch)`).
            return push(Entry(batch: changes.map { Entry(change: $0, stamp: Self.stamp(undoing: $0)) }))
        }
        push(Entry(change: change, stamp: Self.stamp(undoing: change)))
    }

    /// How many changes have been recorded so far: a batch that runs elsewhere notes it as it begins, for
    /// `record(_:since:)`.
    public var recordedChanges: Int { recordedCount }

    /// Push a batch made elsewhere (`trashAll`, `moveAll`, `copyAll`) onto the undo stack as one change, so that one undo
    /// puts every file back; nothing when it changed no file. `since`: `recordedChanges` as the batch began. The changes
    /// recorded since (a photo trashed or flagged while it ran) came after it, and stay above it: the next undo reaches
    /// them first. (Nothing else changes the top of the stack meanwhile: undo and redo wait for the batch.) O(1) here:
    /// the identity of each file its undo touches was noted as the batch ran. Those above a batch that renamed its files
    /// (#125) name them as they are called now. The photos it split (`Split`) are a change of their own, undone first.
    public func record(_ batch: Batch, since: Int? = nil) {
        let entries = batch.parts.isEmpty ? [] : [batch.entry ?? Entry(batch: batch.parts)]
        push(entries + Self.rejoining(batch.stuck), renamed: batch.renames, since: since)
    }

    /// Push `entries`, whose work began as `since` changes were recorded, below those recorded meanwhile, which follow the
    /// files it renamed.
    private func push(_ entries: [Entry], renamed: [URL: URL], since: Int?) {
        let recordedSince = since.map { recordedCount - $0 } ?? 0
        follow(renamed, newest: recordedSince)
        for entry in entries { push(entry, below: recordedSince) }
    }

    /// The one change that puts the photos of `stuck` (each one's files that kept a name) together again; none for none.
    private static func rejoining(_ stuck: [Entry]) -> [Entry] { stuck.count > 1 ? [Entry(batch: stuck)] : stuck }

    /// The newest `count` changes of the undo stack follow the files renamed (old URL to new).
    private func follow(_ renames: [URL: URL], newest count: Int) {
        guard count > 0, !renames.isEmpty else { return }
        for i in max(0, undoEntries.count - count)..<undoEntries.count { undoEntries[i] = undoEntries[i].following(renames) }
    }

    /// The changes on both stacks go by what an undo or a redo made of their files. Before its own entry joins them.
    private func follow(_ files: NewFiles) {
        guard !files.isEmpty else { return }
        for i in undoEntries.indices { undoEntries[i].follow(files) }
        for i in redoEntries.indices { redoEntries[i].follow(files) }
    }

    /// Push `entry` onto the undo stack, below the `recordedSince` changes on top of it.
    private func push(_ entry: Entry, below recordedSince: Int = 0) {
        undoEntries.insert(entry, at: max(0, undoEntries.count - recordedSince))
        if !redoEntries.isEmpty {
            // The changes that can no longer be redone may hold thousands of files (a batch): freed off this thread.
            let dropped = redoEntries
            redoEntries = []
            DispatchQueue.global(qos: .utility).async { withExtendedLifetime(dropped) {} }
        }
        recordedCount += 1
    }

    /// The file work of undoing a move (thread-safe: no stacks).
    private static func undoMove(from: URL, to: URL, stamp: Stamp?) throws -> Change {
        try check(stamp, at: to, missing: "is no longer in \(to.deletingLastPathComponent().lastPathComponent)", since: "moved")
        let back = try restore(to, to: from)
        return .moved(from: back, to: to)
    }

    /// The file work of redoing a move or a copy (thread-safe: no stacks).
    private static func redoTransfer(_ change: Change, stamp: Stamp?) throws -> Change {
        switch change {
        case .moved(let from, let to):
            try check(stamp, at: from, missing: "is no longer there", since: "moved back")
            return try transfer(from, toFolder: to.deletingLastPathComponent(), copy: false)
        case .copied(let from, let to):
            return try transfer(from, toFolder: to.deletingLastPathComponent(), copy: true)
        case .trashed, .tagged, .renamed, .batch:
            throw Failure("Cannot redo this change here")
        }
    }

    /// Put the result of undoing (or redoing) `entry` where it belongs: the resulting entry on the other
    /// stack, or `entry` back on its own after a failure that may pass. A change that can never be undone
    /// (its file is gone, or was replaced or edited) is dropped instead, so that the next undo reaches the
    /// older changes rather than failing on it for the rest of the session. `recordedSince` changes were
    /// recorded while the work ran (`finish(_:with:)`): they stay above it, and an undone change can no
    /// longer be redone.
    private func settle(_ entry: Entry, undo: Bool, _ result: Result<Entry, Error>, recordedSince: Int = 0) throws -> Change {
        switch result {
        case .success(let done):
            place(done, done: true, undo: undo, recordedSince: recordedSince)
            return done.change
        case .failure(let error):
            if let failure = error as? Failure, failure.permanent { throw failure }
            place(entry, done: false, undo: undo, recordedSince: recordedSince)
            throw error
        }
    }

    /// Put an entry after its undo (`undo`) or redo: the result of the work (`done`) on the other stack, else the entry
    /// back on its own, below the `recordedSince` changes recorded while the work ran. An undo then can no longer be
    /// redone, nor a redo that failed be tried again. A photo put together again (`Entry.rejoins`) is never split by a redo.
    private func place(_ entry: Entry, done: Bool, undo: Bool, recordedSince: Int) {
        if done != undo {
            undoEntries.insert(entry, at: max(0, undoEntries.count - recordedSince))
        } else if recordedSince == 0, !entry.rejoins {
            redoEntries.append(entry)
        }
    }

    // MARK: Undo and redo off the main thread

    /// An undo or redo that copies a file across volumes (seconds for a large file on a card or a network
    /// share), or that of a batch (thousands of files), taken off its stack so that it can run off the main thread:
    /// `perform(_:)` it on any thread, then hand the result to `finish(_:with:)` on the owning one.
    public struct SlowChange: Sendable {
        fileprivate let entry: Entry
        public let isUndo: Bool
        fileprivate let recordedBefore: Int
        /// How an undone copy is put away (the stack owner's settings).
        fileprivate let removal: CopyRemoval
        /// The change as it stood on its stack.
        public var change: Change { entry.change }
        /// It changes files of a folder one after another (a photo's companions too, #107, or a rename's, #125): no
        /// listing should see it halfway.
        public var changesFolder: Bool { entry.isBatch || entry.isRename || !entry.companions.isEmpty }
    }

    /// Take the next undo off the stack if it copies the file back across volumes, or if it is a batch; nil when the
    /// next undo is quick (use `undo()`) or there is none.
    public func takeSlowUndo() -> SlowChange? {
        guard let entry = undoEntries.last else { return nil }
        switch entry.change {
        case _ where !entry.companions.isEmpty: break  // several files (#107)
        case .moved(let from, let to):
            guard Self.crossesVolumes(to, from.deletingLastPathComponent()) else { return nil }
        case .batch, .renamed: break  // a rename: with the sidecars its photo has by now
        case .trashed, .copied, .tagged: return nil
        }
        undoEntries.removeLast()
        return SlowChange(entry: entry, isUndo: true, recordedBefore: recordedCount, removal: copyRemoval)
    }

    /// Take the next redo off the stack if it copies (a move across volumes, or a copy), or if it is a batch; nil
    /// otherwise.
    public func takeSlowRedo() -> SlowChange? {
        guard let entry = redoEntries.last else { return nil }
        switch entry.change {
        case _ where !entry.companions.isEmpty: break  // several files (#107)
        case .moved(let from, let to):
            guard Self.crossesVolumes(from, to.deletingLastPathComponent()) else { return nil }
        case .copied, .batch, .renamed: break
        case .trashed, .tagged: return nil
        }
        redoEntries.removeLast()
        return SlowChange(entry: entry, isUndo: false, recordedBefore: recordedCount, removal: copyRemoval)
    }

    /// What `perform(_:)` did, for `finish(_:with:)`.
    public struct SlowResult: Sendable {
        /// The entry for the other stack, with the identity of the item that its next undo or redo acts on,
        /// read off the main thread too (a lookup on a card or a share can take milliseconds). A batch's holds the files
        /// it did.
        fileprivate let result: Result<Entry, Error>
        /// A batch's files that failed in a way that may pass (a read-only folder, a full disk): they stay on their
        /// stack, for another try.
        fileprivate var kept: [Entry] = []
        /// A batch's: why each file it did not do failed (`IMG_0042.jpg is no longer in the Trash`), in its order.
        /// Also, for one change or a batch, why each companion (#107) that could not follow its photo failed.
        public private(set) var failures: [String] = []
        /// A batch's trashed or moved files that are in their own folders as it ends, as named there: those its undo put
        /// back, and those its redo left where they were (a few may be gone). The rest of each batch is elsewhere.
        public private(set) var inPlace: [URL] = []
        /// The files it renamed (#125), companions included, old URL to new.
        public private(set) var renames: [URL: URL] = [:]
        /// The photos a rename split (`Split`): the files of each that kept the name they got.
        fileprivate var stuck: [Entry] = []
        fileprivate var files = NewFiles()
        /// A rename's: what else there is to say, as `Batch.notes`.
        public private(set) var notes: [String] = []
        fileprivate var isUndo = true

        /// Note what the renames `done`, and the files that are `stuck`, changed.
        fileprivate mutating func noteRenames(_ done: [Entry], stuck: [Entry] = [], in folders: StemIndex, listing: Bool) {
            guard !stuck.isEmpty || done.contains(where: \.isRename) else { return }
            for entry in done { entry.addRenames(back: isUndo, to: &renames) }
            for entry in stuck { entry.addRenames(back: false, to: &renames) }
            self.stuck = stuck
            notes = FileOperations.notes(on: done, back: isUndo, in: folders, listing: listing)
        }

        /// The photos it renamed (not their companions), as `Batch.photos`. Read where it ran.
        public var photos: [(from: URL, to: URL)] {
            guard case .success(let entry) = result else { return stuck.compactMap { $0.renamed(back: false) } }
            return (entry.isBatch ? entry.parts : [entry]).compactMap { $0.renamed(back: isUndo) }
                + stuck.compactMap { $0.renamed(back: false) }
        }

        /// An undo's of one change (not a batch's): the companions (#107) it put back next to the photo, by name, for the
        /// photo's entry until the folder is listed again.
        public var companionsBack: [String] {
            guard case .success(let entry) = result, !entry.isBatch, let photo = ownPlace(entry.change) else {
                return []
            }
            let folder = photo.deletingLastPathComponent().standardizedFileURL.path
            return entry.companions.compactMap { companion in
                guard let url = ownPlace(companion.change),
                      url.deletingLastPathComponent().standardizedFileURL.path == folder else { return nil }
                return url.lastPathComponent
            }
        }
    }

    /// The file work of a taken undo or redo. Thread-safe: it touches no stack. A batch's files go one after another (in
    /// reverse for an undo), each with the checks of its own change; `progress` gets the number done after each one. `stop`
    /// is asked before each file of a batch: true ends it there, and the rest stays on its stack. Each photo's renames go
    /// through `guarding`.
    public static func perform(_ slow: SlowChange, stop: () -> Bool = { false }, guarding: RenameGuard = { $0 { _, _ in } },
                               progress: (Int) -> Void = { _ in }) -> SlowResult {
        let folders = StemIndex()
        folders.makeComing = {
            var renames: [URL: URL] = [:]
            slow.entry.addRenames(back: slow.isUndo, to: &renames)
            return Dictionary(renames.map { ($0.value.path, $0.key) }, uniquingKeysWith: { first, _ in first })
        }
        var files = NewFiles()
        func work(_ entry: Entry, _ failures: inout [String]) -> Result<Entry, Error> {
            var why: [String] = []
            defer { failures += why }
            guard entry.isRename else {
                return Result {
                    slow.isUndo ? try undone(entry, slow.removal, &files, failures: &why) : try redone(entry, &files, failures: &why)
                }
            }
            var result: Result<Entry, Error> = .failure(Failure("Not renamed"))
            guarding { report in
                result = Result { try renamedAgain(entry, back: slow.isUndo, in: folders, failures: &why, report) }
            }
            return result
        }
        guard slow.entry.isBatch else {
            var failures: [String] = []
            let result = work(slow.entry, &failures)
            var done = SlowResult(result: result, failures: failures, files: files, isUndo: slow.isUndo)
            switch result {
            case .success(let entry): done.noteRenames([entry], in: folders, listing: false)
            case .failure(let error):
                done.noteRenames([], stuck: (error as? Split).map { [$0.entry] } ?? [], in: folders, listing: false)
            }
            return done
        }
        var done: [Entry] = [], kept: [Entry] = [], failures: [String] = [], inPlace: [URL] = []
        done.reserveCapacity(slow.entry.parts.count)
        var splits: [Split] = []  // told first
        let parts = slow.isUndo ? Array(slow.entry.parts.reversed()) : slow.entry.parts
        for (i, part) in parts.enumerated() {
            if stop() {
                kept += parts[i...]
                if !slow.isUndo { inPlace += parts[i...].compactMap { ownPlace($0.change) } }
                break
            }
            defer { progress(i + 1) }
            do {
                let entry = try work(part, &failures).get()
                done.append(entry)
                // Put back: the redo's change names where.
                if slow.isUndo, let url = ownPlace(entry.change) { inPlace.append(url) }
            } catch {
                if let split = error as? Split { splits.append(split) } else { failures.append("\(error)") }
                // Left where it was, for a redo.
                if !slow.isUndo, let url = ownPlace(part.change) { inPlace.append(url) }
                // Gone, or replaced or edited since: dropped, as one change would be.
                if let failure = error as? Failure, failure.permanent { continue }
                kept.append(part)
            }
        }
        if slow.isUndo {
            done.reverse()
            kept.reverse()
            failures.reverse()
            inPlace.reverse()
        }
        var result = SlowResult(result: .success(Entry(batch: done)), kept: kept, failures: splits.map(\.message) + failures,
                                inPlace: inPlace, files: files, isUndo: slow.isUndo)
        result.noteRenames(done, stuck: splits.map(\.entry), in: folders, listing: true)
        return result
    }

    /// Where the file of a trash or a move is when that change is not in effect: its own folder.
    private static func ownPlace(_ change: Change) -> URL? {
        switch change {
        case .trashed(let original, _): return original
        case .moved(let from, _), .renamed(let from, _): return from
        case .copied, .tagged, .batch: return nil
        }
    }

    /// Settle a taken undo or redo as `undo()` and `redo()` do, on the owning thread. Changes recorded while
    /// it ran stay above it on the undo stack. A batch never throws: the files it did go on the other stack as one
    /// batch (returned), those that may pass later back on their own, and `SlowResult.failures` says why each other
    /// one failed.
    @discardableResult
    public func finish(_ slow: SlowChange, with done: SlowResult) throws -> Change {
        let recordedSince = recordedCount - slow.recordedBefore
        follow(done.renames, newest: recordedSince)
        follow(done.files)
        // On top of what failed: the next undo puts the photos it split together again.
        defer {
            for entry in Self.rejoining(done.stuck) { place(entry, done: true, undo: false, recordedSince: recordedSince) }
        }
        guard slow.entry.isBatch, case .success(let entry) = done.result else {
            return try settle(slow.entry, undo: slow.isUndo, done.result, recordedSince: recordedSince)
        }
        if !entry.parts.isEmpty { place(entry, done: true, undo: slow.isUndo, recordedSince: recordedSince) }
        if !done.kept.isEmpty { place(Entry(batch: done.kept), done: false, undo: slow.isUndo, recordedSince: recordedSince) }
        return entry.change
    }

    /// Move `url` to the Trash without recording it (thread-safe).
    private static func performTrash(_ url: URL) throws -> Change {
        try requireItem(url)
        if let folder = trashFolder {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                guard case .moved(let trashed) = try place(url, as: url.lastPathComponent, in: folder, mode: .move) else {
                    throw Failure("The Trash did not return a location")
                }
                afterTrashing?(url)
                return .trashed(original: url, trashed: trashed)
            } catch let failure as PlaceFailure {
                throw Failure("Cannot move \(url.lastPathComponent) to the Trash: \(failure.reason)")
            }
        }
        var resulting: NSURL?
        do {
            // Moves the directory entry itself: a symbolic link goes to the Trash, its target stays.
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            throw Failure("Cannot move \(url.lastPathComponent) to the Trash: \(reason(error))")
        }
        guard let trashed = resulting as URL? else { throw Failure("The Trash did not return a location") }
        return .trashed(original: url, trashed: trashed)
    }

    /// Move or copy into `folder` without recording it (thread-safe; `record(_:)` it on the owning thread).
    /// Never replaces an existing item (a taken name becomes "name 2.ext"), never follows a symbolic link
    /// (a link is moved or copied as a link), and a move to another volume removes the original only
    /// once the copy is complete, putting things back as they were when it cannot.
    ///
    /// A move to another volume removes the original only if it is still the file that was copied. When
    /// another app replaced it meanwhile (saved a new version over it) or it was renamed or removed, the
    /// result is `.copied`: the copy holds the version that was copied and the original is left as it is.
    /// When it was edited in place, the copy may be torn: it is removed again, and the move fails.
    public static func transfer(_ url: URL, toFolder folder: URL, copy: Bool) throws -> Change {
        try transfer(url, toFolder: folder, mode: copy ? .copy : .move)
    }

    enum Mode {
        case move, copy
        /// A move done as copy-then-delete, as across volumes (tests force it on one volume).
        case moveByCopying
    }

    /// `name`: the name to give it there (a companion that follows its photo's new name, #107); its own by default.
    static func transfer(_ url: URL, toFolder folder: URL, mode: Mode, as newName: String? = nil) throws -> Change {
        let copy = mode == .copy
        let verb = copy ? "copy" : "move"
        let name = url.lastPathComponent
        let folder = folder.standardizedFileURL
        try requireItem(url)
        if !copy, isSameDirectory(folder, url.deletingLastPathComponent()) {
            throw Failure("\(name) is already in \(folder.lastPathComponent)")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Failure("Cannot \(verb) \(name): cannot create the folder \(folder.lastPathComponent) (\(reason(error)))")
        }
        do {
            switch try place(url, as: newName ?? name, in: folder, mode: mode) {
            case .moved(let target): return .moved(from: url, to: target)
            case .copied(let target): return .copied(from: url, to: target)
            }
        } catch let failure as PlaceFailure {
            throw Failure("Cannot \(verb) \(name): \(failure.reason)", permanent: failure.changed)
        }
    }

    // MARK: A photo and its companions

    /// What a trash, a move or a copy did to a photo and to its companions (#107: the RAW of a RAW+JPEG pair, the `.xmp`
    /// sidecars), made off the owning thread: `record(_:)` it there, as one change that one undo puts back whole.
    public struct Grouped: Sendable {
        fileprivate let entry: Entry
        /// What was done to the photo itself.
        public var change: Change { entry.change }
        /// Why each companion could not follow, e.g. `Cannot move IMG_0042.CR3 to the Trash: …`; also what else there is to
        /// say of a rename (`Batch.notes`).
        public let failures: [String]
        /// A rename (#125) that failed halfway and could not be taken back whole (`failures` says so): its change is of the
        /// files that kept the new name, and its undo puts them back with the rest of the photo.
        public var isSplit: Bool { entry.rejoins }
        /// A rename's (#125): the files renamed, companions included, old URL to new, and the companions' old names.
        public var renames: [URL: URL] {
            var renames: [URL: URL] = [:]
            entry.addRenames(back: false, to: &renames)
            return renames
        }
        public var renamedCompanions: [String] {
            entry.companions.compactMap { if case .renamed(let from, _) = $0.change { return from.lastPathComponent } else { return nil } }
        }
    }

    /// Move `url` to the Trash, then its `companions` (thread-safe, not recorded). Only ever the Trash: no companion is
    /// deleted. Throws when the photo itself cannot go, leaving the companions as they are.
    public static func trash(_ url: URL, companions: [URL]) throws -> Grouped {
        let change = try performTrash(url)
        var failures: [String] = []
        let entry = grouped(change, of: url, companions: companions, failures: &failures) { companion, _ in
            try performTrash(companion)
        }
        return Grouped(entry: entry, failures: failures)
    }

    /// Move or copy `url` into `folder`, then its `companions` (thread-safe, not recorded), each with the rules of
    /// `transfer`, under one name stem that is free there for all of them (`freeName`): a companion takes the name the
    /// photo got (`IMG_0042 2.JPG` takes `IMG_0042 2.CR3` along). Throws when the photo itself cannot go, leaving the
    /// companions as they are.
    public static func transfer(_ url: URL, companions: [URL], toFolder folder: URL, copy: Bool) throws -> Grouped {
        let mode: Mode = copy ? .copy : .move
        let name = freeName(for: url, companions: companions, in: folder, copy: copy)
        let was = Stamp(url)
        let change = try transfer(url, toFolder: folder, mode: mode, as: name)
        var failures: [String] = []
        let entry = grouped(change, of: url, was: was, companions: companions, failures: &failures) { companion, name in
            try transfer(companion, toFolder: folder, mode: mode, as: name)
        }
        return Grouped(entry: entry, failures: failures)
    }

    /// Push a photo's change with its companions' onto the undo stack, as one change. `since`: as a batch's.
    public func record(_ grouped: Grouped, since: Int? = nil) {
        push([grouped.entry], renamed: grouped.renames, since: since)
    }

    /// `change`, done to `url`, as an entry with what `work` then did to each of `companions`, under the name it follows
    /// (`url`'s new stem, when the change gave the photo another name). A companion that fails stays where it is: `failures`
    /// says why, and so of one that is gone, unless it was to go to the Trash. `work` returns nil to leave one as it is.
    /// `was`: as `Entry.was`.
    private static func grouped(_ change: Change, of url: URL, was: Stamp? = nil, companions: [URL], failures: inout [String],
                                _ work: (_ companion: URL, _ name: String) throws -> Change?) -> Entry {
        var entry = Entry(change: change, stamp: stamp(undoing: change), was: was)
        guard !companions.isEmpty else { return entry }
        let stem = Self.stem(url.lastPathComponent)
        var newStem = stem
        var isTrash = true
        switch change {
        case .moved(_, let to), .copied(_, let to):
            newStem = Self.stem(to.lastPathComponent)
            isTrash = false
        default: break
        }
        for companion in companions {
            var name = companion.lastPathComponent
            guard let was = Stamp(companion) else {
                if !isTrash { failures.append("\(name) is no longer there") }
                continue
            }
            if newStem != stem, name.hasPrefix(stem) { name = newStem + name.dropFirst(stem.count) }
            do {
                guard let done = try work(companion, name) else { continue }
                entry.companions.append(Entry(change: done, stamp: Self.stamp(undoing: done), was: was))
            } catch {
                failures.append("\(error)")
            }
        }
        return entry
    }

    /// The name to give `url` in `folder` so that it and each of its `companions`, under the name that follows the
    /// photo's, are free there (#107): its own, else "stem 2.ext", "stem 3.ext", …; nil without companions (the photo's
    /// own rules). The photo's name alone being free is not enough: its RAW would become "IMG_0001 2.CR3" beside another
    /// shot's "IMG_0001.CR3", which the listing would pair with the photo. For a copy, a companion's name held by a copy
    /// of it made earlier counts as free (`copyAll` skips that companion). A few `lstat`s, off the main thread; `place`
    /// still never replaces anything, should a name be taken meanwhile.
    static func freeName(for url: URL, companions: [URL], in folder: URL, copy: Bool) -> String? {
        guard !companions.isEmpty else { return nil }
        let name = url.lastPathComponent
        let stem = Self.stem(name)
        let followers = companions.filter { $0.lastPathComponent.hasPrefix(stem) }
        var n = 1
        while true {
            let photo = numberedURL(name, n, in: folder)
            n += 1
            guard !itemExists(photo) else { continue }
            let newStem = Self.stem(photo.lastPathComponent)
            let free = followers.allSatisfy { companion in
                let target = folder.appendingPathComponent(newStem + companion.lastPathComponent.dropFirst(stem.count))
                guard itemExists(target) else { return true }
                return copy && isCopy(of: companion, at: target)
            }
            if free { return photo.lastPathComponent }
        }
    }

    /// The item at `target` is a copy of `url` (`copyMatch`, as `holdsCopy` decides).
    private static func isCopy(of url: URL, at target: URL) -> Bool {
        var source = stat(), st = stat()
        guard lstat(url.path, &source) == 0, lstat(target.path, &st) == 0 else { return false }
        switch copyMatch(source: source, candidate: st) {
        case .same: return true
        case .likely: return sameSamples(url, target, size: Int(source.st_size))
        case .different: return false
        }
    }

    /// `name` without its extension.
    private static func stem(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    // MARK: Renaming (#125)

    /// A photo to rename: its new `name` (the extension it keeps included) and its `companions` (#107: a pair's RAW, the
    /// `.xmp` sidecars), which take the new stem along (`IMG_0042.CR3` → `Wedding-001.CR3`), with the sidecars it got since
    /// it was listed.
    public struct Rename: Equatable, Sendable {
        public let url: URL
        public let name: String
        public let companions: [URL]

        public init(url: URL, name: String, companions: [URL] = []) {
            self.url = url
            self.name = name
            self.companions = companions
        }
    }

    /// Runs the renames of one photo and its companions, `work`, which reports each file as soon as it has another name (and
    /// one that gets its old name back, the other way round): the app keeps the writes of its sidecars out meanwhile.
    public typealias RenameGuard = (_ work: (_ report: RenameReport) -> Void) -> Void
    /// A file has another name now: the URL it left, the one it got.
    public typealias RenameReport = (_ from: URL, _ to: URL) -> Void

    /// What one operation that renames files goes by in their folders: the images and `.xmp` sidecars the listing sees there
    /// (its visible files), as its first look at each folder found them (each is listed once), and the names it gave. The
    /// check of a batch and the batch share one. Off the main thread, on one thread at a time.
    public final class StemIndex {
        /// By folder, then by name stem without letter case.
        private var folders: [String: [String: [ImageFile]]] = [:]
        /// The paths it renamed files to: a sidecar there is the photo's that got it, whatever its name says.
        fileprivate var given: Set<String> = []
        /// By the path a photo goes back to: the files (IDs) that the listing had with it there (`company`).
        fileprivate var company: [String: Set<UInt64>] = [:]
        /// An undo's or a redo's: the path that each file it renames gets, and where the file is until then. Made when first
        /// asked for.
        fileprivate lazy var coming = makeComing()
        fileprivate var makeComing: () -> [String: URL] = { [:] }

        public init() {}

        /// The files in `folder` that belong to `stem`: its images, `<stem>.xmp`, and `<image>.xmp` of an image of it.
        /// Throws when the folder cannot be listed: then nothing says that a name is free.
        func files(ofStem stem: String, in folder: URL) throws -> [ImageFile] {
            let path = folder.path
            if folders[path] == nil {
                do {
                    folders[path] = Self.stems(try FolderScanner.listBulk(folder) ?? FolderScanner.listWithFileManager(folder))
                } catch {
                    throw Failure("Cannot list \(folder.lastPathComponent): \(FileOperations.reason(error))")
                }
            }
            return folders[path]?[FileOperations.folded(stem)] ?? []
        }

        /// Every file in `folder` that the listing could take together with one of the files `names`: those of its stem, and,
        /// for the sidecar `<image>.xmp`, those of an image's whole name.
        func files(around names: Set<String>, in folder: URL) throws -> [ImageFile] {
            var found: [String: ImageFile] = [:]
            for stem in Set(names.flatMap { [FileOperations.stem($0), $0] }) {
                for file in try files(ofStem: stem, in: folder) { found[file.name] = file }
            }
            return Array(found.values)
        }

        private static func stems(_ files: [ImageFile]) -> [String: [ImageFile]] {
            var stems = [String: [ImageFile]](minimumCapacity: files.count)
            func add(_ file: ImageFile, to stem: String) { stems[FileOperations.folded(stem), default: []].append(file) }
            for file in files {
                let stem = FileOperations.stem(file.name)
                if FolderScanner.isSupported(name: file.name) {
                    add(file, to: stem)
                } else if FileOperations.isSidecar(file.name) {
                    add(file, to: stem)
                    if FolderScanner.isSupported(name: stem) { add(file, to: FileOperations.stem(stem)) }
                }
            }
            return stems
        }
    }

    /// The other files of the photos that hold the files `own`, as the listing makes photos of the files `names` of a folder
    /// (`FolderScanner.images`); and the images that share the stem of a sidecar of `own`, when that makes it no one's. Whose
    /// sidecar one is, which file came beside a photo and which one stays: all go by this.
    private static func listed(with own: Set<String>, among names: Set<String>,
                               pairs: Bool = FolderScanner.pairsRawJPEG) -> Set<String> {
        guard !names.isSubset(of: own) else { return [] }
        let nowhere = URL(fileURLWithPath: "/")  // only names are compared
        let files = names.union(own).map { ImageFile(url: nowhere, name: $0, byteSize: 0, modified: 0, fileID: 0) }
        var others: Set<String> = [], left = own.filter(isSidecar)
        for photo in FolderScanner.images(files, pairs: pairs, order: .name) {
            let all = [photo.name] + photo.companions
            left.subtract(all)
            if !own.isDisjoint(with: all) { others.formUnion(all) }
        }
        for sidecar in left { others.formUnion(names.filter { !isSidecar($0) && stem($0) == stem(sidecar) }) }
        return others.subtracting(own)
    }

    /// `name` as volumes that ignore letter case compare names (`Straße` is `STRASSE` there, `ı` is not `i`).
    static func folded(_ name: String) -> String {
        name.utf8.allSatisfy { $0 < 0x80 } ? name.lowercased() : name.folding(options: .caseInsensitive, locale: nil)
    }

    private static func isSidecar(_ name: String) -> Bool { name.lowercased().hasSuffix(".xmp") }

    /// The stems under which the listing could take another shot's file together with `files` (a photo first, then its
    /// companions, by name): the photo's, and those its sidecars name (`W.CR3.xmp` is `W.CR3.jpg`'s before it is `W.CR3`'s).
    private static func sharedStems(_ files: [String]) -> [String] {
        let stem = Self.stem(files[0])
        return [stem] + files.dropFirst().filter(isSidecar).map(Self.stem).filter { $0 != stem }
    }

    /// The files that take the new stem when the photo at `url` is renamed to `name`, the photo first, each with its new
    /// name: `companions` that are there, and the sidecars on disk now that `companions` do not list (a rating written
    /// since) and the listing gives to one of its images (`listed`: the RAW of the stem, else its one image). A few lookups;
    /// each file goes by the name it has on disk, whose stem must be the one looked up, to the letter: a volume that ignores
    /// letter case finds another shot's `img_1.xmp` for `IMG_1.xmp` too.
    private static func group(_ url: URL, to name: String, companions: [URL], in folders: StemIndex) throws -> [(url: URL, name: String)] {
        let folder = url.deletingLastPathComponent()
        let own = url.lastPathComponent
        let stem = Self.stem(own), newStem = Self.stem(name)
        var files = [(url: url, name: own)]
        func take(_ file: URL) {
            let asked = file.lastPathComponent
            guard let found = nameOnDisk(file), Self.stem(found) == Self.stem(asked),
                  !files.contains(where: { $0.name == found }) else { return }
            let file = found == asked ? file : folder.appendingPathComponent(found, isDirectory: false)
            if !folders.given.contains(file.path) { files.append((file, found)) }
        }
        for companion in companions where companion.lastPathComponent.hasPrefix(stem) { take(companion) }
        let photos = Set(files.map(\.name).filter { !isSidecar($0) })
        let around = Set(try folders.files(around: photos, in: folder).map(\.name))
        // `.xmp` as looked up now, and as the index has it, for a volume that tells `.XMP` from it.
        let sidecars = Set(([stem] + photos).map { $0 + ".xmp" }).union(around.filter(isSidecar))
            .filter { isFile(folder.appendingPathComponent($0, isDirectory: false)) }
        for sidecar in listed(with: photos, among: around.filter { !isSidecar($0) }.union(sidecars), pairs: false).sorted()
            where isSidecar(sidecar) {
            take(folder.appendingPathComponent(sidecar, isDirectory: false))
        }
        return inOrder(files.map { ($0.url, $0.name == own ? name : newStem + $0.name.dropFirst(stem.count)) })
    }

    /// The `files` of a photo in the order in which each finds its new name free, though another of them has it now: `a.CR3`
    /// with the extension typed into its name is `a.CR3.CR3`, and its rating `a.CR3.xmp` where `a.CR3.CR3.xmp` goes back to.
    /// To a longer stem the longest names go first, else the shortest. The photo itself stays the first.
    private static func inOrder(_ files: [(url: URL, name: String)]) -> [(url: URL, name: String)] {
        let longer = files[0].name.count > files[0].url.lastPathComponent.count
        return [files[0]] + files.dropFirst().sorted {
            longer ? $0.name.count > $1.name.count : $0.name.count < $1.name.count
        }
    }

    /// `name` is another item's: not in another letter case the file's own (`url`), nor that of one of its photo's `files`,
    /// which leaves it first (`inOrder`).
    private static func isTaken(_ name: String, for url: URL, of files: [(url: URL, name: String)]) -> Bool {
        let target = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
        return itemExists(target) && !isOwnName(url, target)
            && !files.contains { folded($0.url.lastPathComponent) == folded(name) }
    }

    /// The name that the item at `url` has in its folder; nil when there is none.
    private static func nameOnDisk(_ url: URL) -> String? {
        guard itemExists(url) else { return nil }
        // A URL of its own: one asked before answers from its cache.
        let name = (try? URL(fileURLWithPath: url.path, isDirectory: false).resourceValues(forKeys: [.nameKey]))?.name
        return name ?? url.lastPathComponent
    }

    /// A regular file or a link to one is at `url`: what a listing shows.
    private static func isFile(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    /// The companions that `files`, the ones that go along, leave out: gone since they were listed.
    private static func gone(_ companions: [URL], from files: [(url: URL, name: String)]) -> [String] {
        guard !companions.isEmpty else { return [] }
        let there = Set(files.map { folded($0.url.lastPathComponent) })
        return companions.map(\.lastPathComponent).filter { !there.contains(folded($0)) }.map { "\($0) is no longer there" }
    }

    /// The first file in the way of a photo's new stem, with that stem (`sharedStems`: the listing could take it together with
    /// `files`, each with its new name); nil when there is none. Not the names its own files have and get (each of those is
    /// looked up); nor, when only the stem's letter case changes, the files that have it as it is. A new name is taken in any
    /// letter case, and by a sidecar without its image.
    private static func stranger(to files: [(url: URL, name: String)], in folders: StemIndex) throws -> (name: String, stem: String)? {
        let folder = files[0].url.deletingLastPathComponent()
        let old = stem(files[0].url.lastPathComponent), new = stem(files[0].name)
        guard new != old else { return nil }
        let own = Set(files.flatMap { [$0.url.lastPathComponent, $0.name] })
        let onlyCase = folded(new) == folded(old)
        for shared in sharedStems(files.map(\.name)) {
            for name in try folders.files(ofStem: shared, in: folder).map(\.name) where !own.contains(name) {
                let named = stem(name)  // a sidecar's: the image or the stem it is of
                if onlyCase, named == old || (isSidecar(name) && stem(named) == old) { continue }
                return (name, shared)
            }
        }
        return nil
    }

    /// Why `renames` cannot be made as planned, nil when they can. The name stem is what must be free, as the listing pairs
    /// files by it (#107): another shot's RAW or sidecar of that stem would become this photo's, and go to the Trash with
    /// it. So a stem that any other image or `.xmp` of the folder has is taken (nothing is ever renamed over an item, not
    /// even a photo of the same batch that would move on), and two photos may not get one stem unless they share one
    /// already. Names are compared without letter case, as the default APFS volume does, but stems that differ in it are two,
    /// as in the listing. `count`: how many photos collide; `message` names the first, e.g. `IMG_0042.jpg: 2024-08-20.jpg is
    /// taken`. Each folder listed once (`folders`, for the batch too) and some `lstat`s per file: off the main thread. Throws
    /// when a folder cannot be listed. `stop` is asked before each photo: true ends the check, of what the batch, asked the
    /// same, does not rename either.
    public static func renameConflict(_ renames: [Rename], in folders: StemIndex = StemIndex(),
                                      stop: () -> Bool = { false }) throws -> (message: String, count: Int)? {
        var first: String?
        var count = 0
        var stems: [String: (photo: String, stem: String, new: String)] = [:]
        stems.reserveCapacity(renames.count)
        for rename in renames {
            if stop() { break }
            let photo = rename.url.lastPathComponent
            guard photo != rename.name else { continue }
            let folder = rename.url.deletingLastPathComponent()
            let files = try group(rename.url, to: rename.name, companions: rename.companions, in: folders)
            let stem = Self.stem(photo)
            var reason = files.first { isTaken($0.name, for: $0.url, of: files) }.map { "\($0.url.lastPathComponent): \($0.name) is taken" }
            // Another photo of the batch may get one of its stems only when the two share theirs now, or keep two that differ
            // in letter case alone.
            for new in sharedStems(files.map(\.name)) {
                guard let other = stems[folded(folder.path + "/" + new)] else {
                    stems[folded(folder.path + "/" + new)] = (photo, stem, new)
                    continue
                }
                if other.stem != stem, other.new == new || folded(other.stem) != folded(stem) {
                    reason = reason ?? "\(other.photo) and \(photo) would both be named \(new)"
                }
            }
            if reason == nil, let other = try stranger(to: files, in: folders) {
                reason = "\(photo): the name \(other.stem) is taken by \(other.name)"
            }
            guard let reason else { continue }
            count += 1
            if first == nil { first = reason }
        }
        return first.map { ($0, count) }
    }

    /// APFS and HFS+ hold 255 UTF-16 units of a name's decomposed form (three for `한`, two for `é`), whatever its bytes.
    static func isTooLong(_ name: String) -> Bool { name.decomposedStringWithCanonicalMapping.utf16.count > 255 }

    /// A rename that failed halfway and could not be taken back whole (a card pulled, a file locked meanwhile): `entry` holds
    /// the files that kept the new name, so that the next undo puts them back with the rest of the photo.
    private struct Split: Error, CustomStringConvertible {
        let message: String
        let entry: Entry
        var description: String { message }
    }

    /// Rename `rename`'s photo with its companions (thread-safe, not recorded: `record(_:)` it on the owning thread, as one
    /// change that one undo puts back whole), all of them or none (`Grouped.isSplit`, when that failed too). Nothing is
    /// renamed when a name or the stem is taken (as in `renameConflict`). `report`: as in a `RenameGuard`.
    public static func rename(_ rename: Rename, report: RenameReport = { _, _ in }) throws -> Grouped {
        let folders = StemIndex()
        var gone: [String] = []
        do {
            let entry = try renamed(rename, in: folders, gone: &gone, report)
            return Grouped(entry: entry, failures: gone + notes(on: [entry], back: false, in: folders, listing: false))
        } catch let split as Split {
            return Grouped(entry: split.entry, failures: [split.message])
        }
    }

    /// Rename each of `renames` with its companions, one after another, as `rename(_:)` does, and return what it did as
    /// one batch (not recorded: `record(_:)` it on the owning thread). Check `renameConflict` first, with the same `folders`:
    /// this renames what it can, never over another item, and leaves a photo that fails as it is, companions included. A
    /// photo whose name does not change is skipped. Thread-safe: run it off the main thread; `stop` and `progress` as
    /// `trashAll`'s.
    public static func renameAll(_ renames: [Rename], in folders: StemIndex = StemIndex(), stop: () -> Bool = { false },
                                 guarding: RenameGuard = { $0 { _, _ in } }, progress: (Int) -> Void = { _ in }) -> Batch {
        var batch = Batch()
        batch.parts.reserveCapacity(renames.count)
        for (i, rename) in renames.enumerated() {
            if stop() {
                batch.stopped = renames.count - i
                break
            }
            defer { progress(i + 1) }
            guard rename.name != rename.url.lastPathComponent else {
                batch.skipped += 1
                continue
            }
            guarding { report in
                do {
                    batch.append(try renamed(rename, in: folders, gone: &batch.notes, report))
                } catch {
                    guard let split = error as? Split else { return batch.failures.append("\(error)") }
                    batch.failures.insert(split.message, at: batch.stuck.count)  // before the photos that are as they were
                    batch.stuck.append(split.entry)
                }
            }
        }
        batch.notes += notes(on: batch.parts, back: false, in: folders, listing: true)
        batch.finish()
        return batch
    }

    /// The entry of `rename` done. `gone`: its companions that were not there any more.
    private static func renamed(_ rename: Rename, in folders: StemIndex, gone: inout [String], _ report: RenameReport) throws -> Entry {
        let files = try group(rename.url, to: rename.name, companions: rename.companions, in: folders)
        if let other = try stranger(to: files, in: folders) {
            throw Failure("Cannot rename \(rename.url.lastPathComponent): the name \(other.stem) is taken by \(other.name)")
        }
        let entry = try renameGroup(files, back: false, in: folders, report)
        gone += Self.gone(rename.companions, from: files)
        return entry
    }

    /// The undo (`back`) or the redo of the rename `entry`: the photo, its companions and the sidecars it has by now, those
    /// made or written since included, or none of them. One made since stays, though (`notes` says so), where the listing
    /// would give it to another photo or where its name cannot be had: it may never be. Only the photo must be the file that
    /// was renamed; it may have been edited, as another name loses nothing. A name taken meanwhile leaves them all and may
    /// pass (the change stays on its stack); a file that came beside it is told (`notes`), and keeps nothing from going back.
    /// `failures`: the companions that are gone.
    private static func renamedAgain(_ entry: Entry, back: Bool, in folders: StemIndex, failures: inout [String],
                                     _ report: RenameReport) throws -> Entry {
        guard let photo = entry.renamed(back: back) else { throw Failure("Not a rename") }
        guard let now = Stamp(photo.from) else {
            throw Failure("\(photo.from.lastPathComponent) is no longer there", permanent: true)
        }
        if let stamp = entry.stamp, !now.isSameFile(as: stamp) {
            throw Failure("\(photo.from.lastPathComponent) was replaced since it was renamed\(back ? "" : " back"): left as it is",
                          permanent: true)
        }
        let own = entry.files(back: back)
        // The files of a photo that was split go back as they are: the rest of it has its names already.
        var files = entry.rejoins
            ? inOrder(own.filter { $0.from == photo.from || itemExists($0.from) }.map { ($0.from, $0.to.lastPathComponent) })
            : try group(photo.from, to: photo.to.lastPathComponent, companions: own.dropFirst().map(\.from), in: folders)
        let known = Set(own.map { folded($0.from.lastPathComponent) })
        let since = files.filter { !known.contains(folded($0.url.lastPathComponent)) }  // sidecars
        if !since.isEmpty {
            // Whose they would be there, beside the files that the photo left: those there now, and those yet to go back.
            let names = Set(files.map(\.name)), folder = photo.to.deletingLastPathComponent()
            let beside = entry.beside.keys.filter { name in
                let url = folder.appendingPathComponent(name, isDirectory: false)
                return nameOnDisk(url) == name || folders.coming[url.path].map(itemExists) == true
            }
            let there = Set(try folders.files(around: names, in: folder).map(\.name))
                .subtracting(files.map(\.url.lastPathComponent)).union(names).union(beside)
            let mine = listed(with: names.filter { !isSidecar($0) }, among: there, pairs: false)
            for (url, name) in since where !mine.contains(name) || isTooLong(name) || isTaken(name, for: url, of: files) {
                files.removeAll { $0.url == url }
            }
        }
        folders.company[photo.to.path] = company(of: entry, back: !back)
        var done = try renameGroup(files, back: back, in: folders, report)
        done.rejoins = entry.rejoins
        failures += gone(own.dropFirst().map(\.from), from: files)
        return done
    }

    /// Give each of `files` (a photo and its companions, `inOrder`) its new name, all of them or none: what can be known is
    /// checked first (a locked file, a taken name), and when one still fails, those renamed before it get their old names
    /// back; it throws a `Split` with the ones that do not. The entry of its undo, or (`back`: this is the undo) of its redo.
    private static func renameGroup(_ files: [(url: URL, name: String)], back: Bool, in folders: StemIndex,
                                    _ report: RenameReport) throws -> Entry {
        let photo = files[0].url.lastPathComponent
        func failure(_ error: Error, _ url: URL) -> Error {
            url == files[0].url ? error : Failure("\(error) (\(photo) left as it is)")
        }
        for (url, name) in files {
            if isLocked(url) {
                throw failure(Failure("Cannot rename \(url.lastPathComponent): \(renameFailure(EPERM, url).reason)"), url)
            } else if isTaken(name, for: url, of: files) {
                throw failure(Failure("Cannot rename \(url.lastPathComponent): \(name) is taken"), url)
            }
        }
        // As it is on disk: another app may have changed its letter case since it was listed.
        let onDisk = nameOnDisk(files[0].url) ?? photo
        let around = try folders.files(around: Set(files.map(\.url.lastPathComponent)), in: files[0].url.deletingLastPathComponent())
        /// The files `done` as one entry; what else was around them stays beside them, the rest of a split photo included.
        func entry(_ done: [(from: URL, to: URL)], back: Bool) -> Entry {
            let entries = done.map { from, to in
                Entry(change: back ? .renamed(from: to, to: from) : .renamed(from: from, to: to), stamp: Stamp(to))
            }
            var entry = entries[0]
            entry.companions = Array(entries.dropFirst())
            let own = Set(done.map(\.from.lastPathComponent))
            for file in around where !own.contains(file.name) { entry.beside[file.name] = file.fileID }
            return entry
        }
        var done: [(from: URL, to: URL)] = []
        for (url, name) in files {
            do {
                done.append((url, try renameItem(url, as: name)))
                folders.given.insert(done[done.count - 1].to.path)
                report(url, done[done.count - 1].to)
            } catch {
                var stuck: [(from: URL, to: URL)] = []
                for (from, to) in done.reversed() {
                    guard (try? renameItem(to, as: from == files[0].url ? onDisk : from.lastPathComponent)) != nil else {
                        stuck.insert((from, to), at: 0)
                        continue
                    }
                    folders.given.remove(to.path)
                    report(to, from)
                }
                guard !stuck.isEmpty else { throw failure(error, url) }
                var split = entry(stuck, back: false)
                split.rejoins = true
                throw Split(message: "\(error) (\(photo) is split: \(stuck.map(\.to.lastPathComponent).joined(separator: ", ")) "
                            + "could not be renamed back, undo tries again)", entry: split)
            }
        }
        return entry(done, back: back)
    }

    /// The files (by ID) that the listing had as one photo with the files of `entry` where its rename (`back`: its undo) took
    /// them from.
    private static func company(of entry: Entry, back: Bool) -> Set<UInt64> {
        guard !entry.beside.isEmpty else { return [] }
        let own = Set(entry.files(back: back).map(\.from.lastPathComponent))
        return Set(listed(with: own, among: Set(entry.beside.keys)).compactMap { entry.beside[$0] })
    }

    /// What else there is to say of the renames `done` (`back`: undone), once they are all made, going by what the listing
    /// makes of their files where they were and where they are now, each file told once. A file that stayed though it was one
    /// photo with them, or a sidecar of their stem that is no one's, keeps its name. One that is one photo with them now and
    /// was not before, here or there (another shot's RAW, a RAW that an import brought), is beside it now. `folders`: as the
    /// operation found them; `listing`: list them once more, for what came while it ran (a batch). Not told is a sidecar
    /// that came beside a photo while it ran: Peekaboo writes one for a rating.
    private static func notes(on done: [Entry], back: Bool, in folders: StemIndex, listing: Bool) -> [String] {
        var notes: [String] = []
        var told: Set<String> = []
        let now = listing ? StemIndex() : folders
        for entry in done {
            let files = entry.files(back: back)
            guard let photo = files.first else { continue }
            let folder = photo.from.deletingLastPathComponent()
            let old = Set(files.map(\.from.lastPathComponent)), new = Set(files.map(\.to.lastPathComponent))
            func tell(_ names: Set<String>, _ text: String) {
                let images = names.filter { !isSidecar($0) }  // an image speaks for its sidecars
                for name in (images.isEmpty ? names : images).sorted()
                    where told.insert(folder.appendingPathComponent(name, isDirectory: false).path).inserted {
                    notes.append(name + text)
                }
            }
            var others = Set(entry.beside.keys)
            if listing { others.formUnion(((try? now.files(around: old, in: folder)) ?? []).map(\.name)) }
            others = others.subtracting(old).filter { !folders.given.contains(folder.appendingPathComponent($0, isDirectory: false).path) }
            tell(others.filter {
                !listed(with: [$0], among: others.union(old)).isDisjoint(with: old)
                    && nameOnDisk(folder.appendingPathComponent($0, isDirectory: false)) == $0
            }, " keeps its name")

            let there = ((try? now.files(around: new, in: folder)) ?? []).filter { !old.contains($0.name) && !new.contains($0.name) }
            let with = listed(with: new, among: Set(there.map(\.name)))
            guard !with.isEmpty else { continue }
            let known = company(of: entry, back: back).union(folders.company[photo.to.path] ?? [])
            let before = Set(((try? folders.files(around: new, in: folder)) ?? []).map(\.name))
            tell(Set(there.filter {
                with.contains($0.name) && !known.contains($0.fileID) && (!isSidecar($0.name) || before.contains($0.name))
            }.map(\.name)), " is beside \(photo.to.lastPathComponent) now")
        }
        return notes
    }

    /// Rename `url` to `name` in its folder and return where it is now (thread-safe). Exclusive: an item of that name
    /// (a dangling symbolic link included) is never replaced, not even one that appears while this runs. A name that
    /// differs only in letter case from the file's own, on a volume that ignores case, is the file's: it is renamed. On a
    /// volume without exclusive renames (an exFAT card, some network shares) the name is looked up first, and only one that is
    /// certainly free is taken; that is not atomic, so an item made there in between could be replaced.
    static func renameItem(_ url: URL, as name: String) throws -> URL {
        let target = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
        try requireItem(url)
        beforeRenaming?(url, name)
        var code = ENOTSUP
        if renamesExclusively {
            if renamex_np(url.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            code = errno
        }
        if code == EEXIST ? isOwnName(url, target) : (code == ENOTSUP || code == EINVAL) {
            if isOwnName(url, target) || isFree(target) {
                if Darwin.rename(url.path, target.path) == 0 { return target }
                code = errno
            } else {
                code = EEXIST
            }
        }
        if code == EEXIST { throw Failure("Cannot rename \(url.lastPathComponent): \(name) is taken") }
        throw Failure("Cannot rename \(url.lastPathComponent): \(renameFailure(code, url).reason)")
    }

    /// Nothing has the name `url` for certain: the lookup found none, rather than failed.
    private static func isFree(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) != 0 && errno == ENOENT
    }

    /// `target` is `url`'s own name in another letter case, on a volume that ignores case: the same item (volume and
    /// inode, not following symbolic links) under a name that differs only in case. Another hard link to it is another
    /// name, also one that differs only in case (on a volume that tells them apart).
    private static func isOwnName(_ url: URL, _ target: URL) -> Bool {
        let name = url.lastPathComponent, other = target.lastPathComponent
        guard folded(name) == folded(other) else { return false }
        var sa = stat(), sb = stat()
        guard lstat(url.path, &sa) == 0, lstat(target.path, &sb) == 0 else { return false }
        guard sa.st_dev == sb.st_dev, sa.st_ino == sb.st_ino else { return false }
        return name == other || pathconf(url.deletingLastPathComponent().path, _PC_CASE_SENSITIVE) != 1
    }

    // MARK: Many files at once

    /// What `trashAll`, `moveAll` or `copyAll` did to its files: a change for each file it trashed, moved or copied, in
    /// their order, to record as one change (`record(_:)`), whose undo puts every file back.
    public struct Batch: Equatable, Sendable {
        /// Each change with the identity of the item its undo acts on, read right after it.
        fileprivate var parts: [Entry] = []
        /// The entry of the undo stack, made where the batch ran (`finish()`), so that recording it is O(1).
        fileprivate var entry: Entry?
        /// Files left as they are because `skipping` said so when their turn came (no longer flagged Reject, say).
        public internal(set) var skipped = 0
        /// Why each file that was not skipped and not done failed, e.g. `Cannot move IMG_0042.jpg to the Trash:
        /// Operation not permitted (it is locked)`.
        public internal(set) var failures: [String] = []
        /// `trashAll` and `moveAll`: the files it left where they were, skipped, failed or not reached (a few may be gone),
        /// in order.
        public internal(set) var inPlace: [URL] = []
        /// Files not reached because `stop` said so (Esc, #124): left as they are.
        public internal(set) var stopped = 0

        /// `stopped`: a batch that was stopped before it reached any of that many files.
        public init(stopped: Int = 0) { self.stopped = stopped }

        /// The files trashed, moved or copied.
        public var count: Int { parts.count }
        /// What was done to each, in order.
        public var changes: [Change] { parts.map(\.change) }

        fileprivate mutating func append(_ entry: Entry) { parts.append(entry) }

        /// The files renamed (#125), companions included, old URL to new.
        public private(set) var renames: [URL: URL] = [:]
        /// The photos renamed, not their companions, with those of which a file kept the new name though the rest could not
        /// get one (`failures` says so first). Read where the batch ran.
        public var photos: [(from: URL, to: URL)] { (parts + stuck).compactMap { $0.renamed(back: false) } }
        /// Of each photo split (`Split`), the files that kept the new name.
        fileprivate var stuck: [Entry] = []
        /// What else there is to say of renames that were made, e.g. `IMG_0042.CR3 keeps its name`, `W-1.CR3 is beside W-1.JPG
        /// now`, `IMG_0042.xmp is no longer there`.
        public fileprivate(set) var notes: [String] = []

        fileprivate mutating func finish() {
            let entry = Entry(batch: parts)
            entry.addRenames(back: false, to: &renames)
            for entry in stuck { entry.addRenames(back: false, to: &renames) }
            self.entry = entry
        }
    }

    /// Move each of `urls` to the Trash, one after another, as `trash(_:)` does, and return what it did as one batch (not
    /// recorded: `record(_:)` it on the owning thread). `companions` (by file, or empty): each file's companions go with
    /// it (#107), as `trash(_:companions:)` takes them. `skipping` is asked right before each file that is still there:
    /// true leaves it as it is (it no longer is what the batch is for); one that is gone fails as such. Thread-safe: run it
    /// off the main thread; `progress` gets the number of files done after each one, on the calling thread. `stop` is
    /// asked before each file: true ends the batch there, leaving the rest as they are (`Batch.stopped`).
    public static func trashAll(_ urls: [URL], companions: [[URL]] = [], skipping: (URL) -> Bool = { _ in false },
                                stop: () -> Bool = { false }, progress: (Int) -> Void = { _ in }) -> Batch {
        batch(urls, companions: companions, skipping: skipping, stop: stop, progress: progress) { url, _ in
            try performTrash(url)
        }
    }

    /// Move each of `urls` into its folder (`folder(url)`, created if missing), one after another, as `move(_:toFolder:)`
    /// does (a taken name becomes "name 2.ext"; across volumes, the original goes once its copy is complete), with its
    /// `companions`, and return what it did as one batch, as `trashAll` does.
    public static func moveAll(_ urls: [URL], companions: [[URL]] = [], toFolder folder: (URL) -> URL,
                               skipping: (URL) -> Bool = { _ in false }, stop: () -> Bool = { false },
                               progress: (Int) -> Void = { _ in }) -> Batch {
        batch(urls, companions: companions, skipping: skipping, stop: stop, progress: progress, photoName: { url, together in
            freeName(for: url, companions: together, in: folder(url), copy: false)
        }) { url, name in
            try transfer(url, toFolder: folder(url), mode: .move, as: name)
        }
    }

    /// `work(url, name)` done to each of `urls`, then to its companions (`name`: the one to give it, nil for the file's
    /// own; `photoName` gives each file's, from its companions).
    private static func batch(_ urls: [URL], companions: [[URL]], skipping: (URL) -> Bool, stop: () -> Bool,
                              progress: (Int) -> Void,
                              photoName: (_ url: URL, _ companions: [URL]) -> String? = { _, _ in nil },
                              _ work: (_ url: URL, _ name: String?) throws -> Change) -> Batch {
        var batch = Batch()
        batch.parts.reserveCapacity(urls.count)
        for (i, url) in urls.enumerated() {
            if stop() {
                batch.stopped = urls.count - i
                batch.inPlace += urls[i...]
                break
            }
            defer { progress(i + 1) }
            if itemExists(url), skipping(url) {
                batch.skipped += 1
                batch.inPlace.append(url)
                continue
            }
            do {
                let together = i < companions.count ? companions[i] : []
                let name = together.isEmpty ? nil : photoName(url, together)
                let was = Stamp(url)
                let change = try work(url, name)
                batch.append(grouped(change, of: url, was: was, companions: together, failures: &batch.failures) {
                    companion, name in try work(companion, name)
                })
            } catch {
                batch.failures.append("\(error)")
                batch.inPlace.append(url)
            }
        }
        batch.finish()
        return batch
    }

    /// What `copyAll` did.
    public struct BatchCopy: Equatable, Sendable {
        /// Files copied under their own name.
        public var copied = 0
        /// Files copied under another name ("name 2.jpg"): a different file had theirs.
        public var renamed = 0
        /// The name the first of those got, e.g. "IMG_0042 2.jpg".
        public var firstRenamed: String?
        /// Files left alone because the folder holds them already: a copy made earlier (see `holdsCopy`), or the file
        /// itself.
        public var alreadyThere = 0
        /// Why each of the others could not be copied, e.g. `Cannot copy IMG_0042.jpg: Permission denied`.
        public var failures: [String] = []
        /// Files not reached because `stop` said so (Esc, #124).
        public var stopped = 0
        /// The copies made, to record as one change (`record(_:)`): its undo puts them away as `copy(_:toFolder:)`'s does.
        public var batch = Batch()

        public init() {}
    }

    /// Copy `urls` into `folder` (created if missing), one after another, with the rules of `transfer`: nothing is ever
    /// replaced (a taken name becomes "name 2.ext"), and a file the folder already holds (a copy made earlier, see
    /// `holdsCopy`) is skipped, so copying the same set again adds only what is new. `companions` (by file, or empty):
    /// each file's companions are copied with it (#107), under the name it got. Not recorded: `record(_:)` its
    /// `batch` on the owning thread. Thread-safe: run it off the main thread; `progress` gets the number of files done
    /// after each one, on the calling thread. `stop` is asked before each file: true ends the copy there.
    public static func copyAll(_ urls: [URL], companions: [[URL]] = [], toFolder folder: URL,
                               stop: () -> Bool = { false }, progress: (Int) -> Void = { _ in }) -> BatchCopy {
        var result = BatchCopy()
        for (i, url) in urls.enumerated() {
            if stop() {
                result.stopped = urls.count - i
                break
            }
            defer { progress(i + 1) }
            if isSameDirectory(folder, url.deletingLastPathComponent()) || holdsCopy(of: url, in: folder) {
                result.alreadyThere += 1
                continue
            }
            do {
                // Its companions too (#107), under one free stem, each unless the folder holds a copy of it already.
                let together = i < companions.count ? companions[i] : []
                let change = try transfer(url, toFolder: folder, mode: .copy,
                                          as: freeName(for: url, companions: together, in: folder, copy: true))
                result.batch.append(grouped(change, of: url, companions: together, failures: &result.failures) {
                    companion, name in
                    holdsCopy(of: companion, in: folder) ? nil : try transfer(companion, toFolder: folder, mode: .copy, as: name)
                })
                switch change {
                case .copied(_, let to) where to.lastPathComponent != url.lastPathComponent:
                    result.renamed += 1
                    if result.firstRenamed == nil { result.firstRenamed = to.lastPathComponent }
                default: result.copied += 1
                }
            } catch {
                result.failures.append("\(error)")
            }
        }
        result.batch.finish()
        return result
    }

    /// `folder` already holds a copy of `url`, under its name or a numbered one ("name 2.ext", what a copy is called
    /// when the name was taken): see `copyMatch`. A likely copy (on a volume that keeps file times coarser than the
    /// source's) counts once its first and last 64 KB are the same (`sameSamples`).
    static func holdsCopy(of url: URL, in folder: URL) -> Bool {
        var source = stat()
        guard lstat(url.path, &source) == 0 else { return false }
        let name = url.lastPathComponent
        var n = 1
        while true {
            let candidate = numberedURL(name, n, in: folder)
            var st = stat()
            guard lstat(candidate.path, &st) == 0 else { return false }
            switch copyMatch(source: source, candidate: st) {
            case .same: return true
            case .likely where sameSamples(url, candidate, size: Int(source.st_size)): return true
            case .likely, .different: n += 1
            }
        }
    }

    /// How an item of the destination compares with a file that may have been copied there (`holdsCopy`).
    enum CopyMatch: Equatable {
        /// The same type, size and modification time, to the nanosecond: a copy.
        case same
        /// The same type and size, and a modification time that the destination's volume may have cut from the
        /// source's: a copy if its contents are the same.
        case likely
        case different
    }

    /// Whether `candidate` can be a copy of `source`, from their status alone. A copy keeps the type, the size and the
    /// modification time, but only as precisely as the destination's volume stores times: APFS to the nanosecond, SMB
    /// shares to 100 ns, exFAT to 10 ms, HFS+ to the second and FAT to two seconds. So a regular file of the same size
    /// whose time is a whole multiple of 100 ns and within 2 s of the source's is `likely` a copy.
    static func copyMatch(source: stat, candidate: stat) -> CopyMatch {
        let type = source.st_mode & S_IFMT
        guard candidate.st_mode & S_IFMT == type, candidate.st_size == source.st_size else { return .different }
        let s = source.st_mtimespec, c = candidate.st_mtimespec
        if c.tv_sec == s.tv_sec, c.tv_nsec == s.tv_nsec { return .same }
        guard type == S_IFREG, c.tv_nsec % 100 == 0 else { return .different }
        let apart = abs((Int64(c.tv_sec) - Int64(s.tv_sec)) * 1_000_000_000 + Int64(c.tv_nsec) - Int64(s.tv_nsec))
        return apart <= 2_000_000_000 ? .likely : .different
    }

    /// The first and the last 64 KB of two files of `size` bytes are the same: what tells a copy from another photo of
    /// the same name and size, without reading both whole.
    static func sameSamples(_ a: URL, _ b: URL, size: Int) -> Bool {
        let fa = open(a.path, O_RDONLY | O_NOFOLLOW), fb = open(b.path, O_RDONLY | O_NOFOLLOW)
        defer {
            if fa >= 0 { close(fa) }
            if fb >= 0 { close(fb) }
        }
        guard fa >= 0, fb >= 0, size >= 0 else { return false }
        let chunk = min(size, 64 << 10)
        var x = [UInt8](repeating: 0, count: chunk), y = [UInt8](repeating: 0, count: chunk)
        for offset in size > chunk ? [0, size - chunk] : [0] {
            guard pread(fa, &x, chunk, off_t(offset)) == chunk, pread(fb, &y, chunk, off_t(offset)) == chunk, x == y else {
                return false
            }
        }
        return true
    }

    /// Put `url` back at `original` (or "name 2.ext" next to it if that name was taken meanwhile).
    private static func restore(_ url: URL, to original: URL) throws -> URL {
        let folder = original.deletingLastPathComponent()
        let name = original.lastPathComponent
        let placed: Placed
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            placed = try place(url, as: name, in: folder, mode: .move)
        } catch let failure as PlaceFailure {
            throw Failure("Cannot restore \(name): \(failure.reason)", permanent: failure.changed)
        } catch {
            throw Failure("Cannot restore \(name): \(reason(error))")
        }
        switch placed {
        case .moved(let back): return back
        case .copied:
            // Changed by another app while it was copied back across volumes: both versions are kept.
            throw Failure("\(name) changed while it was being moved back: both versions kept", permanent: true)
        }
    }

    /// Put away the copy at `url` as `removal` says (thread-safe).
    private static func removeCopy(_ url: URL, stamp: Stamp?, _ removal: CopyRemoval) throws {
        guard itemExists(url) else { return }
        // Never trash or delete a file that replaced the copy, or the copy after it was edited.
        try check(stamp, at: url, missing: "is no longer there", since: "copied")
        // The copy of a locked file is locked too: unlock it to remove it, and lock it again if that fails.
        let flags = flags(url) ?? 0
        let locked = flags & lockFlags != 0
        if locked { lchflags(url.path, flags & ~lockFlags) }
        do {
            if removal.trashes {
                do {
                    try removal.trash(url)
                } catch {
                    // Never delete it instead (a network share has no Trash): the copy may be the only one left. A volume
                    // without a Trash never takes it, so trying again cannot succeed: the change is dropped, and the next
                    // undo goes on to the change before it rather than failing here for the rest of the session.
                    guard hasNoTrash(error) else {
                        throw Failure("Cannot move the copy \(url.lastPathComponent) to the Trash: \(reason(error))")
                    }
                    throw Failure("Cannot move the copy \(url.lastPathComponent) to the Trash (its volume has none): left "
                                  + "as it is", permanent: true)
                }
            } else {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    throw Failure("Cannot remove the copy: \(reason(error))")
                }
            }
        } catch {
            if locked { lchflags(url.path, flags) }
            throw error
        }
    }

    /// The Trash refused an item because its volume has none (a network share, some external disks): what
    /// `FileManager.trashItem` says there (`NSFeatureUnsupportedError`), or `ENOTSUP`.
    private static func hasNoTrash(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFeatureUnsupportedError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOTSUP) { return true }
        guard let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOTSUP)
    }

    private static func reason(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return String(cString: strerror(Int32(ns.code))) }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        return ns.localizedFailureReason ?? ns.localizedDescription
    }

    // MARK: Placing files safely

    private struct PlaceFailure: Error {
        let reason: String
        /// The item changed while it was being moved: trying again cannot move the version that was meant.
        var changed = false
        init(_ code: Int32, hint: String = "") { reason = String(cString: strerror(code)) + hint }
        init(changed reason: String) {
            self.reason = reason
            changed = true
        }
    }

    /// Where `place` put the item.
    private enum Placed {
        case moved(URL)
        /// Copied (a copy, or a move across volumes whose original changed meanwhile and was left as it is).
        case copied(URL)
    }

    /// Move or copy `source` to `folder/name`, or to the first free "stem N.ext". Exclusive: an existing item
    /// (a dangling symbolic link included) is never replaced, not even one that appears while this runs.
    private static func place(_ source: URL, as name: String, in folder: URL, mode requested: Mode) throws -> Placed {
        let mode = requested == .move && movesByCopying ? .moveByCopying : requested
        if mode == .move {
            var n = 1
            while true {
                let target = numberedURL(name, n, in: folder)
                n += 1
                if itemExists(target) { continue }
                if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return .moved(target) }
                let code = errno
                switch code {
                case EEXIST: continue
                case EXDEV: return try place(source, as: name, in: folder, mode: .moveByCopying)
                case ENOTSUP, EINVAL:
                    // A file system without exclusive renames (some network volumes): check, then rename.
                    if itemExists(target) { continue }
                    if Darwin.rename(source.path, target.path) == 0 { return .moved(target) }
                    throw renameFailure(errno, source)
                default: throw renameFailure(code, source)
                }
            }
        }
        // What a move must find again after the copy before it may remove the original.
        let original = mode == .moveByCopying ? Snapshot(source) : nil
        // A locked file cannot be removed, so it cannot be moved (as it cannot be renamed): say so before copying.
        if let original, original.flags & (lockFlags | systemLockFlags) != 0 {
            throw PlaceFailure(EPERM, hint: " (it is locked)")
        }
        // Copy to a private name in the destination folder, then rename that exclusively into place: a failed
        // copy leaves nothing behind, and no existing file is ever written to.
        let temporary = folder.appendingPathComponent(".peekaboo-\(UUID().uuidString).tmp")
        // COPYFILE_CLONE: an instant clone on APFS, else a full copy with metadata; a link is copied as a link.
        // (It is not exclusive by itself, hence the private name.)
        if copyfile(source.path, temporary.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
            let code = errno
            discard(temporary)
            throw PlaceFailure(code)
        }
        if mode == .moveByCopying { afterCopyingForMove?(source) }
        // The copy of a locked file is locked too, and could be neither renamed into place nor removed:
        // unlock it until it is in place, then lock it like the original.
        let copiedFlags = flags(temporary) ?? 0
        let locked = copiedFlags & lockFlags != 0
        if locked { lchflags(temporary.path, copiedFlags & ~lockFlags) }
        var n = 1
        var target: URL
        while true {
            target = numberedURL(name, n, in: folder)
            n += 1
            if itemExists(target) { continue }
            if renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 { break }
            let code = errno
            if code == EEXIST { continue }
            if code == ENOTSUP || code == EINVAL, !itemExists(target), Darwin.rename(temporary.path, target.path) == 0 { break }
            discard(temporary)
            throw PlaceFailure(code)
        }
        if locked { lchflags(target.path, copiedFlags) }
        guard mode == .moveByCopying else { return .copied(target) }
        // The copy is complete. Remove the original only if it is still the item that was copied, unchanged:
        // another app may have saved a new version meanwhile (a temporary file renamed over it), and removing
        // that would lose it. (`unlink` removes a link, never its target.)
        let now = Snapshot(source)
        if let original, now == original {
            if unlink(source.path) == 0 { return .moved(target) }
            let code = errno
            discard(target)
            let readOnly = code == EACCES || code == EPERM || code == EROFS
            throw PlaceFailure(code, hint: readOnly ? " (its folder is read-only: copy it instead)" : "")
        }
        if let original, let now, now.isSameItem(as: original) {
            // Written to while it was copied: the copy may hold parts of two versions. Keep only the original.
            discard(target)
            throw PlaceFailure(changed: "it changed while it was being copied (left as it is)")
        }
        // Replaced, renamed or removed meanwhile: the copy holds the version that was copied; leave the rest alone.
        return .copied(target)
    }

    /// Finder's "Locked" and append-only: a file with either can be neither renamed nor removed.
    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
    /// The same set by the system, which no app can clear.
    private static let systemLockFlags = UInt32(SF_IMMUTABLE | SF_APPEND)

    /// The BSD flags of the item at `url` (not following a symbolic link).
    private static func flags(_ url: URL) -> UInt32? {
        var st = stat()
        return lstat(url.path, &st) == 0 ? st.st_flags : nil
    }

    private static func isLocked(_ url: URL) -> Bool { (flags(url) ?? 0) & (lockFlags | systemLockFlags) != 0 }

    /// Remove an item this code made (a temporary file, a copy), unlocking it first: the copy of a locked
    /// file is locked too, and `unlink` alone would leave it behind.
    private static func discard(_ url: URL) {
        if let flags = flags(url), flags & lockFlags != 0 { lchflags(url.path, flags & ~lockFlags) }
        unlink(url.path)
    }

    /// The failure of renaming `source`, saying so when it is locked.
    private static func renameFailure(_ code: Int32, _ source: URL) -> PlaceFailure {
        PlaceFailure(code, hint: code == EPERM && isLocked(source) ? " (it is locked)" : "")
    }

    /// `folder/name` for n = 1, else "stem n.ext".
    private static func numberedURL(_ name: String, _ n: Int, in folder: URL) -> URL {
        guard n > 1 else { return folder.appendingPathComponent(name) }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        return folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
    }

    /// Whether anything has this name, without following a symbolic link (a dangling link counts).
    static func itemExists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// Whether two paths name the same directory (also through symbolic links or a different letter case).
    static func isSameDirectory(_ a: URL, _ b: URL) -> Bool {
        var sa = stat(), sb = stat()
        if stat(a.path, &sa) == 0, stat(b.path, &sb) == 0 { return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino }
        return a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    // MARK: Change detection

    /// Identity and version of the item at a path (not following a symbolic link): another file, or the
    /// same file after an edit, has a different stamp. Renames and tag changes keep it.
    struct Stamp: Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        /// When the file was made (`isSameFile`).
        private let born: timespec

        init?(_ url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            self.init(st)
        }

        init(_ st: stat) {
            device = Int64(st.st_dev)
            inode = UInt64(st.st_ino)
            size = Int64(st.st_size)
            seconds = st.st_mtimespec.tv_sec
            nanoseconds = st.st_mtimespec.tv_nsec
            born = st.st_birthtimespec
        }

        static func == (a: Stamp, b: Stamp) -> Bool { a.isSameItem(as: b) && a.size == b.size && a.isSameAge(as: b) }

        /// The same file (volume and inode), edited since or not.
        func isSameItem(as other: Stamp) -> Bool { device == other.device && inode == other.inode }

        private func isSameAge(as other: Stamp) -> Bool { seconds == other.seconds && nanoseconds == other.nanoseconds }

        /// The same file for the undo of its rename (#125), edited since or not. A card put in again may come back under
        /// another device number: what has the inode, the size and the time it had is still that file. Another card in its
        /// place may have its number, and a photo with that inode: made at another instant, and of another size (the size counts
        /// too, as APFS moves the birth back when the file is given a date before it).
        func isSameFile(as other: Stamp) -> Bool {
            guard isSameItem(as: other) else { return inode == other.inode && size == other.size && isSameAge(as: other) }
            return size == other.size || (born.tv_sec == other.born.tv_sec && born.tv_nsec == other.born.tv_nsec)
        }
    }

    /// The item at a path exactly as it is: its `Stamp` plus the status-change time, which also moves on a
    /// write that keeps the size and modification time, and on tag, permission and lock changes.
    // Every field is read by the synthesized == (periphery reports them as assign-only).
    private struct Snapshot: Equatable {
        let stamp: Stamp
        let changeSeconds: Int
        let changeNanoseconds: Int
        /// BSD file flags (`UF_IMMUTABLE` is Finder's "Locked").
        let flags: UInt32

        init?(_ url: URL) {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            stamp = Stamp(st)
            changeSeconds = st.st_ctimespec.tv_sec
            changeNanoseconds = st.st_ctimespec.tv_nsec
            flags = st.st_flags
        }

        /// The same file (volume and inode), whether or not it changed.
        func isSameItem(as other: Snapshot) -> Bool {
            stamp.isSameItem(as: other.stamp)
        }
    }

    /// The item an undo of `change` acts on (a batch's are its files').
    private static func stamp(undoing change: Change) -> Stamp? {
        switch change {
        case .trashed(_, let trashed): return Stamp(trashed)
        case .moved(_, let to), .copied(_, let to), .renamed(_, let to): return Stamp(to)
        case .tagged, .batch: return nil
        }
    }

    /// The item a redo of `change` acts on (a redone copy copies the original as it is then).
    private static func stamp(redoing change: Change) -> Stamp? {
        switch change {
        case .trashed(let original, _): return Stamp(original)
        case .moved(let from, _), .renamed(let from, _): return Stamp(from)
        case .copied, .tagged, .batch: return nil
        }
    }

    /// Throws unless the item at `url` is the one `stamp` describes. Messages say `name`, never a path.
    /// The failures are permanent: that item cannot come back.
    private static func check(_ stamp: Stamp?, at url: URL, name: String? = nil, missing: String, since verb: String) throws {
        guard let stamp else { return }
        let name = name ?? url.lastPathComponent
        guard let now = Stamp(url) else { throw Failure("\(name) \(missing)", permanent: true) }
        if now != stamp {
            throw Failure("\(name) was replaced or edited since it was \(verb): left as it is", permanent: true)
        }
    }

    /// Throws (permanently) when nothing has the name `url` any more, e.g. before tagging it.
    private static func requireItem(_ url: URL) throws {
        guard itemExists(url) else { throw Failure("\(url.lastPathComponent) is no longer there", permanent: true) }
    }

    // MARK: Destinations

    /// Whether moving `url` into `folder` crosses volumes (a copy plus delete rather than a rename).
    /// A folder that does not exist yet is judged by its nearest existing parent.
    public static func crossesVolumes(_ url: URL, _ folder: URL) -> Bool {
        func volume(_ start: URL) -> NSObject? {
            var probe = start.standardizedFileURL
            while true {
                if let id = (try? probe.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject { return id }
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path { return nil }
                probe = parent
            }
        }
        guard !movesByCopying else { return true }
        guard let a = volume(url), let b = volume(folder) else { return false }
        return !a.isEqual(b)
    }

    /// A target is a path (rather than a slot name) when it contains "/" or starts with "~" or ".".
    public static func isPathLike(_ target: String) -> Bool {
        target.contains("/") || target.hasPrefix("~") || target.hasPrefix(".")
    }

    /// A `file.move:` / `file.copy:` / `file.copy_picks:` / `file.copy_filtered:` / `file.move_rejects:` target a binding
    /// may name: a path, `ask`, `last`, a slot of `slots`, or one of the slots 1…9, which the default keys (opt+N,
    /// opt+shift+N) name whether set or not (unset, using one says so). Any other name is a typo of a slot.
    public static func isKnownTarget(_ target: String, slots: [String: String]) -> Bool {
        isPathLike(target) || target == "ask" || target == "last" || slots[target] != nil || numberedSlots.contains(target)
    }

    private static let numberedSlots: Set<String> = Set((1...9).map(String.init))

    /// The folder for a `file.move:` / `file.copy:` target: a slot name (looked up in `slots`) or a path.
    /// `~` expands; relative paths resolve against the image's folder. The result is absolute with every
    /// `.` and `..` resolved. Nil for an unknown slot or an empty target.
    public static func destination(for target: String, slots: [String: String], imageURL: URL) -> URL? {
        let raw: String
        if let slot = slots[target] { raw = slot } else if isPathLike(target) { raw = target } else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL }
        return URL(fileURLWithPath: expanded, isDirectory: true,
                   relativeTo: imageURL.deletingLastPathComponent()).absoluteURL.standardizedFileURL
    }

    /// `folder/name`, or the first free "stem 2.ext", "stem 3.ext", … (Finder's "Keep Both"). A dangling
    /// symbolic link counts as taken. Moves and copies re-check atomically, so this is only a forecast.
    public static func availableURL(for name: String, in folder: URL) -> URL {
        var n = 1
        while true {
            let candidate = numberedURL(name, n, in: folder)
            if !itemExists(candidate) { return candidate }
            n += 1
        }
    }

    /// Stat a file into an `ImageFile` (for files that come back through undo).
    public static func imageFile(at url: URL) -> ImageFile {
        var st = stat()
        let ok = stat(url.path, &st) == 0
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: ok ? Int64(st.st_size) : 0,
                         modified: ok ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : 0,
                         fileID: ok ? UInt64(st.st_ino) : 0)
    }

    // MARK: Finder tags

    /// English Finder label names by label number; the app passes the localized ones.
    public static let englishLabelNames = ["None", "Gray", "Green", "Purple", "Blue", "Yellow", "Red", "Orange"]
    /// `meta.label` colour → Finder label number.
    public static let labelNumbers = ["none": 0, "gray": 1, "green": 2, "purple": 3, "blue": 4, "yellow": 5,
                                      "red": 6, "orange": 7]
    public static let pickTag = "Pick"
    public static let rejectTag = "Reject"

    /// Finder keeps tags in this extended attribute: a binary plist of `"name\n<colour>"` strings.
    static let tagAttribute = "com.apple.metadata:_kMDItemUserTags"
    /// The Finder info, whose flags hold the label number (`NSURLLabelNumberKey`) in bits 1–3 of byte 9.
    static let finderInfoAttribute = "com.apple.FinderInfo"
    private static let tagAttributeName = Array(tagAttribute.utf8)
    private static let finderInfoAttributeName = Array(finderInfoAttribute.utf8)

    /// Tags with their colours (read from the attribute: `URLResourceValues.tagNames` drops colours)
    /// plus the legacy Finder label number.
    public static func tags(of url: URL) -> Tags {
        var tags = Tags()
        for entry in tagEntries(atPath: url.path) ?? [] {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            guard !name.isEmpty, !tags.names.contains(name) else { continue }
            tags.names.append(name)
            if parts.count > 1, let color = Int(parts[1]), color > 0 { tags.colors[name] = color }
        }
        var fresh = url
        fresh.removeAllCachedResourceValues() // URLs cache resource values within a run-loop pass
        tags.label = (try? fresh.resourceValues(forKeys: [.labelNumberKey]))?.labelNumber ?? 0
        return tags
    }

    /// The raw entries of the tag attribute (`"name\n<colour>"`, or a bare name); nil when the file has none. One
    /// `getxattr` into a stack buffer: an untagged file costs a single failed call.
    static func tagEntries(atPath path: String) -> [String]? {
        let data: Data? = withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 8) { buffer in
            let size = getxattr(path, tagAttribute, buffer.baseAddress, buffer.count, 0, 0)
            if size >= 0 { return Data(bytes: buffer.baseAddress!, count: size) }
            guard errno == ERANGE else { return nil }
            // Larger than the buffer (hundreds of tags): ask for the size, then read it.
            let needed = getxattr(path, tagAttribute, nil, 0, 0, 0)
            guard needed > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: needed)
            guard getxattr(path, tagAttribute, &bytes, needed, 0, 0) == needed else { return nil }
            return Data(bytes)
        }
        guard let data, !data.isEmpty else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
    }

    /// Finder's label number of the item at `path` (1–7; 0: none), from its Finder info: what `NSURLLabelNumberKey`
    /// reads and writes, and all a label set that way carries (another app's, or one from an older system).
    static func finderLabel(atPath path: String) -> Int {
        var info: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        let size = withUnsafeMutableBytes(of: &info) {
            getxattr(path, finderInfoAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard size == MemoryLayout.size(ofValue: info) else { return 0 }
        return withUnsafeBytes(of: &info) { Int($0[9] >> 1) & 7 }
    }

    /// What the folder-wide read takes from the attributes of the item at `path`: the tag attribute's entries (nil:
    /// none) and Finder's label number (0: none). One `listxattr` says which of the two it has, and most files have
    /// neither. On a file with other attributes (`com.apple.provenance`, which macOS gives most files now) a `getxattr`
    /// of one it lacks costs five times a `listxattr` (5,000 such files: 23 → 4 ms on APFS, macOS 26); on a file
    /// without any, the same. nil: no item is there.
    static func tagAttributes(atPath path: String) -> (entries: [String]?, label: Int)? {
        var isGone = false
        // nil: more names than the buffer holds, and both are read.
        let has: (tags: Bool, info: Bool)? = withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 8) { buffer in
            let size = listxattr(path, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, 0)
            guard size >= 0 else {
                isGone = errno == ENOENT
                return errno == ERANGE ? nil : (false, false)  // gone, or a volume without them
            }
            var has = (tags: false, info: false)
            var start = 0
            for end in 0..<size where buffer[end] == 0 {
                let name = UnsafeRawBufferPointer(rebasing: buffer[start..<end])
                if same(name, tagAttributeName) {
                    has.tags = true
                } else if same(name, finderInfoAttributeName) {
                    has.info = true
                }
                start = end + 1
            }
            return has
        }
        guard !isGone else { return nil }
        let (tags, info) = has ?? (true, true)
        return (tags ? tagEntries(atPath: path) : nil, info ? finderLabel(atPath: path) : 0)
    }

    /// The attribute name `listxattr` listed is `wanted`.
    private static func same(_ name: UnsafeRawBufferPointer, _ wanted: [UInt8]) -> Bool {
        name.count == wanted.count
            && wanted.withUnsafeBytes { memcmp(name.baseAddress!, $0.baseAddress!, name.count) == 0 }
    }

    /// Whether the item at `url` carries the tag "Pick" (`meta.flag:pick`).
    public static func isPicked(_ url: URL) -> Bool {
        tagEntries(atPath: url.path).map { marks(ofTags: $0, star: "★").pick } ?? false
    }

    /// Whether the item at `url` carries the tag "Reject" (`meta.flag:reject`): one `getxattr`.
    public static func isRejected(_ url: URL) -> Bool {
        tagEntries(atPath: url.path).map { marks(ofTags: $0, star: "★").reject } ?? false
    }

    /// What the cull counter and the filter read in tag names (`"name"`, or an attribute entry `"name\n<colour>"`): the
    /// tags "Pick" and "Reject", a rating of 1–5 stars spelled with `star` (or ★, the default star), and the colours of
    /// the entries (a name alone has none: `marks(of:star:)` reads the colours of `tags(of:)`). The attribute's entries
    /// decode to bridged strings, on which the first and last UTF-16 units, equality and prefix tests are cheap and
    /// splitting at the newline is not.
    public static func marks(ofTags tags: [String], star: Character) -> CullMarks {
        var marks = CullMarks()
        for entry in tags {
            switch entry.utf16.first {
            case 0x50 where entry == pickTag || entry.hasPrefix(pickEntryPrefix):  // P
                marks.pick = true
            case 0x52 where entry == rejectTag || entry.hasPrefix(rejectEntryPrefix):  // R
                marks.reject = true
            default:
                if marks.rating == 0 { marks.rating = rating(ofTag: entry, star: star) }
            }
            marks.labels.formUnion(color(ofEntry: entry))
        }
        return marks
    }

    /// `marks(ofTags:star:)` of tags as `tags(of:)` reads them and the actions write them: the names, with the colours
    /// apart, and the label number's colour, as the folder-wide read counts it (`marks(of:star:)`).
    public static func marks(of tags: Tags, star: Character) -> CullMarks {
        var marks = Self.marks(ofTags: tags.names, star: star)
        for name in tags.names {
            if let color = tags.colors[name] { marks.labels.formUnion(ColorLabels(number: color)) }
        }
        marks.labels.formUnion(ColorLabels(number: tags.label))
        return marks
    }

    /// The colour of an attribute entry `"name\n<colour>"` (Finder's label numbers 1–7): none for a bare name, a tag
    /// without one (`"Pick\n0"`) or an entry without a name (which `tags(of:)` skips). The last two UTF-16 units.
    static func color(ofEntry entry: String) -> ColorLabels {
        let units = entry.utf16
        guard let last = units.last, last >= 0x31, last <= 0x37,
              let newline = units.index(units.endIndex, offsetBy: -2, limitedBy: units.startIndex),
              newline > units.startIndex, units[newline] == 0x0A else { return [] }
        return ColorLabels(number: Int(last) - 0x30)
    }

    private static let pickEntryPrefix = pickTag + "\n"
    private static let rejectEntryPrefix = rejectTag + "\n"

    /// The stars of a rating tag (`"★★★"`, or the entry `"★★★\n0"`): 1–5 copies of `star`, or of ★; 0 for any other.
    static func rating(ofTag entry: String, star: Character) -> Int {
        // One UTF-16 unit rules out the other tags (words, mostly): cheap on a bridged string, where `first` is not.
        guard let unit = entry.utf16.first, unit == star.utf16.first || unit == 0x2605,
              let first = entry.first, first == star || first == "★" else { return 0 }
        var count = 0
        for character in entry {
            if character == "\n" { break }
            guard character == first, count < 5 else { return 0 }
            count += 1
        }
        return count
    }

    /// The marks of each of `files` (`marks(ofTags:star:)`, with the colour of Finder's label number, which a label set
    /// through `NSURLLabelNumberKey` alone carries): a list of each file's attributes, and a read of those it has
    /// (`tagAttributes(atPath:)`), four files at a time (more lanes only contend in the file system). Thread-safe; slow
    /// on a large folder (≈ 1–4 µs per file), so never call it on the main thread. `sidecars` (`[rating] xmp`, #108): a
    /// camera RAW's rating in its XMP sidecar too, a RAW+JPEG pair's its RAW's (`XMPSidecar.subject(of:)`,
    /// `rating(for:)`: one `open` for a RAW without one). `place`: where a rename (#125) may have taken a listed file
    /// meanwhile, asked only for one that is gone (or a RAW without a sidecar).
    public static func marks(of files: [ImageFile], star: Character, sidecars: Bool = false,
                             place: @Sendable (URL) -> URL = { $0 }) -> [CullMarks] {
        guard !files.isEmpty else { return [] }
        let marks = UnsafeMutableBufferPointer<CullMarks>.allocate(capacity: files.count)
        marks.initialize(repeating: CullMarks())
        defer { marks.deallocate() }
        /// What `read` finds of the file listed at `url`, wherever a rename takes it.
        func reading<T>(_ url: URL, _ read: (URL) -> T?) -> T? {
            var at = url
            while true {
                if let found = read(at) { return found }
                let now = place(url)
                if now == at { return nil }
                at = now
            }
        }
        let lanes = min(4, files.count)
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            for i in files.count * lane / lanes ..< files.count * (lane + 1) / lanes {
                if let (tags, label) = reading(files[i].url, { tagAttributes(atPath: $0.path) }) {
                    if let tags { marks[i] = self.marks(ofTags: tags, star: star) }
                    if label != 0 { marks[i].labels.formUnion(ColorLabels(number: label)) }
                }
                if sidecars, let raw = XMPSidecar.subject(of: files[i]), let stars = reading(raw, XMPSidecar.rating(for:)) {
                    marks[i].fileRating = Int8(stars)
                    marks[i].fromSidecar = true
                }
            }
        }
        return Array(marks)
    }

    /// The picks of `listing`, with its rejects, ratings and colours (`star`: `[rating] star`) for the cull counter and
    /// the filter. A file of the folder's previous read (`previous`, as listed then; `known`: what is known of those files
    /// now) keeps what is known of it while its size, modification time and inode are the same (writing a tag changes
    /// none of them). The others are read (`marks(of:star:)`): new files, files another app rewrote (an editor's save can
    /// drop the tags) and the `unknown` ones (a file moved out of the folder may come back), so a new listing of the
    /// folder reads only what changed. One that cannot be found then keeps what is known too. `sidecars`: the camera RAWs'
    /// XMP sidecar ratings too (`[rating] xmp`, #108); `place` as in `marks(of:star:sidecars:place:)`. Thread-safe; call it
    /// off the main thread.
    public static func readPicks(of listing: [ImageFile], previous: [ImageFile] = [], known: PickSet = PickSet(),
                                 unknown: Set<URL> = [], star: String = "★", sidecars: Bool = false,
                                 place: @Sendable (URL) -> URL = { $0 }) -> PicksRead {
        var found: [(file: ImageFile, marks: CullMarks)] = []
        var unread: [ImageFile] = []
        if previous.isEmpty {
            unread = listing
        } else {
            var before = [URL: ImageFile](minimumCapacity: previous.count)
            for file in previous { before[file.url] = file }
            for file in listing {
                if let old = before[file.url], old.byteSize == file.byteSize, old.modified == file.modified,
                   old.fileID == file.fileID, !unknown.contains(file.url) {
                    let marks = known.marks(of: file)
                    if !marks.isEmpty { found.append((file, marks)) }
                } else {
                    unread.append(file)
                }
            }
        }
        let read = Self.marks(of: unread, star: star.first ?? "★", sidecars: sidecars, place: place)
        for (file, marks) in zip(unread, read) {
            guard marks.isEmpty else { found.append((file, marks)); continue }
            // None on a file that is not there now (its share hung up right after a rename, #125) says nothing of it.
            let before = known.marks(of: file)
            if !before.isEmpty, access(place(file.url).path, F_OK) != 0 { found.append((file, before)) }
        }
        return PicksRead(marks: PickSet(read: found), listing: listing, read: unread.count)
    }

    /// Write the tag attribute the way Finder does (so colour tags show their colour), then the label number, unless the file
    /// has it (`label` false).
    static func write(_ tags: Tags, to url: URL, label: Bool = true) throws {
        beforeTagging?(url)
        let path = url.path
        if tags.names.isEmpty {
            if removexattr(path, tagAttribute, 0) != 0, errno != ENOATTR {
                throw Failure("Cannot tag \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
        } else {
            let entries = tags.names.map { "\($0)\n\(tags.colors[$0] ?? 0)" }
            let data: Data
            do {
                data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
            } catch {
                throw Failure("Cannot tag \(url.lastPathComponent): \(reason(error))")
            }
            let result = data.withUnsafeBytes { setxattr(path, tagAttribute, $0.baseAddress, data.count, 0, 0) }
            if result != 0 { throw Failure("Cannot tag \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        }
        guard label else { return }
        beforeTagging?(url)
        do {
            try (url as NSURL).setResourceValue(tags.label, forKey: .labelNumberKey)
        } catch {
            throw Failure("Cannot label \(url.lastPathComponent): \(reason(error))")
        }
    }

    /// Rating `stars` (0 clears) as one tag of that many `star` characters, replacing any previous rating tag.
    public static func rating(_ stars: Int, star: String, in tags: Tags) -> Tags {
        var out = tags
        out.names.removeAll { isRatingTag($0, star: star) }
        if stars > 0 { out.names.append(String(repeating: star, count: stars)) }
        return out
    }

    /// The rating stored in `tags` (0 when none).
    public static func rating(of tags: Tags, star: String) -> Int {
        tags.names.first { isRatingTag($0, star: star) }?.count ?? 0
    }

    static func isRatingTag(_ name: String, star: String) -> Bool {
        !name.isEmpty && (name.allSatisfy { String($0) == star } || name.allSatisfy { $0 == "★" })
    }

    /// Colour label (`none` clears), as the label number plus the (localized) colour tag name.
    public static func label(_ color: String, in tags: Tags, labelNames: [String] = englishLabelNames) -> Tags {
        var out = tags
        let colorNames = Set((labelNames.dropFirst() + englishLabelNames.dropFirst()).map { $0.lowercased() })
        out.names.removeAll { colorNames.contains($0.lowercased()) }
        out.colors = out.colors.filter { out.names.contains($0.key) }
        let number = labelNumbers[color] ?? 0
        if number > 0 {
            let name = number < labelNames.count ? labelNames[number] : englishLabelNames[number]
            out.names.append(name)
            out.colors[name] = number
        }
        out.label = number
        return out
    }

    /// `pick` / `reject` as the tags "Pick" / "Reject" (mutually exclusive); `none` clears both.
    public static func flag(_ flag: String, in tags: Tags) -> Tags {
        var out = tags
        out.names.removeAll { $0 == pickTag || $0 == rejectTag }
        if flag == "pick" { out.names.append(pickTag) }
        if flag == "reject" { out.names.append(rejectTag) }
        return out
    }

    // MARK: exec templates

    /// `exec:` placeholders and the environment variables that carry their values.
    public static let execVariables: [String: String] = [
        "path": "PEEKABOO_PATH", "dir": "PEEKABOO_DIR", "name": "PEEKABOO_NAME", "stem": "PEEKABOO_STEM",
        "ext": "PEEKABOO_EXT", "index": "PEEKABOO_INDEX", "count": "PEEKABOO_COUNT",
    ]

    /// POSIX shell single-quoting: `it's` → `'it'\''s'`.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The values of the placeholders for the image `file` (the `index`-th, 0-based, of `count`), keyed by
    /// environment variable: `PEEKABOO_PATH`, `_DIR`, `_NAME`, `_STEM`, `_EXT`, `_INDEX` (1-based), `_COUNT`.
    public static func execEnvironment(file: URL, index: Int, count: Int) -> [String: String] {
        let name = file.lastPathComponent
        return [
            "PEEKABOO_PATH": file.path, "PEEKABOO_DIR": file.deletingLastPathComponent().path, "PEEKABOO_NAME": name,
            "PEEKABOO_STEM": (name as NSString).deletingPathExtension, "PEEKABOO_EXT": file.pathExtension,
            "PEEKABOO_INDEX": String(index + 1), "PEEKABOO_COUNT": String(count),
        ]
    }

    /// The placeholders whose values are digits only, so they may stand bare in `$((…))`.
    private static let numericExecVariables: Set<String> = ["PEEKABOO_INDEX", "PEEKABOO_COUNT"]

    /// The shell command for an `exec:` template: each placeholder becomes a reference to its environment
    /// variable, quoted for where it stands — `"${PEEKABOO_PATH}"` in plain text, `${PEEKABOO_PATH}` inside
    /// `"…"`, `'"${PEEKABOO_PATH}"'` inside `'…'`, `'"${PEEKABOO_PATH}"$'` inside bash's `$'…'` — so a value is
    /// always exactly one word and is never parsed as shell code. In `$((…))`, where quotes are a syntax error,
    /// `{index}` and `{count}` (digits only) stand bare and the others stay quoted, so the shell refuses them
    /// rather than evaluate file names as arithmetic. No file-derived text goes into the command: run it with
    /// `execEnvironment(…)`. `\{path}` and `${path}` are left alone.
    public static func execCommand(_ template: String) -> String {
        enum Context: Equatable {
            case plain, single, double, backtick, command(depth: Int)
            /// bash's `$'…'`: `\` escapes the next character, `'` ends it.
            case ansi
            /// `$((…))`; `depth` counts the parentheses open inside it.
            case arithmetic(depth: Int)
        }
        let chars = Array(template)
        var stack: [Context] = [.plain]
        var out = ""
        var i = 0
        /// At the "(" after a "$": `$((` opens an arithmetic expansion, `$(` a command substitution.
        func openSubstitution() {
            if i + 1 < chars.count, chars[i + 1] == "(" {
                out += "(("
                i += 2
                stack.append(.arithmetic(depth: 0))
            } else {
                out.append("(")
                i += 1
                stack.append(.command(depth: 0))
            }
        }
        while i < chars.count {
            let c = chars[i]
            let context = stack[stack.count - 1]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c == "{", i == 0 || chars[i - 1] != "$", let close = chars[i...].firstIndex(of: "}"),
               let variable = execVariables[String(chars[(i + 1)..<close])] {
                switch context {
                case .single: out += "'\"${\(variable)}\"'"
                case .ansi: out += "'\"${\(variable)}\"$'"
                case .double: out += "${\(variable)}"
                case .arithmetic where numericExecVariables.contains(variable): out += "${\(variable)}"
                default: out += "\"${\(variable)}\""
                }
                i = close + 1
                continue
            }
            out.append(c)
            i += 1
            switch context {
            case .single:
                if c == "'" { stack.removeLast() }
            case .ansi:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "'" {
                    stack.removeLast()
                }
            case .double:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "\"" {
                    stack.removeLast()
                } else if c == "$", next == "(" {
                    openSubstitution()
                } else if c == "`" {
                    stack.append(.backtick)
                }
            case .plain, .backtick, .command, .arithmetic:
                if c == "\\", let next {
                    out.append(next)
                    i += 1
                } else if c == "'" {
                    stack.append(.single)
                } else if c == "\"" {
                    stack.append(.double)
                } else if c == "$", next == "'" {
                    out.append("'")
                    i += 1
                    stack.append(.ansi)
                } else if c == "$", next == "(" {
                    openSubstitution()
                } else if c == "`" {
                    if context == .backtick { stack.removeLast() } else { stack.append(.backtick) }
                } else if case .command(let depth) = context, c == "(" || c == ")" {
                    stack.removeLast()
                    if c == "(" { stack.append(.command(depth: depth + 1)) }
                    else if depth > 0 { stack.append(.command(depth: depth - 1)) }
                } else if case .arithmetic(let depth) = context {
                    if c == "(" || c == ")" { stack.removeLast() }
                    if c == "(" {
                        stack.append(.arithmetic(depth: depth + 1))
                    } else if c == ")", depth > 0 {
                        stack.append(.arithmetic(depth: depth - 1))
                    } else if c == ")", next == ")" {
                        out.append(")")
                        i += 1
                    }
                    // Here `#` separates a base from its digits (16#ff); it never starts a comment.
                } else if c == "#", i == 1 || " \t\n;&|(".contains(chars[i - 2]) {
                    // A comment runs to the end of the line.
                    while i < chars.count, chars[i] != "\n" {
                        out.append(chars[i])
                        i += 1
                    }
                }
            }
        }
        return out
    }

    /// Run `command` with `/bin/sh -c` on a background queue; stdout is discarded. `environment` is added
    /// to the app's environment. `completion` gets the exit status and the tail of stderr, on an arbitrary queue.
    public static func run(_ command: String, environment: [String: String] = [:],
                           completion: (@Sendable (Int32, String) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, stderr) = runAndWait(command, environment: environment)
            completion?(status, stderr)
        }
    }

    /// Run `command` with `/bin/sh -c` on the calling thread, as `run` does, and return its exit status (-1: it could not
    /// start) and the tail of its stderr. The shell and what it starts run at `qos` (a `Process` does not inherit the
    /// calling queue's); `started` gets the process once it runs, e.g. to `terminate` it.
    static func runAndWait(_ command: String, environment: [String: String], qos: QualityOfService = .default,
                           started: (Process) -> Void = { _ in }) -> (status: Int32, stderr: String) {
        let process = Process()
        process.qualityOfService = qos
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return (-1, "\(error)")
        }
        started(process)
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: stderr.suffix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Stop a command `runAndWait` started, and everything it started: SIGTERM to its process group (a `Process` leads
    /// its own), so that `sh -c 'a; b'` ends with its children, not after them. Call it only while `runAndWait` still waits
    /// for it (the group then still exists: its pid names no other process).
    public static func terminate(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        killpg(pid, SIGTERM)
    }

    /// What `execAll` did.
    public struct ExecBatch: Equatable, Sendable {
        /// Files the command ran on and exited 0.
        public var succeeded = 0
        /// Why each other run failed, e.g. `IMG_0042.jpg: exit status 1` or `IMG_0042.jpg: sips: Error 13`.
        public var failures: [String] = []
        /// Files not reached because `stop` said so (Esc).
        public var stopped = 0

        public init() {}
    }

    /// Run an `exec:` template on each of `files`, one after another on the calling thread (run it off the main thread),
    /// each waited for and run at utility QoS, so that its reads and writes yield to the viewer's decodes: `{index}` is its
    /// place among them (1-based) and `{count}` their number, so that `exec:sips -Z 2048 {path} --out
    /// ~/Desktop/{index}-{name}` numbers the outputs (#124). `stop` is asked before each file; `running` gets each command's
    /// process while it runs and nil after it, so that a stop can `terminate` it (a command that failed once `stop` said
    /// so counts as stopped); `progress` gets the number of files done after each one.
    public static func execAll(_ template: String, files: [URL], stop: () -> Bool = { false },
                               running: (Process?) -> Void = { _ in },
                               progress: (Int) -> Void = { _ in }) -> ExecBatch {
        let command = execCommand(template)
        var result = ExecBatch()
        for (i, file) in files.enumerated() {
            if stop() {
                result.stopped = files.count - i
                break
            }
            let (status, stderr) = runAndWait(command, environment: execEnvironment(file: file, index: i, count: files.count),
                                              qos: .utility, started: running)
            running(nil)
            if status != 0, stop() {
                result.stopped = files.count - i
                break
            }
            if status == 0 {
                result.succeeded += 1
            } else {
                result.failures.append("\(file.lastPathComponent): \(stderr.isEmpty ? "exit status \(status)" : stderr)")
            }
            progress(i + 1)
        }
        return result
    }

    /// Run an `exec:` template for the image `file` (the `index`-th, 0-based, of `count`): the command
    /// from `execCommand`, the values in the environment. Returns the command (for logs: it holds no file names).
    @discardableResult
    public static func runExec(_ template: String, file: URL, index: Int, count: Int,
                               completion: (@Sendable (Int32, String) -> Void)? = nil) -> String {
        let command = execCommand(template)
        run(command, environment: execEnvironment(file: file, index: index, count: count), completion: completion)
        return command
    }
}
