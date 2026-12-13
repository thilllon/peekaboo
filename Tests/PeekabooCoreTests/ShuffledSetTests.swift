import XCTest
@testable import PeekabooCore

/// The slideshow's shuffle (#123): the browsing set in a random order from the photo on screen, and back.
final class ShuffledSetTests: XCTestCase {
    private func file(_ i: Int, size: Int64 = 100) -> ImageFile {
        ImageFile(url: URL(fileURLWithPath: "/photos/IMG_\(1000 + i).JPG"), name: "IMG_\(1000 + i).JPG", byteSize: size,
                  modified: 1_700_000_000, fileID: UInt64(i))
    }

    /// A generator of fixed numbers, so the order is the same at every run.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    func testTheShuffleStartsAtThePhotoOnScreenAndHoldsEveryPhotoOnce() {
        let files = (0..<200).map { file($0) }
        var generator = Seeded(state: 7)
        let shuffled = ShuffledSet(files, first: 42, using: &generator)
        XCTAssertEqual(shuffled.files.count, 200)
        XCTAssertEqual(shuffled.files[0], files[42])
        XCTAssertEqual(Set(shuffled.files), Set(files))
        XCTAssertNotEqual(shuffled.files, files)
        XCTAssertNotEqual(Array(shuffled.files.dropFirst()), files.filter { $0 != files[42] }, "shuffled")
        var other = Seeded(state: 8)
        XCTAssertNotEqual(ShuffledSet(files, first: 42, using: &other).files, shuffled.files, "another order each time")
        XCTAssertEqual(ShuffledSet([file(0)], first: 0).files, [file(0)])
        XCTAssertEqual(ShuffledSet([], first: 0).files, [])
    }

    /// Back in its own order, at the photo on screen, with the stamps the pipeline read meanwhile.
    func testTheSetGoesBackToItsOrderAtThePhotoOnScreen() {
        let files = (0..<50).map { file($0) }
        var generator = Seeded(state: 3)
        let shuffled = ShuffledSet(files, first: 10, using: &generator)
        var current = shuffled.files
        let k = 17
        let restamped = file(Int(current[5].fileID), size: 999)
        current[5] = restamped
        let back = shuffled.restored(current, index: k)
        XCTAssertEqual(back.files.map(\.name), files.map(\.name))
        XCTAssertEqual(back.files[back.index], shuffled.files[k], "the photo on screen stays")
        XCTAssertEqual(back.files.first { $0.url == restamped.url }?.byteSize, 999, "the newer stamp")
    }

    /// The way back in place (`ImagePipeline.permute`): the order that puts the shuffled set, with the stamps read since,
    /// back in its own; none once a photo left it.
    func testTheOrderBackIsTheInversePermutation() throws {
        let files = (0..<40).map { file($0) }
        var generator = Seeded(state: 9)
        let shuffled = ShuffledSet(files, first: 12, using: &generator)
        XCTAssertEqual(shuffled.order.map { files[$0] }, shuffled.files)
        XCTAssertEqual(shuffled.firstInOrder, files[0])
        var current = shuffled.files
        current[3] = file(Int(current[3].fileID), size: 999)
        let back = try XCTUnwrap(shuffled.unshuffling(current))
        XCTAssertEqual(back.map { current[$0] }.map(\.name), files.map(\.name))
        XCTAssertEqual(back.map { current[$0] }.first { $0.byteSize == 999 }?.name, current[3].name)
        current.remove(at: 5)
        XCTAssertNil(shuffled.unshuffling(current))
        XCTAssertNil(shuffled.unshuffling(Array(files.reversed())))
    }

    /// A photo that left the shuffled set meanwhile (a filter that no longer keeps it): the others in their own order.
    func testAPhotoThatLeftStaysOut() {
        let files = (0..<30).map { file($0) }
        var generator = Seeded(state: 5)
        let shuffled = ShuffledSet(files, first: 0, using: &generator)
        var current = shuffled.files
        let gone = current.remove(at: 3)
        let shown = current[8]
        let back = shuffled.restored(current, index: 8)
        XCTAssertEqual(back.files, files.filter { $0 != gone })
        XCTAssertEqual(back.files[back.index], shown)
        XCTAssertEqual(shuffled.restored([], index: 0).files, [])
    }
}
