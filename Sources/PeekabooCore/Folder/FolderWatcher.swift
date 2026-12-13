import Darwin
import Foundation

/// Watches a directory for added, removed or renamed entries (vnode `DispatchSource`, ≈ 0.2–0.6 ms latency)
/// and calls `onChange` on the main thread, debounced, so the app can rescan.
///
/// A vnode event does not say what changed. A change the app made itself that no listing shows (an XMP sidecar written,
/// #108) is reported with `ownChange(left:)`: the folder's modification time right after it. A burst of events that
/// leaves the folder at that time is the app's own and calls nothing; another app's change moves the time on.
public final class FolderWatcher {
    public let directory: URL
    private let debounce: TimeInterval
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    /// The folder's modification time after the app's own change reported last (`ownChange(left:)`).
    private var ownStamp: timespec?
    /// Bursts of events dropped as the app's own (tests).
    public private(set) var ownChangesIgnored = 0

    /// Returns nil when the directory cannot be opened. Create and cancel it on the main thread.
    public init?(directory: URL, debounce: TimeInterval = 0.05, onChange: @escaping () -> Void) {
        let fd = directory.withUnsafeFileSystemRepresentation { path in path.map { open($0, O_EVTONLY | O_CLOEXEC) } ?? -1 }
        guard fd >= 0 else { return nil }
        self.directory = directory
        self.debounce = debounce
        self.onChange = onChange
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

    /// The app changed the folder in a way no listing shows, which left its modification time at `stamp`
    /// (`modificationTime(of:)`, taken right after the change): events that find the folder at that time call nothing.
    /// Main thread.
    public func ownChange(left stamp: timespec) { ownStamp = stamp }

    /// The modification time of the directory at `url` (nil: it cannot be `stat`ed).
    public static func modificationTime(of url: URL) -> timespec? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return st.st_mtimespec
    }

    private func fire() {
        if let own = ownStamp, let now = Self.modificationTime(of: directory), now.tv_sec == own.tv_sec,
           now.tv_nsec == own.tv_nsec {
            ownChangesIgnored += 1
            Trace.log("folder event ignored: the app's own change (\(directory.lastPathComponent))")
            return
        }
        ownStamp = nil
        onChange()
    }

    private func changed() {
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in self?.fire() }
            timer.resume()
            self.timer = timer
        }
        // Each event pushes the deadline back: one callback per burst of changes.
        timer?.schedule(deadline: .now() + debounce, leeway: .milliseconds(5))
    }
}
