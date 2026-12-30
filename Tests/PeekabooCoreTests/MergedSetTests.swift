import XCTest
@testable import PeekabooCore

/// Folders merged into one timeline by capture time (#205, `[general] merge_folders`): the order, where a photo goes back
/// into it, the photo of another folder next to one, and the rescans of one folder of it.
final class MergedSetTests: XCTestCase {
    private let wedding = URL(fileURLWithPath: "/Volumes/Card/Wedding", isDirectory: true)

    /// `Wedding` (one export of its own), `Wedding/CamA`, `Wedding/CamB` and `Wedding/CamB/Late`.
    private var tree: BrowseSet {
        let root = FolderTree.Place(url: wedding, relative: "", depth: 0)
        let b = root.child("CamB")
        return BrowseSet(tree: [root, root.child("CamA"), b, b.child("Late")], rootPaths: ["/private/Volumes/Card/Wedding"],
                         spansFolders: true)
    }

    private func file(_ path: String, modified: Double = 1.7e9) -> ImageFile {
        let url = wedding.appendingPathComponent(path, isDirectory: false)
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: 100, modified: modified,
                         fileID: path.utf8.reduce(UInt64(7)) { ($0 &* 31 &+ UInt64($1)) % 1_000_003 })
    }

    /// `(path, camera, seconds)`, folder after folder in Finder order. Both cards name their files alike.
    private let shots: [(String, String?, Double?)] = [
        ("cover.jpg", nil, nil),
        ("CamA/IMG_1.jpg", "A", 0), ("CamA/IMG_2.jpg", "A", 10), ("CamA/IMG_3.jpg", "A", 20), ("CamA/IMG_10.jpg", "A", 10),
        ("CamA/note.png", nil, nil),
        ("CamB/IMG_1.jpg", "B", 5), ("CamB/IMG_2.jpg", "B", 10), ("CamB/IMG_3.jpg", "B", 15),
        ("CamB/Late/IMG_1.jpg", "A", 30),
    ]

    private var files: [ImageFile] { shots.map { file($0.0) } }

    private func times(_ files: [ImageFile]) -> CaptureTimes {
        var entries: [URL: CaptureIndex.Entry] = [:]
        for shot in shots {
            guard let file = files.first(where: { path($0) == shot.0 }) else { continue }
            entries[file.url] = CaptureIndex.Entry(
                stamp: FileStamp(file)!, metadata: CaptureMetadata(time: shot.2.map { CaptureTime(local: $0) }, camera: shot.1))
        }
        return CaptureTimes(index: CaptureIndex(entries: entries, isComplete: true))
    }

    private func path(_ file: ImageFile) -> String { String(file.url.path.dropFirst(wedding.path.count + 1)) }
    private func paths(_ files: [ImageFile]) -> [String] { files.map(path) }

    private let ascending = ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_10.jpg", "CamB/IMG_2.jpg",
                             "CamB/IMG_3.jpg", "CamA/IMG_3.jpg", "CamB/Late/IMG_1.jpg", "cover.jpg", "CamA/note.png"]

    override func setUp() {
        super.setUp()
        FolderScanner.order = .captured
        FolderScanner.captures = times(files)
    }

    override func tearDown() {
        FolderScanner.order = .name
        FolderScanner.captures = nil
        super.tearDown()
    }

    /// By capture time across the folders; the same moment in the order of the folders, then of their names; photos
    /// without a time after the others, folder after folder. Newest first is the reverse, those still last.
    func testTheFoldersMergeByCaptureTime() {
        let merged = tree.timeline(files)
        XCTAssertEqual(paths(merged.files), ascending)
        XCTAssertTrue(merged.spansItems)
        let newest = tree.timeline(files, order: .capturedDescending).files
        XCTAssertEqual(paths(newest), ascending.prefix(8).reversed() + ascending.suffix(2))
        // From any order, the same; and apart again, each folder's in the order it had.
        XCTAssertEqual(paths(tree.timeline(files.reversed()).files), ascending)
        XCTAssertEqual(paths(tree.apart(merged.files)),
                       ["cover.jpg", "CamA/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_10.jpg", "CamA/IMG_3.jpg", "CamA/note.png",
                        "CamB/IMG_1.jpg", "CamB/IMG_2.jpg", "CamB/IMG_3.jpg", "CamB/Late/IMG_1.jpg"])
        XCTAssertFalse(tree.timeline([file("CamA/IMG_1.jpg")]).spansItems)
        XCTAssertEqual(tree.timeline([]).files, [])
    }

    /// An undo puts any photo back where the merge had it, either way; a photo is found by its folder and its name, which
    /// both cards share, under the root's other path too.
    func testAPhotoGoesBackToItsPlaceInTheTimeline() {
        let set = tree.merged(true)
        for order in [FileOrder.captured, .capturedDescending] {
            let merged = set.timeline(files, order: order).files
            for (i, file) in merged.enumerated() {
                var without = merged
                without.remove(at: i)
                XCTAssertEqual(set.insertionIndex(for: file, in: without, order: order), i, "\(order) \(path(file))")
                XCTAssertEqual(set.index(of: file.url, in: merged), i, path(file))
                XCTAssertNil(set.index(of: file.url, in: without), path(file))
            }
        }
        let merged = set.timeline(files).files
        let real = URL(fileURLWithPath: "/private" + wedding.path + "/CamB/IMG_1.jpg", isDirectory: false)
        XCTAssertEqual(set.index(of: real, in: merged), 1)
        XCTAssertNil(set.insertionIndex(for: ImageFile(url: URL(fileURLWithPath: "/tmp/x.jpg"), name: "x.jpg", byteSize: 1,
                                                       modified: 1, fileID: 1), in: merged))
    }

    /// The nearest photo of another folder, after or before: a subfolder is another folder, and none is left past the last.
    func testTheNearestPhotoOfAnotherFolder() {
        let set = tree.merged(true)
        let merged = set.timeline(files).files
        XCTAssertEqual((0..<10).map { set.otherFolder(from: $0, forward: true, in: merged) }, [1, 2, 4, 4, 6, 6, 7, 8, 9, nil])
        XCTAssertEqual((0..<10).map { set.otherFolder(from: $0, forward: false, in: merged) }, [nil, 0, 1, 1, 3, 3, 5, 6, 7, 8])
        XCTAssertNil(set.otherFolder(from: 10, forward: true, in: merged))
        XCTAssertNil(set.otherFolder(from: 0, forward: true, in: []))
        // Among some of them.
        var some = PhotoSelection(size: 10)
        for photo in [0, 2, 5, 7] { some.toggle(photo) }
        for photo in [0, 2, 5, 7] {
            for forward in [true, false] {
                let near = [0, 2, 5, 7].filter { forward ? $0 > photo : $0 < photo }.sorted { forward == ($0 < $1) }
                XCTAssertEqual(set.otherFolder(from: photo, forward: forward, in: merged, among: PhotoSubset(some)),
                               near.first { merged[$0].url.deletingLastPathComponent() != merged[photo].url.deletingLastPathComponent() })
            }
        }
        // An image file opened on its own counts as its folder's, however its folder is spelled.
        let a = file("CamA/IMG_1.jpg"), b = file("CamA/IMG_2.jpg"), c = file("CamB/IMG_1.jpg")
        let link = ImageFile(url: URL(fileURLWithPath: "/private" + wedding.path + "/CamA/IMG_2.jpg"), name: "IMG_2.jpg", byteSize: 1,
                             modified: 1, fileID: 2)
        let several = BrowseSet(items: [.folder(a.url.deletingLastPathComponent()), .folder(c.url.deletingLastPathComponent())],
                                aliases: ["/private" + wedding.path + "/CamA": 0]).merged(true)
        XCTAssertEqual(several.otherFolder(from: 0, forward: true, in: [a, link, b, c]), 3)
    }

    /// Whether a folder of the tree, or one under it, holds images: a move's destination (#120).
    func testAFolderThatHoldsImages() {
        for set in [tree, tree.merged(true)] {
            let all = set.isMerged ? set.timeline(files).files : files
            XCTAssertTrue(set.holdsImages(under: 3, in: all))
            let without = all.filter { !path($0).hasPrefix("CamB/IMG") }
            XCTAssertTrue(set.holdsImages(under: 2, in: without), "its subfolder does")
            XCTAssertFalse(set.holdsImages(under: 2, in: without.filter { !path($0).contains("Late") }))
        }
    }

    /// The first merge lists nothing and says that the set is one timeline; done again it changes nothing; ending it lays
    /// the folders one after another again.
    func testMergingAndTakingApartWithoutAListing() throws {
        let shown = file("CamB/IMG_3.jpg")
        let first = Rescan(set: [], browsing: files, in: tree, unlisted: nil, shown: shown, merges: true)
        guard case .changed(let merged, let place) = first.outcome else { return XCTFail("not merged") }
        XCTAssertEqual(paths(merged), ascending)
        XCTAssertEqual(place, 5)
        let set = try XCTUnwrap(first.set)
        XCTAssertTrue(set.isMerged)
        XCTAssertTrue(set.spansFolders)
        let again = Rescan(set: [], browsing: merged, in: set, unlisted: nil, shown: shown, merges: true)
        XCTAssertEqual(again.outcome, .unchanged)
        XCTAssertFalse(again.holdsFiles)
        let apart = Rescan(set: [], browsing: merged, in: set, unlisted: nil, shown: shown)
        guard case .changed(let laid, _) = apart.outcome else { return XCTFail("still merged") }
        XCTAssertEqual(paths(laid), paths(tree.apart(merged)))
        XCTAssertEqual(apart.set?.isMerged, false)
    }

    /// A rescan of one folder of a merged set: its new photo and the one that left it, the others as they were. A new photo
    /// follows the others until its time is read. A listing that says nothing new changes nothing, whatever the order the
    /// folder lists in.
    func testARescanOfOneFolderOfAMergedSet() {
        let set = tree.merged(true)
        let merged = set.timeline(files).files
        let b = files.filter { path($0).hasPrefix("CamB/IMG") }
        let same = Rescan(set: [(2, .success(b.reversed()))], browsing: merged, in: set, unlisted: nil, shown: merged[4],
                          merges: true)
        XCTAssertEqual(same.outcome, .unchanged)
        let new = file("CamB/IMG_4.jpg")
        let rescan = Rescan(set: [(2, .success([b[0], b[2], new]))], browsing: merged, in: set, unlisted: nil, shown: merged[5],
                            merges: true)
        guard case .changed(let files, let shown) = rescan.outcome else { return XCTFail("nothing changed") }
        XCTAssertEqual(paths(files), ascending.filter { $0 != "CamB/IMG_2.jpg" } + ["CamB/IMG_4.jpg"])
        XCTAssertEqual(shown, 4)
        XCTAssertEqual(rescan.replaced, [2])
        XCTAssertNil(rescan.set)
        // An opened file its folder's listing leaves out stays at its place, and leaves with `withoutUnlisted`.
        let kept = Rescan(set: [(2, .success([b[0], b[2]]))], browsing: merged, in: set, unlisted: b[1], shown: b[1], merges: true)
        XCTAssertEqual(kept.outcome, .unchanged)
        XCTAssertFalse(kept.listsUnlisted)
        guard case .changed(let without, _)? = kept.withoutUnlisted else { return XCTFail("it never leaves") }
        XCTAssertEqual(paths(without), ascending.filter { $0 != "CamB/IMG_2.jpg" })
    }

    /// A merged tree whose folder gained or lost a subfolder is merged again, over its folders as they are now.
    func testATreeRegrownStaysMerged() throws {
        let set = tree.merged(true)
        let merged = set.timeline(files).files
        let b = files.filter { path($0).hasPrefix("CamB/IMG") }
        let regrown = try XCTUnwrap(FolderTree.regrown(
            set, listed: [(2, .success(FolderTree.Listing(files: b, subfolders: [])))], browsing: merged, skips: FolderTree.Skips()))
        XCTAssertEqual(regrown.set.items.count, 3, "Late went")
        let rescan = Rescan(tree: regrown, browsing: merged, unlisted: nil, shown: merged[6], merges: true)
        guard case .changed(let files, let shown) = rescan.outcome else { return XCTFail("nothing changed") }
        XCTAssertEqual(paths(files), ascending.filter { !$0.contains("Late") })
        XCTAssertEqual(shown, 6)
        XCTAssertEqual(rescan.set?.isMerged, true)
    }

    /// Files opened on their own join the timeline of the set opened with them.
    func testFilesOpenedOnTheirOwnMergeToo() {
        let items: [BrowseSet.Item] = [.file(file("CamB/IMG_3.jpg").url), .folder(wedding.appendingPathComponent("CamA")),
                                       .file(file("CamB/IMG_1.jpg").url)]
        let set = BrowseSet(items: items)
        let files = [file("CamB/IMG_3.jpg")] + self.files.filter { path($0).hasPrefix("CamA/") } + [file("CamB/IMG_1.jpg")]
        let merged = set.timeline(files)
        XCTAssertEqual(paths(merged.files), ["CamA/IMG_1.jpg", "CamB/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_10.jpg",
                                             "CamB/IMG_3.jpg", "CamA/IMG_3.jpg", "CamA/note.png"])
        XCTAssertEqual(set.merged(true).insertionIndex(for: file("CamB/IMG_3.jpg"),
                                                       in: merged.files.filter { path($0) != "CamB/IMG_3.jpg" }), 4)
        XCTAssertEqual(paths(set.apart(merged.files)).first, "CamB/IMG_3.jpg")
    }

    /// The app renamed two photos of a merged set (#125), one of a folder and one opened on its own: the listing that
    /// follows finds both at their places under their new names, by the times that followed them.
    func testRenamedPhotosKeepTheirPlacesInAMergedSet() {
        let folder = wedding.appendingPathComponent("CamA")
        let own = file("CamB/IMG_3.jpg"), inFolder = self.files.filter { path($0).hasPrefix("CamA/") }
        let set = BrowseSet(items: [.file(own.url), .folder(folder)]).merged(true)
        let files = set.timeline([own] + inFolder).files
        XCTAssertEqual(paths(files), ["CamA/IMG_1.jpg", "CamA/IMG_2.jpg", "CamA/IMG_10.jpg", "CamB/IMG_3.jpg", "CamA/IMG_3.jpg",
                                      "CamA/note.png"])
        func to(_ path: String) -> URL { wedding.appendingPathComponent(path, isDirectory: false) }
        let renames = [own.url: to("CamB/zed.jpg"), file("CamA/IMG_1.jpg").url: to("CamA/yak.jpg")]
        FolderScanner.captures = FolderScanner.captures?.following(Dictionary(uniqueKeysWithValues: renames.map { ($1, $0) }))
        // As the viewer lists it (`rescanSet`): the set and its files under the new names first.
        let (following, renamed) = set.following(renames)
        XCTAssertEqual(renamed, [0])
        XCTAssertTrue(following.isMerged)
        let now = own.following(renames), listing = FolderScanner.order.sort(inFolder.map { $0.following(renames) })
        let rescan = Rescan(set: [(0, .success([now])), (1, .success(listing))], browsing: Rescan.kept(files, renames),
                            in: following, unlisted: nil, shown: now, renamed: true, always: true, merges: true)
        guard case .changed(let listed, let shown) = rescan.outcome else { return XCTFail("\(rescan.outcome)") }
        XCTAssertEqual(paths(listed), ["CamA/yak.jpg", "CamA/IMG_2.jpg", "CamA/IMG_10.jpg", "CamB/zed.jpg", "CamA/IMG_3.jpg",
                                       "CamA/note.png"])
        XCTAssertEqual(shown, 3)
        XCTAssertEqual(rescan.set?.isMerged, true)
        XCTAssertEqual(rescan.set?.item(of: to("CamB/zed.jpg")), 0)
        XCTAssertNil(rescan.set?.item(of: own.url))
    }
}
