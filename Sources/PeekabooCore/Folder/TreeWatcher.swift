import CoreServices
import Foundation

/// Watches a folder and its subfolders with one FSEvents stream (#120): `onChange` gets, on the main thread, the
/// folders whose entries changed (as the file system spells their paths, without a trailing slash), or nil when every
/// folder must be listed again (FSEvents dropped events, or the folder itself moved or went). The stream coalesces a
/// burst over its `latency` (50 ms, as `FolderWatcher` debounces). One stream for the whole tree, however many folders:
/// a vnode watcher holds a descriptor per folder.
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
            let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
            var changed = Set<String>()
            var all = false
            for i in 0..<count {
                let flag = flags[i]
                if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 { continue }
                if flag & dropped != 0 { all = true }
                guard var path = list[i] as? String else { continue }
                if path.count > 1, path.hasSuffix("/") { path.removeLast() }
                changed.insert(path)
            }
            guard all || !changed.isEmpty else { return }
            box.received(changed, all: all)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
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
    public static var currentEvent: FSEventStreamEventId { FSEventsGetCurrentEventId() }
}
