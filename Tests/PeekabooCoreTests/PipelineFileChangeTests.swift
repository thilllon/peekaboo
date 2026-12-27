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
    private var names: [String] = []

    init(holding held: String = "", before: @escaping @Sendable () -> Void = {}, after: @escaping @Sendable () -> Void = {}) {
        (self.held, self.before, self.after) = (held, before, after)
    }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        let name = url.lastPathComponent
        let isHeld = tier == .screen && name == held && screens(of: name) == 0
        if tier == .screen { lock.withLock { names.append(name) } }
        if isHeld { before() }
        let byte = (try? Data(contentsOf: url))?.first
        if isHeld { after() }
        let image = try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
        guard let byte else { throw DecodeError.unreadable(name) }
        image.pixels.baseAddress.storeBytes(of: byte, as: UInt8.self)
        return image
    }

    /// The screen-tier decodes of the file named `name` so far.
    func screens(of name: String) -> Int { lock.withLock { names.filter { $0 == name }.count } }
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
