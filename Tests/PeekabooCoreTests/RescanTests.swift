import XCTest
@testable import PeekabooCore

/// A rescan's listing, compared with the browsing set off the main thread (#148): what the main thread takes.
final class RescanTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/Volumes/Card/DCIM/100CANON", isDirectory: true)

    /// A listed file: each name its own inode, size and date unless given (the same for the same name).
    private func file(_ name: String, in directory: URL? = nil, size: Int64? = nil, modified: Double? = nil,
                      id: UInt64? = nil) -> ImageFile {
        let n = name.utf8.reduce(UInt64(0)) { ($0 &* 31 &+ UInt64($1)) % 1_000_003 }
        return ImageFile(url: (directory ?? folder).appendingPathComponent(name, isDirectory: false), name: name,
                         byteSize: size ?? Int64(5_000_000 + n), modified: modified ?? 1.79e9 + Double(n),
                         fileID: id ?? 100 + n)
    }

    private func files(_ names: String...) -> [ImageFile] { names.map { file($0) } }

    private func newSet(_ rescan: Rescan) -> [String]? {
        guard case .changed(let files, _) = rescan.outcome else { return nil }
        return files.map(\.name)
    }

    private func shown(_ outcome: Rescan.Outcome?) -> Int?? {
        guard case .changed(_, let shown)? = outcome else { return nil }
        return shown
    }

    /// The names of a result's set without the unlisted file.
    private func setWithout(_ rescan: Rescan) -> [String]? {
        guard case .changed(let files, _)? = rescan.withoutUnlisted else { return nil }
        return files.map(\.name)
    }

    /// The `ImageFile`s `value` stores, at any depth: a result that holds none costs the main thread nothing to free.
    private func storedFiles(_ value: Any) -> Int {
        if value is ImageFile { return 1 }
        return Mirror(reflecting: value).children.reduce(0) { $0 + storedFiles($1.value) }
    }

    /// The app's own move, trash or undo comes back as a folder event whose listing the set already reflects: nothing
    /// to take, and no set to free.
    func testAListingTheSetAlreadyReflectsChangesNothing() {
        let browsing = files("IMG_1.jpg", "IMG_2.jpg", "IMG_10.jpg")
        // A new listing: other `ImageFile`s (and URLs) with the same paths and versions.
        let rescan = Rescan(folder: files("IMG_1.jpg", "IMG_2.jpg", "IMG_10.jpg"), browsing: browsing, unlisted: nil,
                            shown: browsing[1])
        XCTAssertEqual(rescan.outcome, .unchanged)
        XCTAssertNil(rescan.withoutUnlisted)
        XCTAssertFalse(rescan.listsUnlisted)
        XCTAssertFalse(rescan.holdsFiles)
        XCTAssertEqual(storedFiles(rescan), 0, "the main thread would free them")
        XCTAssertEqual(rescan.replaced, [])
        // A listing that does not tell file IDs says nothing new of a file whose ID is known.
        var untold = browsing
        untold[2] = file("IMG_10.jpg", id: 0)
        XCTAssertEqual(Rescan(folder: untold, browsing: browsing, unlisted: nil, shown: nil).outcome, .unchanged)
        // The same path spelled by another URL (one relative to its folder) is the same file.
        var relative = browsing
        let first = browsing[0]
        relative[0] = ImageFile(url: URL(fileURLWithPath: "IMG_1.jpg", relativeTo: folder), name: "IMG_1.jpg",
                                byteSize: first.byteSize, modified: first.modified, fileID: first.fileID)
        XCTAssertNotEqual(relative[0].url, browsing[0].url)
        XCTAssertEqual(Rescan(folder: relative, browsing: browsing, unlisted: nil, shown: nil).outcome, .unchanged)
    }

    /// Files added, removed, saved anew and renamed: the new set, and the photo on screen's place in it (renamed: the
    /// same file ID and size under its new name).
    func testAChangedFolderGivesTheNewSetAndThePlaceOfThePhotoOnScreen() {
        let browsing = files("a.jpg", "b.jpg", "c.jpg")
        let added = Rescan(folder: files("a.jpg", "b.jpg", "bb.jpg", "c.jpg"), browsing: browsing, unlisted: nil,
                           shown: browsing[2])
        XCTAssertEqual(newSet(added), ["a.jpg", "b.jpg", "bb.jpg", "c.jpg"])
        XCTAssertEqual(shown(added.outcome), 3)
        XCTAssertTrue(added.holdsFiles)

        let removed = Rescan(folder: files("a.jpg", "c.jpg"), browsing: browsing, unlisted: nil, shown: browsing[1])
        XCTAssertEqual(newSet(removed), ["a.jpg", "c.jpg"])
        XCTAssertEqual(shown(removed.outcome), .some(nil), "the photo on screen is gone")

        var saved = browsing
        saved[1] = file("b.jpg", size: 1, modified: browsing[1].modified + 1, id: browsing[1].fileID)
        let savedAnew = Rescan(folder: saved, browsing: browsing, unlisted: nil, shown: browsing[1])
        XCTAssertEqual(newSet(savedAnew), ["a.jpg", "b.jpg", "c.jpg"])
        guard case .changed(let set, 1) = savedAnew.outcome else { return XCTFail("\(savedAnew.outcome)") }
        XCTAssertEqual(set[1].byteSize, 1, "the new version")
        // Another file of the size and date the photo had: saved as a new one, or another app swapped two names.
        var replaced = browsing
        replaced[2] = file("c.jpg", id: 7)
        XCTAssertEqual(newSet(Rescan(folder: replaced, browsing: browsing, unlisted: nil, shown: nil)), ["a.jpg", "b.jpg", "c.jpg"])

        let b = browsing[1]
        let renamed = Rescan(folder: [browsing[0], browsing[2], file("z best.jpg", size: b.byteSize, id: b.fileID)],
                             browsing: browsing, unlisted: nil, shown: b)
        XCTAssertEqual(newSet(renamed), ["a.jpg", "c.jpg", "z best.jpg"])
        XCTAssertEqual(shown(renamed.outcome), 2, "renamed: the same file under its new name")

        // A folder that may be read now gives its set though nothing changed.
        let allowed = Rescan(folder: browsing, browsing: browsing, unlisted: nil, shown: nil, always: true)
        XCTAssertEqual(newSet(allowed), ["a.jpg", "b.jpg", "c.jpg"])
    }

    /// The opened file the listing leaves out (a hidden one) stays at its place while it is on screen; the result also
    /// holds the set without it, for when the user has moved on, and says when the listing has it after all.
    func testTheUnlistedFileStaysAtItsPlaceOrLeavesTheSet() {
        let hidden = ImageFile(url: folder.appendingPathComponent(".b2.jpg"), name: ".b2.jpg", byteSize: 0, modified: 0,
                               fileID: 0)
        let listing = files("a.jpg", "b.jpg", "c.jpg")
        // As the viewer keeps it: sorted in among the folder's files by name.
        let browsing = NaturalSort.sort(listing + [hidden], by: \.name)
        let rescan = Rescan(folder: listing, browsing: browsing, unlisted: hidden, shown: hidden)
        XCTAssertEqual(rescan.outcome, .unchanged, "still on screen, at its place: nothing changed")
        XCTAssertFalse(rescan.listsUnlisted)
        XCTAssertEqual(rescan.withoutUnlisted, .changed(files: listing, shown: nil))
        XCTAssertTrue(rescan.holdsFiles)

        // A new file comes in meanwhile: both sets have it.
        let more = files("a.jpg", "b.jpg", "c.jpg", "d.jpg")
        let grown = Rescan(folder: more, browsing: browsing, unlisted: hidden, shown: hidden)
        let kept = NaturalSort.sort(more + [hidden], by: \.name)
        XCTAssertEqual(newSet(grown), kept.map(\.name))
        XCTAssertEqual(shown(grown.outcome), kept.firstIndex(of: hidden))
        XCTAssertEqual(grown.withoutUnlisted, .changed(files: more, shown: nil))

        // Listed now (it is no longer hidden, or its type is listed): a file of the set like the others.
        let listed = Rescan(folder: browsing, browsing: browsing, unlisted: hidden, shown: hidden)
        XCTAssertTrue(listed.listsUnlisted)
        XCTAssertEqual(listed.outcome, .unchanged)
        XCTAssertNil(listed.withoutUnlisted)
    }

    /// The pipeline stamps the unlisted file, opened before its folder was listed, with the size and date `stat` sees
    /// once it decodes it: the set keeps those stamps, so a folder event that changes no image (a text file written,
    /// Finder's .DS_Store) changes nothing, and a new set does not put the placeholder's back.
    func testTheUnlistedFileKeepsTheStampsTheSetHas() {
        let placeholder = ImageFile(url: folder.appendingPathComponent("logo.svg"), name: "logo.svg", byteSize: 0,
                                    modified: 0, fileID: 0)
        let stamped = ImageFile(url: placeholder.url, name: placeholder.name, byteSize: 12, modified: 1.79e9, fileID: 0)
        let listing = files("a.jpg", "b.jpg")
        let browsing = NaturalSort.sort(listing + [stamped], by: \.name)
        let same = Rescan(folder: listing, browsing: browsing, unlisted: placeholder, shown: stamped)
        XCTAssertEqual(same.outcome, .unchanged, "compared with the placeholder's stamps")
        XCTAssertFalse(same.listsUnlisted)

        let grown = Rescan(folder: listing + [file("c.jpg")], browsing: browsing, unlisted: placeholder, shown: stamped)
        guard case .changed(let set, let place?) = grown.outcome else { return XCTFail("\(grown.outcome)") }
        XCTAssertEqual(set[place], stamped)
        XCTAssertEqual(set[place].byteSize, 12, "the placeholder's stamps went back into the set")
        XCTAssertEqual(setWithout(grown), ["a.jpg", "b.jpg", "c.jpg"])
    }

    /// A set's unlisted file (one opened in folder Home that its listing leaves out) is a file of the set only once its
    /// own folder lists it. A change in another folder keeps it apart (or the next listing of Home would take it from
    /// under the user), and an event in Home that changes no image replaces nothing.
    func testASetKeepsItsUnlistedFileApartUntilItsOwnFolderListsIt() throws {
        let trip = URL(fileURLWithPath: "/Volumes/Photos/Trip", isDirectory: true)
        let home = URL(fileURLWithPath: "/Volumes/Photos/Home", isDirectory: true)
        let set = BrowseSet(items: [.folder(trip), .folder(home)])
        let tripFiles = ["t1.jpg", "t2.jpg"].map { file($0, in: trip) }
        let homeFiles = ["h1.jpg", "h2.jpg"].map { file($0, in: home) }
        let opened = ImageFile(url: home.appendingPathComponent(".h0.jpg"), name: ".h0.jpg", byteSize: 0, modified: 0,
                               fileID: 0)
        // As the viewer keeps it: among its folder's files, stamped by the pipeline since.
        let hidden = ImageFile(url: opened.url, name: opened.name, byteSize: 7, modified: 1.79e9, fileID: 0)
        var browsing = tripFiles + homeFiles
        browsing.insert(hidden, at: try XCTUnwrap(set.insertionIndex(for: hidden, in: browsing)))
        XCTAssertEqual(browsing.map(\.name), ["t1.jpg", "t2.jpg", ".h0.jpg", "h1.jpg", "h2.jpg"])

        let tripGrown = tripFiles + [file("t3.jpg", in: trip)]
        let other = Rescan(set: [(0, .success(tripGrown))], browsing: browsing, in: set, unlisted: opened,
                           shown: hidden)
        XCTAssertFalse(other.listsUnlisted, "Home was not listed")
        XCTAssertEqual(other.replaced, [0])
        XCTAssertEqual(newSet(other), ["t1.jpg", "t2.jpg", "t3.jpg", ".h0.jpg", "h1.jpg", "h2.jpg"])
        XCTAssertEqual(shown(other.outcome), 3)
        XCTAssertEqual(setWithout(other), ["t1.jpg", "t2.jpg", "t3.jpg", "h1.jpg", "h2.jpg"])

        let same = Rescan(set: [(1, .success(homeFiles))], browsing: browsing, in: set, unlisted: opened, shown: hidden)
        XCTAssertEqual(same.outcome, .unchanged, "still left out, at its place: nothing changed")
        XCTAssertEqual(same.replaced, [])
        XCTAssertFalse(same.listsUnlisted)
        XCTAssertEqual(setWithout(same), ["t1.jpg", "t2.jpg", "h1.jpg", "h2.jpg"], "for when the user has moved on")

        let homeGrown = homeFiles + [file("h3.jpg", in: home)]
        let grown = Rescan(set: [(1, .success(homeGrown))], browsing: browsing, in: set, unlisted: opened,
                           shown: hidden)
        XCTAssertEqual(grown.replaced, [1])
        guard case .changed(let kept, let place?) = grown.outcome else { return XCTFail("\(grown.outcome)") }
        XCTAssertEqual(kept.map(\.name), ["t1.jpg", "t2.jpg", ".h0.jpg", "h1.jpg", "h2.jpg", "h3.jpg"])
        XCTAssertEqual(kept[place].byteSize, 7, "the stamps the set has")
        XCTAssertEqual(setWithout(grown), ["t1.jpg", "t2.jpg", "h1.jpg", "h2.jpg", "h3.jpg"])

        // Listed now (no longer hidden): a file of the set like the others, with the listing's file ID.
        let visible = ImageFile(url: hidden.url, name: hidden.name, byteSize: 7, modified: 1.79e9, fileID: 9)
        let listed = Rescan(set: [(1, .success([visible] + homeFiles))], browsing: browsing, in: set, unlisted: opened,
                            shown: hidden)
        XCTAssertTrue(listed.listsUnlisted)
        XCTAssertEqual(listed.replaced, [1])
        XCTAssertNil(listed.withoutUnlisted)
        guard case .changed(let all, _) = listed.outcome else { return XCTFail("\(listed.outcome)") }
        XCTAssertEqual(all[2].fileID, 9)
    }

    /// Several folders: a listed folder replaces its own files where they changed, the others keep theirs (the
    /// picks-only view's newer stamps included); a folder that lists again unchanged leaves the set alone, and one that
    /// was refused and lists now gives the set again.
    func testASetReplacesOnlyTheFoldersThatChanged() {
        let trip = URL(fileURLWithPath: "/Volumes/Photos/Trip", isDirectory: true)
        let home = URL(fileURLWithPath: "/Volumes/Photos/Home", isDirectory: true)
        let set = BrowseSet(items: [.folder(trip), .folder(home)], refused: [])
        let tripFiles = ["t1.jpg", "t2.jpg"].map { file($0, in: trip) }
        let homeFiles = ["h1.jpg", "h2.jpg"].map { file($0, in: home) }
        let browsing = tripFiles + homeFiles
        let onScreen = tripFiles[1]

        let grown = Rescan(set: [(1, .success(homeFiles + [file("h3.jpg", in: home)]))], browsing: browsing, in: set,
                           unlisted: nil, shown: onScreen)
        XCTAssertEqual(grown.replaced, [1])
        XCTAssertEqual(grown.readable, [1])
        XCTAssertEqual(newSet(grown), ["t1.jpg", "t2.jpg", "h1.jpg", "h2.jpg", "h3.jpg"])
        XCTAssertEqual(shown(grown.outcome), 1)

        let same = Rescan(set: [(0, .success(["t1.jpg", "t2.jpg"].map { file($0, in: trip) })),
                                (1, .failure(POSIXError(.EPERM)))],
                          browsing: browsing, in: set, unlisted: nil, shown: onScreen)
        XCTAssertEqual(same.outcome, .unchanged)
        XCTAssertEqual(same.replaced, [])
        XCTAssertEqual(same.readable, [0])
        XCTAssertFalse(same.holdsFiles)
        XCTAssertEqual(storedFiles(same), 0, "the main thread would free them")

        let refused = BrowseSet(items: [.folder(trip), .folder(home)], refused: [1])
        let allowed = Rescan(set: [(1, .success([]))], browsing: tripFiles, in: refused, unlisted: nil, shown: onScreen)
        XCTAssertEqual(allowed.replaced, [], "an empty folder replaces nothing")
        XCTAssertEqual(newSet(allowed), ["t1.jpg", "t2.jpg"], "but the refused folder lists now")
    }

    /// The comparison runs where the rescan is made: the viewer makes it on the thread that listed the folder.
    func testTheComparisonRunsOnTheThreadThatMakesTheResult() {
        let browsing = files("a.jpg", "b.jpg")
        XCTAssertTrue(Rescan(folder: browsing, browsing: browsing, unlisted: nil, shown: nil).comparedOnMainThread)
        let made = expectation(description: "made off the main thread")
        DispatchQueue.global(qos: .utility).async {
            let rescan = Rescan(folder: browsing, browsing: browsing, unlisted: nil, shown: nil)
            let set = Rescan(set: [], browsing: browsing, in: BrowseSet(items: [.folder(self.folder)]), unlisted: nil,
                             shown: nil)
            XCTAssertFalse(rescan.comparedOnMainThread)
            XCTAssertFalse(set.comparedOnMainThread)
            made.fulfill()
        }
        wait(for: [made], timeout: 10)
    }
}
