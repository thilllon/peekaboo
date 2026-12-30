import CoreGraphics
import XCTest
@testable import PeekabooCore

/// Stands in for a file's properties (`CaptureMetadata.read`): a capture time from the file's number, after `delayMs`;
/// records when each read began and ended. Thread-safe.
final class MetadataReads: @unchecked Sendable {
    struct Read {
        let url: URL
        let start: UInt64
        let end: UInt64
    }

    private let lock = NSLock()
    private var reads: [Read] = []
    var delayMs: Double
    /// Files that are not there: read, they have no metadata. Set before the sweep begins.
    var missing: Set<URL> = []

    init(delayMs: Double = 0.2) { self.delayMs = delayMs }

    var all: [Read] { lock.withLock { reads } }
    var count: Int { lock.withLock { reads.count } }
    var urls: Set<URL> { Set(all.map(\.url)) }

    /// The metadata the reader gives the file at `url`.
    static func metadata(_ url: URL) -> CaptureMetadata {
        let digits = url.deletingPathExtension().lastPathComponent.filter(\.isNumber)
        return CaptureMetadata(time: CaptureTime(local: Double(Int(digits) ?? -1)), rating: 3)
    }

    var reader: MetadataSweep.Reader {
        { [self] url in
            let start = Trace.now()
            if delayMs > 0 { usleep(useconds_t(delayMs * 1000)) }
            lock.withLock { reads.append(Read(url: url, start: start, end: Trace.now())) }
            return missing.contains(url) ? nil : Self.metadata(url)
        }
    }
}

/// `FakeDecoder` whose probe also finds capture metadata (a rating of 5), as `ImageIODecoder`'s does.
final class CapturingDecoder: ImageDecoder, @unchecked Sendable {
    let fake: FakeDecoder
    static let probed = CaptureMetadata(rating: 5)

    init(_ fake: FakeDecoder = FakeDecoder()) { self.fake = fake }

    func probe(_ url: URL) throws -> ImageInfo {
        let info = try fake.probe(url)
        return ImageInfo(pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, orientation: info.orientation,
                         typeIdentifier: info.typeIdentifier, hasAlpha: false, hasGainMap: false, frameCount: 1,
                         colorProfileName: nil, exif: [:], capture: Self.probed)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try fake.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }

    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { fake.lane(for: url, info: info, tier: tier) }
}

/// The metadata sweep (#168): reads the whole set, in batches, never beside a decode, while skimming, before the image
/// on screen is sharp or while held; reuses the decodes' probes and what it read for a set before.
final class MetadataSweepTests: PipelineTestCase {
    private func makePipeline(_ decoder: ImageDecoder, reads: MetadataReads,
                              configure: (inout PipelineConfig) -> Void = { _ in }) -> ImagePipeline {
        var config = PipelineConfig(screenLongSide: 1024, previewLongSide: 256, memoryBudget: 1 << 30)
        config.readAhead = false
        config.monitorsMemoryPressure = false
        config.sweepLanes = 0
        config.quickLookSweep = false
        configure(&config)
        return ImagePipeline(decoder: decoder, pool: PixelBufferPool(device: device), config: config,
                             quickLook: DecodeScheduler.systemQuickLook, metadataReader: reads.reader)
    }

    /// Files the pipeline does not browse: the sweep's set may be larger (the viewer gives it every photo while a
    /// filter is on).
    private func makeOthers(_ count: Int, from start: Int = 1000) -> [ImageFile] {
        (start..<start + count).map { i in
            let name = String(format: "other%05d.jpg", i)
            return ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name)"), name: name, byteSize: 1000, modified: 1,
                             fileID: UInt64(i))
        }
    }

    /// Every file of the set is read once (from the file on screen on), the decodes' probes are not read again, and the
    /// results reach the main thread in a few batches: none per file.
    func testReadsTheWholeSetOnceInBatches() {
        let reads = MetadataReads(delayMs: 0.2)
        let pipeline = makePipeline(CapturingDecoder(), reads: reads)
        let files = makeFiles(400)
        var batches = 0
        pipeline.onCaptureMetadata = { batches += 1 }
        pipeline.setFiles(files, index: 100)
        XCTAssertTrue(spin { self.has(pipeline, files[100], .screen) })
        let given = Trace.now()
        pipeline.sweepMetadata(of: files)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        let seconds = Double(Trace.now() &- given) / 1e9
        let index = pipeline.captureIndex
        XCTAssertEqual(index.count, files.count)
        let probed = files.filter { index.metadata(of: $0) == CapturingDecoder.probed }
        XCTAssertGreaterThan(probed.count, 0, "the image on screen and its neighbours were probed by their decodes")
        XCTAssertEqual(reads.urls.intersection(probed.map(\.url)), [], "a file a decode probed was read again")
        XCTAssertEqual(reads.count, files.count - probed.count, "each other file read once")
        XCTAssertEqual(reads.urls.count, reads.count)
        for file in files where !probed.contains(file) {
            XCTAssertEqual(index.metadata(of: file), MetadataReads.metadata(file.url), file.name)
        }
        let firstUnprobed = files[101...].first { !probed.contains($0) }
        XCTAssertEqual(reads.all.first?.url, firstUnprobed?.url, "the files after the one on screen come first")
        XCTAssertEqual(pipeline.metadataPass.files, files.count)
        XCTAssertEqual(pipeline.metadataPass.read, reads.count)
        // The set's batch, one at most every 0.5 s (a loaded machine reads slower), the end's: never one per file.
        XCTAssertLessThanOrEqual(batches, 3 + Int(seconds / 0.5), "\(batches) batches in \(seconds) s")
        XCTAssertLessThan(batches * 10, reads.count, "\(batches) batches for \(reads.count) reads")
    }

    /// A set given again (a rescan, a filter) reads only its new and changed files; another folder's set lets the files
    /// of the first one go.
    func testASetGivenAgainReadsOnlyWhatIsNewOrChanged() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let shown = makeFiles(3)
        let set = makeOthers(200)
        pipeline.setFiles(shown, index: 1)
        XCTAssertTrue(spin { self.has(pipeline, shown[1], .screen) })
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        XCTAssertEqual(reads.count, 200)

        // The same set again: nothing to read. Until its first batch lands, the pass is the new set's, not complete.
        pipeline.sweepMetadata(of: set)
        XCTAssertFalse(pipeline.isMetadataComplete, "complete before the sweep has looked at the set given")
        XCTAssertTrue(pipeline.metadataPass == (200, 0, 0))
        XCTAssertTrue(spin(timeout: 30) { pipeline.metadataPass == (200, 200, 0) && pipeline.isMetadataComplete })
        XCTAssertEqual(reads.count, 200)

        // One file written since (its size changed), one new: those two are read.
        var next = set
        next[7] = ImageFile(url: set[7].url, name: set[7].name, byteSize: 2000, modified: 2, fileID: set[7].fileID)
        next.append(contentsOf: makeOthers(1, from: 5000))
        XCTAssertNil(pipeline.captureIndex.metadata(of: next[7]), "the index answers for the version it read only")
        pipeline.sweepMetadata(of: next)
        XCTAssertTrue(spin(timeout: 30) { pipeline.metadataPass == (201, 199, 2) && pipeline.isMetadataComplete })
        XCTAssertEqual(reads.count, 202)
        XCTAssertEqual(Set(reads.all.suffix(2).map(\.url)), [set[7].url, next[200].url])
        XCTAssertNotNil(pipeline.captureIndex.metadata(of: next[7]))
        XCTAssertNil(pipeline.captureIndex.metadata(of: set[7]), "the version read before is gone")

        // Another folder: the first one's files are let go.
        let other = makeOthers(50, from: 9000)
        pipeline.sweepMetadata(of: other)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete && pipeline.captureIndex.count == 50 })
        XCTAssertNil(pipeline.captureIndex.metadata(of: set[0]))
        pipeline.sweepMetadata(of: [])
        XCTAssertTrue(spin(timeout: 30) { pipeline.captureIndex.count == 0 })
    }

    /// A file written since it was read (saved again in another app) keeps what was known of it, for its place in the timeline and
    /// its burst (`lastMetadata`), until it is read again, however many sets come meanwhile and by its new name after a
    /// rename; what its version says is not known until then.
    func testAChangedFileKeepsWhatWasKnownUntilItIsRead() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let shown = makeFiles(1), set = makeOthers(20)
        pipeline.setFiles(shown, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, shown[0], .screen) })
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        let known = MetadataReads.metadata(set[7].url)
        func check(_ file: ImageFile, _ index: CaptureIndex, line: UInt = #line) {
            XCTAssertNil(index.metadata(of: file), line: line)
            XCTAssertEqual(index.lastMetadata(of: file), known, line: line)
            for descending in [false, true] {
                let order: FileOrder = descending ? .capturedDescending : .captured
                XCTAssertFalse(order.precedes(set[descending ? 6 : 8], file, captures: CaptureTimes(index: index)), line: line)
            }
        }
        // The thread is busy with a new file that takes its time, two sets long.
        reads.delayMs = 500
        var next = set
        next[7] = ImageFile(url: set[7].url, name: set[7].name, byteSize: 2000, modified: 2, fileID: set[7].fileID)
        check(next[7], pipeline.captureIndex)
        pipeline.sweepMetadata(of: makeOthers(1, from: 100) + next)
        XCTAssertTrue(spin(timeout: 30) { pipeline.metadataPass == (21, 19, 0) })
        check(next[7], pipeline.captureIndex)
        let renamed = next[7].following([next[7].url: URL(fileURLWithPath: "/peekaboo-test/renamed07.jpg")])
        pipeline.followRenames([renamed.url: next[7].url])
        check(renamed, pipeline.captureIndex)
        next[7] = renamed
        pipeline.sweepMetadata(of: makeOthers(1, from: 101) + next)
        XCTAssertTrue(spin(timeout: 30) { pipeline.metadataPass.files == 21 && pipeline.metadataPass.known >= 19 })
        if pipeline.metadataPass.read < 2 { check(renamed, pipeline.captureIndex) }
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        XCTAssertEqual(pipeline.captureIndex.metadata(of: renamed), MetadataReads.metadata(renamed.url))
        XCTAssertEqual(pipeline.captureIndex.lastMetadata(of: renamed), MetadataReads.metadata(renamed.url))
    }

    /// What was known of a changed file goes once its new version is read, by the pass or by a decode: offsets from UTC that
    /// another app added to every photo turn the timeline to UTC at once.
    func testWhatWasKnownOfAChangedFileGoesOnceItIsRead() {
        func file(_ name: String, written: Double) -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name).jpg"), name: name + ".jpg", byteSize: 1000,
                      modified: written, fileID: 1)
        }
        let zoned = CaptureMetadata(time: CaptureTime(local: 10, offsetMinutes: 0))
        let batches = LockedValue<[MetadataSweep.Batch]>([])
        let changed = LockedValue(false)
        let gate = DispatchSemaphore(value: 0), reading = DispatchSemaphore(value: 0)
        let sweep = MetadataSweep(reader: { url in
            guard changed.value else { return CaptureMetadata(time: CaptureTime(local: 10)) }
            if url.lastPathComponent == "new.jpg" {
                reading.signal()
                _ = gate.wait(timeout: .now() + 20)
            }
            return zoned
        }, publish: { batch in batches.mutate { $0.append(batch) } })
        defer { sweep.stop() }
        func times(_ generation: Int) -> CaptureTimes? {
            XCTAssertTrue(spin(timeout: 10) { batches.value.contains { $0.generation == generation && $0.isComplete } })
            return batches.value.last { $0.generation == generation }.map { CaptureTimes(index: $0.index) }
        }
        _ = sweep.sweep([file("decoded", written: 1), file("read", written: 1)], from: nil, generation: 1)
        sweep.setAllowed(true)
        XCTAssertEqual(times(1)?.usesUTC, false)
        // Both are written again, and one of them is decoded while the thread reads a new file.
        changed.value = true
        let decoded = file("decoded", written: 2)
        _ = sweep.sweep([file("new", written: 1), decoded, file("read", written: 2)], from: nil, generation: 2)
        XCTAssertEqual(reading.wait(timeout: .now() + 10), .success)
        sweep.note(decoded.url, stamp: FileStamp(decoded)!, metadata: zoned, began: Trace.now())
        gate.signal()
        XCTAssertEqual(times(2)?.usesUTC, true)
        XCTAssertEqual(times(2)?.index.outdated, [:])
    }

    /// A file that is not there when its turn comes (a rename is past it, #125) gets no entry: "no metadata" would follow it to
    /// its new name, and its capture time would never be read.
    func testAFileThatIsNotThereGetsNoEntry() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let shown = makeFiles(1), set = makeOthers(20)
        reads.missing = [set[5].url]
        pipeline.setFiles(shown, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, shown[0], .screen) })
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        XCTAssertEqual(pipeline.captureIndex.count, 19)
        var next = set
        next[5] = set[5].following([set[5].url: URL(fileURLWithPath: "/peekaboo-test/renamed05.jpg")])
        pipeline.followRenames([next[5].url: set[5].url])
        pipeline.sweepMetadata(of: next)
        XCTAssertTrue(spin(timeout: 30) { pipeline.captureIndex.count == 20 && pipeline.isMetadataComplete })
        XCTAssertEqual(pipeline.captureIndex.metadata(of: next[5]), MetadataReads.metadata(next[5].url))
    }

    /// A second rename (#125) comes before the sweep's thread has taken the listing after the first one, which has the photo by
    /// its old name still: what is known of it stays, and is not read again.
    func testARenameCountsFromTheNextSetOn() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let shown = makeFiles(1)
        var set = makeOthers(20)
        let first = set[5], second = set[6]
        pipeline.setFiles(shown, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, shown[0], .screen) })
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        // The thread is busy with a file that takes its time.
        reads.delayMs = 400
        pipeline.sweepMetadata(of: set + makeOthers(1, from: 5000))
        spin(for: 0.1)
        set[5] = first.following([first.url: URL(fileURLWithPath: "/peekaboo-test/renamed05.jpg")])
        pipeline.followRenames([set[5].url: first.url])
        pipeline.sweepMetadata(of: set)
        set[6] = second.following([second.url: first.url])
        pipeline.followRenames([first.url: second.url])
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        for _ in 0..<2 {
            XCTAssertEqual(pipeline.captureIndex.metadata(of: set[5]), MetadataReads.metadata(first.url))
            XCTAssertEqual(pipeline.captureIndex.metadata(of: set[6]), MetadataReads.metadata(second.url))
            pipeline.sweepMetadata(of: set)
            XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })
        }
        XCTAssertEqual(reads.count, 21, "read again")
    }

    /// Names that go from one photo to another (#125) while the sweep reads, a decode's probe waits for it or a batch is on
    /// its way: no photo gets the capture time or the rating of the other.
    func testWhatIsReadOfANameIsNotTakenForThePhotoThatGotIt() {
        func file(_ name: String, _ id: UInt64) -> ImageFile {
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(name).jpg"), name: name + ".jpg", byteSize: 1000, modified: 1, fileID: id)
        }
        let a = file("a", 1), b = file("b", 2), x = file("x", 1), taken = file("a", 2)
        let five = CaptureMetadata(rating: 5), two = CaptureMetadata(rating: 2)
        let batches = LockedValue<[MetadataSweep.Batch]>([])
        let reads = LockedValue<[URL]>([])
        let gate = DispatchSemaphore(value: 0), reading = DispatchSemaphore(value: 0)
        let held = LockedValue(false)
        let sweep = MetadataSweep(reader: { url in
            reads.mutate { $0.append(url) }
            if held.value {
                reading.signal()
                _ = gate.wait(timeout: .now() + 20)
            }
            return url == b.url ? two : five
        }, publish: { batch in batches.mutate { $0.append(batch) } })
        defer { sweep.stop() }
        sweep.batchInterval = 0
        func last(_ generation: Int) -> MetadataSweep.Batch? {
            XCTAssertTrue(spin(timeout: 10) { batches.value.contains { $0.generation == generation && $0.isComplete } })
            return batches.value.last { $0.generation == generation }
        }
        // Probes of both, and `a` gets the name x and `b` that of `a` before the next set is given.
        let probed = Trace.now()
        sweep.note(a.url, stamp: FileStamp(a)!, metadata: five, began: probed)
        sweep.note(b.url, stamp: FileStamp(b)!, metadata: two, began: probed)
        sweep.follow(.renamed([x.url: a.url]))
        sweep.follow(.renamed([a.url: b.url]))
        _ = sweep.sweep([taken, x], from: nil, generation: 1)
        sweep.setAllowed(true)
        var batch = last(1)
        XCTAssertEqual(batch?.index.metadata(of: taken)?.rating, 2, "the photo with the name now")
        XCTAssertEqual(batch?.index.metadata(of: x)?.rating, 5)
        XCTAssertEqual(batch?.ratings.map(\.stars).sorted(), [2, 5])
        XCTAssertEqual(batch?.ratings.first { $0.url == a.url }?.stars, 2)
        XCTAssertEqual(reads.value, [], "both were probed")

        // A decode that began before the renames ends after the set was given.
        sweep.note(a.url, stamp: FileStamp(a)!, metadata: five, began: probed)
        _ = sweep.sweep([taken, x, file("c", 3)], from: nil, generation: 2)
        batch = last(2)
        XCTAssertEqual(batch?.index.metadata(of: taken)?.rating, 2)

        // A photo is read while names change: nothing is kept of it until the set with the new names is read.
        held.value = true
        let d = file("d", 4), e = file("e", 4)
        _ = sweep.sweep([d], from: nil, generation: 3)
        XCTAssertEqual(reading.wait(timeout: .now() + 10), .success)
        sweep.follow(.renamed([e.url: d.url]))
        sweep.follow(.renamed([d.url: e.url]))
        held.value = false
        gate.signal()
        XCTAssertNotNil(last(3))
        XCTAssertNil(last(3)?.index.metadata(of: d), "kept what may be another photo's")
        _ = sweep.sweep([d], from: nil, generation: 4)
        XCTAssertEqual(last(4)?.index.metadata(of: d)?.rating, 5)
    }

    /// Ratings of a set whose files are renamed (#125) before its batch lands are of names that may be other photos' by now: they
    /// are not handed over, and the first batch of the next set has them all.
    func testRatingsOfNamesThatPhotosLeftAreNotHandedOver() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let shown = makeFiles(1)
        var set = makeOthers(3)
        pipeline.setFiles(shown, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, shown[0], .screen) && pipeline.isDecodingDone })
        var handed: [String] = []
        pipeline.onCaptureMetadata = { handed += pipeline.capturedRatings.map(\.url.lastPathComponent) }
        pipeline.sweepMetadata(of: set)
        let deadline = giveUp(after: 10)
        while reads.count < 3, Date() < deadline { usleep(1000) }  // its batches wait for this thread
        XCTAssertEqual(reads.count, 3)
        let old = set[1].url
        set[1] = set[1].following([old: URL(fileURLWithPath: "/peekaboo-test/renamed.jpg")])
        pipeline.followRenames([set[1].url: old])
        spin(for: 0.2)
        XCTAssertEqual(handed, [])
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 10) { pipeline.isMetadataComplete })
        XCTAssertEqual(Set(handed), Set(set.map(\.name)))
    }

    /// A photo whose file the app turned (#126) keeps what is known of it, for the version it is now: at once, in the batches
    /// that were on their way, and for the set given next, which reads nothing again. Its name may be new too.
    func testAPhotoTheAppTurnedIsNotReadAgain() throws {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        func turn(_ file: ImageFile, _ size: Int64) throws -> (change: FileOperations.Turned, file: ImageFile) {
            let was = try XCTUnwrap(FileStamp(file)), now = FileStamp(size: size, modified: was.modified + 5, fileID: was.fileID &+ 1)
            return (FileOperations.Turned(url: file.url, by: .right, was: was, now: now), file.restamped(now))
        }
        // Photos that a filter leaves out of the set shown: nothing but the sweep reads them.
        let shown = makeFiles(1)
        var set = makeOthers(6)
        pipeline.setFiles(shown, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, shown[0], .screen) })
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 10) { pipeline.isMetadataComplete })
        XCTAssertEqual(reads.count, 6)
        let stale = set[1]

        // Turned twice, and another once: each is known as it is now, and by no version in between.
        for i in [1, 1, 3] {
            let (change, file) = try turn(set[i], 7000)
            XCTAssertNil(pipeline.captureIndex.metadata(of: file))
            _ = pipeline.take(change)
            set[i] = file
            XCTAssertEqual(pipeline.captureIndex.metadata(of: file), MetadataReads.metadata(file.url))
        }
        XCTAssertTrue(pipeline.isMetadataComplete)
        XCTAssertNotNil(pipeline.captureIndex.metadata(of: stale), "the entry itself")

        // One of another version than the one known is another photo's.
        let (foreign, stranger) = try turn(set[4].restamped(FileStamp(size: 1, modified: 1, fileID: 99)), 9000)
        _ = pipeline.take(foreign)
        XCTAssertNil(pipeline.captureIndex.metadata(of: stranger))

        // A photo turned, renamed and turned again before the next set.
        let renamed = set[1].following([set[1].url: URL(fileURLWithPath: "/peekaboo-test/renamed-901.jpg")])
        pipeline.followRenames([renamed.url: set[1].url])
        let (again, last) = try turn(renamed, 8500)
        _ = pipeline.take(again)
        XCTAssertEqual(pipeline.captureIndex.metadata(of: last), MetadataReads.metadata(stale.url))
        set[1] = last
        pipeline.sweepMetadata(of: set)
        XCTAssertTrue(spin(timeout: 10) { pipeline.isMetadataComplete })
        for file in set { XCTAssertNotNil(pipeline.captureIndex.metadata(of: file), file.name) }
        XCTAssertEqual(reads.count, 6, "read again")

        // Turned while the sweep's batches are on their way: they have the version before.
        set += makeOthers(4, from: 2000)
        pipeline.sweepMetadata(of: set)
        let deadline = giveUp(after: 10)
        while reads.count < 10, Date() < deadline { usleep(1000) }  // its batches wait for this thread
        let (meanwhile, now) = try turn(set[7], 7000)
        _ = pipeline.take(meanwhile)
        XCTAssertTrue(spin(timeout: 10) { pipeline.isMetadataComplete })
        XCTAssertNotNil(pipeline.captureIndex.metadata(of: now))
        XCTAssertEqual(reads.count, 10)
    }

    /// A decode of the folder left lands after the next folder's set was given: its probe is no entry of the new index.
    func testAProbeOfTheSetBeforeIsDropped() {
        let reads = MetadataReads(delayMs: 0)
        let fake = FakeDecoder()
        let release = DispatchSemaphore(value: 0)
        let files = makeFiles(6)
        let held = files[1].url
        fake.hold = { url, tier in
            guard url == held, tier == .screen else { return false }
            release.wait()
            return true
        }
        let pipeline = makePipeline(CapturingDecoder(fake), reads: reads)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) && fake.calls(.screen).contains { $0.url == held } })
        pipeline.sweepMetadata(of: files)
        let other = makeOthers(20)
        pipeline.sweepMetadata(of: other)
        spin(for: 0.1)
        release.signal()  // its probe is noted as the decode ends, after the new set
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete && pipeline.metadataPass.files == 20 })
        XCTAssertEqual(reads.count, 20)
        XCTAssertEqual(pipeline.captureIndex.count, 20)
        XCTAssertNil(pipeline.captureIndex.metadata(of: files[1]), "the probe of a file of the set before was kept")
    }

    /// No file is read while a decode is queued or running (one being read when a decode starts finishes): the sweep
    /// never delays the image on screen or its neighbours, through a browse of steps that each decode.
    func testNeverReadsBesideADecode() {
        let reads = MetadataReads(delayMs: 1)
        let decoder = FakeDecoder(latencyMs: [.preview: 4, .screen: 30, .full: 60])
        let pipeline = makePipeline(decoder, reads: reads)
        let files = makeFiles(40)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) })
        pipeline.sweepMetadata(of: makeOthers(3000))
        XCTAssertTrue(spin(timeout: 30) { reads.count >= 10 })
        for i in 1...12 {
            pipeline.navigate(to: i, isRepeat: false)
            spin(for: 0.18)
        }
        spin(for: 0.3)
        let decodes = decoder.calls.filter { $0.tier != .preview }.compactMap { call in call.end.map { (call.start, $0) } }
        XCTAssertGreaterThan(decodes.count, 12)
        // A read that began while a sharp tier decoded (30–60 ms), past 10 ms of slack for a read that had passed the
        // gate just before the decode started (its thread can be preempted in between on a loaded machine): without the
        // gate, dozens.
        let beside = reads.all.filter { read in decodes.contains { read.start > $0.0 + 10_000_000 && read.start < $0.1 } }
        XCTAssertLessThanOrEqual(beside.count, 1, "\(beside.count) of \(reads.count) reads began beside a decode")
        XCTAssertTrue(spin(timeout: 30) { reads.count > 30 }, "the sweep goes on between the steps, and after them")
    }

    /// While the user skims nothing is read, even with nothing to decode (the set's images are all sharp); the sweep
    /// goes on when the skim ends.
    func testPausesWhileSkimming() {
        let reads = MetadataReads(delayMs: 2)
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 3, .full: 4])
        let pipeline = makePipeline(decoder, reads: reads) { $0.tuning.fullMaxCostMs = 0 }
        let files = makeFiles(3)
        pipeline.setFiles(files, index: 1)
        XCTAssertTrue(spin { files.allSatisfy { self.has(pipeline, $0, .screen) } }, "the three images are sharp")
        pipeline.sweepMetadata(of: makeOthers(3000))
        XCTAssertTrue(spin(timeout: 30) { reads.count >= 10 })
        let calls = decoder.calls.count
        var steps: [UInt64] = []
        for step in 0..<24 {
            steps.append(Trace.now())
            pipeline.navigate(to: [2, 1, 0, 1][step % 4], isRepeat: true)
            spin(for: 0.025)
        }
        steps.append(Trace.now())
        XCTAssertEqual(decoder.calls.count, calls, "the skim decoded nothing: only the skim stops the sweep")
        // Between two steps less than 100 ms apart the user skims (a loaded machine may leave a longer gap, which ends
        // the skim); a read that passed the gate just before a step gets 3 ms.
        let skims = zip(steps, steps.dropFirst()).filter { $1 &- $0 < 100_000_000 }
        let during = reads.all.filter { read in skims.contains { read.start > $0.0 + 3_000_000 && read.start < $0.1 } }
        XCTAssertGreaterThan(skims.count, 12)
        XCTAssertEqual(during.count, 0, "\(during.count) reads while skimming")
        let before = reads.count
        XCTAssertTrue(spin(timeout: 30) { reads.count > before + 5 }, "the sweep goes on after the skim")
    }

    /// The gate follows the image on screen: closed until it is sharp, open once it is (or once it cannot be: a file that
    /// fails), closed while held (the viewer's tag read) and while the window is closed.
    func testWaitsForTheImageOnScreenAndWhileHeld() {
        let reads = MetadataReads(delayMs: 0)
        let decoder = FakeDecoder(latencyMs: [.preview: 2, .screen: 150, .full: 200])
        decoder.failing = ["img0010.jpg"]
        decoder.failingTiers = [.screen, .full]
        let pipeline = makePipeline(decoder, reads: reads)
        let files = makeFiles(20)
        var sharpAt: UInt64?
        pipeline.onDecoded = { file, image in
            if file == files[0], image.tier == .screen, sharpAt == nil { sharpAt = Trace.now() }
        }
        pipeline.setFiles(files, index: 0)
        pipeline.sweepMetadata(of: makeOthers(100))
        XCTAssertFalse(pipeline.metadataGateOpen, "the image on screen is not sharp yet")
        XCTAssertFalse(pipeline.metadataThreadStarted, "the sweep's thread started before the first sharp frame")
        XCTAssertTrue(spin(timeout: 30) { reads.count > 0 })
        XCTAssertNotNil(sharpAt)
        XCTAssertGreaterThan(reads.all[0].start, sharpAt ?? .max, "read before the image on screen was sharp")
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete })

        // A jump to an image not decoded yet closes the gate at once; one that cannot be decoded opens it.
        pipeline.navigate(to: 15, isRepeat: false)
        XCTAssertFalse(pipeline.metadataGateOpen)
        XCTAssertTrue(spin(timeout: 30) { pipeline.metadataGateOpen })
        pipeline.navigate(to: 10, isRepeat: false)
        XCTAssertTrue(spin(timeout: 30) { !pipeline.awaitsSharpTier(files[10]) && pipeline.metadataGateOpen },
                      "an image that cannot be decoded does not hold the sweep")

        pipeline.holdsMetadataSweep = true
        XCTAssertFalse(pipeline.metadataGateOpen)
        let held = reads.count
        pipeline.sweepMetadata(of: makeOthers(50, from: 7000))
        spin(for: 0.3)
        XCTAssertEqual(reads.count, held, "read while held")
        pipeline.holdsMetadataSweep = false
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete && reads.count == held + 50 })

        var closed = pipeline.config
        closed.tuning.metadataSweep = false
        pipeline.updateConfig(closed)
        XCTAssertTrue(spin { !pipeline.metadataGateOpen })
        pipeline.sweepMetadata(of: makeOthers(50, from: 8000))
        spin(for: 0.3)
        XCTAssertEqual(reads.count, held + 50, "read while the window is closed")
    }

    /// The sweep's thread ends with the pipeline: nothing is read once it is gone.
    func testStopsWithThePipeline() {
        let reads = MetadataReads(delayMs: 1)
        var pipeline: ImagePipeline? = makePipeline(FakeDecoder(), reads: reads)
        let files = makeFiles(2)
        pipeline?.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline!, files[0], .screen) })
        pipeline?.sweepMetadata(of: makeOthers(5000))
        XCTAssertTrue(spin(timeout: 30) { reads.count > 5 })
        pipeline = nil
        // The read that runs may end late; left alone, the sweep reads a photo about every millisecond, all 5,000 of them.
        var last = reads.count, isStill = false
        for _ in 0..<10 where !isStill {
            spin(for: 0.2)
            isStill = reads.count == last
            last = reads.count
        }
        XCTAssertTrue(isStill, "the sweep read on after its pipeline was gone")
        XCTAssertLessThan(last, 5000)
    }

    /// Nothing starts before the first set is given: a pipeline that decodes without one has no sweep thread and reads
    /// nothing.
    func testNothingRunsBeforeASetIsGiven() {
        let reads = MetadataReads(delayMs: 0)
        let pipeline = makePipeline(FakeDecoder(), reads: reads)
        let files = makeFiles(10)
        pipeline.setFiles(files, index: 0)
        XCTAssertTrue(spin { self.has(pipeline, files[1], .screen) })
        pipeline.sweepMetadata(of: [])
        spin(for: 0.2)
        XCTAssertEqual(reads.count, 0)
        XCTAssertFalse(pipeline.metadataGateOpen, "an empty set starts nothing")
        XCTAssertFalse(pipeline.metadataThreadStarted)
    }

    /// A pipeline that swept lets go of its scheduler, decoder and pool when it is freed: the sweep and the scheduler
    /// hold each other only weakly.
    func testThePipelineIsFreedWithItsDecoder() {
        let reads = MetadataReads(delayMs: 0)
        weak var weakDecoder: FakeDecoder?
        weak var weakPool: PixelBufferPool?
        var pipeline: ImagePipeline? = {
            let decoder = FakeDecoder()
            weakDecoder = decoder
            let pipeline = makePipeline(decoder, reads: reads)
            weakPool = pipeline.pool
            return pipeline
        }()
        let files = makeFiles(5)
        pipeline?.setFiles(files, index: 0)
        pipeline?.sweepMetadata(of: makeOthers(20))
        XCTAssertTrue(spin(timeout: 30) { pipeline!.isMetadataComplete })
        pipeline = nil
        XCTAssertTrue(spin(timeout: 5) { weakDecoder == nil && weakPool == nil },
                      "the decoder or the pool outlived its pipeline")
    }

    /// A memory-pressure warning closes the gate, and its end opens it again without a step.
    func testPressureClosesTheGateUntilItEnds() {
        let reads = MetadataReads(delayMs: 0)
        // No full-resolution dwell: nothing but the pressure's end would plan again.
        let pipeline = makePipeline(FakeDecoder(), reads: reads) { $0.tuning.fullMaxCostMs = 0 }
        pipeline.pressureHold = 300_000_000
        let files = makeFiles(5)
        pipeline.setFiles(files, index: 0)
        pipeline.sweepMetadata(of: makeOthers(20))
        XCTAssertTrue(spin(timeout: 30) { pipeline.isMetadataComplete && pipeline.metadataGateOpen })
        spin(for: 0.3)
        let start = Trace.now()
        pipeline.handleMemoryPressure(critical: false)
        XCTAssertTrue(spin { !pipeline.metadataGateOpen }, "pressure left the gate open")
        XCTAssertTrue(spin(timeout: 5) { pipeline.metadataGateOpen }, "the gate stayed closed after the pressure")
        XCTAssertGreaterThanOrEqual(Trace.ms(since: start), 290, "the gate opened before the pressure ended")
    }
}
