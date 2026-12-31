import AppKit
import ImageIO
import os
import PeekabooCore
import PeekabooRender
import UniformTypeIdentifiers

/// What a file action did to the browsing set, so the viewer can update its list.
enum FileActionOutcome: Equatable {
    case unchanged
    /// The file left the browsing set (trashed, moved away, deleted).
    case removed(ImageFile)
    /// Undo brought a file back to its original location.
    case restored(ImageFile)
    /// Metadata changed (tags, rating): refresh the HUD. `marks`: the flags and rating the file carries now, for the
    /// picks and the cull counter (nil when not known).
    case changed(ImageFile, marks: CullMarks?)
    /// A batch takes these files out of the browsing set as it begins (every reject trashed or moved, the redo of such a
    /// batch): they leave it at once, in one change of the set.
    case removedAll([ImageFile])
    /// A batch of many files ended (its undo and redo included): the folder is listed again, which brings back what it
    /// left in place or put back, and the rescans it held go on. Those files, as named now: a set of several looks at
    /// the ones it opened on their own (#91), which no folder listing shows.
    case batchEnded([URL])
    /// The photos of these names were rated, labelled or flagged by one action (#115; its undo and redo included), or have the
    /// marks already: their tags are read again, all in one go. By name, so that the main thread hashes none of their URLs;
    /// another photo of one of the names is only read again too.
    case marked(Set<String>)
    /// Files were renamed (#125; their undo and redo included): the photos keep their marks and what is decoded of them
    /// under the new names, and the folder is listed again (the photo on screen stays on screen).
    case renamed(Renames)
    /// The file of a photo took its rotation on screen (#126), or an undo gave it back: the same picture, turned otherwise.
    case turned(FileOperations.Turned)
}

/// Photos renamed (#125), as they now stand on disk, made where the renames ran (a batch's off the main thread): the main
/// thread's turn that takes them hashes no name it could be handed.
struct Renames: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let from: URL, fromName: String
        let to: URL, toName: String
    }

    let files: [File]
    /// Old URL to new, for the listing that follows (`ImagePipeline.setFiles(renamed:)`).
    let map: [URL: URL]
    /// New URL to old, for the capture times (`ImagePipeline.followRenames`).
    let old: [URL: URL]

    /// `photos`: the URL each left and the one it has now (its companions are not told).
    init(_ photos: [(from: URL, to: URL)]) {
        var files: [File] = [], map: [URL: URL] = [:], old: [URL: URL] = [:]
        files.reserveCapacity(photos.count)
        map.reserveCapacity(photos.count)
        old.reserveCapacity(photos.count)
        for (from, to) in photos {
            var fromName = from.lastPathComponent, toName = to.lastPathComponent
            fromName.makeContiguousUTF8()
            toName.makeContiguousUTF8()
            files.append(File(from: from, fromName: fromName, to: to, toName: toName))
            map[from] = to
            old[to] = from
        }
        self.files = files
        self.map = map
        self.old = old
    }

    var isEmpty: Bool { files.isEmpty }
    var count: Int { files.count }
}

struct FileActionResult: Equatable {
    var outcome: FileActionOutcome = .unchanged
    /// Short confirmation for the toast, e.g. "Moved to Trash · ⌘Z".
    var toast: String?
    /// How long the toast stays (nil: the usual 1.2 s); longer for a summary worth reading.
    var toastSeconds: Double?
    /// The toast reports work running in the background: `.start` begins a run of progress toasts, and each `.update`
    /// shows only while the one before it is still on screen, so it never covers what the user did meanwhile.
    var progress: ProgressToast?
    /// The folders a move, a copy or an export put its files into: a folder opened with its subfolders leaves each out
    /// (#120) when the move or the folder panel made it, or when it held none of the tree's photos, so that a file moved
    /// there leaves the set and a copy never joins it.
    var destinations: [Destination] = []
    /// How it ended: what a command of another app is told (#134), and whether the undos that wait (#125) go too. The
    /// viewer shows the toast either way.
    var ending = Ending.done
    /// It is done, and changed files in these folders (#217): a listing under way may have read them before that.
    var changed: ChangedFolders?
    /// Nothing came of a copy, a move, a trash or a rename, late: what came after it. What waits in line for the change itself,
    /// or for what was before it, goes, with all behind that (#229). nil: `failed` says whether all goes, as for an undo.
    var endsUndos: FileOperations.Since?
    /// Of an operation that was passed over (`FileActions.passOver`): the folders that changed may have been listed with one of
    /// its photos halfway there. Until they are listed again, that one may lack its RAW or a sidecar.
    var listedHalfway: PhotosOnTheWay?

    /// `failed`: nothing came of it, refused or failed. `dismissed`: nor here: the user said no, or closed the picker.
    /// `incomplete`: an error for a command, but no reason to drop the undos that wait: a part of it failed or was stopped,
    /// what no undo waits for failed later (the copy of a photo without companions, an app that opens nothing), or it is an
    /// undo that has to wait or finds nothing.
    enum Ending {
        case done, incomplete, failed, dismissed

        /// A command is answered with an error, the toast's text.
        var isError: Bool { self == .incomplete || self == .failed }
    }

    /// Nothing came of it.
    var failed: Bool { ending == .failed || ending == .dismissed }

    static func failed(_ toast: String, _ ending: Ending = .failed, seconds: Double? = nil) -> FileActionResult {
        FileActionResult(toast: toast, toastSeconds: seconds, ending: ending)
    }

    static let dismissed = FileActionResult(ending: .dismissed)

    enum ProgressToast { case start, update }

    struct Destination: Equatable {
        let folder: URL
        /// It made the folder (which was not there), or the folder panel's New Folder did.
        let made: Bool
    }
}

/// The folders a file operation takes photos from, brings them to or renames them in (#217), by their paths.
final class ChangedFolders: Equatable, @unchecked Sendable {
    private let folders: () -> Set<URL>
    /// Its operation runs off the main thread, which alone asks the disks for them: one may not answer (a share that hangs).
    private let isElsewhere: Bool
    /// Held for as long as it takes to read or write what follows, never while a disk is asked.
    private let lock = NSLock()
    /// Those it only copies photos from: nothing changes there, but `others` knows them. Let go of once called, with the thousands
    /// of photos it may hold.
    private var sources: (() -> Set<URL>)?
    private var names: Set<String>?
    private var found: Set<String> = []
    private var isFound = false
    /// Of each folder, the sources' too, by the path the operation has for it: all its paths, none until they are looked up.
    private var aliases: [String: Set<String>] = [:]
    /// By each of these paths: the folders it leads to, by the paths the operation has for them.
    private var owners: [String: [URL]] = [:]
    /// Tests: runs as a folder is about to be looked up, on that thread (stands in for a share that does not answer).
    nonisolated(unsafe) static var whileLookingUp: ((URL) -> Void)?

    /// `elsewhere`: of an operation that runs off the main thread, on which it calls `lookUp`.
    init(elsewhere: Bool = false, copiedFrom sources: (() -> Set<URL>)? = nil, _ folders: @escaping () -> Set<URL>) {
        (self.folders, self.sources, isElsewhere) = (folders, sources, elsewhere)
    }

    /// Their resolved paths (`BrowseSet.resolvedPaths`); of one that is not there yet, by its parent's. Looked up when first
    /// asked for; of an operation that runs elsewhere, what its thread knows by now, and their names.
    var paths: Set<String> {
        let (known, isKnown) = lock.withLock { (found, isFound) }
        if isKnown { return known }
        guard !isElsewhere else { return known.union(named) }
        lookUp()
        return lock.withLock { found }
    }

    /// Look them up: file-system access, and thousands of names for a batch.
    func lookUp() {
        guard !lock.withLock({ isFound }) else { return }
        let named = named, folders = folders()
        var from = lock.withLock { self.sources }
        let sources = from?().subtracting(folders) ?? []
        lock.withLock { self.sources = nil }
        from = nil
        lock.withLock {
            found.formUnion(named)
            for folder in folders.union(sources) where aliases[folder.path] == nil { aliases[folder.path] = [] }
        }
        func lookUp(_ folder: URL) -> Set<String> {
            let paths = Self.paths(of: folder)
            lock.withLock {
                aliases[folder.path] = paths
                for path in paths { owners[path, default: []].append(folder) }
            }
            return paths
        }
        for folder in folders {
            let paths = lookUp(folder)
            lock.withLock { found.formUnion(paths) }
        }
        for folder in sources { _ = lookUp(folder) }
        lock.withLock { isFound = true }
    }

    private var named: Set<String> {
        if let names = lock.withLock({ names }) { return names }
        let made = Set(folders().map(\.path))
        lock.withLock { names = made }
        return made
    }

    /// By its parent's paths too: `folder` may be a link itself, or not be there yet. Nor may its parent be, and so on.
    private static func paths(of folder: URL) -> Set<String> {
        whileLookingUp?(folder)
        var paths = Set(BrowseSet.resolvedPaths(folder)), parent = folder, below = ""
        repeat {
            let up = parent.deletingLastPathComponent()
            guard up.path.utf8.count < parent.path.utf8.count else { break }  // `/`; or `..`, which it does not take off
            below = "/" + parent.lastPathComponent + below
            parent = up
            paths.formUnion(BrowseSet.resolvedPaths(parent).map { ($0 == "/" ? "" : $0) + below })
        } while access(parent.path, F_OK) != 0
        return paths
    }

    /// Whether `folder` is one of them; `byName`: going by its name alone, its disk is not asked.
    func has(_ folder: URL, byName: Bool = false) -> Bool {
        let paths = paths
        return paths.contains(folder.path) || (!byName && !paths.isDisjoint(with: Self.paths(of: folder)))
    }

    /// `folder`, one of them or of the sources, by the other paths that the operation has for it (a link, another letter case).
    /// None before its thread has begun, which has no photo halfway then. Asks the disk of `folder`, but not for one that the
    /// operation has by this path too.
    func others(for folder: URL) -> Set<URL> {
        if !isElsewhere { lookUp() }
        let (isBegun, known) = lock.withLock { (!aliases.isEmpty, aliases[folder.path]) }
        guard isBegun else { return [] }
        let paths = known ?? Self.paths(of: folder)
        return Set(lock.withLock { paths.flatMap { owners[$0] ?? [] } }).filter { $0.path != folder.path }
    }

    static func == (a: ChangedFolders, b: ChangedFolders) -> Bool { a === b }
}

/// The photos that an operation copies, moves, trashes or puts back, in the order it does them: which of them a file belongs
/// to. By URL and by file ID, no disk is asked. Made when it is first asked, on any thread: thousands for a batch, whose own
/// thread asks first.
final class PhotosOnTheWay: Equatable, @unchecked Sendable {
    struct Photo {
        /// Its files, its own first and its companions' too, where they are before and after it.
        let files: [URL]
        /// They go from there: it is not only copied, nor renamed.
        let leaves: Bool
        /// Where it comes to, unless that name is taken: it gets a number then, and its companions with it.
        let to: URL?
        /// Its own file's ID (0: not known).
        let fileID: UInt64

        init(files: [URL], leaves: Bool, to: URL?, fileID: UInt64) {
            (self.files, self.leaves, self.to, self.fileID) = (files, leaves, to, fileID)
        }

        /// `file`, which comes to the folder `to` (nil: to none), and goes from its own (`leaves`).
        init(_ file: ImageFile, leaves: Bool = false, to: URL?) {
            self.init(files: [file.url] + file.companionURLs, leaves: leaves,
                      to: to?.appendingPathComponent(file.name, isDirectory: false),  // or it asks the disk
                      fileID: file.fileID)
        }
    }

    /// One of their files is inside one of `folders`, before or after it.
    func isAny(in folders: [URL]) -> Bool { photos().contains { ($0.files + [$0.to].compactMap { $0 }).contains { $0.isIn(folders) } } }

    private struct Found {
        /// Of each photo: whether its files leave.
        var leaves: [Bool] = []
        /// `coming`: the paths they come to, and `parting`: those of photos with a RAW or a sidecar alone. Several may come by one
        /// name (a batch from two folders): the last one counts.
        var files: [URL: Int] = [:], coming: [String: Int] = [:], parting: [String: Int] = [:]
        var ids: [UInt64: (photo: Int, name: String)] = [:]
        /// The stems of all their names (`name`): a photo that shares a file with one of these has one of them.
        var names: Set<String> = []
    }

    /// The main thread may wait for it: a lock that lends its priority.
    private let found = OSAllocatedUnfairLock<Found?>(uncheckedState: nil)
    private let photos: () -> [Photo]

    init(_ photos: @escaping () -> [Photo]) { self.photos = photos }

    static func == (a: PhotosOnTheWay, b: PhotosOnTheWay) -> Bool { a === b }

    func find() { _ = found.withLockUnchecked { Self.find(&$0, photos) } }

    private static func find(_ found: inout Found?, _ photos: () -> [Photo]) -> Found {
        if let found { return found }
        var made = Found()
        for (k, photo) in photos().enumerated() {
            let kind = photo.files.first?.pathExtension, hasCompanions = photo.files.contains { $0.pathExtension != kind }
            made.leaves.append(photo.leaves)
            for url in photo.files {
                made.files[url] = k
                made.names.insert(stem(of: url.lastPathComponent))
            }
            if let to = photo.to {
                let stem = to.deletingPathExtension().path
                for url in photo.files {
                    let path = stem + "." + url.pathExtension
                    made.coming[path] = k
                    if hasCompanions { made.parting[path] = k }
                }
                made.names.insert(Self.stem(of: to.lastPathComponent))
            }
            if photo.fileID != 0, let own = photo.files.first { made.ids[photo.fileID] = (k, own.lastPathComponent) }
        }
        found = made
        return made
    }

    /// `name` without the extension: what a photo and its companions share.
    private static func stem(of name: String) -> String {
        name.utf8.lastIndex(of: UInt8(ascii: ".")).map { String(name[..<$0]) } ?? name
    }

    /// `stem` without the number that a taken name got: `IMG_0042` of `IMG_0042 2`; nil when it has none.
    private static func unnumbered(_ stem: String) -> String? {
        guard let space = stem.utf8.lastIndex(of: UInt8(ascii: " ")),
              stem.utf8[space...].dropFirst().allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            return nil
        }
        return String(stem[..<space])
    }

    /// The place in the order of the photo that the file at `url` is of: it is one of its files, by the names they have, or has
    /// the name of one that comes there. The last one, when several come by one name. `parted`: only where it may be without its
    /// RAW or a sidecar, or is a moment later: it goes from there, or comes there with them.
    func photo(at url: URL, parted: Bool = false) -> Int? {
        found.withLockUnchecked {
            let found = Self.find(&$0, photos), path = url.path, comes = parted ? found.parting : found.coming
            var there = found.files[url], coming = comes[path]
            if there == nil, coming == nil, let stem = Self.unnumbered(Self.stem(of: path)) {
                coming = comes[stem + "." + url.pathExtension]
            }
            if parted { there = there.flatMap { found.leaves[$0] ? $0 : nil } }
            return [there, coming].compactMap { $0 }.max()
        }
    }

    /// The same of `file`, its RAW and its sidecars. It may have been opened by another path (a link to its folder): then it is
    /// known where it is now, but not where it comes to (`respelled`). Most of thousands are none of these, which their names
    /// tell, for a thirtieth of what their URLs cost.
    func photo(of file: ImageFile, parted: Bool = false) -> Int? {
        let name = Self.stem(of: file.name)
        let (isNamed, same) = found.withLockUnchecked {
            let found = Self.find(&$0, photos)
            let isNamed = Self.isNamed(name, in: found)
            guard let same = found.ids[file.fileID], same.name == file.name, !parted || found.leaves[same.photo] else {
                return (isNamed, nil as Int?)
            }
            return (isNamed, same.photo)
        }
        guard isNamed else { return nil }
        return (([file.url] + file.companionURLs).map { photo(at: $0, parted: parted) } + [same]).compactMap { $0 }.max()
    }

    /// Whether a photo of this stem may be one of these.
    private static func isNamed(_ stem: String, in found: Found) -> Bool {
        found.names.contains(stem) || unnumbered(stem).map(found.names.contains) == true
    }

    /// Those of `files` that have the name of one of these, and that are in one of `folders` by another path to it: by the paths
    /// the operation has for it, by which `photo(of:)` knows them. Asks the disk of each folder with such a name once, but of
    /// none that the operation has by its own path (`others`).
    func respelled(_ files: [ImageFile], in folders: ChangedFolders) -> [ImageFile] {
        let named = found.withLockUnchecked {
            let found = Self.find(&$0, photos)
            return files.filter { Self.isNamed(Self.stem(of: $0.name), in: found) && found.files[$0.url] == nil }
        }
        var others: [URL: Set<URL>] = [:]
        return named.flatMap { file in
            let folder = file.url.deletingLastPathComponent()
            let same = others[folder] ?? folders.others(for: folder)
            others[folder] = same
            return same.map {
                ImageFile(url: $0.appendingPathComponent(file.name, isDirectory: false), name: file.name, byteSize: file.byteSize,
                          modified: file.modified, fileID: file.fileID, companions: file.companions)
            }
        }
    }
}

/// Photos of `folders` that a listing may have halfway, without their RAW or a sidecar.
struct ListedHalfway {
    let photos: PhotosOnTheWay
    let folders: ChangedFolders

    /// By any path to their folders.
    func has(oneOf files: [ImageFile]) -> Bool {
        files.contains { photos.photo(of: $0) != nil }
            || photos.respelled(files, in: folders).contains { photos.photo(of: $0) != nil }
    }
}

struct FileActionContext {
    let file: ImageFile
    let index: Int
    let count: Int
    weak var window: NSWindow?
}

/// Executes the actions that touch the file system or other apps (`file.*`, `meta.*`,
/// `exec:`, `app.undo/redo/config_file/reload_config/make_default`) and owns their undo stack.
///
/// The file-system work (trash/move/copy/tags, undo, destinations, `exec:` templates) lives in
/// `PeekabooCore.FileOperations`; this class adds the pasteboard, Finder, other apps and pickers.
/// Every result carries a toast. Work that finishes later (an `exec:` failure, open-with errors,
/// `app.make_default`) reports through `onLateResult`.
final class FileActions {
    private let config: () -> AppConfig
    private let operations = FileOperations()
    /// The last move/copy destination (`file.move:last`, and the default of the `ask` picker).
    private var lastDestination: URL?
    /// Kept alive while the pasteboard may still ask for image data.
    private var imageProvider: ImageDataProvider?
    /// Main thread: results of work that completes after `perform` returned.
    var onLateResult: ((FileActionResult) -> Void)?
    /// Main thread: the last file operation running in the background has ended, after its late result.
    var onIdle: (() -> Void)?
    /// Main thread: a command of `exec:` has ended, however it did (a batch of them says `.batchEnded`).
    var onCommandEnded: (() -> Void)?
    /// File operations running in the background (main thread): copies, moves to another volume, undos and redos that
    /// copy across volumes or are batches, copying the picks, trashing or moving the rejects, XMP sidecar writes.
    private var running = 0
    /// Main thread: an XMP sidecar write into `folder` is queued (#108): its watcher takes the events of it for the
    /// app's own (`FolderWatcher.ownChangeBegins`), until `onSidecarWritten` reports it.
    var onSidecarWriteBegins: ((_ folder: URL) -> Void)?
    /// Main thread: an XMP sidecar write ended (#108), done or failed.
    var onSidecarWritten: ((SidecarWrite) -> Void)?
    /// XMP sidecar writes of every window, in the order the marks were set (the last one wins); the quit waits for them
    /// (`finishSidecarWrites`). Internal for tests, which hold it.
    static let sidecarQueue = DispatchQueue(label: "peekaboo.xmp-sidecars", qos: .utility)
    /// The sidecar writes of the marks set on each file (by the URL its tags are on), for their undo, and those undone,
    /// for their redo (#108). Main thread.
    private var sidecarUndo: [URL: [SidecarStep]] = [:]
    private var sidecarRedo: [URL: [SidecarStep]] = [:]
    /// The sidecar writes queued or running, each with the file it reports, as the viewer lists it. Main thread.
    private var sidecarWrites: [SidecarReport] = []
    final class SidecarReport: @unchecked Sendable {
        var file: URL
        init(file: URL) { self.file = file }
    }

    /// Files renamed (#125) that the viewer still lists by the names they had: from the moment each has its new name until a
    /// listing shows it (`renamesTaken`). A mark set, tags read and a file handed out by the listed name go to the file.
    private static let renaming = RenamesInFlight()

    /// Internal for tests.
    final class RenamesInFlight: @unchecked Sendable {
        private let lock = NSLock()
        /// The URL the viewer lists to the one the file has, and back.
        private var renames: [URL: URL] = [:]
        private var names: [URL: URL] = [:]
        /// Those files, wherever they are.
        private var files: Set<FileID> = []
        /// Where the RAWs of the sidecar writes queued are.
        private var writes: [ObjectIdentifier: URL] = [:]
        /// How often `clear` let names go.
        private var listings = 0

        /// A file by its ID and its volume: FAT and exFAT cards number their files alike.
        private struct FileID: Hashable {
            let volume: Int32, id: UInt64

            init?(_ url: URL) {
                var st = stat()
                guard stat(url.path, &st) == 0 else { return nil }
                (volume, id) = (st.st_dev, st.st_ino)
            }
        }

        func current(_ url: URL) -> URL { lock.withLock { renames.isEmpty ? url : renames[url] ?? url } }

        var listing: Int { lock.withLock { listings } }
        func current(_ url: URL, of listing: Int) -> URL? {
            lock.withLock { listing == listings ? renames[url] ?? url : nil }
        }

        /// The file listed at `url` has that name, and no renamed one got it.
        func isListed(_ url: URL) -> Bool { renamed(at: url) == nil && lock.withLock { renames[url] == nil } }

        /// The ID of the renamed file that is where the viewer lists one that no rename took away from there; nil when none
        /// is. A volume that ignores letter case finds it by other names than the one it got. One `stat`, only while renames
        /// are in flight.
        func renamed(at url: URL) -> UInt64? {
            guard lock.withLock({ !files.isEmpty && renames[url] == nil }), let file = FileID(url) else { return nil }
            return lock.withLock { files.contains(file) } ? file.id : nil
        }

        /// The file at `url` got that name from a rename: the viewer lists it by another.
        func isNew(_ url: URL) -> Bool { lock.withLock { names[url] != nil } }

        /// The file at `from` is `to` now, or again (a rename taken back). All are of one rename or batch, or of its undo or
        /// redo: the viewer begins none before the listing after the last one (`listsPresentNames`, `waitingUndos`).
        func add(_ from: URL, _ to: URL) {
            let file = FileID(to)
            lock.withLock {
                let listed = names.removeValue(forKey: from) ?? from
                renames[listed] = listed == to ? nil : to
                if listed != to { names[to] = listed }
                if let file { if listed == to { files.remove(file) } else { files.insert(file) } }
                for (write, url) in writes where url == from { writes[write] = to }
            }
        }

        /// The RAW listed at `raw` is followed for `write` until its turn (`place(for:)`), listings in between or not.
        func follow(_ raw: URL, for write: SidecarReport) {
            lock.withLock { writes[ObjectIdentifier(write)] = renames[raw] ?? raw }
        }
        func place(for write: SidecarReport) -> URL? { lock.withLock { writes.removeValue(forKey: ObjectIdentifier(write)) } }

        var all: [URL: URL] { lock.withLock { renames } }

        /// The viewer lists every file by the name it has now. Returns the names let go.
        func clear() -> (renames: [URL: URL], names: [URL: URL]) {
            lock.withLock {
                if !renames.isEmpty { listings += 1 }
                defer { (renames, names, files) = ([:], [:], []) }
                return (renames, names)
            }
        }
    }

    /// The files renamed that the viewer does not list by their new names yet, companions included: the URL listed to the one
    /// the file has.
    static var renamesInFlight: [URL: URL] { renaming.all }

    /// Whether the viewer lists `file`, its RAW and its sidecars by the names they have, none of which another file got.
    static func isListed(_ file: ImageFile) -> Bool {
        renaming.isListed(file.url) && file.companionURLs.allSatisfy(renaming.isListed)
    }

    /// What a toast says for `file` when it is not there any more (another app deleted it) and a rename gave its name to
    /// another photo that is not listed by it yet: nothing marks that one, takes it or hands it out for `file`. Else nil, also
    /// for a renamed photo that is listed by its new name already (opened by it while a batch runs, say: its ID is not known
    /// at once).
    static func gone(_ file: ImageFile) -> String? {
        guard file.fileID != 0, let there = renaming.renamed(at: file.url), there != file.fileID else { return nil }
        return "\(file.name) is no longer there"
    }

    /// Whether the file at `url` got that name from a rename, and the viewer lists it by the one it had.
    static func isNewName(_ url: URL) -> Bool { renaming.isNew(url) }

    /// Where the file the viewer lists at `url` is now, a rename that runs counted. Any thread: one lock.
    static func current(_ url: URL) -> URL { renaming.current(url) }

    /// The names the viewer lists its files by, as a number: another one once a listing has taken renames (#125). What is to be
    /// read later is asked for with it (`reading`), on the main thread, where the names are.
    static var listing: Int { renaming.listing }

    /// What `read` finds (nil: nothing) of the file that `listing` has at `url`, by the name it has then, `place`: looked for
    /// again when a rename took that away meanwhile. Nil when the viewer lists other names by now, also when `read` ends:
    /// `url` may be another photo's, and who asked asks again. Off the main thread; two locks. Nothing found at a `place`
    /// where no file is says nothing of the file: who remembers what is read asks.
    static func reading<T>(_ url: URL, of listing: Int, _ read: (URL) -> T?) -> (result: T?, place: URL)? {
        while let place = renaming.current(url, of: listing) {
            let result = read(place)
            guard let now = renaming.current(url, of: listing) else { return nil }
            if result != nil || now == place { return (result, place) }
        }
        return nil
    }

    /// The renames of one photo and its companions run on the sidecar queue: a write queued before them has made its
    /// sidecar, which goes along, and one queued after them finds the RAW under its new name.
    private static let guarding: FileOperations.RenameGuard = { work in
        sidecarQueue.sync { work { from, to in renaming.add(from, to) } }
    }

    /// The main thread takes the result of renames that began as `since` changes were recorded, before it is recorded: the
    /// sidecar writes of the marks set since, for their undo, follow the files as the undo stack does.
    private func renamesLanded(_ renames: [URL: URL], since: Int) {
        guard !renames.isEmpty, operations.recordedChanges > since else { return }
        for (url, steps) in sidecarUndo {
            let moving = steps.filter { $0.serial > since }
            for step in moving { step.raw = renames[step.raw] ?? step.raw }
            guard !moving.isEmpty, let to = renames[url] else { continue }
            sidecarUndo[url] = steps.filter { $0.serial <= since }
            sidecarUndo[to, default: []] += moving
        }
    }

    /// The viewer lists files by the names they have now: its listing took the renames whose results it has, or another set
    /// opens, listed from now on (one that renames files still runs then, say). Nothing asks by the old names any more.
    /// Returns them, each with the name the file has now.
    @discardableResult
    func renamesTaken() -> [URL: URL] {
        let taken = Self.renaming.clear()
        guard !taken.renames.isEmpty else { return [:] }
        for write in sidecarWrites { write.file = taken.renames[write.file] ?? write.file }
        // Thousands of names, say: freed off the main thread, once it has let them go.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) { withExtendedLifetime(taken) {} }
        return taken.renames
    }

    /// What the files are that commands wrote to and undos brought back (the viewer's: `ImagePipeline.ownVersions`).
    var versions = OwnVersions()

    /// A rename runs (#125), of one photo or of a batch, its undo and its redo included.
    private var isRenaming = false { didSet { if isRenaming { onRenameBegins?() } } }
    /// The photo whose rotation is being saved in its file (#126), taken back or saved again. One flag when nothing runs.
    var writing: URL? { inFlight.lazy.compactMap(\.writes).first }
    /// Main thread: renames begin: a folder listing under way may see some of them.
    var onRenameBegins: (() -> Void)?

    /// Work that changes a photo and its companions one file after another (a rename, a trash or a move with companions, a
    /// batch of them, their undo and redo): a quit lets it finish the photo it is at, so that none is split from its RAW.
    let work = FileWork()

    final class FileWork: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var running = 0
        private var ended = 0
        private var stopping = false

        /// The app quits: a batch ends before its next photo.
        var isStopping: Bool { lock.withLock { stopping } }

        func begin() {
            group.enter()
            lock.withLock { running += 1 }
            ProcessInfo.processInfo.disableSuddenTermination()
        }

        /// The files are done (any thread); the result may still be on its way to the main thread.
        func end() {
            lock.withLock { (running, ended) = (running - 1, ended + 1) }
            ProcessInfo.processInfo.enableSuddenTermination()
            group.leave()
        }

        /// Stop before the next photo and call `done` (any thread) once nothing runs, or nothing goes on (`watch`: it may be
        /// called twice then); false when nothing runs.
        func stop(_ done: @escaping @Sendable () -> Void) -> Bool {
            let runs = lock.withLock { () -> Bool in
                stopping = running > 0
                return stopping
            }
            guard runs else { return false }
            group.notify(queue: .global(qos: .userInitiated)) { [self] in
                lock.withLock { stopping = false }
                done()
            }
            watch(done)
            return true
        }

        /// `done` once no work has ended from one look to the next (a hung network share must not keep the app from quitting).
        /// Exports in line (#127) end one after another, and each has that time.
        private func watch(_ done: @escaping @Sendable () -> Void) {
            let before = lock.withLock { ended }
            FileActions.lookLater { [self] in
                let (runs, goesOn) = lock.withLock { (running > 0, ended > before) }
                if runs { goesOn ? watch(done) : done() }
            }
        }
    }

    /// How long a quit waits for one photo's files (`FileWork.watch`); tests look when they like.
    static var lookLater: (@escaping @Sendable () -> Void) -> Void = {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: $0)
    }

    /// The app quits: the work on a photo and its companions stops before its next photo, and `done` is called (any
    /// thread, never by way of the main queue) once the one it is at is whole, or takes too long. False when none runs.
    func stopForQuit(_ done: @escaping @Sendable () -> Void) -> Bool { work.stop(done) }

    /// An XMP sidecar write that ended (#108).
    struct SidecarWrite {
        /// The file whose tags were set: a RAW, or the JPEG of a RAW+JPEG pair.
        let file: URL
        let folder: URL
        /// The sidecar's name, when the write made it: the photo's companions name it from now on.
        let created: String?
        /// The write was made; then the sidecar's rating after it (0–5; nil: it has none).
        let wrote: Bool
        let rating: Int?
        /// The folder's modification time right before and right after the write.
        let before: timespec?
        let after: timespec?
    }

    /// The sidecar write of a mark set on one file, its undo and its redo (#108). `replaced` is filled and read on the
    /// sidecar queue only: what the last write of `edit` replaced, which its undo writes back.
    private final class SidecarStep: @unchecked Sendable {
        /// Main thread: the RAW, under the name the mark's change has its file by (`renamesLanded`, #125).
        var raw: URL
        /// `FileOperations.recordedChanges` with the mark's change.
        let serial: Int
        let before: FileOperations.Tags
        let after: FileOperations.Tags
        let edit: XMPSidecar.Edit
        var replaced: XMPSidecar.Edit?

        init(raw: URL, serial: Int, before: FileOperations.Tags, after: FileOperations.Tags, edit: XMPSidecar.Edit) {
            self.raw = raw
            self.serial = serial
            self.before = before
            self.after = after
            self.edit = edit
        }
    }

    /// At quit: wait (at most `timeout` seconds) for the XMP sidecar writes queued (#108), so that a rating set just
    /// before ⌘Q reaches its sidecar and no temporary file is left behind.
    static func finishSidecarWrites(timeout: TimeInterval = 3) {
        let done = DispatchSemaphore(value: 0)
        sidecarQueue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    init(config: @escaping () -> AppConfig) {
        self.config = config
    }

    /// A file operation runs in the background (an app update waits for it: `DiskImageUpdate`).
    var isBusy: Bool { running > 0 }

    /// What takes files out of the browsed folders or puts them back runs in the background (every reject trashed or moved, a
    /// photo with its companions, the undo or redo of these): the folder's rescans wait for its end (`.batchEnded`), so that
    /// none lists it halfway. Not for ever: what was passed over holds none, and they are listed again as it ends
    /// (`listedHalfway`).
    var isChangingFolders: Bool { inFlight.contains { $0.holdsListings && !$0.isPassedOver } }

    /// The folders of what runs in the background and takes each photo before its RAW and its sidecars, a batch one photo after
    /// another (#217): a listing of one of them now may show photos halfway. An `exec:` batch names none (its commands are the
    /// user's), nor does the copy of a single file, or its move to another volume: it is there or not. Nor what was passed over:
    /// what it has halfway is held by name (`stillCopies`, `stillParts`).
    var changing: [ChangedFolders] { inFlight.compactMap { $0.isPassedOver ? nil : $0.halfway } }

    /// An operation in the background, which has its place on the undo stack from its start (#229). All that asks what runs goes
    /// by the list of these.
    private final class InFlight {
        let place: FileOperations.Place
        /// As a toast says it: `copying IMG_0042.JPG to Selects`, `undoing the last change`.
        let doing: String
        /// Of one photo: an undo that comes to it waits for it (`undoAwaits`). Else (a batch, an undo, a redo) every undo and
        /// redo is refused meanwhile.
        let isAwaited: Bool
        /// Where it brings photos, if that may take a while (of a batch, the first of several folders).
        let folder: URL?
        /// The files it copies, or changes one after another, those it has done left out: until then nothing else takes one of
        /// them away, which would part a photo from its RAW, or gives it another name (#244). nil: none. `parted`: only those
        /// that may be without their RAW or a sidecar where they are (`PhotosOnTheWay.photo(at:parted:)`). Any thread, and no
        /// disk is asked.
        let holds: ((_ file: ImageFile, _ parted: Bool) -> Bool)?
        /// The folders it takes files from, puts them back in or gives them other names in: nothing is copied there meanwhile
        /// (#244). A copy leaves out what is there already, and that may go a moment later.
        let changes: ChangedFolders?
        /// The folders that it has photos halfway in (`changing`), and which photos those are.
        let halfway: ChangedFolders?
        let photos: () -> PhotosOnTheWay?
        /// The files it goes through, where `photos` and `changes` do not say.
        let reads: () -> [URL]
        /// It changes several files, so the rescans wait for it (`isChangingFolders`), and so do the renames (`busy`).
        let holdsListings: Bool
        /// The photo whose own file it writes to (`writing`).
        let writes: URL?
        /// How far it is, when it is of many photos (a batch, its undo or its redo).
        let progress: ProgressJob?
        /// It sets, or takes back, the marks of many photos (`isMarking`).
        let marks: Bool
        /// It makes new files of many photos, and changes none of them (`refusing`).
        let exports: Bool
        private let began = Date()
        /// It does not get on, and an undo has given it up: the undos go past it.
        var isPassedOver = false

        /// When it was last seen to get on.
        var movedOn: Date { progress?.movedOn ?? began }

        init(_ doing: String, at place: FileOperations.Place, isAwaited: Bool = false, to folder: URL? = nil,
             holds: ((ImageFile, Bool) -> Bool)? = nil, changes: ChangedFolders? = nil, halfway: ChangedFolders? = nil,
             photos: @escaping @autoclosure () -> PhotosOnTheWay? = nil, reads: @escaping @autoclosure () -> [URL] = [],
             holdsListings: Bool, writes: URL? = nil, progress: ProgressJob? = nil, marks: Bool = false,
             exports: Bool = false) {
            self.place = place
            self.doing = doing
            self.isAwaited = isAwaited
            self.folder = folder
            self.holds = holds
            self.changes = changes
            self.halfway = halfway
            self.photos = photos
            self.reads = reads
            self.holdsListings = holdsListings
            self.writes = writes
            self.progress = progress
            self.marks = marks
            self.exports = exports
        }

        /// Whether it holds one of `files`, by any path to the folders that it has photos halfway in.
        func holds(oneOf files: [ImageFile], parted: Bool = false) -> Bool {
            guard let holds else { return false }
            if files.contains(where: { holds($0, parted) }) { return true }
            guard let halfway, let photos = photos() else { return false }
            return photos.respelled(files, in: halfway).contains { holds($0, parted) }
        }

        /// Whether it reads or writes anything on `volumes`, by the paths it has.
        func uses(_ volumes: [URL]) -> Bool {
            folder?.isIn(volumes) == true || changes?.paths.contains { URL(fileURLWithPath: $0, isDirectory: true).isIn(volumes) } == true
                || reads().contains { $0.isIn(volumes) } || photos()?.isAny(in: volumes) == true
        }

        /// Whether one of `files` may be without its RAW or a sidecar where it is, or is being written to (`stillParts`).
        func parts(oneOf files: [ImageFile]) -> Bool { holds(oneOf: files, parted: writes == nil) }
    }
    /// In the order they began.
    private var inFlight: [InFlight] = []

    /// Many photos get their marks, or get them back (#115): what is read of one meanwhile is told with all of them at the end.
    var isMarking: Bool { inFlight.contains { $0.marks && !$0.isPassedOver } }

    /// Photos are on their way to `folder`, which may stand still (a share that went away): nothing asks for it again on the
    /// main thread.
    private func isBusy(_ folder: URL) -> Bool { inFlight.contains { $0.folder?.path == folder.path } }

    /// Whether `folder` is there; a busy one is, or is being made.
    func isThere(_ folder: URL) -> Bool { isBusy(folder) || FileManager.default.fileExists(atPath: folder.path) }

    /// How long an undo waits for what does not get on, in seconds (the viewer's `commandPatience`).
    var patience: () -> TimeInterval = { 60 }

    private func begins(_ operation: InFlight) -> InFlight {
        inFlight.append(operation)
        return operation
    }

    /// `operation` is over: before its change is recorded and its result told.
    private func ends(_ operation: InFlight) { inFlight.removeAll { $0 === operation } }

    /// Why none of `files` can be taken away or get another name now (#244): one of them is being copied, or is on its way with
    /// its RAW or its sidecar. One flag when nothing runs.
    func stillCopies(_ files: [ImageFile]) -> String? {
        guard !inFlight.isEmpty else { return nil }
        return inFlight.first { $0.holds(oneOf: files) }.map { Self.still($0.doing) }
    }

    /// Why none of `files` can be copied or marked now: one is of a photo that is being taken away or put back, or that comes
    /// there with its RAW or a sidecar. It may be there without these, listed so once an undo has gone past the operation
    /// (`changing`); an undo of its mark would look for it where it was, and a move to another volume fails when its file
    /// changes. Or a rotation is on its way into it (#126): a mark would go with the file that a new one replaces. (One that is
    /// only copied from there is complete, and stays; so does one that gets another name.)
    func stillParts(_ files: @autoclosure () -> [ImageFile]) -> String? {
        guard !inFlight.isEmpty else { return nil }
        let files = files()
        return inFlight.first { $0.parts(oneOf: files) }.map { Self.still($0.doing) }
    }

    /// What runs that reads or writes something on `volumes`, which are to be ejected (#131): `copying the picks`. A print says nothing
    /// of its photos: any may be one of there. One flag when nothing runs.
    func using(_ volumes: [URL]) -> String? {
        inFlight.first { $0.uses(volumes) }?.doing ?? job.flatMap { $0.joinsUndo ? nil : $0.busy }
    }

    /// `then`, on the main thread, once the XMP sidecars that are to be written on `volumes` are: at once when there are none.
    func afterSidecarWrites(on volumes: [URL], _ then: @escaping () -> Void) {
        guard sidecarWrites.contains(where: { $0.file.isIn(volumes) }) else { return then() }
        Self.sidecarQueue.async { DispatchQueue.main.async(execute: then) }
    }

    private static func still(_ doing: String) -> String { "Still \(doing): wait for it to finish" }

    /// Why nothing can be copied into `folder` now (#244): an undo or a redo changes files there, or what takes photos away. A
    /// busy folder goes by its name here, and by its path on the copy's own thread (`mayCopy`).
    private func stillChanges(_ folder: URL) -> String? {
        guard !inFlight.isEmpty else { return nil }
        let byName = isBusy(folder)
        return inFlight.first { $0.changes?.has(folder, byName: byName) == true }.map { Self.still($0.doing) }
    }

    /// What the thread of a copy into `folder` asks before it begins, with the photos it has found to copy that the viewer may not
    /// know of: `stillParts` of these, and `stillChanges` by the paths, as the folder may be one that an undo changes by another
    /// name (a link). nil: there is nothing to ask.
    private func mayCopy(into folder: URL) -> (([ImageFile]) throws -> Void)? {
        let others = inFlight
        guard !others.isEmpty else { return nil }
        return { files in
            guard let other = others.first(where: { $0.changes?.has(folder) == true || $0.parts(oneOf: files) }) else { return }
            throw FileOperations.Failure(Self.still(other.doing))
        }
    }

    /// Work begins in the background. Returns the command's work it is a part of (`follow`), which `report` and `ended` are
    /// given.
    private func began() -> Work? {
        running += 1
        followed?.begins()
        return followed
    }

    private func ended(_ work: Work?) {
        running -= 1
        work?.ends()  // first: `onIdle` may quit the app
        if running == 0 { onIdle?() }
    }

    /// The result of `operation`, which has ended. No undo in line is for one that was passed over: they had gone past it, and
    /// still do (`undosWait`).
    private func report(_ result: FileActionResult, _ work: Work?, of operation: InFlight) {
        var result = result
        if operation.isPassedOver {
            result.endsUndos = .beyond
            if operation.halfway != nil { result.listedHalfway = operation.photos() }
        }
        report(result, work)
    }

    /// The result of work that finishes later: shown, and noted for the command that waits for `work`.
    private func report(_ result: FileActionResult, _ work: Work?) {
        onLateResult?(result)
        work?.notes(result)
    }

    /// What an action left to end later for a command of another app (#134), which is answered once all of it has: this
    /// action's own background work, whatever else runs meanwhile, a panel it opened, a zoom that waits for the faces
    /// (the viewer's, which it `begins` and `ends`). Main thread.
    final class Work: @unchecked Sendable {
        private var running = 0
        private var onEnd: (() -> Void)?
        /// The last result that says something.
        private(set) var result: FileActionResult?

        func begins() { running += 1 }

        func ends() {
            running -= 1
            guard running == 0, let onEnd else { return }
            self.onEnd = nil
            onEnd()
        }

        func notes(_ late: FileActionResult) {
            if late.toast != nil || late.ending != .done { result = late }
        }

        /// `end` once all of it has ended: now, when nothing runs.
        func whenEnded(_ end: @escaping () -> Void) {
            if running == 0 { end() } else { onEnd = end }
        }
    }

    /// The work of the action a command runs now; nil while a key's or a menu's runs.
    private(set) var followed: Work?

    /// Run `action` for a command: what it leaves to end later is `work`, which is returned.
    @discardableResult
    func follow(_ work: Work = Work(), _ action: () -> Void) -> Work {
        goOn(work, action)
        return work
    }

    /// `action` is a later part of what began while `followed` was `work`.
    private func goOn(_ work: Work?, _ action: () -> Void) {
        let outer = followed  // another command's, whose question is open
        followed = work
        action()
        followed = outer
    }

    /// Whether `perform` implements `action` (the viewer handles everything else).
    func handles(_ action: Action) -> Bool {
        switch action {
        case .trash, .delete, .reveal, .copyPath, .copyName, .copyImage, .openWithChooser, .move, .copy, .openWith,
             .rate, .label, .flag, .undo, .redo, .configFile, .reloadConfig, .makeDefault, .exec:
            return true
        default:
            return false
        }
    }

    func perform(_ action: Action, context: FileActionContext) -> FileActionResult {
        let started = Trace.now()
        let result = run(action, context: context)
        Trace.log("file action \(action.id): \(result.toast ?? "-") in \(String(format: "%.2f", Trace.ms(since: started))) ms")
        return result
    }

    /// Undos wait in line: they go past what was passed over, also once that has ended (`FileOperations.undosWait`).
    var undosWait: Bool {
        get { operations.undosWait }
        set { operations.undosWait = newValue }
    }

    func undo() -> FileActionResult {
        if let refused = refused(undo: true) { return refused }
        if let slow = operations.takeSlowUndo() { return runInBackground(slow) }
        do {
            guard let change = try operations.undo() else {
                let still = inFlight.last { $0.isPassedOver }
                return .failed(still.map { "Nothing else to undo: still \($0.doing)" }
                               ?? (operations.keepsEnded ? "Nothing else to undo" : "Nothing to undo"), .incomplete)
            }
            var result = describe(change, undo: true)
            result.changed = Self.folders(of: change)
            return result
        } catch {
            return .failed("Undo failed: \(error)")
        }
    }

    func redo() -> FileActionResult {
        if let refused = refused(undo: false) { return refused }
        if let slow = operations.takeSlowRedo() { return runInBackground(slow) }
        do {
            guard let change = try operations.redo() else {
                guard let place = operations.redoAwaits else { return .failed("Nothing to redo", .incomplete) }
                // An undo in line behind it was to take back what it did.
                return .failed(inFlight.first { $0.place == place }.map { Self.still($0.doing) } ?? "Nothing else to redo")
            }
            var result = describe(change, undo: false)
            result.changed = Self.folders(of: change)
            return result
        } catch {
            return .failed("Redo failed: \(error)")
        }
    }

    /// What an undo (`undo`) or a redo is refused for: a batch, an undo or a redo that runs. A batch of exports (#127), which may
    /// take minutes, changes none of the photos: what was done since it began is undone and redone beside it (a wrong mark, a
    /// photo trashed), and only the undo that comes to the batch itself is refused, and a redo when nothing was undone since.
    private func refusing(undo: Bool) -> InFlight? {
        inFlight.last {
            guard !$0.isAwaited, !$0.isPassedOver else { return false }
            return !$0.exports || (undo ? operations.undoAwaits == $0.place : operations.redoStack.isEmpty)
        }
    }

    /// Why an undo or a redo does nothing now, nil when it can go ahead. Not for good (#229): what has not got on for
    /// `patience` may never end (a share that went away), so this press says so and the next one goes past it. Not past a
    /// rename: the names its files have are not known until it ends. One that renames photos, or turns one, waits for a print
    /// (#133) too, which reads them by their names, turned as they were on screen.
    private func refused(undo: Bool) -> FileActionResult? {
        guard let operation = refusing(undo: undo) else {
            guard let printing, operations.changesPhotosNext(undo: undo) else { return nil }
            return .failed(printing, .incomplete)
        }
        guard !isRenaming, Date().timeIntervalSince(operation.movedOn) > patience() else {
            return .failed(Self.still(operation.doing), .incomplete)
        }
        return .failed(pass(over: operation), .incomplete, seconds: 6)
    }

    private func pass(over operation: InFlight) -> String {
        operations.passOver(operation.place)
        operation.isPassedOver = true
        // What ended while undos waited to go past it is on the stack once they are dropped, and may be newer.
        return "Still \(operation.doing) · ⌘Z again undoes the \(operations.keepsEnded ? "last change" : "change before it")"
    }

    /// The batch of exports that the undos go past.
    private var exportsPassedOver: InFlight? { inFlight.first { $0.exports && $0.isPassedOver } }

    /// An undo or a redo that goes past `batch`, a batch of exports, changes `folders`: when the batch exports into one of them it
    /// ends before its next photo. What it finds there now, and counts as there already, may be on its way to the Trash. Asked as
    /// the undo begins, and again on its own thread before its first file goes: only there are the folders looked up, and one may
    /// have two paths.
    private static func end(_ batch: InFlight?, exportingInto folders: ChangedFolders?) {
        guard let batch, let folders, batch.halfway?.paths.isDisjoint(with: folders.paths) == false else { return }
        batch.progress?.cancel(losingExports: true)
    }

    /// The photo whose copy, move or trash the next undo would take back, and which is still on its way. One flag when nothing
    /// is.
    private var awaited: InFlight? {
        guard let place = operations.undoAwaits else { return nil }
        return inFlight.first { $0.isAwaited && $0.place == place }
    }

    /// Why the next undo (`undo`) or redo waits, or is refused, as `Still …` says it; nil when it can go ahead.
    func undoWaits(_ undo: Bool) -> String? { (refusing(undo: undo) ?? (undo ? awaited : nil))?.doing }

    /// `undoWaits` for a photo that is on its way, not for what refuses an undo.
    var undoAwaits: String? { refusing(undo: true) == nil ? awaited?.doing : nil }

    /// The undo that waits has waited long enough: from now on the undos go past the photo it waits for (#229), and the folder's
    /// rescans wait for that no more. `lists`: it waits for one of these, after a rename (#125), which a photo with its RAW holds
    /// too. Returns what there is to say; nil when it waits for something else, or for a rename that still runs: the names its
    /// files have are not known until it ends.
    func passOverAwaited(lists: Bool) -> String? {
        guard !isRenaming else { return nil }
        let awaited = awaited, holding = !lists ? [] : inFlight.filter { $0.isAwaited && $0.holdsListings && !$0.isPassedOver }
        for operation in holding where operation !== awaited { _ = pass(over: operation) }
        return awaited.map(pass) ?? holding.last.map { "Still \($0.doing) · ⌘Z again undoes the last change" }
    }

    /// Why a rename cannot start now, nor some batches: an undo or a redo runs, or a batch, or a photo with its companions,
    /// passed over or not: it goes on once its disk answers, and may bring files by the names that a rename gives. Or a print,
    /// which goes by the names.
    var busy: String? { Self.busy(inFlight) ?? printing }

    /// A print (#133) runs. No listing waits for it, nor an undo that neither renames nor turns a photo.
    private var printing: String? { job.flatMap { $0.joinsUndo ? nil : Self.still($0.busy) } }

    /// What a listing waits for, or the undos in line; not what was passed over, which holds neither.
    var holding: String? { Self.busy(inFlight.filter { !$0.isPassedOver }) }

    private static func busy(_ operations: [InFlight]) -> String? {
        if let operation = operations.last(where: { !$0.isAwaited }) { return still(operation.doing) }
        return operations.contains(where: \.holdsListings) ? "Still busy with the last photo: wait for it to finish" : nil
    }

    /// Like the forward move and copy: the bytes move off the main thread, the viewer updates at once where it
    /// can (a redone move takes the file out of the list), the result comes as a late result, and a failure
    /// puts the file back in the list.
    private func runInBackground(_ slow: FileOperations.SlowChange) -> FileActionResult {
        if case .batch(let changes) = slow.change { return runInBackground(slow, batch: changes) }
        let changed = Self.folders(of: slow.change, elsewhere: true, isRedo: !slow.isUndo)
        let followed = began()
        let photos = Self.photos(of: slow)
        var writes: URL?
        if case .turned(let url, _, _) = slow.change { writes = url }
        let exports = exportsPassedOver
        Self.end(exports, exportingInto: changed)
        let operation = begins(InFlight(slow.isUndo ? "undoing the last change" : "redoing the last change", at: slow.place,
                                        to: slow.folder, holds: { photos.photo(of: $0, parted: $1) != nil }, changes: changed,
                                        halfway: changed, photos: photos, holdsListings: slow.changesFolder, writes: writes))
        let verb = slow.isUndo ? "Undo" : "Redo"
        // The file a redone move takes out of the browsing set.
        let leaving: ImageFile?
        let started: FileActionResult
        switch slow.change {
        case .moved(_, let to) where slow.isUndo:
            leaving = nil
            started = FileActionResult(toast: "\(verb): moving \(to.lastPathComponent) back…")
        case .moved(let from, let to):
            let file = FileOperations.imageFile(at: from)
            leaving = file
            started = FileActionResult(outcome: .removed(file),
                                       toast: "\(verb): moving to \(to.deletingLastPathComponent().lastPathComponent)…")
        case .copied(_, let to) where !slow.isUndo:
            leaving = nil
            started = FileActionResult(toast: "\(verb): copying to \(to.deletingLastPathComponent().lastPathComponent)…")
        case .trashed, .copied, .tagged, .sidecar, .renamed, .turned, .created, .batch:
            leaving = nil
            started = FileActionResult()
        }
        var renames = false
        if case .renamed = slow.change { renames = true }
        if renames { isRenaming = true }
        let owner = WeakFileActions(self)
        let since = operations.recordedChanges
        let work = work
        work.begin()
        DispatchQueue.global(qos: .userInitiated).async { [renames] in
            changed?.lookUp()
            Self.end(exports, exportingInto: changed)
            let result = FileOperations.perform(slow, guarding: Self.guarding)
            work.end()
            DispatchQueue.main.async {
                guard let actions = owner.value else { return }
                actions.ends(operation)
                if renames { actions.isRenaming = false }
                defer { actions.ended(followed) }
                actions.renamesLanded(result.renames, since: since)
                actions.versions.add(result.newVersions)
                do {
                    let change = try actions.operations.finish(slow, with: result)
                    var finished = actions.describe(change, undo: slow.isUndo)
                    finished.changed = changed
                    if let turned = result.turned { finished.outcome = .turned(turned) }
                    // A redone move that ended as a copy (the file changed meanwhile) left the file where it was.
                    if let leaving, case .copied = change, FileManager.default.fileExists(atPath: leaving.url.path) {
                        finished.outcome = .restored(FileOperations.imageFile(at: leaving.url))
                        finished.ending = .incomplete
                    }
                    // A photo put back with its companions (#107) comes back with those that followed it, as the next
                    // listing has it; one that could not follow says why.
                    if slow.isUndo, case .restored(let file) = finished.outcome, !result.companionsBack.isEmpty {
                        finished.outcome = .restored(file.with(companions: result.companionsBack))
                    }
                    if let more = Self.first(of: result.failures + result.notes) {
                        finished.toast = finished.toast.map { $0 + " · " + more } ?? more
                        finished.toastSeconds = 6
                    }
                    if !result.failures.isEmpty { finished.ending = .incomplete }
                    actions.report(finished, followed, of: operation)
                } catch {
                    var outcome = FileActionOutcome.unchanged
                    if let leaving, FileManager.default.fileExists(atPath: leaving.url.path) { outcome = .restored(leaving) }
                    // A rename that could not be taken back whole (#125): some of its files have other names now.
                    if !result.photos.isEmpty { outcome = .renamed(Renames(result.photos)) }
                    actions.report(FileActionResult(outcome: outcome, toast: "\(verb) failed: \(error)", ending: .failed,
                                                    changed: changed), followed, of: operation)
                }
            }
        }
        return started
    }

    /// The undo or redo of a batch: its files one after another on a utility queue (on a slow disk the work yields to
    /// the viewer's decodes), with progress toasts, then one late result that ends the batch (`.batchEnded`: the folder
    /// is listed again, which shows what came back and what stayed). A redo takes its files out of the browsing set as
    /// it begins, as the batch did. One of marks ends as `markAll` does.
    private func runInBackground(_ slow: FileOperations.SlowChange, batch changes: [FileOperations.Change]) -> FileActionResult {
        let isMarks = slow.isMarks, changesFolder = slow.changesFolder
        let changed = changesFolder ? Self.folders(of: slow.change, elsewhere: true, isRedo: !slow.isUndo) : nil
        let followed = began()
        let verb = slow.isUndo ? "Undo" : "Redo"
        let total = changes.count
        let progress = ProgressJob(busy: "\(slow.isUndo ? "undoing" : "redoing") the last change") { done, total in
            "\(verb): \(done) of \(total) photos…"
        }
        progress.setTotal(total)
        startToasts(progress)
        let photos = Self.photos(of: slow)
        let exports = exportsPassedOver
        Self.end(exports, exportingInto: changed)
        let operation = begins(InFlight(progress.busy, at: slow.place, to: slow.folder,
                                        holds: isMarks ? Self.holds(photos, progress, sidecars: changesFolder)
                                            : { progress.isYetToDo(photos.photo(of: $0, parted: $1)) },
                                        changes: changed, halfway: changed, photos: photos, holdsListings: changesFolder,
                                        progress: progress, marks: isMarks))
        let isRenames = Self.isRenames(changes)
        if isRenames { isRenaming = true }
        let since = operations.recordedChanges
        let work = work
        work.begin()
        let owner = WeakFileActions(self)
        let started = Trace.now()
        let isUndo = slow.isUndo
        DispatchQueue.global(qos: .utility).async {
            photos.find()
            changed?.lookUp()
            Self.end(exports, exportingInto: changed)
            if !isUndo {
                // The files a redone trash or move takes out of the browsing set, as the batch did: named here, before the
                // files go (4,000 names made in the turn of the key cost it 2.4 ms, and their lookups 3 ms more).
                let leaving = changes.compactMap { change -> ImageFile? in
                    switch change {
                    case .trashed(let original, _): return Self.placeholder(original)
                    case .moved(let from, _): return Self.placeholder(from)
                    default: return nil
                    }
                }
                if !leaving.isEmpty {
                    DispatchQueue.main.async { owner.value?.onLateResult?(FileActionResult(outcome: .removedAll(leaving))) }
                }
            }
            let result = FileOperations.perform(slow, stop: { work.isStopping }, guarding: Self.guarding) { progress.setDone($0) }
            work.end()
            // A rename's (#125): the photos follow their names, made here (thousands of names).
            let renames = Renames(result.photos)
            let marked: Set<String> = isMarks ? Set(changes.compactMap {
                if case .tagged(let url, _, _) = $0 { Self.placeholder(url).name } else { nil }
            }) : []
            DispatchQueue.main.async {
                progress.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.ends(operation)
                if isRenames { actions.isRenaming = false }
                defer { actions.ended(followed) }
                actions.renamesLanded(result.renames, since: since)
                actions.versions.add(result.newVersions)
                // A batch never throws: what it did is the change returned, and why each other file failed is listed.
                let change = (try? actions.operations.finish(slow, with: result)) ?? .batch([])
                guard case .batch(let done) = change else { return }
                Trace.log(String(format: "%@ of a batch: %d of %d files in %.1f ms, %d failed", verb, done.count, total,
                                 Trace.ms(since: started), result.failures.count))
                var text = done.isEmpty ? "\(verb) failed" : "\(verb): " + Self.batchText(changes, done: done.count)
                if let first = result.failures.first {
                    text += done.isEmpty ? ": \(first)" : " · \(result.failures.count) failed: \(first)"
                    if result.failures.count > 1 { text += " (+\(result.failures.count - 1) more)" }
                }
                if let note = Self.first(of: result.notes) { text += " · " + note }
                actions.report(FileActionResult(outcome: isMarks ? .marked(marked)
                                                    : renames.isEmpty ? .batchEnded(result.inPlace) : .renamed(renames),
                                                toast: text,
                                                toastSeconds: result.failures.isEmpty && result.notes.isEmpty ? 2.5 : 6,
                                                ending: Self.ending(done.count, whole: result.failures.isEmpty),
                                                changed: changed, listedHalfway: isMarks && changesFolder ? photos : nil),
                               followed, of: operation)
            }
        }
        return FileActionResult(toast: "\(verb): " + Self.batchText(running: changes, undo: isUndo), progress: .start)
    }

    private static func photos(of slow: FileOperations.SlowChange) -> PhotosOnTheWay {
        PhotosOnTheWay {
            slow.photos.map { PhotosOnTheWay.Photo(files: $0.files, leaves: $0.leaves, to: $0.to, fileID: $0.fileID) }
        }
    }

    /// How a batch ended that did `count` photos; `whole`: none failed, and it was not stopped.
    private static func ending(_ count: Int, whole: Bool) -> FileActionResult.Ending {
        count == 0 ? .failed : whole ? .done : .incomplete
    }

    /// The first of `texts` and how many more there are, as a toast tells them; nil when there is none.
    private static func first(of texts: [String]) -> String? {
        texts.first.map { texts.count == 1 ? $0 : "\($0) (+\(texts.count - 1) more)" }
    }

    /// What a batch does, as its undo and redo say it: `Move 4000 photos to the Trash`, `Move 12 photos to _rejects`, `Copy
    /// 37 photos to Selects`; `done` of them (`Move 3998 of 4000 photos to the Trash`).
    static func batchText(_ changes: [FileOperations.Change], done: Int? = nil) -> String {
        let count = done.map { $0 == changes.count ? "\($0)" : "\($0) of \(changes.count)" } ?? "\(changes.count)"
        if isRenames(changes) { return "Rename \(count) \(count == "1" ? "photo" : "photos")" }
        if isMarks(changes) { return "Tags of \(count) \(count == "1" ? "photo" : "photos")" }
        return "\(isCopies(changes) ? "Copy" : isExports(changes) ? "Export" : "Move") \(count) "
            + "\(count == "1" ? "photo" : "photos") to \(place(of: changes))"
    }

    /// What happens to a batch's files while its undo (`undo`) or redo runs: a redo does the batch again (`moving 4000
    /// photos to the Trash…`, `copying 37 photos to Selects…`), an undo puts the files back (`moving 4000 photos back…`)
    /// or its copies away (`moving 37 copies to the Trash…`); exports go to the Trash and come back from there.
    static func batchText(running changes: [FileOperations.Change], undo: Bool) -> String {
        let count = changes.count
        if isRenames(changes) { return "renaming \(count) \(count == 1 ? "photo" : "photos")\(undo ? " back" : "")…" }
        if isMarks(changes) { return "\(undo ? "putting back" : "setting") the tags of \(count) \(count == 1 ? "photo" : "photos")…" }
        let copies = isCopies(changes)
        if isExports(changes) {
            return "moving \(count) exported \(count == 1 ? "photo" : "photos") to \(undo ? "the Trash" : place(of: changes))…"
        }
        guard undo else {
            return "\(copies ? "copying" : "moving") \(count) \(count == 1 ? "photo" : "photos") to \(place(of: changes))…"
        }
        return copies ? "moving \(count) \(count == 1 ? "copy" : "copies") to the Trash…"
            : "moving \(count) \(count == 1 ? "photo" : "photos") back…"
    }

    /// Where a batch put its files: one destination, or one per folder of the same name (`./_rejects`), as its first and
    /// last change say (4,000 changes looked at one by one cost the turn of the key 4.5 ms); else `several folders`.
    private static func place(of changes: [FileOperations.Change]) -> String {
        func place(_ change: FileOperations.Change?) -> String {
            switch change {
            case .trashed?: return "the Trash"
            case .moved(_, let to)?, .copied(_, let to)?, .created(let to, _)?: return to.deletingLastPathComponent().lastPathComponent
            default: return ""
            }
        }
        let first = place(changes.first), last = place(changes.last)
        return first == last ? first : "several folders"
    }

    /// The batch copied every file (copying the picks). A move that ended as a copy (the file changed meanwhile) leaves
    /// the batch a move.
    private static func isCopies(_ changes: [FileOperations.Change]) -> Bool {
        !changes.isEmpty && changes.allSatisfy { if case .copied = $0 { return true } else { return false } }
    }

    /// The batch renamed its files (#125): its first change says so (a batch is of one action).
    private static func isRenames(_ changes: [FileOperations.Change]) -> Bool {
        if case .renamed? = changes.first { return true }
        return false
    }

    /// The batch exported its photos (#127): its first change says so.
    private static func isExports(_ changes: [FileOperations.Change]) -> Bool {
        if case .created? = changes.first { return true }
        return false
    }

    /// The batch rated, labelled or flagged its photos (#115): its first change says so.
    private static func isMarks(_ changes: [FileOperations.Change]) -> Bool {
        if case .tagged? = changes.first { return true }
        return false
    }

    /// `url` as the browsing set lists it, for a removal (the set finds its entry by name, then URL). The name is a string
    /// of its own, not the bridged `NSString` the URL gives, which the set's lookups would hash several times slower.
    private static func placeholder(_ url: URL) -> ImageFile {
        var name = url.lastPathComponent
        name.makeContiguousUTF8()
        return ImageFile(url: url, name: name, byteSize: 0, modified: 0, fileID: 0)
    }

    // MARK: Dispatch

    private func run(_ action: Action, context: FileActionContext) -> FileActionResult {
        let url = context.file.url
        // What is handed out goes by the name the file has now (#125: a rename the viewer does not list yet).
        let place = Self.current(url)
        switch action {
        case .undo: return undo()
        case .redo: return redo()
        default: if let refusal = refusal(of: action, context.file) { return refusal }
        }
        switch action {
        case .trash:
            // A pair's RAW and the sidecars go too, in the background (#107).
            guard context.file.companions.isEmpty else { return trashWithCompanions(context.file) }
            do {
                try operations.trash(url)
                return FileActionResult(outcome: .removed(context.file), toast: "Moved to Trash · ⌘Z",
                                        changed: ChangedFolders { [url.deletingLastPathComponent()] })
            } catch {
                return .failed("\(error)")
            }
        case .delete: return deletePermanently(context)
        case .move(let target): return transfer(target, copy: false, context: context)
        case .copy(let target): return transfer(target, copy: true, context: context)
        case .reveal:
            revealFiles([place])
            return FileActionResult(toast: "Shown in Finder")
        case .copyPath:
            copyString(place.deletingLastPathComponent().path + "/" + FileOperations.letters(of: place))
            return FileActionResult(toast: "Copied path")
        case .copyName:
            copyString(FileOperations.letters(of: place))
            return FileActionResult(toast: "Copied name")
        case .copyImage:
            copyImage(place)
            return FileActionResult(toast: "Copied image")
        case .openWith(let app): return openWith(app, [context.file])
        case .openWithChooser: return chooseApp(for: place, in: context.window)
        case .exec(let template): return exec(template, on: place, context: context)
        case .configFile: return openConfigFile()
        case .reloadConfig: return reloadConfig()
        case .makeDefault: return makeDefault()
        default: return marking(action).map { tag(context, $0) } ?? FileActionResult()
        }
    }

    private func describe(_ change: FileOperations.Change, undo: Bool) -> FileActionResult {
        let verb = undo ? "Undo" : "Redo"
        switch change {
        case .trashed(let original, _):
            return undo
                ? FileActionResult(outcome: .restored(FileOperations.imageFile(at: original)), toast: "\(verb): Move to Trash")
                : FileActionResult(outcome: .removed(FileOperations.imageFile(at: original)), toast: "\(verb): Move to Trash")
        case .moved(let from, let to):
            let name = to.deletingLastPathComponent().lastPathComponent
            return undo
                ? FileActionResult(outcome: .restored(FileOperations.imageFile(at: from)), toast: "\(verb): Move to \(name)")
                : FileActionResult(outcome: .removed(FileOperations.imageFile(at: from)), toast: "\(verb): Move to \(name)")
        case .copied(_, let to):
            return FileActionResult(toast: "\(verb): Copy to \(to.deletingLastPathComponent().lastPathComponent)")
        case .tagged(let url, let before, let after):
            // The sidecar the action wrote goes back to what it held (or gets the action's values again): its rating
            // reaches the marks once written (`onSidecarWritten`).
            if !sidecarUndo.isEmpty || !sidecarRedo.isEmpty { sidecarFollows(url, before: before, after: after, undo: undo) }
            return FileActionResult(outcome: .changed(FileOperations.imageFile(at: url), marks: marks(of: undo ? before : after)),
                                    toast: "\(verb): Tags")
        case .renamed(let from, let to):
            return FileActionResult(outcome: .renamed(Renames([undo ? (from: to, to: from) : (from: from, to: to)])),
                                    toast: "\(verb): Rename to \(to.lastPathComponent)")
        case .sidecar: return FileActionResult()  // never but with the marks of its photo
        case .turned:
            return FileActionResult(toast: "\(verb): Save Rotation")  // the photo's new version is its caller's (`SlowResult.turned`)
        case .created(let url, _): return FileActionResult(toast: "\(verb): Export \(url.lastPathComponent)")
        case .batch(let changes):
            // Batches run in the background (`takeSlowUndo`, `takeSlowRedo`): not expected here.
            return FileActionResult(outcome: .batchEnded([]), toast: "\(verb): " + Self.batchText(changes))
        }
    }

    // MARK: Trash, delete, move, copy

    /// Why `action` does nothing with `file` now, after a rename (#125) or while it is being copied (#244); nil when it goes
    /// ahead.
    private func refusal(of action: Action, _ file: ImageFile) -> FileActionResult? {
        switch action {
        case .undo, .redo, .configFile, .reloadConfig, .makeDefault: return nil  // not about the photo
        case .copy: return renamedSinceListed(file)
        case .trash, .delete, .move: return renamedSinceListed(file) ?? stillCopies([file]).map { .failed($0) }
        default: return Self.gone(file).map { .failed($0) }
        }
    }

    /// Why `file` is not trashed, deleted, moved or copied now: it, its RAW or a sidecar has another name than the listing
    /// says (#125), whose old one may be another photo's by now, or a rotation is on its way into it (#126), which must find it
    /// where it is. The toast says what to wait for. `asked`: the file ID found there before a question was answered, during
    /// which the listing may have come: a name that was not the photo's then is not the photo's either.
    private func renamedSinceListed(_ file: ImageFile, asked: UInt64? = nil) -> FileActionResult? {
        if writing == file.url, let still = stillCopies([file]) { return .failed(still) }
        if Self.isListed(file), asked == nil || asked == FileOperations.imageFile(at: file.url).fileID { return nil }
        return .failed(Self.gone(file) ?? busyBatch ?? Self.stillReading)
    }

    private static let stillReading = "Still reading the folder: try again in a moment"

    /// Asks before `file.delete`: its message and informative text, true to delete. An alert; tests answer it.
    lazy var confirmDelete: (_ message: String, _ informative: String) -> Bool = { [unowned self] message, informative in
        question(message, informative, "Delete", .critical).runModal() == .alertFirstButtonReturn
    }

    /// The alert that asks before photos go, or for a name (`renameSheet`): `button`, on Return, or Cancel, on Escape. One
    /// that a command of another app raised (#134) comes unasked, so `button` has no key: a Return typed for the viewer
    /// (full screen) must not answer it (as in `InstallAlert`). Making it shows nothing.
    func question(_ message: String, _ informative: String, _ button: String,
                  _ style: NSAlert.Style = .warning) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.alertStyle = style
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        if followed != nil { alert.buttons[0].keyEquivalent = "" }
        return alert
    }

    private func deletePermanently(_ context: FileActionContext) -> FileActionResult {
        let companions = context.file.companionURLs
        // A photo's companions (#107) never go for good: the Trash, as a change ⌘Z puts back. The alert says so.
        let informative = companions.isEmpty ? "This cannot be undone. Use Move to Trash (⌘⌫) to keep the option."
            : "This cannot be undone. \(Self.names(context.file.companions)) "
                + "\(companions.count == 1 ? "goes" : "go") to the Trash (⌘Z puts \(companions.count == 1 ? "it" : "them") "
                + "back). Use Move to Trash (⌘⌫) to keep the option."
        let url = context.file.url, folder = url.deletingLastPathComponent()
        let asked = FileOperations.imageFile(at: url).fileID
        guard confirmDelete("Delete “\(context.file.name)” permanently?", informative) else { return .dismissed }
        if let refusal = renamedSinceListed(context.file, asked: asked) ?? stillCopies([context.file]).map({ .failed($0) }) {
            return refusal
        }
        do {
            try FileManager.default.removeItem(at: url)
            let changed = ChangedFolders { [folder] }
            guard !companions.isEmpty else {
                return FileActionResult(outcome: .removed(context.file), toast: "Deleted \(context.file.name)", changed: changed)
            }
            let operation = begins("moving \(Self.names(context.file.companions)) to the Trash", context.file, leaves: true,
                                   halfway: ChangedFolders(elsewhere: true) { [folder] })
            inBackground(operation, removes: nil, work: {
                try FileOperations.trash(companions[0], companions: Array(companions.dropFirst()))
            })
            return FileActionResult(outcome: .removed(context.file), toast: "Deleted \(context.file.name), "
                                    + "\(Self.names(context.file.companions)) moved to the Trash", changed: changed)
        } catch {
            return .failed("Cannot delete \(context.file.name): \(error.localizedDescription)")
        }
    }

    enum Destination {
        /// `made`: the folder panel's New Folder made it while the panel was open.
        case folder(URL, made: Bool = false)
        /// No folder: the picker was dismissed, or why there is none.
        case none(FileActionResult)
    }

    /// The folder of a move or copy target: the picker (`ask`, headed `title`; its folder panel's button says `prompt`),
    /// the previous destination (`last`), a slot or a path.
    private func destination(_ target: String, title: String, prompt: String, context: FileActionContext) -> Destination {
        switch target {
        case "ask":
            guard let chosen = askDestination(title: title, prompt: prompt, context: context) else {
                return .none(.dismissed)
            }
            return .folder(chosen.folder, made: chosen.made)
        case "last":
            guard let last = lastDestination else { return .none(.failed("No previous destination yet")) }
            return .folder(last)
        default:
            guard let resolved = FileOperations.destination(for: target, slots: config().slots, imageURL: context.file.url) else {
                return .none(.failed("Slot \(target) is not set: add it under [slots] in config.toml"))
            }
            return .folder(resolved)
        }
    }

    private func transfer(_ target: String, copy: Bool, context: FileActionContext) -> FileActionResult {
        let folder: URL
        let chosenNew: Bool
        let asked = target == "ask" ? FileOperations.imageFile(at: context.file.url).fileID : nil
        switch destination(target, title: copy ? "Copy to…" : "Move to…", prompt: copy ? "Copy Here" : "Move Here",
                           context: context) {
        case .folder(let url, let made):
            folder = url
            chosenNew = made
        case .none(let result): return result
        }
        if let asked {
            let still = copy ? nil : stillCopies([context.file])
            if let refusal = renamedSinceListed(context.file, asked: asked) ?? still.map({ .failed($0) }) { return refusal }
        }
        if copy, let still = stillChanges(folder) { return .failed(still) }
        let mayCopy = copy ? mayCopy(into: folder) : nil
        let existed = isThere(folder)
        let placed = FileActionResult.Destination(folder: folder, made: chosenNew || !existed)
        let file = context.file
        /// `left`: what the copy is without (#244).
        func toast(for change: FileOperations.Change, without left: [String] = []) -> String {
            var renamed = ""
            var endedAsCopy = false
            switch change {
            case .moved(_, let to), .copied(_, let to):
                if to.lastPathComponent != file.name { renamed = " as \(to.lastPathComponent)" }
                // A move whose original another app changed meanwhile (saved a new version) ends as a copy.
                if case .copied = change { endedAsCopy = !copy }
            default: break
            }
            let text = endedAsCopy
                ? "\(file.name) changed during the move: copied to \(folder.lastPathComponent)\(renamed), original left as it is"
                : "\(copy ? "Copied" : "Moved") to \(folder.lastPathComponent)\(renamed)"
                    + (left.isEmpty ? "" : " without \(Self.names(left))")
            return text + (existed ? "" : " (new folder)") + " · ⌘Z"
        }
        /// The result of a finished move. One that ended as a copy leaves the original in its folder, so the
        /// viewer keeps its entry (or gets it back, when it dropped the file as the move began).
        func moved(_ change: FileOperations.Change, viewerDroppedIt: Bool) -> FileActionResult {
            var stays = false
            if case .copied = change { stays = FileManager.default.fileExists(atPath: file.url.path) }
            let outcome: FileActionOutcome = viewerDroppedIt
                ? (stays ? .restored(FileOperations.imageFile(at: file.url)) : .unchanged)
                : (stays ? .unchanged : .removed(file))
            return FileActionResult(outcome: outcome, toast: toast(for: change), ending: stays ? .incomplete : .done)
        }
        // A photo with companions (#107): all of them in the background, as one change.
        if !file.companions.isEmpty {
            lastDestination = folder
            return transferWithCompanions(file, to: folder, copy: copy, mayCopy: mayCopy, placed: placed,
                                          toast: toast(for:without:))
        }
        // A copy, or a move to another volume, moves bytes: do it off the main thread. The viewer advances
        // at once; the change has its place on the undo stack from now on (#229), and a failure puts the file back.
        let folders = { copy ? [folder] : [file.url.deletingLastPathComponent(), folder] as Set<URL> }
        if copy || isBusy(folder) || FileOperations.crossesVolumes(file.url, folder) {
            lastDestination = folder
            let changed = ChangedFolders(elsewhere: true, folders)
            let work = began()
            let doing = "\(copy ? "copying" : "moving") \(file.name) to \(folder.lastPathComponent)"
            let operation = begins(doing, file, to: folder, leaves: !copy)
            let owner = WeakFileActions(self)
            DispatchQueue.global(qos: .userInitiated).async {
                operation.changes?.lookUp()
                let result = Result {
                    try mayCopy?([])
                    return try FileOperations.transfer(file.url, companions: [], toFolder: folder, copy: copy)
                }
                changed.lookUp()
                DispatchQueue.main.async {
                    guard let actions = owner.value else { return }
                    actions.ends(operation)
                    defer { actions.ended(work) }
                    var late = FileActionResult()
                    switch result {
                    case .success(let done):
                        actions.operations.record(done, at: operation.place)
                        if !copy { late = moved(done.change, viewerDroppedIt: true) }
                    case .failure(let error):
                        late = FileActionResult(outcome: copy ? .unchanged : .restored(file), toast: "\(error)",
                                                ending: .incomplete, endsUndos: actions.dropped(operation))
                    }
                    late.changed = changed
                    actions.report(late, work, of: operation)
                }
            }
            return FileActionResult(outcome: copy ? .unchanged : .removed(file),
                                    toast: copy ? "Copied to \(folder.lastPathComponent) · ⌘Z" : "Moving to \(folder.lastPathComponent)…",
                                    destinations: [placed])
        }
        do {
            let change = try operations.move(file.url, toFolder: folder)
            lastDestination = folder
            var result = moved(change, viewerDroppedIt: false)
            result.destinations = [placed]
            result.changed = ChangedFolders(folders)
            return result
        } catch {
            return .failed("\(error)")
        }
    }

    // MARK: A photo and its companions

    /// `file` is copied, moved, trashed or written to (`doing`) in the background from now on, with its companions: the change has
    /// its place on the undo stack, and nothing else takes one of the files. `destination`: where it goes; `mayStand`: that may be a
    /// disk that does not answer. `leaves`: its files leave their folder.
    private func begins(_ doing: String, _ file: ImageFile, to destination: URL? = nil, mayStand: Bool = true, leaves: Bool,
                        halfway: ChangedFolders? = nil, writes: URL? = nil) -> InFlight {
        let photos = PhotosOnTheWay { [PhotosOnTheWay.Photo(file, leaves: leaves, to: destination)] }
        return begins(InFlight(doing, at: operations.begin { $0 == file.url || file.companionURLs.contains($0) }, isAwaited: true,
                               to: mayStand ? destination : nil, holds: { photos.photo(of: $0, parted: $1) != nil },
                               changes: leaves ? ChangedFolders(elsewhere: true) { [file.url.deletingLastPathComponent()] } : nil,
                               halfway: halfway, photos: photos, holdsListings: halfway != nil, writes: writes))
    }

    /// Nothing came of `operation`: the next undo is of the change before it. Returns `FileActionResult.endsUndos`.
    private func dropped(_ operation: InFlight) -> FileOperations.Since? {
        defer { operations.drop(operation.place) }
        return operations.since(operation.place)
    }

    /// `file.trash` of a photo with companions (#107): the photo and then each companion to the Trash (never deleted), in
    /// the background, as one change: one undo puts them all back. The viewer takes the photo out at once; a failure of
    /// the photo itself puts it back.
    private func trashWithCompanions(_ file: ImageFile) -> FileActionResult {
        let companions = file.companionURLs, folder = file.url.deletingLastPathComponent()
        let operation = begins("moving \(file.name) to the Trash", file, leaves: true,
                               halfway: ChangedFolders(elsewhere: true) { [folder] })
        inBackground(operation, removes: file, work: {
            try FileOperations.trash(file.url, companions: companions)
        })
        return FileActionResult(outcome: .removed(file), toast: "Moved to Trash with \(Self.names(file.companions)) · ⌘Z")
    }

    /// `file.move` / `file.copy` of a photo with companions (#107): each file in the background, the companions under the
    /// name the photo got, as one change. A move takes the photo out at once; a failure of the photo itself puts it
    /// back, and a move that ended as a copy (the photo changed meanwhile) leaves it where it was.
    private func transferWithCompanions(
        _ file: ImageFile, to folder: URL, copy: Bool, mayCopy: (([ImageFile]) throws -> Void)?,
        placed: FileActionResult.Destination, toast: @escaping (FileOperations.Change, _ without: [String]) -> String
    ) -> FileActionResult {
        let companions = file.companionURLs, from = file.url.deletingLastPathComponent()
        // Across volumes the bytes take a while: say so now, and that it is done when it is.
        let slow = !copy && (isBusy(folder) || FileOperations.crossesVolumes(file.url, folder))
        let doing = "\(copy ? "copying" : "moving") \(file.name) to \(folder.lastPathComponent)"
        let operation = begins(doing, file, to: folder, mayStand: copy || slow, leaves: !copy,
                               halfway: ChangedFolders(elsewhere: true, copiedFrom: { [from] }) {
                                   copy ? [folder] : [from, folder]
                               })
        inBackground(operation, removes: copy ? nil : file, work: {
            try mayCopy?([])
            return try FileOperations.transfer(file.url, companions: companions, toFolder: folder, copy: copy)
        }, finished: { done in
            let change = done.change
            switch change {
            case .copied where !copy && FileManager.default.fileExists(atPath: file.url.path):
                // A move that ended as a copy: the photo stayed.
                return FileActionResult(outcome: .restored(FileOperations.imageFile(at: file.url)), toast: toast(change, []),
                                        ending: .incomplete)
            case .moved(_, let to), .copied(_, let to):
                // Renamed, or a move across volumes, which said only that it began; or a copy without a file it was to have.
                return to.lastPathComponent == file.name && !slow && done.left.isEmpty ? nil
                    : FileActionResult(toast: toast(change, done.left))
            default:
                return nil
            }
        })
        return FileActionResult(outcome: copy ? .unchanged : .removed(file),
                                toast: slow ? "Moving to \(folder.lastPathComponent) with \(Self.names(file.companions))…"
                                    : "\(copy ? "Copied" : "Moved") to \(folder.lastPathComponent) with "
                                    + "\(Self.names(file.companions)) · ⌘Z",
                                destinations: [placed])
    }

    /// Run `work` (a photo's files: renames, copies, a write) on a utility queue, then on the main thread record its change, at
    /// the place `operation` has, and report what `finished` makes of it, with the companions that failed. When `work` throws (the
    /// photo itself could not go), `removes`, the photo the viewer took out as it began, comes back, with the reason. `renames`: a
    /// rename (#125). `into`: the folder that gets a new file, of an operation that has nothing halfway in any.
    private func inBackground(_ operation: InFlight, removes: ImageFile?, renames: Bool = false, into folder: URL? = nil,
                              on queue: DispatchQueue = .global(qos: .utility),
                              work: @escaping @Sendable () throws -> FileOperations.Grouped,
                              finished: @escaping (FileOperations.Grouped) -> FileActionResult? = { _ in nil }) {
        let changed = operation.halfway ?? folder.map { folder in ChangedFolders(elsewhere: true) { [folder] } }
        let followed = began()
        if renames { isRenaming = true }
        let owner = WeakFileActions(self)
        let started = Trace.now()
        let running = self.work
        running.begin()
        queue.async {
            changed?.lookUp()
            operation.changes?.lookUp()
            let result = Result { try work() }
            running.end()
            DispatchQueue.main.async {
                guard let actions = owner.value else { return }
                actions.ends(operation)
                if renames { actions.isRenaming = false }
                defer { actions.ended(followed) }
                Trace.log(String(format: "photo's files: done in %.1f ms", Trace.ms(since: started)))
                switch result {
                case .success(let grouped):
                    if renames { actions.renamesLanded(grouped.renames, since: operation.place.serial) }
                    actions.operations.record(grouped, at: operation.place)
                    var late = finished(grouped) ?? FileActionResult()
                    late.changed = changed
                    if let failed = Self.first(of: grouped.failures) {
                        late.toast = late.toast.map { $0 + " · " + failed } ?? failed
                        late.toastSeconds = 6
                        if !renames || grouped.isSplit { late.ending = .incomplete }  // else what there is to say of a rename
                    }
                    actions.report(late, followed, of: operation)
                case .failure(let error):
                    let outcome: FileActionOutcome = removes.map { .restored($0) } ?? .unchanged
                    actions.report(FileActionResult(outcome: outcome, toast: "\(error)", ending: .failed, changed: changed,
                                                    endsUndos: actions.dropped(operation)), followed, of: operation)
                }
            }
        }
    }

    /// `file.save_rotation` (#126): `turn`, what the view turns the `shown` version of `file` by, goes into the file, by what its
    /// header says. The JPEG of a pair alone: its RAW is the original, which nothing writes to.
    func saveRotation(_ file: ImageFile, by turn: CGImagePropertyOrientation, shown: FileStamp) -> FileActionResult {
        if let renamed = renamedSinceListed(file) { return renamed }
        if let busy = stillCopies([file]) ?? busy { return .failed(busy) }
        let folder = file.url.deletingLastPathComponent()
        let raw = file.pairedRAW.map { " · \($0.lastPathComponent) keeps its orientation" } ?? ""
        let operation = begins("saving the rotation of \(file.name)", file, leaves: false,
                               halfway: ChangedFolders(elsewhere: true) { [folder] }, writes: file.url)
        inBackground(operation, removes: nil, work: {
            try FileOperations.turn(file.url, by: turn, shown: shown)
        }, finished: { done in
            done.turned.map {
                FileActionResult(outcome: .turned($0), toast: "Rotation saved\(raw) · ⌘Z", toastSeconds: raw.isEmpty ? nil : 2.5)
            }
        })
        return FileActionResult()
    }

    /// `IMG_0042.CR3`, `IMG_0042.CR3 and IMG_0042.xmp`: a photo's companions, as a toast names them.
    static func names(_ companions: [String]) -> String {
        guard companions.count > 1 else { return companions.first ?? "" }
        return companions.dropLast().joined(separator: ", ") + " and " + companions[companions.count - 1]
    }

    // MARK: Copy all picks, or the photos the filter keeps

    /// What a copy of several photos copies: the picks (`file.copy_picks`), the photos the filter keeps (`file.copy_filtered`) or
    /// those selected in the thumbnail grid (`batch.selected:file.copy`), and what its toasts call them.
    struct CopiedPhotos {
        let filter: BrowseFilter
        /// These and no others, whatever their marks are: no tag is read.
        var exact: [ImageFile]?
        /// `pick` / `photo`, and the plural.
        let one: String
        let many: String
        /// The toast when the viewer knows of none to copy.
        let noneYet: String
        /// The summary's reason when the copy's own read of the tags finds none.
        let noneNow: String

        static let picks = CopiedPhotos(filter: .picks, one: "pick", many: "picks",
                                        noneYet: "No picks to copy yet: P picks the photo on screen",
                                        noneNow: "no photo of the folder is flagged Pick now")

        /// The photos `filter` keeps (the picks-only view's are the picks).
        static func filtered(_ filter: BrowseFilter) -> CopiedPhotos {
            guard filter != .picks else { return .picks }
            return CopiedPhotos(filter: filter, one: "photo", many: "photos",
                                noneYet: "Nothing to copy: no photo matches \(filter.name)",
                                noneNow: "no photo of the folder matches \(filter.name) now")
        }

        /// The photos selected in the grid. (There are some: `runBatch`.)
        static func selected(_ files: [ImageFile]) -> CopiedPhotos {
            CopiedPhotos(filter: BrowseFilter(), exact: files, one: "photo", many: "photos", noneYet: "", noneNow: "")
        }
    }

    /// A job of many files in the background (copying the picks, trashing or moving the rejects, the undo or redo of such
    /// a batch, a print): how many of how many files are done (set on its thread), the timer whose toasts show it, and what
    /// they say.
    private final class ProgressJob: @unchecked Sendable {
        /// What a refused action says it is still doing: `copying the picks`, `moving the rejects to the Trash`.
        let busy: String
        /// Its change joins the undo stack once it is done. Not a print's (#133), which changes nothing and may take minutes.
        let joinsUndo: Bool
        /// The progress toast's text for `done` of `total` files.
        let text: (_ done: Int, _ total: Int) -> String
        var timer: Timer?
        private let lock = NSLock()
        private var doneCount = 0
        private var totalCount: Int?
        private var cancelled = false
        private var losing = false
        /// When it last did a file, or learned how many there are.
        private var moved = Date()
        private var chosen: PhotosOnTheWay?
        /// The command an `exec:` batch runs now, which a stop terminates.
        private var running: Process?

        /// Esc asked it to stop (#124): it ends before its next file, and what it did stays done (and undoable).
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        /// It exports into a folder that an undo takes files out of (`end(_:exportingInto:)`), which stopped it.
        var losesExports: Bool { lock.withLock { losing } }

        /// Stop before the next file; an `exec:` batch's running command is terminated too.
        func cancel(losingExports: Bool = false) {
            lock.lock()
            cancelled = true
            if losingExports { losing = true }
            let process = running
            lock.unlock()
            if let process { terminate(process) }
        }

        /// The `exec:` command that runs now (nil: none); one that starts after a stop is terminated at once.
        func setRunning(_ process: Process?) {
            lock.lock()
            running = process
            let stop = cancelled
            lock.unlock()
            if stop, let process { terminate(process) }
        }

        /// Terminate `process`'s group, and again every half second while it is still waited for: a shell that forks its
        /// next command as the signal arrives dies without it, and that command, holding the error pipe, would keep the
        /// batch waiting until it ends.
        private func terminate(_ process: Process) {
            FileOperations.terminate(process)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                if self.running === process { self.terminate(process) }
            }
        }

        init(busy: String, joinsUndo: Bool = true, text: @escaping (_ done: Int, _ total: Int) -> String) {
            self.busy = busy
            self.joinsUndo = joinsUndo
            self.text = text
        }

        /// Files done so far, of `total` (nil while the tags are being read).
        var progress: (done: Int, total: Int?) {
            lock.lock()
            defer { lock.unlock() }
            return (doneCount, totalCount)
        }

        func setTotal(_ n: Int) {
            lock.lock()
            totalCount = n
            moved = Date()
            lock.unlock()
        }

        func setDone(_ n: Int) {
            lock.lock()
            doneCount = n
            moved = Date()
            lock.unlock()
        }

        var movedOn: Date { lock.withLock { moved } }

        func setChosen(_ chosen: PhotosOnTheWay) {
            chosen.find()
            lock.withLock { self.chosen = chosen }
        }

        /// Whether the photo at `place` of its order (nil: of none) is still to be done; once it is stopped, only the one it is
        /// at.
        func isYetToDo(_ place: Int?) -> Bool {
            guard let place else { return false }
            return lock.withLock { cancelled ? place == doneCount : place >= doneCount }
        }

        /// The photos it copies; nil until it has read which.
        var copied: PhotosOnTheWay? { lock.withLock { chosen } }

        /// Whether it has yet to copy the photo that `find` finds; nil until it has read which it copies.
        func isCopying(_ find: (PhotosOnTheWay) -> Int?) -> Bool? { copied.map { isYetToDo(find($0)) } }
    }

    /// The job running in the background (copying the picks, trashing or moving the rejects, marking many photos, a print), which
    /// Esc stops: one at a time.
    private var job: ProgressJob?
    /// Seconds between progress toasts while a batch runs (they also keep the toast on screen).
    private static let progressInterval = 0.5

    /// The folders the undo or the redo of `change` changes, off the main thread or not; nil for a mark, which changes none (of
    /// a batch of marks, those of its photos: their sidecars).
    /// `isRedo`: with those that it copies from again. An undo leaves these alone: their disk may not answer any more.
    private static func folders(of change: FileOperations.Change, elsewhere: Bool = false,
                                isRedo: Bool = false) -> ChangedFolders? {
        if case .tagged = change { return nil }
        let changes = { if case .batch(let changes) = change { changes } else { [change] } }
        let folders = {
            var folders: Set<URL> = []
            for change in changes() {
                switch change {
                case .trashed(let url, _), .tagged(let url, _, _), .renamed(let url, _), .copied(_, let url), .turned(let url, _, _),
                     .created(let url, _):
                    folders.insert(url.deletingLastPathComponent())
                case .moved(let from, let to): folders.formUnion([from.deletingLastPathComponent(), to.deletingLastPathComponent()])
                case .sidecar, .batch: break
                }
            }
            return folders
        }
        let sources = {
            Set(changes().compactMap { if case .copied(let from, _) = $0 { from.deletingLastPathComponent() } else { nil } })
        }
        return ChangedFolders(elsewhere: elsewhere, copiedFrom: isRedo ? sources : nil, folders)
    }

    /// The job whose progress the toasts show: the one that began last, since the undo of a batch runs beside a print (#133).
    private weak var toasting: ProgressJob?

    /// Show `progress` every `progressInterval` until its timer is invalidated or another job begins, as `.update` toasts:
    /// each only while the toast before it is still on screen.
    private func startToasts(_ progress: ProgressJob) {
        toasting = progress
        let timer = Timer(timeInterval: Self.progressInterval, repeats: true) { [weak self] _ in
            let state = progress.progress
            guard let self, self.toasting === progress, let total = state.total else { return }
            self.onLateResult?(FileActionResult(toast: progress.text(state.done, total), progress: .update))
        }
        RunLoop.main.add(timer, forMode: .common)
        progress.timer = timer
    }

    /// Esc (#124): ask the job that runs (copying the picks, trashing or moving the rejects, a `batch.*` action, a print) to
    /// stop before its next file; an `exec:` batch's command is terminated. True while one runs, asked already or not, so
    /// that another Esc while it is stopping does nothing else. A batch's summary says how many it left; of a print that is
    /// stopped nothing is left.
    func stopBatch() -> Bool {
        guard let job else { return false }
        if !job.isCancelled {
            job.cancel()
            Trace.log("batch: stop asked (\(job.busy))")
        }
        return true
    }

    /// A batch runs (copying the picks, trashing or moving the rejects), or a batch's undo or redo, or a rename (#125) or a print
    /// (#133), whose files a batch would look for where they are not or take away, or a photo is being written to (#126), which
    /// may be of the batch: why another batch cannot start now.
    var busyBatch: String? {
        Self.busy(inFlight.filter { isRenaming || $0.progress != nil || $0.writes != nil }) ?? printing
    }

    /// While a rename runs (`busyBatch`): why the picks are not handed out, some under names they lose a moment later.
    var busyRename: String? { isRenaming ? busyBatch : nil }

    /// `file.copy_picks:<target>`, `file.copy_filtered:<target>` and a batch's copy: the folder to copy the browsing set's `count` picks
    /// (or `photos`) to (`ask`: the picker, headed "Copy 37 Picks to…"), or why there is none.
    func copyDestination(_ target: String, count: Int, of photos: CopiedPhotos, context: FileActionContext) -> Destination {
        if let busyBatch { return .none(.failed(busyBatch)) }
        guard count > 0 else { return .none(.failed(photos.noneYet)) }
        let noun = (count == 1 ? photos.one : photos.many).capitalized
        let chosen = destination(target, title: "Copy \(count) \(noun) to…", prompt: "Copy \(noun) Here", context: context)
        if case .folder(let folder, _) = chosen, let still = stillChanges(folder) { return .none(.failed(still)) }
        return chosen
    }

    /// Copy every one of `photos` in `listing` (the browsing set, of which the viewer knows `count`) into `folder`, in its
    /// order, with `FileOperations.copyAll`: nothing is replaced (a taken name gets a number) and a photo the folder
    /// already holds is skipped. It runs on a utility queue, so on a slow disk its reads yield to the viewer's decodes.
    /// The tags are read again first (≈ 40 ms for 5,000 files): another app may have changed them since the viewer
    /// read them, and what is copied is what the files say; `onRead` gets that read on the main thread. A toast shows
    /// the progress, then a summary. The copies join the undo stack as one change: ⌘Z puts them all in the Trash.
    /// With `[rating] xmp` (#108) the read takes the RAW sidecars' ratings too, and the ratings the files carry from
    /// `known` (the viewer's marks: the metadata sweep found them), so that a rating filter copies what it shows.
    /// `incomplete`: the photos that `listing` may have without their RAW or a sidecar. Nothing is copied when that read finds
    /// one of these, or one that is still on its way. Photos chosen by hand (`CopiedPhotos.exact`) are `listing`: no tag is read,
    /// and one whose file is another by its turn is left alone (`requireAsListed`).
    func copy(_ photos: CopiedPhotos, of listing: [ImageFile], count: Int, to folder: URL, known: PickSet,
              incomplete: [ListedHalfway] = [], onRead: @escaping (PicksRead) -> Void) -> FileActionResult {
        lastDestination = folder
        let folderName = folder.lastPathComponent
        let job = ProgressJob(busy: "copying the \(photos.many)") { done, total in
            "Copying \(photos.many) to \(folderName): \(done) of \(total)…"
        }
        self.job = job
        let changed = ChangedFolders(elsewhere: true, copiedFrom: { Set(listing.map { $0.url.deletingLastPathComponent() }) }) {
            [folder]
        }
        let work = began()
        startToasts(job)
        let owner = WeakFileActions(self)
        let onRead = MainThreadCallback(call: onRead)
        let started = Trace.now()
        let star = config().starCharacter
        let sidecars = config().ratingXMP
        let filter = photos.filter
        // Until its own read says which photos it copies, those the viewer knows of. (Asked for by an undo that goes past it alone.)
        lazy var exact = photos.exact.map { Set($0.map(\.url)) }
        let isToCopy = { (url: URL) in exact?.contains(url) ?? filter.matches(known.marks(of: url)) }
        let place = operations.begin { url in job.isCopying { $0.photo(at: url) } ?? isToCopy(url) }
        // The changes recorded while it copies (a photo flagged meanwhile) stay above its own: they came after it.
        let mayCopy = mayCopy(into: folder)
        let operation = begins(InFlight(job.busy, at: place, to: folder, holds: { file, parted in
            job.isCopying { $0.photo(of: file, parted: parted) } ?? (!parted && isToCopy(file.url))
        }, halfway: changed, photos: job.copied, reads: listing.map(\.url), holdsListings: false, progress: job))
        DispatchQueue.global(qos: .utility).async { [versions] in
            changed.lookUp()
            let chosen: [ImageFile]
            if let exact = photos.exact {
                chosen = exact
            } else {
                // One that another app has just renamed or taken away stays among them, and the summary names it.
                var read = FileOperations.readPicks(of: listing, known: known, star: star, sidecars: sidecars)
                if sidecars { read.marks.takeFileRatings(from: known) }
                chosen = read.marks.filter(listing, by: filter)
                DispatchQueue.main.async { [read] in onRead.call(read) }
            }
            job.setTotal(chosen.count)
            job.setChosen(PhotosOnTheWay { chosen.map { PhotosOnTheWay.Photo($0, to: folder) } })
            var result = FileOperations.BatchCopy(), refusal: Error?
            do {
                try mayCopy?(chosen)
                if incomplete.contains(where: { $0.has(oneOf: chosen) }) {
                    throw FileOperations.Failure(Self.stillReading)
                }
                result = FileOperations.copyAll(chosen.map(\.url), companions: chosen.map(\.companionURLs), toFolder: folder,
                                                check: {
                                                    guard photos.exact != nil else { return }
                                                    try FileOperations.requireAsListed(chosen[$0], versions)
                                                },
                                                stop: { job.isCancelled }) { job.setDone($0) }
            } catch { refusal = error }
            DispatchQueue.main.async {
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                defer { actions.ended(work) }
                actions.operations.record(result.batch, at: operation.place)
                Trace.log(String(format: "copy %@: %d to %@ in %.1f ms: %d copied, %d renamed, %d already there, %d failed",
                                 photos.many, chosen.count, folderName, Trace.ms(since: started), result.copied,
                                 result.renamed, result.alreadyThere, result.failures.count))
                for failure in result.failures { Trace.log("copy \(photos.many): \(failure)") }
                var summary = refusal.map { .failed("\($0)") }
                    ?? Self.summary(of: result, total: chosen.count, folder: folderName, photos: photos)
                summary.changed = changed
                actions.report(summary, work, of: operation)
            }
        }
        return FileActionResult(toast: "Copying \(count) \(count == 1 ? photos.one : photos.many) to \(folderName)…",
                                progress: .start)
    }

    /// The toast after copying the picks (or the photos the filter keeps), e.g. `Copied 37 picks to Selects · 1 saved
    /// under a new name (IMG_0042 2.jpg) · ⌘Z`.
    static func summary(of result: FileOperations.BatchCopy, total: Int, folder: String,
                        photos: CopiedPhotos = .picks) -> FileActionResult {
        guard total > 0 else { return FileActionResult(toast: "Nothing to copy: \(photos.noneNow)", toastSeconds: 2.5, ending: .failed) }
        return summary(of: result, total: total, folder: folder, Noun(one: photos.one, many: photos.many), done: "copied")
    }

    /// The toast after a batch of copies, or of exports (`done`: `exported`), which says how large those are and names every
    /// photo of which there is none, as far as a toast has room: `Exported 34 of 37 picks to Web · 48 MB · 3 failed: Cannot
    /// export IMG_0042.CR3: Damaged file or not an image (also IMG_0050.CR3, IMG_0061.jpg) · ⌘Z`.
    private static func summary(of result: FileOperations.BatchCopy, total: Int, folder: String, _ photos: Noun,
                                done: String) -> FileActionResult {
        let copied = result.copied + result.renamed
        var text: String
        if copied == 0, result.failures.isEmpty, result.stopped == 0 {
            text = total == 1 ? "The \(photos.one) is already in \(folder)"
                : "All \(total) \(photos.many) are already in \(folder)"
        } else {
            text = sentence(done) + (copied == total ? " \(photos.counted(total))" : " \(copied) of \(total) \(photos.many)")
                + " to \(folder)"
            if result.bytes > 0 { text += " · " + size(result.bytes) }
            if let name = result.firstRenamed {
                // A file of that name was there already (it is left as it is).
                text += result.renamed == 1 ? " · 1 saved under a new name (\(name))"
                    : " · \(result.renamed) saved under new names (\(name), …)"
            }
            if result.alreadyThere > 0 { text += " · \(result.alreadyThere) already there" }
            if result.stopped > 0 { text += " · stopped: \(result.stopped) not \(done)" }
            if let first = result.failures.first {
                let named = result.failed.dropFirst().prefix(12), more = result.failures.count - 1 - named.count
                text += " · \(result.failures.count) failed: \(first)"
                if !named.isEmpty {
                    text += " (also " + named.joined(separator: ", ") + (more > 0 ? " and \(more) more)" : ")")
                } else if more > 0 {
                    text += " (+\(more) more)"
                }
            }
            // One undo puts every one made in the Trash.
            if copied > 0 { text += " · ⌘Z" }
        }
        return FileActionResult(toast: text, toastSeconds: result.failures.isEmpty ? 2.5 : result.failed.count > 3 ? 12 : 6,
                                ending: ending(total - result.stopped - result.failures.count,
                                               whole: result.stopped == 0 && result.failures.isEmpty))
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    // MARK: Trash or move every reject, or every photo of a batch

    /// What a batch's toasts call its photos: `reject` / `rejects`, `pick` / `picks`, `photo` / `photos`.
    struct Noun: Equatable {
        let one: String
        let many: String
        /// Each was picked for what it shows: one whose file is another by its turn is left alone, and named (`check`).
        var asListed = false

        static let rejects = Noun(one: "reject", many: "rejects")
        static let picks = Noun(one: "pick", many: "picks")
        static let photos = Noun(one: "photo", many: "photos")
        /// Those selected in the thumbnail grid (#115).
        static let selected = Noun(one: "photo", many: "photos", asListed: true)

        func counted(_ count: Int) -> String { "\(count) \(count == 1 ? one : many)" }

        /// `3 photos`, `2 of 3 photos`.
        func counted(_ count: Int, of total: Int) -> String { (count == total ? "" : "\(count) of ") + counted(total) }

        /// Throws for one of `files` that is not to be touched any more: asked when its turn comes.
        func check(_ files: [ImageFile], _ versions: OwnVersions) -> (Int) throws -> Void {
            { if asListed { try FileOperations.requireAsListed(files[$0], versions) } }
        }
    }

    /// Where every reject (or every photo of a `batch.*:file.trash` or `file.move`) goes: the Trash, a folder (the
    /// picker's, or the last one), or a slot or path that each photo's folder resolves (a relative one, `./_rejects`, is a
    /// folder next to each photo, as a move of that photo alone).
    enum BatchDestination {
        case trash
        case folder(URL, made: Bool)
        case target(String)

        /// The folder that the photo at `url` goes to; nil: none (the Trash).
        func folder(for url: URL, slots: [String: String]) -> URL? {
            switch self {
            case .trash: nil
            case .folder(let folder, _): folder
            case .target(let target): FileOperations.destination(for: target, slots: slots, imageURL: url)
            }
        }

        /// The folders that photos in `folders` go to.
        func folders(for folders: Set<URL>, slots: [String: String]) -> Set<URL> {
            Set(folders.compactMap { folder(for: $0.appendingPathComponent("photo", isDirectory: false), slots: slots) })
        }

        /// The one that `files` all go to, which asks none of them, or those next to each.
        func folders(for files: [ImageFile], slots: [String: String]) -> Set<URL> {
            if case .target(let target) = self, FileOperations.isRelative(slot: slots[target] ?? target) {
                return folders(for: FileActions.folders(of: files), slots: slots)
            }
            return Set([files.first.flatMap { folder(for: $0.url, slots: slots) }].compactMap { $0 })
        }
    }

    /// The folders that `files` are in. Those of a folder follow each other: thousands of URLs without their last part cost the turn
    /// of a key a frame, and a look at where that begins an eighth of it.
    static func folders(of files: [ImageFile]) -> Set<URL> {
        var folders: Set<URL> = [], last: [UInt8] = []
        for file in files {
            var text = file.url.absoluteString
            let isSame = text.withUTF8 { text in
                let folder = text[..<(text.lastIndex(of: UInt8(ascii: "/")) ?? 0)]
                if folder.elementsEqual(last) { return true }
                last = Array(folder)
                return false
            }
            if !isSame { folders.insert(file.url.deletingLastPathComponent()) }
        }
        return folders
    }

    /// The folders that the photos of a batch go to, each looked up once for all the photos of one folder (a relative target is
    /// a folder next to each of them), and whether it was there before the first of them came. Off the main thread.
    private final class BatchFolders {
        private(set) var used: [FileActionResult.Destination] = []
        private let destination: BatchDestination, slots: [String: String]
        private var byFolder: [String: URL] = [:]

        init(_ destination: BatchDestination, slots: [String: String]) { (self.destination, self.slots) = (destination, slots) }

        func folder(for url: URL) -> URL {
            let parent = url.deletingLastPathComponent()
            if let folder = byFolder[parent.path] { return folder }
            let folder = destination.folder(for: url, slots: slots) ?? parent
            byFolder[parent.path] = folder
            if !used.contains(where: { $0.folder.path == folder.path }) {
                var made = !FileManager.default.fileExists(atPath: folder.path)
                if case .folder(_, made: true) = destination { made = true }
                used.append(FileActionResult.Destination(folder: folder, made: made))
            }
            return folder
        }
    }

    /// `file.move_rejects:<target>` (and `batch.*:file.move:<target>`): where to move the browsing set's `count` rejects
    /// (`ask`: the picker, headed "Move 4000 Rejects to…"), or nil with the reason in a toast (none when the picker was
    /// dismissed). `verb`: what the batch does with them (`Export`).
    func batchDestination(_ target: String, count: Int, of photos: Noun = .rejects, verb: String = "Move",
                          context: FileActionContext) -> (BatchDestination?, toast: String?) {
        switch target {
        case "ask":
            let noun = (count == 1 ? photos.one : photos.many).capitalized
            guard let chosen = askDestination(title: "\(verb) \(count) \(noun) to…", prompt: "\(verb) \(noun) Here",
                                              context: context) else { return (nil, nil) }
            // A slot chosen there is resolved next to each photo, as `file.move_rejects:<slot>` is: a relative one is a
            // folder in each photo's own folder, not only in the folder of the photo on screen.
            if let slot = chosen.slot { return (.target(slot), nil) }
            return (.folder(chosen.folder, made: chosen.made), nil)
        case "last":
            guard let last = lastDestination else { return (nil, "No previous destination yet") }
            return (.folder(last, made: false), nil)
        default:
            guard FileOperations.destination(for: target, slots: config().slots, imageURL: context.file.url) != nil else {
                return (nil, "Slot \(target) is not set: add it under [slots] in config.toml")
            }
            return (.target(target), nil)
        }
    }

    /// Trash every one of `rejects` (the browsing set's rejects, in its order) or move it to `destination`, one after
    /// another on a utility queue (on a slow disk the work yields to the viewer's decodes), each only if it still is
    /// flagged Reject when its turn comes (another app may have cleared the flag: such a photo stays where it is).
    /// Progress toasts, then a summary that ends the batch (`.batchEnded`); the change joins the undo stack as one, so that
    /// ⌘Z puts every reject back. The viewer takes them out of the browsing set as the batch begins (`.removedAll`).
    /// `photos` other than the rejects (a `batch.*` action, #124) are taken as they are, none skipped. Esc stops it
    /// before its next file (`stopBatch`): the rest stay, and come back with the listing at its end.
    func removeAll(_ rejects: [ImageFile], to destination: BatchDestination, photos: Noun = .rejects) -> FileActionResult {
        if let still = stillCopies(rejects) { return .failed(still) }
        let total = rejects.count
        let urls = rejects.map(\.url)
        // Each reject's companions go with it (#107): a pair's RAW, the sidecars.
        let companions = rejects.contains { !$0.companions.isEmpty } ? rejects.map(\.companionURLs) : []
        let slots = config().slots
        /// Of a target that is next to each photo, the one for the first.
        let folder = urls.first.flatMap { destination.folder(for: $0, slots: slots) }
        let place = folder?.lastPathComponent ?? "the Trash"
        if case .folder(let url, _) = destination { lastDestination = url }
        let job = ProgressJob(busy: "moving the \(photos.many) to \(place)") { done, total in
            "Moving \(photos.many) to \(place): \(done) of \(total)…"
        }
        job.setTotal(total)
        self.job = job
        let changed = ChangedFolders(elsewhere: true) {
            let from = Set(urls.map { $0.deletingLastPathComponent() })
            return from.union(destination.folders(for: from, slots: slots))
        }
        let followed = began()
        startToasts(job)
        let owner = WeakFileActions(self)
        let started = Trace.now()
        // The changes recorded while it runs (a photo trashed or flagged meanwhile) stay above its own: they came after
        // it, and the next undo reaches them first.
        let onTheWay = PhotosOnTheWay {
            rejects.map { PhotosOnTheWay.Photo($0, leaves: true, to: destination.folder(for: $0.url, slots: slots)) }
        }
        let from = ChangedFolders(elsewhere: true) { Set(urls.map { $0.deletingLastPathComponent() }) }
        let operation = begins(InFlight(job.busy, at: operations.begin { onTheWay.photo(at: $0) != nil }, to: folder,
                                        holds: { job.isYetToDo(onTheWay.photo(of: $0, parted: $1)) }, changes: from,
                                        halfway: changed, photos: onTheWay, holdsListings: true, progress: job))
        let checksRejects = photos == .rejects
        let work = work
        work.begin()
        DispatchQueue.global(qos: .utility).async { [versions] in
            onTheWay.find()
            changed.lookUp()
            from.lookUp()
            let skipping: (URL) -> Bool = { checksRejects && !FileOperations.isRejected($0) }
            let stop = { job.isCancelled || work.isStopping }
            let folders = BatchFolders(destination, slots: slots)
            let batch: FileOperations.Batch
            if case .trash = destination {
                batch = FileOperations.trashAll(urls, companions: companions, skipping: skipping,
                                                check: photos.check(rejects, versions),
                                                stop: stop) { job.setDone($0) }
            } else {
                batch = FileOperations.moveAll(urls, companions: companions, toFolder: { folders.folder(for: $0) },
                                               skipping: skipping, check: photos.check(rejects, versions), stop: stop) { job.setDone($0) }
            }
            work.end()
            let destinations = folders.used
            DispatchQueue.main.async {
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                defer { actions.ended(followed) }
                actions.operations.record(batch, at: operation.place)
                if case .target = destination, let first = destinations.first { actions.lastDestination = first.folder }
                Trace.log(String(format: "%@ to %@: %d of %d in %.1f ms, %d skipped, %d stopped, %d failed", photos.many,
                                 place, batch.count, total, Trace.ms(since: started), batch.skipped, batch.stopped,
                                 batch.failures.count))
                for failure in batch.failures { Trace.log("\(photos.many): \(failure)") }
                var summary = Self.summary(of: batch, total: total, place: place, photos: photos,
                                           newFolder: destinations.count == 1 && destinations[0].made)
                summary.destinations = destinations
                summary.changed = changed
                actions.report(summary, followed, of: operation)
            }
        }
        return FileActionResult(outcome: .removedAll(rejects), toast: "Moving \(photos.counted(total)) to \(place)…",
                                progress: .start)
    }

    /// The toast after trashing or moving the rejects, e.g. `Moved 4000 rejects to the Trash · ⌘Z`, `Moved 3998 of 4000
    /// rejects to _rejects · 1 no longer flagged Reject, left as it is · 1 failed: Cannot move IMG_0042.jpg: … · ⌘Z`.
    static func summary(of batch: FileOperations.Batch, total: Int, place: String, photos: Noun = .rejects,
                        newFolder: Bool = false) -> FileActionResult {
        let moved = batch.count
        var text = moved == total ? "Moved \(photos.counted(total)) to \(place)"
            : moved == 0 ? "No \(photos.one) moved to \(place)" : "Moved \(moved) of \(total) \(photos.many) to \(place)"
        if newFolder, moved > 0 { text += " (new folder)" }
        if batch.skipped > 0 {
            text += batch.skipped == 1 ? " · 1 no longer flagged Reject, left as it is"
                : " · \(batch.skipped) no longer flagged Reject, left as they are"
        }
        if batch.stopped > 0 { text += " · stopped: \(batch.stopped) left as \(batch.stopped == 1 ? "it is" : "they are")" }
        if let first = batch.failures.first {
            text += " · \(batch.failures.count) failed: \(first)"
                + (batch.failures.count > 1 ? " (+\(batch.failures.count - 1) more)" : "")
        }
        if moved > 0 { text += " · ⌘Z" }
        return FileActionResult(outcome: .batchEnded(batch.inPlace), toast: text,
                                toastSeconds: batch.failures.isEmpty && batch.skipped == 0 && batch.stopped == 0 ? 2.5 : 6,
                                ending: ending(moved, whole: batch.stopped == 0 && batch.failures.isEmpty))
    }

    /// What the destination picker chose: a folder (for the photo on screen), which the folder panel `made` (its New
    /// Folder), or the `slot` of that name.
    private struct Chosen {
        let folder: URL
        var made = false
        var slot: String?
    }

    /// Tests answer the destination picker instead of showing it: the tag of the item chosen in its menu (nil: dismissed).
    /// A headless viewer's dismisses it, so that no test pops a menu up.
    var pickDestination: ((NSMenu) -> Int?)?

    /// Every slot of `slots` with the folder it is for a photo at `url`, 1 to 9 first, as the slot picker and the export sheet
    /// list them.
    static func slotChoices(_ slots: [String: String], for url: URL) -> [(name: String, folder: URL, title: String)] {
        let names = slots.keys.sorted { a, b in
            switch (Int(a), Int(b)) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a < b
            }
        }
        return names.compactMap { name in
            FileOperations.destination(for: name, slots: slots, imageURL: url).map {
                (name, $0, "\(name)   \($0.lastPathComponent)  (\(slots[name]!))")
            }
        }
    }

    /// Slot picker: 1–9 (or the slot's key) choose, Return repeats the last destination. One that a command of another app
    /// raised (#134) comes unasked, as its alerts do (`question`): no item has a key there.
    private func askDestination(title: String, prompt: String, context: FileActionContext) -> Chosen? {
        let slots = config().slots
        let picker = MenuPicker()
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        let header = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        var choices: [Chosen] = []
        func add(_ title: String, _ choice: Chosen, key: String) {
            let item = menu.addItem(withTitle: title, action: #selector(MenuPicker.pick(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.target = picker
            item.tag = choices.count
            item.toolTip = choice.folder.path
            choices.append(choice)
        }
        if let last = lastDestination { add("Last: \(last.lastPathComponent)", Chosen(folder: last), key: "\r") }
        for slot in Self.slotChoices(slots, for: context.file.url) {
            add(slot.title, Chosen(folder: slot.folder, slot: slot.name), key: slot.name.count == 1 ? slot.name : "")
        }
        menu.addItem(.separator())
        let other = menu.addItem(withTitle: "Other Folder…", action: #selector(MenuPicker.pick(_:)),
                                 keyEquivalent: slots["o"] == nil ? "o" : "")
        other.keyEquivalentModifierMask = []
        other.target = picker
        other.tag = -1
        if followed != nil { menu.items.forEach { $0.keyEquivalent = "" } }
        let tag: Int?
        if let pickDestination {
            tag = pickDestination(menu)
        } else {
            guard let view = context.window?.contentView else { return chooseFolder(prompt: prompt) }
            tag = picker.run(menu, in: view)
        }
        guard let tag else { return nil }
        return tag >= 0 ? choices[tag] : chooseFolder(prompt: prompt)
    }

    /// The folder panel; `made`: the folder chosen was made while it was open (its New Folder), so it is the move's or
    /// the copy's, as one a move makes (#120).
    private func chooseFolder(prompt: String) -> Chosen? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        if let last = lastDestination { panel.directoryURL = last }
        // A second earlier: a volume that keeps whole seconds rounds the folder's creation down.
        let opened = Date().addingTimeInterval(-1)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return Chosen(folder: url, made: created.map { $0 >= opened } ?? false)
    }

    // MARK: Tags

    /// A rating, a label or a flag as it is set on one photo (`tag`) or on many (`markAll`).
    private struct Marking: Sendable {
        /// What a toast says of one photo: `★★★`, `Label: Red`, `Rating cleared`; of many: `★★★`, `Label Red`, `Rating cleared`.
        let done: String, title: String
        /// What it clears: `rating`; nil when it sets one.
        let clears: String?
        /// The property of the XMP sidecar it sets (#108).
        let property: XMPSidecar.Edit.Property
        let change: @Sendable (FileOperations.Tags) -> FileOperations.Tags

        /// `setting ★★★ on`, `clearing the rating of`: some photos follow.
        var doing: String { clears.map { "clearing the \($0) of" } ?? "setting \(title) on" }
    }

    /// nil: `action` is none of these.
    private func marking(_ action: Action) -> Marking? {
        func clears(_ what: String, _ property: XMPSidecar.Edit.Property,
                    _ change: @escaping @Sendable (FileOperations.Tags) -> FileOperations.Tags) -> Marking {
            let done = what.capitalized + " cleared"
            return Marking(done: done, title: done, clears: what, property: property, change: change)
        }
        switch action {
        case .rate(let stars):
            let star = config().starCharacter, change = { @Sendable in FileOperations.rating(stars, star: star, in: $0) }
            guard stars > 0 else { return clears("rating", .rating, change) }
            let title = String(repeating: star, count: stars)
            return Marking(done: title, title: title, clears: nil, property: .rating, change: change)
        case .label(let color):
            let names = NSWorkspace.shared.fileLabels
            let change = { @Sendable in FileOperations.label(color, in: $0, labelNames: names) }
            guard color != "none" else { return clears("label", .label, change) }
            return Marking(done: "Label: \(color.capitalized)", title: "Label \(color.capitalized)", clears: nil, property: .label,
                           change: change)
        case .flag(let flag):
            let change = { @Sendable in FileOperations.flag(flag, in: $0) }
            guard flag != "none" else { return clears("flag", .pick, change) }
            return Marking(done: flag.capitalized, title: flag.capitalized, clears: nil, property: .pick, change: change)
        default: return nil
        }
    }

    /// `batch.*:meta.rate:<n>`, `meta.label:<colour>` and `meta.flag:<flag>` (#115): each of `files`, in their order, gets what
    /// the action gives the photo on screen, one after another on a utility queue, with progress toasts and a summary. One that
    /// has it already is left alone, and so is one whose tags cannot be read or written, which the summary names. The change
    /// joins the undo stack as one: ⌘Z gives each photo back the tags it had. With `[rating] xmp` (#108) the sidecars of the
    /// camera RAWs among them are written, undone and redone with their photos, in line with those of the marks set on one
    /// photo (`sidecarQueue`), and the folder is listed once at the end, as they may be new. Esc stops it before its next photo.
    /// Until a photo has its marks nothing else marks it, copies it or takes it away: an undo would go by the tags of between.
    func markAll(_ action: Action, _ files: [ImageFile], photos: Noun) -> FileActionResult {
        guard let marking = marking(action) else { return FileActionResult() }
        let total = files.count
        let job = ProgressJob(busy: "\(marking.doing) the \(photos.many)") { done, total in
            "\(Self.sentence(marking.doing)) \(photos.many): \(done) of \(total)…"
        }
        job.setTotal(total)
        self.job = job
        let star = config().starCharacter, sidecars = config().ratingXMP
        let changed = sidecars ? ChangedFolders(elsewhere: true) { Set(files.map { $0.url.deletingLastPathComponent() }) } : nil
        let followed = began()
        startToasts(job)
        let owner = WeakFileActions(self)
        let started = Trace.now()
        let onTheWay = PhotosOnTheWay { files.map { PhotosOnTheWay.Photo($0, to: nil) } }
        // A mark set on one of them meanwhile, once it is done, came after its own: the next undo reaches that first.
        let operation = begins(InFlight(job.busy, at: operations.begin { onTheWay.photo(at: $0) != nil },
                                        holds: Self.holds(onTheWay, job, sidecars: sidecars), halfway: changed, photos: onTheWay,
                                        holdsListings: sidecars, progress: job, marks: true))
        let work = work
        work.begin()
        DispatchQueue.global(qos: .utility).async { [versions] in
            onTheWay.find()
            changed?.lookUp()
            let batch = FileOperations.tagAll(files, sidecar: sidecars ? marking.property : nil, star: star,
                                              check: photos.check(files, versions),
                                              stop: { job.isCancelled || work.isStopping }, guarding: Self.guarding,
                                              progress: { job.setDone($0) }, change: marking.change)
            work.end()
            let names = Set(files.map(\.name))
            DispatchQueue.main.async {
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                defer { actions.ended(followed) }
                actions.operations.record(batch, at: operation.place)
                Trace.log(String(format: "%@ %@: %d of %d in %.1f ms, %d had it, %d stopped, %d failed", marking.doing, photos.many,
                                 batch.count, total, Trace.ms(since: started), batch.skipped, batch.stopped, batch.failures.count))
                for failure in batch.failures { Trace.log("\(marking.doing) \(photos.many): \(failure)") }
                var summary = Self.summary(of: batch, total: total, marking, photos: photos)
                summary.outcome = .marked(names)
                if sidecars { (summary.changed, summary.listedHalfway) = (changed, onTheWay) }
                actions.report(summary, followed, of: operation)
            }
        }
        return FileActionResult(toast: "\(Self.sentence(marking.doing)) \(photos.counted(total))…", progress: .start)
    }

    /// What a batch of marks holds of `photos` (`InFlight.holds`): those that `job` has yet to do. When it writes `sidecars`, no
    /// photo is taken away before it ends: a new sidecar is not known to be its photo's until the folder is listed.
    private static func holds(_ photos: PhotosOnTheWay, _ job: ProgressJob,
                              sidecars: Bool) -> (_ file: ImageFile, _ parted: Bool) -> Bool {
        { file, parted in
            let photo = photos.photo(of: file)
            return sidecars && !parted ? photo != nil : job.isYetToDo(photo)
        }
    }

    private static func sentence(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    /// The toast after marking many photos, e.g. `★★★ on 37 picks · ⌘Z`, `Label Red on 12 photos · 3 had it already · ⌘Z`,
    /// `Rating cleared on 35 of 37 picks · 2 failed: Cannot tag IMG_0042.jpg: Permission denied (+1 more) · ⌘Z`, `37 picks had
    /// ★★★ already`.
    private static func summary(of batch: FileOperations.Batch, total: Int, _ marking: Marking, photos: Noun) -> FileActionResult {
        let count = batch.count, had = batch.skipped
        var text: String
        if had == total {
            text = photos.counted(total) + (marking.clears.map { " had no \($0)" } ?? " had \(marking.title) already")
        } else {
            text = marking.title + " on " + (count == 0 ? "no \(photos.one)"
                                             : count + had < total ? "\(count) of \(total) \(photos.many)" : photos.counted(count))
            if had > 0 { text += " · \(had) had " + (marking.clears == nil ? "it already" : "none") }
        }
        if batch.stopped > 0 { text += " · stopped: \(batch.stopped) left as \(batch.stopped == 1 ? "it is" : "they are")" }
        if let first = Self.first(of: batch.failures) { text += " · \(batch.failures.count) failed: \(first)" }
        if count > 0 { text += " · ⌘Z" }
        let isWhole = batch.stopped == 0 && batch.failures.isEmpty
        return FileActionResult(toast: text, toastSeconds: isWhole ? 2.5 : 6, ending: ending(count + had, whole: isWhole))
    }

    private func tag(_ context: FileActionContext, _ marking: Marking) -> FileActionResult {
        guard config().ratingStorage == .finderTags else {
            return .failed("Ratings are off ([rating] storage = \"none\")")
        }
        var url = Self.current(context.file.url)  // a rename the viewer does not list yet may have been past it (#125)
        var before = FileOperations.tags(of: url)
        var tags = marking.change(before)
        while true {
            do {
                try operations.setTags(tags, of: url, before: before)
                break
            } catch {
                // One that comes past just now, and is done with the photo first (`guarding`): once more, where the file is by
                // then, with the tags if only the label is missing.
                if isRenaming { Self.sidecarQueue.sync {} }
                let place = Self.current(context.file.url)
                guard place != url else { return .failed("\(error)") }
                url = place
                let there = FileOperations.tags(of: url)
                if there.names != tags.names || there.label == tags.label { before = there }
                tags = marking.change(before)
            }
        }
        var marks = marks(of: tags)
        if let edit = writeSidecar(of: context.file, at: url, before: before, after: tags, setting: marking.property) {
            marks = marks.sidecarSays(edit)
        }
        return FileActionResult(outcome: .changed(context.file, marks: marks), toast: marking.done)
    }

    /// With `[rating] xmp` (#108): the marks set on `file`, which is at `url` now (Finder tags `before` → `after`), also go to
    /// the XMP sidecar of its camera RAW (a RAW+JPEG pair's RAW), in the background, recorded for undo. Returns the edit, nil
    /// when no sidecar is written (the setting is off, the file takes none, nothing changed): without the setting, one flag
    /// read.
    private func writeSidecar(of file: ImageFile, at url: URL, before: FileOperations.Tags, after: FileOperations.Tags,
                              setting property: XMPSidecar.Edit.Property) -> XMPSidecar.Edit? {
        let config = config()
        guard config.ratingXMP, config.ratingStorage == .finderTags, let raw = XMPSidecar.subject(of: file) else { return nil }
        let edit = XMPSidecar.Edit(from: before, to: after, star: config.starCharacter, setting: property)
        guard !edit.isEmpty else { return nil }
        let step = SidecarStep(raw: Self.current(raw), serial: operations.recordedChanges, before: before, after: after, edit: edit)
        sidecarUndo[url, default: []].append(step)
        sidecarRedo[url] = nil
        write(step, for: raw, edit: { edit }, of: file.url)
        return edit
    }

    /// The undo (or redo) of the tags of `url` from `before` to `after` was made: the sidecar write of that change, if
    /// it made one, is undone (or done again).
    private func sidecarFollows(_ url: URL, before: FileOperations.Tags, after: FileOperations.Tags, undo: Bool) {
        let from = undo ? sidecarUndo[url] : sidecarRedo[url]
        guard let step = from?.last, step.before == before, step.after == after else { return }
        if undo {
            sidecarUndo[url]?.removeLast()
            sidecarRedo[url, default: []].append(step)
            write(step, for: step.raw, edit: { step.replaced }, of: url)
        } else {
            sidecarRedo[url]?.removeLast()
            sidecarUndo[url, default: []].append(step)
            write(step, for: step.raw, edit: { step.edit }, of: url)
        }
    }

    /// Write the edit `edit` gives on the sidecar queue (nil: nothing to write) to the sidecar of `raw`, noting in `step` what
    /// it replaced, and report it, for `file`, to the folder's watcher (`onSidecarWriteBegins`, `onSidecarWritten`); a failure
    /// is a late toast. Both as the viewer lists them: a RAW renamed before the write's turn (#125) is followed.
    private func write(_ step: SidecarStep, for raw: URL, edit: @escaping @Sendable () -> XMPSidecar.Edit?, of file: URL) {
        let folder = raw.deletingLastPathComponent()
        let report = SidecarReport(file: file)
        Self.renaming.follow(raw, for: report)
        sidecarWrites.append(report)
        let work = began()
        onSidecarWriteBegins?(folder)
        Self.sidecarQueue.async { [weak self] in
            let started = Trace.now()
            let raw = Self.renaming.place(for: report) ?? raw
            let before = FolderWatcher.modificationTime(of: folder)
            var result: Result<XMPSidecar.Written, Error>?
            if let edit = edit() {
                TreeWatcher.expectOwnWrite(at: XMPSidecar.url(for: raw))
                result = Result { try XMPSidecar.write(edit, for: raw) }
                if case .success(let written) = result { step.replaced = written.replaced }
            }
            // Right after the rename: what the folder's watcher finds, unless another app changed it meanwhile.
            let after = FolderWatcher.modificationTime(of: folder)
            let ms = Trace.ms(since: started)
            DispatchQueue.main.async {
                var written: XMPSidecar.Written?
                switch result {
                case .success(let done)?:
                    written = done
                    Trace.log(String(format: "xmp: %@ %@ in %.2f ms", done.sidecar.lastPathComponent,
                                     done.created ? "made" : "written", ms))
                case .failure(let error)?:
                    Trace.log("xmp: \(error)")
                    self?.report(.failed("\(error)", .incomplete), work)
                case nil:
                    break
                }
                guard let self else { return }
                self.sidecarWrites.removeAll { $0 === report }
                self.onSidecarWritten?(SidecarWrite(
                    file: report.file, folder: folder, created: written?.created == true ? written?.sidecar.lastPathComponent : nil,
                    wrote: written != nil, rating: written?.rating, before: before, after: after))
                self.ended(work)
            }
        }
    }

    /// What the picks, the cull counter and the filter know of a file with `tags`.
    private func marks(of tags: FileOperations.Tags) -> CullMarks {
        FileOperations.marks(of: tags, star: config().starCharacter.first ?? "★")
    }

    // MARK: Pasteboard

    /// Where everything the viewer copies goes. A headless viewer has one of its own, and in a test's process this one stops it:
    /// no test writes over the user's.
    var pasteboard: () -> NSPasteboard = {
        precondition(NSApp.activationPolicy() != .prohibited, "a test must not copy to the user's pasteboard")
        return .general
    }

    func copyString(_ string: String) {
        copies += 1
        let pasteboard = pasteboard()
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    /// The file URL plus lazily encoded image data: ⌘C is O(1); pixels are produced only if an app pastes them.
    private func copyImage(_ url: URL) {
        copies += 1
        let provider = ImageDataProvider(url: url)
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        var types: [NSPasteboard.PasteboardType] = [.png, .tiff]
        if let original = provider.originalType, original != .png, original != .tiff { types.insert(original, at: 0) }
        item.setDataProvider(provider, forTypes: types)
        let pasteboard = pasteboard()
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        imageProvider = provider
    }

    // MARK: Other apps

    /// An app slot, bundle id, app name or path → the app's URL.
    private func appURL(for spec: String) -> URL? {
        let spec = config().apps[spec] ?? spec
        let fm = FileManager.default
        if spec.contains("/") {
            let path = (spec as NSString).expandingTildeInPath
            return fm.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spec) { return url }
        let name = spec.hasSuffix(".app") ? spec : spec + ".app"
        let folders = ["/Applications", "/System/Applications", "/Applications/Utilities",
                       "/System/Applications/Utilities", "~/Applications"]
        for folder in folders {
            let path = ((folder as NSString).expandingTildeInPath as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// `file.open_with:<app>` on `files`: one request, so that the app gets every file at once (a batch, #124). Of those selected
    /// in the grid the ones that are another file by now stay out (`handOut`).
    func openWith(_ spec: String, _ files: [ImageFile], photos: Noun? = nil) -> FileActionResult {
        guard let app = appURL(for: spec) else {
            return .failed(config().apps[spec] == nil
                ? "No app “\(spec)”: set it under [apps] in config.toml"
                : "App not found: \(config().apps[spec]!)")
        }
        guard let photos, photos.asListed else {
            return open(files.map { Self.current($0.url) }, with: app, photos?.counted(files.count))
        }
        open(files, with: app)
        return FileActionResult()
    }

    /// The app that `file.open_with:<spec>` opens, as macOS names it; nil: there is none.
    func appName(_ spec: String) -> String? { appURL(for: spec).map(Self.name) }

    private static func name(of app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Opens `urls` in `app`; the error, if any, on an arbitrary queue. Tests stand in for it: they never open an app.
    var openFiles: (_ urls: [URL], _ app: URL, _ completion: @escaping @Sendable (Error?) -> Void) -> Void = { urls, app, completion in
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            completion(error)
        }
    }

    /// `photos`: how many there are, in words, if there may be several.
    private func open(_ urls: [URL], with app: URL, _ photos: String? = nil) -> FileActionResult {
        let name = Self.name(of: app)
        let owner = WeakFileActions(self)
        let work = followed
        work?.begins()
        openFiles(urls, app) { error in
            DispatchQueue.main.async {
                if let error { owner.value?.report(.failed("Cannot open in \(name): \(error.localizedDescription)", .incomplete), work) }
                work?.ends()
            }
        }
        return FileActionResult(toast: "Opening " + (photos.map { $0 + " " } ?? "") + "in \(name)")
    }

    /// Those selected in the grid.
    private func open(_ files: [ImageFile], with app: URL) {
        let total = files.count
        handOut(files) { $0.open($1, with: app, total == 1 ? nil : Noun.selected.counted($1.count, of: total)) }
    }

    /// "Open With" menu of the apps that can open the file at `url`, plus "Other…".
    private func chooseApp(for url: URL, in window: NSWindow?) -> FileActionResult {
        guard let app = pickApp(NSWorkspace.shared.urlsForApplications(toOpen: url).filter { $0 != Bundle.main.bundleURL }, window)
        else { return .dismissed }
        return open([url], with: app)
    }

    /// The app that the user picks of `apps`, or another one ("Other…"); nil: none. Tests stand in for it: they show no menu.
    var pickApp: (_ apps: [URL], _ window: NSWindow?) -> URL? = { apps, window in
        let picker = MenuPicker()
        let menu = NSMenu(title: "Open With")
        menu.autoenablesItems = false
        for (n, app) in apps.prefix(30).enumerated() {
            let title = FileActions.name(of: app)
            let item = menu.addItem(withTitle: title, action: #selector(MenuPicker.pick(_:)), keyEquivalent: "")
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            item.target = picker
            item.tag = n
        }
        menu.addItem(.separator())
        let other = menu.addItem(withTitle: "Other…", action: #selector(MenuPicker.pick(_:)), keyEquivalent: "")
        other.target = picker
        other.tag = -1
        let chosen = window?.contentView.map { picker.run(menu, in: $0) } ?? -1
        guard let tag = chosen else { return nil }
        if tag >= 0 { return apps[tag] }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Open"
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: Handing out the photos selected in the grid (#115)

    /// What is given to other apps is looked at here first: a drive may take its time, and one that does not answer holds up nothing
    /// else.
    private let handOuts = DispatchQueue(label: "peekaboo.hand-out", qos: .userInitiated, attributes: .concurrent)
    /// So many times something was copied, or is to be: the last one counts.
    private var copies = 0

    /// Shows files in Finder, which opens a window for each folder. Tests stand in for it, and it stops the process of one that
    /// does not: they never do.
    var revealFiles: ([URL]) -> Void = { urls in
        precondition(NSApp.activationPolicy() != .prohibited, "a test must not show files in Finder")
        let show = { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        // (How long Finder takes to be told of thousands is not the window's to wait for.)
        if urls.count == 1 { show() } else { DispatchQueue.global(qos: .userInitiated).async(execute: show) }
    }

    /// `give` gets, in their order, what `make` makes of each of `files` (the photos selected in the grid as they were listed) that
    /// is still that file: one that is gone, or that is another one by now, goes to no other app. The toast names it after what
    /// `give` says, and the folder is listed again. When none is left `give` is not asked; when it dismisses them nothing is said.
    /// Main thread; `make` is called on another.
    func handOut<T>(_ files: [ImageFile], as make: @escaping (URL) throws -> T,
                    to give: @escaping (FileActions, [T]) -> FileActionResult) {
        let owner = WeakFileActions(self), work = followed
        work?.begins()
        handOuts.async { [versions] in
            var made: [T] = [], left: [String] = []
            made.reserveCapacity(files.count)
            for file in files {
                autoreleasepool {
                    do {
                        try FileOperations.requireAsListed(file, versions, isHandedOut: true)
                        made.append(try make(file.url))
                    } catch {
                        left.append("\(error)")
                    }
                }
            }
            let why = Self.first(of: left)
            Self.fromRunLoop {
                defer { work?.ends() }
                guard let actions = owner.value else { return }
                var result = FileActionResult(toast: why, ending: .incomplete)
                if !made.isEmpty { actions.goOn(work) { result = give(actions, made) } }
                if result.ending == .dismissed { return }
                if let why {
                    if result.ending == .done { result.toast = (result.toast.map { $0 + " · " } ?? "") + "\(left.count) failed: \(why)" }
                    (result.toastSeconds, result.ending) = (6, .incomplete)
                }
                actions.report(result, work)
            }
        }
    }

    func handOut(_ files: [ImageFile], to give: @escaping (FileActions, [URL]) -> FileActionResult) {
        handOut(files, as: { $0 }, to: give)
    }

    /// `act` on the main thread, from the run loop and not in a block of the main queue: a menu, a panel or an alert that it shows
    /// would hold up that queue, with the pictures that land and the files promised to the pasteboard, until it is answered (as in
    /// `InstallAlert.show`). One that is open is answered first.
    private static func fromRunLoop(_ act: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.default], block: act)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// `action` (`Action.handsOut`, but for the share picker, which the viewer shows) on `files`, the photos selected in the grid.
    /// One gives what `run` gives of the photo on screen. `opens`: whether so many are to open in the app of that name.
    func handOut(_ action: Action, _ files: [ImageFile], in window: NSWindow?, opens: @escaping (String) -> Bool) {
        let total = files.count
        switch action {
        case .reveal:
            handOut(files) { actions, urls in
                actions.revealFiles(urls)
                return FileActionResult(toast: total == 1 ? "Shown in Finder"
                                        : Noun.selected.counted(urls.count, of: total) + " shown in Finder")
            }
        case .copyImage:
            // Pixels of one alone. Of several, the files: Finder pastes them all, Mail attaches them, a text gets their paths.
            copy(files, Noun(one: "image", many: "photos"), as: { $0 }) { actions, urls in
                if urls.count == 1 { return actions.copyImage(urls[0]) }
                let pasteboard = actions.pasteboard()
                pasteboard.clearContents()
                pasteboard.writeObjects(FilePromise.writers(for: urls))
                FilePromise.keep(urls, on: pasteboard)
            }
        case .copyPath:
            copyLines(files, Noun(one: "path", many: "paths")) {
                $0.deletingLastPathComponent().path + "/" + FileOperations.letters(of: $0)
            }
        case .copyName: copyLines(files, Noun(one: "name", many: "names"), FileOperations.letters)
        case .openWithChooser:
            let owner = WeakFileActions(self), work = followed
            work?.begins()
            handOuts.async {
                let apps = Self.apps(for: files)
                Self.fromRunLoop {
                    defer { work?.ends() }
                    guard let actions = owner.value else { return }
                    actions.goOn(work) {
                        guard let app = actions.pickApp(apps, window), opens(Self.name(of: app)) else {
                            work?.notes(.dismissed)
                            return
                        }
                        actions.open(files, with: app)
                    }
                }
            }
        default: break
        }
    }

    /// The apps that open every one of `files`, in the order of those for the first: asked for each kind of them, as thousands of
    /// files would take seconds. For one alone they are the file's, as from the viewer: it may have an app of its own. Off the main
    /// thread.
    private static func apps(for files: [ImageFile]) -> [URL] {
        var kinds: Set<String> = [], apps = files.count == 1 ? NSWorkspace.shared.urlsForApplications(toOpen: files[0].url) : nil
        for file in files where files.count > 1 && kinds.insert(file.url.pathExtension.lowercased()).inserted {
            let these = NSWorkspace.shared.urlsForApplications(toOpen: UTType(filenameExtension: file.url.pathExtension) ?? .image)
            apps = apps.map { $0.filter(Set(these).contains) } ?? these
        }
        return (apps ?? []).filter { $0 != Bundle.main.bundleURL }
    }

    /// Copies what `make` makes of `files`. What was copied since, by a later key or by another app, stays.
    private func copy<T>(_ files: [ImageFile], _ noun: Noun, as make: @escaping (URL) throws -> T,
                         _ write: @escaping (FileActions, [T]) -> Void) {
        copies += 1
        let copy = copies, seen = pasteboard().changeCount
        handOut(files, as: make) { actions, made in
            guard copy == actions.copies else {
                // The window shows what came of the later one; a command is told.
                actions.followed?.notes(.failed("Something else was copied first: nothing copied", .incomplete))
                return .dismissed
            }
            guard seen == actions.pasteboard().changeCount else {
                return .failed("Another app copied something first: nothing copied", .incomplete)
            }
            write(actions, made)
            return FileActionResult(toast: "Copied " + (files.count == 1 ? noun.one : noun.counted(made.count, of: files.count)))
        }
    }

    /// One a line: with several, one that has a line break in itself is left out.
    private func copyLines(_ files: [ImageFile], _ noun: Noun, _ make: @escaping (URL) -> String) {
        let isOne = files.count == 1
        copy(files, noun, as: { url in
            let text = make(url)
            guard isOne || !text.contains(where: \.isNewline) else {
                throw FileOperations.Failure("the \(noun.one) of \(url.lastPathComponent) has a line break".replacing("\n", with: " "))
            }
            return text
        }) { $0.copyString($1.joined(separator: "\n")) }
    }

    // MARK: exec

    /// The placeholders become quoted references to `PEEKABOO_*` variables and the file's values travel in
    /// the child's environment, so no file name is ever parsed as shell code.
    private func exec(_ template: String, on url: URL, context: FileActionContext) -> FileActionResult {
        let owner = WeakFileActions(self)
        let command = FileOperations.runExec(template, file: url, index: context.index,
                                             count: context.count) { status, stderr in
            DispatchQueue.main.async {
                owner.value?.onCommandEnded?()
                guard status != 0 else { return }
                let detail = stderr.isEmpty ? "exit status \(status)" : stderr
                owner.value?.onLateResult?(FileActionResult(toast: "Command failed: \(detail)"))
            }
        }
        Trace.log("exec: \(command)")
        return FileActionResult(toast: "Ran \(Self.shown(template))")
    }

    /// A template as a toast shows it: at most 48 characters.
    private static func shown(_ template: String) -> String {
        template.count > 48 ? String(template.prefix(47)) + "…" : template
    }

    /// `batch.*:exec:<template>` (#124): run the template on each of `files` (in their order; `{index}` and `{count}`
    /// count among them), one after another, each waited for, at utility QoS (the commands too), so that their reads
    /// yield to the viewer's decodes. Progress toasts, then a summary. What the commands write into a browsed folder is listed once,
    /// at the end (`.batchEnded`): the folder's rescans wait for it, so 400 outputs make one listing, not 400. Esc stops
    /// it, terminating the command that runs. Nothing to undo: the commands are the user's.
    func execAll(_ template: String, on files: [ImageFile], photos: Noun) -> FileActionResult {
        let total = files.count
        let urls = files.map(\.url)
        let shown = Self.shown(template)
        let job = ProgressJob(busy: "running \(shown)") { done, total in
            "Running \(shown): \(done) of \(total)…"
        }
        job.setTotal(total)
        self.job = job
        let work = began()
        lazy var these = Set(urls)  // only an undo that goes past the batch asks
        let operation = begins(InFlight(job.busy, at: operations.begin { these.contains($0) }, reads: urls, holdsListings: true,
                                        progress: job))
        startToasts(job)
        let owner = WeakFileActions(self)
        let started = Trace.now()
        Trace.log("exec batch: \(FileOperations.execCommand(template)) on \(total) files")
        DispatchQueue.global(qos: .utility).async { [versions] in
            let result = FileOperations.execAll(template, files: urls, versions: versions,
                                                check: photos.check(files, versions), stop: { job.isCancelled },
                                                running: { job.setRunning($0) }) { job.setDone($0) }
            DispatchQueue.main.async {
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                actions.operations.drop(operation.place)
                defer { actions.ended(work) }
                Trace.log(String(format: "exec batch: %d of %d in %.1f ms, %d stopped, %d failed", result.succeeded, total,
                                 Trace.ms(since: started), result.stopped, result.failures.count))
                for failure in result.failures { Trace.log("exec batch: \(failure)") }
                actions.report(Self.summary(of: result, total: total, command: shown, photos: photos), work)
            }
        }
        return FileActionResult(toast: "Running \(shown) on \(photos.counted(total))…", progress: .start)
    }

    /// The toast after an `exec:` batch, e.g. `Ran sips -Z 2048 … on 40 picks`, `Ran … on 38 of 40 picks · 2 failed:
    /// IMG_0042.jpg: exit status 1 (+1 more)`.
    static func summary(of result: FileOperations.ExecBatch, total: Int, command: String, photos: Noun) -> FileActionResult {
        var text = result.succeeded == total ? "Ran \(command) on \(photos.counted(total))"
            : "Ran \(command) on \(result.succeeded) of \(total) \(photos.many)"
        if result.stopped > 0 { text += " · stopped: \(result.stopped) not run" }
        if let first = result.failures.first {
            text += " · \(result.failures.count) failed: \(first)"
                + (result.failures.count > 1 ? " (+\(result.failures.count - 1) more)" : "")
        }
        return FileActionResult(outcome: .batchEnded([]), toast: text,
                                toastSeconds: result.failures.isEmpty && result.stopped == 0 ? 2.5 : 6)
    }

    // MARK: Print (#133)

    /// Runs a print: the print panel, a sheet on `window`, then its pages on a thread of AppKit's. The only place that does.
    /// A headless viewer has its own (`answerPrint`), and in a test's process this one stops it: no test shows the panel or
    /// reaches a printer.
    var runPrint: (_ operation: NSPrintOperation, _ pages: PrintPages, _ window: NSWindow) -> Void = { operation, pages, window in
        precondition(NSApp.activationPolicy() != .prohibited, "a test must not print")
        operation.runModal(for: window, delegate: pages,
                           didRun: #selector(PrintPages.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    /// `file.print` and `batch.*:file.print`: `photos` (as many as are to print) in the print panel, whose PDF menu saves them
    /// as a PDF named `title`. Once it is closed, AppKit asks for the pages in the background (`PrintPages`), and toasts tell
    /// how far they are and how it ended. From the panel on, nothing else runs that goes by the photos' names (a rename, a
    /// batch) and no app update installs; Esc stops the job, a quit too, and nothing of it is printed or saved.
    /// `isLandscape`: the paper starts out on its side. `layout`: what the panel starts with; `remember` gets the one printed.
    func print(_ photos: [SheetPhoto], layout: SheetLayout, isLandscape: Bool, title: String, pipeline: ImagePipeline,
               window: NSWindow, remember: @escaping (SheetLayout) -> Void) {
        let job = ProgressJob(busy: "printing", joinsUndo: false) { page, total in
            total == 1 ? "Printing…" : "Printing page \(max(page, 1)) of \(total)…"
        }
        self.job = job
        let followed = began()
        let owner = WeakFileActions(self), work = work
        let pages = PrintPages(photos, layout: layout, pipeline: pipeline)
        // (Not asked of `pages`, which would hold itself.)
        let isStopped = { job.isCancelled || work.isStopping }
        pages.isStopped = isStopped
        pages.onBegin = { total in
            work.begin()
            job.setTotal(total)
            DispatchQueue.main.async {
                guard let actions = owner.value else { return }
                actions.report(FileActionResult(toast: job.text(0, total), progress: .start), nil)
                actions.startToasts(job)
            }
        }
        pages.onPage = { job.setDone($0) }
        pages.onEnd = { end in
            let isStopped = isStopped()  // before a quit that waits goes on
            if end.pages != nil { work.end() }
            DispatchQueue.main.async {
                job.timer?.invalidate()
                if end.succeeded { remember(end.layout) }
                guard let actions = owner.value else { return }
                actions.job = nil
                defer { actions.ended(followed) }
                actions.report(Self.summary(of: end, isStopped: isStopped), followed)
            }
        }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        (info.leftMargin, info.rightMargin, info.topMargin, info.bottomMargin) = (0, 0, 0, 0)
        if isLandscape { info.orientation = .landscape }
        let operation = NSPrintOperation(view: pages, printInfo: info)
        operation.jobTitle = title  // also the name that Save as PDF offers
        operation.canSpawnSeparateThread = true  // else every page is drawn on the main thread
        operation.showsProgressPanel = false  // a sheet over the viewer: the toasts and Esc do its work
        operation.printPanel.options.formUnion([.showsPaperSize, .showsOrientation])
        let options = PrintOptions(pages)
        pages.onPreview = { [weak options] in options?.redraw() }
        operation.printPanel.addAccessoryController(options)
        runPrint(operation, pages, window)
    }

    /// The toast at the end of a print, e.g. `Saved Wedding.pdf · 3 pages`; none when no page was begun: the panel was
    /// cancelled, or AppKit's alert says why.
    static func summary(of end: PrintPages.End, isStopped: Bool) -> FileActionResult {
        guard let pages = end.pages else { return .dismissed }
        if let problem = end.problem { return .failed(problem, .incomplete, seconds: 6) }
        guard end.succeeded else { return .failed(isStopped ? "Printing stopped" : "Printing failed", .incomplete) }
        let text = (end.saved.map { "Saved \($0.lastPathComponent)" } ?? "Printing finished")
            + " · \(Noun(one: "page", many: "pages").counted(pages))"
        guard let unread = first(of: end.unread) else { return FileActionResult(toast: text, toastSeconds: 2.5) }
        return .failed("\(text) · \(Noun.photos.counted(end.unread.count)) could not be read: \(unread)", .incomplete, seconds: 6)
    }

    // MARK: Rename (#125)

    /// What the rename sheet asks: its title, the text under it and the field's text.
    struct RenameQuestion: Equatable {
        let title: String
        let informative: String
        let text: String
    }

    /// Asks for a name or a template (`RenameQuestion`) in a sheet on `window`, built when used; `answer` gets the text,
    /// nil when cancelled. Tests answer it themselves: a headless viewer never shows the sheet.
    lazy var askRename: (_ question: RenameQuestion, _ window: NSWindow?, _ answer: @escaping (String?) -> Void) -> Void = {
        [unowned self] asked, window, answer in
        let (alert, field) = renameSheet(asked)
        let done: (NSApplication.ModalResponse) -> Void = { answer($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
        if let window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
    }

    /// The sheet of `askRename` and its field: a `question`, whose button has no key when a command raised it. Making it
    /// shows nothing.
    func renameSheet(_ asked: RenameQuestion) -> (alert: NSAlert, field: NSTextField) {
        let alert = question(asked.title, asked.informative, "Rename")
        let field = SheetTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.stringValue = asked.text
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return (alert, field)
    }

    /// The template a batch rename used last this session: the next one's sheet starts from it.
    private(set) var lastRenameTemplate = "{date}_{index:3}"

    // MARK: Export (#127)

    /// One after another: each may need as much memory as the RAW decode on screen, and the viewer needs the cores. (A test holds
    /// it.)
    static let exports = DispatchQueue(label: "peekaboo.exports", qos: .utility)
    /// Tests: runs once a photo that is exported was looked at, before it is read, on the exporting thread (stands in for an app
    /// that writes to it meanwhile).
    nonisolated(unsafe) static var whileExporting: ((_ source: URL) -> Void)?

    /// What a batch of them finds as its key is pressed, however long it then waits for its turn, is looked up here. (A test waits
    /// for it.)
    static let exportLooks = DispatchQueue(label: "peekaboo.exports.look", qos: .userInitiated)

    /// The photos of a batch of exports and the folders that these go to, as they were when it was asked for.
    private final class ExportBatch: @unchecked Sendable {
        let photos: [ExportPhoto]
        let folders: BatchFolders
        /// The names in those folders: what is trashed or moved from there meanwhile may come back, and under its own.
        let names = FileOperations.StemIndex()
        /// Of the file that each photo is made from: another one may have its name by its turn. Of one that is gone already, as the
        /// viewer lists it: it may come back.
        let fileIDs: [UInt64]

        init(_ files: [ImageFile], fromRAW: ImagePipeline.RAWChoices, to destination: BatchDestination, slots: [String: String]) {
            photos = files.map { ExportPhoto(file: $0, fromRAW: fromRAW.decodesRAW($0)) }
            fileIDs = photos.map { photo in
                let there = FileOperations.imageFile(at: photo.source).fileID
                return there != 0 || photo.source != photo.file.url ? there : photo.file.fileID
            }
            folders = BatchFolders(destination, slots: slots)
            for file in files { _ = folders.folder(for: file.url) }
            for used in folders.used { names.list(used.folder) }
        }
    }

    /// What `exportLooks` makes.
    private final class Look<Found>: @unchecked Sendable {
        private let group = DispatchGroup()
        private var found: Found!

        init(_ find: @escaping () -> Found) { FileActions.exportLooks.async(group: group) { self.found = find() } }

        /// Off the main thread: it waits.
        func get() -> Found {
            group.wait()
            return found
        }
    }

    /// Asks what to export and how (`ExportQuestion`) in a sheet on `window`, built when used; `answer` gets the recipe, nil when
    /// cancelled. Tests answer it themselves: a headless viewer never shows the sheet.
    lazy var askExport: (_ question: ExportQuestion, _ window: NSWindow, _ answer: @escaping (ExportRecipe?) -> Void) -> Void = {
        [unowned self] asked, window, answer in
        let (alert, form) = exportSheet(asked)
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn ? self.exported(form) : nil) }
    }

    /// What Export in the sheet answers: what its fields hold then. A text that an assistive app has just set there may be a wrong
    /// one before the sheet has seen it: nothing is exported, and a toast says why. The undos that wait are for something else.
    func exported(_ form: ExportForm) -> ExportRecipe? {
        form.look()
        if form.recipe == nil { onLateResult?(.failed("Nothing exported: \(form.key.stringValue)", .incomplete, seconds: 6)) }
        return form.recipe
    }

    /// The sheet of `askExport` and its controls, which only what waits for its answer holds. Making it shows nothing.
    func exportSheet(_ asked: ExportQuestion) -> (alert: NSAlert, form: ExportForm) {
        let alert = question(asked.title, asked.informative, "Export")
        let form = ExportForm(asked, slots: { [config] in config().slots }, chooseFolder: FilesPane.chooseFolder)
        let export = alert.buttons[0]
        form.onChange = { [unowned form, weak export] in export?.isEnabled = form.recipe != nil }
        form.onChange?()
        alert.accessoryView = form.view
        alert.window.initialFirstResponder = form.name
        NotificationCenter.default.addObserver(form, selector: #selector(ExportForm.look), name: NSWindow.didUpdateNotification,
                                               object: alert.window)
        return (alert, form)
    }

    /// `file.export:<recipe>`: a new file made from `photo` on a queue of its own, after those asked for before. Until then nothing
    /// takes the photo away, renames it or writes to it, as while it is copied; one that is on its way itself, or that its
    /// rotation is being saved into, is not exported, nor one of a folder where files get other names now (#125): its own may
    /// be one of them. Another app may still give its name to another file. `capture`: as `rename` has it.
    func export(_ photo: ExportPhoto, as text: String, capture: CaptureMetadata?, context: FileActionContext) -> FileActionResult {
        let file = photo.file, recipe: ExportRecipe
        do {
            recipe = try ExportRecipe(text)
        } catch {
            return .failed("Cannot export \(file.name): \(error)")
        }
        func refusal(asked: UInt64? = nil) -> FileActionResult? {
            if let refusal = renamedSinceListed(file, asked: asked) { return refusal }
            let renames = isRenaming ? stillChanges(file.url.deletingLastPathComponent()) : nil
            return (stillParts([file]) ?? renames).map { .failed($0) }
        }
        if let refusal = refusal() { return refusal }
        let asked = recipe.folder == "ask" ? FileOperations.imageFile(at: file.url).fileID : nil
        let folder: URL, chosenNew: Bool
        switch destination(recipe.folder, title: "Export to…", prompt: "Export Here", context: context) {
        case .folder(let url, let made): (folder, chosenNew) = (url, made)
        case .none(let result): return result
        }
        if let asked, let refusal = refusal(asked: asked) { return refusal }
        if let still = stillChanges(folder) { return .failed(still) }
        let placed = FileActionResult.Destination(folder: folder, made: chosenNew || !isThere(folder))
        let source = photo.source, fileID = FileOperations.imageFile(at: source).fileID
        let photos = PhotosOnTheWay { [PhotosOnTheWay.Photo(file, to: nil)] }
        let operation = begins(InFlight("exporting \(file.name) to \(folder.lastPathComponent)",
                                        at: operations.begin { $0 == file.url || file.companionURLs.contains($0) }, isAwaited: true,
                                        to: folder, holds: { photos.photo(of: $0, parted: $1) != nil }, reads: [file.url],
                                        holdsListings: false))
        inBackground(operation, removes: nil, into: folder, on: Self.exports, work: {
            try FileOperations.export(file.url, toFolder: folder) {
                try Self.made(photo, fileID: fileID, by: PhotoExporter(recipe, device: RenderContext.shared.device)) {
                    try recipe.fileName(for: file, index: 0, count: 1, capture: capture)
                }
            }
        }, finished: { done in
            guard case .created(let url, _) = done.change else { return nil }
            return FileActionResult(toast: "Exported \(url.lastPathComponent) to \(folder.lastPathComponent) · "
                                        + "\(Self.size(done.byteSize ?? 0)) · ⌘Z", toastSeconds: 2.5)
        })
        return FileActionResult(toast: "Exporting \(file.name)…", destinations: [placed])
    }

    /// The name and the bytes of the export of `photo`, whose file had the ID `fileID` when that was asked for. Throws when another
    /// file has its name by now, or when it was written to while it was read, which may give half of a picture.
    private static func made(_ photo: ExportPhoto, fileID: UInt64, by exporter: PhotoExporter,
                             name: () throws -> String) throws -> (name: String, data: Data) {
        let started = Trace.now(), source = photo.source
        defer { Trace.log(String(format: "export %@: made in %.1f ms", photo.file.name, Trace.ms(since: started))) }
        func there() throws -> FileStamp? {
            let file = FileOperations.imageFile(at: source), name = file.name
            guard file.fileID == fileID else {
                throw FileOperations.Failure(file.fileID == 0 ? "\(name) is no longer there" : "another file has the name \(name) now")
            }
            return FileStamp(file)
        }
        let before = try there()
        whileExporting?(source)
        let made = Result { (name: try name(), data: try exporter.data(for: photo)) }
        guard try there() == before else { throw FileOperations.Failure("it was changed while it was exported") }
        do {
            return try made.get()
        } catch let error as DecodeError {
            throw FileOperations.Failure(DecodeError.reason(error, for: photo.file))
        }
    }

    /// `batch.*:file.export:<recipe>`: a new file made from each of `files`, or of its RAW (`fromRAW`), one after another in their
    /// order (`{index}` counts among them), on the queue of the exports, so behind those asked for before, with progress toasts and
    /// a summary. A photo of which none can be made is named in it, and the others go on, but not on a full disk. Its change joins
    /// the undo stack as one: ⌘Z puts them all in the Trash. Esc stops it before its next photo. `captures`: as `renameAll` has
    /// them. `givingWay`: called between two photos, and waits there while the viewer needs the decoders
    /// (`ImagePipeline.givingWay`).
    ///
    /// It may take minutes, so it holds none of the photos: they are marked, trashed and moved as ever, and one that is gone when
    /// its turn comes is named. Only what gives photos other names or writes into them waits (`busy`), as does another batch.
    func exportAll(_ files: [ImageFile], fromRAW: ImagePipeline.RAWChoices, as text: String, captures: CaptureIndex, of noun: Noun,
                   givingWay: @escaping (_ ends: () -> Bool) -> Void, context: FileActionContext) -> FileActionResult {
        let recipe: ExportRecipe
        do {
            recipe = try ExportRecipe(text)
        } catch {
            return .failed("Cannot export the \(noun.many): \(error)")
        }
        let total = files.count, slots = config().slots
        let (chosen, refusal) = batchDestination(recipe.folder, count: total, of: noun, verb: "Export", context: context)
        guard let destination = chosen else { return refusal.map { .failed($0) } ?? .dismissed }
        let folder = files.first.flatMap { destination.folder(for: $0.url, slots: slots) }
        let place = folder?.lastPathComponent ?? ""
        let job = ProgressJob(busy: "exporting the \(noun.many)") { done, total in
            "Exporting \(noun.many) to \(place): \(done) of \(total)…"
        }
        job.setTotal(total)
        self.job = job
        let changed = ChangedFolders(elsewhere: true) { destination.folders(for: files, slots: slots) }
        let asked = Look { ExportBatch(files, fromRAW: fromRAW, to: destination, slots: slots) }
        let others = inFlight
        let followed = began()
        startToasts(job)
        let owner = WeakFileActions(self)
        // What is recorded while it runs (a photo flagged or trashed meanwhile) stays above its own change: it came after it.
        let operation = begins(InFlight(job.busy, at: operations.begin(), to: folder, halfway: changed, reads: files.map(\.url),
                                        holdsListings: false, progress: job, exports: true))
        let work = work
        work.begin()
        Self.exports.async { [versions] in
            let started = Trace.now()
            // macOS slows down an app that shows no window (App Nap), and the user may do something else meanwhile.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Exporting photos")
            changed.lookUp()
            let batch = asked.get(), used = batch.folders.used
            for folder in used { batch.names.list(folder.folder) }  // what came while it waited
            // Known before there is a file in them: a tree leaves them out, and a listing under way is stale.
            DispatchQueue.main.async { owner.value?.onLateResult?(FileActionResult(destinations: used, changed: changed)) }
            var result = FileOperations.BatchCopy(), refusal: String?
            if let other = others.first(where: { other in used.contains { other.changes?.has($0.folder) == true } }) {
                refusal = Self.still(other.doing)
            } else {
                let exporter = PhotoExporter(recipe, device: RenderContext.shared.device)
                let ends = { job.isCancelled || work.isStopping }
                let stop = {
                    givingWay(ends)
                    return ends()
                }
                result = FileOperations.exportAll(files.map(\.url), toFolder: { batch.folders.folder(for: $0) }, in: batch.names,
                                                  stop: stop, progress: { job.setDone($0) }) { i in
                    try noun.check(files, versions)(i)
                    return try Self.made(batch.photos[i], fileID: batch.fileIDs[i], by: exporter) {
                        try recipe.fileName(for: files[i], index: i, count: total, capture: captures.metadata(of: files[i]))
                    }
                }
            }
            ProcessInfo.processInfo.endActivity(activity)
            work.end()
            DispatchQueue.main.async { [result] in
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                defer { actions.ended(followed) }
                var result = result
                if job.losesExports { (result.stopped, result.alreadyThere) = (result.stopped + result.alreadyThere, 0) }
                Trace.log(String(format: "export %@: %d of %d to %@ in %.0f ms, %@, %d already there, %d stopped, %d failed", noun.many,
                                 result.copied + result.renamed, total, place, Trace.ms(since: started), Self.size(result.bytes),
                                 result.alreadyThere, result.stopped, result.failures.count))
                for failure in result.failures { Trace.log("export \(noun.many): \(failure)") }
                var summary = refusal.map { .failed($0) }
                    ?? Self.summary(of: result, total: total, folder: place, noun, done: "exported")
                summary.changed = changed
                if result.batch.count == 0 {
                    summary.endsUndos = actions.dropped(operation)
                } else {
                    actions.operations.record(result.batch, at: operation.place)
                }
                actions.report(summary, followed, of: operation)
            }
        }
        return FileActionResult(toast: "Exporting \(noun.counted(total)) to \(place)…", progress: .start)
    }

    /// Rename `file` to what `text` makes of it (a plain name, or a template: `RenameTemplate`), its extension kept, in the
    /// background with its companions (#107: a pair's RAW and the sidecars take the new name along), as one change that
    /// one ⌘Z puts back. Never over another item: a name that is taken (the photo's or a companion's) renames nothing and
    /// says so, and so does one that cannot be renamed (a locked RAW). `capture`: what the viewer knows of the photo's
    /// capture metadata (#168), else read from the file when the template asks for it. The folder's rescans wait for it; its
    /// end lists the folder once (`.renamed`). One at a time, after whatever else changes files: the names it checks are
    /// those the last change left. (Of the copy of one photo without companions, or its move to another volume, only that
    /// photo waits: `stillCopies`.)
    func rename(_ file: ImageFile, as text: String, capture: CaptureMetadata?) -> FileActionResult {
        if let busy = stillCopies([file]) ?? busy { return .failed(busy) }
        let template: RenameTemplate
        do {
            template = try RenameTemplate(text)
        } catch {
            return .failed("Cannot rename \(file.name): \(error)")
        }
        let companions = file.companionURLs, folder = file.url.deletingLastPathComponent()
        let changed = ChangedFolders(elsewhere: true) { [folder] }
        let operation = begins(InFlight("renaming \(file.name)", at: operations.begin(), isAwaited: true, changes: changed,
                                        halfway: changed, holdsListings: true))
        inBackground(operation, removes: nil, renames: true, work: {
            let capture = template.readsCapture ? capture ?? CaptureMetadata.read(file.url) : nil
            let name: String
            do {
                name = try template.name(for: file.url, index: 0, count: 1, capture: capture, modified: file.modified)
            } catch {
                throw FileOperations.Failure("Cannot rename \(file.name): \(error)")
            }
            guard name != file.name else { throw FileOperations.Failure("\(file.name) has that name already") }
            var done: Result<FileOperations.Grouped, Error> = .failure(FileOperations.Failure("Not renamed"))
            Self.guarding { report in
                done = Result {
                    try FileOperations.rename(FileOperations.Rename(url: file.url, name: name, companions: companions), report: report)
                }
            }
            return try done.get()
        }, finished: { done in
            guard case .renamed(let from, let to) = done.change else { return nil }
            let outcome = FileActionOutcome.renamed(Renames([(from: from, to: to)]))
            if done.isSplit { return FileActionResult(outcome: outcome) }  // its failure is what there is to say
            let companions = done.renamedCompanions
            let with = companions.isEmpty ? "" : " with \(Self.names(companions))"
            return FileActionResult(outcome: outcome, toast: "Renamed to \(to.lastPathComponent)\(with) · ⌘Z")
        })
        return FileActionResult()
    }

    /// Rename every one of `files` (the picks, or the photos a filter keeps, in the browsing set's order: `{index}` counts
    /// among them) with `text`, a template (`RenameTemplate`), each with its companions (#107), one after another on a
    /// utility queue. First the names are made (the capture metadata from `captures`, the metadata sweep's, else read
    /// from the file) and checked: when one is taken by another item, or two photos would get the same name, nothing is
    /// renamed and the toast says why. Then progress toasts, and a summary; Esc stops it before its next photo. One change
    /// on the undo stack: ⌘Z puts back every name. The folder's rescans wait for its end, which lists it once.
    func renameAll(_ files: [ImageFile], as text: String, captures: CaptureIndex, photos: Noun) -> FileActionResult {
        // A photo that still gets its name, say: the names are checked once. (One that is being copied: the viewer asks,
        // `stillCopies`, in this turn.)
        if let busy { return .failed(busy) }
        let template: RenameTemplate
        do {
            template = try RenameTemplate(text)
        } catch {
            return .failed("Cannot rename the \(photos.many): \(error)")
        }
        lastRenameTemplate = text
        let total = files.count
        let job = ProgressJob(busy: "renaming the \(photos.many)") { done, total in
            "Renaming \(photos.many): \(done) of \(total)…"
        }
        job.setTotal(total)
        self.job = job
        let changed = ChangedFolders(elsewhere: true) { Set(files.map { $0.url.deletingLastPathComponent() }) }
        let followed = began()
        startToasts(job)
        let owner = WeakFileActions(self)
        let started = Trace.now()
        // The changes recorded while it runs (a photo flagged meanwhile) stay above its own: they came after it.
        let operation = begins(InFlight(job.busy, at: operations.begin(), changes: changed, halfway: changed, holdsListings: true,
                                        progress: job))
        isRenaming = true
        let work = work
        work.begin()
        DispatchQueue.global(qos: .utility).async { [versions] in
            let stop = { job.isCancelled || work.isStopping }
            changed.lookUp()
            var refusal: String?
            var batch = FileOperations.Batch(stopped: total)  // unless the names are made before a stop
            do {
                if let renames = try template.renames(of: files, captures: captures, stop: stop) {
                    let folders = FileOperations.StemIndex()  // listed once, for the check and the batch
                    if let conflict = try FileOperations.renameConflict(renames, in: folders, stop: stop) {
                        refusal = conflict.message + (conflict.count > 1 ? " (+\(conflict.count - 1) more)" : "")
                            + (template.numbers ? "" : " · {index} numbers them")
                    } else {
                        batch = FileOperations.renameAll(renames, in: folders, check: photos.check(files, versions), stop: stop,
                                                         guarding: Self.guarding) { job.setDone($0) }
                    }
                }
            } catch {
                refusal = "\(error)"
            }
            work.end()
            let result = batch
            // Thousands of names: made here, and traced.
            let renames = Renames(result.photos)
            for text in result.failures + result.notes { Trace.log("rename \(photos.many): \(text)") }
            DispatchQueue.main.async {
                job.timer?.invalidate()
                guard let actions = owner.value else { return }
                actions.job = nil
                actions.ends(operation)
                actions.isRenaming = false
                defer { actions.ended(followed) }
                if let refusal {
                    Trace.log("rename \(photos.many): refused, \(refusal)")
                    var refused = FileActionResult.failed("Nothing renamed: \(refusal)", seconds: 6)
                    refused.endsUndos = actions.dropped(operation)
                    return actions.report(refused, followed, of: operation)
                }
                actions.renamesLanded(result.renames, since: operation.place.serial)
                Trace.log(String(format: "rename %@: %d of %d in %.1f ms, %d unchanged, %d stopped, %d failed", photos.many,
                                 result.count, total, Trace.ms(since: started), result.skipped, result.stopped,
                                 result.failures.count))
                var summary = Self.summary(ofRenames: result, total: total, photos: photos, renames: renames)
                summary.changed = changed
                if renames.isEmpty {
                    summary.endsUndos = actions.dropped(operation)
                } else {
                    actions.operations.record(result, at: operation.place)
                }
                actions.report(summary, followed, of: operation)
            }
        }
        return FileActionResult(toast: "Renaming \(photos.counted(total))…", progress: .start)
    }

    /// The toast after renaming a batch, e.g. `Renamed 40 picks · ⌘Z`, `Renamed 38 of 40 picks · 2 had that name already ·
    /// ⌘Z`.
    static func summary(ofRenames batch: FileOperations.Batch, total: Int, photos: Noun, renames: Renames) -> FileActionResult {
        let renamed = batch.count
        var text = renamed == total ? "Renamed \(photos.counted(total))"
            : renamed == 0 ? "No \(photos.one) renamed" : "Renamed \(renamed) of \(total) \(photos.many)"
        if batch.skipped > 0 { text += " · \(batch.skipped) had \(batch.skipped == 1 ? "that name" : "those names") already" }
        if batch.stopped > 0 { text += " · stopped: \(batch.stopped) left as \(batch.stopped == 1 ? "it is" : "they are")" }
        if let first = batch.failures.first {
            text += " · \(batch.failures.count) failed: \(first)"
                + (batch.failures.count > 1 ? " (+\(batch.failures.count - 1) more)" : "")
        }
        if let note = first(of: batch.notes) { text += " · " + note }
        if renamed > 0 { text += " · ⌘Z" }
        return FileActionResult(outcome: .renamed(renames), toast: text,
                                toastSeconds: batch.failures.isEmpty && batch.notes.isEmpty && batch.stopped == 0 ? 2.5 : 6,
                                ending: ending(renames.count, whole: batch.stopped == 0 && batch.failures.isEmpty))
    }

    // MARK: App

    /// `app.config_file`: create the file of every setting and the whole keymap if there is none (or bring the file
    /// Peekaboo wrote up to date), off the main thread, then open it in the editor for `.toml` files (TextEdit when there
    /// is none); the late result says which file opened, or why it could not be created.
    func openConfigFile() -> FileActionResult {
        let work = followed
        work?.begins()
        let store = ConfigStore.current ?? ConfigStore()
        store.prepareFile { [weak self] result in
            defer { work?.ends() }
            guard let self else { return }
            switch result {
            case .success(let url):
                let path = (url.path as NSString).abbreviatingWithTildeInPath
                guard let editor = NSWorkspace.shared.urlForApplication(toOpen: url)
                    ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
                    return report(.failed("No app opens \(path)", .incomplete), work)
                }
                follow(work ?? Work()) { _ = self.open([url], with: editor) }
                report(FileActionResult(toast: "Opened \(path)"), work)
            case .failure(let error):
                report(.failed("Cannot create the config file: \(error.localizedDescription)", .incomplete), work)
            }
        }
        return FileActionResult()
    }

    private func reloadConfig() -> FileActionResult {
        guard let store = ConfigStore.current else { return .failed("No config loaded") }
        store.load()
        if let error = store.lastError { return .failed(error) }
        return FileActionResult(toast: store.lastWarning.map { "Config reloaded · \($0)" } ?? "Config reloaded")
    }

    /// Register Peekaboo as the default viewer for the image types of its Info.plist (explicit action only).
    private func makeDefault() -> FileActionResult {
        guard DefaultViewer.bundleID != nil else {
            return .failed("Run Peekaboo.app to make it the default viewer")
        }
        let types = DefaultViewer.contentTypes
        let work = followed
        work?.begins()
        DefaultViewer.make(types) { [weak self] failed in
            let toast = failed.isEmpty ? "Peekaboo is now the default viewer for \(types.count) image types"
                : "Default viewer set for \(types.count - failed.count) of \(types.count) types (failed: \(failed.joined(separator: ", ")))"
            self?.report(FileActionResult(toast: toast, ending: failed.isEmpty ? .done : .incomplete), work)
            work?.ends()
        }
        return FileActionResult(toast: "Making Peekaboo the default image viewer…")
    }
}

/// Lets background completions reach the (main-thread) owner; only dereferenced on the main queue.
private struct WeakFileActions: @unchecked Sendable {
    weak var value: FileActions?
    init(_ value: FileActions) { self.value = value }
}

/// A main-thread callback carried by a background job, which calls it on the main thread only.
private struct MainThreadCallback<Value>: @unchecked Sendable {
    let call: (Value) -> Void
}

/// Runs a picker menu and reports the chosen item's tag. Items use `pick(_:)` as their action; the
/// highlighted item is the fallback in case AppKit delivers the action after `popUp` returns.
private final class MenuPicker: NSObject, NSMenuDelegate {
    private var chosen: Int?
    private var highlighted: Int?

    @objc func pick(_ sender: NSMenuItem) { chosen = sender.tag }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        highlighted = item.flatMap { $0.action == #selector(pick(_:)) ? $0.tag : nil }
    }

    /// Pop the menu up near the middle of `view`; nil when it was dismissed.
    func run(_ menu: NSMenu, in view: NSView) -> Int? {
        menu.delegate = self
        let selected = menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX - 120, y: view.bounds.midY + 80), in: view)
        return chosen ?? (selected ? highlighted : nil)
    }
}

/// A text field of a sheet or an alert, with the standard editing keys (`EditingKeys`).
final class SheetTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if currentEditor() != nil, EditingKeys.perform(event, in: window) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The standard editing shortcuts of text fields, which the app's menu (built from the viewer's keymap) does not carry:
/// ⌘X ⌘C ⌘V ⌘A ⌘Z ⇧⌘Z go to the text being edited in `window`.
enum EditingKeys {
    static func perform(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard event.type == .keyDown, let text = window?.firstResponder as? NSText, let chord = KeyChord(event: event),
              chord.modifiers.contains(.command), chord.modifiers.isDisjoint(with: [.option, .control]) else { return false }
        let selector: Selector
        switch (chord.key, chord.modifiers.contains(.shift)) {
        case ("x", false): selector = #selector(NSText.cut(_:))
        case ("c", false): selector = #selector(NSText.copy(_:))
        case ("v", false): selector = #selector(NSText.paste(_:))
        case ("a", false): selector = #selector(NSText.selectAll(_:))
        case ("z", false): selector = Selector(("undo:"))
        case ("z", true): selector = Selector(("redo:"))
        default: return false
        }
        return text.tryToPerform(selector, with: window)
    }
}

/// Encodes the image only when another app asks for pixels.
private final class ImageDataProvider: NSObject, NSPasteboardItemDataProvider {
    let url: URL
    /// The file's own type (e.g. public.jpeg), served as the raw file bytes.
    let originalType: NSPasteboard.PasteboardType?

    init(url: URL) {
        self.url = url
        originalType = UTType(filenameExtension: url.pathExtension).map { NSPasteboard.PasteboardType($0.identifier) }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == originalType, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            item.setData(data, forType: type)
            return
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        // Full size with the EXIF orientation applied.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
        let data = NSMutableData()
        let uti = (type == .png ? UTType.png : UTType.tiff).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(data, uti, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { item.setData(data as Data, forType: type) }
    }
}
