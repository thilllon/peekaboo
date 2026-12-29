import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The alerts `InstallAlert.show` runs (#139), built by `makeAlert` and answered through `choice(for:)`: every question of
/// the copy started from a disk image (`Installation`), of the running copy's hand-over (`DiskImageUpdate`) and of a quit during an
/// import (`ImportWindowController`). The alerts
/// are laid out as `runModal` would lay them out, but never run: nothing is shown and nothing takes the focus.
final class InstallAlertTests: ViewerTestCase {
    private typealias Response = NSApplication.ModalResponse
    private static let (returnKey, escapeKey) = ("\r", "\u{1b}")

    /// `question`'s alert, laid out: its texts, the buttons' titles (in order) and key equivalents (`keys`), and the
    /// window's default button (Return), the first one or none. Each button's response answers its choice; a session
    /// that ended some other way, what Escape chooses (`escape`), else the first button's. `label` names it in failures.
    private func check<Choice>(_ question: InstallAlert<Choice>, _ label: String, titles: [String], keys: [String],
                               escape: Choice?, line: UInt = #line) {
        let alert = question.makeAlert()
        alert.layout()
        XCTAssertEqual(alert.messageText, question.message, label, line: line)
        XCTAssertEqual(alert.informativeText, question.information, label, line: line)
        XCTAssertEqual(alert.buttons.map(\.title), titles, label, line: line)
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), keys, label, line: line)
        XCTAssertEqual(question.keyEquivalents, keys, label, line: line)
        // What Return presses: the window's default button, the one with the Return key equivalent (none without one).
        XCTAssertTrue(alert.window.defaultButtonCell === (question.hasDefault ? alert.buttons.first?.cell : nil),
                      "\(label): default \(String(describing: alert.window.defaultButtonCell))", line: line)
        XCTAssertFalse(alert.window.isVisible, "\(label): built, never shown", line: line)
        for (index, button) in question.buttons.enumerated() {
            XCTAssertEqual(question.choice(for: Response(Response.alertFirstButtonReturn.rawValue + index)), button.choice,
                           "\(label): \(button.title)", line: line)
        }
        for response in [Response.alertThirdButtonReturn, .abort, .stop, .cancel] {
            XCTAssertEqual(question.choice(for: response), escape ?? question.buttons[0].choice, "\(label): \(response)",
                           line: line)
        }
    }

    func testTheCopyOnADiskImageAsksWithTheDefaultOnReturnAndQuitOnEscape() {
        // The user has just opened this copy: the first button is the default. Escape is Quit, and nothing in the
        // same-build question that offers Reinstall (no reinstall by accident).
        let home = root.appendingPathComponent("home", isDirectory: true)
        let target = root.appendingPathComponent("Applications/Peekaboo.app", isDirectory: true)
        let other = home.appendingPathComponent("Applications/Peekaboo.app", isDirectory: true)
        func installed(_ app: URL, _ build: Int, replaceable: Bool = true) -> AppInstall.Installed {
            AppInstall.Installed(app: app, build: build, version: releaseVersion(build).name, isReplaceable: replaceable)
        }
        let (returnKey, escapeKey) = (Self.returnKey, Self.escapeKey)
        for (found, titles, keys, escape) in [
            (AppInstall.Found.nothing, ["Install", "Quit"], [returnKey, escapeKey], Installation.Choice.quit),
            (.replaced(installed(target, 25)), ["Replace", "Quit"], [returnKey, escapeKey], .quit),
            (.replaced(installed(target, 26)), ["Open", "Reinstall"], [returnKey, ""], nil),
            (.kept(installed(other, 26)), ["Open", "Reinstall"], [returnKey, ""], nil),
            (.kept(installed(other, 26, replaceable: false)), ["Open", "Quit"], [returnKey, escapeKey], .quit),
            (.kept(installed(target, 27)), ["Open It", "Quit"], [returnKey, escapeKey], .quit),
        ] as [(AppInstall.Found, [String], [String], Installation.Choice?)] {
            let question = Installation.question(found, version: releaseVersion(26), target: target, home: home)
            XCTAssertTrue(question.hasDefault, "\(found)")
            XCTAssertEqual(question.escape, escape, "\(found)")
            check(question, "\(found)", titles: titles, keys: keys, escape: escape)
        }
    }

    func testTheHandOverHasNoDefaultButtonAndLaterOnEscape() {
        // It comes at a plain click back into the window too, unasked: a Return typed for the viewer (full screen) must
        // not restart the app, so no button is on Return. Escape is Later.
        for (photo, ready) in [(true, nil), (false, nil), (true, releaseVersion(27))] as [(Bool, AppVersion?)] {
            let question = DiskImageUpdate.question(releaseVersion(26), ready: ready, replacing: releaseVersion(25), onPhoto: photo)
            XCTAssertFalse(question.hasDefault)
            check(question, "photo \(photo), ready \(String(describing: ready))", titles: ["Replace and Restart", "Later"],
                  keys: ["", Self.escapeKey], escape: DiskImageUpdate.Choice.later)
        }
    }

    /// A quit during an import (#131): Return keeps importing, and so does Escape, which `run` hands to that button, as it has one
    /// key already.
    func testAQuitDuringAnImportAsksWithKeepOnReturn() {
        check(ImportWindowController.question(left: 1_814, of: 2_226), "import", titles: ["Keep Importing", "Stop and Quit"],
              keys: [Self.returnKey, ""], escape: .keep)
    }
}
