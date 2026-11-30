import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// A launch from a disk image (`Installation`) and the installed copy's eject (`DiskImageEjector`) through the real app
/// delegate, with every hook faked: nothing is installed, opened, ejected or quit, no alert is shown (the test answers
/// it), and no volume of the user's is read.
final class InstallationTests: ViewerTestCase {
    private var delegate: AppDelegate?
    private var savedArguments: [String] = []
    private var savedConfig: String?
    /// The question that waits for the test's answer (`launchInstalling` with no `answer`).
    private var unanswered: ((Installation.Choice) -> Void)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // The delegate's config store reads PEEKABOO_CONFIG when it is created: a file of the test's, never the user's.
        savedConfig = ProcessInfo.processInfo.environment["PEEKABOO_CONFIG"]
        let config = root.appendingPathComponent("launch.toml")
        try Data().write(to: config)
        setenv("PEEKABOO_CONFIG", config.path, 1)
        guard ConfigStore.defaultURL.path == config.path else { throw XCTSkip("PEEKABOO_CONFIG is not read back") }
        savedArguments = CommandLine.arguments
    }

    override func tearDown() {
        closeWindows(of: delegate)
        delegate = nil
        unanswered = nil
        CommandLine.arguments = savedArguments
        if let savedConfig { setenv("PEEKABOO_CONFIG", savedConfig, 1) } else { unsetenv("PEEKABOO_CONFIG") }
        super.tearDown()
    }

    private var target: URL { root.appendingPathComponent("Applications/Peekaboo.app", isDirectory: true) }
    /// The other Applications folder's copy.
    private var other: URL { root.appendingPathComponent("home/Applications/Peekaboo.app", isDirectory: true) }

    /// A Peekaboo.app at an App Translocation path in the scratch folder (no volume lookup needed to install it).
    private func translocatedApp(_ version: AppVersion = releaseVersion(26)) throws -> URL {
        let folder = root.appendingPathComponent("T/AppTranslocation/0F2A5C1E/d", isDirectory: true)
        return try fakePeekabooApp(in: folder, version: version).bundleURL
    }

    // MARK: Which launches install

    func testOnlyADiskImageOrATranslocatedPeekabooInstalls() throws {
        var asked: [String] = []
        func installation(_ path: String, _ arguments: [String] = [], scripted: Bool = false) -> Installation? {
            Installation.forLaunch(path: path, arguments: arguments, isScripted: { asked.append("scripted"); return scripted },
                                   target: { asked.append("target"); return self.target }, hooks: failingHooks())
        }
        // A normal launch: decided by the bundle path alone.
        for path in ["/Applications/Peekaboo.app", NSHomeDirectory() + "/Applications/Peekaboo.app", root.path] {
            XCTAssertNil(installation(path), path)
        }
        XCTAssertEqual(asked, [], "a normal launch asks nothing more")

        let app = try translocatedApp()
        let found = try XCTUnwrap(installation(app.path))
        XCTAssertEqual(found.app.path, app.path)
        XCTAssertEqual(found.version, releaseVersion(26))
        XCTAssertEqual(found.target, target)
        // Never in the self-test, a scripted run, or the copy an installation started (whatever its path says).
        XCTAssertNil(installation(app.path, ["--selftest", root.path]))
        XCTAssertNil(installation(app.path, scripted: true))
        XCTAssertNil(installation(app.path, ["\(AppInstall.ejectFlag)=4242"]))
        // Nor for anything but a versioned Peekaboo.app.
        XCTAssertNil(installation(app.appendingPathComponent("Contents/MacOS/Peekaboo").path))
        let other = root.appendingPathComponent("T/AppTranslocation/1/d/Peekaboo.app", isDirectory: true)
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.Other", "CFBundleVersion": "26",
                                                              "CFBundleShortVersionString": releaseVersion(26).name],
                                           format: .xml, options: 0).write(to: other.appendingPathComponent("Contents/Info.plist"))
        XCTAssertNil(installation(other.path))
        let undated = root.appendingPathComponent("T/AppTranslocation/2/d", isDirectory: true)
        let old = try fakePeekabooApp(in: undated, version: releaseVersion(26)).bundleURL
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.thilllon.Peekaboo", "CFBundleVersion": "1",
                                                              "CFBundleShortVersionString": "0.1.0"],
                                           format: .xml, options: 0).write(to: old.appendingPathComponent("Contents/Info.plist"))
        XCTAssertNil(installation(old.path), "a copy without a release version cannot be verified like an update")
    }

    func testADelegateWithoutAnInstallationBuildsItsWindow() throws {
        // main.swift decides before the delegate exists; tests never get that far, and a delegate without an installation
        // launches as usual.
        CommandLine.arguments = [savedArguments.first ?? "Peekaboo"]
        let delegate = AppDelegate()
        delegate.presentation = .headless
        self.delegate = delegate
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertNil(delegate.installation)
        XCTAssertNotNil(property(delegate, "viewer") as ViewerWindowController?)
    }

    // MARK: Handing over

    /// Hooks whose every call fails the test (the gate must not get that far).
    private func failingHooks() -> Installation.Hooks {
        Installation.Hooks(find: { _, _ in XCTFail("looked at Applications"); return .nothing },
                           ask: { _, _ in XCTFail("asked") },
                           install: { _, _, _ in XCTFail("installed"); return .installed },
                           runsHere: { _ in XCTFail("looked at this session's copies"); return false },
                           runsInAnotherAccount: { _ in XCTFail("looked at the processes"); return false },
                           quit: { _ in XCTFail("quit a copy"); return false },
                           open: { _, _, _, _, _ in XCTFail("opened") }, terminate: { XCTFail("quit") })
    }

    private struct Opened: Equatable {
        var urls: [URL]
        var app: URL
        var newInstance: Bool
        var arguments: [String]
    }

    /// The calls a launch's hooks make, in order. Applications, the install and the processes are looked at off the main
    /// thread (the ejector's hooks run on its queue), so they are recorded under a lock and any read is safe. A test that
    /// waits for the copy to quit (`waitUntilQuit`) reads the complete list, instead of one a hook still adds to (#158).
    private final class Calls: @unchecked Sendable {
        private let recorded = Locked<[String]>([])
        /// Fulfilled when the copy quits (`Installation.Hooks.terminate`). Made with the initializer, unlike
        /// `expectation(description:)`, so that a second quit, or one after the test has ended, does not raise.
        let terminated = XCTestExpectation(description: "the copy quits")
        var all: [String] { recorded.value }
        func record(_ call: String) { recorded.mutate { $0.append(call) } }
    }

    /// Wait until the copy quits (on the main thread, after every hook that runs off it has returned): all its calls are
    /// recorded by then.
    private func waitUntilQuit(_ calls: Calls, _ context: String? = nil, line: UInt = #line) {
        XCTAssertEqual(XCTWaiter.wait(for: [calls.terminated], timeout: 5), .completed,
                       "\(context.map { "\($0): " } ?? "")\(calls.all)", line: line)
    }

    /// A delegate launched from a fake disk image, with the file `first` on the command line. It finds `found` in
    /// Applications (or fails with `findFailure`) and asks (`asked` sees the question), which the test answers with
    /// `answer` as an alert would, once it has closed (nil: later, through `unanswered`). Its installation reports
    /// `outcomes` one after the other (or throws `failure`); `running` lists the bundles a copy runs in this session,
    /// `otherAccounts` those a process of another account runs, `quit` answers the request to quit one, `opened` sees
    /// each hand-over (before it completes), and `calls` gets every hook's call.
    private func launchInstalling(_ outcomes: [AppInstall.Outcome] = [], found: AppInstall.Found = .nothing,
                                  findFailure: Error? = nil, answer: Installation.Choice? = .install,
                                  failure: Error? = nil, running: Set<URL> = [], otherAccounts: Set<URL> = [],
                                  quit: Bool = true, openError: Error? = nil, first: URL, calls: Calls,
                                  asked: @escaping (InstallAlert<Installation.Choice>) -> Void = { _ in },
                                  opened: @escaping (Opened) -> Void) throws -> AppDelegate {
        var outcomes = outcomes
        let record = calls.record
        let hooks = Installation.Hooks(find: { version, target in
            XCTAssertFalse(Thread.isMainThread, "Applications is looked at off the main thread")
            record("find \(version) at \(target.path)")
            if let findFailure { throw findFailure }
            return found
        }, ask: { [weak self] question, reply in
            XCTAssertTrue(Thread.isMainThread, "asked on the main thread")
            record("ask")
            asked(question)
            guard let answer else { self?.unanswered = reply; return }
            XCTAssertTrue(question.choices.contains(answer), "\(answer) is not offered: \(question.choices)")
            RunLoop.main.perform(inModes: [.default]) { reply(answer) }
        }, install: { app, version, target in
            XCTAssertFalse(Thread.isMainThread, "the install runs off the main thread")
            record("install \(app.lastPathComponent) \(version) at \(target.path)")
            if let failure { throw failure }
            guard !outcomes.isEmpty else {
                XCTFail("installed more often than the test expects")
                throw UpdateError.install("no install expected")
            }
            return outcomes.removeFirst()
        }, runsHere: { app in
            XCTAssertFalse(Thread.isMainThread, "this session's copies are looked at off the main thread")
            record("runs here? \(app.path)")
            return running.contains(app)
        }, runsInAnotherAccount: { app in
            XCTAssertFalse(Thread.isMainThread, "the processes are looked at off the main thread")
            record("another account? \(app.path)")
            return otherAccounts.contains(app)
        }, quit: { target in
            XCTAssertFalse(Thread.isMainThread, "waiting for a copy to quit happens off the main thread")
            record("quit \(target.path)")
            return quit
        }, open: { urls, app, newInstance, arguments, done in
            XCTAssertTrue(Thread.isMainThread)
            record("open \(urls.map(\.lastPathComponent).joined(separator: " "))")
            opened(Opened(urls: urls, app: app, newInstance: newInstance, arguments: arguments))
            DispatchQueue.global().async { done(openError) }
        }, terminate: {
            XCTAssertTrue(Thread.isMainThread, "Peekaboo quits on the main thread")
            record("quit")
            calls.terminated.fulfill()
        })
        CommandLine.arguments = [savedArguments.first ?? "Peekaboo", first.path, "-NSDocumentRevisionsDebugMode", "YES"]
        let delegate = AppDelegate()
        delegate.presentation = .headless
        delegate.installation = Installation(app: try translocatedApp(), version: releaseVersion(26), target: target, hooks: hooks)
        self.delegate = delegate
        return delegate
    }

    private func launch(_ delegate: AppDelegate) {
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    }

    func testAnInstallationBuildsNoWindowAndHandsTheFilesToTheInstalledCopy() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let b = writeImage(folder.appendingPathComponent("b.jpg"), width: 64, height: 48, gray: 0.5)
        let c = writeImage(folder.appendingPathComponent("c.jpg"), width: 64, height: 48, gray: 0.7)
        let calls = Calls()
        var opened: [Opened] = []
        let delegate = try launchInstalling([.installed], first: a, calls: calls, opened: { opened.append($0) })
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertNil(property(delegate, "viewer") as ViewerWindowController?, "no window")
        // AppKit hands the command line's file over again, as an open-documents event.
        delegate.application(NSApp, open: [b, a])
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        // A file opened while Peekaboo looks, asks or installs goes along too.
        delegate.application(NSApp, open: [c])
        waitUntilQuit(calls)
        XCTAssertEqual(calls.all, ["find \(releaseVersion(26)) at \(target.path)", "ask",
                                   "install Peekaboo.app \(releaseVersion(26)) at \(target.path)", "open a.jpg b.jpg c.jpg", "quit"])
        XCTAssertEqual(opened, [Opened(urls: [a, b, c], app: target, newInstance: true, arguments: ["--eject-disk-images=\(getpid())"])],
                       "a new instance, while this copy still runs")
        XCTAssertNil(property(delegate, "viewer") as ViewerWindowController?, "still no window")
        XCTAssertFalse(NSApp.windows.contains { $0 is ViewerWindow && $0.isVisible })
    }

    func testAKeptOrRunningCopyGetsTheFiles() throws {
        // What the install finds when it runs, after the user chose Install (another copy may have put it there since
        // Peekaboo looked): handed over as before.
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let eject = "--eject-disk-images=\(getpid())"
        let keptNewer = [eject, "--kept-newer"]
        let cases: [(AppInstall.Outcome, Set<URL>, Opened)] = [
            // A newer build at the target: started, and told that nothing was installed.
            (.kept(target, build: 27), [], Opened(urls: [a], app: target, newInstance: true, arguments: keptNewer)),
            // The same build in the other Applications folder: started; it is the one installed.
            (.kept(other, build: 26), [], Opened(urls: [a], app: other, newInstance: true, arguments: [eject])),
            // Running here already (the same or a newer build): the files go to it, nothing is ejected.
            (.running(target, build: 26), [target], Opened(urls: [a], app: target, newInstance: false, arguments: [])),
            (.running(other, build: 27), [other], Opened(urls: [a], app: other, newInstance: false, arguments: [])),
            // Running in another account only, whose process the install counts too (#135): NSWorkspace cannot hand it
            // the files, and would start one here without the eject option. Started here as a kept copy is, instead.
            (.running(target, build: 26), [], Opened(urls: [a], app: target, newInstance: true, arguments: [eject])),
            (.running(other, build: 27), [], Opened(urls: [a], app: other, newInstance: true, arguments: keptNewer)),
        ]
        for (outcome, running, expected) in cases {
            let calls = Calls()
            var opened: [Opened] = []
            let delegate = try launchInstalling([outcome], running: running, first: a, calls: calls,
                                                opened: { opened.append($0) })
            launch(delegate)
            waitUntilQuit(calls, "\(outcome)")
            XCTAssertFalse(calls.all.contains { $0.hasPrefix("quit /") }, "\(outcome): nothing to quit")
            XCTAssertEqual(opened, [expected], "\(outcome), running here: \(running)")
            XCTAssertNil(property(delegate, "viewer") as ViewerWindowController?)
        }
    }

    func testAnOlderCopyRunningAtTheTargetIsQuitFirst() throws {
        // Peekaboo stays open after its last window closes: an older one usually runs when a newer disk image is opened.
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        var calls = Calls()
        var opened: [Opened] = []
        let older = AppInstall.Found.replaced(.init(app: target, build: 25, version: releaseVersion(25).name))
        let delegate = try launchInstalling([.running(target, build: 25), .installed], found: older, answer: .install, first: a,
                                            calls: calls, opened: { opened.append($0) })
        launch(delegate)
        waitUntilQuit(calls)
        let install = "install Peekaboo.app \(releaseVersion(26)) at \(target.path)"
        XCTAssertEqual(calls.all, ["find \(releaseVersion(26)) at \(target.path)", "ask", install,
                                   "another account? \(target.path)", "quit \(target.path)", install, "open a.jpg", "quit"])
        XCTAssertEqual(opened, [Opened(urls: [a], app: target, newInstance: true, arguments: ["--eject-disk-images=\(getpid())"])])
        delegate.installation = nil

        // Its update installer may have put a newer build there meanwhile: that one is kept and started.
        calls = Calls()
        opened = []
        let again = try launchInstalling([.running(target, build: 25), .kept(target, build: 27)], found: older, first: a,
                                         calls: calls, opened: { opened.append($0) })
        launch(again)
        waitUntilQuit(calls)
        XCTAssertEqual(opened.map(\.arguments), [["--eject-disk-images=\(getpid())", "--kept-newer"]])
    }

    func testWhenTheInstallFailsPeekabooOpensTheFilesHere() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 900, height: 600, gray: 0.4)
        let stillRunning = "Peekaboo could not be installed in Applications\n"
            + "The Peekaboo there is still running: quit every Peekaboo, then open this one again"
        let anotherApp = "Peekaboo could not be installed in Applications\nPeekaboo.app in Applications is another app"
        let another = UpdateError.install("Peekaboo.app in Applications is another app")
        for (outcomes, findFailure, failure, quit, openError, toast) in [
            // Another app at the target, seen when Peekaboo looks: nothing to ask about.
            ([], another as Error?, nil as Error?, true, nil as Error?, anotherApp),
            ([AppInstall.Outcome.installed], nil, another, true, nil, anotherApp),
            ([.installed], nil, nil, true, CocoaError(.fileNoSuchFile), "Peekaboo could not start Peekaboo.app in Applications\n"),
            // An older copy at the target that does not quit, or that runs again by the time it is installed.
            ([.running(target, build: 25)], nil, nil, false, nil, stillRunning),
            ([.running(target, build: 25), .running(target, build: 25)], nil, nil, true, nil, stillRunning),
        ] {
            let calls = Calls()
            let delegate = try launchInstalling(outcomes, findFailure: findFailure, failure: failure, quit: quit,
                                                openError: openError, first: a, calls: calls, opened: { _ in })
            launch(delegate)
            XCTAssertTrue(spin(5) { (property(delegate, "viewer") as ViewerWindowController?)?.displayedFile?.name == "a.jpg" },
                          "the file opens here after all: \(calls.all)")
            let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
            XCTAssertNil(delegate.installation)
            XCTAssertFalse(calls.all.contains("quit"), "\(calls.all)")
            XCTAssertEqual(calls.all.contains("ask"), findFailure == nil, "\(calls.all)")
            XCTAssertTrue(toastText(viewer)?.hasPrefix(toast) == true, toastText(viewer) ?? "no toast")
            assertNothingOnScreen()
            viewer.window?.close()
            spin(0.05)
        }
    }

    func testACopyThatAnotherAccountRunsIsNeitherQuitNorWaitedFor() throws {
        // Another account runs the copy this one would replace (#135). This session cannot quit it, and the install
        // waited the whole 10 s for it, then failed with "quit every Peekaboo", which this user cannot do. It fails at
        // once now and says why, and a copy this session runs there too is not quit for nothing.
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.4)
        let toast = "Peekaboo could not be installed in Applications\n"
            + "The Peekaboo there is open in another account: quit it there, then open this one again"
        let find = "find \(releaseVersion(26)) at \(target.path)"
        let install = "install Peekaboo.app \(releaseVersion(26)) at \(target.path)"
        let older = AppInstall.Found.replaced(.init(app: target, build: 25, version: releaseVersion(25).name))
        let same = AppInstall.Found.replaced(.init(app: target, build: 26, version: releaseVersion(26).name,
                                                   isReplaceable: true))
        let cases: [(Installation.Choice, AppInstall.Found, AppInstall.Outcome, Set<URL>)] = [
            (.install, older, .running(target, build: 25), []),  // an older one, to replace
            (.install, older, .running(target, build: 25), [target]),  // running in this session too
            (.reinstall, same, .running(target, build: 26), []),  // the same build, to reinstall
        ]
        for (answer, found, outcome, running) in cases {
            let calls = Calls()
            let delegate = try launchInstalling([outcome], found: found, answer: answer, running: running,
                                                otherAccounts: [target], first: a, calls: calls,
                                                opened: { XCTFail("handed over: \($0)") })
            launch(delegate)
            XCTAssertTrue(spin(5) { (property(delegate, "viewer") as ViewerWindowController?)?.displayedFile?.name == "a.jpg" },
                          "the file opens here: \(calls.all)")
            let viewer: ViewerWindowController = try XCTUnwrap(property(delegate, "viewer"))
            XCTAssertEqual(calls.all, [find, "ask", install, "another account? \(target.path)"],
                           "\(answer), running here: \(running)")
            XCTAssertTrue(toastText(viewer)?.hasPrefix(toast) == true, toastText(viewer) ?? "no toast")
            assertNothingOnScreen()
            viewer.window?.close()
            spin(0.05)
        }
    }

    func testFilesThatArriveDuringTheHandOverFollowTheOthers() throws {
        // The user, seeing no window yet, opens more files while the installed copy starts: they are not lost.
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let b = writeImage(folder.appendingPathComponent("b.jpg"), width: 64, height: 48, gray: 0.5)
        let c = writeImage(folder.appendingPathComponent("c.jpg"), width: 64, height: 48, gray: 0.7)
        let calls = Calls()
        var opened: [Opened] = []
        weak var weakDelegate: AppDelegate?
        let delegate = try launchInstalling([.installed], first: a, calls: calls, opened: { handOver in
            opened.append(handOver)
            switch opened.count {
            case 1: weakDelegate?.application(NSApp, open: [b, a])  // b is new, a went along already
            case 2: weakDelegate?.application(NSApp, open: [b, c])  // b is handed back here: not sent again
            default: break
            }
        })
        weakDelegate = delegate
        launch(delegate)
        waitUntilQuit(calls)
        let eject = "--eject-disk-images=\(getpid())"
        XCTAssertEqual(opened, [Opened(urls: [a], app: target, newInstance: true, arguments: [eject]),
                                Opened(urls: [b], app: target, newInstance: false, arguments: []),
                                Opened(urls: [c], app: target, newInstance: false, arguments: [])])
        XCTAssertEqual(calls.all.filter { $0 == "quit" }.count, 1)
        XCTAssertEqual(calls.all.last, "quit", "only once every file is there")
    }

    func testQuittingACopyWaitsUntilNoProcessRunsItsBundle() {
        // The processes that run the bundle, faked: one that no app this session could quit, like the update installer a
        // quitting copy starts, or a copy of another user's. Nothing is quit and no process is started (a copy of a
        // system binary run by a test makes Gatekeeper put dialogs on screen: issue #87).
        var calls: [String] = []
        /// `Installation.quit` of the target, while `running(n)` runs it at the n-th look.
        func quit(timeout: TimeInterval, running: (Int) -> [pid_t]) -> Bool {
            var looks = 0
            return Installation.quit(target, timeout: timeout, quitCopies: { calls.append("quit \($0.path)") }) { app in
                calls.append("look \(app.path)")
                looks += 1
                return running(looks)
            }
        }
        let (quitCopies, look) = ("quit \(target.path)", "look \(target.path)")
        XCTAssertTrue(quit(timeout: 0.2) { _ in [] }, "nothing runs it")
        XCTAssertEqual(calls, [quitCopies, look], "the copies are quit first")

        calls = []
        let started = Date()
        XCTAssertFalse(quit(timeout: 0.3) { _ in [4242] }, "it still runs")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.3)
        XCTAssertEqual(calls.first, quitCopies)
        XCTAssertGreaterThan(calls.count, 2, "it is looked at again while it runs: \(calls)")

        calls = []
        XCTAssertTrue(quit(timeout: 5) { $0 < 4 ? [4242] : [] }, "it has exited")
        XCTAssertEqual(calls, [quitCopies] + Array(repeating: look, count: 4))
    }

    func testQuittingAsksTheSystemWhichProcessesRunTheBundle() throws {
        // `quit`'s default process list, the system's (the copies to quit stay faked): sleep(1) runs from /bin, at its own
        // path (never a copy: issue #87). Shells run from /bin too, so only "it still runs" can be checked there.
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.run()
        defer { if sleep.isRunning { sleep.terminate() } }
        XCTAssertFalse(Installation.quit(URL(fileURLWithPath: "/bin", isDirectory: true), timeout: 0.2, quitCopies: { _ in }),
                       "sleep runs from /bin")
    }

    func testOnlyACopyInThisSessionCountsAsTheOneThatRuns() {
        // The live hooks, asked of the system: nothing is started or quit. launchd runs from /sbin as root, another
        // account as far as this one is concerned, and stands in for another account's Peekaboo: the process list names
        // it, as it names every account's processes (#135), but it is no copy that runs in this session.
        let sbin = URL(fileURLWithPath: "/sbin", isDirectory: true)
        XCTAssertTrue(AppInstall.processes(runningFrom: sbin).contains(1), "launchd")
        XCTAssertFalse(Installation.Hooks.live.runsHere(sbin), "no copy of Peekaboo in this session runs from /sbin")
        XCTAssertEqual(Installation.Hooks.live.runsInAnotherAccount(sbin), getuid() != 0, "unless the tests run as root")
        XCTAssertFalse(Installation.Hooks.live.runsInAnotherAccount(root), "nothing runs from the scratch folder")
    }

    // MARK: Asking first

    func testEachStateAsksOneQuestionThatNamesTheVersions() {
        let home = root.appendingPathComponent("home", isDirectory: true)
        typealias Button = InstallAlert<Installation.Choice>.Button
        func question(_ found: AppInstall.Found, target: URL? = nil) -> InstallAlert<Installation.Choice> {
            Installation.question(found, version: releaseVersion(26), target: target ?? self.target, home: home)
        }
        func copy(_ app: URL, _ build: Int, _ version: String?? = .none, replaceable: Bool = true) -> AppInstall.Installed {
            AppInstall.Installed(app: app, build: build, version: version ?? releaseVersion(build).name, isReplaceable: replaceable)
        }
        let quit = Button(title: "Quit", choice: .quit)

        // Nothing installed.
        let install = InstallAlert(message: "Install Peekaboo 20261126-000026 in Applications?",
                                   information: "Peekaboo then opens from there.",
                                   buttons: [Button(title: "Install", choice: .install), quit], escape: .quit)
        XCTAssertEqual(question(.nothing), install)
        XCTAssertEqual(question(.nothing, target: other).message, "Install Peekaboo 20261126-000026 in Applications in your home folder?")

        // An older build: Replace, or Quit, which changes nothing. It is never opened instead, Escape included: the
        // releases that understand `--eject-disk-images` would eject other accounts' disk images, or install this copy
        // from the image after all.
        let replace = InstallAlert(message: "Peekaboo 20261125-000025 is installed in Applications. Replace it with 20261126-000026?",
                                   information: "Peekaboo then opens from there. Quit changes nothing.",
                                   buttons: [Button(title: "Replace", choice: .install), quit], escape: .quit)
        XCTAssertEqual(question(.replaced(copy(target, 25))), replace)
        XCTAssertEqual(question(.replaced(copy(target, 25, replaceable: false))), replace)
        XCTAssertEqual(question(.replaced(copy(target, 1, "0.1.0"))).message,
                       "Peekaboo 0.1.0 is installed in Applications. Replace it with 20261126-000026?")
        XCTAssertEqual(question(.replaced(copy(target, 3, .some(nil)))).message,
                       "Peekaboo build 3 is installed in Applications. Replace it with 20261126-000026?")

        // The same build, at the target or in the other folder: Open, or Reinstall. Escape does neither.
        let open = InstallAlert(message: "Peekaboo 20261126-000026 is already in Applications.",
                                information: "Reinstall replaces it with this copy.",
                                buttons: [Button(title: "Open", choice: .open), Button(title: "Reinstall", choice: .reinstall)],
                                escape: nil)
        XCTAssertEqual(question(.replaced(copy(target, 26))), open)
        XCTAssertEqual(question(.kept(copy(other, 26))).message, "Peekaboo 20261126-000026 is already in Applications in your home folder.")
        XCTAssertEqual(question(.kept(copy(other, 26))).choices, [.open, .reinstall])
        // One this user may not replace, such as another account's in /Applications while the target is the home folder's
        // (a reinstall would fail there): Open, or Quit.
        let openOrQuit = InstallAlert(message: "Peekaboo 20261126-000026 is already in Applications.",
                                      information: "This copy is the same version: nothing is installed.",
                                      buttons: [Button(title: "Open", choice: .open), quit], escape: .quit)
        XCTAssertEqual(question(.kept(copy(target, 26, replaceable: false)), target: other), openOrQuit)
        XCTAssertEqual(question(.replaced(copy(target, 26, replaceable: false))), openOrQuit)

        // A newer build: Open It, or Quit.
        let newer = InstallAlert(message: "A newer Peekaboo (20261127-000027) is already in Applications.",
                                 information: "This copy is 20261126-000026, an older version: nothing is installed.",
                                 buttons: [Button(title: "Open It", choice: .open), quit], escape: .quit)
        XCTAssertEqual(question(.kept(copy(target, 27))), newer)
        XCTAssertEqual(question(.kept(copy(target, 27, replaceable: false))), newer)
        XCTAssertEqual(question(.kept(copy(other, 28))).message,
                       "A newer Peekaboo (20261128-000028) is already in Applications in your home folder.")
    }

    /// Launch with `found` in Applications, answer `answer`, and wait until the copy quits; the calls the hooks saw and
    /// the hand-overs. `running`: the bundles a copy runs in this session; `otherAccounts`: those another account runs.
    private func answering(_ answer: Installation.Choice, found: AppInstall.Found, outcomes: [AppInstall.Outcome] = [],
                           running: Set<URL> = [], otherAccounts: Set<URL> = [], file: URL,
                           line: UInt = #line) throws -> (calls: [String], opened: [Opened], asked: [String]) {
        let calls = Calls()
        var opened: [Opened] = [], asked: [String] = []
        let delegate = try launchInstalling(outcomes, found: found, answer: answer, running: running,
                                            otherAccounts: otherAccounts, first: file,
                                            calls: calls, asked: { asked.append($0.message) },
                                            opened: { opened.append($0) })
        launch(delegate)
        waitUntilQuit(calls, "\(answer)", line: line)
        spin(0.05)
        XCTAssertNil(property(delegate, "viewer") as ViewerWindowController?, "no window", line: line)
        delegate.installation = nil
        return (calls.all, opened, asked)
    }

    func testNothingInstalledInstallsOrQuits() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let (find, install) = ("find \(releaseVersion(26)) at \(target.path)", "install Peekaboo.app \(releaseVersion(26)) at \(target.path)")
        let installed = try answering(.install, found: .nothing, outcomes: [.installed], file: a)
        XCTAssertEqual(installed.asked, ["Install Peekaboo \(releaseVersion(26)) in Applications?"])
        XCTAssertEqual(installed.calls, [find, "ask", install, "open a.jpg", "quit"])
        XCTAssertEqual(installed.opened, [Opened(urls: [a], app: target, newInstance: true, arguments: ["--eject-disk-images=\(getpid())"])])

        // Quit: nothing is installed or opened, so no copy ejects the disk image either.
        let quit = try answering(.quit, found: .nothing, file: a)
        XCTAssertEqual(quit.calls, [find, "ask", "quit"])
        XCTAssertEqual(quit.opened, [])
    }

    func testAnOlderBuildIsReplacedOrLeftAsItIs() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let eject = "--eject-disk-images=\(getpid())"
        let find = "find \(releaseVersion(26)) at \(target.path)"
        let older = AppInstall.Found.replaced(.init(app: target, build: 25, version: releaseVersion(25).name))
        // Replace (its copy running at the target is quit first: testAnOlderCopyRunningAtTheTargetIsQuitFirst).
        let replaced = try answering(.install, found: older, outcomes: [.installed], file: a)
        XCTAssertEqual(replaced.calls, [find, "ask", "install Peekaboo.app \(releaseVersion(26)) at \(target.path)", "open a.jpg", "quit"])
        XCTAssertEqual(replaced.opened, [Opened(urls: [a], app: target, newInstance: true, arguments: [eject])])

        // Quit: nothing is installed, and the old copy is neither started nor handed the files, running or not. Started
        // with `--eject-disk-images`, 20261126-6c7b06 and 517cb0 would eject other accounts' disk images too, and 517cb0
        // and later would stage this copy from the image still mounted and install it.
        for running in [[], [target]] as [Set<URL>] {
            let left = try answering(.quit, found: older, running: running, file: a)
            XCTAssertEqual(left.calls, [find, "ask", "quit"], "running: \(running)")
            XCTAssertEqual(left.opened, [])
        }

        // Nor if Open came back all the same, which this question never offers (answered through `unanswered`, which skips
        // the fake's check of what is offered).
        let calls = Calls()
        var opened: [Opened] = []
        let delegate = try launchInstalling(found: older, answer: nil, first: a, calls: calls, opened: { opened.append($0) })
        launch(delegate)
        XCTAssertTrue(spin(5) { self.unanswered != nil }, "\(calls.all)")
        unanswered?(.open)
        waitUntilQuit(calls)
        XCTAssertEqual(calls.all, [find, "ask", "quit"])
        XCTAssertEqual(opened, [])
    }

    func testTheSameBuildOpensOrIsReinstalled() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let eject = "--eject-disk-images=\(getpid())"
        let find = "find \(releaseVersion(26)) at \(target.path)"
        let install = "install Peekaboo.app \(releaseVersion(26)) at \(target.path)"
        let atTarget = AppInstall.Found.replaced(.init(app: target, build: 26, version: releaseVersion(26).name, isReplaceable: true))
        let inOther = AppInstall.Found.kept(.init(app: other, build: 26, version: releaseVersion(26).name, isReplaceable: true))

        // Open: nothing is installed; the copy there gets the files (never told it is newer), the one asked about: a new
        // instance of it when it does not run, even while the other folder's copy does...
        let opened = try answering(.open, found: atTarget, running: [other], file: a)
        XCTAssertEqual(opened.calls, [find, "ask", "runs here? \(target.path)", "open a.jpg", "quit"])
        XCTAssertEqual(opened.opened, [Opened(urls: [a], app: target, newInstance: true, arguments: [eject])])
        let openedThere = try answering(.open, found: inOther, running: [target], file: a)
        XCTAssertEqual(openedThere.calls, [find, "ask", "runs here? \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(openedThere.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: [eject])])
        // ...and the copy that runs it when it does.
        let runningThere = try answering(.open, found: inOther, running: [other], file: a)
        XCTAssertEqual(runningThere.calls, [find, "ask", "runs here? \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(runningThere.opened, [Opened(urls: [a], app: other, newInstance: false, arguments: [])])

        // A copy this user may not replace is not offered a reinstall: Open, or Quit, which changes nothing.
        let notMine = AppInstall.Found.kept(.init(app: other, build: 26, version: releaseVersion(26).name))
        let left = try answering(.quit, found: notMine, file: a)
        XCTAssertEqual(left.calls, [find, "ask", "quit"])
        XCTAssertEqual(left.opened, [])
        let openedNotMine = try answering(.open, found: notMine, file: a)
        XCTAssertEqual(openedNotMine.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: [eject])])
        // Such as another account's copy in /Applications, which that account runs (#135): started here all the same,
        // so that it ejects this user's disk image. Taken for the copy that runs, it was handed the files, and
        // NSWorkspace, which cannot give them to the other account's instance, started one here without the eject
        // option.
        let theirs = try answering(.open, found: notMine, otherAccounts: [other], file: a)
        XCTAssertEqual(theirs.calls, [find, "ask", "runs here? \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(theirs.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: [eject])])

        // Reinstall: at the target, as an older build would be replaced...
        let reinstalled = try answering(.reinstall, found: atTarget, outcomes: [.installed], file: a)
        XCTAssertEqual(reinstalled.calls, [find, "ask", install, "open a.jpg", "quit"])
        XCTAssertEqual(reinstalled.opened, [Opened(urls: [a], app: target, newInstance: true, arguments: [eject])])
        // ...the copy of this build that runs there quit first (Install would hand it the files instead)...
        let quitFirst = try answering(.reinstall, found: atTarget, outcomes: [.running(target, build: 26), .installed], file: a)
        XCTAssertEqual(quitFirst.calls, [find, "ask", install, "another account? \(target.path)", "quit \(target.path)",
                                         install, "open a.jpg", "quit"])
        // ...and in the other folder where that copy is: installing at the target would make two.
        let elsewhere = try answering(.reinstall, found: inOther, outcomes: [.installed], file: a)
        XCTAssertEqual(elsewhere.calls, [find, "ask", "install Peekaboo.app \(releaseVersion(26)) at \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(elsewhere.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: [eject])])
    }

    func testANewerBuildOpensOrPeekabooQuits() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let find = "find \(releaseVersion(26)) at \(target.path)"
        let keptNewer = ["--eject-disk-images=\(getpid())", "--kept-newer"]
        let newer = AppInstall.Found.kept(.init(app: target, build: 27, version: releaseVersion(27).name))
        // Open It: the newer copy gets the files, told that nothing was installed; one that runs gets them as they are.
        let opened = try answering(.open, found: newer, file: a)
        XCTAssertEqual(opened.calls, [find, "ask", "runs here? \(target.path)", "open a.jpg", "quit"])
        XCTAssertEqual(opened.opened, [Opened(urls: [a], app: target, newInstance: true, arguments: keptNewer)])
        // The newest in the other folder: that one is asked about and gets them, whichever copy runs.
        let inOther = AppInstall.Found.kept(.init(app: other, build: 28, version: nil))
        let running = try answering(.open, found: inOther, running: [other], file: a)
        XCTAssertEqual(running.calls, [find, "ask", "runs here? \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(running.opened, [Opened(urls: [a], app: other, newInstance: false, arguments: [])])
        let started = try answering(.open, found: inOther, running: [target], file: a)
        XCTAssertEqual(started.calls, [find, "ask", "runs here? \(other.path)", "open a.jpg", "quit"])
        XCTAssertEqual(started.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: keptNewer)])
        // One that another account runs is started here too (#135).
        let theirs = try answering(.open, found: inOther, otherAccounts: [other], file: a)
        XCTAssertEqual(theirs.opened, [Opened(urls: [a], app: other, newInstance: true, arguments: keptNewer)])
        // Quit.
        let quit = try answering(.quit, found: newer, file: a)
        XCTAssertEqual(quit.calls, [find, "ask", "quit"])
        XCTAssertEqual(quit.opened, [])
    }

    func testNothingHappensUntilTheQuestionIsAnswered() throws {
        let a = writeImage(folder.appendingPathComponent("a.jpg"), width: 64, height: 48, gray: 0.3)
        let b = writeImage(folder.appendingPathComponent("b.jpg"), width: 64, height: 48, gray: 0.6)
        let calls = Calls()
        var opened: [Opened] = []
        let delegate = try launchInstalling([.installed], answer: nil, first: a, calls: calls, opened: { opened.append($0) })
        launch(delegate)
        XCTAssertTrue(spin(5) { self.unanswered != nil }, "\(calls.all)")
        // The user takes a while; Finder hands this copy another photo meanwhile.
        delegate.application(NSApp, open: [b])
        spin(0.2)
        XCTAssertEqual(calls.all, ["find \(releaseVersion(26)) at \(target.path)", "ask"], "nothing before the answer")
        XCTAssertNil(property(delegate, "viewer") as ViewerWindowController?)
        unanswered?(.install)
        waitUntilQuit(calls)
        XCTAssertEqual(opened, [Opened(urls: [a, b], app: target, newInstance: true, arguments: ["--eject-disk-images=\(getpid())"])])
    }

    // MARK: Ejecting the disk images

    func testAHeadlessLaunchNeverEjects() throws {
        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try installer.run()
        installer.waitUntilExit()
        CommandLine.arguments = [savedArguments.first ?? "Peekaboo", "\(AppInstall.ejectFlag)=\(installer.processIdentifier)"]
        let calls = Calls()
        let delegate = AppDelegate()
        delegate.presentation = .headless
        delegate.diskImageEjector = DiskImageEjector(hooks: .init(waitForExit: { _ in calls.record("wait"); return true },
                                                                   diskImages: { _ in calls.record("list"); return [] },
                                                                   quitCopies: { _ in calls.record("quit") },
                                                                   eject: { _ in calls.record("eject") }))
        self.delegate = delegate
        launch(delegate)
        spin(1.5)  // past the second after launch when the installed copy ejects
        XCTAssertEqual(calls.all, [])
    }

    func testTheEjectorWaitsForTheInstallerQuitsOldCopiesThenEjectsEveryImage() throws {
        let images = ["Peekaboo 20261126-85dff6", "Peekaboo 20261126-69a847", "Peekaboo"].map {
            URL(fileURLWithPath: "/Volumes/\($0)", isDirectory: true)
        }
        let shown = [URL(fileURLWithPath: "/home/someone/a.jpg")]
        var calls: [String] = []
        let lock = NSLock()
        func record(_ call: String) {
            XCTAssertFalse(Thread.isMainThread, call)
            lock.withLock { calls.append(call) }
        }
        // What `unmountAndEjectDevice` throws for an image an app still has a file of open (fBsyErr).
        let busy = NSError(domain: NSOSStatusErrorDomain, code: -47)
        var busyOnce = true
        let ejector = DiskImageEjector(hooks: .init(waitForExit: { record("wait \($0)"); return true },
                                                    diskImages: { keeping in
            record("list keeping \(keeping.map(\.lastPathComponent))")
            return images
        }, quitCopies: { record("quit copies on \($0.count) images") }, eject: { url in
            record("eject \(url.lastPathComponent)")
            if url.lastPathComponent == "Peekaboo 20261126-69a847" { throw busy }  // in use for good
            if url.lastPathComponent == "Peekaboo", busyOnce {  // in use for a moment
                busyOnce = false
                throw busy
            }
        }), retryDelay: 0)
        var result: [DiskImageEjector.Failure]?
        var askedOnMain = false
        ejector.run(after: 4242, keeping: {
            askedOnMain = Thread.isMainThread
            return shown
        }) { failures in
            XCTAssertTrue(Thread.isMainThread)
            result = failures
        }
        XCTAssertTrue(spin(5) { result != nil })
        XCTAssertTrue(askedOnMain, "the files shown are read on the main thread")
        // The images in use are tried once more.
        XCTAssertEqual(lock.withLock { calls }, ["wait 4242", "list keeping [\"a.jpg\"]", "quit copies on 3 images",
                                                 "eject Peekaboo 20261126-85dff6", "eject Peekaboo 20261126-69a847", "eject Peekaboo",
                                                 "eject Peekaboo 20261126-69a847", "eject Peekaboo"])
        XCTAssertEqual(result, [DiskImageEjector.Failure(image: images[1], busy: true)])
        XCTAssertEqual(DiskImageEjector.toast("Peekaboo 26 is installed in Applications", failures: result ?? []),
                       "Peekaboo 26 is installed in Applications\n"
                       + "“Peekaboo 20261126-69a847” is in use: quit the app that uses it, then eject it in Finder")

        // No image mounted: nothing to quit, nothing to eject.
        result = nil
        calls = []
        DiskImageEjector(hooks: .init(waitForExit: { _ in false }, diskImages: { _ in [] },
                                      quitCopies: { _ in record("quit") }, eject: { _ in XCTFail("ejected") }))
            .run(after: 4242, keeping: { [] }) { result = $0 }
        XCTAssertTrue(spin(5) { result != nil })
        XCTAssertEqual(result, [])
        XCTAssertEqual(lock.withLock { calls }, [])
        XCTAssertEqual(DiskImageEjector.toast("Peekaboo 26 is installed in Applications", failures: []),
                       "Peekaboo 26 is installed in Applications")

        // An image that failed for another reason is not tried again, nor said to be in use.
        result = nil
        var attempts = 0
        DiskImageEjector(hooks: .init(waitForExit: { _ in true }, diskImages: { _ in images }, quitCopies: { _ in }, eject: { _ in
            attempts += 1
            throw CocoaError(.fileWriteNoPermission)
        })).run(after: 1, keeping: { [] }) { result = $0 }
        XCTAssertTrue(spin(5) { result != nil })
        XCTAssertEqual(attempts, 3, "an image that is not in use is not tried again")
        XCTAssertEqual(DiskImageEjector.toast("Installed", failures: result ?? []),
                       "Installed\nCould not eject “Peekaboo 20261126-85dff6”, “Peekaboo 20261126-69a847”, “Peekaboo”: eject them in Finder")
        let both = images.prefix(2).map { DiskImageEjector.Failure(image: $0, busy: true) }
        XCTAssertEqual(DiskImageEjector.toast("Installed", failures: both),
                       "Installed\n“Peekaboo 20261126-85dff6”, “Peekaboo 20261126-69a847” are in use: "
                       + "quit the apps that use them, then eject them in Finder")
        XCTAssertTrue(DiskImageEjector.isBusy(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))))
        XCTAssertFalse(DiskImageEjector.isBusy(NSError(domain: NSOSStatusErrorDomain, code: -36)))
    }

    func testTheEjectorLeavesTheImagesAnotherUserMounted() throws {
        // Two accounts logged in at once (#90): the copy installed in one ejected the image the other had opened, tried
        // to unmount the one the other's Peekaboo ran from, and its toast would have named both. The images here are the
        // ones `AppInstall.diskImages` finds, for this process's user, among volumes faked as folders of the test's.
        let volumes = root.appendingPathComponent("Volumes", isDirectory: true)
        let other: uid_t = getuid() == 501 ? 502 : 501
        func image(_ name: String, owner: uid_t) throws -> AppInstall.Volume {
            let url = volumes.appendingPathComponent(name, isDirectory: true)
            _ = try fakePeekabooApp(in: url, version: releaseVersion(26))
            return AppInstall.Volume(url: url, isReadOnly: true, isLocal: true, owner: owner)
        }
        let theirs = [try image("Peekaboo 20261126-6c7b06", owner: other), try image("Peekaboo 20261126-85dff6", owner: other)]
        let mine = try image("Peekaboo 20261126-517cb0", owner: getuid())
        let lock = NSLock()
        var quit: [[String]] = [], ejected: [String] = []
        /// Run an ejector over `mounted`, every eject failing as an image in use (so that each one tried is named in the
        /// toast); the images that stay.
        func eject(_ mounted: [AppInstall.Volume]) -> [DiskImageEjector.Failure]? {
            var result: [DiskImageEjector.Failure]?
            DiskImageEjector(hooks: .init(waitForExit: { _ in true }, diskImages: { keeping in
                AppInstall.diskImages(in: mounted, under: volumes.path + "/", keeping: keeping, isDiskImage: { _ in true })
            }, quitCopies: { images in lock.withLock { quit.append(images.map(\.lastPathComponent)) } }, eject: { url in
                lock.withLock { ejected.append(url.lastPathComponent) }
                throw NSError(domain: NSOSStatusErrorDomain, code: -47)
            }), retryDelay: 0).run(after: 4242, keeping: { [] }) { result = $0 }
            XCTAssertTrue(spin(5) { result != nil })
            return result
        }

        let failures = try XCTUnwrap(eject([theirs[0], mine, theirs[1]]))
        XCTAssertEqual(lock.withLock { quit }, [[mine.url.lastPathComponent]], "only the copies that run from this user's image")
        XCTAssertEqual(lock.withLock { ejected }, [mine.url.lastPathComponent, mine.url.lastPathComponent], "in use: tried twice")
        let toast = DiskImageEjector.toast("Installed", failures: failures)
        XCTAssertEqual(toast, "Installed\n“Peekaboo 20261126-517cb0” is in use: quit the app that uses it, then eject it in Finder")
        for volume in theirs { XCTAssertFalse(toast.contains(volume.url.lastPathComponent), volume.url.lastPathComponent) }

        // Only the other user's images mounted: nothing is quit or ejected, and the toast names none.
        lock.withLock { (quit, ejected) = ([], []) }
        XCTAssertEqual(eject(theirs), [])
        XCTAssertEqual(lock.withLock { quit }, [])
        XCTAssertEqual(lock.withLock { ejected }, [])
    }

    func testTheInstalledCopySaysWhatItIsAndWhere() {
        let home = URL(fileURLWithPath: "/home/someone", isDirectory: true)
        let system = URL(fileURLWithPath: "/Applications/Peekaboo.app", isDirectory: true)
        let user = URL(fileURLWithPath: "/home/someone/Applications/Peekaboo.app", isDirectory: true)
        XCTAssertEqual(DiskImageEjector.installedText(version: "20261126-85dff6", app: system, keptNewer: false, home: home),
                       "Peekaboo 20261126-85dff6 is installed in Applications")
        XCTAssertEqual(DiskImageEjector.installedText(version: "20261126-85dff6", app: user, keptNewer: false, home: home),
                       "Peekaboo 20261126-85dff6 is installed in Applications in your home folder")
        // The disk image's copy was older: nothing was installed.
        XCTAssertEqual(DiskImageEjector.installedText(version: "20261127-aaaaaa", app: system, keptNewer: true, home: home),
                       "A newer Peekaboo (20261127-aaaaaa) is already in Applications")
        XCTAssertEqual(DiskImageEjector.installedText(version: nil, app: system, keptNewer: false, home: home),
                       "Peekaboo is installed in Applications")
    }
}
