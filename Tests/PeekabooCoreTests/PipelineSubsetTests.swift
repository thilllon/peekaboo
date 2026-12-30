import XCTest
@testable import PeekabooCore

/// `ImagePipeline.subset` (#115), the photos that the steps go through and no others while the selected are compared: which
/// ones they are as the set changes, and that what lies ahead of the user among them is what lies ahead in a folder.
final class PipelineSubsetTests: PipelineTestCase {
    private func selection(_ photos: some Sequence<Int>, of count: Int) -> PhotoSelection {
        var selection = PhotoSelection(size: count)
        for photo in photos { selection.toggle(photo) }
        return selection
    }

    /// The photos of the subset by their places, each at the place it is asked for.
    private func subset(_ pipeline: ImagePipeline, line: UInt = #line) -> [ImageFile]? {
        guard let subset = pipeline.subset else { return nil }
        let positions = (0..<subset.count).map { subset.photo(at: $0)! }
        XCTAssertEqual(positions, positions.sorted(), line: line)
        XCTAssertEqual(positions.map(subset.place), Array(0..<subset.count), line: line)
        XCTAssertTrue(positions.allSatisfy(subset.contains), line: line)
        return positions.map { pipeline.files[$0] }
    }

    /// Places and photos are those of a sorted list, at the ends of the words, in a full, a sparse and an empty set, for
    /// photos that are not among them too.
    func testPlacesAreThoseOfASortedList() {
        var random = SplitMix(state: 115)
        let some = (0..<20).map { _ in Int.random(in: 1..<700, using: &random) }
        for count in [1, 2, 63, 64, 65, 128, 129] + some {
            for share in [0.0, 0.02, 0.3, 1] {
                let photos = (0..<count).filter { _ in Double.random(in: 0..<1, using: &random) < share }
                let subset = PhotoSubset(selection(photos, of: count))
                XCTAssertEqual(subset.count, photos.count)
                XCTAssertEqual((-1...photos.count).map(subset.photo), [nil] + photos + [nil])
                for i in 0..<count {
                    XCTAssertEqual(subset.place(of: i), photos.filter { $0 < i }.count, "\(i) of \(count)")
                    XCTAssertEqual(subset.contains(i), photos.contains(i))
                }
            }
        }
        // Steps count the photos; one that is not among them is farther than each of them, the nearer in the set the nearer.
        let subset = PhotoSubset(selection([10, 300, 301, 900], of: 1000))
        XCTAssertEqual([10, 300, 301, 900].map { subset.steps(from: 301, to: $0) }, [-2, -1, 0, 1])
        XCTAssertEqual([302, 299, 999].map { subset.steps(from: 301, to: $0) }, [5, -6, 702])
    }

    /// The photos stay the ones they were as the set changes, whatever version of their files it lists: a rescan, an order, a
    /// shuffle, photos that leave in place, more folders, a rename that lets two swap names. Those that leave are among them
    /// again once the set has them, by the names they have then.
    func testTheyMoveAlongWithTheSet() {
        let pipeline = makePipeline(FakeDecoder()), files = makeFiles(200)
        var photos = [0, 3, 63, 64, 65, 128, 199].map { files[$0] }
        func expect(_ message: String, line: UInt = #line) {
            XCTAssertEqual(subset(pipeline, line: line), photos.sorted { a, b in
                pipeline.files.firstIndex(of: a)! < pipeline.files.firstIndex(of: b)!
            }, message, line: line)
        }
        pipeline.setFiles(files, index: 0)
        pipeline.stepOnly(among: selection([0, 3, 63, 64, 65, 128, 199], of: 200))
        expect("chosen")

        var next = files.filter { $0 != files[1] && $0 != files[64] }
        next.insert(contentsOf: (0..<70).map { i in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/a\(i).jpg"), name: "a\(i).jpg", byteSize: 1, modified: 1, fileID: UInt64(900 + i))
        }, at: 2)
        next[next.firstIndex(of: files[65])!] = ImageFile(url: files[65].url, name: files[65].name, byteSize: 5, modified: 9, fileID: 7777)
        photos.removeAll { $0 == files[64] || $0 == files[65] }
        photos.append(next.first { $0.url == files[65].url }!)
        pipeline.setFiles(next, index: 5, keepingDirection: true)
        expect("a rescan: one is gone, one was saved anew")
        pipeline.setFiles(next.reversed(), index: 5)
        expect("another order")
        var random = SplitMix(state: 7)
        XCTAssertTrue(pipeline.permute(ShuffledSet(pipeline.files, first: 9, using: &random).order))
        expect("shuffled")

        // A filter that keeps two of them, and is off again: all of them, the one that was gone at first too, as it is back.
        let all = photos
        photos = [files[3], files[128]]
        pipeline.setFiles(next.filter { !all.contains($0) || photos.contains($0) }, index: 0)
        expect("filtered")
        pipeline.removeFile(at: pipeline.index(of: files[3].url)!)
        pipeline.removeFile(at: pipeline.index(of: files[70].url)!)
        photos = [files[128]]
        expect("two left in place")
        photos = all + [files[64]]
        next.append(files[64])
        pipeline.setFiles(next, index: 0)
        expect("the filter is off")

        // Two swap names, and one that has left gets another.
        func renamed(_ file: ImageFile, _ name: String) -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name)"), name: name, byteSize: file.byteSize, modified: file.modified,
                      fileID: file.fileID)
        }
        pipeline.setFiles(next.filter { $0 != files[128] }, index: 0)
        let names = [files[3].url: files[4].url, files[4].url: files[3].url,
                     files[128].url: URL(fileURLWithPath: "/peekaboo-test/z.jpg")]
        next = next.map { file in names[file.url].map { renamed(file, $0.lastPathComponent) } ?? file }
        pipeline.setFiles(next.filter { $0.name != "z.jpg" }, index: 0, renamed: names)
        photos = photos.filter { $0 != files[3] && $0 != files[128] } + [renamed(files[3], files[4].name)]
        expect("3 is called 4, and 4, which is not among them, 3")
        pipeline.setFiles(next, index: 0)
        photos.append(renamed(files[128], "z.jpg"))
        expect("one that came back by its new name")

        let more = (0..<70).map { i in
            ImageFile(url: URL(fileURLWithPath: "/more/\(i).jpg"), name: "\(i).jpg", byteSize: 1, modified: 1, fileID: UInt64(5000 + i))
        }
        pipeline.appendFiles(more)
        expect("more folders")
        pipeline.setFiles(pipeline.files, index: 0, settingAside: false)
        XCTAssertNil(pipeline.subset, "another folder")
    }

    /// A photo that another app renames is still one of them, at once or when it comes back, and one that gets the name of a photo
    /// which has left is not: renamed by another app or by this one, in the listing in which that one leaves or in a later one, and
    /// however often the set changes after that. A new file of the name is the photo, saved anew.
    func testNamesThatChangeHands() {
        let pipeline = makePipeline(FakeDecoder()), files = makeFiles(130)
        func file(_ name: String, of file: ImageFile, id: UInt64? = nil, modified: Double? = nil) -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name)"), name: name, byteSize: file.byteSize,
                      modified: modified ?? file.modified, fileID: id ?? file.fileID)
        }
        func set(_ changes: [Int: ImageFile?], renamed: [URL: URL] = [:]) {
            let set = files.enumerated().compactMap { i, file in changes[i] ?? file }
            pipeline.setFiles(set, index: 0, keepingDirection: true, renamed: renamed)
        }
        func expect(_ photos: [ImageFile], _ message: String, line: UInt = #line) {
            XCTAssertEqual(subset(pipeline, line: line), photos, message, line: line)
        }
        func begin() {
            set([:])
            pipeline.stepOnly(among: selection([1, 20, 70, 129], of: files.count))
        }

        begin()
        let moved = file("a.jpg", of: files[20]), last = file("b.jpg", of: files[129])
        set([20: moved, 129: last])
        expect([files[1], moved, files[70], last], "another app renamed two")
        set([20: nil, 129: last])
        expect([files[1], files[70], last], "one of them left")
        set([20: file("c.jpg", of: files[20]), 129: last])
        expect([files[1], file("c.jpg", of: files[20]), files[70], last], "it came back by another name")
        // The files of two cards can have the same number, and those of one camera the same size.
        set([20: nil, 30: file("d.jpg", of: files[20], modified: 77), 129: last])
        expect([files[1], files[70], last], "another photo of its number")

        for renames in [[:], [files[21].url: files[20].url]] {
            let taker = file(files[20].name, of: files[21]), by = renames.isEmpty ? "another app" : "this app"
            begin()
            set([20: nil])
            set([20: nil, 21: taker], renamed: renames)
            expect([files[1], files[70], files[129]], "\(by) gave its name to another photo")
            set([20: nil, 21: taker])
            expect([files[1], files[70], files[129]], "\(by), and the set changed again")
            set([20: nil, 21: nil])
            set([20: nil, 21: taker])
            expect([files[1], files[70], files[129]], "\(by), and a filter left that one out for a while")
            set([20: file("e.jpg", of: files[20]), 21: taker])
            expect([files[1], file("e.jpg", of: files[20]), files[70], files[129]], "\(by), and it came back by another name")
            set([:])
            expect([files[1], files[20], files[70], files[129]], "\(by), and it has its name again")
            set([20: nil, 21: taker], renamed: renames)
            expect([files[1], files[70], files[129]], "\(by), as it left")
        }

        begin()
        set([20: nil])
        let anew = file(files[20].name, of: files[20], id: 9999, modified: 99)
        set([20: anew])
        expect([files[1], anew, files[70], files[129]], "it was away for a moment, saved anew")
    }

    /// Photos hundreds apart are decoded ahead as neighbours are: the next two and the one behind, none between; a step to one
    /// is a step (the pace, the way back, the one left while two are compared in turns), and none is decoded twice.
    /// All of it goes with the subset: the neighbours are next again.
    func testTheNextOnesAreDecodedAhead() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { $0.screenBudget = 8 << 20 }
        let files = makeFiles(4000), photos = (0..<12).map { 100 + $0 * 317 }
        pipeline.setFiles(files, index: photos[0])
        XCTAssertTrue(spin { self.has(pipeline, files[101], .screen) }, "a neighbour")
        pipeline.stepOnly(among: selection(photos, of: files.count))
        for k in 0..<10 {
            if k > 0 { pipeline.navigate(to: photos[k], isRepeat: false) }
            XCTAssertTrue(spin { self.has(pipeline, files[photos[k + 1]], .screen) }, "\(k): the next one")
            XCTAssertEqual(pipeline.neighbour(1), photos[k + 1])
            XCTAssertEqual(pipeline.neighbour(-1), k == 0 ? nil : photos[k - 1])
            spin(for: 0.15)
        }
        XCTAssertGreaterThan(pipeline.stats.evictions, 0, "the budget holds eight")
        XCTAssertEqual(pipeline.stats.hits, 9, "each was sharp as it came")
        let decoded = decoder.calls(.screen).map(\.url), all = Set(photos.map { files[$0].url })
        XCTAssertEqual(decoded.count, Set(decoded).count, "decoded again: \(decoded.map(\.lastPathComponent))")
        XCTAssertTrue(decoded.dropFirst(6).allSatisfy(all.contains), "others: \(decoded.map(\.lastPathComponent))")
        XCTAssertTrue(has(pipeline, files[photos[8]], .screen), "the one behind stays")
        XCTAssertEqual(pipeline.navigation.history, [1, 1, 1, 1, 1, 1], "each was a step")
        XCTAssertLessThan(pipeline.navigation.emaIntervalMs, 900, "at the pace of the user")

        pipeline.navigate(to: photos[8], isRepeat: false)
        XCTAssertEqual(pipeline.navigation.direction, -1)
        XCTAssertTrue(spin { self.has(pipeline, files[photos[7]], .screen) }, "backwards")
        pipeline.navigate(to: photos[9], isRepeat: false)
        pipeline.navigate(to: photos[8], isRepeat: false)
        XCTAssertEqual(pipeline.pinnedFiles, [files[photos[8]], files[photos[9]]], "looked at in turns")
        pipeline.navigate(to: photos[11], isRepeat: false)
        XCTAssertEqual(pipeline.navigation.direction, -1, "a jump to the last one goes on backwards")

        pipeline.navigate(to: photos[5], isRepeat: false)
        pipeline.stepOnly(among: nil)
        XCTAssertNil(pipeline.subset)
        XCTAssertTrue(spin { self.has(pipeline, files[photos[5] + 1], .screen) && self.has(pipeline, files[photos[5] - 1], .screen) })
        XCTAssertEqual(pipeline.neighbour(1), photos[5] + 1)
    }

    /// Where the ends of the set join (`[general] wrap`), those of the subset do: the photo across is decoded once the others
    /// are, and a step there is a step forwards.
    func testTheEndsJoin() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])
        let pipeline = makePipeline(decoder) { $0.wraps = true }
        let files = makeFiles(400), photos = [50, 100, 150, 200, 250, 300, 350]
        pipeline.setFiles(files, index: 300)
        pipeline.stepOnly(among: selection(photos, of: files.count))
        pipeline.navigate(to: 350, isRepeat: false)
        XCTAssertEqual(pipeline.neighbour(1), 50)
        XCTAssertEqual(pipeline.neighbour(-7), nil, "no photo is its own neighbour")
        XCTAssertTrue(spin { self.has(pipeline, files[50], .screen) }, "the first, from the last")
        XCTAssertFalse(has(pipeline, files[351], .screen))
        pipeline.navigate(to: 50, isRepeat: false, acrossEnd: true)
        XCTAssertEqual(pipeline.navigation.direction, 1)
        XCTAssertTrue(spin { self.has(pipeline, files[100], .screen) })
        pipeline.updateConfig({ var config = pipeline.config; config.wraps = false; return config }())
        pipeline.navigate(to: 350, isRepeat: false, heading: 1)
        XCTAssertNil(pipeline.neighbour(1))
    }

    /// Under memory pressure the ones around the user go last, and photos that lie between them first.
    func testPressureKeepsTheNearestOfThem() {
        let pipeline = makePipeline(FakeDecoder(latencyMs: [.preview: 1, .screen: 2, .full: 3]))
        let files = makeFiles(400)
        pipeline.setFiles(files, index: 200)
        XCTAssertTrue(spin { self.has(pipeline, files[201], .screen) && self.has(pipeline, files[199], .screen) })
        pipeline.stepOnly(among: selection([10, 200, 390, 391, 392, 393, 394], of: 400))
        XCTAssertTrue(spin { self.has(pipeline, files[10], .screen) && self.has(pipeline, files[390], .screen) })
        XCTAssertTrue(has(pipeline, files[201], .screen), "there is room for all")
        pipeline.handleMemoryPressure(critical: false)
        XCTAssertEqual([10, 199, 200, 201, 390].map { has(pipeline, files[$0], .screen) }, [true, false, true, false, true])
    }
}
