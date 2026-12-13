import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// `[rating] xmp` (#108) on a headless viewer: ratings the camera stored in the photos and those of RAW sidecars count,
/// filter and show like Finder-tag ratings, a Finder tag's rating wins, and a RAW's rating, label and flag go to its
/// sidecar in the background, undo included, without a rescan of the folder. Off, nothing of it happens.
final class XMPRatingTests: ViewerTestCase {
    private static let on = "[rating]\nxmp = true\n"

    private func hudParts(_ viewer: ViewerWindowController) -> [String] {
        let content: HUDContent? = property(hud(viewer), "content")
        return (content?.line ?? "").components(separatedBy: "  ·  ")
    }

    private func picks(_ viewer: ViewerWindowController) -> PickSet { property(viewer, "picks") ?? PickSet() }

    /// A JPEG the camera rated `rating` (IPTC `StarRating`, as ImageIO reports `xmp:Rating`).
    @discardableResult
    private func writePhoto(_ name: String, rating: Int?) -> URL {
        let url = folder.appendingPathComponent(name)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [0.4, 0.5, 0.6, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        var properties: [CFString: Any] = [:]
        if let rating { properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCStarRating: rating] }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "cannot write \(name)")
        return url
    }

    private func waitForSweep(_ viewer: ViewerWindowController, files: Int, line: UInt = #line) {
        XCTAssertTrue(spin(20) { viewer.pipeline.isMetadataComplete && viewer.pipeline.metadataPass.files == files },
                      "the sweep did not cover the \(files) files", line: line)
        drainMainQueue()
    }

    private func requireTags(_ url: URL) throws {
        try FileOperations().setTags(FileOperations.Tags(names: ["probe"]), of: url)
        guard !FileOperations.tags(of: url).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        try FileOperations().setTags(FileOperations.Tags(), of: url)
    }

    /// The camera's ratings count (`★3+`), filter and show (`★★★★ in file`); a Finder tag's rating replaces one, and
    /// cleared, the camera's shows again.
    func testInCameraRatingsCountFilterAndShowWithTheSetting() throws {
        let viewer = try makeViewer(toml: Self.on)
        let urls = (0..<6).map { writePhoto(String(format: "shot%02d.jpg", $0), rating: [nil, 4, 2, 5, 0, 3][$0]) }
        try requireTags(urls[0])
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 6)
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 3 }, "\(hudParts(viewer))")
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 4)
        XCTAssertTrue(hudParts(viewer).contains("★3+ 3"), "\(hudParts(viewer))")

        viewer.perform(.next)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        // A Finder tag's rating wins; cleared, the camera's counts and shows again.
        viewer.perform(.rate(1))
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 2 })
        XCTAssertTrue(spin(5) { !self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        viewer.perform(.rate(0))
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 3) == 3 })
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ in file") }, "\(hudParts(viewer))")
        XCTAssertEqual(try Data(contentsOf: urls[1]).count > 0, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: XMPSidecar.url(for: urls[1]).path), "a JPEG takes no sidecar")

        // The filter keeps them.
        viewer.perform(.filter("rating:3"))
        XCTAssertEqual(viewer.pipeline.files.map(\.name).sorted(), ["shot01.jpg", "shot03.jpg", "shot05.jpg"])
    }

    /// Without the setting the camera's ratings are not counted.
    func testWithoutTheSettingTheFilesOwnRatingsAreLeftOut() throws {
        let viewer = try makeViewer()
        let urls = (0..<4).map { writePhoto(String(format: "shot%02d.jpg", $0), rating: 4) }
        try requireTags(urls[0])
        try Data("<x xmp:Rating=\"5\"/>".utf8).write(to: folder.appendingPathComponent("a.xmp"))
        openAndWait(viewer, [urls[0]])
        waitForSweep(viewer, files: 4)
        spin(0.2)
        XCTAssertEqual(picks(viewer).ratedCount(atLeast: 1), 0)
        XCTAssertFalse(hudParts(viewer).contains { $0.contains("in file") }, "\(hudParts(viewer))")
    }

    /// Two RAWs (their bytes are no image: a decoder stands for them), the second with Lightroom's sidecar.
    private func writeRAWs() throws -> [URL] {
        let urls = try ["a.nef", "b.nef"].map { name in
            let url = folder.appendingPathComponent(name)
            try Data("RAW".utf8).write(to: url)
            return url
        }
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\" xmlns:crs=\"http://ns.adobe.com/camera-raw-settings/1.0/\" xmp:Rating=\"4\" crs:Exposure2012=\"+0.35\"/></rdf:RDF></x:xmpmeta>".utf8)
            .write(to: XMPSidecar.url(for: urls[1]))
        return urls
    }

    private func sidecar(_ raw: URL) -> CGImageMetadata? {
        guard let data = try? Data(contentsOf: XMPSidecar.url(for: raw)) else { return nil }
        return CGImageMetadataCreateFromXMPData(data as CFData)
    }

    private func value(_ raw: URL, _ path: String) -> String? {
        sidecar(raw).flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, path as CFString) as String? }
    }

    /// A sidecar's rating is read; a RAW's rating, label and flag are written to its sidecar, undo too, and the folder is
    /// not listed again for it.
    func testARAWsSidecarIsReadAndWrittenWithoutARescan() throws {
        let viewer = try makeViewer(toml: Self.on, decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try writeRAWs()
        try requireTags(raws[0])
        openAndWait(viewer, [raws[0]])
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 4) == 1 }, "b's sidecar rating")
        XCTAssertTrue(hudParts(viewer).contains("★3+ 1"), "\(hudParts(viewer))")
        spin(0.3)  // the listing's own events
        let compared = viewer.rescanStats.compared

        viewer.perform(.rate(3))
        viewer.perform(.label("red"))
        viewer.perform(.flag("pick"))
        XCTAssertTrue(spin(5) { self.value(raws[0], "xmpDM:pick") == "1" }, "the sidecar was not written")
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3")
        XCTAssertEqual(value(raws[0], "xmp:Label"), "Red")
        viewer.perform(.undo)
        XCTAssertTrue(spin(5) { self.value(raws[0], "xmpDM:pick") == nil }, "the undo of the pick")
        XCTAssertEqual(value(raws[0], "xmp:Rating"), "3")

        // b: Lightroom's sidecar keeps its develop settings; its rating cleared here is cleared there.
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { self.hudParts(viewer).contains("★★★★ XMP") }, "\(hudParts(viewer))")
        viewer.perform(.rate(0))
        XCTAssertTrue(spin(5) { self.value(raws[1], "xmp:Rating") == "0" })
        XCTAssertEqual(value(raws[1], "crs:Exposure2012"), "+0.35")
        XCTAssertTrue(spin(5) { self.picks(viewer).ratedCount(atLeast: 1) == 1 }, "a's 3 alone")
        XCTAssertFalse(hudParts(viewer).contains("★★★★ XMP"), "\(hudParts(viewer))")

        spin(0.4)
        XCTAssertEqual(viewer.rescanStats.compared, compared, "a sidecar write listed the folder again")
        XCTAssertEqual(try String(contentsOf: raws[0], encoding: .utf8), "RAW", "the RAW itself is never written")
        XCTAssertFalse(viewer.isRunningFileOperation)
    }

    /// Off: no sidecar is written.
    func testWithoutTheSettingNoSidecarIsWritten() throws {
        let viewer = try makeViewer(decoder: RAWFullTierTests.CameraRAWDecoder())
        let raws = try writeRAWs()
        try requireTags(raws[0])
        openAndWait(viewer, [raws[0]])
        viewer.perform(.rate(3))
        viewer.perform(.flag("pick"))
        spin(0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: XMPSidecar.url(for: raws[0]).path))
    }
}
