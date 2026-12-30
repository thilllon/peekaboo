import os
import XCTest
@testable import PeekabooCore

/// Picks (the Finder tag "Pick"): reading them for a folder, keeping them current (`PickSet`), and copying them all
/// (`FileOperations.copyAll`), on temporary directories.
final class PicksTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-picks-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root.appendingPathComponent("shoot"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    @discardableResult
    private func make(_ relative: String, _ contents: String = "pixels") throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// Writes the tag attribute as Finder does (a binary plist of `"name\n<colour>"` strings, or bare names).
    private func tag(_ url: URL, _ entries: [String]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
        let written = data.withUnsafeBytes { setxattr(url.path, FileOperations.tagAttribute, $0.baseAddress, data.count, 0, 0) }
        guard written == 0 else { throw XCTSkip("volume does not store extended attributes") }
    }

    private func file(_ url: URL) -> ImageFile { FileOperations.imageFile(at: url) }

    private let pick = CullMarks(pick: true)

    /// The picks among `files`, as the folder-wide read finds them.
    private func picked(_ files: [ImageFile]) -> Set<URL> {
        Set(zip(files, FileOperations.marks(of: files, star: "★")).filter { $0.1.pick }.map { $0.0.url })
    }

    /// A read that found `picked` and nothing else.
    private func found(_ picked: [URL], listing: [ImageFile] = [], read: Int = 0) -> PicksRead {
        var marks = PickSet()
        for url in picked { marks.set(url, marks: pick) }
        return PicksRead(marks: marks, listing: listing, read: read)
    }

    // MARK: Reading

    func testAPickIsTheTagPickWhateverElseTheFileCarries() throws {
        let plain = try make("shoot/a.jpg")
        let picked = try make("shoot/b.jpg")
        let colouredAndRated = try make("shoot/c.jpg")
        let bare = try make("shoot/d.jpg")
        let lookalike = try make("shoot/e.jpg")
        let rejected = try make("shoot/f.jpg")
        try tag(picked, ["Pick\n0"])
        try tag(colouredAndRated, ["★★★\n0", "Green\n2", "Pick\n0"])
        try tag(bare, ["Pick"])
        try tag(lookalike, ["Picky\n0", "Pick up\n0"])
        try tag(rejected, ["Reject\n0"])
        // Hundreds of tags do not fit the first read's buffer.
        let crowded = try make("shoot/g.jpg")
        try tag(crowded, (0..<300).map { "Project \($0)\n0" } + ["Pick\n0"])

        XCTAssertFalse(FileOperations.isPicked(plain))
        XCTAssertTrue(FileOperations.isPicked(picked))
        XCTAssertTrue(FileOperations.isPicked(colouredAndRated))
        XCTAssertTrue(FileOperations.isPicked(bare))
        XCTAssertFalse(FileOperations.isPicked(lookalike))
        XCTAssertFalse(FileOperations.isPicked(rejected))
        XCTAssertTrue(FileOperations.isPicked(crowded))
        XCTAssertFalse(FileOperations.isPicked(root.appendingPathComponent("shoot/missing.jpg")))
        // What `meta.flag:pick` writes is read back as a pick, and the tag reader still sees every tag.
        try FileOperations().setTags(FileOperations.flag("pick", in: FileOperations.tags(of: plain)), of: plain)
        XCTAssertTrue(FileOperations.isPicked(plain))
        XCTAssertEqual(FileOperations.tags(of: crowded).names.count, 301)

        let all = [plain, picked, colouredAndRated, bare, lookalike, rejected, crowded].map(file)
        XCTAssertEqual(self.picked(all), Set([plain, picked, colouredAndRated, bare, crowded]))
        XCTAssertEqual(FileOperations.marks(of: [], star: "★"), [])
    }

    /// The cull counter's rejects and ratings come from the same attribute read as the picks: the tag "Reject", and a
    /// rating of 1–5 stars spelled with `[rating] star` or ★.
    func testTheReadFindsRejectsAndRatingsInTheSameAttribute() throws {
        let entries: [(String, [String], CullMarks)] = [
            ("a.jpg", [], CullMarks()),
            ("b.jpg", ["Reject\n0"], CullMarks(reject: true)),
            ("c.jpg", ["★★★\n0", "Green\n2"], CullMarks(rating: 3, labels: ColorLabels(number: 2))),
            ("d.jpg", ["Pick\n0", "★★★★★\n0"], CullMarks(pick: true, rating: 5)),
            ("e.jpg", ["**"], CullMarks(rating: 2)),              // the configured star, bare
            ("f.jpg", ["★★★★★★\n0"], CullMarks()),                // six stars: no rating
            ("g.jpg", ["Rejected\n0", "★*\n0", "★ 3\n0"], CullMarks()),  // lookalikes
            ("h.jpg", ["Reject", "★\n0", "★★\n0"], CullMarks(reject: true, rating: 1)),  // the first rating tag counts
        ]
        var files: [ImageFile] = []
        for (name, tags, _) in entries {
            let url = try make("shoot/\(name)")
            if !tags.isEmpty { try tag(url, tags) }
            files.append(file(url))
        }
        XCTAssertEqual(FileOperations.marks(of: files, star: "*"), entries.map(\.2))
        let read = FileOperations.readPicks(of: files, star: "*")
        XCTAssertEqual(read.picks, [files[3].url])
        XCTAssertEqual(read.marks.rejectCount, 2)
        XCTAssertEqual((0...6).map(read.marks.ratedCount(atLeast:)), [0, 4, 3, 2, 1, 1, 0])
        for (i, entry) in entries.enumerated() { XCTAssertEqual(read.marks.marks(of: files[i].url), entry.2, entry.0) }
        // What the actions write is read back the same way.
        let ops = FileOperations()
        try ops.setTags(FileOperations.rating(4, star: "*", in: FileOperations.flag("reject", in: FileOperations.tags(of: files[0].url))),
                        of: files[0].url)
        XCTAssertEqual(FileOperations.marks(of: [files[0]], star: "*"), [CullMarks(reject: true, rating: 4)])
        XCTAssertEqual(FileOperations.marks(ofTags: FileOperations.tags(of: files[0].url).names, star: "*"),
                       CullMarks(reject: true, rating: 4))

        // A new listing keeps what is known of the files it does not read again: their rejects and ratings too.
        let again = FileOperations.readPicks(of: files, previous: read.listing, known: read.marks, star: "*")
        XCTAssertEqual(again.read, 0)
        XCTAssertEqual(again.marks, read.marks)
    }

    /// A new listing of the folder reads only the files that are new or changed since the last read; the others keep
    /// what is known of them.
    func testANewListingReadsOnlyTheNewAndChangedFiles() throws {
        let a = try make("shoot/a.jpg"), b = try make("shoot/b.jpg"), c = try make("shoot/c.jpg")
        try tag(b, ["Pick\n0"])
        let first = FileOperations.readPicks(of: [a, b, c].map(file))
        XCTAssertEqual(first.picks, [b])
        XCTAssertEqual(first.read, 3)
        XCTAssertEqual(first.listing.map(\.url), [a, b, c])

        // c is tagged behind the viewer's back (a tag write changes neither size, date nor inode): it keeps what is
        // known of it. A new file d is read.
        try tag(c, ["Pick\n0"])
        let d = try make("shoot/d.jpg")
        try tag(d, ["Pick\n0"])
        let listing = [a, b, c, d].map(file)
        XCTAssertEqual(listing[2], first.listing[2])
        XCTAssertEqual(listing[2].modified, first.listing[2].modified, "a tag write changed the modification time")
        let second = FileOperations.readPicks(of: listing, previous: first.listing, known: first.marks)
        XCTAssertEqual(second.picks, [b, d])
        XCTAssertEqual(second.read, 1)

        // Another app saves b anew (a new file renamed over it, without its tags): b is read again and is no pick.
        let saved = try make("shoot/.saving-b.jpg", "b, edited")
        XCTAssertEqual(rename(saved.path, b.path), 0)
        let third = FileOperations.readPicks(of: [a, b, c, d].map(file), previous: second.listing, known: second.marks)
        XCTAssertEqual(third.picks, [d])
        XCTAssertEqual(third.read, 1)

        // A file the viewer moved away and that came back is read again (here: d, un-tagged meanwhile).
        try tag(d, [])
        let fourth = FileOperations.readPicks(of: [a, b, c, d].map(file), previous: third.listing, known: third.marks,
                                              unknown: [d])
        XCTAssertEqual(fourth.picks, [])
        XCTAssertEqual(fourth.read, 1)

        // A file renamed, whose marks have followed it, that cannot be found when it is read (a share that hung up).
        let e = root.appendingPathComponent("shoot/e.jpg"), away = root.appendingPathComponent("away.jpg")
        try tag(a, ["Pick\n0"])
        try fm.moveItem(at: a, to: e)
        let renamed = file(e)
        try fm.moveItem(at: e, to: away)
        var known = fourth.marks
        known.set(renamed, marks: CullMarks(pick: true))
        XCTAssertEqual(FileOperations.readPicks(of: [renamed], previous: fourth.listing, known: known).picks, [e])
        try fm.moveItem(at: away, to: e)
        try tag(e, [])
        XCTAssertEqual(FileOperations.readPicks(of: [renamed], previous: fourth.listing, known: known).picks, [])
    }

    /// A RAW that has marks becomes a pair as its JPEG comes (#131): the pair has them, and the JPEG's own tags are the RAW's. A
    /// JPEG that has tags keeps them, and one that was there before gets none (pairs turned on meanwhile).
    func testAPairKeepsTheMarksOfItsRAW() throws {
        let raws = try ["a", "b", "c", "d"].map { try make("shoot/\($0).CR3") }, c = try make("shoot/c.JPG")
        for raw in raws { try tag(raw, ["Pick\n0", "★★★\n0", "Red\n6"]) }
        let known = FileOperations.readPicks(of: raws.map(file) + [file(c)])
        XCTAssertEqual(known.picks, Set(raws))
        let a = try make("shoot/a.JPG"), b = try make("shoot/b.JPG")
        try tag(b, ["Reject\n0"])
        let pairs = zip([a, b, c], raws).map { file($0).with(companions: [$1.lastPathComponent]) }
        let read = FileOperations.readPicks(of: pairs + [file(raws[3])], previous: known.listing, known: known.marks)
        XCTAssertEqual(read.read, 2)
        XCTAssertEqual(read.given, [a])
        XCTAssertEqual(pairs.map { read.marks.marks(of: $0) },
                       [CullMarks(pick: true, rating: 3, labels: ColorLabels(number: 6)), CullMarks(reject: true), CullMarks()])
        XCTAssertEqual(FileOperations.tags(of: a), FileOperations.tags(of: raws[0]))
        XCTAssertEqual(read.picks, [a, raws[3]])
        // The tags of the photo on screen are read by themselves, maybe before it got any: that says nothing, a mark given does.
        for (meanwhile, after) in [(CullMarks(), CullMarks(pick: true, rating: 3, labels: ColorLabels(number: 6))),
                                   (CullMarks(rating: 1), CullMarks(rating: 1))] {
            var marks = known.marks
            marks.beginRead()
            marks.set(pairs[0], marks: meanwhile)
            marks.finishRead(read)
            XCTAssertEqual(marks.marks(of: pairs[0]), after)
        }
        // The JPEGs go, and come back without tags (written anew): the RAW has given its marks, and one that was in a pair, which
        // may have had others since, gives none.
        XCTAssertEqual(read.settled, [raws[0]])
        let alone = FileOperations.readPicks(of: raws.map(file), previous: read.listing, known: read.marks, settled: read.settled)
        XCTAssertEqual(alone.settled, Set(raws[..<3]))
        for (settled, given) in [(Set(), Set([a, b, c])), (alone.settled, Set())] {
            for jpeg in [a, b, c] {
                try fm.removeItem(at: jpeg)
                try Data("new".utf8).write(to: jpeg)
            }
            let back = FileOperations.readPicks(of: pairs, previous: alone.listing, known: alone.marks, settled: settled)
            XCTAssertEqual(back.given, given)
            XCTAssertEqual(back.picks, given)
        }
        // Opened again, nothing is known of the RAWs: their tags alone say nothing.
        XCTAssertEqual(FileOperations.readPicks(of: pairs).picks, [])
    }

    /// A file is looked for by its listed name right after a rename took that away, and the rename is told only then: not found
    /// is no file without tags (#264), though it is known by now where it is.
    func testAFileLookedForAsARenameTakesItKeepsWhatIsKnown() throws {
        let a = try make("shoot/a.jpg"), b = try make("shoot/b.jpg")
        let listing = [a, b].map(file), old = root.appendingPathComponent("shoot/old.jpg")
        try fm.moveItem(at: b, to: old)
        var known = PickSet()
        for file in listing { known.set(file, marks: CullMarks(pick: true, rating: 3)) }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let read = FileOperations.readPicks(of: listing, known: known) { url in
            asked.withLock { $0 += 1; return $0 } == 1 ? url : old
        }
        XCTAssertEqual(read.marks.marks(of: b), CullMarks(pick: true, rating: 3))
        XCTAssertEqual(read.marks.marks(of: a), CullMarks(), "it is there, and has no tags")
        XCTAssertEqual(read.picks, [b])
    }

    /// The tags of a file read again say nothing of the rating in the file itself (#108): it stays while the file is the same,
    /// and goes with another version of it. One a sidecar said is read there, or is gone with it.
    func testAFileReadAgainKeepsTheRatingInTheFile() throws {
        let a = try make("shoot/a.jpg"), b = try make("shoot/b.jpg"), c = try make("shoot/c.jpg")
        let before = [a, b, c].map(file)
        var known = PickSet()
        known.set(before[0], marks: CullMarks(pick: true, fileRating: 5))
        known.set(before[1], marks: CullMarks(fileRating: 4))
        known.set(before[2], marks: CullMarks().sidecarRating(3))
        try tag(a, ["Red\n6"])
        try Data("b, edited".utf8).write(to: b)
        let read = FileOperations.readPicks(of: [a, b, c].map(file), previous: before, known: known, unknown: [a, b, c],
                                            sidecars: true)
        XCTAssertEqual(read.read, 3)
        XCTAssertEqual([a, b, c].map { read.marks.marks(of: $0) },
                       [CullMarks(labels: ColorLabels(number: 6), fileRating: 5), CullMarks(), CullMarks()])
    }

    func testReadingFiveThousandFilesIsQuick() throws {
        var files: [ImageFile] = []
        for i in 0..<5000 {
            let url = root.appendingPathComponent(String(format: "shoot/IMG_%04d.JPG", i))
            fm.createFile(atPath: url.path, contents: nil)
            if i % 50 == 0 { try tag(url, ["Pick\n0"]) }
            files.append(ImageFile(url: url, name: url.lastPathComponent, byteSize: 0, modified: 0, fileID: 0))
        }
        _ = FileOperations.marks(of: files, star: "★")
        var times: [Double] = []
        var read = PicksRead(marks: PickSet(), listing: [], read: 0)
        for _ in 0..<3 {
            let started = Trace.now()
            read = FileOperations.readPicks(of: files)
            times.append(Trace.ms(since: started))
        }
        print(String(format: "picks of 5000 files: %.1f ms (best of 3), %d picks", times.min()!, read.picks.count))
        XCTAssertEqual(read.picks.count, 100)
        XCTAssertEqual(read.listing.count, 5000)
        // Generous for a loaded CI machine: the expectation is tens of milliseconds.
        XCTAssertLessThan(times.min()!, 2000)
    }

    // MARK: Keeping them current

    func testChangesDuringAReadKeepTheirState() {
        let a = URL(fileURLWithPath: "/shoot/a.jpg"), b = URL(fileURLWithPath: "/shoot/b.jpg")
        let c = URL(fileURLWithPath: "/shoot/c.jpg"), gone = URL(fileURLWithPath: "/shoot/gone.jpg")
        var picks = PickSet()
        picks.set(gone, marks: pick)
        XCTAssertFalse(picks.isReading)
        picks.beginRead()
        XCTAssertTrue(picks.isReading)
        // While the folder is read the user picks a and un-picks b (the read saw them before that). A pick of the set
        // before that the read did not find (it left the folder) is no pick any more. `set` returns the marks before.
        XCTAssertEqual(picks.set(a, marks: pick), CullMarks())
        XCTAssertEqual(picks.set(b, marks: CullMarks()), CullMarks())
        picks.finishRead(found([b, c], read: 3))
        XCTAssertEqual(picks.urls, [a, c])
        XCTAssertFalse(picks.isReading)
        XCTAssertEqual(picks.count, 2)
        // With no read in flight, a change is just applied.
        XCTAssertEqual(picks.set(b, marks: pick), CullMarks())
        XCTAssertEqual(picks.set(b, marks: pick), pick)
        XCTAssertEqual(picks.set(a, marks: CullMarks()), pick)
        XCTAssertEqual(picks.urls, [b, c])
    }

    /// The cull counter's counts follow every change in O(1): a reject, a rating changed or cleared, a file that leaves
    /// the set; a read in flight keeps the changes made meanwhile, ratings and rejects too.
    func testTheCountsFollowEveryChange() {
        let urls = (0..<6).map { URL(fileURLWithPath: "/shoot/\($0).jpg") }
        var marks = PickSet()
        marks.set(urls[0], marks: CullMarks(reject: true))
        marks.set(urls[1], marks: CullMarks(rating: 3))
        marks.set(urls[2], marks: CullMarks(pick: true, rating: 5))
        XCTAssertEqual(marks.rejectCount, 1)
        XCTAssertEqual(marks.ratedCount(atLeast: 3), 2)
        XCTAssertEqual(marks.ratedCount(atLeast: 4), 1)
        XCTAssertEqual(marks.count, 1)
        // Re-rated, rejected and un-picked, then cleared (the file left the set).
        XCTAssertEqual(marks.set(urls[1], marks: CullMarks(reject: true, rating: 1)), CullMarks(rating: 3))
        XCTAssertEqual(marks.rejectCount, 2)
        XCTAssertEqual(marks.ratedCount(atLeast: 3), 1)
        XCTAssertEqual(marks.ratedCount(atLeast: 1), 2)
        XCTAssertEqual(marks.set(urls[2], marks: CullMarks()), CullMarks(pick: true, rating: 5))
        XCTAssertEqual(marks.ratedCount(atLeast: 1), 1)
        XCTAssertEqual(marks.count, 0)
        XCTAssertEqual(marks.marks(of: urls[1]), CullMarks(reject: true, rating: 1))
        XCTAssertEqual(marks.marks(of: urls[2]), CullMarks())

        // A read lands with what the files said when it began; the user rejected 3 and rated 4 meanwhile, and cleared 0.
        marks.beginRead()
        marks.set(urls[3], marks: CullMarks(reject: true))
        marks.set(urls[4], marks: CullMarks(rating: 2))
        marks.set(urls[0], marks: CullMarks())
        var read = PickSet()
        read.set(urls[0], marks: CullMarks(reject: true))
        read.set(urls[1], marks: CullMarks(reject: true, rating: 1))
        read.set(urls[5], marks: CullMarks(rating: 4))
        marks.finishRead(PicksRead(marks: read, listing: [], read: 6))
        XCTAssertEqual(urls.map(marks.marks(of:)), [CullMarks(), CullMarks(reject: true, rating: 1), CullMarks(),
                                                    CullMarks(reject: true), CullMarks(rating: 2), CullMarks(rating: 4)])
        XCTAssertEqual(marks.rejectCount, 2)
        XCTAssertEqual((1...5).map(marks.ratedCount(atLeast:)), [3, 2, 1, 1, 0])
    }

    func testTheViewIsThePicksInOrderPlusThePhotoOnScreen() {
        let files = (0..<6).map { ImageFile(url: URL(fileURLWithPath: "/shoot/\($0).jpg"), name: "\($0).jpg", byteSize: 1,
                                            modified: 1, fileID: UInt64($0)) }
        var picks = PickSet()
        for i in [4, 1] { picks.set(files[i].url, marks: pick) }
        XCTAssertEqual(picks.filter(files).map(\.name), ["1.jpg", "4.jpg"])
        XCTAssertEqual(picks.filter(files, keeping: files[2]).map(\.name), ["1.jpg", "2.jpg", "4.jpg"])
        XCTAssertEqual(picks.filter(files, keeping: files[4]).map(\.name), ["1.jpg", "4.jpg"])
        XCTAssertTrue(picks.contains(files[4]))
        XCTAssertFalse(picks.contains(files[2]))

        // Through a lookup of each pick's position (the pipeline's), the same view, with the photo on screen's place in
        // it; one the lookup misses (a pick the listing no longer has, a lookup of another list) falls back to the walk.
        let index = { (url: URL, name: String) in files.firstIndex { $0.url == url && $0.name == name } }
        XCTAssertEqual(picks.subset(of: files, keeping: files[2], index: index).files, picks.filter(files, keeping: files[2]))
        XCTAssertEqual(picks.subset(of: files, keeping: files[2], index: index).kept, 1)
        XCTAssertEqual(picks.subset(of: files, keeping: files[2]).kept, 1)
        XCTAssertEqual(picks.subset(of: files, keeping: files[4], index: index),
                       PickSet.Subset(files: [files[1], files[4]], kept: 1))
        XCTAssertEqual(picks.subset(of: files, keeping: nil, index: { _, _ in 0 }).files.map(\.name), ["1.jpg", "4.jpg"])
        picks.set(URL(fileURLWithPath: "/shoot/gone.jpg"), marks: pick)
        XCTAssertEqual(picks.subset(of: files, keeping: files[0], index: index),
                       PickSet.Subset(files: [files[0], files[1], files[4]], kept: 0))
    }

    /// The pipeline restamps a file of the view that changed on disk: leaving the view puts the newer stamp back.
    func testTheViewGoesBackIntoTheFolderWithItsNewerStamps() {
        func file(_ name: String, _ size: Int64, id: UInt64 = 1, at folder: String = "/shoot") -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "\(folder)/\(name)"), name: name, byteSize: size, modified: 1, fileID: id)
        }
        var all = ["a", "b", "c", "d", "e"].map { file("\($0).jpg", 1) }
        // Written, and saved as a new file of the same size and date.
        let view = [file("b.jpg", 1), file("d.jpg", 2), file("e.jpg", 1, id: 7)]
        XCTAssertEqual(PickSet.merge(view, into: &all), [1, 3, 4])
        XCTAssertEqual(all.map(\.byteSize), [1, 1, 1, 2, 1])
        XCTAssertEqual(all.map(\.fileID), [1, 1, 1, 1, 7])
        // A set opened from several folders can hold a name twice: the URL decides.
        var mixed = [file("x.jpg", 1, at: "/a"), file("x.jpg", 1, at: "/b"), file("y.jpg", 1, at: "/a")]
        XCTAssertEqual(PickSet.merge([file("x.jpg", 5, at: "/b")], into: &mixed), [1])
        XCTAssertEqual(mixed.map(\.byteSize), [1, 5, 1])
    }

    // MARK: Copying them all

    func testCopyingAllPicksNeverOverwritesAndSkipsWhatIsThere() throws {
        let a = try make("shoot/a.jpg", "a pixels"), b = try make("shoot/b.jpg", "b pixels")
        let c = try make("shoot/c.jpg", "c pixels")
        let selects = root.appendingPathComponent("selects")
        // Another photo named a.jpg is there already: it is never replaced.
        try make("selects/a.jpg", "another a")
        var progress: [Int] = []
        let first = FileOperations.copyAll([a, b, c], toFolder: selects) { progress.append($0) }
        XCTAssertEqual(progress, [1, 2, 3])
        XCTAssertEqual(first.copied, 2)
        XCTAssertEqual(first.renamed, 1)
        XCTAssertEqual(first.firstRenamed, "a 2.jpg")
        XCTAssertEqual(first.alreadyThere, 0)
        XCTAssertEqual(first.failures, [])
        func contents(_ name: String) -> String? {
            (try? Data(contentsOf: selects.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertEqual(contents("a.jpg"), "another a")
        XCTAssertEqual(contents("a 2.jpg"), "a pixels")
        XCTAssertEqual(contents("b.jpg"), "b pixels")
        XCTAssertEqual(contents("c.jpg"), "c pixels")
        XCTAssertTrue(fm.fileExists(atPath: a.path), "a copy leaves the original")

        // Again, with one more pick: only that one is copied (a's copy is found under its numbered name).
        let d = try make("shoot/d.jpg", "d pixels")
        let again = FileOperations.copyAll([a, b, c, d], toFolder: selects)
        XCTAssertEqual(again.copied, 1)
        XCTAssertEqual(again.renamed, 0)
        XCTAssertEqual(again.alreadyThere, 3)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: selects.path).sorted(),
                       ["a 2.jpg", "a.jpg", "b.jpg", "c.jpg", "d.jpg"])

        // A photo edited since it was copied is copied again, under a new name; the older copy stays.
        try Data("b edited".utf8).write(to: b)
        let edited = FileOperations.copyAll([b], toFolder: selects)
        XCTAssertEqual(edited.renamed, 1)
        XCTAssertEqual(contents("b.jpg"), "b pixels")
        XCTAssertEqual(contents("b 2.jpg"), "b edited")
    }

    /// What tells a copy made earlier on a volume that keeps file times coarser than APFS (HFS+, FAT, exFAT, SMB).
    func testACopyIsRecognisedAtTheTimePrecisionOfItsVolume() {
        func status(_ seconds: Int, _ nanoseconds: Int, type: mode_t = S_IFREG, size: off_t = 1000) -> stat {
            var st = stat()
            st.st_mode = type | 0o644
            st.st_size = size
            st.st_mtimespec = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
            return st
        }
        let source = status(1_795_630_876, 978_563_625)
        XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: source), .same, "APFS keeps nanoseconds")
        for (volume, kept) in [("HFS+", status(1_795_630_876, 0)), ("FAT", status(1_795_630_876, 0)),
                               ("FAT, rounded up", status(1_795_630_878, 0)), ("exFAT", status(1_795_630_876, 970_000_000)),
                               ("SMB", status(1_795_630_876, 978_563_600))] {
            XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: kept), .likely, volume)
        }
        // Another size or type, a time more than 2 s off, or a full-precision time that differs: another file.
        XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: status(1_795_630_876, 0, size: 999)), .different)
        XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: status(1_795_630_876, 0, type: S_IFLNK)), .different)
        XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: status(1_795_630_873, 0)), .different)
        XCTAssertEqual(FileOperations.copyMatch(source: source, candidate: status(1_795_630_876, 978_563_601)), .different)
        // A link is only ever the same, never likely.
        let link = status(1_795_630_876, 978_563_625, type: S_IFLNK)
        XCTAssertEqual(FileOperations.copyMatch(source: link, candidate: status(1_795_630_876, 0, type: S_IFLNK)), .different)
    }

    /// Copying again onto a volume that cut the copies' times (simulated here: the copies' times set to whole seconds)
    /// skips them once their contents match; another photo of the same name, size and time is copied, under a number.
    func testCopyingAgainOntoACoarseVolumeSkipsCopiesByTheirContents() throws {
        let photos = try (0..<3).map { try make("shoot/IMG_000\($0).jpg", String(repeating: "pixels \($0) ", count: 20_000)) }
        let card = root.appendingPathComponent("card")
        XCTAssertEqual(FileOperations.copyAll(photos, toFolder: card).copied, 3)
        /// The copy of `photo` gets the photo's modification time cut to the second, as HFS+ stores it.
        func cutTime(of photo: URL) {
            var st = stat()
            XCTAssertEqual(lstat(photo.path, &st), 0)
            var times = [st.st_atimespec, timespec(tv_sec: st.st_mtimespec.tv_sec, tv_nsec: 0)]
            XCTAssertEqual(utimensat(AT_FDCWD, card.appendingPathComponent(photo.lastPathComponent).path, &times, 0), 0)
        }
        for photo in photos { cutTime(of: photo) }
        // IMG_0001's copy is replaced by another photo of its name, size and time (another camera's, say).
        let impostor = card.appendingPathComponent("IMG_0001.jpg")
        var bytes = try Data(contentsOf: impostor)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: impostor)
        cutTime(of: photos[1])
        let again = FileOperations.copyAll(photos, toFolder: card)
        XCTAssertEqual(again.alreadyThere, 2)
        XCTAssertEqual(again.renamed, 1)
        XCTAssertEqual(again.firstRenamed, "IMG_0001 2.jpg")
        XCTAssertEqual(try Data(contentsOf: card.appendingPathComponent("IMG_0001 2.jpg")), try Data(contentsOf: photos[1]))
    }

    func testCopyingAllPicksReportsFailuresAndSkipsTheirOwnFolder() throws {
        let a = try make("shoot/a.jpg"), gone = root.appendingPathComponent("shoot/gone.jpg")
        let result = FileOperations.copyAll([a, gone], toFolder: root.appendingPathComponent("selects"))
        XCTAssertEqual(result.copied, 1)
        XCTAssertEqual(result.failures, ["gone.jpg is no longer there"])
        // The picks' own folder holds them already: nothing is duplicated there.
        let home = FileOperations.copyAll([a], toFolder: root.appendingPathComponent("shoot"))
        XCTAssertEqual(home.alreadyThere, 1)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("shoot").path), ["a.jpg"])
    }
}
