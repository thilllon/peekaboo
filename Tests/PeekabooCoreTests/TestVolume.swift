import XCTest

/// A small disk image of the test's own, attached in its scratch folder, out of sight (`-nobrowse`), until the test ends.
final class TestVolume {
    let mountPoint: URL
    private let image: URL

    /// `format`: `HFS+`, `ExFAT`, `MS-DOS FAT32`, `APFS`, `Case-sensitive APFS`. Skips the test where no disk image can be made.
    init(_ format: String, in folder: URL, name: String = "Card", for test: XCTestCase) throws {
        mountPoint = folder.appendingPathComponent("volumes/\(name)", isDirectory: true)
        image = folder.appendingPathComponent("\(UUID().uuidString).sparseimage")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        guard Self.hdiutil(["create", "-quiet", "-size", format.hasPrefix("MS-DOS") ? "40m" : "20m", "-fs", format,
                            "-volname", "PEEKABOO", "-type", "SPARSE", image.path]) else {
            throw XCTSkip("cannot make a disk image here")
        }
        try attach()
        test.addTeardownBlock { self.detach() }
    }

    func attach() throws {
        guard Self.hdiutil(["attach", "-quiet", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint.path, image.path]) else {
            throw XCTSkip("cannot attach a disk image here")
        }
    }

    func detach() { _ = Self.hdiutil(["detach", "-force", "-quiet", mountPoint.path]) }

    private static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
