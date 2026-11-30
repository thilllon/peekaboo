import Security
import XCTest
@testable import PeekabooCore

/// Release `n` of the updater tests: `202611nn-0000nn` with build number `n` (24 < 25 < 26 < 27).
func releaseVersion(_ n: Int) -> AppVersion { AppVersion(name: String(format: "202611%02d-0000%02d", n, n), build: n)! }

/// A minimal app bundle: Info.plist, an executable (a copy of `/usr/bin/true`, which no test may run: issue #87) and a
/// resource, ad-hoc signed with `identifier`; `shortVersion` replaces the version's name (an old `0.1.0`),
/// `minimumSystemVersion` is its `LSMinimumSystemVersion` (none by default).
@discardableResult
func makeApp(_ url: URL, version: AppVersion, identifier: String = "com.thilllon.Peekaboo", shortVersion: String? = nil,
             minimumSystemVersion: String? = nil, sign: Bool = true) throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try fm.createDirectory(at: url.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
    var info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": shortVersion ?? version.name,
                               "CFBundleVersion": String(version.build), "CFBundleExecutable": "Peekaboo",
                               "CFBundlePackageType": "APPL"]
    if let minimumSystemVersion { info["LSMinimumSystemVersion"] = minimumSystemVersion }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: url.appendingPathComponent("Contents/Info.plist"))
    try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: url.appendingPathComponent("Contents/MacOS/Peekaboo"))
    try Data("resource of \(version)".utf8).write(to: url.appendingPathComponent("Contents/Resources/data.txt"))
    if sign {
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", "--identifier", identifier, url.path]
        codesign.standardOutput = FileHandle.nullDevice
        codesign.standardError = FileHandle.nullDevice
        do { try codesign.run() } catch { throw XCTSkip("codesign is not available") }
        codesign.waitUntilExit()
        guard codesign.terminationStatus == 0 else { throw XCTSkip("codesign failed (\(codesign.terminationStatus))") }
    }
    return url
}

/// Run hdiutil for at most 60 s; true when it succeeded.
func hdiutil(_ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return false }
    let deadline = Date().addingTimeInterval(60)
    while process.isRunning, Date() < deadline { usleep(20_000) }
    guard !process.isRunning else {
        process.terminate()
        return false
    }
    return process.terminationStatus == 0
}

/// Versions, `latest.json`, the check schedule, signature requirements and the bundle swap of the updater.
final class UpdateTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Versions

    func testVersionsAreNamedByDayAndHashAndOrderedByBuild() throws {
        let a = try XCTUnwrap(AppVersion(name: "20261125-ab2342", build: 35))
        XCTAssertEqual(a.name, "20261125-ab2342")
        XCTAssertEqual(a.description, "20261125-ab2342")
        XCTAssertEqual(a.build, 35)
        XCTAssertEqual(a.token, "20261125-ab2342+35")
        XCTAssertEqual(AppVersion(a.token), a)
        // The build number orders releases, whatever the day or the hash says.
        let b = try XCTUnwrap(AppVersion(name: "20261125-000001", build: 36))
        XCTAssertLessThan(a, b)
        XCTAssertGreaterThan(try XCTUnwrap(AppVersion(name: "20261124-ffffff", build: 37)), b)
        XCTAssertNotEqual(a, AppVersion(name: "20261125-ab2342", build: 36))
        XCTAssertNotEqual(a, AppVersion(name: "20261125-ab2343", build: 35))
        XCTAssertEqual(Set([a, try XCTUnwrap(AppVersion("20261125-ab2342+35"))]).count, 1)
        // From a bundle's CFBundleShortVersionString and CFBundleVersion.
        XCTAssertEqual(AppVersion(shortVersion: "20261125-ab2342", bundleVersion: "35"), a)
        XCTAssertNil(AppVersion(shortVersion: "20261125-ab2342", bundleVersion: "35.1"))
        XCTAssertNil(AppVersion(shortVersion: "20261125-ab2342", bundleVersion: nil))
        XCTAssertNil(AppVersion(shortVersion: 20261125, bundleVersion: "35"))
        XCTAssertNil(AppVersion(shortVersion: "0.1.0", bundleVersion: "26"), "0.1.0 predates the updater")
    }

    func testMalformedVersionsAreRejected() {
        for name in ["", "20261125", "20261125.1", "0.1.0", "v20261125-ab2342", "20261125-AB2342", "20261125-ab234",
                     "20261125-ab23420", "20261125_ab2342", "2026112-5ab2342", "20261340-ab2342", "20260230-ab2342",
                     "20230229-ab2342", "19991231-ab2342", "20261125-ab234g", " 20261125-ab2342", "\u{FF12}0261125-ab2342"] {
            XCTAssertNil(AppVersion(name: name, build: 35), name)
        }
        XCTAssertNotNil(AppVersion(name: "20240229-ab2342", build: 35))  // leap day
        XCTAssertNil(AppVersion(name: "20261125-ab2342", build: 0))
        XCTAssertNil(AppVersion(name: "20261125-ab2342", build: -1))
        for token in ["20261125-ab2342", "20261125-ab2342+", "20261125-ab2342+0", "20261125-ab2342+-3",
                      "20261125-ab2342+3+4", "20261125-ab2342+x", "+35", "20261125-ab2342+1234567890",
                      "20261125-ab2342 +35", "20261125"] {
            XCTAssertNil(AppVersion(token), token)
        }
    }

    // MARK: Manifest

    private func manifest(_ fields: [String: Any]) -> Data {
        var json: [String: Any] = [
            "version": "20261126-000026", "build": 26, "minimumSystemVersion": "14.0",
            "url": "https://github.com/thilllon/peekaboo/releases/download/v20261126-000026/Peekaboo-20261126-000026.zip",
            "sha256": String(repeating: "aB", count: 32), "size": 2_412_345,
            "dmg": "https://github.com/thilllon/peekaboo/releases/download/v20261126-000026/Peekaboo-20261126-000026.dmg",
            "notes": "https://github.com/thilllon/peekaboo/releases/tag/v20261126-000026", "published": "2026-11-26T09:30:00Z",
        ]
        for (key, value) in fields { json[key] = value is NSNull ? nil : value }
        return try! JSONSerialization.data(withJSONObject: json)
    }

    func testManifestParses() throws {
        let m = try UpdateManifest(data: manifest([:]))
        XCTAssertEqual(m.version, releaseVersion(26))
        XCTAssertEqual(m.sha256, String(repeating: "ab", count: 32))
        XCTAssertEqual(m.size, 2_412_345)
        XCTAssertEqual(m.url.lastPathComponent, "Peekaboo-20261126-000026.zip")
        XCTAssertEqual(m.downloadPage.absoluteString, "https://github.com/thilllon/peekaboo/releases/tag/v20261126-000026")
        XCTAssertEqual(m.published, "2026-11-26T09:30:00Z")
        let bare = try UpdateManifest(data: manifest(["dmg": NSNull(), "notes": NSNull(), "published": NSNull()]))
        XCTAssertEqual(bare.downloadPage, bare.url)
        XCTAssertNil(bare.dmg)
        // Unknown fields from a newer release task are ignored.
        XCTAssertNoThrow(try UpdateManifest(data: manifest(["channel": "beta"])))
    }

    func testManifestRejectsBadFields() {
        let bad: [[String: Any]] = [
            ["version": "next"], ["version": NSNull()], ["version": "20261126"], ["version": "20261126.1"],
            ["build": 0], ["build": -26], ["build": "26"], ["build": NSNull()], ["sha256": "abc"], ["sha256": String(repeating: "g", count: 64)],
            ["size": 0], ["size": UpdateManifest.maximumSize + 1], ["size": "12"], ["url": "http://example.com/a.zip"],
            ["url": "file:///tmp/a.zip"], ["url": NSNull()], ["notes": "javascript:alert(1)"], ["minimumSystemVersion": "tahoe"],
            ["minimumSystemVersion": "26.0.0.1"],
        ]
        for fields in bad {
            XCTAssertThrowsError(try UpdateManifest(data: manifest(fields)), "\(fields)") { error in
                guard case UpdateError.invalidManifest = error else { return XCTFail("\(fields): \(error)") }
            }
        }
        XCTAssertThrowsError(try UpdateManifest(data: Data("<html>404</html>".utf8)))
        // A local test server (PEEKABOO_UPDATE_URL) may serve over http or from files.
        XCTAssertNoThrow(try UpdateManifest(data: manifest(["url": "http://127.0.0.1:8000/a.zip"]), allowInsecureURLs: true))
        XCTAssertNoThrow(try UpdateManifest(data: manifest(["url": "file:///tmp/a.zip"]), allowInsecureURLs: true))
    }

    func testMinimumSystemVersion() throws {
        func runs(_ minimum: String, _ major: Int, _ minor: Int, _ patch: Int = 0) throws -> Bool {
            try UpdateManifest(data: manifest(["minimumSystemVersion": minimum]))
                .runs(on: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
        }
        XCTAssertTrue(try runs("26.0", 26, 6, 2))
        XCTAssertTrue(try runs("26", 26, 0))
        XCTAssertTrue(try runs("14.0", 26, 0))
        XCTAssertFalse(try runs("26.1", 26, 0, 9))
        XCTAssertFalse(try runs("27.0", 26, 6))
        XCTAssertTrue(try runs("26.0.1", 26, 0, 1))
        // The same comparison for a bundle's LSMinimumSystemVersion, which nothing validated before.
        let tahoe = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        XCTAssertTrue(UpdateManifest.runs("14.0", on: tahoe))
        XCTAssertFalse(UpdateManifest.runs("26.2", on: tahoe))
        XCTAssertFalse(UpdateManifest.runs("tahoe", on: tahoe), "not a version: never installed")
    }

    // MARK: Schedule

    func testChecksAreThrottledButManualOnesAreNot() {
        let policy = UpdatePolicy()
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        XCTAssertGreaterThanOrEqual(policy.firstCheckDelay, 10)
        XCTAssertEqual(policy.interval, 6 * 3600)
        for trigger in [UpdateTrigger.launch, .timer, .connectivity] {
            XCTAssertTrue(policy.shouldCheck(trigger, automatic: true, lastCheck: nil, now: now), "\(trigger)")
            XCTAssertFalse(policy.shouldCheck(trigger, automatic: true, lastCheck: now - 59 * 60, now: now), "\(trigger)")
            XCTAssertTrue(policy.shouldCheck(trigger, automatic: true, lastCheck: now - 3600, now: now), "\(trigger)")
            // The clock went backwards: the "last check" is in the future.
            XCTAssertTrue(policy.shouldCheck(trigger, automatic: true, lastCheck: now + 600, now: now), "\(trigger)")
            XCTAssertFalse(policy.shouldCheck(trigger, automatic: false, lastCheck: nil, now: now), "\(trigger)")
        }
        XCTAssertTrue(policy.shouldCheck(.manual, automatic: false, lastCheck: now - 1, now: now))
        XCTAssertTrue(policy.shouldCheck(.manual, automatic: true, lastCheck: now, now: now))
    }

    func testConnectivityEdgeFiresWhenTheNetworkComesBack() {
        var edge = ConnectivityEdge()
        XCTAssertFalse(edge.update(online: true), "the first report is the baseline")
        XCTAssertFalse(edge.update(online: true))
        XCTAssertFalse(edge.update(online: false))
        XCTAssertTrue(edge.update(online: true))
        XCTAssertFalse(edge.update(online: true))
        var offlineAtStart = ConnectivityEdge()
        XCTAssertFalse(offlineAtStart.update(online: false))
        XCTAssertTrue(offlineAtStart.update(online: true))
    }

    // MARK: Signatures

    func testRequirementStrings() throws {
        XCTAssertEqual(CodeSignature.updateRequirement(teamIdentifier: nil), "identifier \"com.thilllon.Peekaboo\"")
        let developerID = try XCTUnwrap(CodeSignature.updateRequirement(teamIdentifier: "ABCDE12345"))
        XCTAssertEqual(developerID, "anchor apple generic and identifier \"com.thilllon.Peekaboo\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"ABCDE12345\"")
        for text in [developerID, CodeSignature.updateRequirement(teamIdentifier: nil)!] {
            var requirement: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess, text)
        }
        for team in ["", "abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE1234\"", "ABCDE 1234", "ÄBCDE12345"] {
            XCTAssertNil(CodeSignature.updateRequirement(teamIdentifier: team), team)
        }
    }

    private func version(of app: URL) throws -> AppVersion? {
        try UpdateInstaller.bundleInfo(app).version
    }

    private let adHoc = CodeSignature.updateRequirement(teamIdentifier: nil)!

    func testSignatureCheckAcceptsTheAppAndRejectsTampering() throws {
        let app = try makeApp(directory.appendingPathComponent("Peekaboo.app"), version: releaseVersion(26))
        XCTAssertNil(CodeSignature.teamIdentifier(of: app), "ad-hoc signatures carry no team")
        XCTAssertNoThrow(try UpdateInstaller.verify(app, version: releaseVersion(26), requirement: adHoc))
        // Wrong version, wrong identifier, Developer ID required, an edited resource, no signature.
        XCTAssertThrowsError(try UpdateInstaller.verify(app, version: releaseVersion(27), requirement: adHoc))
        XCTAssertThrowsError(try UpdateInstaller.verify(
            app, version: releaseVersion(26), requirement: CodeSignature.updateRequirement(teamIdentifier: "ABCDE12345")!))
        let other = try makeApp(directory.appendingPathComponent("Other.app"), version: releaseVersion(26), identifier: "com.example.Other")
        XCTAssertThrowsError(try UpdateInstaller.verify(other, version: releaseVersion(26), requirement: adHoc))
        try Data("tampered".utf8).write(to: app.appendingPathComponent("Contents/Resources/data.txt"))
        XCTAssertThrowsError(try UpdateInstaller.verify(app, version: releaseVersion(26), requirement: adHoc)) { error in
            guard case UpdateError.verification = error else { return XCTFail("\(error)") }
        }
        let unsigned = try makeApp(directory.appendingPathComponent("Unsigned.app"), version: releaseVersion(26), sign: false)
        XCTAssertThrowsError(try UpdateInstaller.verify(unsigned, version: releaseVersion(26), requirement: adHoc))
    }

    func testVerificationRefusesALinkAndAnAppForANewerMacOS() throws {
        // The signature check would follow a link to the bundle it points to, which anyone may change later.
        let app = try makeApp(directory.appendingPathComponent("Shared/Peekaboo.app"), version: releaseVersion(26))
        let link = directory.appendingPathComponent("Volume/Peekaboo.app")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        XCTAssertNoThrow(try CodeSignature.check(link, requirement: adHoc), "what the link points to is signed")
        XCTAssertThrowsError(try UpdateInstaller.verify(link, version: releaseVersion(26), requirement: adHoc)) { error in
            XCTAssertEqual(error as? UpdateError, .verification("Peekaboo.app is a symbolic link"))
        }

        // LSMinimumSystemVersion: an app that would not start here is refused, one for this macOS or older is not.
        let later = try makeApp(directory.appendingPathComponent("Later/Peekaboo.app"), version: releaseVersion(26),
                                minimumSystemVersion: "99.0")
        XCTAssertThrowsError(try UpdateInstaller.verify(later, version: releaseVersion(26), requirement: adHoc)) { error in
            XCTAssertEqual(error as? UpdateError, .verification("it needs macOS 99.0"))
        }
        let older = try makeApp(directory.appendingPathComponent("Older/Peekaboo.app"), version: releaseVersion(26),
                                minimumSystemVersion: "14.0")
        XCTAssertNoThrow(try UpdateInstaller.verify(older, version: releaseVersion(26), requirement: adHoc))
        XCTAssertEqual(AppInstall.peekabooRelease(later)?.minimumSystemVersion, "99.0")
        XCTAssertEqual(AppInstall.peekabooRelease(later)?.version, releaseVersion(26))
        XCTAssertNil(AppInstall.peekabooRelease(app)?.minimumSystemVersion)

        // The helper installs neither over the app: a link would take the app's place, pointing elsewhere.
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        for staged in [link, later] {
            XCTAssertThrowsError(try UpdateInstaller.install(staged, over: target, version: releaseVersion(26), requirement: adHoc))
            XCTAssertFalse(AppInstall.isSymbolicLink(target))
            XCTAssertEqual(try version(of: target), releaseVersion(25))
        }
        XCTAssertTrue(AppInstall.isSymbolicLink(link))
        XCTAssertFalse(AppInstall.isSymbolicLink(app))
        XCTAssertFalse(AppInstall.isSymbolicLink(directory.appendingPathComponent("missing")))
    }

    // MARK: Install

    func testInstallSwapsTheBundleAndDropsTheOldOne() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        try UpdateInstaller.install(staged, over: target, version: releaseVersion(26), requirement: adHoc)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/Resources/data.txt"), encoding: .utf8),
                       "resource of \(releaseVersion(26))")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "the old bundle (the backup) is deleted")
        XCTAssertNoThrow(try CodeSignature.check(target, requirement: adHoc))
    }

    func testInstallLeavesTheAppAloneWhenTheUpdateFailsItsChecks() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        // Not the expected version (a replayed or mixed-up download).
        XCTAssertThrowsError(try UpdateInstaller.install(staged, over: target, version: releaseVersion(27), requirement: adHoc))
        XCTAssertEqual(try version(of: target), releaseVersion(25))
        XCTAssertEqual(try version(of: staged), releaseVersion(26))
        // Edited after it was verified (the staging folder belongs to the user).
        try Data("tampered".utf8).write(to: staged.appendingPathComponent("Contents/Resources/data.txt"))
        XCTAssertThrowsError(try UpdateInstaller.install(staged, over: target, version: releaseVersion(26), requirement: adHoc))
        XCTAssertEqual(try version(of: target), releaseVersion(25))
        XCTAssertNoThrow(try CodeSignature.check(target, requirement: adHoc))
        // Gone (a cleaned cache).
        try FileManager.default.removeItem(at: staged)
        XCTAssertThrowsError(try UpdateInstaller.install(staged, over: target, version: releaseVersion(26), requirement: adHoc))
        XCTAssertEqual(try version(of: target), releaseVersion(25))
    }

    func testInstallReplacesADeletedApp() throws {
        let target = directory.appendingPathComponent("Applications/Peekaboo.app")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        try UpdateInstaller.install(staged, over: target, version: releaseVersion(26), requirement: adHoc)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
    }

    func testHelperWaitsForTheAppThenInstalls() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        // A process that has exited stands in for the app that quit.
        let quit = Process()
        quit.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try quit.run()
        quit.waitUntilExit()
        let job = UpdateInstaller.Job(pid: quit.processIdentifier, staged: staged, target: target, version: releaseVersion(26))
        let cache = directory.appendingPathComponent("cache")
        XCTAssertEqual(UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache), 0)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path), "the version folder is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Updates").path))
        XCTAssertNil(UpdateInstaller.Failure.read(in: cache), "nothing failed")
        // A running process is waited for, and nothing is installed while it runs.
        XCTAssertFalse(UpdateInstaller.waitForExit(getpid(), timeout: 0.05))
        XCTAssertTrue(UpdateInstaller.waitForExit(quit.processIdentifier, timeout: 0.05))
        XCTAssertEqual(UpdateInstaller.runHelper(["--install-update", "nope"]), 64)
    }

    func testHelperRemembersAFailedInstall() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        try Data("tampered".utf8).write(to: staged.appendingPathComponent("Contents/Resources/data.txt"))
        let job = UpdateInstaller.Job(pid: try exitedProcess(), staged: staged, target: target, version: releaseVersion(26))
        let cache = directory.appendingPathComponent("cache")
        XCTAssertEqual(UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache), 1)
        XCTAssertEqual(try version(of: target), releaseVersion(25), "the app is left alone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path), "the download is removed")
        let failure = try XCTUnwrap(UpdateInstaller.Failure.read(in: cache), "the next run must learn of it")
        XCTAssertEqual(failure.version, releaseVersion(26).token)
        XCTAssertEqual(failure.target, target.path)
        XCTAssertTrue(failure.reason.hasPrefix("the download failed verification: "), failure.reason)
        XCTAssertFalse(failure.reported)
    }

    /// Another process runs the target, another account's Peekaboo say (#135): the bundle it started from would be
    /// gone, and every read by path in it would get the other build's files. The helper installs nothing, says why
    /// without holding that version back, keeps the staged copy for the next attempt and relaunches the build that ran.
    /// It looks before the signature check and once more right before the swap, for a copy started during the check.
    func testHelperInstallsNothingUnderACopyAnotherProcessRuns() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"),
                                 version: releaseVersion(26))
        let photo = directory.appendingPathComponent("a.jpg")
        try Data("jpeg".utf8).write(to: photo)
        let cache = directory.appendingPathComponent("cache")
        let reason = "Peekaboo.app in Applications is open in another account"
        // Each look's timeout, and the build at the target as it looks.
        var timeouts: [TimeInterval] = [], builds: [Int?] = [], relaunches: [[String]] = []
        /// Run `job` while `inUse[n]` is the answer to the n-th look (nil: nothing runs the target, as after the last).
        func run(_ job: UpdateInstaller.Job, inUse answers: [String?]) -> Int32 {
            (timeouts, builds, relaunches) = ([], [], [])
            return UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache, relaunch: {
                relaunches.append($0)
                return true
            }, inUse: { app, timeout in
                XCTAssertEqual(app.path, target.path)
                timeouts.append(timeout)
                builds.append((try? version(of: app))?.map(\.build))
                return timeouts.count <= answers.count ? answers[timeouts.count - 1] : nil
            })
        }
        func assertNothingInstalled(_ message: String, line: UInt = #line) {
            XCTAssertEqual(try version(of: target), releaseVersion(25), "nothing is swapped under it: \(message)", line: line)
            XCTAssertNoThrow(try UpdateInstaller.verify(staged, version: releaseVersion(26), requirement: adHoc),
                             "the staged copy stays: \(message)", line: line)
            XCTAssertEqual(UpdateInstaller.Failure.read(in: cache),
                           UpdateInstaller.Failure(version: releaseVersion(26), target: target, reason: reason, inUse: true),
                           message, line: line)
            XCTAssertEqual(relaunches, [["-a", target.path, photo.path]], "the build that ran, which has nothing to eject",
                           line: line)
        }
        let job = UpdateInstaller.Job(pid: try exitedProcess(), staged: staged, target: target, version: releaseVersion(26),
                                      relaunch: true, reopen: photo, ejectDiskImages: true)
        XCTAssertEqual(run(job, inUse: [reason]), 1)
        XCTAssertEqual(timeouts, [10], "this account's processes get 10 s to exit; nothing else is tried")
        assertNothingInstalled("in use at the first look")

        // A copy started during the signature check (14–53 ms for a release) keeps its bundle too.
        UpdateInstaller.Failure.remove(in: cache)
        XCTAssertEqual(run(job, inUse: [nil, reason]), 1)
        XCTAssertEqual(timeouts, [10, 0], "the second look waits for nothing")
        assertNothingInstalled("in use at the second look")

        // That look comes after the checks: a copy that fails them is not looked at again.
        let tampered = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(27).token)/Peekaboo.app"),
                                   version: releaseVersion(27))
        try Data("tampered".utf8).write(to: tampered.appendingPathComponent("Contents/Resources/data.txt"))
        let failing = UpdateInstaller.Job(pid: try exitedProcess(), staged: tampered, target: target, version: releaseVersion(27))
        XCTAssertEqual(run(failing, inUse: []), 1)
        XCTAssertEqual(timeouts, [10])
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache)?.inUse, nil, "a failed check, not the app in use")

        // Once nothing runs it, the same job installs, right after the second look.
        XCTAssertEqual(run(job, inUse: []), 0)
        XCTAssertEqual(timeouts, [10, 0])
        XCTAssertEqual(builds, [25, 25], "both looks come before the swap")
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertEqual(relaunches, [["-a", target.path, photo.path, "--args", "--eject-disk-images=\(getpid())"]])
    }

    /// An install on quit that finds the target in use again, as while another account keeps its Peekaboo open for
    /// days, is told once per version: the record the next run told about stays told. A restart the user asked for,
    /// another reason or another version is told again.
    func testAnInstallThatFindsTheAppInUseAgainIsToldOncePerVersion() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(26).token)/Peekaboo.app"),
                                 version: releaseVersion(26))
        let cache = directory.appendingPathComponent("cache")
        let otherAccount = "Peekaboo.app in Applications is open in another account"
        /// The record after a helper for `version` found the target in use for `reason`.
        func run(_ version: AppVersion = releaseVersion(26), relaunch: Bool = false,
                 reason: String = otherAccount) throws -> UpdateInstaller.Failure? {
            let job = UpdateInstaller.Job(pid: try exitedProcess(), staged: staged, target: target, version: version,
                                          relaunch: relaunch)
            XCTAssertEqual(UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache, relaunch: { _ in true },
                                                     inUse: { _, _ in reason }), 1)
            return UpdateInstaller.Failure.read(in: cache)
        }
        /// The next run tells the user (`Updater`), once.
        func tell() throws {
            var failure = try XCTUnwrap(UpdateInstaller.Failure.read(in: cache))
            failure.reported = true
            failure.write(in: cache)
        }
        XCTAssertEqual(try run()?.reported, false, "the first time")
        try tell()
        XCTAssertEqual(try run()?.reported, true, "the next quit: told already")
        XCTAssertEqual(try run()?.reported, true)
        XCTAssertEqual(try run(relaunch: true)?.reported, false, "Restart to Update says why every time")
        try tell()
        XCTAssertEqual(try run(reason: "Peekaboo.app in Applications is still running")?.reported, false, "another reason")
        try tell()
        XCTAssertEqual(try run(releaseVersion(27))?.reported, false, "another version")
        // The record of a failure that found nothing in use is another one: told again.
        UpdateInstaller.Failure(version: releaseVersion(26), target: target, reason: otherAccount).write(in: cache)
        try tell()
        XCTAssertEqual(try run()?.reported, false)
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache)?.inUse, true)
        XCTAssertEqual(try version(of: target), releaseVersion(25))
    }

    func testTheTargetIsInUseWhileAnotherProcessRunsIt() throws {
        // The processes that run the target and their users, faked: no test runs a copy of a system binary (issue #87).
        let target = URL(fileURLWithPath: "/Applications/Peekaboo.app", isDirectory: true)
        let me = getuid(), other: uid_t = me == 501 ? 502 : 501
        var looks = 0
        /// `inUse` of the target while `running(n)` runs it at the n-th look, as `owners` (none: it has exited).
        func inUse(timeout: TimeInterval = 5, owners: [pid_t: uid_t] = [4242: me, 4243: other],
                   running: @escaping (Int) -> [pid_t]) -> String? {
            looks = 0
            return UpdateInstaller.inUse(target, timeout: timeout, processes: { app in
                XCTAssertEqual(app, target)
                looks += 1
                return running(looks)
            }, owner: { owners[$0] })
        }
        let (otherAccount, stillRunning) = ("Peekaboo.app in Applications is open in another account",
                                            "Peekaboo.app in Applications is still running")
        XCTAssertNil(inUse { _ in [] }, "nothing runs it")
        XCTAssertEqual(looks, 1)
        // Another account's process: nothing here quits it, so it is not waited for.
        let started = Date()
        XCTAssertEqual(inUse { _ in [4242, 4243] }, otherAccount)
        XCTAssertEqual(looks, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        // This account's (a second copy that quits, its update installer): waited for until it has exited...
        XCTAssertNil(inUse { $0 < 4 ? [4242] : [] })
        XCTAssertEqual(looks, 4)
        XCTAssertNil(inUse(owners: [:]) { $0 < 2 ? [4244] : [] }, "one that exits between the two looks")
        // ...or until the time is up.
        let waited = Date()
        XCTAssertEqual(inUse(timeout: 0.3) { _ in [4242] }, stillRunning)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(waited), 0.3)
        XCTAssertGreaterThan(looks, 1, "it is looked at again while it runs")
        // Another account's that starts meanwhile ends the wait.
        XCTAssertEqual(inUse { $0 < 3 ? [4242] : [4242, 4243] }, otherAccount)
        XCTAssertEqual(looks, 3)
        // The default asks the system: no process runs a scratch bundle.
        let scratch = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25), sign: false)
        XCTAssertNil(UpdateInstaller.inUse(scratch, timeout: 0))
    }

    func testFailureRecordRoundTrip() throws {
        let cache = directory.appendingPathComponent("cache")
        XCTAssertNil(UpdateInstaller.Failure.read(in: cache))
        var failure = UpdateInstaller.Failure(version: releaseVersion(26), target: URL(fileURLWithPath: "/Applications/Peekaboo.app"),
                                              reason: "Operation not supported")
        failure.write(in: cache)
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache), failure)
        failure.reported = true
        failure.write(in: cache)
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache)?.reported, true)
        UpdateInstaller.Failure.remove(in: cache)
        XCTAssertNil(UpdateInstaller.Failure.read(in: cache))
        // One that found the app in use (#135) says so; the records of earlier builds, which have no such key, read as
        // before, and the others are written as those builds wrote them.
        let target = URL(fileURLWithPath: "/Applications/Peekaboo.app")
        UpdateInstaller.Failure(version: releaseVersion(26), target: target, reason: "in use", inUse: true).write(in: cache)
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache)?.inUse, true)
        let record = cache.appendingPathComponent("InstallFailure.plist")
        let earlier: [String: Any] = ["version": releaseVersion(26).token, "target": target.path, "reason": "Operation not supported",
                                      "reported": false]
        try PropertyListSerialization.data(fromPropertyList: earlier, format: .binary, options: 0).write(to: record)
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache),
                       UpdateInstaller.Failure(version: releaseVersion(26), target: target, reason: "Operation not supported"))
        UpdateInstaller.Failure(version: releaseVersion(26), target: target, reason: "Operation not supported").write(in: cache)
        let written = try PropertyListSerialization.propertyList(from: Data(contentsOf: record), format: nil) as? [String: Any]
        XCTAssertEqual(written.map { Set($0.keys) }, Set(earlier.keys))
        XCTAssertEqual(UpdateInstaller.failureReason(UpdateError.install("Cross-device link")), "Cross-device link")
        XCTAssertEqual(UpdateInstaller.failureReason(UpdateError.verification("SHA-256 mismatch")),
                       "the download failed verification: SHA-256 mismatch")
    }

    /// An app on another volume stages in one folder of its own there (not a new temporary folder per run), and an
    /// update installs within that volume.
    func testStagingOnAnotherVolume() throws {
        let volume = try mountScratchVolume()
        let target = try makeApp(volume.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let cache = directory.appendingPathComponent("cache")
        let root = try UpdateInstaller.stagingRoot(for: target, cache: cache)
        XCTAssertEqual(try UpdateInstaller.stagingRoot(for: target, cache: cache), root, "every run stages in the same folder")
        func device(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.systemNumber] as? Int }
        XCTAssertEqual(try device(root), try device(volume), "on the app's volume, so that the install is a rename")
        XCTAssertNotEqual(try device(root), try device(cache))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path),
                       [root.lastPathComponent], "the temporary folders it was found with are gone")
        // On the home folder's volume it is the cache's Updates folder.
        let local = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        XCTAssertEqual(try UpdateInstaller.stagingRoot(for: local, cache: cache), UpdateInstaller.updatesFolder(in: cache))

        // A download an earlier run left behind goes with the next one.
        let stale = root.appendingPathComponent(releaseVersion(24).token)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        UpdateInstaller.removeStaged(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))

        let staged = try makeApp(root.appendingPathComponent("\(releaseVersion(26).token)/Peekaboo.app"), version: releaseVersion(26))
        let job = UpdateInstaller.Job(pid: try exitedProcess(), staged: staged, target: target, version: releaseVersion(26))
        XCTAssertEqual(UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache), 0)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])

        // Staged on one volume for an app on another, the swap cannot happen: recorded with the system's reason.
        let elsewhere = try makeApp(root.appendingPathComponent("\(releaseVersion(27).token)/Peekaboo.app"), version: releaseVersion(27))
        let crossing = UpdateInstaller.Job(pid: try exitedProcess(), staged: elsewhere, target: local, version: releaseVersion(27))
        XCTAssertEqual(UpdateInstaller.runHelper(crossing.arguments, requirement: adHoc, cache: cache), 1)
        XCTAssertEqual(try version(of: local), releaseVersion(25))
        XCTAssertEqual(UpdateInstaller.Failure.read(in: cache)?.reason, String(cString: strerror(EXDEV)))
    }

    /// A process that has exited, standing in for the app that quit.
    private func exitedProcess() throws -> pid_t {
        let quit = Process()
        quit.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try quit.run()
        quit.waitUntilExit()
        return quit.processIdentifier
    }

    /// A scratch APFS volume mounted in `directory` until the test ends; skips the test where disk images cannot be
    /// attached.
    private func mountScratchVolume() throws -> URL {
        let image = directory.appendingPathComponent("scratch.dmg")
        let mountPoint = directory.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        guard hdiutil(["create", "-quiet", "-size", "16m", "-fs", "APFS", "-volname", "PeekabooTest", image.path]),
              hdiutil(["attach", "-quiet", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint.path, image.path])
        else { throw XCTSkip("cannot attach a disk image here") }
        addTeardownBlock { _ = hdiutil(["detach", "-force", "-quiet", mountPoint.path]) }
        return mountPoint
    }

    func testHelperArgumentsRoundTrip() throws {
        let job = UpdateInstaller.Job(pid: 4242, staged: URL(fileURLWithPath: "/tmp/u/20261126/Peekaboo.app"),
                                      target: URL(fileURLWithPath: "/Applications/Peekaboo.app"),
                                      version: releaseVersion(26), relaunch: true,
                                      reopen: URL(fileURLWithPath: "/Photos/a b.jpg"), ejectDiskImages: true)
        XCTAssertEqual(job.arguments, ["--install-update", "4242", "/tmp/u/20261126/Peekaboo.app", "/Applications/Peekaboo.app",
                                       releaseVersion(26).token, "--relaunch", "--eject-disk-images", "--open", "/Photos/a b.jpg"])
        XCTAssertEqual(UpdateInstaller.Job(arguments: job.arguments), job)
        XCTAssertEqual(UpdateInstaller.Job(arguments: Array(job.arguments.dropFirst())), job)
        var plain = job
        plain.relaunch = false
        plain.reopen = nil
        plain.ejectDiskImages = false
        XCTAssertEqual(plain.arguments.count, 5)
        XCTAssertEqual(UpdateInstaller.Job(arguments: plain.arguments), plain)
        var eject = plain
        eject.ejectDiskImages = true
        XCTAssertEqual(UpdateInstaller.Job(arguments: eject.arguments), eject)
        XCTAssertNotEqual(UpdateInstaller.Job(arguments: eject.arguments), plain)
        let token = releaseVersion(26).token
        for bad in [["--install-update"], ["0", "/a", "/b", token], ["x", "/a", "/b", token], ["1", "/a", "/b", "next"],
                    ["1", "/a", "/b", "20261126"], ["1", "/a", "/b", token, "--open"], ["1", "/a", "/b", token, "--rm"],
                    ["1", "/a", "/b", token, "--eject-disk-images=4242"]] {
            XCTAssertNil(UpdateInstaller.Job(arguments: bad), "\(bad)")
        }
    }

    /// The relaunch after an update from a disk image has the app eject the Peekaboo disk images once the helper has
    /// exited, but only when the update installed: otherwise the copy relaunched is the one that ran. The command line is
    /// recorded, never run.
    func testHelperRelaunchesWithTheEjectOptionOnlyAfterAnInstall() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let photo = directory.appendingPathComponent("Photos/a b.jpg")
        try FileManager.default.createDirectory(at: photo.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: photo)
        let cache = directory.appendingPathComponent("cache")
        var relaunches: [[String]] = []
        func run(_ job: UpdateInstaller.Job) -> Int32 {
            UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache) {
                relaunches.append($0)
                return true
            }
        }
        func stagedApp(_ version: AppVersion) throws -> URL {
            try makeApp(directory.appendingPathComponent("Updates/\(version.token)/Peekaboo.app"), version: version)
        }

        let installed = UpdateInstaller.Job(pid: try exitedProcess(), staged: try stagedApp(releaseVersion(26)), target: target,
                                            version: releaseVersion(26), relaunch: true, reopen: photo, ejectDiskImages: true)
        XCTAssertEqual(run(installed), 0)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertEqual(relaunches, [["-a", target.path, photo.path, "--args", "--eject-disk-images=\(getpid())"]],
                       "the helper's own pid: the relaunched app waits for it to exit")

        relaunches = []
        let tampered = try stagedApp(releaseVersion(27))
        try Data("tampered".utf8).write(to: tampered.appendingPathComponent("Contents/Resources/data.txt"))
        let failed = UpdateInstaller.Job(pid: try exitedProcess(), staged: tampered, target: target, version: releaseVersion(27),
                                         relaunch: true, reopen: photo, ejectDiskImages: true)
        XCTAssertEqual(run(failed), 1)
        XCTAssertEqual(try version(of: target), releaseVersion(26))
        XCTAssertEqual(relaunches, [["-a", target.path, photo.path]], "nothing installed: nothing to eject")

        // "Restart to Update" relaunches as before; an install on quit does not relaunch.
        relaunches = []
        XCTAssertEqual(run(UpdateInstaller.Job(pid: try exitedProcess(), staged: try stagedApp(releaseVersion(28)), target: target,
                                               version: releaseVersion(28), relaunch: true)), 0)
        XCTAssertEqual(run(UpdateInstaller.Job(pid: try exitedProcess(), staged: try stagedApp(releaseVersion(29)), target: target,
                                               version: releaseVersion(29), ejectDiskImages: true)), 0)
        XCTAssertEqual(relaunches, [["-a", target.path]])
        XCTAssertEqual(try version(of: target), releaseVersion(29))
        XCTAssertEqual(UpdateInstaller.relaunchArguments(target, reopening: nil, ejectingAfter: 77),
                       ["-a", target.path, "--args", "--eject-disk-images=77"])
    }

    /// `open` refuses a file that no longer exists before it starts the app (the photo shown was deleted, or was on a
    /// card ejected meanwhile): the app is relaunched without it, and without a file whenever `open` fails on one.
    func testHelperRelaunchesWithoutAPhotoThatIsGone() throws {
        let target = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25))
        let cache = directory.appendingPathComponent("cache")
        let eject = "--eject-disk-images=\(getpid())"
        var relaunches: [[String]] = []
        func run(_ build: Int, reopening photo: URL, openSucceeds: @escaping ([String]) -> Bool) throws -> Int32 {
            let staged = try makeApp(directory.appendingPathComponent("Updates/\(releaseVersion(build).token)/Peekaboo.app"),
                                     version: releaseVersion(build))
            let job = UpdateInstaller.Job(pid: try exitedProcess(), staged: staged, target: target, version: releaseVersion(build),
                                          relaunch: true, reopen: photo, ejectDiskImages: true)
            return UpdateInstaller.runHelper(job.arguments, requirement: adHoc, cache: cache) {
                relaunches.append($0)
                return openSucceeds($0)
            }
        }

        let gone = directory.appendingPathComponent("CARD/DCIM/100CANON/IMG_0042.JPG")  // the card was ejected
        XCTAssertEqual(try run(26, reopening: gone) { _ in true }, 0)
        XCTAssertEqual(relaunches, [["-a", target.path, "--args", eject]], "never a file open would refuse")

        relaunches = []
        let photo = directory.appendingPathComponent("IMG_0043.JPG")
        try Data("jpeg".utf8).write(to: photo)
        XCTAssertEqual(try run(27, reopening: photo) { !$0.contains(photo.path) }, 0)
        XCTAssertEqual(relaunches, [["-a", target.path, photo.path, "--args", eject], ["-a", target.path, "--args", eject]],
                       "open failed on the photo: the app starts without it")
        XCTAssertEqual(try version(of: target), releaseVersion(27))
    }

    func testWhereTheAppCannotReplaceItself() throws {
        let app = try makeApp(directory.appendingPathComponent("Applications/Peekaboo.app"), version: releaseVersion(25), sign: false)
        XCTAssertNil(UpdateInstaller.cannotReplaceReason(app))
        let translocated = URL(fileURLWithPath: "/private/var/folders/xy/T/AppTranslocation/0F2A/d/Peekaboo.app")
        XCTAssertNotNil(UpdateInstaller.cannotReplaceReason(translocated))
        let folder = app.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        guard access(folder.path, W_OK) != 0 else { throw XCTSkip("running as root: every folder is writable") }
        XCTAssertEqual(UpdateInstaller.cannotReplaceReason(app), "“Applications” is not writable")
    }

    // MARK: Download checks

    func testSHA256AndUnpack() throws {
        let file = directory.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(try UpdateInstaller.sha256(of: file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let app = try makeApp(directory.appendingPathComponent("build/Peekaboo.app"), version: releaseVersion(26))
        let zip = directory.appendingPathComponent("Peekaboo-20261126.zip")
        try ditto(["-c", "-k", "--keepParent", app.path, zip.path])
        let folder = directory.appendingPathComponent("Updates/\(releaseVersion(26).token)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unpacked = try UpdateInstaller.unpack(zip, into: folder)
        XCTAssertEqual(unpacked.lastPathComponent, "Peekaboo.app")
        XCTAssertNoThrow(try UpdateInstaller.verify(unpacked, version: releaseVersion(26), requirement: adHoc),
                         "ditto keeps the signature intact")
        // Not a zip.
        XCTAssertThrowsError(try UpdateInstaller.unpack(file, into: directory.appendingPathComponent("x")))
    }

    func testRemoveStagedKeepsOnlyTheWantedVersion() throws {
        let root = directory.appendingPathComponent("Updates")
        for name in [releaseVersion(24).token, releaseVersion(25).token, "20261125", "20261125.1", "junk"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        UpdateInstaller.removeStaged(in: root, keeping: releaseVersion(25))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [releaseVersion(25).token])
        UpdateInstaller.removeStaged(in: root)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testRemoveStagedNotNewerThanTheRunningBuild() throws {
        // What earlier runs staged and this build makes stale (installed by now, or older) goes; a newer one, which the
        // updater or a disk image's copy may still install, and what is no staged version, stay.
        let root = directory.appendingPathComponent("Updates")
        let names = [releaseVersion(24).token, releaseVersion(25).token, releaseVersion(26).token, releaseVersion(27).token, "junk"]
        for name in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        UpdateInstaller.removeStaged(in: root, notNewerThan: 25)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       [releaseVersion(26).token, releaseVersion(27).token, "junk"])
        UpdateInstaller.removeStaged(in: directory.appendingPathComponent("Missing"), notNewerThan: 25)
    }

    private func ditto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    // MARK: Config

    func testUpdatesTable() throws {
        XCTAssertEqual(AppConfig.default.updates, AppConfig.Updates(check: true, autoInstall: true))
        let config = try AppConfig(toml: "[updates]\ncheck = false\nauto_install = false\n")
        XCTAssertEqual(config.updates, AppConfig.Updates(check: false, autoInstall: false))
        XCTAssertThrowsError(try AppConfig(toml: "[updates]\ncheck = \"no\"\n")) { error in
            XCTAssertEqual((error as? ConfigError)?.messages, ["config.toml:2: updates.check must be true or false, got string"])
        }
        let (_, warnings) = try AppConfig.parse(toml: "[updates]\nchannel = \"beta\"\n[view]\nauto_install = true\n")
        XCTAssertEqual(warnings, [
            "config.toml:2: ignored unknown key \"updates.channel\"",
            "config.toml:4: ignored unknown key \"view.auto_install\" (it belongs under [updates])",
        ])
    }
}
