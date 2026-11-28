import XCTest

/// What `mise run dmg` puts on the disk image (#139): Peekaboo.app alone, at the top of the volume. The task itself runs,
/// in a scratch project with a fake bundle; `hdiutil`, `codesign` and `security` are scripts of the test's, so nothing
/// is signed, notarized, created as an image or mounted: the fake `hdiutil` writes down what the folder the volume is
/// made from holds. No system binary is copied (issue #87): bash, ditto and plutil run from where they are.
final class DiskImageLayoutTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-dmg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The repository this test file is in.
    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func script(_ url: URL, _ text: String) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testTheDiskImageHoldsPeekabooAppAlone() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: repository.appendingPathComponent(".mise/tasks/dmg").path) else {
            throw XCTSkip("no .mise/tasks/dmg in \(repository.path)")
        }
        // The task and the helpers it sources, as they are in the repository, and a release bundle to package.
        let project = directory.appendingPathComponent("project", isDirectory: true)
        for file in [".mise/tasks/dmg", ".mise/lib/signing.sh"] {
            let copy = project.appendingPathComponent(file)
            try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: repository.appendingPathComponent(file), to: copy)
        }
        let version = releaseVersion(26)
        try makeApp(project.appendingPathComponent("build/Peekaboo.app"), version: version, sign: false)

        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        let temporary = directory.appendingPathComponent("tmp", isDirectory: true)
        let volume = directory.appendingPathComponent("volume.txt")
        let unexpected = directory.appendingPathComponent("unexpected.txt")
        for folder in [bin, temporary] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        // `hdiutil create … -volname <name> -srcfolder <folder> … <image>`: the volume's name, then each item at the top
        // of the folder with its type (`stat`: a link is not followed) and the version of the Peekaboo.app there; the
        // image is an empty file.
        try script(bin.appendingPathComponent("hdiutil"), #"""
            #!/bin/sh
            [ "$1" = create ] || { echo "hdiutil $*" >> "$UNEXPECTED"; exit 97; }
            name=; source=; image=
            while [ $# -gt 0 ]; do
              case "$1" in
                -volname) name="$2"; shift ;;
                -srcfolder) source="$2"; shift ;;
                -*) ;;
                *) image="$1" ;;
              esac
              shift
            done
            {
              echo "volume: $name"
              (
                cd "$source" || exit 1
                for item in * .*; do
                  case "$item" in .|..) continue ;; esac
                  [ -e "$item" ] || [ -L "$item" ] || continue
                  printf '%s: %s\n' "$item" "$(stat -f %HT "$item")"
                done
              )
              echo "version: $(plutil -extract CFBundleShortVersionString raw -o - "$source/Peekaboo.app/Contents/Info.plist")"
            } > "$VOLUME"
            : > "$image"
            """#)
        // An ad-hoc build: no Developer ID in the keychain, none on the bundle. Notarization tools must not run.
        try script(bin.appendingPathComponent("security"), "#!/bin/sh\nexit 0\n")
        try script(bin.appendingPathComponent("codesign"), "#!/bin/sh\nexit 0\n")
        for tool in ["xcrun", "spctl"] {
            try script(bin.appendingPathComponent(tool), "#!/bin/sh\necho \"\(tool) $*\" >> \"$UNEXPECTED\"\nexit 97\n")
        }

        let log = directory.appendingPathComponent("task.log")
        fm.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [project.appendingPathComponent(".mise/tasks/dmg").path]
        task.currentDirectoryURL = project
        task.environment = ["PATH": "\(bin.path):/usr/bin:/bin", "HOME": directory.path, "TMPDIR": temporary.path + "/",
                            "LC_ALL": "C", "NOTARIZE": "0", "VOLUME": volume.path, "UNEXPECTED": unexpected.path]
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let deadline = Date().addingTimeInterval(60)
        while task.isRunning, Date() < deadline { usleep(20_000) }
        if task.isRunning { task.terminate() }
        task.waitUntilExit()
        let printed = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertEqual(task.terminationStatus, 0, printed)

        XCTAssertEqual(try String(contentsOf: volume, encoding: .utf8), """
            volume: Peekaboo \(version)
            Peekaboo.app: Directory
            version: \(version)

            """, "Peekaboo.app alone at the top of the volume: no Applications link")
        XCTAssertFalse(fm.fileExists(atPath: unexpected.path), (try? String(contentsOf: unexpected, encoding: .utf8)) ?? "")
        for file in ["Peekaboo-\(version).dmg", "Peekaboo-\(version).zip"] {
            XCTAssertTrue(fm.fileExists(atPath: project.appendingPathComponent("build/\(file)").path), file)
            XCTAssertTrue(printed.contains("build/\(file)"), printed)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: temporary.path), [], "the staging folder is removed")
    }
}
