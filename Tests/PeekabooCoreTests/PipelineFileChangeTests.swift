import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooCore

/// Reads the file and "decodes" it into a buffer whose first 8 bytes hold the number of bytes read, like a decoder
/// that renders a truncated file as far as it goes. An empty file fails, like ImageIO on a file not written yet.
final class FileContentDecoder: ImageDecoder, @unchecked Sendable {
    let delayMs: Double

    init(delayMs: Double = 2) { self.delayMs = delayMs }

    func probe(_ url: URL) throws -> ImageInfo {
        ImageInfo(pixelWidth: 4000, pixelHeight: 3000, orientation: .up, typeIdentifier: "public.jpeg", hasAlpha: false,
                  hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        let data = try Data(contentsOf: url)
        usleep(useconds_t(delayMs * 1000))
        guard !data.isEmpty else { throw DecodeError.unreadable(url.lastPathComponent) }
        guard let pixels = pool.make(width: 64, height: 48, layout: .bgra8, alpha: .opaque,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw DecodeError.outOfMemory }
        pixels.baseAddress.storeBytes(of: Int64(data.count), as: Int64.self)
        return DecodedImage(pixels: pixels, tier: tier, fullWidth: 4000, fullHeight: 3000, orientation: .up, isHDR: false,
                            decodeNanos: 0)
    }

    /// Bytes of the file the cached tier was decoded from.
    static func decodedBytes(_ image: DecodedImage?) -> Int64? { image?.pixels.baseAddress.load(as: Int64.self) }
}

/// `FileContentDecoder` whose first screen-tier decode of the files named fails, as on a file still being written.
final class FirstScreenFailsDecoder: ImageDecoder, @unchecked Sendable {
    private let base = FileContentDecoder()
    private let names: Set<String>
    private let lock = NSLock()
    private var failed: Set<String> = []

    init(names: Set<String>) { self.names = names }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        let name = url.lastPathComponent
        if tier == .screen, names.contains(name), lock.withLock({ failed.insert(name).inserted }) {
            throw DecodeError.unreadable(name)
        }
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }
}

/// Reads the first byte of a file into its pixels. The first screen-tier decode of `held` runs `before` ahead of opening the
/// file and `after` once it has read it, on the decoding thread.
final class FirstByteDecoder: ImageDecoder, @unchecked Sendable {
    private let base = FileContentDecoder()
    private let held: String
    private let before: @Sendable () -> Void, after: @Sendable () -> Void
    private let lock = NSLock()
    private var calls: [(name: String, tier: Tier)] = []
    /// The files that cannot be decoded, whatever they hold.
    private let broken: String

    init(holding held: String = "", broken: String = "", before: @escaping @Sendable () -> Void = {}, after: @escaping @Sendable () -> Void = {}) {
        (self.held, self.broken, self.before, self.after) = (held, broken, before, after)
    }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        let name = url.lastPathComponent
        let isHeld = tier == .screen && name == held && screens(of: name) == 0
        lock.withLock { calls.append((name, tier)) }
        if isHeld { before() }
        let byte = (try? Data(contentsOf: url))?.first
        if isHeld { after() }
        let image = try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
        guard let byte, name != broken else { throw DecodeError.unreadable(name) }
        image.pixels.baseAddress.storeBytes(of: byte, as: UInt8.self)
        return image
    }

    /// The decodes of the file named `name` so far, and those of its screen tier.
    func decodes(of name: String) -> Int { lock.withLock { calls.filter { $0.name == name }.count } }
    func screens(of name: String) -> Int { lock.withLock { calls.filter { $0.name == name && $0.tier == .screen }.count } }
}

/// QuickLook as it is with a name that passes to another file while it makes the picture: it files the picture under the file
/// that had the name when it was asked, and opens the name later (that of `held`, once let go).
private final class LateQuickLook: @unchecked Sendable {
    private let held: String
    private let lock = NSCondition()
    private var isHeld = true
    private var pictures: [UInt64: UInt8] = [:], making: Set<UInt64> = []
    private var names: [String] = []

    init(holding held: String) { self.held = held }

    /// The names it was asked for so far.
    var asked: [String] { lock.withLock { names } }
    var isHolding: Bool { lock.withLock { isHeld && !making.isEmpty } }
    func letGo() { lock.withLock { isHeld = false; lock.broadcast() } }

    func preview(_ url: URL, _ pool: PixelBufferPool) -> DecodedImage? {
        guard let id = FileStamp.read(url)?.fileID else { return nil }
        lock.lock()
        names.append(url.lastPathComponent)
        while making.contains(id) { lock.wait() }
        if pictures[id] == nil {
            if url.lastPathComponent == held, isHeld {
                making.insert(id)
                while isHeld { lock.wait() }
                making.remove(id)
                lock.broadcast()
            }
            pictures[id] = (try? Data(contentsOf: url))?.first
        }
        let picture = pictures[id]
        lock.unlock()
        guard let picture, let pixels = pool.make(width: 64, height: 48, layout: .bgra8, alpha: .opaque,
                                                  colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        pixels.baseAddress.storeBytes(of: picture, as: UInt8.self)
        return DecodedImage(pixels: pixels, tier: .preview, fullWidth: 4000, fullHeight: 3000, orientation: .up, isHDR: false,
                            decodeNanos: 0)
    }
}

/// The cache follows the file on disk, not the listing: a file being copied in, or rewritten in place, raises no
/// event on its directory once it exists.
final class PipelineFileChangeTests: PipelineTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-change-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    private func write(_ name: String, bytes: Int, age: TimeInterval? = nil) throws {
        try Data(repeating: 0x5A, count: bytes).write(to: url(name))
        if let age { try setAge(name, age) }
    }

    private func append(_ name: String, bytes: Int) throws {
        let handle = try FileHandle(forWritingTo: url(name))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0xA5, count: bytes))
        try handle.close()
    }

    private func setAge(_ name: String, _ age: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url(name).path)
    }

    private func decodedBytes(_ pipeline: ImagePipeline, _ file: ImageFile) -> Int64? {
        FileContentDecoder.decodedBytes(pipeline.best(for: file))
    }

    /// A copy in progress is listed (and prefetched) at its partial size. When the copy finishes, the file is decoded
    /// again and the listing entry catches up, without any directory event or rescan.
    func testPartialFileIsDecodedAgainWhenTheCopyCompletes() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 400)
        try write("c.jpg", bytes: 1000, age: 3600)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder())
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.decodedBytes(pipeline, files[1]) == 400 }, "the partial file is prefetched")
        try append("b.jpg", bytes: 600)
        XCTAssertTrue(spin(timeout: 5) { self.decodedBytes(pipeline, files[1]) == 1000 },
                      "still showing the partial decode: \(String(describing: decodedBytes(pipeline, files[1]))) bytes")
        XCTAssertEqual(pipeline.files[1].byteSize, 1000, "the listing entry follows the file")
        XCTAssertGreaterThan(pipeline.stats.changedOnDisk, 0)
        XCTAssertEqual(decodedBytes(pipeline, files[0]), 1000)
    }

    /// A decode that overlaps a write matches no version of the file: it is not cached, and the file is decoded again
    /// once nothing has been written for a while.
    func testDecodeRacingAWriteIsRepeatedOnceTheFileIsQuiet() throws {
        try write("a.jpg", bytes: 100)
        let files = try FolderScanner.scan(directory)
        // No speculative full decode: it would read the file again and hide a stale screen tier.
        let pipeline = makePipeline(FileContentDecoder(delayMs: 300)) { $0.tuning.fullMaxCostMs = 0 }
        pipeline.setFiles(files, index: 0)
        spin(for: 0.1)
        try append("a.jpg", bytes: 100)  // during the decode
        XCTAssertTrue(spin(timeout: 5) { self.decodedBytes(pipeline, files[0]) == 200 },
                      "cached \(String(describing: decodedBytes(pipeline, files[0]))) bytes")
    }

    /// An empty file (just created by a copy) fails to decode. That is not reported, and once the file is written it
    /// is decoded.
    func testFailureWhileTheFileIsWrittenIsRetried() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 0)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder())
        var failed: [String] = []
        pipeline.onFailed = { file, _ in failed.append(file.name) }
        pipeline.setFiles(files, index: 1)
        spin(for: 0.2)
        try append("b.jpg", bytes: 800)
        XCTAssertTrue(spin(timeout: 5) { self.decodedBytes(pipeline, files[1]) == 800 }, "never retried")
        XCTAssertEqual(failed, [], "reported as broken while it was being written")
    }

    /// A file that stays broken once written is reported, after the settle time.
    func testFileThatStaysBrokenIsReported() throws {
        try write("a.jpg", bytes: 0)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder())
        var failed: [String] = []
        pipeline.onFailed = { file, _ in failed.append(file.name) }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 5) { !failed.isEmpty })
        XCTAssertEqual(failed.first, "a.jpg")
        spin(for: 0.6)
        XCTAssertEqual(pipeline.pendingRechecks, 0, "a settled file is not rechecked forever")
    }

    /// An editor that saves over the file in place (keeping an old modification time here) changes it without a
    /// directory event: coming back to it decodes the new content.
    func testInPlaceEditIsNoticedOnArrival() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 1000, age: 3600)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder()) { $0.tuning.fullMaxCostMs = 0 }  // see above
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.decodedBytes(pipeline, files[0]) == 1000 && self.has(pipeline, files[1], .screen) })
        spin(for: 0.1)
        pipeline.navigate(to: 1, isRepeat: false)
        try write("a.jpg", bytes: 2000, age: 3500)
        spin(for: 0.1)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertTrue(spin(timeout: 3) { self.decodedBytes(pipeline, files[0]) == 2000 },
                      "still the old content: \(String(describing: decodedBytes(pipeline, files[0]))) bytes")
    }

    // MARK: A photo the app turned (#126)

    /// While the app writes to a photo, and until it has said what became of it, the photo is the one that was decoded. Then it
    /// has the same pixels, turned, and nothing decodes them again.
    func testAPhotoTheAppTurnsKeepsItsPixels() throws {
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try write(name, bytes: 1000, age: 3600) }
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder()) { $0.tuning.fullMaxCostMs = 0 }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { files.allSatisfy { self.has(pipeline, $0, .screen) } })
        let image = try XCTUnwrap(pipeline.best(for: files[0])), decodes = pipeline.stats.decodes
        var isWriting = true
        pipeline.isBeingWritten = { isWriting && $0 == files[0] }
        try write("a.jpg", bytes: 1036, age: 3500)
        try write("b.jpg", bytes: 2000, age: 3500)
        for i in [1, 0, 1, 0] {  // it looks at a photo that is come to
            pipeline.navigate(to: i, isRepeat: false)
            spin(for: 0.1)
        }
        // Every tier of it, before the decodes are counted: the larger one lands after its preview.
        XCTAssertTrue(spin(timeout: 3) { self.decodedBytes(pipeline, files[1]) == 2000 && pipeline.isDecodingDone },
                      "another app's photo is decoded")
        XCTAssertTrue(pipeline.best(for: files[0])?.pixels === image.pixels)
        XCTAssertEqual(FileStamp(pipeline.files[0]), FileStamp(files[0]))

        isWriting = false
        let turned = FileOperations.Turned(url: files[0].url, by: .right, was: try XCTUnwrap(FileStamp(files[0])),
                                           now: try XCTUnwrap(FileStamp.read(url("a.jpg"))))
        let revision = pipeline.filesRevision, others = pipeline.stats.decodes
        XCTAssertGreaterThan(others, decodes)
        XCTAssertTrue(pipeline.take(turned))
        XCTAssertGreaterThan(pipeline.filesRevision, revision)
        XCTAssertEqual(FileStamp(pipeline.files[0]), turned.now)
        for i in [1, 0] {
            pipeline.navigate(to: i, isRepeat: false)
            spin(for: 0.2)
        }
        let after = try XCTUnwrap(pipeline.best(for: pipeline.files[0])), info = try XCTUnwrap(pipeline.info(for: pipeline.files[0]))
        XCTAssertTrue(after.pixels === image.pixels)
        XCTAssertEqual(after.orientation, .right)
        XCTAssertEqual([after.fullWidth, after.fullHeight], [3000, 4000])
        XCTAssertEqual([info.orientedWidth, info.orientedHeight, info.pixelWidth, info.pixelHeight], [3000, 4000, 4000, 3000])
        XCTAssertEqual(pipeline.stats.decodes, others)

        // Told late: another version is there by now.
        XCTAssertFalse(pipeline.take(turned))
        XCTAssertEqual(pipeline.best(for: pipeline.files[0])?.orientation, .right)
    }

    /// A photo that a filter leaves out when its file is turned (an undo reaches it) has its pixels when it is back.
    func testAPhotoTurnedWhileAFilterLeavesItOutKeepsItsPixels() throws {
        for name in ["a.jpg", "b.jpg"] { try write(name, bytes: 1000, age: 3600) }
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder()) { $0.tuning.fullMaxCostMs = 0 }
        pipeline.setFiles(files, index: 1)
        // The previews too, which may land after the screen tiers.
        XCTAssertTrue(spin { files.allSatisfy { self.has(pipeline, $0, .screen) } && pipeline.isDecodingDone })
        let image = try XCTUnwrap(pipeline.best(for: files[0]))
        pipeline.setFiles([files[1]], index: 0)
        try write("a.jpg", bytes: 1036, age: 3500)
        let turned = FileOperations.Turned(url: files[0].url, by: .right, was: try XCTUnwrap(FileStamp(files[0])),
                                           now: try XCTUnwrap(FileStamp.read(url("a.jpg"))))
        XCTAssertFalse(pipeline.take(turned), "the set does not have it")
        let decodes = pipeline.stats.decodes, changed = pipeline.stats.changedOnDisk
        let now = files[0].restamped(turned.now)
        pipeline.setFiles([now, files[1]], index: 0)
        spin(for: 0.3)
        let after = try XCTUnwrap(pipeline.best(for: now))
        XCTAssertTrue(after.pixels === image.pixels)
        XCTAssertEqual(after.orientation, .right)
        XCTAssertEqual(pipeline.stats.decodes, decodes)
        XCTAssertEqual(pipeline.stats.changedOnDisk, changed)
    }

    /// What was read of the photo before it was turned, and lands afterwards, is not taken for it.
    func testADecodeOfThePhotoBeforeItWasTurnedIsNotTaken() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder(delayMs: 200)) { $0.tuning.fullMaxCostMs = 0 }
        var landed: [Int64?] = []
        pipeline.onDecoded = { file, _ in landed.append(self.decodedBytes(pipeline, file)) }
        pipeline.setFiles(files, index: 0)
        spin(for: 0.05)
        usleep(600_000)  // it ends, and waits for the main thread
        XCTAssertNil(pipeline.best(for: files[0]))
        try write("a.jpg", bytes: 1036, age: 3500)
        let now = try XCTUnwrap(FileStamp.read(url("a.jpg")))
        XCTAssertTrue(pipeline.take(FileOperations.Turned(url: files[0].url, by: .right, was: try XCTUnwrap(FileStamp(files[0])),
                                                          now: now)))
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, pipeline.files[0], .screen) })
        XCTAssertEqual(Set(landed), [1036])
        XCTAssertEqual(FileStamp(pipeline.files[0]), now)
        XCTAssertEqual(pipeline.best(for: pipeline.files[0])?.orientation, .up, "as the decoder read it")
    }

    // MARK: Files that get each other's names (#125)

    private func firstByte(_ pipeline: ImagePipeline, _ name: String) -> UInt8? {
        pipeline.files.first { $0.name == name }.flatMap { pipeline.best(for: $0) }?.pixels.baseAddress.load(as: UInt8.self)
    }

    private func writeFirst(_ byte: UInt8, _ name: String, count: Int = 1000) throws {
        try Data([byte] + [UInt8](repeating: 0, count: count - 1)).write(to: url(name))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url(name).path)
    }

    /// The app renames `from`, and the listing with its new name comes. The photo on screen stays there.
    private func rename(_ from: String, to: String, in pipeline: ImagePipeline) throws {
        try FileManager.default.moveItem(at: url(from), to: url(to))
        let files = try FolderScanner.scan(directory)
        let shown = pipeline.currentFile?.following([url(from): url(to)])
        pipeline.setFiles(files, index: files.firstIndex { $0 == shown } ?? 0, keepingDirection: true, renamed: [url(from): url(to)])
    }

    /// Two photos of exactly the same size and date (uncompressed RAWs of a burst), and a decode of the first is under way, or
    /// has ended and not landed, when the second gets its name, by the app's renames or by another app's (one listing then has
    /// both): neither has the pixels of the other. Nor when a decode opened the second under a name that is the first one's
    /// again by its end, whatever their sizes and dates.
    func testADecodeIsNotTakenForThePhotoThatGotTheName() throws {
        enum Hold: CaseIterable { case whileItDecodes, untilItHasEnded, whileAnotherAppSwaps, untilAnotherAppSwapped, whileTheNameIsAnothers }
        for hold in Hold.allCases {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeFirst(1, "a.jpg")
            try writeFirst(2, "b.jpg", count: hold == .whileTheNameIsAnothers ? 1200 : 1000)
            let begun = DispatchSemaphore(value: 0), open = DispatchSemaphore(value: 0)
            let opened = DispatchSemaphore(value: 0), end = DispatchSemaphore(value: 0)
            let decoder = FirstByteDecoder(holding: "a.jpg", before: {
                begun.signal()
                _ = open.wait(timeout: .now() + 20)
            }, after: {
                opened.signal()
                _ = end.wait(timeout: .now() + 20)
            })
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            pipeline.setFiles(try FolderScanner.scan(directory), index: 0)
            XCTAssertEqual(begun.wait(timeout: .now() + 10), .success)
            if hold != .whileTheNameIsAnothers {
                open.signal()
                XCTAssertEqual(opened.wait(timeout: .now() + 10), .success)
            }
            if hold == .untilItHasEnded || hold == .untilAnotherAppSwapped {
                end.signal()
                Thread.sleep(forTimeInterval: 0.2)  // its outcome waits for this thread
            }
            if hold == .whileAnotherAppSwaps || hold == .untilAnotherAppSwapped {
                for (from, to) in [("a.jpg", "x.jpg"), ("b.jpg", "a.jpg")] { try FileManager.default.moveItem(at: url(from), to: url(to)) }
                pipeline.setFiles(try FolderScanner.scan(directory), index: 0, keepingDirection: true)
            } else {
                try rename("a.jpg", to: "x.jpg", in: pipeline)
                try rename("b.jpg", to: "a.jpg", in: pipeline)
            }
            var expected: [String: UInt8] = ["a.jpg": 2, "x.jpg": 1]
            if hold == .whileTheNameIsAnothers {
                open.signal()
                XCTAssertEqual(opened.wait(timeout: .now() + 10), .success)
                try rename("a.jpg", to: "b.jpg", in: pipeline)
                try rename("x.jpg", to: "a.jpg", in: pipeline)
                expected = ["a.jpg": 1, "b.jpg": 2]
            }
            end.signal()
            // Each on screen in turn, decoded and settled.
            for name in expected.keys.sorted() {
                pipeline.navigate(to: try XCTUnwrap(pipeline.files.firstIndex { $0.name == name }), isRepeat: false)
                XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, pipeline.currentFile!, .screen) }, "\(hold): \(name) is not decoded")
                spin(for: 0.15)
                XCTAssertEqual(firstByte(pipeline, name), expected[name], "\(hold): \(name) has the pixels of the other")
            }
        }
    }

    /// QuickLook is making the preview of a photo when renames give its name to another one, whose picture it then keeps for
    /// the first: that is never shown as the first one's, neither far from the photo on screen nor of the one opened, asked
    /// for before its folder was listed.
    func testThePictureQuickLookMakesOfThePhotoThatGotTheNameIsNotTheOthers() throws {
        for isOpened in [false, true] {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for i in 0..<12 { try writeFirst(UInt8(10 + i), String(format: "f%02d.jpg", i), count: 1000 + i) }
            try writeFirst(1, "m.jpg", count: 1100)
            try writeFirst(2, "n.jpg", count: 1200)
            let quickLook = LateQuickLook(holding: "m.jpg"), go = DispatchSemaphore(value: 0)
            let decoder = FirstByteDecoder(holding: isOpened ? "m.jpg" : "", before: { _ = go.wait(timeout: .now() + 20) })
            let pipeline = makePipeline(decoder, quickLook: { url, _, _, pool, _ in quickLook.preview(url, pool) }) {
                $0.sweepLanes = 4
                $0.quickLookSweep = true
                $0.previewBudget = 256 << 20  // however little memory this machine has: too little, and nothing is swept
                $0.tuning.cheapPreviewMs = 0
                $0.tuning.cheapPreviewRatio = 0
                $0.tuning.fullMaxCostMs = 0
            }
            let m = url("m.jpg"), photo = try XCTUnwrap(FileStamp.read(m)).fileID
            var shown: [UInt8] = []
            pipeline.onDecoded = { if $0.fileID == photo { shown.append($1.pixels.baseAddress.load(as: UInt8.self)) } }
            if isOpened {
                pipeline.setFiles([ImageFile(url: m, name: "m.jpg", byteSize: 0, modified: 0, fileID: 0)], index: 0)
                XCTAssertTrue(spin(timeout: 10) { quickLook.isHolding })
            }
            let files = try FolderScanner.scan(directory)
            pipeline.setFiles(files, index: isOpened ? try XCTUnwrap(files.firstIndex { $0.url == m }) : 0)
            XCTAssertTrue(spin(timeout: 10) { quickLook.isHolding }, "QuickLook was not asked for the photo")
            try rename("m.jpg", to: "o.jpg", in: pipeline)
            try rename("n.jpg", to: "m.jpg", in: pipeline)
            quickLook.letGo()
            spin(for: 0.3)
            go.signal()
            pipeline.navigate(to: try XCTUnwrap(pipeline.files.firstIndex { $0.name == "o.jpg" }), isRepeat: false)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, pipeline.currentFile!, .screen) }, "opened: \(isOpened)")
            XCTAssertEqual(Set(shown), [1], "opened: \(isOpened), the photo had the picture of the one that got its name")
            XCTAssertFalse(quickLook.asked.contains("o.jpg"), "opened: \(isOpened)")
        }
    }

    /// Another app deletes a photo and a rename of the app's gives its name to another one: until the listing says so, the name
    /// stays the one's that is gone, with the pixels it had, if any. Then it is the other one's, with the pixels that one had,
    /// whether the photo that is gone was decoded, was looked for under its name meanwhile, or could not be decoded any more.
    func testANameStaysThePhotosThatIsGoneUntilTheListingAfterTheRename() throws {
        enum Before: CaseIterable { case decoded, unknown, failed }
        for before in Before.allCases {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (byte, name) in [(1, "a.jpg"), (2, "b.jpg"), (3, "c.jpg")] { try writeFirst(UInt8(byte), name, count: 1000 + byte) }
            let decoder = FirstByteDecoder()
            let pipeline = makePipeline(decoder) {
                $0.tuning.fullMaxCostMs = 0
                $0.tuning.recheckMs = 60_000  // the listing itself brings the pixels, no look at the file later on
            }
            let files = try FolderScanner.scan(directory)
            var isRenamed = false, asked: Set<String> = []
            pipeline.isGone = { asked.insert($0.name); return isRenamed && $0 == files[0] }
            if before == .decoded {
                pipeline.setFiles(files, index: 0)
                XCTAssertTrue(spin(timeout: 10) { files.allSatisfy { self.has(pipeline, $0, .screen) } })
                pipeline.navigate(to: 2, isRepeat: false)
            }
            try FileManager.default.removeItem(at: url("a.jpg"))
            if before == .failed {
                pipeline.setFiles(files, index: 0)
                XCTAssertTrue(spin(timeout: 10) { pipeline.stats.failures > 0 && self.has(pipeline, files[1], .screen) })
            }
            try FileManager.default.moveItem(at: url("b.jpg"), to: url("a.jpg"))
            isRenamed = true
            if before == .unknown { pipeline.setFiles(files, index: 0) } else { pipeline.navigate(to: 0, isRepeat: false) }
            let decodes = decoder.screens(of: "a.jpg")
            spin(for: 0.4)
            XCTAssertEqual(pipeline.files.map(\.fileID), files.map(\.fileID), "\(before)")
            XCTAssertEqual(firstByte(pipeline, "a.jpg"), before == .decoded ? 1 : nil, "\(before)")
            XCTAssertLessThanOrEqual(decoder.screens(of: "a.jpg") - decodes, before == .decoded ? 0 : 1, "\(before): decoded again and again")
            XCTAssertTrue(asked.isSubset(of: ["a.jpg"]), "\(asked)")

            isRenamed = false
            let decoded = decoder.screens(of: "a.jpg"), hadPixels = pipeline.best(for: files[1]) != nil
            pipeline.forgetFailures()  // as the viewer does
            pipeline.setFiles(try FolderScanner.scan(directory), index: 0, keepingDirection: true, renamed: [url("b.jpg"): url("a.jpg")])
            XCTAssertTrue(spin(timeout: 10) { self.firstByte(pipeline, "a.jpg") == 2 && self.has(pipeline, pipeline.files[0], .screen) },
                          "\(before)")
            if hadPixels { XCTAssertEqual(decoder.screens(of: "a.jpg"), decoded, "\(before): decoded again") }
            XCTAssertEqual(pipeline.files.map(\.fileID), [files[1].fileID, files[2].fileID])
        }
    }

    /// An app saves a photo as a new file under its name, in a set that is not listed again: the new contents show, also those
    /// of the size and date the photo had, and they are decoded once.
    func testAFileSavedAnewUnderItsNameShowsAndIsDecodedOnce() throws {
        for size in [1000, 1300] {
            try writeFirst(1, "a.jpg")
            try writeFirst(3, "b.jpg")
            let decoder = FirstByteDecoder()
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            pipeline.setFiles(try FolderScanner.scan(directory), index: 0)
            XCTAssertTrue(spin(timeout: 10) { self.firstByte(pipeline, "a.jpg") == 1 && self.has(pipeline, pipeline.files[1], .screen) })
            pipeline.navigate(to: 1, isRepeat: false)
            let before = decoder.screens(of: "a.jpg"), old = pipeline.files[0].fileID
            try writeFirst(7, "new", count: size)
            XCTAssertEqual(Darwin.rename(url("new").path, url("a.jpg").path), 0)
            pipeline.navigate(to: 0, isRepeat: false)
            XCTAssertTrue(spin(timeout: 5) { self.firstByte(pipeline, "a.jpg") == 7 && self.has(pipeline, pipeline.files[0], .screen) },
                          "\(size): still the photo as it was")
            XCTAssertNotEqual(pipeline.files[0].fileID, old, "the photo is the new file")
            spin(for: 0.4)
            XCTAssertEqual(decoder.screens(of: "a.jpg"), before + 1, "\(size): decoded again and again")
        }
    }

    /// An app saves a photo by deleting it and writing it anew, and a decode finds no file in between, or loses it half way:
    /// the photo that is listed next under the name is decoded, on screen and beside it, and so is the old one if it comes
    /// back as it was.
    func testAPhotoThatWasNotThereWhileItWasDecodedShowsOnceItIsBack() throws {
        for goesWhileDecoded in [false, true] {
            for index in [0, 1] {
                for isNew in [true, false] {
                    let what = "gone \(goesWhileDecoded ? "while" : "before") it was decoded, photo \(index) on screen, back \(isNew ? "as another" : "as it was")"
                    try writeFirst(1, "a.jpg")
                    try writeFirst(3, "b.jpg")
                    let photo = url("a.jpg"), away = url("away")
                    let leave: @Sendable () -> Void = { Darwin.rename(photo.path, away.path) }
                    let decoder = FirstByteDecoder(holding: goesWhileDecoded ? "a.jpg" : "", before: leave)
                    let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
                    let listed = try FolderScanner.scan(directory)
                    if !goesWhileDecoded { leave() }
                    pipeline.setFiles(listed, index: index)
                    XCTAssertTrue(spin(timeout: 10) { decoder.screens(of: "a.jpg") == 1 && self.has(pipeline, listed[1], .screen) }, what)
                    looksInVain(pipeline)
                    if isNew { try writeFirst(7, "a.jpg", count: 1300) } else { Darwin.rename(away.path, photo.path) }
                    if isNew {
                        pipeline.setFiles(try FolderScanner.scan(directory), index: index)
                    } else {  // the listing is the one before: nothing is told of it
                        pipeline.navigate(to: 1 - index, isRepeat: false)
                        pipeline.navigate(to: 0, isRepeat: false)
                    }
                    XCTAssertTrue(spin(timeout: 5) { self.firstByte(pipeline, "a.jpg") == (isNew ? 7 : 1) && self.has(pipeline, pipeline.files[0], .screen) },
                                  what)
                    for name in ["a.jpg", "away"] { try? FileManager.default.removeItem(at: url(name)) }
                }
            }
        }
    }

    /// The same with a preview decoded before the photo went: only its sharp tier found no file.
    func testAPhotoThatWasNotThereForItsSharpTierIsSharpOnceItIsBack() throws {
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try writeFirst(3, name) }
        try writeFirst(1, "d.jpg")
        let decoder = FirstByteDecoder()
        let pipeline = makePipeline(decoder) { config in
            config.tuning.fullMaxCostMs = 0
            config.tuning.previewHorizonMs = 60_000  // the photo is three steps ahead: its preview alone
            config.tuning.screenMaxAhead = 2
        }
        pipeline.setFiles(try FolderScanner.scan(directory), index: 0)
        let photo = pipeline.files[3]
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, photo, .preview) && self.has(pipeline, pipeline.files[2], .screen) })
        XCTAssertEqual(decoder.screens(of: "d.jpg"), 0)
        XCTAssertEqual(Darwin.rename(url("d.jpg").path, url("away").path), 0)
        pipeline.navigate(to: 3, isRepeat: false)
        XCTAssertTrue(spin(timeout: 10) { decoder.screens(of: "d.jpg") == 1 })
        looksInVain(pipeline)
        XCTAssertEqual(firstByte(pipeline, "d.jpg"), 1, "the preview stays")
        XCTAssertFalse(has(pipeline, photo, .screen))
        XCTAssertEqual(Darwin.rename(url("away").path, url("d.jpg").path), 0)
        pipeline.setFiles(try FolderScanner.scan(directory), index: 3)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, photo, .screen) }, "not sharp")
        XCTAssertEqual(decoder.screens(of: "d.jpg"), 2)
    }

    /// The looks at files that wait have been, and found nothing.
    private func looksInVain(_ pipeline: ImagePipeline) {
        spin(for: 0.1)  // the failure is told
        XCTAssertTrue(spin(timeout: 30) { pipeline.pendingRechecks == 0 })
        spin(for: 0.1)
    }

    /// The photo on screen, or in a pane of compare mode, went when it was to be decoded and is back as it was: no listing
    /// differs, and nobody moves.
    func testAPhotoOnScreenThatWasGoneForAMomentShows() throws {
        enum Back { case atOnce, withAListing, inItsPane, inItsPaneAgain }
        for back in [Back.atOnce, .withAListing, .inItsPane, .inItsPaneAgain] {
            for name in ["a.jpg", "b.jpg", "c.jpg"] { try writeFirst(3, name) }
            let decoder = FirstByteDecoder()
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            let files = try FolderScanner.scan(directory)
            let isPane = back == .inItsPane || back == .inItsPaneAgain
            let gone = files[isPane ? 1 : 0]
            XCTAssertEqual(Darwin.rename(gone.url.path, url("away").path), 0)
            pipeline.setFiles(files, index: 0)
            if isPane { pipeline.setCompared([gone], full: false) }
            XCTAssertTrue(spin(timeout: 10) { decoder.screens(of: gone.name) == 1 && self.has(pipeline, files[2], .screen) }, "\(back)")
            if back == .withAListing || back == .inItsPaneAgain { looksInVain(pipeline) }
            XCTAssertEqual(Darwin.rename(url("away").path, gone.url.path), 0)
            switch back {
            case .atOnce, .inItsPane: break
            case .withAListing: pipeline.recheckShown()  // as the viewer does
            case .inItsPaneAgain:
                pipeline.setCompared([files[2]], full: false)
                pipeline.setCompared([gone], full: false)
            }
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, gone, .screen) }, "\(back)")
            spin(for: 0.1)
            XCTAssertEqual(decoder.screens(of: gone.name), 2, "\(back): decoded again and again")
        }
    }

    /// The listing with the photo comes while the decode that found no file waits for the main thread.
    func testADecodeThatFoundNoFileAndIsTakenAfterTheListing() throws {
        for isListed in [true, false] {  // false: opened before its folder was listed
            for name in ["a.jpg", "b.jpg"] { try writeFirst(3, name) }
            let decoder = FirstByteDecoder()
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            let files = try FolderScanner.scan(directory)
            XCTAssertEqual(Darwin.rename(url("a.jpg").path, url("away").path), 0)
            pipeline.setFiles(isListed ? files : [ImageFile(url: url("a.jpg"), name: "a.jpg", byteSize: 0, modified: 0, fileID: 0)], index: 0)
            let end = Date().addingTimeInterval(30)
            while decoder.screens(of: "a.jpg") == 0, Date() < end { usleep(1000) }
            usleep(50_000)  // it has failed, and this thread has not heard of it
            XCTAssertEqual(Darwin.rename(url("away").path, url("a.jpg").path), 0)
            pipeline.setFiles(files, index: 1)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, files[0], .screen) }, "listed before: \(isListed)")
        }
    }

    /// A photo that is there and cannot be decoded, or that stays away, is tried once and reported once, however often its
    /// folder is listed and it is reached.
    func testAPhotoThatCannotBeDecodedIsTriedAndReportedOnce() throws {
        enum Photo: CaseIterable { case broken, unreadable, gone, inAFolderWithoutAccess }
        defer { chmod(directory.path, 0o755) }
        for photo in Photo.allCases {
            for name in ["a.jpg", "b.jpg"] { try writeFirst(3, name) }
            let decoder = FirstByteDecoder(broken: photo == .broken ? "a.jpg" : "")
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            var reports = 0
            pipeline.onFailed = { file, _ in if file.name == "a.jpg" { reports += 1 } }
            let files = try FolderScanner.scan(directory)
            switch photo {
            case .broken: break
            case .unreadable: chmod(url("a.jpg").path, 0)
            case .gone: unlink(url("a.jpg").path)
            case .inAFolderWithoutAccess: chmod(directory.path, 0o444)
            }
            pipeline.setFiles(files, index: 0)
            XCTAssertTrue(spin(timeout: 10) { reports == 1 }, "\(photo)")
            looksInVain(pipeline)
            let decodes = decoder.decodes(of: "a.jpg")
            for _ in 0..<5 {
                pipeline.setFiles(files, index: 0)
                pipeline.recheckShown()
                spin(for: 0.03)
                pipeline.navigate(to: 1, isRepeat: false)
                pipeline.navigate(to: 0, isRepeat: false)
                spin(for: 0.03)
            }
            looksInVain(pipeline)
            XCTAssertEqual(decoder.decodes(of: "a.jpg"), decodes, "\(photo): decoded again and again")
            XCTAssertEqual(reports, 1, "\(photo)")
            chmod(directory.path, 0o755)
            unlink(url("a.jpg").path)
        }
    }

    /// The RAW of a pair (#107) went when it was to be decoded: it is decoded once it is back, and the JPEG has a full tier of
    /// its own again once the RAW has left the pair.
    func testTheRAWOfAPairThatWasNotThereWhileItWasDecoded() throws {
        for returns in [true, false] {
            for name in ["a.jpg", "a.cr3", "b.jpg"] { try writeFirst(3, name) }
            let decoder = FirstByteDecoder()
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }
            let files = try FolderScanner.scan(directory)
            XCTAssertEqual(files.map { $0.pairedRAW?.lastPathComponent }, ["a.cr3", nil])
            pipeline.setFiles(files, index: 0)
            XCTAssertTrue(spin(timeout: 10) { files.allSatisfy { self.has(pipeline, $0, .screen) } })
            XCTAssertEqual(Darwin.rename(url("a.cr3").path, url("away").path), 0)
            pipeline.setDecodesRAW(true, for: files[0])
            XCTAssertTrue(spin(timeout: 10) { decoder.decodes(of: "a.cr3") == 1 })
            looksInVain(pipeline)
            XCTAssertEqual(decoder.decodes(of: "a.cr3"), 1, "decoded again and again")
            if returns { XCTAssertEqual(Darwin.rename(url("away").path, url("a.cr3").path), 0) }
            pipeline.setFiles(try FolderScanner.scan(directory), index: 0)
            XCTAssertEqual(pipeline.files[0].pairedRAW != nil, returns)
            XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, pipeline.files[0], .full) }, "the RAW returns: \(returns)")
            unlink(url("away").path)
        }
    }

    /// A photo that is reached is looked at now, though a look at another one is due much later.
    func testALookDueNowDoesNotWaitForALaterOne() throws {
        try writeFirst(1, "a.jpg")
        try write("b.jpg", bytes: 1000)  // written just now: it is looked at again after `recheckMs`
        let pipeline = makePipeline(FirstByteDecoder()) {
            $0.tuning.fullMaxCostMs = 0
            $0.tuning.recheckMs = 60_000
        }
        pipeline.setFiles(try FolderScanner.scan(directory), index: 1)
        XCTAssertTrue(spin(timeout: 10) { pipeline.files.allSatisfy { self.has(pipeline, $0, .screen) } })
        XCTAssertEqual(pipeline.pendingRechecks, 1)
        try writeFirst(7, "a.jpg", count: 1300)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertTrue(spin(timeout: 10) { self.firstByte(pipeline, "a.jpg") == 7 })
    }

    /// The app renames a photo that is still being copied: the look that is due asks for the name it had.
    func testAPartialFileRenamedWhileItIsCopiedIsDecodedAgain() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 400)
        let pipeline = makePipeline(FileContentDecoder()) {
            $0.tuning.recheckMs = 1500
            $0.tuning.fullMaxCostMs = 0  // it would read the file again and hide a stale screen tier
        }
        pipeline.setFiles(try FolderScanner.scan(directory), index: 0)
        XCTAssertTrue(spin(timeout: 10) { self.has(pipeline, pipeline.files[1], .screen) })
        try rename("b.jpg", to: "c.jpg", in: pipeline)
        XCTAssertEqual(decodedBytes(pipeline, pipeline.files[1]), 400, "it keeps its tiers")
        try append("c.jpg", bytes: 600)  // no directory event
        XCTAssertTrue(spin(timeout: 10) { self.decodedBytes(pipeline, pipeline.files[1]) == 1000 }, "still the partial decode")
    }

    /// Files whose modification time is far ahead of the clock (a camera with a wrong clock) are not rechecked.
    func testFutureModificationTimeCountsAsSettled() throws {
        try write("a.jpg", bytes: 1000, age: -86_400)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder())
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        spin(for: 0.1)
        XCTAssertEqual(pipeline.pendingRechecks, 0)
    }

    // MARK: Set aside (#149)

    /// `testPartialFileIsDecodedAgainWhenTheCopyCompletes` with a view that leaves the file out while it is copied: it
    /// is set aside with its partial decode, and its recheck, which finds it outside the set, goes. When the view ends it
    /// comes back with that decode, still unsettled, and is rechecked at once: decoded again from the complete file,
    /// without a directory event and without the user landing on it.
    func testPartialFileSetAsideWhileItIsCopiedIsDecodedAgainWhenItComesBack() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 400)
        try write("c.jpg", bytes: 1000, age: 3600)
        let files = try FolderScanner.scan(directory)
        let pipeline = makePipeline(FileContentDecoder())
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.decodedBytes(pipeline, files[1]) == 400 }, "the partial file is prefetched")
        let all = pipeline.files
        // A view without it, entered and left as the viewer does (`setFiles`, then the prefetch clock restarted).
        pipeline.setFiles([all[0], all[2]], index: 0)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertEqual(pipeline.setAsideFiles.map(\.url), [files[1].url])
        try append("b.jpg", bytes: 600)
        spin(for: 1.5)  // its recheck runs meanwhile, and the copy is quiet
        pipeline.setFiles(all, index: 0)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertTrue(spin(timeout: 5) { self.decodedBytes(pipeline, files[1]) == 1000 },
                      "still the partial decode: \(String(describing: decodedBytes(pipeline, files[1]))) bytes")
    }

    /// The same for a tier deferred while the file was written (its screen tier failed then, its preview decoded):
    /// a deferred tier is not planned until a recheck finds the file quiet, so the file that comes back, unchanged, has
    /// its screen tier prefetched only because it is rechecked then.
    func testTierDeferredWhileSetAsideIsPrefetchedWhenTheFileComesBack() throws {
        try write("a.jpg", bytes: 1000, age: 3600)
        try write("b.jpg", bytes: 1000)
        try write("c.jpg", bytes: 1000, age: 3600)
        let files = try FolderScanner.scan(directory)
        // Every preview counts as cheap, so the neighbour's is decoded beside its screen tier.
        let pipeline = makePipeline(FirstScreenFailsDecoder(names: ["b.jpg"])) { $0.tuning.cheapPreviewMs = .infinity }
        var failed: [String] = []
        pipeline.onFailed = { file, _ in failed.append(file.name) }
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[1], .preview) && !pipeline.awaitsSharpTier(files[1]) },
                      "the preview, and the screen tier deferred")
        let all = pipeline.files
        pipeline.setFiles([all[0], all[2]], index: 0)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertEqual(pipeline.setAsideFiles.map(\.url), [files[1].url])
        spin(for: 1.0)  // its recheck runs meanwhile, and the file is quiet
        pipeline.setFiles(all, index: 0)
        pipeline.navigate(to: 0, isRepeat: false)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[1], .screen) }, "the deferred screen tier was never planned")
        XCTAssertEqual(failed, [], "reported as broken while it was being written")
    }

    // MARK: Real decoder

    /// The finding's case end to end: ImageIO decodes a JPEG cut at 40 % as complete, the missing rows gray. Once the
    /// rest is written, the cached tier shows the real bottom rows (solid red here).
    func testTruncatedJPEGIsReplacedByTheCompleteFile() throws {
        let jpeg = try Self.jpegWithRedBottom(width: 1600, height: 1200)
        let target = url("b.jpg")
        try jpeg.prefix(jpeg.count * 2 / 5).write(to: target)
        let files = try FolderScanner.scan(directory)
        var config = PipelineConfig(screenLongSide: 1600, previewLongSide: 256, memoryBudget: 1 << 30)
        config.readAhead = false
        config.monitorsMemoryPressure = false
        config.sweepLanes = 0
        config.quickLookSweep = false
        let pipeline = ImagePipeline(decoder: ImageIODecoder(), pool: PixelBufferPool(device: device), config: config)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[0], .screen) })
        XCTAssertFalse(Self.bottomIsRed(pipeline.best(for: files[0])), "the truncated file has no red rows")
        let handle = try FileHandle(forWritingTo: target)
        try handle.seekToEnd()
        try handle.write(contentsOf: jpeg.dropFirst(jpeg.count * 2 / 5))
        try handle.close()
        XCTAssertTrue(spin(timeout: 5) { Self.bottomIsRed(pipeline.best(for: files[0])) },
                      "the partial decode stays cached")
        XCTAssertEqual(pipeline.files[0].byteSize, Int64(jpeg.count))
    }

    private static func jpegWithRedBottom(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for row in stride(from: 0, to: height, by: 16) {
            context.setFillColor(red: 0.1, green: CGFloat(row) / CGFloat(height), blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: row, width: width, height: 16))
        }
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 64))  // CG's origin is the bottom-left corner
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The middle of the last row is red (R high, G and B low) in whatever 8-bit layout the decoder returned.
    private static func bottomIsRed(_ image: DecodedImage?) -> Bool {
        guard let pixels = image?.pixels, pixels.layout.bytesPerPixel == 4 else { return false }
        let p = (pixels.baseAddress + (pixels.height - 1) * pixels.bytesPerRow + pixels.width / 2 * 4)
            .assumingMemoryBound(to: UInt8.self)
        let (r, g, b): (UInt8, UInt8, UInt8)
        switch pixels.layout {
        case .bgra8: (r, g, b) = (p[2], p[1], p[0])
        case .argb8: (r, g, b) = (p[1], p[2], p[3])
        default: (r, g, b) = (p[0], p[1], p[2])
        }
        return r > 200 && g < 70 && b < 70
    }
}
