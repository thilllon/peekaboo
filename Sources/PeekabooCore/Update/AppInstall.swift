import Darwin
import DiskArbitration
import Foundation

/// Always one Peekaboo.app. A copy started from a disk image, or from the read-only path App Translocation runs a
/// quarantined app from, cannot update itself, and every downloaded version left one more Peekaboo behind. Such a copy
/// says what it finds in Applications (`find`) and asks first, then installs itself there (`install`), opens its files
/// in the installed copy and quits; the installed copy then ejects the Peekaboo disk images this user mounted
/// (`diskImages`).
///
/// A normal launch pays two C string comparisons on its executable's path (`needsInstalling(executable:)`), a copy kept
/// on a writable drive under /Volumes one `statfs` more; everything else runs only for a copy that needs installing,
/// or a second after the installed copy's launch.
public enum AppInstall {
    /// Argument of an installed copy started by the copy that installed it: `--eject-disk-images=<pid>`, the
    /// process to wait for before ejecting (the installing copy quits right after starting it).
    public static let ejectFlag = "--eject-disk-images"
    /// Comes with `ejectFlag` when nothing was installed: the copy started is newer than the one that started it.
    public static let keptNewerFlag = "--kept-newer"

    // MARK: Decision

    /// The executable (or bundle) at `path` must be installed to update itself: App Translocation runs it (a read-only
    /// copy of a quarantined app), or it lies on a read-only volume under /Volumes (a disk image). One on a writable
    /// volume (an external drive the app is kept on) stays where it is. All a normal launch pays, on `argv[0]` (the
    /// absolute path LaunchServices starts the app with): two C string comparisons, 0.1–0.4 µs on the first call;
    /// a path under /Volumes adds one `statfs` (`isOnReadOnlyVolume`, 2.5–6.5 µs). Foundation's `String.contains` on
    /// `Bundle.main.bundlePath` took 30–55 µs (M4 Pro, release build).
    @inline(__always)
    public static func needsInstalling(executable path: UnsafePointer<CChar>,
                                       isOnReadOnlyVolume: (UnsafePointer<CChar>) -> Bool = isOnReadOnlyVolume) -> Bool {
        if strncmp(path, "/Volumes/", 9) == 0 { return isOnReadOnlyVolume(path) }
        return strstr(path, "/AppTranslocation/") != nil
    }

    /// `path` lies on a volume mounted read-only (a disk image): one `statfs`.
    public static func isOnReadOnlyVolume(_ path: UnsafePointer<CChar>) -> Bool {
        var volume = statfs()
        return statfs(path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
    }

    /// The process that installed this copy and started it, from `arguments` (`--eject-disk-images=<pid>`); nil for
    /// any other launch.
    public static func installingProcess(in arguments: [String]) -> pid_t? {
        let prefix = ejectFlag + "="
        for argument in arguments where argument.hasPrefix(prefix) {
            if let pid = pid_t(argument.dropFirst(prefix.count)), pid > 0 { return pid }
        }
        return nil
    }

    // MARK: Target

    /// Where Peekaboo installs itself: `/Applications/Peekaboo.app`, then `~/Applications/Peekaboo.app`.
    public static func locations(applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [applications, home.appendingPathComponent("Applications", isDirectory: true)]
            .map { $0.appendingPathComponent("Peekaboo.app", isDirectory: true) }
    }

    /// `/Applications/Peekaboo.app` when the user may install there: `applications` is writable (an administrator)
    /// and a bundle already there is Peekaboo's and the user's to replace (moving a folder into another folder needs
    /// write access to it too, which a copy of another account's or of an installer package does not grant). Else
    /// `~/Applications/Peekaboo.app`.
    public static func target(applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
                              home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              isWritable: (URL) -> Bool = AppInstall.isWritable) -> URL {
        let locations = locations(applications: applications, home: home)
        let system = locations[0]
        guard isWritable(applications) else { return locations[1] }
        guard FileManager.default.fileExists(atPath: system.path) else { return system }
        return peekabooBuild(system) != nil && isWritable(system) ? system : locations[1]
    }

    /// This user may write the item at `url` (`access`): moving a bundle out of its folder needs write access to both.
    public static func isWritable(_ url: URL) -> Bool { access(url.path, W_OK) == 0 }

    /// "Applications", "Applications in your home folder" (`~/Applications`), or the folder's name: where `folder`
    /// is, for the user.
    public static func place(_ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let path = folder.standardizedFileURL.path
        if path == "/Applications" { return "Applications" }
        if path == home.appendingPathComponent("Applications").standardizedFileURL.path { return "Applications in your home folder" }
        return folder.lastPathComponent
    }

    /// "Peekaboo.app in Applications": the bundle at `app`, for the user.
    public static func describe(_ app: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        "\(app.lastPathComponent) in \(place(app.deletingLastPathComponent(), home: home))"
    }

    // MARK: Install

    /// What `install` did.
    public enum Outcome: Equatable, Sendable {
        /// The target is this copy now.
        case installed
        /// The Peekaboo at the URL is kept as it is, and the files open in it: a newer build (`build`) at the target
        /// or in the other Applications folder, or the same build there.
        case kept(URL, build: Int)
        /// The Peekaboo at the URL (build `build`) runs, in this session or in another account (`isRunning`): nothing
        /// may be swapped under a running app.
        case running(URL, build: Int)
    }

    /// A Peekaboo bundle in an Applications folder (`find`).
    public struct Installed: Equatable, Sendable {
        public var app: URL
        /// `CFBundleVersion`, 0 when it is not a number.
        public var build: Int
        /// `CFBundleShortVersionString` as the bundle has it (`20261126-85dff6`, the first release's `0.1.0`); nil when
        /// it has none.
        public var version: String?
        /// This user may replace it: its folder and the bundle are writable, what `target` asks of /Applications. `find`
        /// looks; false where nothing did (`installed(at:)`). A copy of another account's in /Applications, or one a
        /// standard account finds there, is not: a reinstall over it would fail.
        public var isReplaceable: Bool

        public init(app: URL, build: Int, version: String?, isReplaceable: Bool = false) {
            self.app = app
            self.build = build
            self.version = version
            self.isReplaceable = isReplaceable
        }
    }

    /// What `install` finds before it copies anything (`find`).
    public enum Found: Equatable, Sendable {
        /// No Peekaboo at the target (nor a newer one, or this build, in the other Applications folder): the copy goes
        /// there.
        case nothing
        /// The Peekaboo at the target, an older build or this one: the copy replaces it (this build: that repairs it).
        case replaced(Installed)
        /// The Peekaboo there is kept, and the files open in it: a newer build at the target or in the other
        /// Applications folder, or this build in the other one (installing it would make two).
        case kept(Installed)

        /// The Peekaboo replaced or kept; nil for `nothing`.
        public var installed: Installed? {
            switch self {
            case .nothing: return nil
            case .replaced(let installed), .kept(let installed): return installed
            }
        }
    }

    /// What `install` finds for Peekaboo `version` at `target` and at `elsewhere` (the other Applications folder), before
    /// it copies anything: the Peekaboo it replaces, the one it keeps, or nothing. `install` decides by it, and so does
    /// the question a copy started from a disk image asks first (`Installation`), so the two always agree. One
    /// `Info.plist` read per bundle, and two `access` calls for the one found (`Installed.isReplaceable`, by
    /// `isWritable`); throws when the bundle at `target` is not Peekaboo (it is never touched).
    public static func find(_ version: AppVersion, at target: URL, elsewhere: [URL] = [],
                            isWritable: (URL) -> Bool = AppInstall.isWritable) throws -> Found {
        func replaceable(_ copy: Installed) -> Installed {
            var copy = copy
            copy.isReplaceable = isWritable(copy.app.deletingLastPathComponent()) && isWritable(copy.app)
            return copy
        }
        var installed: Installed?
        if FileManager.default.fileExists(atPath: target.path) {
            guard let copy = Self.installed(at: target) else { throw UpdateError.install("\(describe(target)) is another app") }
            installed = copy
        }
        // A newer Peekaboo is never replaced: the files open in the newest one installed. In the other folder the same
        // build counts too, unless the target holds it (replacing that one repairs it).
        var kept: Installed?
        if let installed, installed.build > version.build { kept = installed }
        for other in elsewhere {
            guard let copy = Self.installed(at: other),
                  copy.build > version.build || (copy.build == version.build && installed?.build != version.build)
            else { continue }
            if copy.build > (kept?.build ?? 0) { kept = copy }
        }
        if let kept { return .kept(replaceable(kept)) }
        return installed.map { .replaced(replaceable($0)) } ?? .nothing
    }

    /// Install the bundle `app` (Peekaboo `version`) at `target`, unless a newer Peekaboo is installed there or at one
    /// of `elsewhere` (the other Applications folder, where the same build counts too: installing it would make two),
    /// or the target runs (`isRunning`: any process, another account's too, as `processes(runningFrom:)` lists them):
    /// what `find` says. Which copy gets the files is for the caller to decide: only one in its own session can.
    ///
    /// An older or the same build at the target is replaced: `app` is copied into a new folder on the target's volume,
    /// its quarantine flag is removed (the running copy has passed Gatekeeper; the installed one must not be asked about
    /// again, nor translocated), the copy is verified like an update (identifier, version and build, `requirement`) and
    /// swapped in with one atomic rename. The target is checked again right before the swap, and what the swap moved
    /// out must still be what was checked (another installer may have put a newer build there meanwhile): if it is not,
    /// the swap is undone. A copy that fails a check leaves the target as it was, and a bundle at `target` that is not
    /// Peekaboo is never touched.
    public static func install(_ app: URL, version: AppVersion, at target: URL, elsewhere: [URL] = [], requirement: String,
                               isRunning: (URL) -> Bool) throws -> Outcome {
        let fm = FileManager.default
        switch try find(version, at: target, elsewhere: elsewhere) {
        case .kept(let kept):
            return isRunning(kept.app) ? .running(kept.app, build: kept.build) : .kept(kept.app, build: kept.build)
        case .replaced(let installed) where isRunning(target):
            return .running(target, build: installed.build)
        case .replaced, .nothing:
            break
        }

        let folder = target.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw UpdateError.install("cannot create \(place(folder)): \(error.localizedDescription)")
        }
        let scratch = try stagingFolder(for: folder)
        defer { try? fm.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        try copyVerified(app, to: staged, version: version, requirement: requirement)
        // The copy and its signature check took 20–130 ms: a copy started meanwhile keeps its bundle.
        if let build = peekabooBuild(target), isRunning(target) { return .running(target, build: build) }
        do {
            try UpdateInstaller.swap(staged, over: target, version: version) { displaced in
                guard let build = peekabooBuild(displaced) else { throw UpdateError.install("\(describe(target)) is another app") }
                if build > version.build { throw Displaced.newer(build) }
            }
        } catch Displaced.newer(let build) {
            // The copy that put it there may have started it already.
            return isRunning(target) ? .running(target, build: build) : .kept(target, build: build)
        }
        return .installed
    }

    /// The swap moved a newer Peekaboo out of the target: undone.
    private enum Displaced: Error { case newer(Int) }

    /// Copy the bundle `app` to `copy` (in a folder that exists), verify the copy like an update (a folder, identifier,
    /// version and build, the macOS it needs, `requirement`), then remove its quarantine flag (Gatekeeper would ask
    /// about it again, or translocate it). The signature does not cover that flag: a copy that fails verification keeps
    /// it. A symbolic link is refused before anything is copied: copied as a link, every step would act on what it
    /// points to.
    static func copyVerified(_ app: URL, to copy: URL, version: AppVersion, requirement: String) throws {
        try refuseLink(app)
        do {
            try FileManager.default.copyItem(at: app, to: copy)
        } catch {
            throw UpdateError.install("cannot copy \(app.lastPathComponent): \(error.localizedDescription)")
        }
        try UpdateInstaller.verify(copy, version: version, requirement: requirement)
        try removeQuarantine(in: copy)
    }

    /// Stage the Peekaboo bundle `app` (Peekaboo `version`, on a disk image) for the update installer the way a download
    /// is staged: at `<root>/<version token>/Peekaboo.app`, copied, verified like an update and without its quarantine
    /// flag (`copyVerified`). A copy staged there before that still verifies (an earlier run's, or the updater's
    /// download of the same release) is used as it is. Nothing is left of a copy that fails.
    public static func stage(_ app: URL, version: AppVersion, in root: URL, requirement: String) throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(version.token, isDirectory: true)
        let staged = folder.appendingPathComponent("Peekaboo.app", isDirectory: true)
        // `verify` refuses a symbolic link there; it goes with the folder.
        if fm.fileExists(atPath: staged.path),
           (try? UpdateInstaller.verify(staged, version: version, requirement: requirement)) != nil,
           (try? removeQuarantine(in: staged)) != nil {
            return staged
        }
        try? fm.removeItem(at: folder)
        do {
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw UpdateError.install("cannot create \(folder.path): \(error.localizedDescription)")
            }
            try copyVerified(app, to: staged, version: version, requirement: requirement)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return staged
    }

    /// Version of the Peekaboo bundle at `app`; nil when it is not Peekaboo or carries no release version.
    public static func peekabooVersion(_ app: URL) -> AppVersion? { peekabooRelease(app)?.version }

    /// Version of the Peekaboo bundle at `app` and the macOS it needs (`LSMinimumSystemVersion`; nil when it names
    /// none), from one read of its `Info.plist`; nil when it is not Peekaboo or carries no release version.
    public static func peekabooRelease(_ app: URL) -> (version: AppVersion, minimumSystemVersion: String?)? {
        guard let info = try? UpdateInstaller.bundleInfo(app), info.identifier == CodeSignature.bundleIdentifier,
              let version = info.version else { return nil }
        return (version, info.minimumSystemVersion)
    }

    /// The item at `url` is a symbolic link (`lstat`: the last component is not followed).
    public static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Throws when the bundle at `url` is a symbolic link: the signature check, the removal of the quarantine flag and
    /// the install would act on what it points to, a folder of the user's or a copy someone else may change later.
    static func refuseLink(_ url: URL) throws {
        guard isSymbolicLink(url) else { return }
        throw UpdateError.verification("\(url.lastPathComponent) is a symbolic link")
    }

    /// Build number (`CFBundleVersion`) of the Peekaboo bundle at `app`, 0 when it is not a number; nil when `app` is
    /// not Peekaboo (another identifier, no readable `Info.plist`).
    public static func peekabooBuild(_ app: URL) -> Int? { installed(at: app)?.build }

    /// The Peekaboo bundle at `app`, from one read of its `Info.plist`; nil when `app` is not Peekaboo (another
    /// identifier, no readable `Info.plist`).
    public static func installed(at app: URL) -> Installed? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == CodeSignature.bundleIdentifier
        else { return nil }
        let version = (plist["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Installed(app: app, build: (plist["CFBundleVersion"] as? String).flatMap { Int($0) } ?? 0, version: version)
    }

    /// A new, empty folder on the volume of `folder`, so that installing from it is a rename.
    static func stagingFolder(for folder: URL) throws -> URL {
        let fm = FileManager.default
        let scratch: URL
        do {
            scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        } catch {
            throw UpdateError.install("no folder for the copy on the volume of \(place(folder)): \(error.localizedDescription)")
        }
        guard UpdateInstaller.device(scratch) == UpdateInstaller.device(folder) else {
            try? fm.removeItem(at: scratch)
            throw UpdateError.install("no folder for the copy on the volume of \(place(folder))")
        }
        return scratch
    }

    /// Remove the quarantine flag (`com.apple.quarantine`) from `bundle` and everything in it (symbolic links
    /// themselves, never what they point to). A `bundle` that is a symbolic link is refused: the paths through it would
    /// reach what it points to.
    public static func removeQuarantine(in bundle: URL) throws {
        try refuseLink(bundle)
        try removeQuarantine(bundle.lastPathComponent, in: bundle)
        guard let entries = FileManager.default.enumerator(atPath: bundle.path) else { return }
        for case let entry as String in entries { try removeQuarantine(bundle.lastPathComponent + "/" + entry, in: bundle) }
    }

    /// `name`: the item's path from the bundle's folder on (`Peekaboo.app/Contents/…`).
    private static func removeQuarantine(_ name: String, in bundle: URL) throws {
        let path = bundle.deletingLastPathComponent().path + "/" + name
        // No such attribute, or a volume without extended attributes: nothing to remove.
        guard removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 || errno == ENOATTR || errno == ENOTSUP else {
            throw UpdateError.install("cannot clear the quarantine flag of \(name): \(String(cString: strerror(errno)))")
        }
    }

    /// Why nothing was installed, for the line under "Peekaboo could not be installed in Applications".
    public static func failureReason(_ error: Error) -> String {
        switch error {
        case UpdateError.verification(let detail): return "The copy failed verification: \(detail)"
        case UpdateError.install(let detail): return detail.prefix(1).uppercased() + detail.dropFirst()
        default: return "\(error)"
        }
    }

    // MARK: Processes

    /// The processes other than this one whose executable lies in the bundle at `app`: copies of the app (other users'
    /// too: with two accounts logged in, `proc_pidpath` named 240 of the other's 252 processes), and the update
    /// installer a quitting copy starts (`--install-update`), which no list of apps shows. 1.8–2.7 ms. `running` lists
    /// the processes (`runningExecutables`); it is asked only when `app` exists.
    public static func processes(runningFrom app: URL,
                                 among running: () -> [(pid: pid_t, executable: String)] = runningExecutables) -> [pid_t] {
        // The path as the kernel names an executable (`/private/var/…`, where `resolvingSymlinksInPath` drops `/private`).
        guard let real = realpath(app.path, nil) else { return [] }
        let prefix = String(cString: real) + "/"
        free(real)
        let me = getpid()
        return running().compactMap { $0.pid != me && $0.executable.hasPrefix(prefix) ? $0.pid : nil }
    }

    /// Every process the system lists, with the path of its executable as the kernel names it.
    public static func runningExecutables() -> [(pid: pid_t, executable: String)] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var running: [(pid: pid_t, executable: String)] = []
        running.reserveCapacity(Int(max(count, 0)))
        for pid in pids.prefix(Int(max(count, 0))) where proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            running.append((pid, String(cString: path)))
        }
        return running
    }

    /// The user process `pid` runs as: its short BSD info, which the system gives for every account's process, as it
    /// gives their executables' paths (0.2–0.3 µs a call); nil once it has exited.
    public static func owner(of pid: pid_t) -> uid_t? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size ? info.pbsi_uid : nil
    }

    /// One of `pids` runs as another user than `user` (`owner`; one that has exited is no one's): a process of another
    /// account logged in at once, which nothing this account does quits (#135).
    public static func includesAnotherAccount(_ pids: [pid_t], user: uid_t = getuid(),
                                              owner: (pid_t) -> uid_t? = owner(of:)) -> Bool {
        pids.contains { owner($0).map { $0 != user } ?? false }
    }

    // MARK: Eject

    /// A mounted volume as the mount table lists it (nothing on it is read).
    public struct Volume: Equatable, Sendable {
        public var url: URL
        public var isReadOnly: Bool
        public var isLocal: Bool
        /// The user who mounted it (`statfs`'s `f_owner`): the one who opened a disk image, 0 for the system's volumes.
        /// `st_uid` cannot tell: a disk image is mounted with `MNT_IGNORE_OWNERSHIP`, where every file on it seems to
        /// belong to whoever looks.
        public var owner: uid_t

        public init(url: URL, isReadOnly: Bool, isLocal: Bool, owner: uid_t) {
            self.url = url
            self.isReadOnly = isReadOnly
            self.isLocal = isLocal
            self.owner = owner
        }

        /// The volume an entry of the mount table describes.
        init(_ entry: statfs) {
            let path = withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            self.init(url: URL(fileURLWithPath: path, isDirectory: true), isReadOnly: entry.f_flags & UInt32(MNT_RDONLY) != 0,
                      isLocal: entry.f_flags & UInt32(MNT_LOCAL) != 0, owner: entry.f_owner)
        }
    }

    /// The mounted volumes that are not hidden (`MNT_DONTBROWSE`: a disk image attached with `-nobrowse`, `/dev`,
    /// `/System/Volumes/…`), from one copy of the mount table (`getmntinfo_r_np`) that waits for no file system, so a
    /// network share that does not answer holds nothing up. 2.1–2.3 µs (M4 Pro, release build); the list read before,
    /// `FileManager.mountedVolumeURLs` and two resource values, took 6.3–7.6 µs, and 2.5–19 ms on a first call.
    public static func mountedVolumes() -> [Volume] {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        defer { free(table) }
        guard count > 0, table != nil else { return [] }
        return UnsafeBufferPointer(start: table, count: Int(count)).compactMap { entry in
            entry.f_flags & UInt32(MNT_DONTBROWSE) == 0 ? Volume(entry) : nil
        }
    }

    /// The Peekaboo disk images among `volumes` that `user` mounted: read-only local volumes mounted under `root`,
    /// holding none of the files in `keeping` (the ones the installed copy shows), that are disk images indeed
    /// (`isDiskImage`), not a drive macOS mounts read-only (NTFS, a locked card, a disc), with a Peekaboo.app of this
    /// bundle identifier at the top, as every Peekaboo disk image has it. Only a volume that passes the first checks is
    /// asked about (DiskArbitration), and only a disk image is read (one `Info.plist`): the first read of a card or a
    /// drive may have macOS ask the user for the Removable Volumes permission on Peekaboo's behalf. The system volumes,
    /// writable drives, network shares and the volumes another user mounted are neither asked about nor read: with two
    /// accounts logged in at once, the copy one of them installed must not eject the images the other opened (#90).
    public static func diskImages(in volumes: [Volume], under root: String = "/Volumes/", keeping: [URL] = [],
                                  user: uid_t = getuid(), isDiskImage: (URL) -> Bool = isDiskImage) -> [URL] {
        let kept = keeping.map { $0.standardizedFileURL.path }
        return volumes.filter { volume in
            let path = volume.url.standardizedFileURL.path
            guard volume.isReadOnly, volume.isLocal, path.hasPrefix(root), !kept.contains(where: { $0.hasPrefix(path + "/") })
            else { return false }
            guard volume.owner == user else {
                Trace.log("eject: \(path) was mounted by another user (uid \(volume.owner)): left")
                return false
            }
            return isDiskImage(volume.url)
                && peekabooBuild(volume.url.appendingPathComponent("Peekaboo.app", isDirectory: true)) != nil
        }.map(\.url)
    }

    /// The volume mounted at `url` lies on a disk image (attached by Finder or `hdiutil`).
    public static func isDiskImage(_ url: URL) -> Bool { DiskDescription(url)?.isDiskImage == true }
}

/// The disk that a volume is on, as DiskArbitration describes it (0.05–0.5 ms): nothing on it is read.
public struct DiskDescription: Equatable, Sendable {
    public var isDiskImage: Bool
    /// Its media comes out (a card in its reader). Not `Ejectable`, which any USB drive may be.
    public var isRemovable: Bool
    /// `exfat`, `msdos`, `apfs`, …
    public var fileSystem: String
    /// The name the volume has itself: it is mounted under another one next to a second volume of that name.
    public var volumeName: String
    /// macOS can eject it: its media comes out, or its drive is no part of the Mac.
    public var isEjectable: Bool
    /// The media it lies on, by their numbers in the I/O registry: two volumes of a card share one, and no card that comes after it
    /// has it. Empty when nothing tells.
    public var media: Set<UInt64>

    public init(isDiskImage: Bool = false, isRemovable: Bool = false, fileSystem: String, volumeName: String, isEjectable: Bool = false,
                media: Set<UInt64> = []) {
        self.isDiskImage = isDiskImage
        self.isRemovable = isRemovable
        self.fileSystem = fileSystem
        self.volumeName = volumeName
        self.isEjectable = isEjectable
        self.media = media
    }

    /// Of the volume mounted at `volume`; nil when DiskArbitration knows none there (a network share).
    public init?(_ volume: URL) {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any]
        else { return nil }
        func says(_ key: CFString) -> Bool? { description[key as String] as? Bool }
        let isRemovable = says(kDADiskDescriptionMediaRemovableKey) == true
        self.init(isDiskImage: description[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image",
                  isRemovable: isRemovable,
                  fileSystem: description[kDADiskDescriptionVolumeKindKey as String] as? String ?? "",
                  volumeName: description[kDADiskDescriptionVolumeNameKey as String] as? String ?? "",
                  isEjectable: isRemovable || says(kDADiskDescriptionMediaEjectableKey) == true
                      || says(kDADiskDescriptionDeviceInternalKey) == false,
                  media: (description[kDADiskDescriptionMediaBSDNameKey as String] as? String).map(ImportDisk.media) ?? [])
    }
}
