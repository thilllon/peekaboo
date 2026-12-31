import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The viewer's metadata sweep (#168): the whole browsing set's capture metadata, read after the first frame and after
/// the tags, kept through rescans and filters, let go with the folder.
final class MetadataSweepViewerTests: ViewerTestCase {
    /// A JPEG taken at `date` (EXIF `DateTimeOriginal`, with `subsec`), rated `rating`, by a camera.
    @discardableResult
    private func writePhoto(_ name: String, date: String, subsec: String = "5", rating: Int = 2,
                            in directory: URL? = nil) -> URL {
        let url = (directory ?? folder!).appendingPathComponent(name)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [0.4, 0.5, 0.6, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date,
                                             kCGImagePropertyExifSubsecTimeOriginal: subsec] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R6"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCStarRating: rating],
        ]
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "cannot write \(name)")
        return url
    }

    private func date(_ second: Int) -> String { String(format: "2026:06:13 15:04:%02d", second) }

    private func waitForSweep(_ viewer: ViewerWindowController, files: Int, line: UInt = #line) {
        let done = spin(20) {
            viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == files
        }
        XCTAssertTrue(done, "the sweep did not cover the \(files) files: \(viewer.pipeline.metadataPass)", line: line)
    }

    /// Opening a folder reads every photo's capture time, rating and camera, the opened one and its neighbours from the
    /// probes of their decodes.
    func testOpeningAFolderReadsEveryPhotosMetadata() throws {
        let viewer = try makeViewer()
        let urls = (0..<8).map { writePhoto(String(format: "shot%02d.jpg", $0), date: date($0), rating: $0 % 3) }
        openAndWait(viewer, [urls[2]])
        waitForSweep(viewer, files: 8)
        let index = viewer.pipeline.captureIndex
        let base = CaptureMetadata.seconds(exifDate: date(0))!
        for (i, file) in viewer.pipeline.files.enumerated() {
            let metadata = index.metadata(of: file)
            XCTAssertEqual(metadata?.time?.local, base + Double(i) + 0.5, file.name)
            XCTAssertEqual(metadata?.rating, i % 3, file.name)
            XCTAssertEqual(metadata?.camera, "Canon EOS R6", file.name)
        }
        XCTAssertGreaterThanOrEqual(viewer.pipeline.metadataPass.known, 1, "the opened photo's decode was read again")
    }

    /// At launch the first frame comes before the sweep starts, with the tags read or not.
    func testNothingStartsBeforeTheFirstFrame() throws {
        for toml in [nil, "[rating]\nstorage = \"none\"\n"] {
            let viewer = try makeViewer(toml: toml)
            viewer.presentsSynchronously = true
            for i in 0..<6 { writePhoto(String(format: "p%02d.jpg", i), date: date(i)) }
            var startedAtFirstFrame: Bool?
            viewer.tracksFrames = true
            viewer.onFrameCommitted = { [unowned viewer] record in
                guard record.file != nil, startedAtFirstFrame == nil else { return }
                startedAtFirstFrame = viewer.pipeline.metadataThreadStarted
            }
            viewer.open([folder])
            viewer.presentsSynchronously = false
            XCTAssertEqual(startedAtFirstFrame, false, "the sweep started before the first frame (\(toml ?? "tags"))")
            waitForSweep(viewer, files: 6)
            viewer.window?.close()
            spin(0.05)
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// A rescan gives the sweep the folder again: what it knows stays, only the new photo is read (unless its decode
    /// read it first).
    func testARescanKeepsWhatIsKnown() throws {
        let viewer = try makeViewer()
        let urls = (0..<5).map { writePhoto(String(format: "shot%02d.jpg", $0), date: date($0)) }
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 5)
        writePhoto("shot05.jpg", date: date(5), rating: 5)
        XCTAssertTrue(spin(30) { viewer.pipeline.files.count == 6 }, "no rescan")
        waitForSweep(viewer, files: 6)
        XCTAssertGreaterThanOrEqual(viewer.pipeline.metadataPass.known, 5)
        XCTAssertLessThanOrEqual(viewer.pipeline.metadataPass.read, 1, "\(viewer.pipeline.metadataPass)")
        let added = try XCTUnwrap(viewer.pipeline.files.last)
        XCTAssertEqual(added.name, "shot05.jpg")
        XCTAssertEqual(viewer.pipeline.captureIndex.metadata(of: added)?.rating, 5)
    }

    /// With a filter on, the sweep still covers every photo of the folder, not only those the filter keeps.
    func testAFilterKeepsTheWholeFolderSwept() throws {
        let viewer = try makeViewer()
        let urls = (0..<6).map { writePhoto(String(format: "shot%02d.jpg", $0), date: date($0)) }
        let ops = FileOperations()
        for url in [urls[1], urls[4]] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        guard [urls[1], urls[4]].allSatisfy(FileOperations.isPicked) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[1]])
        waitForSweep(viewer, files: 6)
        XCTAssertTrue(spin(10) { viewer.perform(.picksOnly); return viewer.isPicksOnly }, "no picks-only view")
        writePhoto("shot06.jpg", date: date(6))
        // The rescan's tag read and sweep: every photo, the new one included, though the view browses two.
        waitForSweep(viewer, files: 7)
        XCTAssertEqual(viewer.pipeline.files.count, 2)
        let all = try FolderScanner.scan(folder)
        XCTAssertEqual(all.count, 7)
        for file in all { XCTAssertNotNil(viewer.pipeline.captureIndex.metadata(of: file), file.name) }
    }

    /// Another folder's photos replace the first one's: nothing is kept of a folder no longer browsed.
    func testAnotherFolderLetsTheFirstOneGo() throws {
        let viewer = try makeViewer()
        let first = (0..<4).map { writePhoto(String(format: "a%02d.jpg", $0), date: date($0)) }
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let second = (0..<3).map { writePhoto(String(format: "b%02d.jpg", $0), date: date(10 + $0), in: other) }
        openAndWait(viewer, [first[0]])
        waitForSweep(viewer, files: 4)
        let firstFiles = viewer.pipeline.files
        openAndWait(viewer, [second[0]])
        waitForSweep(viewer, files: 3)
        XCTAssertEqual(viewer.pipeline.captureIndex.count, 3)
        for file in firstFiles { XCTAssertNil(viewer.pipeline.captureIndex.metadata(of: file), file.name) }
        // An empty folder: nothing at all.
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        viewer.open([empty])
        XCTAssertTrue(spin(10) { viewer.pipeline.files.isEmpty && viewer.pipeline.captureIndex.count == 0 })
    }
}
