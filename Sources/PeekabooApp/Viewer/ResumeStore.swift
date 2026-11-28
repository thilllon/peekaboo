import Foundation
import PeekabooCore

/// Where each folder was left (#100), kept across launches: one value of the app's defaults
/// (`PeekabooResumePositions`, `ResumePositions.data`), never config.toml.
///
/// Main thread: a folder opened at launch is looked up in the value as AppKit loaded it with the defaults
/// (`ResumePositions.position(for:in:)`, a few µs, no file access); the value is decoded at the first change, which comes
/// after the first frame. Every change is written on a utility queue, the encoding included; `flush` waits for the
/// writes (at quit). While a change is not written yet, sudden termination is off (`NSSupportsSuddenTermination`): a
/// logout asks the app to quit instead of ending it.
///
/// Tests make theirs on memory (`init(read:write:)`), and a headless viewer remembers nothing unless it is given a store:
/// a defaults domain written by a test would stay behind as a file in ~/Library/Preferences.
final class ResumeStore {
    static let defaultsKey = "PeekabooResumePositions"

    private let read: () -> Data?
    private let write: @Sendable (Data) -> Void
    /// The value as read, until the first change decodes it into `positions`.
    private var stored: Data??
    private var positions: ResumePositions?
    private let queue = DispatchQueue(label: "peekaboo.resume", qos: .utility)

    /// `read` runs on the main thread (once), `write` on the store's queue.
    init(read: @escaping () -> Data?, write: @escaping @Sendable (Data) -> Void) {
        self.read = read
        self.write = write
    }

    /// The app's defaults (`defaults delete com.thilllon.Peekaboo PeekabooResumePositions` forgets every folder).
    static var standard: ResumeStore {
        ResumeStore(read: { UserDefaults.standard.data(forKey: defaultsKey) },
                    write: { UserDefaults.standard.set($0, forKey: defaultsKey) })
    }

    /// The photo `folder` was left on (main thread).
    func position(for folder: URL) -> ResumePosition? {
        let key = ResumePositions.key(folder)
        if let positions { return positions.position(for: key) }
        if stored == nil { stored = .some(read()) }
        guard let data = stored ?? nil else { return nil }
        return ResumePositions.position(for: key, in: data)
    }

    /// `folder` was left on `file` (nil: on its first photo, which needs no position). Writes only a change.
    func remember(_ file: ImageFile?, in folder: URL) {
        if positions == nil {
            if stored == nil { stored = .some(read()) }
            positions = ResumePositions(data: stored ?? nil)
            stored = nil
        }
        guard positions!.set(file.map(ResumePosition.init), for: ResumePositions.key(folder)) else { return }
        let snapshot = positions!
        let write = write
        ProcessInfo.processInfo.disableSuddenTermination()
        queue.async {
            write(snapshot.data)
            ProcessInfo.processInfo.enableSuddenTermination()
        }
    }

    /// Wait until every change is written (main thread, at quit).
    func flush() { queue.sync {} }
}
