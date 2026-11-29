import XCTest
@testable import PeekabooCore

/// `ImagePipeline.appendFiles` (#120): a tree's next folders join the end of the set in O(batch); the file on screen,
/// its place and its decodes stay, and the new files are found by name or, when a name repeats, by URL.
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
}
