import CoreGraphics
import XCTest
@testable import PeekabooCore

/// Test double of a camera RAW decoder (#97): a 4000 × 3000 RAW whose full tier is its full-size JPEG, or with
/// `fromRAW` its RAW decode; the files `withoutJPEG` names hold no full-size JPEG. Records the full tier's decodes.
final class RAWDecoder: ImageDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(name: String, fromRAW: Bool)] = []
    private var held: Bool?
    var withoutJPEG: Set<String> = []

    var fullDecodes: [(name: String, fromRAW: Bool)] { lock.withLock { calls } }
    /// Full-tier decodes of this kind (`fromRAW`) wait on their thread until it is nil again.
    var hold: Bool? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    func probe(_ url: URL) throws -> ImageInfo {
        ImageInfo(pixelWidth: 4000, pixelHeight: 3000, orientation: .up, typeIdentifier: "com.nikon.raw-image", hasAlpha: false,
                  hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil, fromRAW: false)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                fromRAW: Bool) throws -> DecodedImage {
        var source = RAWSource.jpeg
        if tier == .full {
            lock.withLock { calls.append((url.lastPathComponent, fromRAW)) }
            while hold == fromRAW { usleep(1000) }
            source = withoutJPEG.contains(url.lastPathComponent) ? .rawOnly : fromRAW ? .raw : .jpeg
        }
        let side = tier == .preview ? 64 : tier == .screen ? 128 : 256
        guard let pixels = pool.make(width: side, height: side * 3 / 4, layout: .bgra8, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw DecodeError.outOfMemory }
        return DecodedImage(pixels: pixels, tier: tier, fullWidth: 4000, fullHeight: 3000, orientation: .up, isHDR: false,
                            decodeNanos: 1_000_000, rawSource: source)
    }
}

/// A camera RAW's full tier in the pipeline (#97): the full-size JPEG while `PipelineConfig.embeddedJPEG` is on, else
/// the RAW decode; a file's own switch (`setDecodesRAW`, `view.raw`) wins. The full tier of the other kind stays cached
/// until its replacement lands, one of the other kind that lands late is dropped, and a RAW without a full-size JPEG
/// is never decoded again for a switch.
final class PipelineRAWTests: PipelineTestCase {
    private func full(_ pipeline: ImagePipeline, _ file: ImageFile) -> RAWSource? {
        let best = pipeline.best(for: file)
        return best?.tier == .full ? best?.rawSource : nil
    }

    func testTheSwitchDecodesTheFullTierOfTheImageOnScreenAgain() {
        let decoder = RAWDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(3, ext: "nef")
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .jpeg }, "the full-size JPEG")
        XCTAssertFalse(pipeline.decodesRAW(files[0]))

        decoder.hold = true
        pipeline.setDecodesRAW(true, for: files[0])
        XCTAssertTrue(pipeline.decodesRAW(files[0]))
        XCTAssertFalse(pipeline.decodesRAW(files[1]), "the other photos follow the setting")
        XCTAssertTrue(spin { decoder.fullDecodes.count == 2 })
        XCTAssertEqual(full(pipeline, files[0]), .jpeg, "the JPEG stays until the RAW decode lands")
        decoder.hold = nil
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .raw }, "the RAW decode")

        // The set listed again (a rescan): the switch stays with the file.
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(pipeline.decodesRAW(files[0]))
        pipeline.setDecodesRAW(false, for: files[0])
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .jpeg })
        XCTAssertEqual(decoder.fullDecodes.map(\.fromRAW), [false, true, false])
        // A photo that is not on screen gets the switch, and its full tier with the next request.
        pipeline.setDecodesRAW(true, for: files[1])
        spin(for: 0.1)
        XCTAssertEqual(decoder.fullDecodes.count, 3)
    }

    /// A RAW without a full-size JPEG (Sony ARW, Fujifilm RAF) has one full tier, its RAW decode: switching it decodes
    /// nothing.
    func testARAWWithoutAFullSizeJPEGKeepsItsFullTier() {
        let decoder = RAWDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(2, ext: "arw")
        decoder.withoutJPEG = [files[0].name]
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .rawOnly })
        pipeline.setDecodesRAW(true, for: files[0])
        spin(for: 0.1)
        pipeline.setDecodesRAW(false, for: files[0])
        spin(for: 0.1)
        XCTAssertEqual(decoder.fullDecodes.count, 1)
        XCTAssertEqual(full(pipeline, files[0]), .rawOnly)
    }

    /// `embeddedJPEG` off: the RAW decode. Turned on while the image on screen shows its full tier, the JPEG replaces it;
    /// a file's switch wins over the setting either way.
    func testTheSettingChoosesForEveryFileTheSwitchDoesNotName() {
        let decoder = RAWDecoder()
        let pipeline = makePipeline(decoder) { $0.embeddedJPEG = false }
        let files = makeFiles(2, ext: "nef")
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        XCTAssertTrue(pipeline.decodesRAW(files[0]))
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .raw })

        var config = pipeline.config
        config.embeddedJPEG = true
        pipeline.updateConfig(config)
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .jpeg }, "the full tier requested follows the setting")
        pipeline.setDecodesRAW(true, for: files[0])
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .raw })
        config.embeddedJPEG = false
        pipeline.updateConfig(config)
        config.embeddedJPEG = true
        pipeline.updateConfig(config)
        spin(for: 0.1)
        XCTAssertEqual(full(pipeline, files[0]), .raw, "the switch wins")
        XCTAssertEqual(decoder.fullDecodes.map(\.fromRAW), [true, false, true])
    }

    /// A full tier decoded before the switch lands after it: dropped (never cached, never delivered), and the one the
    /// switch asks for follows.
    func testAFullTierOfTheOtherKindThatLandsLateIsDropped() {
        let decoder = RAWDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(2, ext: "nef")
        var delivered: [RAWSource?] = []
        pipeline.onDecoded = { file, image in if file == files[0], image.tier == .full { delivered.append(image.rawSource) } }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        decoder.hold = false
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { decoder.fullDecodes.count == 1 })
        pipeline.setDecodesRAW(true, for: files[0])
        let wasted = pipeline.stats.wasted
        decoder.hold = nil
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .raw })
        XCTAssertEqual(delivered, [.raw], "the JPEG that landed late was dropped")
        XCTAssertEqual(pipeline.stats.wasted, wasted + 1)
        XCTAssertEqual(decoder.fullDecodes.map(\.fromRAW), [false, true])
    }
}
