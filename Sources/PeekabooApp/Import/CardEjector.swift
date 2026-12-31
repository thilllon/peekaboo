import Foundation
import PeekabooCore

/// Ejects a card (#131), once nothing of Peekaboo reads it any more. macOS writes down what other apps still have for it, which may
/// take a slow card seconds, and it may never answer: on a thread of its own, for which nobody waits.
struct CardEjector {
    enum End: Equatable {
        /// It may be taken out.
        case out
        /// It is not there any more, though macOS did not eject it: it was pulled out, or somebody else ejected it.
        case gone
        /// Why it stays, as the end of a sentence.
        case failed(String)
        /// Nothing of it is mounted, but the card is still in, and macOS has said that something went wrong: what.
        case unmounted(String)
        /// The same, but the volume that was asked for is not mounted any more: only this other one on the card is.
        case partly(String, URL)
    }

    /// The volumes of the card, all that are on `media`; the one asked for is the first.
    let volumes: [URL]
    let media: Set<UInt64>
    let hooks: ImportWindowController.Hooks
    let eject: (URL) throws -> Void

    /// What of it is still mounted. Another card may be at its place by now, under the same name: that one is not ejected.
    private var mounted: [URL] {
        hooks.volumes().map(\.url).filter { volumes.contains($0) && hooks.disk($0)?.media.isDisjoint(with: media) == false }
    }

    /// Something may have a file of it open for a moment (Spotlight, a photo that was just shown): it is tried three times.
    func run() -> End {
        var tries = 0, left = mounted
        while let volume = left.first {
            let started = Trace.now()
            var error: Error?
            do { try eject(volume) } catch let other { error = other }
            Trace.log(String(format: "eject: %@ in %.0f ms: %@", volume.lastPathComponent, Trace.ms(since: started),
                             error.map { "\($0)" } ?? "done"))
            left = mounted
            // (That takes all of the card along. Should another volume stay, it is ejected too, and nothing is said before.)
            let said = error?.localizedDescription.trimmingCharacters(in: ["."])
            if left.isEmpty { return said.map { hooks.isIn(media) ? .unmounted($0) : .gone } ?? .out }
            guard error != nil || left.contains(volume) else { continue }
            tries += 1
            var reason = "it is in use"
            if let error, let said, !DiskImageEjector.isBusy(error) { (reason, tries) = (said, 3) }
            if tries == 3 { return left.contains(volumes[0]) ? .failed(reason) : .partly(reason, left[0]) }
            Thread.sleep(forTimeInterval: hooks.ejectAgainAfter)
            left = mounted
        }
        return .gone
    }
}
