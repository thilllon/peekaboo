import CryptoKit
import Darwin
import Foundation

/// Verifies, stages and installs a downloaded release.
///
/// An update is unzipped next to the app (same volume), checked (SHA-256 of the zip, code signature, identifier,
/// version) and installed by a helper — the app's own executable started with `--install-update` — that waits
/// for the app to quit, swaps the two bundles in one atomic `rename` (`RENAME_SWAP`), checks the result and only
/// then deletes the old bundle; on request it relaunches the app.
public enum UpdateInstaller {
    /// First argument of the helper process.
    public static let helperFlag = "--install-update"

    // MARK: Where

    /// Why the app at `app` cannot replace itself (nil when it can): App Translocation runs a quarantined app from
    /// a random read-only path, and a folder the user cannot write to (a disk image, an admin-owned folder) keeps
    /// the bundle in place. The update is then offered as a download instead.
    public static func cannotReplaceReason(_ app: URL) -> String? {
        if app.path.contains("/AppTranslocation/") {
            return "Peekaboo runs from a quarantined copy: move it to the Applications folder first"
        }
        if (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
            return "Peekaboo runs from the disk image: drag it to the Applications folder first"
        }
        let folder = app.deletingLastPathComponent()
        if access(folder.path, W_OK) != 0 || access(app.path, W_OK) != 0 {
            return "“\(folder.lastPathComponent)” is not writable"
        }
        return nil
    }

    /// `~/Library/Caches/com.thilllon.Peekaboo`, the updater's folder (not created here): `Updates/` holds the
    /// downloads staged on the home folder's volume, `InstallFailure.plist` the last install that failed.
    public static var cacheFolder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(CodeSignature.bundleIdentifier, isDirectory: true)
    }

    /// `Updates/` of `cache`: the staging root for apps on the home folder's volume.
    public static func updatesFolder(in cache: URL) -> URL { cache.appendingPathComponent("Updates", isDirectory: true) }

    /// Folder for downloaded updates, on the volume of `app` so that the install is a rename: `Updates/` of
    /// `cache`, or, for an app on another volume, Peekaboo's folder among the system's temporary items on that
    /// volume. That one is the same in every run, so a download an earlier run left there is deleted with the next
    /// (`removeStaged`) instead of piling up in a new temporary folder per run.
    public static func stagingRoot(for app: URL, cache: URL) throws -> URL {
        let fm = FileManager.default
        let folder = app.deletingLastPathComponent()
        let updates = updatesFolder(in: cache)
        try fm.createDirectory(at: updates, withIntermediateDirectories: true)
        if device(updates) == device(folder) { return updates }
        // `<volume>/.TemporaryItems/folders.<uid>/TemporaryItems/NSIRD_…`: a new folder per call; keep its parent.
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        try? fm.removeItem(at: scratch)
        let root = scratch.deletingLastPathComponent()
            .appendingPathComponent("\(CodeSignature.bundleIdentifier).Updates", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard device(root) == device(folder) else {
            throw UpdateError.install("no folder for the download on the volume of \(folder.path)")
        }
        return root
    }

    static func device(_ url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    /// Delete every staged version under `root` (folders named `AppVersion.token`) except `keeping`.
    public static func removeStaged(in root: URL, keeping: AppVersion? = nil) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for entry in entries where keeping == nil || AppVersion(entry.lastPathComponent) != keeping {
            try? fm.removeItem(at: entry)
        }
    }

    /// Delete the staged versions under `root` whose build is not above `build` (the running one): installed by now, or
    /// older. Newer ones, and anything that is not a staged version, stay.
    public static func removeStaged(in root: URL, notNewerThan build: Int) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            guard let version = AppVersion(entry.lastPathComponent), version.build <= build else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    // MARK: Verify

    /// SHA-256 of a file, lowercase hex (read in 1 MB chunks).
    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Unzip `zip` into the empty folder `directory` (`ditto`, as the release task zips it) and return the one
    /// app inside.
    public static func unpack(_ zip: URL, into directory: URL) throws -> URL {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, directory.path]
        // Background work like the rest of the updater (a child process otherwise runs at the default QoS).
        ditto.qualityOfService = .utility
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateError.download("cannot unpack the update (ditto \(ditto.terminationStatus))") }
        let apps = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "app" } ?? []
        guard apps.count == 1 else { throw UpdateError.verification("expected one app in the zip, found \(apps.count)") }
        return apps[0]
    }

    /// The bundle at `app` is Peekaboo `version`, runs on this macOS (`LSMinimumSystemVersion`) and is signed so that
    /// it meets `requirement`. It is a folder, not a symbolic link: the signature check would follow a link to wherever
    /// it points, and the install would put the link in the app's place.
    public static func verify(_ app: URL, version: AppVersion, requirement: String) throws {
        try AppInstall.refuseLink(app)
        let info = try bundleInfo(app)
        guard info.identifier == CodeSignature.bundleIdentifier else {
            throw UpdateError.verification("unexpected bundle identifier \(info.identifier ?? "none")")
        }
        // The build too: an older signed release under a manifest that names a newer build must not install.
        guard info.version == version else {
            let found = info.version.map { "\($0) (build \($0.build))" } ?? "?"
            throw UpdateError.verification("it is version \(found), not \(version) (build \(version.build))")
        }
        // Installed, it would not start, and the app it replaced would be gone.
        if let minimum = info.minimumSystemVersion,
           !UpdateManifest.runs(minimum, on: ProcessInfo.processInfo.operatingSystemVersion) {
            throw UpdateError.verification("it needs macOS \(minimum)")
        }
        try CodeSignature.check(app, requirement: requirement)
    }

    /// Identifier, version and the macOS it needs (`LSMinimumSystemVersion`, nil when it names none) of a bundle, read
    /// from its `Info.plist` (not through `Bundle`, which caches by path).
    static func bundleInfo(_ app: URL) throws
        -> (identifier: String?, version: AppVersion?, minimumSystemVersion: String?) {
        let data: Data
        do {
            data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        } catch {
            throw UpdateError.verification("no Info.plist in \(app.lastPathComponent)")
        }
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let version = AppVersion(shortVersion: plist?["CFBundleShortVersionString"],
                                 bundleVersion: plist?["CFBundleVersion"])
        return (plist?["CFBundleIdentifier"] as? String, version, plist?["LSMinimumSystemVersion"] as? String)
    }

    // MARK: Install

    /// Put the verified bundle `staged` in place of `target` with one atomic swap. The old bundle lands at `staged`
    /// and is deleted once `target` reads as `version`; otherwise the swap is undone. A missing `target` (deleted
    /// meanwhile) is simply replaced. `beforeSwap` runs between the checks and the swap (the helper looks there for a
    /// copy started during the signature check): when it throws, nothing is swapped.
    public static func install(_ staged: URL, over target: URL, version: AppVersion, requirement: String,
                               beforeSwap: () throws -> Void = {}) throws {
        try verify(staged, version: version, requirement: requirement)
        try beforeSwap()
        try swap(staged, over: target, version: version)
    }

    /// The swap of `install`, for a `staged` bundle already verified. `displaced` checks the bundle the swap moved out
    /// of `target` (it is at `staged` then) before it is deleted: when it throws, the swap is undone.
    static func swap(_ staged: URL, over target: URL, version: AppVersion, displaced: (URL) throws -> Void = { _ in }) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else {
            do {
                try fm.moveItem(at: staged, to: target)
            } catch {
                throw UpdateError.install(error.localizedDescription)
            }
            return
        }
        guard renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError.install(String(cString: strerror(errno)))
        }
        do {
            guard (try? bundleInfo(target))?.version == version else {
                throw UpdateError.install("the new bundle did not read back as \(version)")
            }
            try displaced(staged)
        } catch {
            _ = renamex_np(staged.path, target.path, UInt32(RENAME_SWAP))
            throw error
        }
        try? fm.removeItem(at: staged)
    }

    // MARK: Failed installs

    /// An install the helper could not finish (a volume without `RENAME_SWAP`, a bundle edited after it was
    /// checked, …), kept in `InstallFailure.plist` of the cache folder. The next run says so once, and automatic
    /// checks then offer that version as a download instead of fetching it again and failing on every quit; a
    /// manual check or a newer release tries again. One that found the app in use (`inUse`) holds nothing back, and is
    /// told once per version.
    public struct Failure: Codable, Equatable, Sendable {
        /// The version that did not install (`AppVersion.token`).
        public var version: String
        /// Path of the bundle it was meant to replace (another copy of the app is not concerned).
        public var target: String
        /// Why, for the user: e.g. `Operation not supported`.
        public var reason: String
        /// The user has been told (a toast, once).
        public var reported = false
        /// Nothing was swapped: another process ran the target, another account's Peekaboo say
        /// (`UpdateInstaller.inUse`). That version still installs automatically, as the process may have quit by the
        /// next attempt. The record stays meanwhile (until that install, a manual check or a newer release), so that a
        /// quit that finds the target in use again is not told again. Only true is written (records of earlier builds
        /// have no such key).
        public var inUse: Bool?

        public init(version: AppVersion, target: URL, reason: String, inUse: Bool = false) {
            self.version = version.token
            self.target = target.path
            self.reason = reason
            self.inUse = inUse ? true : nil
        }

        /// The record in `cache` (`cacheFolder` in the app).
        private static func record(in cache: URL) -> URL { cache.appendingPathComponent("InstallFailure.plist") }

        /// The recorded failure in `cache`; nil when there is none (or it is unreadable).
        public static func read(in cache: URL) -> Failure? {
            guard let data = try? Data(contentsOf: record(in: cache)) else { return nil }
            return try? PropertyListDecoder().decode(Failure.self, from: data)
        }

        /// Record (or replace) the failure in `cache`.
        public func write(in cache: URL) {
            do {
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try PropertyListEncoder().encode(self).write(to: Self.record(in: cache), options: .atomic)
            } catch {
                Trace.log("update: cannot record the failed install: \(error)")
            }
        }

        public static func remove(in cache: URL) { try? FileManager.default.removeItem(at: record(in: cache)) }
    }

    /// What the user reads after "could not be installed:": the detail of an install error, the whole message
    /// otherwise.
    static func failureReason(_ error: Error) -> String {
        if case UpdateError.install(let detail) = error { return detail }
        return "\(error)"
    }

    // MARK: Helper process

    /// What the helper should do (parsed from its arguments).
    public struct Job: Equatable, Sendable {
        /// Process to wait for (the app that is quitting).
        public var pid: pid_t
        public var staged: URL
        public var target: URL
        public var version: AppVersion
        /// Start the app again after installing (or after failing to).
        public var relaunch = false
        /// File the relaunched app opens.
        public var reopen: URL?
        /// The update came from a disk image: once it is installed, the relaunched app ejects the Peekaboo disk images
        /// (`relaunchArguments`). Not after a failed install: the app relaunched is the one that ran.
        public var ejectDiskImages = false

        public init(pid: pid_t, staged: URL, target: URL, version: AppVersion, relaunch: Bool = false, reopen: URL? = nil,
                    ejectDiskImages: Bool = false) {
            self.pid = pid
            self.staged = staged
            self.target = target
            self.version = version
            self.relaunch = relaunch
            self.reopen = reopen
            self.ejectDiskImages = ejectDiskImages
        }

        /// `--install-update <pid> <staged app> <target app> <version token> [--relaunch] [--eject-disk-images]
        /// [--open <file>]`. The format is internal to one build: the helper is the quitting app's own executable.
        public var arguments: [String] {
            var arguments = [UpdateInstaller.helperFlag, String(pid), staged.path, target.path, version.token]
            if relaunch { arguments.append("--relaunch") }
            if ejectDiskImages { arguments.append(AppInstall.ejectFlag) }
            if let reopen { arguments += ["--open", reopen.path] }
            return arguments
        }

        /// Parses `arguments` (with or without the leading flag); nil when malformed.
        public init?(arguments: [String]) {
            var rest = arguments.first == UpdateInstaller.helperFlag ? Array(arguments.dropFirst()) : arguments
            guard rest.count >= 4, let pid = pid_t(rest[0]), pid > 0, let version = AppVersion(rest[3]) else { return nil }
            self.init(pid: pid, staged: URL(fileURLWithPath: rest[1]), target: URL(fileURLWithPath: rest[2]), version: version)
            rest.removeFirst(4)
            while let option = rest.first {
                rest.removeFirst()
                switch option {
                case "--relaunch": relaunch = true
                case AppInstall.ejectFlag: ejectDiskImages = true
                case "--open":
                    guard let path = rest.first else { return nil }
                    rest.removeFirst()
                    reopen = URL(fileURLWithPath: path)
                default: return nil
                }
            }
        }
    }

    /// Start the helper for `job` in its own session, so that it outlives the app.
    public static func spawnHelper(_ job: Job, executable: URL) throws {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own session (no hang-up from a terminal), and no file descriptors of the app but stderr.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
        let argv = ([executable.path] + job.arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable.path, &actions, &attributes, argv, environ)
        guard status == 0 else { throw UpdateError.install("cannot start the installer: \(String(cString: strerror(status)))") }
        Trace.log("update: installer \(pid) waits for \(job.pid) to quit")
    }

    /// Body of the helper process; returns its exit status. `requirement` defaults to the one for updates of the
    /// running app (the helper is the quitting app's own executable); a failed install is recorded in `cache`. The
    /// bundle is swapped only while no other process runs it, whoever runs it, as `AppInstall.install` does: `inUse`
    /// (`UpdateInstaller.inUse` with the timeout given) is asked before the signature check, giving this account's
    /// processes 10 s to exit, and once more right before the swap, without waiting (0). A relaunch runs
    /// `/usr/bin/open` with `relaunchArguments` (`relaunch`, true when `open` succeeded; tests record the arguments
    /// instead).
    public static func runHelper(_ arguments: [String], requirement: String? = nil, cache: URL? = cacheFolder,
                                 relaunch: ([String]) -> Bool = openApp,
                                 inUse: (URL, TimeInterval) -> String? = { UpdateInstaller.inUse($0, timeout: $1) })
        -> Int32 {
        guard let job = Job(arguments: arguments) else {
            FileHandle.standardError.write(Data(("usage: Peekaboo \(helperFlag) <pid> <staged app> <target app> <version>"
                                                 + " [--relaunch] [\(AppInstall.ejectFlag)] [--open <file>]\n").utf8))
            return 64
        }
        // Replacing the bundle under a running app could break it: without its exit, install nothing.
        guard waitForExit(job.pid, timeout: 120) else {
            Trace.log("update: process \(job.pid) did not quit; nothing installed")
            return 1
        }
        var status: Int32 = 0
        var keepStaged = false
        do {
            // Nor under a copy another process runs: the bundle it started from would be gone, and every read by path
            // in it would get the other build's files (#135). Looked at again right before the swap: the signature
            // check takes 14–53 ms, and a copy started meanwhile keeps its bundle.
            if let reason = inUse(job.target, 10) { throw InUse(reason: reason) }
            guard let requirement = requirement ?? CodeSignature.updateRequirementForRunningApp() else {
                throw UpdateError.verification("malformed team identifier")
            }
            try install(job.staged, over: job.target, version: job.version, requirement: requirement) {
                if let reason = inUse(job.target, 0) { throw InUse(reason: reason) }
            }
            Trace.log("update: installed \(job.version) at \(job.target.path)")
        } catch let busy as InUse {
            // Nothing is swapped, and the staged copy (the verified download, as it was) stays for the next attempt.
            Trace.log("update: \(busy.reason); nothing installed")
            status = 1
            keepStaged = true
            if let cache { busy.record(job, in: cache) }
        } catch {
            Trace.log("update: \(error)")
            status = 1
            // Before the relaunch, so that the relaunched app can say so.
            if let cache { Failure(version: job.version, target: job.target, reason: failureReason(error)).write(in: cache) }
        }
        // The staged app sat in a folder named after its version (`<staging root>/<token>/Peekaboo.app`); after the
        // attempt it holds the old app or a download that failed its checks.
        let folder = job.staged.deletingLastPathComponent()
        if !keepStaged, AppVersion(folder.lastPathComponent) == job.version {
            try? FileManager.default.removeItem(at: folder)
        }
        if job.relaunch {
            let eject = job.ejectDiskImages && status == 0 ? getpid() : nil
            // `open` checks the file before it starts the app, and refuses one that no longer exists (the photo shown
            // was deleted, or was on a card ejected meanwhile): the app then starts without it, as after any failed
            // `open`.
            let file = job.reopen.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            if !relaunch(relaunchArguments(job.target, reopening: file, ejectingAfter: eject)), file != nil {
                _ = relaunch(relaunchArguments(job.target, reopening: nil, ejectingAfter: eject))
            }
        }
        return status
    }

    /// Arguments of `/usr/bin/open` that start the app at `app` again, on `file`: `-a <app> [<file>]`. With
    /// `ejectingAfter`, `--args --eject-disk-images=<pid>` follow: once process `pid` (the helper) has exited, the
    /// relaunched app ejects the Peekaboo disk images and says which version is installed where (`DiskImageEjector`).
    public static func relaunchArguments(_ app: URL, reopening file: URL?, ejectingAfter pid: pid_t?) -> [String] {
        var arguments = ["-a", app.path]
        if let file { arguments.append(file.path) }
        if let pid { arguments += ["--args", "\(AppInstall.ejectFlag)=\(pid)"] }
        return arguments
    }

    /// Why the bundle at `target` may not be swapped (nil: it may), for the user: a process of another account runs
    /// it, which nothing here quits, so it is not waited for; or one of this account's (a second copy that quits, the
    /// update installer it starts) still runs it after `timeout`. `processes` lists every account's but this one
    /// (`AppInstall.processes(runningFrom:)`), `owner` names each one's user.
    public static func inUse(_ target: URL, timeout: TimeInterval,
                             processes: (URL) -> [pid_t] = { AppInstall.processes(runningFrom: $0) },
                             owner: (pid_t) -> uid_t? = AppInstall.owner(of:)) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let running = processes(target)
            if running.isEmpty { return nil }
            if AppInstall.includesAnotherAccount(running, owner: owner) {
                return "\(AppInstall.describe(target)) is open in another account"
            }
            if Date() >= deadline { return "\(AppInstall.describe(target)) is still running" }
            usleep(50_000)
        }
    }

    /// The helper found the target in use (`inUse`, `reason`): nothing was swapped.
    private struct InUse: Error {
        var reason: String

        /// Record it for `job` in `cache` (`Failure.inUse`), unless an install on quit finds this very record there,
        /// told already (same version, target and reason): the user hears of it once per version, not at every launch
        /// while another account keeps its Peekaboo open. A restart the user asked for (`relaunch`) says why every
        /// time.
        func record(_ job: Job, in cache: URL) {
            let failure = Failure(version: job.version, target: job.target, reason: reason, inUse: true)
            var told = failure
            told.reported = true
            guard job.relaunch || Failure.read(in: cache) != told else { return }
            failure.write(in: cache)
        }
    }

    /// Wait until process `pid` has exited (true) or `timeout` passed (false).
    public static func waitForExit(_ pid: pid_t, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0 || errno != ESRCH {
            if Date() >= deadline { return false }
            usleep(20_000)
        }
        return true
    }

    /// Run `/usr/bin/open` with `arguments` (`relaunchArguments`) and wait for it: how the helper relaunches the app.
    /// True when it succeeded.
    public static func openApp(_ arguments: [String]) -> Bool {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = arguments
        do {
            try open.run()
            open.waitUntilExit()
        } catch {
            Trace.log("update: cannot relaunch (open \(arguments.joined(separator: " "))): \(error)")
            return false
        }
        guard open.terminationStatus == 0 else {
            Trace.log("update: open \(arguments.joined(separator: " ")) exited with \(open.terminationStatus)")
            return false
        }
        return true
    }
}
