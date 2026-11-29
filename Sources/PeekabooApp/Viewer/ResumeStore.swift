import Foundation
import PeekabooCore

/// Where each folder was left (#100), kept across launches: one value of the app's defaults
/// (`PeekabooResumePositions`, `ResumePositions.data`), never config.toml.
///
/// A folder is looked up where it is listed (`lookup`, handed to the listing's thread): its key needs the identity of
/// its volume, read there (`ResumePositions.volumeIdentity(of:)`). Until the first change, that lookup reads the value
/// and finds the folder in it as it is (`ResumePositions.position(for:in:)`, a few µs, nothing else decoded): at launch
/// in `open`'s turn, before the first frame, as the listing is. The value is decoded on the main thread at the first
/// change, which comes after the first frame. Every change is written on a utility queue, the encoding included;
/// `flush` waits for the writes (at quit). While a change is not written yet, sudden termination is off
/// (`NSSupportsSuddenTermination`): a logout asks the app to quit instead of ending it.
///
/// Tests make theirs on memory (`init(read:write:)`), and a headless viewer remembers nothing unless it is given a store:
/// a defaults domain written by a test would stay behind as a file in ~/Library/Preferences.
final class ResumeStore {
    static let defaultsKey = "PeekabooResumePositions"

    private let read: @Sendable () -> Data?
    private let write: @Sendable (Data) -> Void
    /// Decoded at the first change; until then a lookup reads the value.
    private var positions: ResumePositions?
    private let queue = DispatchQueue(label: "peekaboo.resume", qos: .utility)

    /// `read` runs on any thread (a listing's, and the main thread at the first change), `write` on the store's queue.
    init(read: @escaping @Sendable () -> Data?, write: @escaping @Sendable (Data) -> Void) {
        self.read = read
        self.write = write
    }

    /// The app's defaults (`defaults delete com.thilllon.Peekaboo PeekabooResumePositions` forgets every folder).
    static var standard: ResumeStore {
        ResumeStore(read: { UserDefaults.standard.data(forKey: defaultsKey) },
                    write: { UserDefaults.standard.set($0, forKey: defaultsKey) })
    }

    /// The positions as they are now, to look folders up in on another thread (main thread; nothing is read here).
    /// Up to date there: until the first change nothing was written, and from then on the positions are decoded.
    var lookup: Lookup { positions.map(Lookup.decoded) ?? .stored(read) }

    enum Lookup: Sendable {
        /// The value in the defaults, read when a folder is looked up.
        case stored(@Sendable () -> Data?)
        case decoded(ResumePositions)

        /// The photo the folder of `key` (`ResumePositions.key(_:volume:)`) was left on.
        func position(for key: String) -> ResumePosition? {
            switch self {
            case .stored(let read): return read().flatMap { ResumePositions.position(for: key, in: $0) }
            case .decoded(let positions): return positions.position(for: key)
            }
        }
    }

    /// The folder of `key` was left on `file` (nil: on its first photo, which needs no position). Writes only a change
    /// (main thread). `root`: the folder was opened with its subfolders (#120), at that path: a photo of a subfolder is
    /// remembered by its path under it.
    func remember(_ file: ImageFile?, key: String, under root: String? = nil) {
        if positions == nil { positions = ResumePositions(data: read()) }
        let position = file.map { file in root.map { ResumePosition(file, under: $0) } ?? ResumePosition(file) }
        guard positions!.set(position, for: key) else { return }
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
