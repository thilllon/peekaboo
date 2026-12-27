import XCTest
@testable import PeekabooCore

/// Where a folder was left (#100): the photo found again in a new listing of its folder, and the bounded store of every
/// folder's position in its compact encoding.
final class ResumeTests: XCTestCase {
    private func file(_ name: String, id: UInt64, size: Int64 = 1000, modified: Double = 1_790_000_000.25) -> ImageFile {
        ImageFile(url: URL(fileURLWithPath: "/Photos/Wedding/\(name)"), name: name, byteSize: size, modified: modified, fileID: id)
    }

    private func listing(_ count: Int) -> [ImageFile] {
        (0..<count).map { file(String(format: "IMG_%04d.JPG", $0), id: UInt64(100 + $0), size: Int64(5_000_000 + $0)) }
    }

    // MARK: The photo in a new listing

    func testThePhotoIsFoundByItsNameAsItWas() {
        let files = listing(50)
        let position = ResumePosition(files[37])
        XCTAssertEqual(position.index(in: files), 37)
        // Files came and went around it: found at its new place.
        var changed = files
        changed.removeFirst(5)
        changed.append(file("IMG_9999.JPG", id: 9))
        XCTAssertEqual(position.index(in: changed), 32)
        // The same name with another file ID (copied back, restored from a backup) is still the photo, as it was.
        changed[32] = file("IMG_0037.JPG", id: 4242, size: files[37].byteSize)
        XCTAssertEqual(position.index(in: changed), 32)
    }

    func testARenamedPhotoIsFoundByItsFileID() {
        var files = listing(50)
        let position = ResumePosition(files[20])
        files[20] = file("Bride.JPG", id: files[20].fileID, size: files[20].byteSize)
        XCTAssertEqual(position.index(in: files), 20)
        // No file ID (an opened file not listed yet) never matches by ID.
        let placeholder = ResumePosition(name: "gone.JPG", fileID: 0, byteSize: 1000, modified: 1_790_000_000.25)
        XCTAssertNil(placeholder.index(in: [file("a.JPG", id: 0)]))
    }

    /// Two photos of one size and date have each other's names since (undone renames, #125): the photo left counts, not the
    /// one under its name.
    func testThePhotoCountsNotAnotherOfItsSizeAndDateUnderItsName() {
        let position = ResumePosition(file("b.JPG", id: 1))
        XCTAssertEqual(position.index(in: [file("a.JPG", id: 1), file("b.JPG", id: 2)]), 0)
        XCTAssertEqual(position.index(in: [file("b.JPG", id: 2), file("c.JPG", id: 1)]), 1)
        XCTAssertEqual(position.index(in: [file("a.JPG", id: 1), file("b.JPG", id: 1)]), 1, "two names of the photo")
        XCTAssertEqual(position.index(in: [file("a.JPG", id: 0), file("b.JPG", id: 0)]), 1, "a listing without file IDs")
    }

    /// Fail safe: a photo that is gone, edited, or another photo under its name (the folder emptied and filled with the
    /// next shoot, another camera's card at the same mount point) is not where the folder resumes.
    func testAnotherPhotoUnderItsNameIsNotThePhoto() {
        let files = listing(50)
        let position = ResumePosition(files[10])
        XCTAssertNil(position.index(in: files.filter { $0.name != files[10].name }), "gone")
        var edited = files
        edited[10] = file(files[10].name, id: files[10].fileID, size: files[10].byteSize + 1)
        XCTAssertNil(position.index(in: edited), "another size")
        edited[10] = file(files[10].name, id: files[10].fileID, size: files[10].byteSize, modified: files[10].modified + 1)
        XCTAssertNil(position.index(in: edited), "another modification time")
        // A card of another camera: the same names, another size and time, the file ID of its directory slot.
        let card = (0..<50).map { file(String(format: "IMG_%04d.JPG", $0), id: UInt64(100 + $0), size: 7_000_000, modified: 1_800_000_000) }
        XCTAssertNil(position.index(in: card))
        XCTAssertNil(position.index(in: []))
    }

    // MARK: The store

    func testTheFolderLeftLastComesFirstAndTheStoreIsBounded() {
        var positions = ResumePositions()
        let files = listing(3)
        XCTAssertTrue(positions.set(ResumePosition(files[1]), for: "/a"))
        XCTAssertTrue(positions.set(ResumePosition(files[2]), for: "/b"))
        XCTAssertEqual(positions.entries.map(\.folder), ["/b", "/a"])
        XCTAssertFalse(positions.set(ResumePosition(files[2]), for: "/b"), "the same position again changes nothing")
        XCTAssertTrue(positions.set(ResumePosition(files[2]), for: "/a"), "moved within /a, and to the front")
        XCTAssertEqual(positions.entries.map(\.folder), ["/a", "/b"])
        XCTAssertEqual(positions.position(for: "/a"), ResumePosition(files[2]))
        XCTAssertTrue(positions.set(nil, for: "/a"), "forgotten")
        XCTAssertFalse(positions.set(nil, for: "/a"))
        XCTAssertNil(positions.position(for: "/a"))
        for k in 0..<(ResumePositions.capacity + 20) { positions.set(ResumePosition(files[0]), for: "/folder\(k)") }
        XCTAssertEqual(positions.entries.count, ResumePositions.capacity)
        XCTAssertEqual(positions.entries.first?.folder, "/folder\(ResumePositions.capacity + 19)")
        XCTAssertNil(positions.position(for: "/b"), "the folder left longest ago goes first")
        XCTAssertNil(positions.position(for: "/folder19"))
        XCTAssertNotNil(positions.position(for: "/folder20"))
    }

    func testTheEncodingRoundTripsAndIsLookedUpAsItIs() throws {
        var positions = ResumePositions()
        let names = ["IMG_0001.JPG", "결혼식 사진 042.heic", "Cafe\u{301}.jpg", "", String(repeating: "x", count: 255)]
        for (k, name) in names.enumerated() {
            positions.set(ResumePosition(name: name, fileID: UInt64.max - UInt64(k), byteSize: Int64.max - Int64(k),
                                         modified: Double(k) + 0.123456789), for: "/Volumes/카드 \(k)/DCIM/100CANON")
        }
        positions.set(ResumePosition(name: "a.jpg", fileID: 1, byteSize: 2, modified: -3.5), for: "")
        let data = positions.data
        XCTAssertEqual(ResumePositions(data: data), positions)
        for entry in positions.entries {
            XCTAssertEqual(ResumePositions.position(for: entry.folder, in: data), entry.position, entry.folder)
        }
        XCTAssertNil(ResumePositions.position(for: "/Volumes/카드 0/DCIM", in: data), "a prefix is another folder")
        XCTAssertNil(ResumePositions.position(for: "/elsewhere", in: data))
        XCTAssertEqual(ResumePositions(data: ResumePositions().data), ResumePositions())
        XCTAssertEqual(ResumePositions(data: nil), ResumePositions())
        // 100 folders take a few kilobytes.
        var full = ResumePositions()
        for k in 0..<ResumePositions.capacity {
            full.set(ResumePosition(name: String(format: "IMG_%04d.JPG", k), fileID: UInt64(k), byteSize: 9_000_000, modified: 1.79e9),
                     for: "/Volumes/Archive/Pictures/Weddings/2026-\(k)/Selects")
        }
        XCTAssertLessThan(full.data.count, 10_000)
    }

    /// Whatever the defaults hold, a decode never traps and gives either a valid store or none at all.
    func testDataThatIsNotAWholeEncodingGivesNoPositions() {
        var positions = ResumePositions()
        let files = listing(4)
        for (k, file) in files.enumerated() { positions.set(ResumePosition(file), for: "/folder\(k)") }
        let data = positions.data
        XCTAssertEqual(ResumePositions(data: data).entries.count, 4)
        for cut in 0..<data.count {
            XCTAssertEqual(ResumePositions(data: data.prefix(cut)), ResumePositions(), "cut at \(cut)")
        }
        XCTAssertEqual(ResumePositions(data: data + Data([0])), ResumePositions(), "a byte too many")
        XCTAssertEqual(ResumePositions(data: Data("PKR2".utf8) + data.dropFirst(4)), ResumePositions(), "another format")
        // Every single byte changed: valid entries or none, and a lookup in it never traps.
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var mutated = data
            let at = Int.random(in: 0..<mutated.count, using: &generator)
            mutated[at] = UInt8.random(in: 0...255, using: &generator)
            let decoded = ResumePositions(data: mutated)
            XCTAssertLessThanOrEqual(decoded.entries.count, ResumePositions.capacity)
            _ = ResumePositions.position(for: "/folder2", in: mutated)
        }
    }

    func testTheKeyIsTheFolderPathWithoutDotsOrTheTrailingSlash() {
        XCTAssertEqual(ResumePositions.key(URL(fileURLWithPath: "/Photos/Wedding/", isDirectory: true)), "/Photos/Wedding")
        XCTAssertEqual(ResumePositions.key(URL(fileURLWithPath: "/Photos/x/../Wedding/./", isDirectory: true)), "/Photos/Wedding")
        XCTAssertEqual(ResumePositions.key(URL(fileURLWithPath: "/Photos/Wedding/IMG_0001.JPG").deletingLastPathComponent()),
                       "/Photos/Wedding", "a file's folder is the folder")
    }

    /// The same folder spelled in either Unicode form (a name stored composed, as copied from Windows or a NAS, comes
    /// decomposed from `URL(fileURLWithPath:)` and as stored from Finder) has one key, so the launch's lookup in the
    /// stored value, the decoded one and forgetting all find it.
    func testTheKeyHasOneUnicodeForm() throws {
        let composed = "/Photos/결혼식 Café".precomposedStringWithCanonicalMapping
        let decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let fromFinder = try XCTUnwrap(URL(string: "file://" + composed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + "/"))
        XCTAssertEqual(Array(fromFinder.path.utf8), Array(composed.utf8), "a URL keeps the form it is given")
        let key = ResumePositions.key(fromFinder)
        XCTAssertEqual(Array(key.utf8), Array(ResumePositions.key(URL(fileURLWithPath: composed, isDirectory: true)).utf8))
        XCTAssertEqual(Array(key.utf8), Array(ResumePositions.key(URL(fileURLWithPath: decomposed, isDirectory: true)).utf8))
        XCTAssertEqual(Array(key.utf8), Array(decomposed.utf8), "decomposed, as `URL(fileURLWithPath:)` spells it")
        XCTAssertEqual(ResumePositions.key(URL(fileURLWithPath: "/Photos/Wedding", isDirectory: true)), "/Photos/Wedding")

        var positions = ResumePositions()
        let position = ResumePosition(name: "IMG_2341.JPG", fileID: 1, byteSize: 2, modified: 3)
        positions.set(position, for: ResumePositions.key(URL(fileURLWithPath: decomposed, isDirectory: true)))
        let data = positions.data
        XCTAssertEqual(ResumePositions.position(for: key, in: data), position, "the launch's lookup")
        XCTAssertEqual(ResumePositions(data: data).position(for: key), position, "the decoded value")
        // A string that is not a key (not in the one form) is another folder to every lookup alike, and forgets nothing.
        XCTAssertNil(ResumePositions.position(for: composed, in: data))
        XCTAssertNil(ResumePositions(data: data).position(for: composed))
        var copy = positions
        XCTAssertFalse(copy.set(nil, for: composed))
        XCTAssertEqual(copy.entries.count, 1)
        XCTAssertTrue(copy.set(nil, for: key))
    }

    /// In /Volumes the key holds the volume's identity, so two cards at the same mount point are two folders; the
    /// startup disk's folders are their paths, and nothing is asked of their volume.
    func testTheKeyOfAFolderInVolumesHoldsItsVolume() throws {
        let card = URL(fileURLWithPath: "/Volumes/EOS_DIGITAL/DCIM/100CANON", isDirectory: true)
        let a = ResumePositions.key(card, volume: "0E239BC6-F960-3107-89CF-1C97F78BB46B")
        let b = ResumePositions.key(card, volume: "8D0B4E2A-5C1F-3E9A-B7D6-2F4A9C8E1B03")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, "0E239BC6-F960-3107-89CF-1C97F78BB46B/Volumes/EOS_DIGITAL/DCIM/100CANON")
        XCTAssertEqual(ResumePositions.key(card), card.path, "a volume without an identity")
        XCTAssertNil(ResumePositions.volumeIdentity(of: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)))
        XCTAssertNil(ResumePositions.volumeIdentity(of: URL(fileURLWithPath: "/Users", isDirectory: true)))
        XCTAssertNil(ResumePositions.volumeIdentity(of: URL(fileURLWithPath: "/Volumes/no such volume \(UUID())", isDirectory: true)))
        // The startup disk's entry in /Volumes (a link to /) has one: never a removable volume, which could ask for
        // access.
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        guard let startup = entries.first(where: { (try? FileManager.default.destinationOfSymbolicLink(atPath: "/Volumes/\($0)")) == "/" })
        else { throw XCTSkip("no link to the startup disk in /Volumes") }
        let identity = try XCTUnwrap(ResumePositions.volumeIdentity(of: URL(fileURLWithPath: "/Volumes/\(startup)", isDirectory: true)))
        XCTAssertNotNil(UUID(uuidString: identity))
        XCTAssertEqual(ResumePositions.volumeIdentity(of: URL(fileURLWithPath: "/Volumes/\(startup)/System", isDirectory: true)),
                       identity, "any folder of the volume")
    }
}
