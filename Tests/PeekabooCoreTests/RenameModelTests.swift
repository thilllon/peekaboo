import XCTest
@testable import PeekabooCore

/// Renaming (#125) in random folders, always the same ones: photos, pairs and sidecars with stems that differ in letter case
/// alone, hold a dot or nearly fill a name, pairs on and off; and at one of the renames of a batch, of its undo or of its
/// redo another app takes the name, brings a RAW of that stem, deletes the file or locks the folder. However it goes, no
/// file is lost or replaced, what is reported is what was done, no photo is listed with another shot's file, or without one
/// it was listed with, and nothing says so, and undo gives every name back.
final class RenameModelTests: XCTestCase {
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private let fm = FileManager.default
    private var root: URL!
    private var folder: URL!
    private var random = Seeded(state: 0)
    /// The story it is in, and what was said in it so far.
    private var story = "", said: [String] = []
    /// Whose each file (inode) is, and the photo it was listed with at first.
    private var shots: [UInt64: String] = [:], first: [UInt64: String] = [:]
    /// What another app deleted, and the files it brought, which go again after each step.
    private var gone: Set<UInt64> = [], arrived: [String: UInt64] = [:]

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-model-\(UUID().uuidString)").resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        FileOperations.beforeRenaming = nil
        FolderScanner.pairsRawJPEG = true
        try? fm.removeItem(at: root)
    }

    private func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
    private func stem(_ name: String) -> String { (name as NSString).deletingPathExtension }

    private func inode(_ name: String) -> UInt64? {
        var st = stat()
        return lstat(folder.path + "/" + name, &st) == 0 ? st.st_ino : nil
    }

    /// Make a file of `shot`, unless a name like it is there.
    @discardableResult
    private func make(_ name: String, of shot: String) -> UInt64? {
        let fd = open(folder.path + "/" + name, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard fd >= 0, close(fd) == 0, let made = inode(name) else { return nil }
        shots[made] = shot
        return made
    }

    private func arrive(_ name: String) { arrived[name] = make(name, of: "new") }

    /// What is in the folder, by name.
    private func files() -> [String: UInt64] {
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        return Dictionary(uniqueKeysWithValues: names.map { ($0, inode($0) ?? 0) })
    }

    /// Do `work`, with another app in the way at one of its renames (`trouble`), and check the folder against its report.
    @discardableResult
    private func step(_ name: String, trouble: Bool,
                      _ work: () -> (renames: [URL: URL], said: [String])) throws -> [String: String] {
        let before = files(), listed = try FolderScanner.scan(folder)
        var turns = trouble ? Int.random(in: 1...8, using: &random) : 0
        let kind = Int.random(in: 0..<4, using: &random)
        FileOperations.beforeRenaming = { [unowned self] url, name in
            turns -= 1
            guard turns == 0 else { return }
            switch kind {
            case 0: arrive(name)
            case 1: arrive(stem(name) + ".ARW")
            case 2:
                if let file = inode(url.lastPathComponent), unlink(url.path) == 0 { gone.insert(file) }
            default: chmod(folder.path, 0o555)
            }
        }
        let done = work()
        FileOperations.beforeRenaming = nil
        chmod(folder.path, 0o755)
        said += done.said
        let renames = Dictionary(uniqueKeysWithValues: done.renames.map { ($0.lastPathComponent, $1.lastPathComponent) })
        var expected = before.filter { renames[$0.key] == nil }.merging(arrived) { own, _ in own }
        for (from, to) in renames {
            // A name that differs in letter case alone, given once more, may be the file's already.
            expected[to] = before[from] ?? (from.lowercased() == to.lowercased() ? before[to] : nil)
        }
        let now = files()
        XCTAssertEqual(now, expected.filter { !gone.contains($0.value) }, "\(story), \(name): \(said)")
        var entry: [UInt64: String] = [:]
        for photo in try FolderScanner.scan(folder) {
            for file in [photo.name] + photo.companions { entry[now[file] ?? 0] = photo.name }
            for other in photo.companions where shots[now[other] ?? 0] != shots[now[photo.name] ?? 0] {
                XCTAssertTrue(said.contains { $0.contains(other) || $0.contains(photo.name) },
                              "\(story), \(name): \(photo.name) goes with \(other), and nothing says so: \(said)")
            }
        }
        for photo in listed {
            for other in photo.companions where renames[photo.name] != nil || renames[other] != nil {
                guard let a = before[photo.name], let b = before[other], entry[a] == nil || entry[a] != entry[b],
                      first[a] == nil || first[b] == nil || first[a] == first[b], !gone.contains(a), !gone.contains(b) else { continue }
                let names = [photo.name, other].flatMap { [$0, renames[$0] ?? $0] }
                XCTAssertTrue(said.contains { line in names.contains { line.contains($0) } },
                              "\(story), \(name): \(photo.name) had \(other), and nothing says that they parted: \(said)")
            }
        }
        for name in arrived.keys { unlink(folder.path + "/" + name) }
        arrived = [:]
        return renames
    }

    /// Undo or redo all there is, the first with `trouble` perhaps.
    private func all(_ name: String, trouble: Bool, _ next: () -> FileOperations.SlowChange?, _ ops: FileOperations) throws {
        var rounds = 0
        while let change = next() {
            rounds += 1
            guard rounds < 9 else { return XCTFail("\(story), \(name): never ends: \(said)") }
            try step(name, trouble: trouble && rounds == 1) {
                let done = FileOperations.perform(change)
                _ = try? ops.finish(change, with: done)
                return (done.renames, done.failures + done.notes)
            }
        }
    }

    func testRandomFolders() throws {
        var renamed = 0, told = 0
        for seed in 0..<20 {
            story = "story \(seed)"
            random = Seeded(state: UInt64(seed))
            (said, shots, first, gone, arrived) = ([], [:], [:], [], [:])
            folder = root.appendingPathComponent("\(seed)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            renamed += try play()
            told += said.count
            try fm.removeItem(at: folder)
            if testRun?.failureCount ?? 0 > 0 { return }  // one story is enough to read
        }
        XCTAssertGreaterThan(renamed, 60)
        XCTAssertGreaterThan(told, 20, "nothing got in the way")
    }

    /// One story: a folder, a batch, its undo, its redo and its undo again. The number of files renamed.
    private func play() throws -> Int {
        FolderScanner.pairsRawJPEG = chance(75)
        let stems = ["IMG_1", "img_1", "a", "a.b", String(repeating: "한", count: 80)].shuffled(using: &random)
        for stem in stems.prefix(Int.random(in: 1...4, using: &random)) {
            let images = [["JPG"], ["CR3"], ["jpeg", "CR3"], ["JPG", "nef"], ["HEIC", "JPG"]].randomElement(using: &random)!
            for ext in images + ["xmp", images[0] + ".xmp"].filter({ _ in chance(40) }) { make(stem + "." + ext, of: stem) }
        }
        let original = files(), listed = try FolderScanner.scan(folder)
        for photo in listed { for file in [photo.name] + photo.companions { first[original[file]!] = photo.name } }
        let photos = listed.filter { _ in chance(80) }
        func batch(_ template: String) throws -> [FileOperations.Rename] {
            try photos.enumerated().map { i, photo in
                let name = try RenameTemplate(template).name(for: photo.url, index: i, count: photos.count, capture: nil, modified: 0)
                return FileOperations.Rename(url: photo.url, name: name, companions: photo.companionURLs)
            }
        }
        var renames = try batch(["{index}", "{stem} x", "IMG_{index}", "x"].randomElement(using: &random)!)
        if try FileOperations.renameConflict(renames) != nil { renames = try batch("new {index}") }
        XCTAssertNil(try FileOperations.renameConflict(renames), story)

        let ops = FileOperations()
        let names = try step("rename", trouble: chance(40)) {
            let batch = FileOperations.renameAll(renames)
            ops.record(batch)
            return (batch.renames, batch.failures + batch.notes)
        }
        for photo in photos {
            let own = [photo.name] + photo.companions, done = own.filter { names[$0] != nil }
            XCTAssertTrue(done.isEmpty || done.count == own.count || said.contains { line in own.contains { line.contains($0) } },
                          "\(story): of \(own) only \(done) were renamed: \(said)")
        }

        // Another shot under a stem that a photo left, and a sidecar that one got since.
        let now = files()
        if let photo = photos.filter({ names[$0.name] != nil }).randomElement(using: &random) {
            let old = stem(photo.name), new = stem(names[photo.name]!)
            if chance(40), !now.keys.contains(where: { $0.lowercased().hasPrefix(old.lowercased() + ".") }) {
                arrive(old + [".ARW", ".xmp"].randomElement(using: &random)!)
            }
            if chance(40), !original.keys.contains(where: { $0.lowercased() == old.lowercased() + ".xmp" }) {
                make(new + ".xmp", of: old)
                if chance(40) { make(new + ".ARW", of: old) }
            }
        }
        func checkNames() {
            let lost = Set(gone.map { shots[$0] })  // what is left of a photo that is gone does not go back
            let there = files().filter { original.values.contains($0.value) && !lost.contains(shots[$0.value]) }
            XCTAssertEqual(there, original.filter { !lost.contains(shots[$0.value]) }, "\(story): \(said)")
        }
        try all("undo", trouble: chance(40), ops.takeSlowUndo, ops)
        checkNames()
        try all("redo", trouble: chance(40), ops.takeSlowRedo, ops)
        try all("second undo", trouble: false, ops.takeSlowUndo, ops)
        checkNames()
        return names.count
    }
}
