import os
import XCTest
@testable import PeekabooCore

/// A card whose Trash macOS refuses, as it does on some mounts of exFAT and FAT32 for as long as the card stays in (#259): a
/// photo goes into the card's own Trash all the same, and comes back as any other does. Nowhere else, and for no other error.
/// `FileOperations.trashRefusal` stands in for macOS, which refuses only some mounts. Every file is on a disk image of the test's
/// own, so that the Trash is the one there.
final class CardTrashTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    /// What macOS says there of every file, and what the user is told when it stands.
    private static let refusal = error(NSFileWriteUnknownError, NSError(domain: NSOSStatusErrorDomain, code: ioErr))
    private static let refused = "Cannot move a.JPG to the Trash: as macOS puts it"

    private static func error(_ code: Int, _ cause: NSError?) -> NSError {
        var info: [String: Any] = [NSLocalizedFailureReasonErrorKey: "as macOS puts it"]
        info[NSUnderlyingErrorKey] = cause
        return NSError(domain: NSCocoaErrorDomain, code: code, userInfo: info)
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-card-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        FileOperations.mounts = root.path + "/volumes/"
        FileOperations.trashRefusal = Self.refusal
    }

    override func tearDownWithError() throws {
        FileOperations.trashRefusal = nil
        FileOperations.mounts = "/Volumes/"
        try? fm.removeItem(at: root)
    }

    /// A card with a folder of photos and an empty Trash: macOS makes that when it is asked to trash a file, taken or refused.
    private func makeCard(_ format: String = "ExFAT", name: String? = nil) throws -> (volume: TestVolume, photos: URL, trash: URL) {
        let volume = try TestVolume(format, in: root, name: name ?? format, for: self)
        let photos = volume.mountPoint.appendingPathComponent("DCIM", isDirectory: true)
        let trash = volume.mountPoint.appendingPathComponent(".Trashes/\(getuid())", isDirectory: true)
        let first = try write("first", in: photos)
        try? fm.trashItem(at: first, resultingItemURL: nil)
        for left in [first, trash.appendingPathComponent("first")] { try? fm.removeItem(at: left) }
        XCTAssertEqual(names(trash), [], format)
        return (volume, photos, trash)
    }

    @discardableResult
    private func write(_ name: String, in folder: URL) throws -> URL {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name, isDirectory: false)
        try Data("bytes of \(name)".utf8).write(to: url)
        return url
    }

    /// nil: no such folder. Without the `._` files that hold the tags on a card, and what macOS notes for Put Back.
    private func names(_ folder: URL) -> [String]? {
        (try? fm.contentsOfDirectory(atPath: folder.path))?.filter { !$0.hasPrefix(".") }.sorted()
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    /// Under the next free name, never over what is in the Trash, not even a broken link; and back with its bytes and tags, also
    /// after the card was out.
    func testAPhotoGoesIntoTheTrashOfItsCard() throws {
        for format in ["ExFAT", "MS-DOS FAT32"] {
            let (volume, photos, trash) = try makeCard(format), ops = FileOperations()
            let photo = try write("a.JPG", in: photos)
            try FileOperations.write(FileOperations.Tags(names: ["Pick"]), to: photo)
            try ops.trash(photo)
            XCTAssertEqual([names(photos), names(trash)], [[], ["a.JPG"]], format)
            XCTAssertNotNil(try ops.undo(), format)
            XCTAssertEqual([names(photos), names(trash)], [["a.JPG"], []], format)

            try Data("another".utf8).write(to: trash.appendingPathComponent("a.JPG"))
            XCTAssertEqual(symlink("nowhere", trash.path + "/a 2.JPG"), 0)
            XCTAssertNotNil(try ops.redo(), format)
            for _ in 1...2 {
                XCTAssertEqual([names(photos), names(trash)], [[], ["a 2.JPG", "a 3.JPG", "a.JPG"]], format)
                XCTAssertEqual(text(trash.appendingPathComponent("a.JPG")), "another", format)
                volume.detach()
                XCTAssertThrowsError(try ops.undo()) { XCTAssertEqual("\($0)", "a.JPG: the disk \(format) is not connected") }
                try volume.attach()
                XCTAssertNotNil(try ops.undo(), format)
                XCTAssertEqual([names(photos), names(trash)], [["a.JPG"], ["a 2.JPG", "a.JPG"]], format)
                XCTAssertEqual(text(photo), "bytes of a.JPG", format)
                XCTAssertEqual(FileOperations.tags(of: photo).names, ["Pick"], format)
                XCTAssertNotNil(try ops.redo(), format)
            }
        }
    }

    /// A pair with its sidecar, and a batch of such pairs: one undo, one redo, though a RAW got another name in the Trash.
    func testPairsAndBatchesGoAndComeBackWhole() throws {
        let (volume, photos, trash) = try makeCard()
        try write("a.CR3", in: trash)
        for stems in [["a"], ["a", "b", "c"]] {
            for name in stems.flatMap({ [$0 + ".JPG", $0 + ".CR3", $0 + ".xmp"] }) { try write(name, in: photos) }
            let files = try FolderScanner.scan(photos), before = names(photos), ops = FileOperations()
            XCTAssertEqual(files.map(\.companions.count), stems.map { _ in 2 })
            if stems.count == 1 {
                let done = try FileOperations.trash(files[0].url, companions: files[0].companionURLs)
                XCTAssertEqual(done.failures, [])
                ops.record(done)
            } else {
                let done = FileOperations.trashAll(files.map(\.url), companions: files.map(\.companionURLs))
                XCTAssertEqual(done.failures, [])
                ops.record(done)
            }
            let after = (before! + ["a 2.CR3"]).sorted()
            for _ in 1...2 {
                XCTAssertEqual([names(photos), names(trash)], [[], after])
                volume.detach()
                try volume.attach()
                XCTAssertNotNil(try ops.undo())
                XCTAssertEqual([names(photos), names(trash)], [before, ["a.CR3"]])
                for name in before! { XCTAssertEqual(text(photos.appendingPathComponent(name)), "bytes of \(name)") }
                XCTAssertNotNil(try ops.redo())
            }
            for name in after where name != "a.CR3" { try fm.removeItem(at: trash.appendingPathComponent(name)) }
        }
    }

    /// The copy that an undo puts away goes there as well; where macOS says that there is no Trash it stays, as before.
    func testAnUndoneCopyGoesIntoTheTrashOfItsCard() throws {
        let (_, photos, trash) = try makeCard(), ops = FileOperations()
        let photo = try write("a.JPG", in: root.appendingPathComponent("mac", isDirectory: true))
        try ops.copy(photo, toFolder: photos)
        XCTAssertNotNil(try ops.undo())
        XCTAssertEqual([names(photos), names(trash)], [[], ["a.JPG"]])
        XCTAssertNotNil(try ops.redo())
        FileOperations.trashRefusal = Self.error(NSFeatureUnsupportedError, nil)
        XCTAssertThrowsError(try ops.undo()) {
            XCTAssertEqual("\($0)", "Cannot move the copy a.JPG to the Trash (its volume has none): left as it is")
        }
        XCTAssertEqual([names(photos), names(trash)], [["a.JPG"], ["a.JPG"]])
    }

    /// exFAT has no exclusive renames. Two photos that go for one name at the same moment (a card browsed with its subfolders has
    /// an IMG_0001 in each) do not replace each other: trashed or moved, both arrive, and only one is renamed to it.
    func testPhotosThatGoForOneNameAtOnceAllStay() throws {
        let (_, photos, trash) = try makeCard(), kept = photos.appendingPathComponent("kept", isDirectory: true)
        let folders = ["100", "101"].map { photos.appendingPathComponent($0, isDirectory: true) }, count = 40
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        let changes: [(what: String, to: URL, change: (_ photo: URL, _ number: Int) throws -> Void)] = [
            ("trashed", trash, { photo, _ in _ = try FileOperations.trash(photo, companions: []) }),
            ("moved", kept, { photo, _ in _ = try FileOperations.transfer(photo, companions: [], toFolder: kept, copy: false) }),
            ("renamed", folders[0], { photo, number in _ = try FileOperations.renameItem(photo, as: "W\(number).JPG") }),
        ]
        for (what, to, change) in changes {
            let isRename = to == folders[0]
            var pairs: [[URL]] = []
            for number in 1...count {
                pairs.append(try (0...1).map { side in
                    let photo = try write(isRename ? "\(number) \(side).JPG" : "\(number).JPG", in: folders[isRename ? 0 : side])
                    try Data("\(number) of \(side)".utf8).write(to: photo)
                    return photo
                })
            }
            let failures = OSAllocatedUnfairLock(initialState: 0)
            for (index, pair) in pairs.enumerated() {
                DispatchQueue.concurrentPerform(iterations: 2) { side in
                    do { try change(pair[side], index + 1) } catch { failures.withLock { $0 += 1 } }
                }
            }
            XCTAssertEqual(failures.withLock { $0 }, isRename ? count : 0, what)
            let there = try XCTUnwrap(names(to)), all = (1...count).flatMap { ["\($0) of 0", "\($0) of 1"] }
            XCTAssertEqual(Set(all).subtracting(there.compactMap { text(to.appendingPathComponent($0)) }).sorted(), [], "\(what): lost")
            XCTAssertEqual(there.count, 2 * count, what)
        }
    }

    /// That holds up only what goes on on the same card: a disk that hangs stops no other.
    func testOnlyRenamesOfOneCardWaitForEachOther() throws {
        let card = try makeCard(name: "A"), other = try makeCard(name: "B")
        let photo = try write("a.JPG", in: card.photos), elsewhere = try write("a.JPG", in: other.photos)
        let started = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = FileOperations.takingAName(onVolumeOf: card.photos.path) {
                started.signal()
                goOn.wait()
                return 0
            }
        }
        started.wait()
        let waits = expectation(description: "the same card"), goes = expectation(description: "another card")
        DispatchQueue.global().async {
            _ = try? FileOperations.trash(photo, companions: [])
            waits.fulfill()
        }
        DispatchQueue.global().async {
            _ = try? FileOperations.trash(elsewhere, companions: [])
            goes.fulfill()
        }
        wait(for: [goes], timeout: 20)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual([names(card.photos), names(card.trash)], [["a.JPG"], []])
        XCTAssertEqual([names(other.photos), names(other.trash)], [[], ["a.JPG"]])
        goOn.signal()
        wait(for: [waits], timeout: 20)
        XCTAssertEqual([names(card.photos), names(card.trash)], [[], ["a.JPG"]])
    }

    /// The Trash is a folder of the card. Where it, or `.Trashes`, is a link, to a place on the card or off it, or it is no
    /// folder, or not there: the error stands, and the photo stays.
    func testOnlyIntoTheTrashOfTheCardItself() throws {
        let (volume, photos, trash) = try makeCard(), trashes = trash.deletingLastPathComponent()
        let photo = try write("a.JPG", in: photos), aside = volume.mountPoint.appendingPathComponent("aside")
        func assertRefused(_ what: String, line: UInt = #line) {
            XCTAssertThrowsError(try FileOperations().trash(photo), what, line: line) {
                XCTAssertEqual("\($0)", Self.refused, what, line: line)
            }
            XCTAssertEqual(names(photos), ["a.JPG"], what, line: line)
        }
        for (place, folder) in [("on the card", volume.mountPoint), ("off the card", root!)] {
            let target = folder.appendingPathComponent("target", isDirectory: true)
            let inside = target.appendingPathComponent(trash.lastPathComponent, isDirectory: true)
            try fm.createDirectory(at: inside, withIntermediateDirectories: true)
            for link in [trash, trashes] {
                try fm.moveItem(at: link, to: aside)
                XCTAssertEqual(symlink(target.path, link.path), 0)
                assertRefused("\(link.lastPathComponent) is a link \(place)")
                XCTAssertEqual([names(target), names(inside)], [[trash.lastPathComponent], []], place)
                XCTAssertEqual(unlink(link.path), 0)
                try fm.moveItem(at: aside, to: link)
            }
        }
        try fm.moveItem(at: trash, to: aside)
        assertRefused("there is none")
        try Data().write(to: trash)
        assertRefused("it is a file")
        try fm.removeItem(at: trash)
        try fm.moveItem(at: aside, to: trash)
        XCTAssertNoThrow(try FileOperations().trash(photo))
        XCTAssertEqual([names(photos), names(trash)], [[], ["a.JPG"]])
    }

    /// Whatever else macOS says stands, in its words, and so does the refusal for a file that cannot be renamed: a locked one, and
    /// one in a folder that one may not change.
    func testEveryOtherErrorStands() throws {
        for format in ["ExFAT", "APFS"] {
            let (_, photos, trash) = try makeCard(format), photo = try write("a.JPG", in: photos)
            func assertStands(_ what: String, _ text: String = Self.refused, line: UInt = #line) {
                let why = "\(what) on \(format)"
                XCTAssertThrowsError(try FileOperations().trash(photo), why, line: line) {
                    XCTAssertEqual("\($0)", text, why, line: line)
                }
                XCTAssertEqual(FileOperations.trashAll([photo]).failures, [text], why, line: line)
                XCTAssertEqual([names(photos), names(trash)], [["a.JPG"], []], why, line: line)
            }
            XCTAssertEqual(lchflags(photo.path, UInt32(UF_IMMUTABLE)), 0)
            assertStands("a locked photo")
            XCTAssertEqual(lchflags(photo.path, 0), 0)
            if format == "APFS" {  // a card knows no permissions
                XCTAssertEqual(chmod(photos.path, 0o500), 0)
                assertStands("a folder that one may not change")
                XCTAssertEqual(chmod(photos.path, 0o700), 0)
            }
            func status(_ code: Int) -> NSError { NSError(domain: NSOSStatusErrorDomain, code: code) }
            for error in [Self.error(NSFileWriteNoPermissionError, status(-5000)),
                          Self.error(NSFileWriteNoPermissionError, status(ioErr)),
                          Self.error(NSFileWriteUnknownError, status(-1407)), Self.error(NSFileWriteUnknownError, nil),
                          Self.error(NSFileWriteUnknownError, NSError(domain: NSCocoaErrorDomain, code: ioErr)),
                          Self.error(NSFileWriteOutOfSpaceError, status(-34)),
                          Self.error(NSFeatureUnsupportedError, status(-120))] {
                FileOperations.trashRefusal = error
                assertStands("\(error.code) over \(error.underlyingErrors)")
            }
            FileOperations.trashRefusal = Self.error(NSFileWriteUnknownError, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            assertStands("EIO", "Cannot move a.JPG to the Trash: Input/output error")
            FileOperations.trashRefusal = Self.refusal
            XCTAssertNoThrow(try FileOperations().trash(photo), format)
            XCTAssertEqual([names(photos), names(trash)], [[], ["a.JPG"]], format)
        }
    }
}
