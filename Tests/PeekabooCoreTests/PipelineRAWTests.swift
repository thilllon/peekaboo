import CoreGraphics
import XCTest
@testable import PeekabooCore

/// Test double of a camera RAW decoder (#97): a 4000 × 3000 RAW whose full tier is its full-size JPEG, or with
/// `fromRAW` its RAW decode; the files `withoutJPEG` names hold no full-size JPEG, and those `withoutScreenJPEG` names
/// not even one that covers the screen tier (a Sony ARW: every tier is a RAW decode). Records the full tier's decodes.
final class RAWDecoder: ImageDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(name: String, fromRAW: Bool)] = []
    private var held: Bool?
    var withoutJPEG: Set<String> = []
    var withoutScreenJPEG: Set<String> = []
    /// How long a full tier takes from the full-size JPEG and from the RAW data (the cost model learns them).
    var fullJPEGMs = 0.0, fullRAWMs = 0.0
    var fullSize = (width: 4000, height: 3000)

    var fullDecodes: [(name: String, fromRAW: Bool)] { lock.withLock { calls } }
    /// Full-tier decodes of this kind (`fromRAW`) wait on their thread until it is nil again.
    var hold: Bool? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    func probe(_ url: URL) throws -> ImageInfo {
        ImageInfo(pixelWidth: fullSize.width, pixelHeight: fullSize.height, orientation: .up, typeIdentifier: "com.nikon.raw-image", hasAlpha: false,
                  hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil, fromRAW: false)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                fromRAW: Bool) throws -> DecodedImage {
        let name = url.lastPathComponent
        let noScreenJPEG = withoutScreenJPEG.contains(name), noJPEG = noScreenJPEG || withoutJPEG.contains(name)
        var source = noScreenJPEG ? RAWSource.rawOnly : .jpeg
        if tier == .full {
            lock.withLock { calls.append((name, fromRAW)) }
            while hold == fromRAW { usleep(1000) }
            source = noJPEG ? .rawOnly : fromRAW ? .raw : .jpeg
            let ms = source == .jpeg ? fullJPEGMs : fullRAWMs
            if ms > 0 { usleep(useconds_t(ms * 1000)) }
        }
        let side = tier == .preview ? 64 : tier == .screen ? 128 : 256
        guard let pixels = pool.make(width: side, height: side * 3 / 4, layout: .bgra8, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw DecodeError.outOfMemory }
        return DecodedImage(pixels: pixels, tier: tier, fullWidth: fullSize.width, fullHeight: fullSize.height, orientation: .up,
                            isHDR: false, decodeNanos: 1_000_000, rawSource: source)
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
        // At least that one: a neighbour's preview that lands after its screen tier counts too.
        XCTAssertGreaterThanOrEqual(pipeline.stats.wasted, wasted + 1)
        XCTAssertEqual(decoder.fullDecodes.map(\.fromRAW), [false, true])
    }

    /// Files of these names, in this order (`makeFiles` gives every file one extension).
    private func files(_ names: [String]) -> [ImageFile] {
        names.enumerated().map { i, name in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name)"), name: name, byteSize: 1000, modified: 1,
                      fileID: UInt64(i + 1))
        }
    }

    /// The speculative full tier of a pause takes a RAW only at the cost of the kind its full tier is expected to be
    /// (#97): a NEF once the NEFs are known to hold a full-size JPEG (measured cheap), never a RAF or an ARW on the
    /// strength of the NEFs' JPEG, and the RAW decodes asked for leave the JPEG's estimate alone. With one estimate for
    /// both kinds, the RAF's RAW would be decoded ahead after the NEF's JPEG, and the NEFs no longer after two RAW decodes.
    func testTheSpeculativeFullTierEstimatesARAWByItsKind() {
        let decoder = RAWDecoder()
        decoder.fullJPEGMs = 5
        decoder.fullRAWMs = 1200
        decoder.fullSize = (12_000, 9000)  // a RAW decode not measured yet is estimated at 2 s
        decoder.withoutJPEG = ["d.raf", "e.raf"]
        decoder.withoutScreenJPEG = ["f.arw"]
        let pipeline = makePipeline(decoder) { config in
            config.tuning.fullDwellMs = 50  // and no rhythm: the speculative full tier 50 ms into every pause
            config.tuning.fullDwellRhythm = 0
            config.tuning.fullMaxCostMs = 600  // the JPEG's 5 ms can be 200 on a loaded machine
        }
        let files = files(["a.nef", "b.nef", "c.nef", "d.raf", "e.raf", "f.arw"])
        func decodes(_ name: String) -> [Bool] { decoder.fullDecodes.filter { $0.name == name }.map(\.fromRAW) }
        func pause(at i: Int, file: StaticString = #filePath, line: UInt = #line) {
            if pipeline.index != i { pipeline.navigate(to: i, isRepeat: false) }
            XCTAssertTrue(spin { self.has(pipeline, files[i], .screen) }, file: file, line: line)
            spin(for: 0.3)
        }
        pipeline.setFiles(files, index: 0)
        pause(at: 0)
        XCTAssertEqual(decodes("a.nef"), [], "not known to hold a full-size JPEG: estimated as its RAW decode")
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.full(pipeline, files[0]) == .jpeg })
        pause(at: 1)
        XCTAssertTrue(spin { decodes("b.nef") == [false] }, "a NEF like the one before: its full-size JPEG, decoded ahead")
        XCTAssertTrue(spin { self.full(pipeline, files[1]) == .jpeg })

        pause(at: 3)
        XCTAssertEqual(decodes("d.raf"), [], "a RAF is not estimated by the NEFs' JPEG")
        pipeline.requestFullResolution()
        XCTAssertTrue(spin { self.full(pipeline, files[3]) == .rawOnly })
        pause(at: 4)
        XCTAssertEqual(decodes("e.raf"), [], "nor after a RAF's RAW decode")
        pause(at: 5)
        XCTAssertEqual(decodes("f.arw"), [], "nor an ARW, whose screen tier already is a RAW decode")
        XCTAssertTrue(pipeline.holdsNoFullSizeJPEG(files[5]))
        XCTAssertTrue(pipeline.holdsNoFullSizeJPEG(files[3]))
        XCTAssertFalse(pipeline.holdsNoFullSizeJPEG(files[4]), "not known before its own tiers tell")

        // b.nef's RAW decode, asked for: the NEFs' JPEG stays cheap, and c.nef's is decoded ahead.
        pause(at: 1)
        pipeline.setDecodesRAW(true, for: files[1])
        XCTAssertTrue(spin { self.full(pipeline, files[1]) == .raw })
        XCTAssertFalse(pipeline.holdsNoFullSizeJPEG(files[1]))
        pause(at: 2)
        XCTAssertTrue(spin { decodes("c.nef") == [false] }, "\(decoder.fullDecodes)")
        // d.raf's RAW decode was not asked for: the decoder found no full-size JPEG.
        XCTAssertEqual(decodes("a.nef") + decodes("b.nef") + decodes("d.raf"), [false, false, true, false])
    }

    /// The cost model learns a RAW's full tier from its full-size JPEG apart from its RAW decode, and which RAWs of an
    /// extension and size held one last.
    func testTheCostModelLearnsAFullSizeJPEGApart() {
        var costs = CostModel()
        let nef = "a.NEF", raf = "b.raf"
        XCTAssertEqual(costs.estimate(family: .rawJPEG, megapixels: 46, tier: .full),
                       costs.estimate(family: .raw, megapixels: 46, tier: .full), "seeded as the RAW decode")
        costs.record(family: .rawJPEG, megapixels: 46, tier: .full, ms: 126, concurrency: 1)
        costs.record(family: .raw, megapixels: 46, tier: .full, ms: 576, concurrency: 1)
        XCTAssertEqual(costs.estimate(family: .rawJPEG, megapixels: 46, tier: .full), 126, accuracy: 0.001)
        XCTAssertEqual(costs.estimate(family: .raw, megapixels: 46, tier: .full), 576, accuracy: 0.001)
        XCTAssertEqual(costs.estimate(family: .raw, megapixels: 61, tier: .full), 576, accuracy: 0.001,
                       "another bucket falls back to the RAW decodes, not to the JPEG")
        XCTAssertNil(costs.fullSizeJPEG(kind: .init(name: nef, megapixels: 46)))
        costs.noteFullSizeJPEG(true, kind: .init(name: nef, megapixels: 45.7))
        costs.noteFullSizeJPEG(false, kind: .init(name: raf, megapixels: 26))
        XCTAssertEqual(costs.fullSizeJPEG(kind: .init(name: "c.nef", megapixels: 46)), true, "case aside")
        XCTAssertNil(costs.fullSizeJPEG(kind: .init(name: nef, megapixels: 24)), "another size")
        XCTAssertEqual(costs.fullSizeJPEG(kind: .init(name: raf, megapixels: 26)), false)
        XCTAssertEqual(CostModel.RAWKind(name: "IMG_0042.CR3", megapixels: 45).ext, "cr3")
        XCTAssertEqual(CostModel.RAWKind(name: "no extension", megapixels: 45).ext, "")
    }
}
