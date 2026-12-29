import AppKit
import Carbon.HIToolbox

/// What Peekaboo asks before it installs a copy from a disk image (#139): the copy started from one (`Installation`) and
/// the running copy that staged one (`DiskImageUpdate`); and before it quits while it imports photos (#131). One alert with
/// the app's icon; those of an install name the versions. AppKit reads it to VoiceOver. Built only when it is asked; the
/// hooks that ask it are faked in tests, which never show one (`makeAlert` and `choice(for:)` are tested on an alert that is
/// never run).
struct InstallAlert<Choice: Equatable>: Equatable {
    struct Button: Equatable {
        var title: String
        var choice: Choice
    }

    var message: String
    var information: String
    /// In order: the first is the default, on Return (unless `hasDefault` is false).
    var buttons: [Button]
    /// What Escape chooses; nil: nothing (no choice there should be made by accident).
    var escape: Choice?
    /// The first button is the default, on Return. False for a question that comes unasked (the running copy's, at a
    /// click back into its window): a Return typed for the viewer (full screen) must not answer it, so none is.
    var hasDefault = true

    var choices: [Choice] { buttons.map(\.choice) }

    /// Each button's key equivalent, in order: Return ("\r") on the default, Escape ("\u{1b}") on the button of the
    /// `escape` choice, none on the others.
    var keyEquivalents: [String] {
        buttons.indices.map { index in
            if index == 0, hasDefault { return "\r" }
            return buttons[index].choice == escape ? "\u{1b}" : ""
        }
    }

    /// The alert, with the app's icon and the buttons' key equivalents set (AppKit's own, Return on the first button and
    /// Escape on one titled Cancel, are replaced). Building it shows nothing; `show` runs it.
    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.icon = NSApp.applicationIconImage
        for (button, key) in zip(buttons, keyEquivalents) { alert.addButton(withTitle: button.title).keyEquivalent = key }
        return alert
    }

    /// The choice of the button `response` names (`runModal`'s answer); for a session that ended some other way, what
    /// Escape chooses, else the first button's.
    func choice(for response: NSApplication.ModalResponse) -> Choice {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return buttons.indices.contains(index) ? buttons[index].choice : escape ?? buttons[0].choice
    }

    /// Show it, app-modal and in front, and hand the choice to `answer` on the main thread. It runs from the run loop,
    /// outside the Dispatch block that asks: a modal session inside one would hold up the main queue until it ends.
    func show(_ answer: @escaping (Choice) -> Void) { RunLoop.main.perform(inModes: [.default]) { answer(run()) } }

    /// Show it, app-modal and in front, until it is answered.
    func run() -> Choice {
        let alert = makeAlert()
        // A button has one key: Escape finds a default that it chooses too here.
        let escapes = hasDefault && escape == buttons[0].choice
        let monitor = escapes ? NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            alert.buttons[0].performClick(nil)
            return nil
        } : nil
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        NSApp.activate()
        return choice(for: alert.runModal())
    }
}
