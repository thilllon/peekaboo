import XCTest
@testable import PeekabooCore

/// Imports (#131) from folders that stand for cards into a folder of the test: no volume is asked for, and nothing is mounted.
class ImportTestCase: XCTestCase {
    private(set) var root: URL!
    /// The folder photos go to.
    private(set) var to: URL!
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

    func plan(_ names: [String], folder: String = "{date}", onto destinations: [URL]? = nil) throws -> ImportPlan {
        var compared: [ImportPlan.Pair: Bool] = [:]
        return try plan(names, folder: folder, onto: destinations, compared: &compared)
    }

    func plan(_ names: [String], folder: String = "{date}", onto destinations: [URL]? = nil,
              compared: inout [ImportPlan.Pair: Bool]) throws -> ImportPlan {
        let sources = try names.map(source)
        let files = try sources.map { try XCTUnwrap($0.list()).files }
        let request = ImportPlan.Request(sources: sources, destinations: destinations ?? [to], folder: try ImportFolder(folder))
        let plan = try ImportPlan.make(request, files: files, compared: &compared)
        return try XCTUnwrap(plan)
    }

    @discardableResult
    func copy(_ plan: ImportPlan, pieceSize: Int = 64 << 10, _ prepare: (ImportCopier) -> Void = { _ in }) -> ImportReport {
        let copier = ImportCopier(plan, pieceSize: pieceSize)
        prepare(copier)
        return copier.run()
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
