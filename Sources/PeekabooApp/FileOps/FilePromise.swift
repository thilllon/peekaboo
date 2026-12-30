import AppKit

/// Many files on a pasteboard, one item each (#115): what is copied of the photos selected in the grid, and dragged out of it.
///
/// Writing a file's URL takes the main thread 0.08 ms, 0.4 s for 5,000. So of more than a few each is promised first, in a tenth of
/// that, and then given bit by bit, which the window does not notice. It has to be given: an app that reads promises waits for each,
/// and gives up after some seconds (with 73 of 5,000). No other thread can do it: AppKit guards no pasteboard, so a newer copy got
/// files of the one before, or the process crashed.
final class FilePromise: NSObject, NSPasteboardWriting {
    /// So many are written at once, like a single one: under a millisecond.
    static let few = 10

    private let url: URL

    private init(_ url: URL) { self.url = url }

    /// What to write for `urls`: `keep` them once it is written.
    static func writers(for urls: [URL]) -> [NSPasteboardWriting] {
        urls.count > few ? urls.map(FilePromise.init) : urls.map { $0 as NSURL }
    }

    /// Gives what was promised to `pasteboard`, in the order of `writers`, right after it was written there, until something else is
    /// copied, here or in another app. Main thread, a millisecond in a turn: events come between two. (No timer, which macOS slows
    /// down once another app is in front, as it is when somebody pastes.)
    static func keep(_ urls: [URL], on pasteboard: NSPasteboard) {
        guard urls.count > few else { return }
        give(Array(zip(pasteboard.pasteboardItems ?? [], urls))[...])
    }

    private static func give(_ files: ArraySlice<(NSPasteboardItem, URL)>) {
        DispatchQueue.main.async {
            let end = DispatchTime.now() + .milliseconds(1)
            var left = files
            repeat {
                guard let (item, url) = left.popFirst(),
                      autoreleasepool(invoking: { item.setString(url.absoluteString, forType: .fileURL) }) else { return }
            } while DispatchTime.now() < end
            give(left)
        }
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { [.fileURL] }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        .promised
    }

    /// Asked for before it was given, also when Peekaboo quits first.
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? { url.absoluteString }
}
