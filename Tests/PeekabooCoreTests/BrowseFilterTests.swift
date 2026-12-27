import XCTest
@testable import PeekabooCore

/// The filter (#98): an AND of a flag, a rating and colours, evaluated from the marks the folder-wide tag read finds
/// (`PickSet`), the colours of the tags included; the set it keeps, found through the pipeline's lookup or by a walk.
final class BrowseFilterTests: XCTestCase {
    private let red = ColorLabels(color: "red")!, yellow = ColorLabels(color: "yellow")!, blue = ColorLabels(color: "blue")!

    /// One file of each kind of marks, by name.
    private let kinds: [(name: String, marks: CullMarks)] = [
        ("plain", CullMarks()),
        ("pick", CullMarks(pick: true)),
        ("reject", CullMarks(reject: true)),
        ("three", CullMarks(rating: 3)),
        ("five-pick", CullMarks(pick: true, rating: 5)),
        ("one-reject", CullMarks(reject: true, rating: 1)),
        ("yellow", CullMarks(labels: ColorLabels(number: 5))),
        ("yellow-four", CullMarks(rating: 4, labels: ColorLabels(number: 5))),
        ("red-pick", CullMarks(pick: true, labels: ColorLabels(number: 6))),
        ("red-yellow-reject", CullMarks(reject: true, labels: [ColorLabels(number: 6), ColorLabels(number: 5)])),
    ]

    private func kept(_ filter: BrowseFilter) -> [String] { kinds.filter { filter.matches($0.marks) }.map(\.name) }

    // MARK: Criteria

    func testEachCriterionKeepsItsPhotos() {
        XCTAssertEqual(kept(BrowseFilter()), kinds.map(\.name), "no criterion: every photo")
        XCTAssertEqual(kept(.picks), ["pick", "five-pick", "red-pick"])
        XCTAssertEqual(kept(BrowseFilter(flag: .unflagged)), ["plain", "three", "yellow", "yellow-four"])
        XCTAssertEqual(kept(BrowseFilter(flag: .rejects)), ["reject", "one-reject", "red-yellow-reject"])
        XCTAssertEqual(kept(BrowseFilter(flag: .noRejects)),
                       ["plain", "pick", "three", "five-pick", "yellow", "yellow-four", "red-pick"])
        XCTAssertEqual(kept(BrowseFilter(rating: .atLeast(3))), ["three", "five-pick", "yellow-four"])
        XCTAssertEqual(kept(BrowseFilter(rating: .atLeast(5))), ["five-pick"])
        XCTAssertEqual(kept(BrowseFilter(rating: .atLeast(1))), ["three", "five-pick", "one-reject", "yellow-four"])
        XCTAssertEqual(kept(BrowseFilter(rating: .unrated)),
                       ["plain", "pick", "reject", "yellow", "red-pick", "red-yellow-reject"])
        XCTAssertEqual(kept(BrowseFilter(labels: yellow)), ["yellow", "yellow-four", "red-yellow-reject"])
        XCTAssertEqual(kept(BrowseFilter(labels: red)), ["red-pick", "red-yellow-reject"])
        XCTAssertEqual(kept(BrowseFilter(labels: blue)), [])
        XCTAssertEqual(kept(BrowseFilter(labels: [red, blue])), ["red-pick", "red-yellow-reject"], "any of the colours")
    }

    /// The criteria together: a photo must meet each of them.
    func testTheCriteriaCombineAsAnAnd() {
        XCTAssertEqual(kept(BrowseFilter(flag: .noRejects, labels: yellow)), ["yellow", "yellow-four"])
        XCTAssertEqual(kept(BrowseFilter(flag: .picks, labels: [red, yellow])), ["red-pick"])
        XCTAssertEqual(kept(BrowseFilter(rating: .atLeast(3), labels: yellow)), ["yellow-four"])
        XCTAssertEqual(kept(BrowseFilter(flag: .unflagged, rating: .unrated)), ["plain", "yellow"])
        XCTAssertEqual(kept(BrowseFilter(flag: .picks, rating: .atLeast(4))), ["five-pick"])
        XCTAssertEqual(kept(BrowseFilter(flag: .rejects, rating: .unrated, labels: red)), ["red-yellow-reject"])
        XCTAssertEqual(kept(BrowseFilter(flag: .picks, rating: .unrated, labels: yellow)), [])
    }

    /// A list of criteria, as a command of another app names them (#134), makes one filter; one that means none is nil,
    /// never every photo: nothing, an unknown one, two flags or a criterion twice (`toggling` turns the first off again).
    func testCriteriaMakeAFilter() {
        XCTAssertEqual(BrowseFilter(criteria: "picks"), .picks)
        XCTAssertEqual(BrowseFilter(criteria: "rating:4,label:red"), BrowseFilter(rating: .atLeast(4), labels: red))
        XCTAssertEqual(BrowseFilter(criteria: " no_rejects , label:red, label:yellow "),
                       BrowseFilter(flag: .noRejects, labels: [red, yellow]))
        XCTAssertEqual(BrowseFilter(criteria: "unrated"), BrowseFilter(rating: .unrated))
        XCTAssertEqual(BrowseFilter(criteria: "picks,label:red,picks,label:red"), BrowseFilter(flag: .picks, labels: red),
                       "twice is once")
        for criteria in ["", " ", ",", "picks,", ",picks", "picks, ", "picks,,label:red", "pick", "none", "same", "rating:6",
                         "label:pink", "picks,rejects", "rating:3,rating:4", "picks;label:red"] {
            XCTAssertNil(BrowseFilter(criteria: criteria), "\"\(criteria)\"")
        }
    }

    /// The HUD's and the toasts' names: flag, rating, colours (in Finder's order).
    func testTheNamesSayWhatTheFilterKeeps() {
        XCTAssertEqual(BrowseFilter.picks.name, "Picks")
        XCTAssertEqual(BrowseFilter(labels: yellow).name, "Yellow")
        XCTAssertEqual(BrowseFilter(labels: [yellow, red]).name, "Red or Yellow")
        XCTAssertEqual(BrowseFilter(rating: .atLeast(3)).name, "★3+")
        XCTAssertEqual(BrowseFilter(flag: .noRejects).name, "Not rejected")
        XCTAssertEqual(BrowseFilter(flag: .unflagged, rating: .unrated, labels: blue).name, "Unflagged, Unrated, Blue")
        XCTAssertEqual(BrowseFilter(flag: .rejects, rating: .atLeast(5)).name, "Rejects, ★5+")
        XCTAssertTrue(BrowseFilter().isEmpty)
        XCTAssertFalse(BrowseFilter(labels: blue).isEmpty)
    }

    /// `view.filter:<criterion>`: a flag or a rating replaces the one there is, or turns it off when it is the same; a
    /// colour joins the colours or leaves them; the check marks follow.
    func testACriterionTurnsOnAndOff() throws {
        var filter = BrowseFilter()
        for criterion in Action.filters + ["picks"] where !["same", "none"].contains(criterion) {
            let on = try XCTUnwrap(filter.toggling(criterion), criterion)
            XCTAssertTrue(on.includes(criterion), criterion)
            XCTAssertEqual(on.toggling(criterion), filter, "\(criterion) turns off again")
        }
        filter = try XCTUnwrap(filter.toggling("picks"))
        XCTAssertEqual(filter, .picks)
        filter = try XCTUnwrap(filter.toggling("rejects"))
        XCTAssertEqual(filter, BrowseFilter(flag: .rejects), "one flag at a time")
        filter = try XCTUnwrap(filter.toggling("rating:2")?.toggling("rating:4"))
        XCTAssertEqual(filter, BrowseFilter(flag: .rejects, rating: .atLeast(4)), "one rating at a time")
        filter = try XCTUnwrap(filter.toggling("label:red")?.toggling("label:gray"))
        XCTAssertEqual(filter.labels, [red, ColorLabels(number: 1)])
        XCTAssertTrue(filter.includes("label:red") && filter.includes("label:gray") && filter.includes("rating:4"))
        XCTAssertFalse(filter.includes("label:blue") || filter.includes("rating:2") || filter.includes("picks"))
        filter = try XCTUnwrap(filter.toggling("label:red")?.toggling("unrated"))
        XCTAssertEqual(filter, BrowseFilter(flag: .rejects, rating: .unrated, labels: ColorLabels(number: 1)))
        for other in ["same", "none", "label:none", "label:pink", "rating:0", "rating:6", "maybe", ""] {
            XCTAssertNil(filter.toggling(other), other)
            XCTAssertFalse(filter.includes(other), other)
        }
    }

    /// The quick key's filter: the photo's colours, else its flag.
    func testTheSameFilterIsThePhotosColoursElseItsFlag() {
        XCTAssertEqual(BrowseFilter.same(as: CullMarks(pick: true, labels: yellow)), BrowseFilter(labels: yellow))
        XCTAssertEqual(BrowseFilter.same(as: CullMarks(rating: 2, labels: [red, yellow])), BrowseFilter(labels: [red, yellow]))
        XCTAssertEqual(BrowseFilter.same(as: CullMarks(pick: true, rating: 4)), .picks)
        XCTAssertEqual(BrowseFilter.same(as: CullMarks(reject: true)), BrowseFilter(flag: .rejects))
        XCTAssertEqual(BrowseFilter.same(as: CullMarks(rating: 3)), BrowseFilter(flag: .unflagged))
        XCTAssertEqual(BrowseFilter.same(as: CullMarks()), BrowseFilter(flag: .unflagged))
    }

    func testColoursAreFindersLabelNumbers() {
        XCTAssertEqual((0...8).map { ColorLabels(number: $0).rawValue }, [0, 2, 4, 8, 16, 32, 64, 128, 0])
        XCTAssertEqual(Action.labels.dropLast().map { ColorLabels(color: $0)?.rawValue },
                       [64, 128, 32, 4, 16, 8, 2], "red orange yellow green blue purple gray")
        XCTAssertNil(ColorLabels(color: "none"))
        XCTAssertNil(ColorLabels(color: "pink"))
        XCTAssertEqual(ColorLabels(rawValue: 0xFF).colors, ["red", "orange", "yellow", "green", "blue", "purple", "gray"])
        XCTAssertEqual(MemoryLayout<CullMarks>.size, 16, "the marks of a file stay 16 bytes")
    }

    // MARK: The colours of the tags

    /// The folder-wide read finds the colours in the same attribute as the flags and ratings: a colour tag of Finder's,
    /// in any language, or any tag the user gave a colour; a bare name or an uncoloured tag has none. What `meta.label`
    /// writes reads back as its colour, through the folder read and through `tags(of:)` alike.
    func testTheReadFindsTheColoursOfTheTags() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-colours-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries: [(String, [String], CullMarks)] = [
            ("a.jpg", ["Red\n6"], CullMarks(labels: red)),
            ("b.jpg", ["Gelb\n5", "Pick\n0"], CullMarks(pick: true, labels: yellow)),
            ("c.jpg", ["Client\n4", "★★\n0"], CullMarks(rating: 2, labels: blue)),
            ("d.jpg", ["Red", "Pick\n0", "Yellow\n0"], CullMarks(pick: true)),
            ("e.jpg", ["Reject\n6", "Orange\n7", "Gray\n1"],
             CullMarks(reject: true, labels: [red, ColorLabels(number: 7), ColorLabels(number: 1)])),
            ("f.jpg", ["Pick\n8", "x\n10", "\n5", "5"], CullMarks(pick: true)),  // no colour 8 or 10, no name, bare
        ]
        var files: [ImageFile] = []
        for (name, tags, _) in entries {
            let url = folder.appendingPathComponent(name)
            try Data("pixels".utf8).write(to: url)
            let data = try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
            let written = data.withUnsafeBytes { setxattr(url.path, FileOperations.tagAttribute, $0.baseAddress, data.count, 0, 0) }
            guard written == 0 else { throw XCTSkip("volume does not store extended attributes") }
            files.append(FileOperations.imageFile(at: url))
        }
        XCTAssertEqual(FileOperations.marks(of: files, star: "★"), entries.map(\.2))
        let read = FileOperations.readPicks(of: files)
        for (i, entry) in entries.enumerated() { XCTAssertEqual(read.marks.marks(of: files[i].url), entry.2, entry.0) }
        XCTAssertEqual(FileOperations.color(ofEntry: "Red\n6"), red)
        XCTAssertEqual(FileOperations.color(ofEntry: "6"), [])

        // `meta.label` replaces the colour tag; the tags read back give the same marks as the folder read.
        let ops = FileOperations()
        let url = files[2].url
        try ops.setTags(FileOperations.label("yellow", in: FileOperations.tags(of: url)), of: url)
        let tags = FileOperations.tags(of: url)
        XCTAssertEqual(FileOperations.marks(of: tags, star: "★"), CullMarks(rating: 2, labels: [blue, yellow]),
                       "the client tag keeps its colour")
        XCTAssertEqual(FileOperations.marks(of: [files[2]], star: "★"), [FileOperations.marks(of: tags, star: "★")])
        try ops.setTags(FileOperations.label("none", in: FileOperations.tags(of: files[0].url)), of: files[0].url)
        XCTAssertEqual(FileOperations.marks(of: FileOperations.tags(of: files[0].url), star: "★"), CullMarks())
        XCTAssertEqual(FileOperations.marks(of: [files[0]], star: "★"), [CullMarks()])
    }

    /// A label set through `NSURLLabelNumberKey` (another app's, or one from an older system) is Finder's label number
    /// alone, in the Finder info, with no tag attribute; Finder and the HUD show it. Both reads count its colour, with
    /// those of the tags, and agree; a file with neither, or with only other attributes, has no marks, and one with
    /// more attribute names than the list's buffer holds is read whole.
    func testBothReadsCountTheColourOfFindersLabelNumber() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("peekaboo-labels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, label: Int = 0, tags: [String] = []) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data("pixels".utf8).write(to: url)
            if !tags.isEmpty {
                let data = try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
                let written = data.withUnsafeBytes {
                    setxattr(url.path, FileOperations.tagAttribute, $0.baseAddress, data.count, 0, 0)
                }
                guard written == 0 else { throw XCTSkip("volume does not store extended attributes") }
            }
            if label != 0 { try (url as NSURL).setResourceValue(label, forKey: .labelNumberKey) }
            return url
        }
        let entries: [(url: URL, marks: CullMarks)] = [
            (try write("a.jpg", label: 6), CullMarks(labels: red)),
            (try write("b.jpg", label: 5, tags: ["Pick\n0"]), CullMarks(pick: true, labels: yellow)),
            (try write("c.jpg", label: 6, tags: ["Yellow\n5", "★★★\n0"]), CullMarks(rating: 3, labels: [red, yellow])),
            (try write("d.jpg", tags: ["Blue\n4"]), CullMarks(labels: blue)),
            (try write("e.jpg"), CullMarks()),
        ]
        guard FileOperations.finderLabel(atPath: entries[0].url.path) == 6 else {
            throw XCTSkip("volume does not store Finder info")
        }
        // Cleared again: no Finder info is left.
        let cleared = try write("f.jpg", label: 6)
        try (cleared as NSURL).setResourceValue(0, forKey: .labelNumberKey)
        // More attribute names than the list's buffer holds (1,024 bytes): both attributes are read anyway.
        let crowded = try write("g.jpg", label: 4, tags: ["Reject\n0"])
        for k in 0..<40 {
            let name = "com.example.peekaboo-test-attribute-\(k)"
            XCTAssertEqual(setxattr(crowded.path, name, "x", 1, 0, 0), 0)
        }
        XCTAssertGreaterThan(listxattr(crowded.path, nil, 0, 0), 1024)
        let all = entries + [(cleared, CullMarks()), (crowded, CullMarks(reject: true, labels: blue))]
        let files = all.map { FileOperations.imageFile(at: $0.url) }
        XCTAssertEqual(FileOperations.marks(of: files, star: "★"), all.map(\.marks), "the folder-wide read")
        for entry in all {
            XCTAssertEqual(FileOperations.marks(of: FileOperations.tags(of: entry.url), star: "★"), entry.marks,
                           "the read of the photo on screen: \(entry.url.lastPathComponent)")
        }
        let read = FileOperations.readPicks(of: files)
        for (i, entry) in all.enumerated() {
            XCTAssertEqual(read.marks.marks(of: files[i]), entry.marks, entry.url.lastPathComponent)
        }
        XCTAssertTrue(try XCTUnwrap(FileOperations.tagAttributes(atPath: entries[4].url.path)) == (nil, 0))
        XCTAssertNil(FileOperations.tagAttributes(atPath: folder.appendingPathComponent("gone.jpg").path))
        // `meta.label` over a label number alone writes the tag and the number: both reads follow.
        let ops = FileOperations()
        try ops.setTags(FileOperations.label("green", in: FileOperations.tags(of: entries[0].url)), of: entries[0].url)
        let green = CullMarks(labels: ColorLabels(color: "green")!)
        XCTAssertEqual(FileOperations.marks(of: [files[0]], star: "★"), [green])
        XCTAssertEqual(FileOperations.marks(of: FileOperations.tags(of: entries[0].url), star: "★"), green)
        try ops.setTags(FileOperations.label("none", in: FileOperations.tags(of: entries[0].url)), of: entries[0].url)
        XCTAssertEqual(FileOperations.marks(of: [files[0]], star: "★"), [CullMarks()])
    }

    // MARK: The filtered set

    /// The set a filter keeps, in folder order, with the photo on screen: through the pipeline's lookup it is what a walk
    /// of the folder finds, for every filter, whether the filter keeps the unmarked photos (the marked ones it leaves out
    /// are looked up) or not (the marked ones it keeps are), and whether the photo on screen matches or not.
    func testTheFilteredSetIsTheSameThroughTheLookupAsByAWalk() {
        let files = (0..<40).map { ImageFile(url: URL(fileURLWithPath: "/shoot/\($0).jpg"), name: "\($0).jpg", byteSize: 1,
                                             modified: 1, fileID: UInt64($0)) }
        var marks = PickSet()
        // A third of the files marked, with each kind of marks in turn; the others unmarked.
        for i in stride(from: 1, to: 40, by: 3) { marks.set(files[i].url, marks: kinds[1 + (i / 3) % (kinds.count - 1)].marks) }
        var lookups = 0
        let index = { (url: URL, name: String) -> Int? in
            lookups += 1
            return files.firstIndex { $0.url == url && $0.name == name }
        }
        var filters: [BrowseFilter] = [.picks, BrowseFilter(flag: .unflagged), BrowseFilter(flag: .rejects),
                                       BrowseFilter(flag: .noRejects), BrowseFilter(rating: .atLeast(3)),
                                       BrowseFilter(rating: .unrated), BrowseFilter(labels: yellow),
                                       BrowseFilter(labels: [red, blue]), BrowseFilter(flag: .noRejects, labels: yellow),
                                       BrowseFilter(flag: .unflagged, rating: .unrated)]
        filters.append(BrowseFilter(flag: .picks, rating: .atLeast(4)))
        for filter in filters {
            for keeping in [nil, files[0], files[3], files[17], files[39]] {
                let walked = marks.subset(of: files, by: filter, keeping: keeping)
                lookups = 0
                let label = "\(filter.name), keeping \(keeping?.name ?? "none")"
                XCTAssertEqual(marks.subset(of: files, by: filter, keeping: keeping, index: index), walked, label)
                XCTAssertLessThanOrEqual(lookups, 15, "\(label): only marked files are looked up")
                XCTAssertGreaterThan(lookups, 0, label)
                XCTAssertEqual(walked.files, files.filter { filter.matches(marks.marks(of: $0)) || $0 == keeping }, label)
                XCTAssertEqual(walked.kept, keeping.flatMap { walked.files.firstIndex(of: $0) }, label)
                XCTAssertEqual(marks.filter(files, by: filter, keeping: keeping), walked.files)
            }
        }
        // A marked file the lookup does not find (one the listing no longer has) falls back to the walk.
        marks.set(URL(fileURLWithPath: "/shoot/gone.jpg"), marks: CullMarks(labels: yellow))
        for filter in [BrowseFilter(labels: yellow), BrowseFilter(flag: .unflagged, labels: yellow), BrowseFilter(rating: .unrated)] {
            XCTAssertEqual(marks.subset(of: files, by: filter, keeping: files[2], index: index),
                           marks.subset(of: files, by: filter, keeping: files[2]), filter.name)
        }
        // So does a photo on screen the lookup does not find (a lookup of another list).
        XCTAssertEqual(marks.subset(of: files, by: BrowseFilter(labels: yellow), keeping: files[2], index: { _, _ in nil }),
                       marks.subset(of: files, by: BrowseFilter(labels: yellow), keeping: files[2]))
        // Past half the folder marked, the folder is walked: only the photo on screen is looked up.
        for file in files { marks.set(file, marks: CullMarks(rating: 2)) }
        lookups = 0
        XCTAssertEqual(marks.subset(of: files, by: BrowseFilter(rating: .atLeast(2)), keeping: files[7], index: index),
                       PickSet.Subset(files: files, kept: 7))
        XCTAssertEqual(lookups, 1)
        XCTAssertTrue(marks.matches(files[5], BrowseFilter(rating: .atLeast(2))))
        XCTAssertFalse(marks.matches(files[5], .picks))
    }

    /// Several folders open together can hold a name twice: each file keeps its own marks, found by its URL, through
    /// every change, a read and the filtered set alike.
    func testFilesOfTheSameNameKeepTheirOwnMarks() {
        func file(_ folder: String, _ name: String) -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "/\(folder)/\(name)"), name: name, byteSize: 1, modified: 1, fileID: 0)
        }
        let a = file("Trip", "IMG_1.jpg"), b = file("Home", "IMG_1.jpg"), c = file("Work", "IMG_1.jpg")
        let other = file("Trip", "IMG_2.jpg")
        let files = [a, other, b, c]
        var marks = PickSet()
        marks.set(a, marks: CullMarks(pick: true))
        marks.set(b, marks: CullMarks(labels: yellow))
        marks.set(c.url, marks: CullMarks(reject: true))
        XCTAssertEqual(files.map(marks.marks(of:)), [CullMarks(pick: true), CullMarks(), CullMarks(labels: yellow),
                                                     CullMarks(reject: true)])
        XCTAssertEqual(marks.marks(of: b.url), CullMarks(labels: yellow))
        // The first file of the name leaves; the others keep theirs, and it comes back.
        marks.set(a, marks: CullMarks())
        XCTAssertEqual(files.map(marks.marks(of:)), [CullMarks(), CullMarks(), CullMarks(labels: yellow), CullMarks(reject: true)])
        marks.set(a, marks: CullMarks(rating: 4))
        marks.set(c, marks: CullMarks())
        XCTAssertEqual(files.map(marks.marks(of:)), [CullMarks(rating: 4), CullMarks(), CullMarks(labels: yellow), CullMarks()])
        XCTAssertEqual(marks.count, 0)
        XCTAssertEqual(marks.ratedCount(atLeast: 4), 1)
        let index = { (url: URL, name: String) in files.firstIndex { $0.url == url && $0.name == name } }
        for filter in [BrowseFilter(labels: yellow), BrowseFilter(rating: .unrated), BrowseFilter(rating: .atLeast(4))] {
            let walked = marks.subset(of: files, by: filter, keeping: other)
            XCTAssertEqual(marks.subset(of: files, by: filter, keeping: other, index: index), walked, filter.name)
            XCTAssertEqual(walked.files, files.filter { filter.matches(marks.marks(of: $0)) || $0 == other }, filter.name)
        }
        // A read of the three, and a change made while it ran.
        marks.beginRead()
        marks.set(b, marks: CullMarks(pick: true))
        let read = FileOperations.readPicks(of: [])
        XCTAssertTrue(read.marks.isEmpty)
        var found = PickSet()
        found.set(a, marks: CullMarks(labels: yellow))
        found.set(c, marks: CullMarks(labels: yellow))
        marks.finishRead(PicksRead(marks: found, listing: files, read: 4))
        XCTAssertEqual(files.map(marks.marks(of:)), [CullMarks(labels: yellow), CullMarks(), CullMarks(pick: true),
                                                     CullMarks(labels: yellow)])
        XCTAssertEqual(marks.urls, [b.url])
    }
}
