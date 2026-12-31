import XCTest
@testable import PeekabooCore

/// Imports (#131) from folders that stand for cards into a folder of the test: no volume is asked for, and nothing is mounted.
class ImportTestCase: XCTestCase {
    private(set) var root: URL!
    /// The folder photos go to.
    private(set) var to: URL!
    /// The disk of a folder of the test: the real one, unless `addBackup` made two up.
    var disk: (URL) -> ImportDisk? = { ImportDisk(folder: $0) }
    /// What was imported before: a file of the test, when one gives it.
    var record: ImportRecord?
    /// Noon of 26 December 2026 here.
    let noon = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 12).date!.timeIntervalSince1970

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-import-\(UUID().uuidString)", isDirectory: true)
        to = root.appendingPathComponent("Pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { continue }
            if st.st_flags & UInt32(UF_IMMUTABLE) != 0 { lchflags(url.path, 0) }
            if st.st_mode & S_IFMT == S_IFDIR { chmod(url.path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    static func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        return data
    }

    /// A file at `path` of the test's folder, with the folders it needs, last changed at `time` (noon).
    @discardableResult
    func write(_ path: String, _ content: Data = random(3_000), at time: Double? = nil) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
        try setTime(time ?? noon, of: url)
        return url
    }

    func setTime(_ time: Double, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
    }

    /// The folder `name` of the test as a source: a card that is in when it holds a `DCIM`, else a folder somebody added.
    func source(_ name: String) throws -> ImportSource {
        let url = root.appendingPathComponent(name, isDirectory: true)
        let volume = AppInstall.Volume(url: url, isReadOnly: false, isLocal: true, owner: getuid())
        let cards = ImportSource.cards(in: [volume], under: root.path + "/") { _ in
            DiskDescription(isDiskImage: false, isRemovable: true, fileSystem: "exfat", volumeName: url.lastPathComponent)
        }
        return try cards.first ?? folder(name)
    }

    /// The folder `name` of the test as somebody adds it.
    func folder(_ name: String) throws -> ImportSource {
        try XCTUnwrap(ImportSource(folder: root.appendingPathComponent(name, isDirectory: true)))
    }

    /// `anyway`: those of `names` that Import Anyway was pressed for.
    func plan(_ names: [String], folder: String = "{date}", onto destinations: [URL]? = nil, anyway: [String] = [],
              reads: Bool = true) throws -> ImportPlan {
        var compared: [ImportPlan.Pair: Bool] = [:]
        return try plan(names, folder: folder, onto: destinations, anyway: anyway, reads: reads, compared: &compared)
    }

    func plan(_ names: [String], folder: String = "{date}", onto destinations: [URL]? = nil, anyway: [String] = [], reads: Bool = true,
              compared: inout [ImportPlan.Pair: Bool]) throws -> ImportPlan {
        let sources = try names.map(source)
        let files = try sources.map { try XCTUnwrap($0.list()).files }
        let request = ImportPlan.Request(sources: sources, destinations: destinations ?? [to], folder: try ImportFolder(folder),
                                         anyway: Set(names.indices.filter { anyway.contains(names[$0]) }))
        let plan = try ImportPlan.make(request, files: files, compared: &compared, record: record, reads: reads,
                                       mounts: root.path + "/", disk: disk)
        return try XCTUnwrap(plan)
    }

    /// The name of the disk that `folder` is on.
    func disk(of folder: URL) -> String { ImportDisk(folder: folder)?.name ?? "" }

    /// The folder `Backup`, as if it were the disk of that name, and To on Macintosh HD: two drives.
    func addBackup() throws -> URL {
        let backup = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        disk = { [root] folder in
            guard ImportDisk(folder: folder) != nil else { return nil }
            return folder.path.hasPrefix(root!.path + "/Backup")
                ? ImportDisk(name: "Backup", pool: "disk7", free: 2_000_000, block: 512, drives: [2])
                : ImportDisk(name: "Macintosh HD", pool: "disk3", free: 1_000_000, drives: [1])
        }
        return backup
    }

    @discardableResult
    func copy(_ plan: ImportPlan, pieceSize: Int = 64 << 10, _ prepare: (ImportCopier) -> Void = { _ in }) -> ImportReport {
        let copier = ImportCopier(plan, record: record, pieceSize: pieceSize)
        copier.wentWithItsDisk = { _ in true }  // a folder that a test moves is a disk that is taken out
        prepare(copier)
        var report = copier.run()
        report.seconds = 1  // for the texts: however long this Mac took
        return report
    }

    /// Everything under `folder`, hidden files too: the content by the path inside it, nil for a folder.
    func contents(_ folder: URL) -> [String: Data?] {
        var found: [String: Data?] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            found[path] = .some(FileManager.default.contents(atPath: folder.appendingPathComponent(path).path))
        }
        return found
    }

    func assertFiles(_ folder: URL, _ expected: [String: Data], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let found = contents(folder).compactMapValues { $0 }
        XCTAssertEqual(found.keys.sorted(), expected.keys.sorted(), message, file: file, line: line)
        for (path, data) in expected where found[path] != nil {
            XCTAssertTrue(found[path] == data, "\(path) is not what it was copied from. \(message)", file: file, line: line)
        }
    }

    func data(_ path: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(path)) }
    func names(_ plan: ImportPlan) -> [String] { plan.items.map { $0.folder.isEmpty ? $0.name : $0.folder + "/" + $0.name } }
}
