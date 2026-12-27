import AppKit

/// What a command of another app gets: the action's toast, files, an error with its text, or that the user said no.
enum CommandAnswer: Equatable { case text(String), files([URL]), failed(String), cancelled }

/// The commands other apps send (Resources/Peekaboo.sdef, #134): Cocoa Scripting makes one for each Apple event, on the
/// main thread, and nothing before the first. macOS asks the user once for each app that sends them.
class ViewerCommand: NSScriptCommand {
    /// Those that wait, or whose file operation runs.
    private static var unanswered: [ViewerCommand] = []

    /// Answers through `done`: now, or once a file operation has ended.
    func run(in viewer: ViewerWindowController, done: @escaping (CommandAnswer) -> Void) {}

    final override func performDefaultImplementation() -> Any? {
        suspendExecution()  // `finish` resumes it, before this returns or later
        Self.unanswered.append(self)
        if let viewer = (NSApp.delegate as? AppDelegate)?.commandedViewer {
            run(in: viewer) { [weak self] in self?.finish($0) }
        } else {
            finish(.failed("Peekaboo is not ready"))
        }
        return nil
    }

    /// The app quits: the commands not answered yet are told.
    static func quit() {
        for command in unanswered { command.finish(.failed("Peekaboo quit before it ended")) }
    }

    private func finish(_ answer: CommandAnswer) {
        guard let k = Self.unanswered.firstIndex(where: { $0 === self }) else { return }
        Self.unanswered.remove(at: k)
        switch answer {
        case .text(let text): return resumeExecution(withResult: text)
        case .files(let files):
            // Off the main thread: with 5,000 files, macOS spends 0.2 s on the reply (a sandbox extension per file).
            return DispatchQueue.global(qos: .userInitiated).async { [self] in
                if let refusal = Self.tooMany(files) { return fail(errAEEventFailed, refusal) }
                resumeExecution(withResult: files)
            }
        case .failed(let text): fail(errAEEventFailed, text)
        case .cancelled: fail(userCanceledErr, "Cancelled")
        }
    }

    private func fail(_ number: Int, _ text: String) {
        (scriptErrorNumber, scriptErrorString) = (number, text)
        resumeExecution(withResult: nil)
    }

    /// Why `files` do not fit in one answer: past 25 MB macOS drops the reply, and the script gets a bare -1741. A file
    /// takes its URL there, its path three times and ~200 bytes (its sandbox extension; measured on macOS 26), so ~38,000
    /// files with paths of 110 bytes were the most that went through. A fifth of it is kept free. Never on the main
    /// thread.
    static func tooMany(_ files: [URL]) -> String? {
        let room = 20_000_000
        let size = files.reduce(0) { $0 + $1.absoluteString.utf8.count + 3 * $1.path.utf8.count + 256 }
        guard size > room else { return nil }
        let most = Int(Double(files.count) * Double(room) / Double(size))
        return "\(files.count) photos are too many for one answer (about \(most) fit): use a filter"
    }
}

/// `run action "<id>"`.
@objc(PeekabooRunAction) final class RunActionCommand: ViewerCommand {
    override func run(in viewer: ViewerWindowController, done: @escaping (CommandAnswer) -> Void) {
        viewer.run(directParameter as? String ?? "", done: done)
    }
}

/// `list photos`, with or without `filter "<criteria>"`.
@objc(PeekabooListPhotos) final class ListPhotosCommand: ViewerCommand {
    override func run(in viewer: ViewerWindowController, done: @escaping (CommandAnswer) -> Void) {
        viewer.list(evaluatedArguments?["filter"] as? String, done: done)
    }
}
