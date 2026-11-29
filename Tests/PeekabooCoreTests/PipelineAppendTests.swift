import XCTest
@testable import PeekabooCore

/// `ImagePipeline.appendFiles` (#120): a tree's next folders join the end of the set in O(batch); the file on screen,
/// its place and its decodes stay, and the new files are found by name, and when a name repeats, among the files of
/// that name by their URL.
final class PipelineAppendTests: PipelineTestCase {
    private func files(_ folder: String, _ names: [String]) -> [ImageFile] {
        names.enumerated().map { i, name in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/\(name)"), name: name, byteSize: 1000,
                      modified: 1, fileID: UInt64(folder.hashValue & 0xFFFF) << 16 | UInt64(i + 1))
        }
    }

    func testAppendedFilesJoinTheEndAndTheFileOnScreenStays() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let first = files("Root", ["a.jpg", "b.jpg", "c.jpg"])
        pipeline.setFiles(first, index: 2)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, first[2], .screen) })
        let revision = pipeline.filesRevision
        let next = files("Ceremony", ["a.jpg", "d.jpg"]) + files("Reception", ["e.jpg"])
        pipeline.appendFiles(next)
        XCTAssertEqual(pipeline.files, first + next)
        XCTAssertNotEqual(pipeline.filesRevision, revision)
        XCTAssertEqual(pipeline.index, 2)
        XCTAssertEqual(pipeline.currentFile, first[2])
        XCTAssertTrue(has(pipeline, first[2], .screen), "the file on screen keeps its decodes")
        XCTAssertEqual(pipeline.index(of: next[0].url), 3, "a name that repeats is found by its URL")
        XCTAssertEqual(pipeline.index(of: first[0].url), 0)
        XCTAssertEqual(pipeline.index(of: next[2].url), 5)
        // The new neighbour after the file on screen is prefetched.
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, next[0], .screen) }, "\(pipeline.cachedTiers(for: next[0]))")
        pipeline.navigate(to: 5, isRepeat: false)
        XCTAssertEqual(pipeline.currentFile, next[2])
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, next[2], .screen) })
        // Nothing appended: nothing changes. An empty set takes the files as a new set.
        let after = pipeline.filesRevision
        pipeline.appendFiles([])
        XCTAssertEqual(pipeline.filesRevision, after)
        let empty = makePipeline(FakeDecoder())
        empty.appendFiles(first)
        XCTAssertEqual(empty.files, first)
        XCTAssertEqual(empty.currentFile, first[0])
    }

    /// Camera cards that each start at IMG_0001.JPG: every file of a name that repeats is found by its URL, whether the
    /// set was set whole or appended to, and a new set keeps each one's decodes. Appending builds no lookup of the whole
    /// set (`positionRebuilds`); `setFiles` builds one.
    func testNamesThatRepeatInEveryFolderAreEachFoundByTheirURL() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let names = (1...4).map { String(format: "IMG_%04d.JPG", $0) }
        let cards = (1...3).map { files("Card \($0)", names) }
        let all = cards.joined().map { $0 }
        pipeline.setFiles(cards[0], index: 0)
        let rebuilds = pipeline.stats.positionRebuilds
        pipeline.appendFiles(cards[1])
        pipeline.appendFiles(cards[2])
        XCTAssertEqual(pipeline.stats.positionRebuilds, rebuilds, "an append built the whole set's lookup again")
        XCTAssertEqual(pipeline.files, all)
        for (i, file) in all.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
        XCTAssertNil(pipeline.index(of: URL(fileURLWithPath: "/peekaboo-test/Card 4/IMG_0001.JPG")))
        // On the second card's second photo: its decodes stay when a photo of the first card leaves the set.
        pipeline.navigate(to: 5, isRepeat: false)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, all[5], .screen) })
        var less = all
        less.remove(at: 1)
        pipeline.setFiles(less, index: 4)
        XCTAssertEqual(pipeline.stats.positionRebuilds, rebuilds + 1)
        XCTAssertEqual(pipeline.currentFile, all[5])
        XCTAssertTrue(has(pipeline, all[5], .screen), "the photo on screen lost its decodes")
        for (i, file) in less.enumerated() { XCTAssertEqual(pipeline.index(of: file.url), i, file.url.path) }
        XCTAssertNil(pipeline.index(of: all[1].url))
        // Set whole, the same.
        let whole = makePipeline(FakeDecoder())
        whole.setFiles(all.reversed(), index: 0)
        for (i, file) in all.reversed().enumerated() { XCTAssertEqual(whole.index(of: file.url), i, file.url.path) }
    }
}
