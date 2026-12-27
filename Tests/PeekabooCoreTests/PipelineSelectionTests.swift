import XCTest
@testable import PeekabooCore

/// `ImagePipeline.selection` (#115) as the browsing set changes: what is selected later goes to the Trash together, so it is
/// the photos the user picked, or fewer of them, never another one.
final class PipelineSelectionTests: PipelineTestCase {
    private func file(_ path: String, id: UInt64, size: Int64 = 1000, modified: Double = 1) -> ImageFile {
        let url = URL(fileURLWithPath: "/peekaboo-test/\(path)")
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: size, modified: modified, fileID: id)
    }

    private func selected(_ pipeline: ImagePipeline) -> [ImageFile] {
        var files: [ImageFile] = []
        pipeline.selection.forEach { files.append(pipeline.files[$0]) }
        return files
    }

    private func select(_ files: [ImageFile], in pipeline: ImagePipeline, line: UInt = #line) {
        pipeline.selection.clear()
        for file in files {
            guard let i = pipeline.index(of: file.url) else { return XCTFail("\(file.name) is not in the set", line: line) }
            pipeline.selection.toggle(i)
        }
    }

    /// A pipeline that shows `files` with `picked` selected.
    private func pipeline(_ files: [ImageFile], selecting picked: [ImageFile]) -> ImagePipeline {
        let pipeline = makePipeline(FakeDecoder())
        pipeline.setFiles(files, index: 0)
        select(picked, in: pipeline)
        return pipeline
    }

    /// Everything a folder does to a set without touching the photos selected: files come and go, another sort order, the
    /// slideshow's shuffle and its way back, a filter and its end, a photo that leaves in place, more folders.
    func testTheSamePhotosStaySelectedAsTheSetChanges() {
        let files = makeFiles(150), picked = [0, 3, 63, 64, 65, 128, 149].map { files[$0] }
        let pipeline = pipeline(files, selecting: picked)

        var next = files.enumerated().filter { $0.offset % 7 != 1 }.map(\.element)  // 64 and 1 more of every seven are gone
        XCTAssertFalse(next.contains(files[64]))
        let kept = picked.filter { $0 != files[64] }
        next.insert(contentsOf: (0..<70).map { file("new\($0).jpg", id: UInt64(1000 + $0)) }, at: 2)
        pipeline.setFiles(next, index: 5, keepingDirection: true)
        XCTAssertEqual(selected(pipeline), kept, "after a rescan")

        pipeline.setFiles(next.reversed(), index: 5)
        XCTAssertEqual(selected(pipeline), kept.reversed(), "after another sort order")

        var random = SplitMix(state: 7)
        let shuffled = ShuffledSet(pipeline.files, first: 9, using: &random)
        XCTAssertTrue(pipeline.permute(shuffled.order))
        XCTAssertEqual(Set(selected(pipeline)), Set(kept), "shuffled")
        XCTAssertNotEqual(selected(pipeline), kept.reversed())
        XCTAssertTrue(pipeline.permute(shuffled.unshuffling(pipeline.files)!))
        XCTAssertEqual(selected(pipeline), kept.reversed(), "in order again")

        // A filter keeps some of them: the others leave the selection for good.
        let view = next.filter { $0 == files[3] || $0 == files[128] || $0.name.hasPrefix("new") }
        pipeline.setFiles(view, index: 0)
        XCTAssertEqual(selected(pipeline), [files[3], files[128]], "filtered")
        pipeline.setFiles(next, index: 0)
        XCTAssertEqual(selected(pipeline), [files[3], files[128]], "the filter is off again")

        // In place: one before them, one of them, one between.
        select([files[3], files[65], files[128]], in: pipeline)
        for gone in [next[2], files[65], files[70]] { pipeline.removeFile(at: pipeline.index(of: gone.url)!) }
        XCTAssertEqual(selected(pipeline), [files[3], files[128]])
        let more = (0..<200).map { file("More/img\($0).jpg", id: UInt64(2000 + $0)) }
        pipeline.appendFiles(more)
        XCTAssertEqual(selected(pipeline), [files[3], files[128]])
        pipeline.selection.toggle(pipeline.files.count - 1)
        XCTAssertEqual(selected(pipeline), [files[3], files[128], more[199]], "a photo that joined can be selected")
    }

    /// Another folder or set, and a set without photos, leave nothing selected, also when they list a photo that was.
    func testAnotherSetStartsWithNothingSelected() {
        let files = makeFiles(5)
        let pipeline = pipeline(files, selecting: [files[1], files[2]])
        pipeline.setFiles(files, index: 0, settingAside: false)
        XCTAssertEqual(selected(pipeline), [])
        pipeline.selection.selectAll()
        XCTAssertEqual(selected(pipeline), files, "of the new set's size")
        pipeline.setFiles([], index: 0)
        XCTAssertTrue(pipeline.selection.isEmpty)
        pipeline.selection.selectAll()
        XCTAssertTrue(pipeline.selection.isEmpty)
        pipeline.appendFiles(files)
        XCTAssertEqual(selected(pipeline), [])
        pipeline.selection.invert()
        XCTAssertEqual(selected(pipeline), files)
    }

    /// An extension goes on over a set that changed since it began: it still takes back what it added, a photo that came in
    /// between is only selected once it is reached again, and without its anchor it starts anew.
    func testAnExtensionGoesOnAfterTheSetChanged() {
        let files = makeFiles(10), new = file("new.jpg", id: 99)
        let pipeline = pipeline(files, selecting: [files[8]])
        pipeline.selection.begin(at: 2)
        pipeline.selection.extend(to: 6)
        var next = files
        next.insert(new, at: 4)
        next.remove(at: 0)
        pipeline.setFiles(next, index: 0, keepingDirection: true)
        XCTAssertEqual(selected(pipeline), Array(files[2...6]) + [files[8]], "the new photo is not selected")
        pipeline.selection.extend(to: pipeline.index(of: files[4].url)!)
        XCTAssertEqual(selected(pipeline), [files[2], files[3], new, files[4], files[8]])
        pipeline.removeFile(at: pipeline.index(of: files[2].url)!)
        XCTAssertNil(pipeline.selection.anchor)
        pipeline.selection.extend(to: pipeline.index(of: files[9].url)!)
        XCTAssertEqual(selected(pipeline), [files[3], new, files[4], files[8], files[9]])
    }

    /// Photos of one name in several folders (cards that each start at IMG_0001.JPG) are told apart by their folders, as are
    /// two names of one file (a link has the file's ID). A file the set lists twice is itself at either place.
    func testPhotosOfOneNameAndNamesOfOneFileAreEachTheirOwn() {
        let cards = (0..<3).map { card in (0..<4).map { file("Card \(card)/IMG_\($0).JPG", id: UInt64($0 + 1)) } }
        let pipeline = pipeline(cards.flatMap { $0 }, selecting: [cards[1][2], cards[2][0]])
        pipeline.setFiles(cards.reversed().flatMap { $0 }, index: 0)
        XCTAssertEqual(selected(pipeline), [cards[2][0], cards[1][2]])
        pipeline.setFiles(cards[0] + cards[2], index: 0)
        XCTAssertEqual(selected(pipeline), [cards[2][0]], "another folder's photo of the same name and ID took its place")

        let names = [file("a.jpg", id: 7), file("link.jpg", id: 7), file("z.jpg", id: 8)]
        pipeline.setFiles(names, index: 0)
        select([names[1]], in: pipeline)
        pipeline.setFiles(names.reversed(), index: 0)
        XCTAssertEqual(selected(pipeline), [names[1]])
        pipeline.setFiles([names[0], names[2]], index: 0)
        XCTAssertEqual(selected(pipeline), [], "the link is gone, not the file it led to")

        pipeline.setFiles([names[0], names[2], names[0]], index: 0)
        pipeline.selection.toggle(0)
        pipeline.setFiles([names[2], names[0], names[0]], index: 0)
        XCTAssertEqual(selected(pipeline), [names[0]])
    }

    /// The app's renames (#125) keep a photo selected under its new name, whoever has its old one, and select no other one:
    /// also of photos of one size and date (a burst of uncompressed RAWs).
    func testRenamesKeepThePhotoSelected() {
        let a = file("a.jpg", id: 1), b = file("b.jpg", id: 2), c = file("c.jpg", id: 3)
        func names(_ renames: [(ImageFile, String)]) -> (files: [ImageFile], map: [URL: URL]) {
            let map = Dictionary(uniqueKeysWithValues: renames.map { ($0.0.url, file($0.1, id: 0).url) })
            return ([a, b, c].map { $0.following(map) }.sorted { $0.name < $1.name }, map)
        }
        for (story, renames, picked) in [
            ("a new name", [(a, "x.jpg")], [a, c]),
            ("two swap names", [(a, "b.jpg"), (b, "a.jpg")], [a]),
            ("the other of the two", [(a, "b.jpg"), (b, "a.jpg")], [b]),
            ("each takes the next one's", [(a, "b.jpg"), (b, "c.jpg"), (c, "d.jpg")], [a, c]),
            ("the letter case", [(a, "A.JPG")], [a]),
        ] {
            let pipeline = pipeline([a, b, c], selecting: picked)
            let (files, map) = names(renames)
            pipeline.setFiles(files, index: 0, keepingDirection: true, renamed: map)
            XCTAssertEqual(Set(selected(pipeline).map(\.fileID)), Set(picked.map(\.fileID)), story)
        }

        // Another app deleted a, and b has its name now: b is selected if it was.
        for (picked, stays) in [([a], [UInt64]()), ([a, b], [2])] {
            let pipeline = pipeline([a, b, c], selecting: picked)
            let to = [b.url: a.url]
            pipeline.setFiles([b.following(to), c], index: 0, keepingDirection: true, renamed: to)
            XCTAssertEqual(selected(pipeline).map(\.fileID), stays)
        }
        // On a volume that tells no file IDs the names alone say whose they are, and among renames they do not.
        let unknown = [file("a.jpg", id: 0), file("b.jpg", id: 0)], to = [unknown[1].url: unknown[0].url]
        let pipeline = pipeline(unknown, selecting: [unknown[0]])
        pipeline.setFiles(unknown.reversed(), index: 0)
        XCTAssertEqual(selected(pipeline), [unknown[0]])
        pipeline.setFiles([unknown[1].following(to)], index: 0, renamed: to)
        XCTAssertEqual(selected(pipeline), [])
        // Opened before its folder was listed: nothing says that the listing has the same photo by that name.
        pipeline.setFiles([ImageFile(url: a.url, name: a.name, byteSize: 0, modified: 0, fileID: 0)], index: 0)
        pipeline.selection.selectAll()
        pipeline.setFiles([a, b], index: 0)
        XCTAssertEqual(selected(pipeline), [])
    }

    /// Another app swapped two names, saved a photo anew, copied another one over it or renamed it: what the name lists now
    /// is not what was selected.
    func testAnotherVersionUnderTheNameIsNotSelected() {
        let a = file("a.jpg", id: 1), b = file("b.jpg", id: 2, size: 2000), c = file("c.jpg", id: 3)
        for (story, files) in [
            ("swapped", [file("a.jpg", id: 2, size: 2000), file("b.jpg", id: 1), c]),
            ("swapped, of one size and date", [file("a.jpg", id: 2), file("b.jpg", id: 1, size: 2000), c]),
            ("a new file", [file("a.jpg", id: 9), file("b.jpg", id: 8, size: 2000, modified: 2), c]),
            ("written over", [file("a.jpg", id: 1, size: 1001), file("b.jpg", id: 2, size: 2000, modified: 2), c]),
            ("renamed", [c, file("x.jpg", id: 1), file("y.jpg", id: 2, size: 2000)]),
        ] {
            let pipeline = pipeline([a, b, c], selecting: [a, b, c])
            pipeline.setFiles(files, index: 0, keepingDirection: true)
            XCTAssertEqual(selected(pipeline), [c], story)
        }
    }

    /// A RAW+JPEG pair (#107) is listed by its JPEG: the file listed is the one picked, with the RAW it had, or without one.
    /// A sidecar changes nothing.
    func testThePhotoOfAPairIsTheFileThatWasListed() {
        let raw = file("IMG_1.CR3", id: 1), jpeg = file("IMG_1.JPG", id: 2), other = file("IMG_2.JPG", id: 3)
        let pair = jpeg.with(companions: ["IMG_1.CR3"])
        func listed(_ files: ImageFile...) -> [ImageFile] { FolderScanner.images(files, pairs: true, order: .name) }
        for (story, before, after, stays) in [
            ("the RAW's JPEG comes", raw, [pair], false),
            ("the pair's JPEG goes", pair, [raw], false),
            ("the JPEG's RAW comes", jpeg, [pair], false),
            ("the pair's RAW goes", pair, [jpeg], true),
            ("the pair is split", pair, [raw, jpeg], true),
            ("a sidecar comes", jpeg, [jpeg.with(companions: ["IMG_1.xmp"])], true),
            ("a sidecar comes to the pair", pair, [pair.with(companions: ["IMG_1.CR3", "IMG_1.xmp"])], true),
            ("the pair as it was", pair, [pair], true),
            ("another RAW is listed as the pair's", pair, listed(jpeg, raw, file("IMG_1.ARW", id: 4)), false),
            ("another RAW in the RAW's place", pair, listed(jpeg, file("IMG_1.DNG", id: 4)), false),
            ("a RAW that sorts after the pair's", pair, listed(jpeg, raw, file("IMG_1.DNG", id: 4)), true),
        ] {
            let pipeline = pipeline([before, other], selecting: [before, other])
            pipeline.setFiles(after + [other], index: 0, keepingDirection: true)
            XCTAssertEqual(selected(pipeline), stays ? [before, other] : [other], story)
        }
        // Renamed by the app: the RAW goes along, or stays behind, and the pair may be listed with another one then.
        func to(_ name: String) -> URL { file(name, id: 0).url }
        let new = file("New.JPG", id: 2), pair2 = other.with(companions: ["IMG_2.CR3"]), raw2 = to("IMG_2.CR3")
        let swapped = [file("IMG_1.JPG", id: 3).with(companions: ["IMG_1.CR3"]),
                       file("IMG_2.JPG", id: 2).with(companions: ["IMG_2.CR3"])]
        for (story, renamed, after, stays) in [
            ("both", [jpeg.url: new.url, raw.url: to("New.CR3")], [new.with(companions: ["New.CR3"])], [2, 3]),
            ("the RAW to another ending", [raw.url: to("IMG_1.cr3")], [jpeg.with(companions: ["IMG_1.cr3"])], [2, 3]),
            ("another file of its name", [to("IMG_1.DNG"): to("New.DNG")], [pair], [2, 3]),
            ("the RAW stayed behind", [jpeg.url: new.url], [new], [2, 3]),
            ("and another one has the new name", [jpeg.url: new.url], [new.with(companions: ["New.CR3"])], [3]),
            ("and another one has its old name", [raw.url: to("New.CR3")], [pair], [3]),
            ("two pairs swap names", [jpeg.url: other.url, raw.url: raw2, other.url: jpeg.url, raw2: raw.url], swapped, [2, 3]),
            ("without their RAWs", [jpeg.url: other.url, other.url: jpeg.url], swapped, []),
        ] as [(String, [URL: URL], [ImageFile], [UInt64])] {
            // Alone, and among many renames of others (`among`), where the RAWs are asked for one by one.
            for (story, renamed) in [(story, renamed), (story + ", among many", among(renamed))] {
                let pipeline = pipeline([pair, pair2], selecting: [pair, pair2])
                pipeline.setFiles(after.count == 2 ? after : after + [pair2], index: 0, keepingDirection: true, renamed: renamed)
                XCTAssertEqual(Set(selected(pipeline).map(\.fileID)), Set(stays), story)
            }
        }
        // A photo with a sidecar alone, renamed or not.
        let noted = jpeg.with(companions: ["IMG_1.xmp"])
        for (renamed, after) in [([to("a.jpg"): to("b.jpg")], noted),
                                 ([jpeg.url: new.url, to("IMG_1.xmp"): to("New.xmp")], new.with(companions: ["New.xmp"]))] {
            for renamed in [renamed, among(renamed)] {
                let pipeline = pipeline([noted, other], selecting: [noted])
                pipeline.setFiles([after, other], index: 0, keepingDirection: true, renamed: renamed)
                XCTAssertEqual(selected(pipeline).map(\.fileID), [2])
            }
        }
    }

    /// `renames`, and those of 400 photos that are not in the set.
    private func among(_ renames: [URL: URL]) -> [URL: URL] {
        (0..<400).reduce(into: renames) { $0[file("Else \($1).jpg", id: 0).url] = file("Other \($1).jpg", id: 0).url }
    }

    /// Pairs renamed on the disk by the app, whatever their names hold: each is the same pair, by the names the renames tell.
    /// One whose RAW another app then replaces by one of another kind is dropped.
    func testPairsRenamedOnDiskStaySelected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stems = ["IMG_1", "한글 #2;x=1&y+z", "50 % é.v2", "Ünder [a] {b}'s ~3?*"]
        for ending in stems.flatMap({ [$0 + ".JPG", $0 + ".CR3", $0 + ".xmp"] }) {
            try Data(ending.utf8).write(to: directory.appendingPathComponent(ending))
        }
        let files = try FolderScanner.scan(directory)
        XCTAssertEqual(files.map(\.companions.count), [2, 2, 2, 2])
        let pipeline = pipeline(files, selecting: files)
        let batch = FileOperations.renameAll(files.map {
            FileOperations.Rename(url: $0.url, name: "Trip, " + $0.name, companions: $0.companionURLs)
        })
        XCTAssertEqual(batch.renames.count, 12)
        let few = self.pipeline(files, selecting: files)
        few.setFiles(try FolderScanner.scan(directory), index: 0, keepingDirection: true, renamed: among(batch.renames))
        XCTAssertEqual(Set(selected(few).map(\.fileID)), Set(files.map(\.fileID)))
        pipeline.setFiles(try FolderScanner.scan(directory), index: 0, keepingDirection: true, renamed: batch.renames)
        XCTAssertEqual(Set(selected(pipeline).map(\.fileID)), Set(files.map(\.fileID)))
        XCTAssertTrue(pipeline.files.allSatisfy { $0.name.hasPrefix("Trip, ") })

        // Renamed again by the app, and one RAW made a DNG by another one before the listing.
        let now = pipeline.files, raw = try XCTUnwrap(now[1].pairedRAW)
        let again = FileOperations.renameAll(now.map {
            FileOperations.Rename(url: $0.url, name: String($0.name.dropFirst(6)), companions: $0.companionURLs)
        })
        let to = try XCTUnwrap(again.renames[raw])
        XCTAssertEqual(rename(to.path, to.deletingPathExtension().appendingPathExtension("DNG").path), 0)
        pipeline.setFiles(try FolderScanner.scan(directory), index: 0, keepingDirection: true, renamed: again.renames)
        XCTAssertEqual(Set(selected(pipeline).map(\.fileID)), Set(now.map(\.fileID)).subtracting([now[1].fileID]))
    }

    /// The pipeline looks at files itself: one that is another version than the listing's when it is decoded, or looked at
    /// again on arrival, is not what was selected, before any new listing says so, and an extension does not bring it back.
    func testAPhotoSeenToHaveChangedIsNoLongerSelected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("selection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ name: String, count: Int) throws {
            let url = directory.appendingPathComponent(name)
            try Data(repeating: 1, count: count).write(to: url)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        for isDecoded in [false, true] {
            for i in 0..<9 { try write("f\(i).jpg", count: 1000 + i) }
            let files = try FolderScanner.scan(directory)
            let pipeline = makePipeline(FileContentDecoder()) { $0.tuning.screenBehind = 0 }
            pipeline.setFiles(files, index: isDecoded ? 2 : 8)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[isDecoded ? 2 : 8], .screen) })
            XCTAssertEqual(has(pipeline, files[2], .screen), isDecoded)
            if isDecoded { pipeline.navigate(to: 8, isRepeat: false) }
            select([files[2], files[7]], in: pipeline)
            pipeline.selection.begin(at: 1)
            pipeline.selection.extend(to: 3)
            // Another photo of the same size and date gets the name of the third.
            try write("new", count: 1002)
            XCTAssertEqual(rename(directory.appendingPathComponent("new").path, files[2].url.path), 0)
            pipeline.navigate(to: 2, isRepeat: false)
            XCTAssertTrue(spin(timeout: 10) { pipeline.files[2].fileID != files[2].fileID }, "decoded before: \(isDecoded)")
            XCTAssertEqual(selected(pipeline), [files[1], files[3], files[7]], "decoded before: \(isDecoded)")
            pipeline.selection.extend(to: 1)
            XCTAssertEqual(selected(pipeline), [files[1], files[7]])
            // The listing says so too: it has the photo as the pipeline does by now.
            pipeline.setFiles(try FolderScanner.scan(directory), index: 2, keepingDirection: true)
            XCTAssertEqual(selected(pipeline), [files[1], files[7]])
        }
    }

    /// A folder that lives: 4,000 steps of the user selecting, photos that come, go and get each other's names, by the app
    /// and by others, listings of it, filters, orders and photos that leave in place, all at random. Nothing is ever
    /// selected that was not picked, a photo that no other app touched stays selected while the set has it, and while the
    /// revision is the same, so are the positions.
    func testWhateverHappensToTheSetOnlyWhatWasPickedIsSelected() {
        var random = SplitMix(state: 2026)
        func number(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
        // The files on the disk by their paths, and what changed there since the last listing.
        var disk: [URL: ImageFile] = [:], ids: UInt64 = 0
        var listed: [String: URL] = [:], renamed: [URL: URL] = [:], disturbed: Set<String> = []
        func url(_ i: Int) -> URL { URL(fileURLWithPath: "/peekaboo-test/\(i % 3)/\(i / 3).jpg") }
        func place(_ photo: ImageFile, at url: URL) {
            disk[url] = ImageFile(url: url, name: url.lastPathComponent, byteSize: photo.byteSize, modified: photo.modified,
                                  fileID: photo.fileID)
        }
        func arrive(at url: URL) {
            ids += 1
            place(file("new", id: ids, size: Int64(number(1..<3)), modified: Double(number(1..<3))), at: url)
        }
        for i in 0..<100 { arrive(at: url(i)) }

        let pipeline = makePipeline(FakeDecoder(latencyMs: [.preview: 0, .screen: 0, .full: 0]))
        var listing: [ImageFile] = [], picked: Set<String> = [], survived = 0, dropped = 0
        var seen = (revision: -1, positions: [Int]())
        for step in 0..<4_000 {
            let before = Set(selected(pipeline).map(\.version))
            var isUsers = false, isListed = false
            switch number(0..<12) {
            case 0, 1:
                isUsers = true
                guard !pipeline.files.isEmpty else { break }
                pipeline.selection.toggle(number(0..<pipeline.files.count))
                if number(0..<2) == 0 { pipeline.selection.extend(to: number(0..<pipeline.files.count)) }
                if number(0..<4) == 0 {
                    pipeline.selection.begin(at: number(0..<2) == 0 ? nil : number(0..<pipeline.files.count))
                    let from = number(0..<pipeline.files.count)
                    pipeline.selection.take([from..<from + number(1..<20)], toggling: number(0..<2) == 0)
                }
                if number(0..<9) == 0 { pipeline.selection.invert() }
                if number(0..<9) == 0 { pipeline.selection.clear() }
            case 2:
                // The app renames a few photos it lists: to free names, or to each other's.
                let photos = disk.values.sorted { $0.url.path < $1.url.path }.shuffled(using: &random)
                    .filter { listed[$0.version] != nil }.prefix(number(0..<5))
                let free = (0..<150).map(url).filter { disk[$0] == nil }.shuffled(using: &random).prefix(2)
                let names = (photos.map(\.url) + free).shuffled(using: &random)
                for photo in photos { disk[photo.url] = nil }
                for (photo, name) in zip(photos, names) {
                    place(photo, at: name)
                    let from = listed[photo.version]!
                    renamed[from] = from == name ? nil : name
                }
            case 3:
                // Other apps: a photo goes, another file or more bytes under its name, a name swapped, a photo that comes.
                for _ in 0..<number(1..<4) {
                    let (one, two) = (url(number(0..<150)), url(number(0..<150)))
                    guard let photo = disk[one] else { arrive(at: one); continue }
                    disturbed.insert(photo.version)
                    switch number(0..<4) {
                    case 0: disk[one] = nil
                    case 1: arrive(at: one)
                    case 2:
                        ids += 1  // a size no photo has had
                        place(file("new", id: photo.fileID, size: Int64(10 + ids), modified: photo.modified), at: one)
                    default:
                        let other = disk[two]
                        if let other { disturbed.insert(other.version) }
                        place(photo, at: two)
                        if one != two { disk[one] = nil }
                        if let other, one != two { place(other, at: one) }
                    }
                }
            case 4, 5, 6:
                // The listing, in an order of the day, with a filter on now and then.
                listing = disk.values.sorted { $0.url.path < $1.url.path }
                if number(0..<3) == 0 { listing.reverse() }
                let keeps = number(0..<3) == 0 ? number(10..<100) : 100
                let view = listing.filter { _ in number(0..<100) < keeps }
                pipeline.setFiles(view, index: 0, keepingDirection: true, renamed: renamed)
                (renamed, listed) = ([:], Dictionary(uniqueKeysWithValues: listing.map { ($0.version, $0.url) }))
                isListed = true
            case 7:
                pipeline.setFiles(listing.filter { _ in number(0..<10) > 0 }, index: 0)
            case 8:
                pipeline.permute(Array(pipeline.files.indices).shuffled(using: &random), replans: false)
            case 9, 10:
                let i = number(0..<pipeline.files.count + 1)
                pipeline.removeFile(at: i)
            default:
                pipeline.navigate(to: number(0..<pipeline.files.count + 1), isRepeat: false)
            }
            let after = selected(pipeline).map(\.version)
            let positions = pipeline.files.indices.filter(pipeline.selection.contains)
            if isUsers { picked = Set(after) }
            guard picked.isSuperset(of: after), after.count == pipeline.selection.count else {
                return XCTFail("step \(step): \(Set(after).subtracting(picked)) are selected, which nobody picked")
            }
            if !isUsers {
                let there = Set(pipeline.files.map(\.version)), stay = before.intersection(there).subtracting(disturbed)
                guard stay.isSubset(of: after) else {
                    return XCTFail("step \(step): \(stay.subtracting(after)) are no longer selected")
                }
                survived += stay.count
                dropped += before.count - after.count
            }
            if isListed { disturbed = [] }
            if seen.revision == pipeline.selectionRevision {
                XCTAssertEqual(positions, seen.positions, "step \(step): changed under one revision")
            }
            seen = (pipeline.selectionRevision, positions)
        }
        XCTAssertGreaterThan(survived, 1_000)
        XCTAssertGreaterThan(dropped, 100)
    }
}
