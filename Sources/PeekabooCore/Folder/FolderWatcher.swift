import Darwin
import Foundation

/// Watches a directory for added, removed or renamed entries (vnode `DispatchSource`, ≈ 0.2–0.6 ms latency)
/// and calls `onChange` on the main thread, debounced, so the app can rescan. A folder that another app fills never rests
/// that long (20 photos a second from a card): it is reported `longestWait` after the first event all the same, and so on.
///
/// A vnode event does not say what changed. A change the app makes itself that no listing shows (an XMP sidecar written,
/// #108) is announced as it is queued (`ownChangeBegins()`) and reported once made (`ownChange(from:left:)`, with the
/// folder's modification times right before and right after it). The watcher keeps the time the folder had when it was
/// last accounted for (watched, listed, or left by the app's own change): a burst that holds the app's changes calls
/// nothing when each of them found the folder at that time and the folder is still as the last one left it. Another
/// app's change before one of the app's (an import adding a photo in the same burst), between two of them or after them
/// moves the time on and is listed; only one made during the app's own change (the write's millisecond) goes unseen.
public final class FolderWatcher {
    public let directory: URL
    private let debounce, longestWait: TimeInterval
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    /// When the burst that waits for its report began.
    private var burst: DispatchTime?
    /// The app's own changes announced and not reported yet.
    private var ownPending = 0
    /// The folder's modification time as last accounted for.
    private var known: timespec?
    /// The burst holds a change of the app's own.
    private var ownInBurst = false
    /// The burst holds another app's change: it is listed.
    private var foreign = false
    /// Bursts of events dropped as the app's own (tests).
    public private(set) var ownChangesIgnored = 0

    /// Returns nil when the directory cannot be opened. Create and cancel it on the main thread.
    public init?(directory: URL, debounce: TimeInterval = 0.05, longestWait: TimeInterval = 1, onChange: @escaping () -> Void) {
        let fd = directory.withUnsafeFileSystemRepresentation { path in path.map { open($0, O_EVTONLY | O_CLOEXEC) } ?? -1 }
        guard fd >= 0 else { return nil }
        self.directory = directory
        self.debounce = debounce
        self.longestWait = longestWait
        self.onChange = onChange
        known = Self.modificationTime(of: directory)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend, .link, .revoke], queue: .main)
        source.setEventHandler { [weak self] in self?.changed() }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    deinit { cancel() }

    /// Stop watching (idempotent).
    public func cancel() {
        timer?.cancel()
        timer = nil
        source?.cancel()
        source = nil
    }

    /// The app is about to change the folder in a way no listing shows (main thread): report it with
    /// `ownChange(from:left:)`, also when it failed.
    public func ownChangeBegins() {
        ownPending += 1
        ownInBurst = true
    }

    /// The app's change announced with `ownChangeBegins()` is made: the folder's modification time was `before` right
    /// before it and `after` right after it (`modificationTime(of:)`; nil: not known). Main thread.
    public func ownChange(from before: timespec?, left after: timespec?) {
        ownPending = max(0, ownPending - 1)
        ownInBurst = true
        // Another app changed the folder since it was last accounted for.
        if let before, let known, Self.same(before, known) {} else { foreign = true }
        known = after
    }

    /// Reports a burst that waits for its end now: nobody need wait for another app that goes on filling the folder.
    public func reportNow() { if burst != nil { fire() } }

    /// The modification time of the directory at `url` (nil: it cannot be `stat`ed).
    public static func modificationTime(of url: URL) -> timespec? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return st.st_mtimespec
    }

    private static func same(_ a: timespec, _ b: timespec) -> Bool { a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec }

    private func fire() {
        burst = nil
        // A change of the app's own is being made: the burst waits for its report, from now on again (its longest wait is
        // over, and would end in every turn until then).
        if ownPending > 0, !foreign { return schedule() }
        defer {
            foreign = false
            ownInBurst = false
        }
        let now = Self.modificationTime(of: directory)
        if ownInBurst, !foreign, let now, let known, Self.same(now, known) {
            ownChangesIgnored += 1
            Trace.log("folder event ignored: the app's own change (\(directory.lastPathComponent))")
            return
        }
        known = now
        onChange()
    }

    private func changed() { schedule() }

    private func schedule() {
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in self?.reportNow() }  // (nothing when the burst was reported on request)
            timer.resume()
            self.timer = timer
        }
        // Each event pushes the deadline back, as far as the longest wait: one callback per burst of changes.
        let now = DispatchTime.now(), began = burst ?? now
        burst = began
        timer?.schedule(deadline: min(now + debounce, began + longestWait), leeway: .milliseconds(5))
    }
}
