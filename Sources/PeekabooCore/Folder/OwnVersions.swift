import Foundation

/// What Peekaboo made of files, and the user's commands run by it (#115): a photo that was selected is still the photo it was once
/// an `exec:` on those selected wrote to it, a rotation was saved in it, or an undo brought it back from another disk as a new
/// file. By their versions (`FileStamp`), whatever name the file has by then. Any thread.
public final class OwnVersions: @unchecked Sendable {
    private struct Version: Hashable {
        let size: Int64, modified: Double, fileID: UInt64

        /// nil for a file without an ID: that would stand for every other one of its size and date.
        init?(_ stamp: FileStamp) {
            guard stamp.fileID != 0 else { return nil }
            (size, modified, fileID) = (stamp.size, stamp.modified, stamp.fileID)
        }
    }

    private let lock = NSLock()
    /// What each version became.
    private var next: [Version: FileStamp] = [:]
    /// When (`Trace.now`) a command last ran on a file; no end while it runs.
    private var writes: [URL: (from: UInt64, to: UInt64?)] = [:]

    public init() {}

    /// A command ran on the file at `url` as it was seen at `time`: what it was then is no version, or was none for long.
    func isWriting(_ url: URL, at time: UInt64) -> Bool {
        lock.withLock { writes[url].map { time >= $0.from && time <= $0.to ?? .max } ?? false }
    }

    /// `write` may make another version of the file at `url`.
    func follow<T>(_ url: URL, _ write: () -> T) -> T {
        let was = FileStamp.read(url), from = Trace.now()
        lock.withLock { writes[url] = (from, nil) }
        let result = write()
        let now = FileStamp.read(url), to = Trace.now()
        lock.withLock {
            if let was, let now { add(was, now) }
            writes[url] = (from, to)
        }
        return result
    }

    /// Each version `was` is `now`.
    public func add(_ versions: [(was: FileStamp, now: FileStamp)]) {
        guard !versions.isEmpty else { return }
        lock.withLock { for version in versions { add(version.was, version.now) } }
    }

    private func add(_ was: FileStamp, _ now: FileStamp) {
        guard was != now, let version = Version(was) else { return }
        next[version] = now
    }

    /// `now` is what became of `was`, or that version still.
    public func isSame(_ was: FileStamp, _ now: FileStamp) -> Bool {
        was == now || lock.withLock {
            var version = Version(was), seen: Set<Version> = []
            // (A date put back makes a version what it was before: seen once is enough.)
            while let at = version, seen.insert(at).inserted, let after = next[at] {
                if after == now { return true }
                version = Version(after)
            }
            return false
        }
    }

    func clear() { lock.withLock { (next, writes) = ([:], [:]) } }
}
