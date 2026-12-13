import CoreGraphics
import ImageIO
import XCTest
@testable import PeekabooCore

/// The face zoom's searches (#105): `FaceIndex` looks for a file's faces once, when the pipeline is idle, keeps them by
/// file version, drops the searches still waiting for files the user left and runs one a key asks for at once.
final class FaceIndexTests: PipelineTestCase {
    private final class Searches: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(width: Int, decodesInFlight: Int)] = []
        var count: Int { lock.withLock { made.count } }
        var all: [(width: Int, decodesInFlight: Int)] { lock.withLock { made } }
        func add(_ width: Int, _ inFlight: Int) { lock.withLock { made.append((width, inFlight)) } }
    }

    private static let faces = [CGRect(x: 0.2, y: 0.3, width: 0.1, height: 0.12), CGRect(x: 0.6, y: 0.4, width: 0.08, height: 0.1)]

    private func makeIndex(_ decoder: FakeDecoder, _ searches: Searches) -> FaceIndex {
        FaceIndex { image in
            searches.add(image.pixels.width, decoder.inFlightNow)
            return Self.faces
        }
    }

    /// A search waits for every decode of the pipeline's, runs on the screen tier, and lands on the main thread; the
    /// faces are kept: the same file is not searched again, the file written again is.
    func testFacesAreFoundOnceWhenThePipelineIsIdle() throws {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(6)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .screen) })
        let searches = Searches()
        let index = makeIndex(decoder, searches)
        var found: [ImageFile] = []
        index.onFound = { found.append($0) }
        XCTAssertNil(index.faces(of: files[0]))
        let tier = try XCTUnwrap(pipeline.faceTier(for: files[0]))
        XCTAssertEqual(tier.tier, .screen)
        index.find(files[0], in: tier, pipeline: pipeline)
        index.find(files[0], in: tier, pipeline: pipeline)
        XCTAssertTrue(spin(timeout: 10) { found.count == 1 }, "the faces were not found")
        XCTAssertEqual(found, [files[0]])
        XCTAssertEqual(index.faces(of: files[0]), Self.faces)
        XCTAssertEqual(searches.all.map(\.width), [128], "one search, on the screen tier")
        XCTAssertEqual(searches.all.map(\.decodesInFlight), [0], "a search beside a decode")
        index.find(files[0], in: tier, pipeline: pipeline)
        spin(for: 0.2)
        XCTAssertEqual(searches.count, 1, "the same file searched again")
        XCTAssertEqual(index.waitingSearches, 0)

        let rewritten = ImageFile(url: files[0].url, name: files[0].name, byteSize: 2000, modified: 2, fileID: files[0].fileID)
        XCTAssertNil(index.faces(of: rewritten), "the faces of another version of the file")
        index.find(rewritten, in: tier, pipeline: pipeline)
        XCTAssertTrue(spin(timeout: 10) { found.count == 2 })
        XCTAssertEqual(searches.count, 2)
        XCTAssertEqual(index.faces(of: rewritten), Self.faces)
    }

    /// Searches that wait for the pipeline are dropped when their files are left (one kept), and a key's search of the
    /// photo on screen runs at once, even while idle work is held, in place of its waiting one.
    func testWaitingSearchesAreDroppedAndAKeyLooksAtOnce() throws {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(6)
        pipeline.setFiles(files, index: 1)
        XCTAssertTrue(spin(timeout: 10) { (0...2).allSatisfy { self.has(pipeline, files[$0], .screen) } })
        pipeline.holdsIdleWork = true
        let searches = Searches()
        let index = makeIndex(decoder, searches)
        var found: [ImageFile] = []
        index.onFound = { found.append($0) }
        for file in files[0...2] { index.find(file, in: try XCTUnwrap(pipeline.faceTier(for: file)), pipeline: pipeline) }
        XCTAssertEqual(index.waitingSearches, 3)
        spin(for: 0.2)
        XCTAssertEqual(searches.count, 0, "a search while idle work is held")
        index.cancel(except: [files[1].url], pipeline: pipeline)
        XCTAssertEqual(index.waitingSearches, 1)
        index.find(files[1], in: try XCTUnwrap(pipeline.faceTier(for: files[1])), pipeline: pipeline, now: true)
        XCTAssertEqual(index.waitingSearches, 0)
        XCTAssertTrue(spin(timeout: 10) { found == [files[1]] }, "the key's search did not run")
        pipeline.holdsIdleWork = false
        spin(for: 0.3)
        XCTAssertEqual(searches.count, 1, "a dropped search ran")
        XCTAssertNil(index.faces(of: files[0]))
        index.cancel(pipeline: pipeline)
        XCTAssertEqual(index.faces(of: files[1]), Self.faces, "found faces are kept")
    }

    /// The file written again while its search waits: that search is dropped (never left behind to drop the new one's
    /// entry), and a key's search of the new version lands even when the searches are dropped meanwhile.
    func testAnotherVersionDropsTheSearchThatWaits() throws {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(3)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .screen) })
        pipeline.holdsIdleWork = true
        defer { pipeline.holdsIdleWork = false }
        let searches = Searches()
        let index = makeIndex(decoder, searches)
        var found: [ImageFile] = []
        index.onFound = { found.append($0) }
        let tier = try XCTUnwrap(pipeline.faceTier(for: files[0]))
        index.find(files[0], in: tier, pipeline: pipeline)
        XCTAssertEqual(index.waitingSearches, 1)
        let rewritten = ImageFile(url: files[0].url, name: files[0].name, byteSize: 2000, modified: 2, fileID: files[0].fileID)
        index.find(rewritten, in: tier, pipeline: pipeline, now: true)
        XCTAssertEqual(index.waitingSearches, 0, "the search of the version before still waits")
        index.cancel(pipeline: pipeline)
        XCTAssertTrue(spin(timeout: 10) { found == [rewritten] }, "the key's search was dropped")
        XCTAssertEqual(index.faces(of: rewritten), Self.faces)
        pipeline.holdsIdleWork = false
        spin(for: 0.2)
        XCTAssertEqual(searches.count, 1, "the search of the version before ran")
    }

    /// A file's face tier is its screen tier, even with its full resolution cached; none for a file outside the set.
    func testTheFaceTierIsTheScreenTier() throws {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(3)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .screen) })
        XCTAssertEqual(pipeline.faceTier(for: files[0])?.tier, .screen)
        pipeline.requestFullResolution()
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .full) })
        XCTAssertEqual(pipeline.faceTier(for: files[0])?.tier, .screen, "the screen tier, not the full resolution")
        XCTAssertNil(pipeline.faceTier(for: makeFiles(4)[3]), "a file outside the set")
    }
}

/// `FaceDetector`: Vision loaded at the first search without being linked, every pixel layout read, and the faces of the
/// corpus portraits found left to right where they are shown, in the photo's orientation.
final class FaceDetectorTests: PipelineTestCase {
    func testBuffersWithoutFacesOfEveryLayoutHaveNone() throws {
        XCTAssertTrue(FaceDetector.isAvailable, "Vision was not loaded")
        let pool = PixelBufferPool(device: device)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        for layout in [PixelLayout.rgba8, .bgra8, .argb8, .rgba16, .rgba16f, .bgr10a2] {
            let pixels = try XCTUnwrap(pool.make(width: 640, height: 480, layout: layout, alpha: .opaque, colorSpace: space))
            memset(pixels.baseAddress, 0x60, pixels.byteCount)
            let image = DecodedImage(pixels: pixels, tier: .screen, fullWidth: 640, fullHeight: 480, orientation: .right,
                                     isHDR: layout == .rgba16f, decodeNanos: 0)
            XCTAssertEqual(FaceDetector.faces(in: image), [], "\(layout)")
        }
    }

    /// Without the corpus: the detector hands Vision the pixels at their size with the photo's EXIF orientation, and
    /// turns Vision's boxes (origin bottom left) into the picture as shown (origin top left), left to right.
    func testVisionGetsTheOrientationAndItsBoxesAreShownTopDown() throws {
        let pool = PixelBufferPool(device: device)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let pixels = try XCTUnwrap(pool.make(width: 64, height: 48, layout: .bgra8, alpha: .opaque, colorSpace: space))
        for orientation in [CGImagePropertyOrientation.up, .right, .left, .down, .upMirrored] {
            let image = DecodedImage(pixels: pixels, tier: .screen, fullWidth: 64, fullHeight: 48,
                                     orientation: orientation, isHDR: false, decodeNanos: 0)
            var seen: [(Int, Int, CGImagePropertyOrientation)] = []
            let faces = FaceDetector.faces(in: image) { picture, given in
                seen.append((picture.width, picture.height, given))
                return [CGRect(x: 0.625, y: 0.125, width: 0.25, height: 0.25),
                        CGRect(x: 0.125, y: 0.5, width: 0.25, height: 0.375)]
            }
            XCTAssertEqual(seen.count, 1)
            XCTAssertEqual(seen.first?.0, 64); XCTAssertEqual(seen.first?.1, 48)
            XCTAssertEqual(seen.first?.2, orientation, "Vision must get the EXIF orientation")
            XCTAssertEqual(faces, [CGRect(x: 0.125, y: 0.125, width: 0.25, height: 0.375),
                                   CGRect(x: 0.625, y: 0.625, width: 0.25, height: 0.25)], "\(orientation)")
        }
    }

    /// `$PEEKABOO_CORPUS/faces` (`mise run corpus`): four faces in the Artemis II portrait, five in the ASTP one, left to
    /// right, inside the picture; the copy of the first that is shown turned (EXIF orientation 6) has the same four,
    /// turned with it.
    func testTheCorpusPortraitsFacesAreFound() throws {
        let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? (NSHomeDirectory() + "/Library/Caches/peekaboo-corpus")
        let folder = URL(fileURLWithPath: corpus).appendingPathComponent("faces")
        let upright = folder.appendingPathComponent("faces_artemis2_crew_43mp.jpg")
        let turned = folder.appendingPathComponent("faces_artemis2_crew_exif_orientation6.jpg")
        let crews = folder.appendingPathComponent("faces_astp_crews_54mp.jpg")
        guard [upright, turned, crews].allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("no faces/ in the corpus (mise run corpus)")
        }
        let decoder = ImageIODecoder()
        XCTAssertEqual(try decoder.probe(turned).orientation, .right)
        let pool = PixelBufferPool(device: device)
        func faces(_ url: URL) throws -> [CGRect] {
            try FaceDetector.faces(in: decoder.decode(url, tier: .screen, targetLongSide: 3456, pool: pool))
        }
        let four = try faces(upright)
        XCTAssertEqual(four.count, 4)
        XCTAssertEqual(try faces(crews).count, 5)
        for face in four {
            XCTAssertTrue(CGRect(x: 0, y: 0, width: 1, height: 1).contains(face), "\(face)")
            XCTAssertGreaterThan(face.width, 0.05)
        }
        XCTAssertEqual(four.map(\.midX), four.map(\.midX).sorted(), "left to right")
        // Turned a quarter clockwise: the point (x, y) of the upright picture is at (1 - y, x).
        let expected = four.map { CGPoint(x: 1 - $0.midY, y: $0.midX) }.sorted { $0.x < $1.x }
        let found = try faces(turned)
        XCTAssertEqual(found.count, 4)
        for (face, point) in zip(found, expected) {
            XCTAssertEqual(face.midX, point.x, accuracy: 0.02, "\(found) vs \(expected)")
            XCTAssertEqual(face.midY, point.y, accuracy: 0.02, "\(found) vs \(expected)")
        }
    }
}
