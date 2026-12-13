import CoreServices
import Foundation
import os

/// Watches a folder and its subfolders with one FSEvents stream (#120): `onChange` gets, on the main thread, the
/// folders whose entries changed (as the file system spells their paths, without a trailing slash), or nil when every
/// folder must be listed again (FSEvents dropped events, or the folder itself moved or went). The stream coalesces a
/// burst over its `latency` (50 ms, as `FolderWatcher` debounces). One stream for the whole tree, however many folders:
/// a vnode watcher holds a descriptor per folder.
///
/// The stream reports files (`kFSEventStreamCreateFlagFileEvents`): a folder-level stream also names a folder when only
/// the extended attributes of a file in it changed, which is every pick, reject and rating Peekaboo writes (a Finder
/// tag), and each would list the photo's folder again. An item whose metadata alone changed (extended attributes,
/// Finder info, owner, inode metadata such as its dates) is dropped on the stream's queue, as is a hidden one (the
/// listing never shows it: `.DS_Store`, an editor's temporary file) and an XMP sidecar the app has just written itself
/// (`expectOwnWrite(at:)`, #108: the photo's companions already name it); the rest name the folder they are in. FSEvents
/// gathers an item's flags for some 30 s after it changed: a tag written on a photo made in that time (an import still
/// running) still names its folder, one on a photo made before (what a cull marks) does not.
public final class TreeWatcher {
    public let root: URL
    private var stream: FSEventStreamRef?
    private let box: Box
    private static let queue = DispatchQueue(label: "peekaboo.tree-watcher", qos: .utility)

    /// What the stream's callback reaches, retained by the stream for as long as it runs.
    private final class Box: @unchecked Sendable {
        /// Main thread only.
        var onChange: ((Set<String>?) -> Void)?

        init(_ onChange: @escaping (Set<String>?) -> Void) { self.onChange = onChange }

        /// Events of the stream's queue: handed to the main thread.
        func received(_ changed: Set<String>, all: Bool) {
            DispatchQueue.main.async { [self] in onChange?(all ? nil : changed) }
        }
    }

    /// `since`: the stream starts with the events after that one (`FSEventsGetCurrentEventId()` when the tree began to
    /// be listed), so that nothing that changed while it was listed is missed; by default only what changes from now.
    /// Nil when FSEvents cannot watch the folder. Create and cancel it on the main thread.
    public init?(root: URL, since: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                 latency: TimeInterval = 0.05, onChange: @escaping (Set<String>?) -> Void) {
        self.root = root
        box = Box(onChange)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Box>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Box>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            var changed = Set<String>()
            var all = false
            for i in 0..<count {
                let flag = flags[i]
                if flag & TreeWatcher.historyDone != 0 { continue }
                if flag & TreeWatcher.dropped != 0 {
                    all = true
                    continue
                }
                guard let path = list[i] as? String,
                      let folder = TreeWatcher.folder(changedBy: path, flags: flag) else { continue }
                changed.insert(folder)
            }
            guard all || !changed.isEmpty else { return }
            box.received(changed, all: all)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, [root.path] as CFArray, since,
                                               latency, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, Self.queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit { cancel() }

    /// Stop watching (idempotent): nothing more reaches `onChange`.
    public func cancel() {
        box.onChange = nil
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// The newest event of the system: a tree's watcher started later with it as `since` misses nothing from now on.
    /// About 10 µs (a message to fseventsd; the first of a process ~0.1–0.2 ms): never on the main thread.
    public static var currentEvent: FSEventStreamEventId { FSEventsGetCurrentEventId() }

    private static let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
    /// Events were lost, or the folder itself moved or went: every folder is listed again.
    private static let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
        | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
    /// What a file event says about its item.
    private static let itemKinds = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile
        | kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink | kFSEventStreamEventFlagItemIsHardlink
        | kFSEventStreamEventFlagItemIsLastHardlink)
    /// A change a listing can see: an item made, removed, renamed (both its names), cloned, or its contents written.
    private static let entryChanges = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated
        | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified
        | kFSEventStreamEventFlagItemCloned)

    /// The paths of the files the app writes itself that no listing needs to see (an XMP sidecar rewritten, or made and
    /// added to its photo's companions, #108), each until its deadline (`Trace.now()` ns): FSEvents reports a change
    /// within its latency, or a few seconds when the system is busy.
    private static let ownWrites = OSAllocatedUnfairLock(initialState: [String: UInt64]())
    private static let ownWriteSeconds: UInt64 = 10

    /// The app is about to write the file at `url` (an XMP sidecar, #108): a stream's events of it in the next seconds
    /// list nothing. Its folder's path is resolved as FSEvents spells it (`realpath`: `/private/var`, not `/var`). Any
    /// thread but the main one.
    public static func expectOwnWrite(at url: URL) {
        let folder = url.deletingLastPathComponent().path
        let resolved = realpath(folder, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? folder
        let path = (resolved as NSString).appendingPathComponent(url.lastPathComponent)
        let now = Trace.now()
        ownWrites.withLock { writes in
            if writes.count > 64 { writes = writes.filter { $0.value > now } }
            writes[path] = now + ownWriteSeconds * 1_000_000_000
        }
    }

    /// Whether `path` is a file the app wrote itself moments ago (`expectOwnWrite`).
    static func isOwnWrite(_ path: String) -> Bool {
        let now = Trace.now()
        return ownWrites.withLock { writes in writes[path].map { $0 > now } ?? false }
    }

    /// The folder to list again for an event of `path` with `flags`: the folder the item is in (whose listing shows it
    /// made, gone, renamed or rewritten, and a new subfolder, which regrows the tree), or the path itself for an event
    /// that names no item (a folder-level one). Nil for an item whose metadata alone changed (a Finder tag written,
    /// extended attributes, its dates) or a hidden one, which no listing shows.
    static func folder(changedBy path: String, flags: FSEventStreamEventFlags) -> String? {
        var path = path
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard flags & itemKinds != 0 else { return path }
        guard flags & entryChanges != 0, let slash = path.lastIndex(of: "/") else { return nil }
        let name = path[path.index(after: slash)...]
        guard name.first != "." else { return nil }
        // An XMP sidecar the app wrote itself (#108): a name ending in `.xmp` looks it up.
        if name.utf8.count > 4, name.utf8.last.map({ $0 | 0x20 == 0x70 }) == true, name.lowercased().hasSuffix(".xmp"),
           isOwnWrite(path) {
            return nil
        }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}
