import AppKit

/// What Peekaboo asks before it installs a copy from a disk image (#139): the copy started from one (`Installation`) and
/// the running copy that staged one (`DiskImageUpdate`). One alert with the app's icon that names the versions; AppKit
/// reads it to VoiceOver. Built only when it is asked; the hooks that ask it are faked in tests, which never show one.
struct InstallAlert<Choice: Equatable>: Equatable {
    struct Button: Equatable {
        var title: String
        var choice: Choice
    }

    var message: String
    var information: String
    /// The default (Return) first.
    var buttons: [Button]
    /// What Escape chooses; nil: nothing (no choice there should be made by accident).
    var escape: Choice?

    var choices: [Choice] { buttons.map(\.choice) }

    /// Show it, app-modal and in front, and hand the choice to `answer` on the main thread. It runs from the run loop,
    /// outside the Dispatch block that asks: a modal session inside one would hold up the main queue until it ends.
    func show(_ answer: @escaping (Choice) -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = information
            alert.icon = NSApp.applicationIconImage
            for button in buttons {
                let added = alert.addButton(withTitle: button.title)
                if button.choice == escape, button != buttons.first { added.keyEquivalent = "\u{1b}" }
            }
            NSApp.activate()
            let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            // A session ended some other way: what Escape chooses, else the default.
            answer(buttons.indices.contains(index) ? buttons[index].choice : escape ?? buttons[0].choice)
        }
    }
}
