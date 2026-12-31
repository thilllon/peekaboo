import CoreGraphics
import ImageIO
import Metal
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Makes thumbnails instantly (or after `delay`, or not before `release`) and records each job as it starts. Files
/// `needsDecode` names have no rendition in them: without a tier, their thumbnail is decoded (`Maker.decode`). Those
/// `isBlurred` names have a first one with too few pixels and, unless they need a decode, a sharp one.
final class ThumbnailRecorder: @unchecked Sendable {
    struct Call {
        let name: String
        let onMainThread: Bool
        let fromTier: Bool
        let sharp: Bool
        let decoded: Bool
        let box: PictureBox
    }

    private let lock = NSCondition()
    private var calls: [Call] = []
    private var running = 0
    private var most = 0
    private var held = false
    private var letGo: Set<String> = []
    private let delay: TimeInterval
    private let needsDecode: @Sendable (String) -> Bool
    private let isBlurred: @Sendable (String) -> Bool
    /// Called as each decode starts, on the thread that runs it (set before the viewer uses the recorder).
    var onDecode: (@Sendable (String) -> Void)?

    init(delay: TimeInterval = 0, needsDecode: @escaping @Sendable (String) -> Bool = { _ in false },
         isBlurred: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.delay = delay
        self.needsDecode = needsDecode
        self.isBlurred = isBlurred
    }

    var maker: ThumbnailLoader.Maker {
        ThumbnailLoader.Maker(
            cheap: { [self] url, tier, box, sharp in
                let name = url.lastPathComponent
                let blurred = tier == nil && isBlurred(name)
                if tier == nil, needsDecode(name), sharp || !blurred {
                    record(name, box, sharp: sharp)
                    return .needsDecode
                }
                return .picture(make(name, box, fromTier: tier != nil, sharp: sharp), isSharp: sharp || !blurred)
            },
            decode: { [self] url, box in
                onDecode?(url.lastPathComponent)
                return make(url.lastPathComponent, box, sharp: true, decoded: true)
            })
    }

    /// Jobs that start from now on finish only after `release`.
    func hold() { lock.withLock { (held, letGo) = (true, []) } }
    func release() {
        lock.withLock {
            held = false
            lock.broadcast()
        }
    }
    /// Those of one file alone may finish.
    func release(_ name: String) {
        lock.withLock {
            letGo.insert(name)
            lock.broadcast()
        }
    }

    private func record(_ name: String, _ box: PictureBox, fromTier: Bool = false, sharp: Bool, decoded: Bool = false) {
        lock.withLock {
            calls.append(Call(name: name, onMainThread: Thread.isMainThread, fromTier: fromTier, sharp: sharp, decoded: decoded,
                              box: box))
        }
    }

    private func make(_ name: String, _ box: PictureBox, fromTier: Bool = false, sharp: Bool, decoded: Bool = false) -> CGImage {
        record(name, box, fromTier: fromTier, sharp: sharp, decoded: decoded)
        lock.withLock {
            running += 1
            most = max(most, running)
            while held, !letGo.contains(name) { lock.wait() }
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.withLock { running -= 1 }
        let size = box.fit(3, 2)
        return Self.image(size.width, size.height)
    }

    /// The jobs that ended in a picture, or in "needs a decode", in the order they started.
    var jobs: [Call] { lock.withLock { calls } }
    /// Those that made a picture.
    var made: [Call] { jobs.filter { $0.decoded || $0.fromTier || !needsDecode($0.name) || (isBlurred($0.name) && !$0.sharp) } }
    var mostAtOnce: Int { lock.withLock { most } }
    func count(_ name: String) -> Int { made.filter { $0.name == name }.count }

    /// Its halves are two greys: scaled, there is an edge to see.
    static func image(_ width: Int, _ height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        return context.makeImage()!
    }
}

/// `base`, counting its jobs per file, and the cheap ones given a tier.
final class CountingMaker: @unchecked Sendable {
    let cheap = Locked<[String: Int]>([:])
    let givenATier = Locked<[String: Int]>([:])
    let decodes = Locked<[String: Int]>([:])
    private let base: ThumbnailLoader.Maker

    init(_ base: ThumbnailLoader.Maker) { self.base = base }

    var maker: ThumbnailLoader.Maker {
        ThumbnailLoader.Maker(
            cheap: { [self] url, tier, box, sharp in
                cheap.mutate { $0[url.lastPathComponent, default: 0] += 1 }
                if tier != nil { givenATier.mutate { $0[url.lastPathComponent, default: 0] += 1 } }
                return base.cheap(url, tier, box, sharp)
            },
            decode: { [self] url, box in
                decodes.mutate { $0[url.lastPathComponent, default: 0] += 1 }
                return base.decode(url, box)
            })
    }
}

/// The viewer's pipeline as the loader sees it: work waits here until the test runs it.
private final class IdleWork {
    private(set) var waiting: [(ticket: Int, name: String, work: @Sendable () -> Void)] = []
    private(set) var handed = 0
    private(set) var most = 0

    func attach(to loader: ThumbnailLoader) {
        loader.whenIdle = { [self] url, work in
            handed += 1
            waiting.append((handed, url.lastPathComponent, work))
            most = max(most, waiting.count)
            return handed
        }
        loader.cancelIdle = { [self] ticket in
            guard let i = waiting.firstIndex(where: { $0.ticket == ticket }) else { return false }
            waiting.remove(at: i)
            return true
        }
    }

    var names: [String] { waiting.map(\.name) }
    /// Run the first work that waits, on a thread of the pipeline's.
    func runOne() { DispatchQueue.global(qos: .utility).async(execute: waiting.removeFirst().work) }
}

/// The loader of the image list's thumbnails alone: no window, no pipeline.
final class ThumbnailLoaderTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-loader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// `count` files `p000.jpg`… listed, not written: only the makers here look at them.
    private func files(_ count: Int, prefix: String = "p") -> [ImageFile] {
        (0..<count).map { file(String(format: "\(prefix)%03d.jpg", $0), id: UInt64($0 + 1)) }
    }

    private func file(_ name: String, id: UInt64, modified: TimeInterval = 1, bytes: Int64 = 100) -> ImageFile {
        ImageFile(url: directory.appendingPathComponent(name), name: name, byteSize: bytes, modified: modified, fileID: id)
    }

    private func loader(_ maker: ThumbnailLoader.Maker, cacheBytes: Int = 32 << 20) -> ThumbnailLoader {
        ThumbnailLoader(maker: maker, cacheBytes: cacheBytes)
    }

    private func want(_ loader: ThumbnailLoader, _ files: [ImageFile], _ ranges: Range<Int>...) {
        let ranges = ranges.isEmpty ? [files.indices] : ranges
        loader.wanted = { ThumbnailLoader.Wanted(files: files, ranges: ranges) }
        loader.refresh()
    }

    private func spin(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        spinMainRunLoop(to: giveUp(after: seconds), until: condition)
    }

    private func spin(_ seconds: TimeInterval) { _ = spinMainRunLoop(to: Date().addingTimeInterval(seconds)) }

    /// Main-thread instructions of `body`, the median of `rounds` calls after a first one.
    private func instructions(rounds: Int, _ body: () -> Void) throws -> Int {
        typealias SelfCounts = @convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts") else {
            throw XCTSkip("no instruction counter here")
        }
        let selfCounts = unsafeBitCast(symbol, to: SelfCounts.self)
        func now() -> UInt64 {
            var counts = [UInt64](repeating: 0, count: 2)
            return counts.withUnsafeMutableBytes { selfCounts(1, $0.baseAddress!, 16) } == 0 ? counts[0] : 0
        }
        guard now() > 0 else { throw XCTSkip("no instruction counter here") }
        body()
        let costs = (0..<rounds).map { _ in
            let before = now()
            body()
            return Int(now() - before)
        }
        return costs.sorted()[rounds / 2]
    }

    // MARK: What is made, and in which order

    /// Every photo wanted has a first picture before any gets a second one, off the main thread, two at a time and in order.
    func testEveryPhotoGetsAFirstPictureBeforeAnyGetsABetterOne() {
        let recorder = ThumbnailRecorder(delay: 0.003, isBlurred: { _ in true })
        let loader = loader(recorder.maker), files = files(24)
        var landed: [String] = []
        loader.onLoaded = { landed.append($0.name) }
        want(loader, files)
        XCTAssertTrue(spin(10) { loader.pendingCount == 0 && !landed.isEmpty })
        let jobs = recorder.jobs
        // Two run at once: the last first one may begin a moment after the job that was handed out next.
        let first = jobs.filter { !$0.sharp }
        XCTAssertEqual(jobs.prefix(23).filter(\.sharp).map(\.name), [], "a second picture before the last first one")
        XCTAssertEqual(Set(first.map(\.name)).count, 24)
        XCTAssertEqual([first.count, jobs.count], [24, 48])
        XCTAssertEqual(landed.count, 48, "a picture that landed was not told of")
        XCTAssertFalse(jobs.contains { $0.onMainThread }, "a thumbnail was made on the main thread")
        XCTAssertEqual(recorder.mostAtOnce, ThumbnailLoader.lanes)
        // In the order wanted (two run at once, so the start of neighbours may swap).
        for (i, job) in first.enumerated() {
            XCTAssertLessThanOrEqual(abs(files.firstIndex { $0.name == job.name }! - i), 1, job.name)
        }
        // Done: nothing is made again.
        loader.refresh()
        spin(0.05)
        XCTAssertEqual(recorder.jobs.count, 48)
    }

    /// A photo no longer wanted when its turn comes is not made, and its decode is taken back from the pipeline; one still
    /// wanted keeps its place there.
    func testOnlyWhatIsWantedIsMade() {
        let recorder = ThumbnailRecorder(needsDecode: { $0.hasPrefix("d") })
        let loader = loader(recorder.maker), files = files(100) + files(100, prefix: "d").map {
            file($0.name, id: $0.fileID + 1000)
        }
        let idle = IdleWork()
        idle.attach(to: loader)
        recorder.hold()
        want(loader, files, 0..<20)
        XCTAssertTrue(spin(5) { recorder.jobs.count == 2 })
        want(loader, files, 60..<70)
        spin(0.02)
        recorder.release()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(Set(recorder.made.map(\.name)),
                       Set((files[0..<2] + files[60..<70]).map(\.name)), "made for photos that were scrolled past")

        want(loader, files, 100..<110)
        XCTAssertTrue(spin(5) { recorder.jobs.count == 22 && idle.waiting.count == 2 })
        XCTAssertEqual(idle.names, ["d000.jpg", "d001.jpg"])
        want(loader, files, 101..<111)
        XCTAssertTrue(spin(5) { idle.names == ["d001.jpg", "d002.jpg"] }, "\(idle.names) wait for the pipeline")
        want(loader, files, 0..<2)
        // The first step of the photo that came into view last may still run.
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 }, "decodes nobody wants wait: \(idle.names)")
    }

    /// Never more than two jobs, and never more than two decodes handed to the pipeline, which runs one at a time: a later
    /// photo's decode is not in front of one that comes to be wanted more.
    func testAtMostTwoJobsAndTwoDecodesAreOutAtOnce() {
        let recorder = ThumbnailRecorder(delay: 0.002, needsDecode: { $0.hasSuffix("1.jpg") || $0.hasSuffix("5.jpg") })
        let loader = loader(recorder.maker), idle = IdleWork(), files = files(40)
        idle.attach(to: loader)
        want(loader, files)
        XCTAssertTrue(spin(10) { recorder.jobs.count == 40 && loader.pendingCount == 8 })
        XCTAssertEqual(idle.names, ["p001.jpg", "p005.jpg"], "not the most wanted ones")
        for ran in 1...8 {
            idle.runOne()
            XCTAssertTrue(spin(5) { loader.madeByDecoding == ran })
        }
        XCTAssertEqual(loader.pendingCount, 0)
        XCTAssertEqual(recorder.mostAtOnce, ThumbnailLoader.lanes)
        XCTAssertEqual(idle.most, 2)
        XCTAssertEqual(idle.handed, 8)
        XCTAssertEqual(loader.made, 40)
    }

    /// Paused (the viewer decodes the image on screen): nothing starts, not even the look at what is wanted, and nothing is
    /// dropped; the decodes that wait at the pipeline stay there.
    func testAPauseStartsNothingAndDropsNothing() {
        let recorder = ThumbnailRecorder(needsDecode: { $0.hasPrefix("d") })
        let loader = loader(recorder.maker), idle = IdleWork()
        let files = files(20) + [file("d1.heic", id: 101), file("d2.heic", id: 102), file("d3.heic", id: 103)]
        idle.attach(to: loader)
        var asked = 0
        loader.wanted = {
            asked += 1
            return ThumbnailLoader.Wanted(files: files, ranges: [20..<23, 0..<20])
        }
        loader.isPaused = true
        loader.refresh()
        spin(0.05)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(recorder.jobs.count, 0, "a thumbnail started while paused")
        recorder.hold()
        loader.isPaused = false
        XCTAssertTrue(spin(5) { recorder.jobs.count >= 4 })
        loader.isPaused = true
        recorder.release()
        spin(0.05)
        let started = recorder.jobs.count
        XCTAssertLessThan(started, 23, "nothing left to pause")
        spin(0.05)
        XCTAssertEqual(recorder.jobs.count, started, "a landing started the next thumbnail while paused")
        loader.isPaused = false
        XCTAssertTrue(spin(5) { recorder.jobs.count == 23 && loader.pendingCount == 3 })
        let handed = idle.handed
        XCTAssertEqual(idle.names, ["d1.heic", "d2.heic"])
        loader.isPaused = true
        loader.isPaused = false
        spin(0.05)
        XCTAssertEqual(idle.names, ["d1.heic", "d2.heic"], "a waiting decode was taken back")
        XCTAssertEqual(idle.handed, handed, "waiting decodes were handed over again")
        XCTAssertEqual(asked, 1, "a pause asked again what is wanted")
    }

    /// What is wanted is asked once for all the changes of a turn, and by no picture that lands.
    func testALandingAsksForNothing() {
        let recorder = ThumbnailRecorder(isBlurred: { _ in true })
        let loader = loader(recorder.maker), files = files(60)
        var asked = 0
        loader.wanted = {
            asked += 1
            return ThumbnailLoader.Wanted(files: files, ranges: [files.indices])
        }
        for _ in 0..<5 { loader.refresh() }
        XCTAssertEqual(asked, 0, "asked in the turn of the change")
        XCTAssertTrue(spin(10) { recorder.jobs.count == 120 && loader.pendingCount == 0 })
        XCTAssertEqual(asked, 1)
    }

    // MARK: Sources

    /// Each thumbnail comes from the cheapest source, decided when its job starts: a tier the viewer holds (also one that
    /// landed while the job waited), else a rendition in the file, else a decode of the file, which is handed to the
    /// pipeline to run once it is idle. A tier that lands while that decode waits is used instead.
    func testThumbnailsComeFromTheCheapestSource() throws {
        let tier = try makeTier(.bgra8, width: 192, height: 128)
        let names = ["p0.jpg", "p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg", "p5.jpg", "d6.heic", "d7.heic", "d8.png"]
        let files = names.enumerated().map { file($1, id: UInt64($0 + 1)) }
        // Files named d… have nothing embedded.
        let recorder = ThumbnailRecorder(needsDecode: { $0.hasPrefix("d") })
        let loader = loader(recorder.maker), idle = IdleWork()
        idle.attach(to: loader)
        var held: Set<String> = ["p0.jpg", "p3.jpg"], sizes: Set<Int> = [], unplaced: [String] = []
        loader.tier = { file, position, atLeast in
            sizes.insert(atLeast)
            if let position { XCTAssertEqual(files[position], file, "it is asked for where it is not") } else { unplaced.append(file.name) }
            return held.contains(file.name) ? tier : nil
        }
        loader.isPaused = true
        want(loader, files)
        spin(0.02)
        held.insert("p5.jpg")  // landed while the jobs waited
        loader.isPaused = false
        XCTAssertTrue(spin(5) { loader.pendingCount == 3 && idle.waiting.count == 2 }, "\(loader.pendingCount) pending")
        XCTAssertEqual(Set(recorder.made.filter(\.fromTier).map(\.name)), ["p0.jpg", "p3.jpg", "p5.jpg"])
        XCTAssertEqual(Set(recorder.made.filter { !$0.fromTier }.map(\.name)), ["p1.jpg", "p2.jpg", "p4.jpg"])
        XCTAssertEqual(loader.madeFromTiers, 3)
        XCTAssertEqual(sizes, [96], "the smallest tier with the box's pixels is asked for")
        XCTAssertEqual(unplaced, [], "looked for by name")

        // A tier of d6 lands while its decode waits: the thumbnail is drawn from it, and the next decode takes its place.
        held.insert("d6.heic")
        loader.tierLanded(files[6])
        XCTAssertTrue(spin(5) { recorder.count("d6.heic") == 1 && idle.names == ["d7.heic", "d8.png"] })
        XCTAssertEqual(recorder.made.first { $0.name == "d6.heic" }?.fromTier, true)
        // One of a file whose decode already runs changes nothing.
        idle.runOne()
        held.insert("d7.heic")
        loader.tierLanded(files[7])
        XCTAssertTrue(spin(5) { loader.madeByDecoding == 1 })
        idle.runOne()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(recorder.made.filter(\.decoded).map(\.name), ["d7.heic", "d8.png"])
        XCTAssertFalse(recorder.made.contains { $0.onMainThread })
        XCTAssertEqual(loader.made, names.count)
        XCTAssertEqual(Set(names.map { recorder.count($0) }), [1])
    }

    /// A tier with too few pixels for a sharp picture (a sweep's preview, in a large box) gives the first one only; a sharp
    /// one that lands later replaces it without the file being read.
    func testASmallTierGivesTheFirstPictureAndALargeOneTheSharpOne() throws {
        let small = try makeTier(.bgra8, width: 120, height: 80), large = try makeTier(.bgra8, width: 1200, height: 800)
        let pool = PixelBufferPool(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let counts = CountingMaker(ThumbnailLoader.standard(decoder: ImageIODecoder(), pool: pool))
        let loader = loader(counts.maker), idle = IdleWork()
        idle.attach(to: loader)
        loader.box = PictureBox(width: 296, height: 256)
        // A PNG has nothing embedded.
        let url = directory.appendingPathComponent("photo.png")
        try png(ThumbnailRecorder.image(1200, 800)).write(to: url)
        let photo = file("photo.png", id: 7)
        var tier = small
        loader.tier = { _, _, _ in tier }
        want(loader, [photo])
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 })
        XCTAssertEqual(loader.picture(of: photo).map { [$0.width, $0.height] }, [296, 197], "the first picture is scaled up")
        XCTAssertEqual(counts.givenATier.value, ["photo.png": 1])
        loader.tierLanded(photo)  // the small one again: no picture for this box
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 && loader.pendingCount == 1 })
        XCTAssertEqual(counts.givenATier.value, ["photo.png": 1], "a tier that is too small was drawn again")
        tier = large
        loader.tierLanded(photo)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(counts.givenATier.value, ["photo.png": 2])
        XCTAssertEqual(counts.decodes.value, [:])
        XCTAssertEqual(loader.madeFromTiers, 2)
        XCTAssertTrue(idle.waiting.isEmpty)
    }

    /// A tier no thumbnail can be drawn from (half floats, as a half-float OpenEXR or TIFF decodes to, and the HDR screen
    /// tiers of `[decode] hdr`) counts as none: a file with nothing embedded gets one cheap job, then a decode handed to the
    /// pipeline, never cheap job after cheap job. Nor does a job that had a tier and made nothing go back to the cheap lanes.
    func testATierNoThumbnailCanBeDrawnFromCountsAsNone() throws {
        let halfFloat = try makeTier(.rgba16f), hdr = try makeTier(.rgba16f, hdr: true), sdr = try makeTier(.bgra8)
        XCTAssertFalse(Thumbnail.canMake(from: halfFloat))
        XCTAssertFalse(Thumbnail.canMake(from: hdr))
        XCTAssertTrue(Thumbnail.canMake(from: sdr))
        let recorder = ThumbnailRecorder(needsDecode: { _ in true })
        let counts = CountingMaker(recorder.maker), files = [file("float.png", id: 1), file("hdr.png", id: 2)]
        let loader = loader(counts.maker), idle = IdleWork()
        idle.attach(to: loader)
        loader.tier = { file, _, _ in file.name == "float.png" ? halfFloat : hdr }
        want(loader, files)
        XCTAssertTrue(spin(5) { idle.handed == 2 }, "\(idle.handed) decodes handed to the pipeline, cheap jobs: \(counts.cheap.value)")
        for file in files { loader.tierLanded(file) }  // of the viewer's decode of it
        spin(0.1)
        XCTAssertEqual(counts.cheap.value, ["float.png": 1, "hdr.png": 1], "cheap jobs ran again")
        XCTAssertEqual(counts.givenATier.value, [:], "a tier no thumbnail can be drawn from was given to the maker")
        XCTAssertEqual(loader.made, 0)
        XCTAssertEqual(idle.waiting.count, 2, "the decodes no longer wait for the pipeline")

        // A maker that makes nothing from a tier it was given (here never anything): one cheap job, then the pipeline.
        let tries = Locked(0)
        let stubborn = self.loader(ThumbnailLoader.Maker(cheap: { _, _, _, _ in
            tries.mutate { $0 += 1 }
            return .needsDecode
        }, decode: { _, _ in nil }))
        let decodes = IdleWork()
        decodes.attach(to: stubborn)
        stubborn.tier = { _, _, _ in sdr }
        want(stubborn, [files[0]])
        XCTAssertTrue(spin(5) { decodes.handed == 1 }, "\(tries.value) cheap jobs, no decode")
        spin(0.1)
        XCTAssertEqual(tries.value, 1, "a job that made nothing of its tier went back to the cheap lanes")
    }

    // MARK: Boxes

    /// Another box: a sharp picture that is much larger is drawn smaller without the file, one that is smaller is made again, and
    /// the old one stands in until then.
    func testANewBoxRedrawsALargerPictureWithoutTheFile() {
        let recorder = ThumbnailRecorder()
        let loader = loader(recorder.maker), files = files(6)
        loader.box = PictureBox(width: 296, height: 256)
        want(loader, files)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.made == 6 })
        XCTAssertEqual(loader.picture(of: files[0])?.width, 296)
        loader.box = PictureBox(width: 96, height: 96)
        XCTAssertEqual(loader.picture(of: files[0])?.width, 296, "the old picture stands in")
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && files.allSatisfy { loader.picture(of: $0)?.width == 96 } })
        XCTAssertEqual(loader.picture(of: files[5])?.height, 64)
        XCTAssertEqual(recorder.jobs.count, 6, "the files were read again")
        recorder.hold()
        loader.box = PictureBox(width: 200, height: 200)
        XCTAssertTrue(spin(5) { recorder.jobs.count == 8 })
        XCTAssertEqual(loader.picture(of: files[0])?.width, 96, "the old picture stands in")
        // Yet another one while those run: what lands for the box before is made again, also of a photo that was passed as the
        // next ones were started.
        loader.box = PictureBox(width: 300, height: 300)
        spin(0.02)
        recorder.release(files[1].name)
        XCTAssertTrue(spin(5) { recorder.jobs.contains { $0.box.width == 300 && $0.name == files[2].name } })
        recorder.release()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && files.allSatisfy { loader.picture(of: $0)?.width == 300 } },
                      "\(files.map { loader.picture(of: $0)?.width ?? 0 })")
        XCTAssertEqual(recorder.jobs.filter { $0.box.width == 300 }.count, 6)
    }

    /// The box changes and changes back while pictures for the one in between are being made: a photo that is done keeps its
    /// picture of the right size, and what was made for one that is not is drawn smaller.
    func testABoxThatComesBackIsNotLeftWithPicturesOfTheOneBetween() {
        let small = PictureBox(width: 120, height: 120), large = PictureBox(width: 296, height: 296)
        let recorder = ThumbnailRecorder()
        let loader = loader(recorder.maker), files = files(10)
        loader.box = small
        want(loader, files, 0..<6)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.made == 6 })
        for (wanted, started) in [(0..<6, 2), (6..<10, 4)] {
            recorder.hold()
            want(loader, files, wanted)
            loader.box = large
            XCTAssertTrue(spin(5) { recorder.jobs.filter { $0.box == large }.count == started })
            loader.box = small
            spin(0.02)
            recorder.release()
            XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        }
        XCTAssertEqual(files.map { loader.picture(of: $0)?.width ?? 0 }, files.map { _ in 120 })
        XCTAssertEqual(recorder.jobs.filter { $0.box == small }.map(\.name).sorted(), (files[0..<6] + files[8...]).map(\.name),
                       "those with a large picture are drawn from it")

        // A decode for the box between that lands once the photo is done for this one: here its small picture needs none.
        let goes = DispatchSemaphore(value: 0), idle = IdleWork()
        let decoding = self.loader(ThumbnailLoader.Maker(cheap: { _, _, box, sharp in
            sharp ? .needsDecode : .picture(ThumbnailRecorder.image(box.width, box.height), isSharp: box == small)
        }, decode: { _, box in
            goes.wait()
            return ThumbnailRecorder.image(box.width, box.height)
        }))
        idle.attach(to: decoding)
        decoding.box = large
        want(decoding, [files[0]])
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 })
        idle.runOne()
        decoding.box = small
        XCTAssertTrue(spin(5) { decoding.picture(of: files[0])?.width == 120 })
        decoding.refresh()  // done: in no queue
        spin(0.02)
        goes.signal()
        XCTAssertTrue(spin(5) { decoding.madeByDecoding == 1 && decoding.pendingCount == 0 })
        XCTAssertEqual(decoding.picture(of: files[0])?.width, 120)
    }

    /// A photo whose file is being decoded for the box before when another comes: the picture is drawn again, smaller, without
    /// a second decode.
    func testADecodeForTheBoxBeforeIsDrawnForTheNewOne() {
        let recorder = ThumbnailRecorder(needsDecode: { _ in true }), idle = IdleWork()
        let loader = loader(recorder.maker), file = file("photo.png", id: 1)
        idle.attach(to: loader)
        loader.box = PictureBox(width: 296, height: 296)
        want(loader, [file])
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 })
        recorder.hold()
        idle.runOne()
        XCTAssertTrue(spin(5) { recorder.jobs.last?.decoded == true })
        loader.box = PictureBox(width: 120, height: 120)
        spin(0.02)
        recorder.release()
        XCTAssertTrue(spin(5) { loader.picture(of: file)?.width == 120 }, "\(loader.picture(of: file)?.width ?? 0) px")
        XCTAssertEqual(recorder.jobs.filter(\.decoded).count, 1, "decoded again")
    }

    /// Boxes that grow, as the cells of the grid do: each photo gets one sharp picture more, never a blurred one in place of what it
    /// has. As they shrink again nothing is read, decoded or drawn: what is there is large enough, until it has four times the
    /// pixels, and then it is drawn smaller.
    func testBoxesThatGrowAndShrinkAgainReadNothingTwice() {
        let recorder = ThumbnailRecorder(needsDecode: { $0 == "p001.jpg" }, isBlurred: { _ in true }), idle = IdleWork()
        let counting = CountingMaker(recorder.maker), loader = loader(counting.maker), files = files(4)
        idle.attach(to: loader)
        var least = files.map { _ in 0 }
        loader.onLoaded = { file in
            let i = files.firstIndex(of: file)!, width = loader.picture(of: file)?.width ?? 0
            XCTAssertGreaterThanOrEqual(width, least[i], "\(file.name) has a worse picture than before")
            least[i] = width
        }
        func settle(_ side: Int, line: UInt = #line) {
            loader.box = PictureBox(width: side, height: side)
            loader.refresh()
            XCTAssertTrue(spin(5) {
                if !idle.waiting.isEmpty { idle.runOne() }
                return loader.pendingCount == 0 && idle.waiting.isEmpty
            }, line: line)
        }
        want(loader, files)
        for side in [200, 250, 300] {
            settle(side)
            XCTAssertEqual(files.map { loader.picture(of: $0)?.width }, files.map { _ in side })
        }
        let made = recorder.jobs.count
        XCTAssertEqual(recorder.jobs.filter { $0.box.width > 200 && !$0.sharp }.count, 0, "a first picture once there is a sharp one")
        XCTAssertEqual(counting.decodes.value, ["p001.jpg": 3])
        XCTAssertEqual(counting.cheap.value, ["p000.jpg": 4, "p001.jpg": 2, "p002.jpg": 4, "p003.jpg": 4],
                       "a file that has to be decoded says so once")
        for side in [250, 200, 151, 200, 330] {
            settle(side)
            XCTAssertEqual(files.map { loader.picture(of: $0)?.width }, files.map { _ in 300 }, "\(side)")
        }
        XCTAssertEqual(recorder.jobs.count, made, "read again")
        least = files.map { _ in 0 }
        settle(150)
        XCTAssertEqual(files.map { loader.picture(of: $0)?.width }, files.map { _ in 150 }, "four times the pixels are kept")
        XCTAssertEqual(recorder.jobs.count, made, "read again to be smaller")
        settle(200)
        XCTAssertEqual(files.map { loader.picture(of: $0)?.width }, files.map { _ in 200 })
    }

    /// What a file has is too small for one box and large enough for another: it is read for the smaller one, though it said for the
    /// larger one that it has to be decoded.
    func testAFileIsReadForABoxItHasAPictureFor() {
        let idle = IdleWork(), files = files(1), reads = Locked<[Int]>([])
        let loader = loader(ThumbnailLoader.Maker(cheap: { _, _, box, _ in
            reads.mutate { $0.append(box.longSide) }
            return box.longSide > 300 ? .needsDecode : .picture(ThumbnailRecorder.image(box.width, box.width * 2 / 3), isSharp: true)
        }, decode: { _, box in ThumbnailRecorder.image(box.width, box.width * 2 / 3) }))
        idle.attach(to: loader)
        want(loader, files)
        for (side, read) in [(200, [200]), (400, [200, 400]), (280, [200, 400, 280]), (500, [200, 400, 280])] {
            loader.box = PictureBox(width: side, height: side)
            loader.refresh()
            XCTAssertTrue(spin(5) { side > 300 ? idle.waiting.count == 1 : loader.pendingCount == 0 }, "\(side)")
            XCTAssertEqual(loader.picture(of: files[0])?.width, [200: 200, 400: 200, 280: 280, 500: 280][side], "\(side)")
            XCTAssertEqual(reads.value, read, "\(side)")
        }
    }

    /// The viewer decodes a photo that was scrolled past while it waited for its decode, and then the box grows: what the viewer has is too
    /// small for that one, and the photo is decoded, with those after it.
    func testATierForTheBoxBeforeHoldsUpNoDecode() throws {
        let tier = try makeTier(.bgra8, width: 480, height: 320), idle = IdleWork(), files = files(3), others = (10..<13).map { file("o\($0).jpg", id: $0) }
        let loader = loader(ThumbnailLoader.Maker(cheap: { _, _, box, _ in
            box.longSide > 300 ? .needsDecode : .picture(ThumbnailRecorder.image(box.width, box.width * 2 / 3), isSharp: true)
        }, decode: { _, box in ThumbnailRecorder.image(box.width, box.width * 2 / 3) }))
        idle.attach(to: loader)
        func box(_ side: Int) {
            loader.box = PictureBox(width: side, height: side)
            loader.refresh()
        }
        want(loader, files)
        box(300)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        box(400)
        XCTAssertTrue(spin(5) { idle.waiting.count == 2 })
        want(loader, others)
        loader.tier = { file, _, _ in file == files[0] ? tier : nil }
        loader.tierLanded(files[0])
        XCTAssertTrue(spin(5) { idle.names == ["o10.jpg", "o11.jpg"] }, "\(idle.names)")
        box(800)
        want(loader, files)
        XCTAssertTrue(spin(5) {
            if !idle.waiting.isEmpty { idle.runOne() }
            return loader.pendingCount == 0
        }, "\(loader.pendingCount) pending")
        XCTAssertEqual(files.map { loader.picture(of: $0)?.width }, [800, 800, 800])
    }

    /// A box that grows and shrinks again before the decode for it began: what is there was sharp in it and is not decoded again.
    func testABoxThatGrewForAMomentDecodesNothing() {
        let recorder = ThumbnailRecorder(needsDecode: { _ in true }), idle = IdleWork()
        let loader = loader(recorder.maker), files = files(1)
        idle.attach(to: loader)
        loader.box = PictureBox(width: 200, height: 200)
        want(loader, files)
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 })
        idle.runOne()
        XCTAssertTrue(spin(5) { loader.picture(of: files[0])?.width == 200 })
        loader.box = PictureBox(width: 300, height: 300)
        XCTAssertTrue(spin(5) { idle.waiting.count == 1 }, "a sharper one is to be decoded")
        loader.box = PictureBox(width: 200, height: 200)
        XCTAssertTrue(spin(5) { idle.waiting.isEmpty && loader.pendingCount == 0 })
        loader.box = PictureBox(width: 210, height: 210)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(recorder.jobs.filter(\.decoded).count, 1)
    }

    /// A picture for the box before that lands late, for a photo that has a larger one: that one is what is drawn smaller.
    func testASmallPictureThatLandsLateReplacesNoLargerOne() {
        let recorder = ThumbnailRecorder(), loader = loader(recorder.maker), files = files(1)
        loader.box = PictureBox(width: 800, height: 800)
        want(loader, files)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.made == 1 })
        // Drawn for 100 while the box goes to 300, for both of which it is much too large.
        loader.box = PictureBox(width: 100, height: 100)
        loader.box = PictureBox(width: 300, height: 300)
        var widths: [Int] = []
        loader.onLoaded = { widths.append(loader.picture(of: $0)?.width ?? 0) }
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.picture(of: files[0])?.width == 300 }, "\(widths)")
        XCTAssertFalse(widths.contains(100), "\(widths)")
        XCTAssertEqual(recorder.jobs.count, 1, "read again")
    }

    // MARK: Files

    /// A file that cannot be read is tried once per version; one that is not there says nothing of the photo, which may
    /// have another name by now, and is tried again when it is wanted again.
    func testAnUnreadableFileIsTriedOncePerVersion() throws {
        let tries = Locked<[String: Int]>([:])
        let loader = loader(ThumbnailLoader.Maker(cheap: { url, _, _, _ in
            tries.mutate { $0[url.lastPathComponent, default: 0] += 1 }
            return url.pathExtension == "png" ? .needsDecode : .unreadable
        }, decode: { url, _ in
            tries.mutate { $0["decoded " + url.lastPathComponent, default: 0] += 1 }
            return nil
        }))
        for name in ["broken.jpg", "broken.png"] { try Data("no image".utf8).write(to: directory.appendingPathComponent(name)) }
        let broken = file("broken.jpg", id: 1), png = file("broken.png", id: 2), gone = file("gone.jpg", id: 3)
        var told: [String] = []
        loader.onLoaded = { told.append($0.name) }
        for round in 1...3 {
            want(loader, [broken, png, gone])
            XCTAssertTrue(spin(5) { loader.pendingCount == 0 && tries.value["gone.jpg"] == round }, "round \(round)")
        }
        XCTAssertEqual(tries.value, ["broken.jpg": 1, "broken.png": 1, "decoded broken.png": 1, "gone.jpg": 3])
        XCTAssertTrue(loader.isUnreadable(broken))
        XCTAssertTrue(loader.isUnreadable(png))
        XCTAssertFalse(loader.isUnreadable(gone), "a file that is not there was taken for unreadable")
        XCTAssertEqual(told.sorted(), ["broken.jpg", "broken.png"])
        XCTAssertNil(loader.picture(of: broken))
        let saved = file("broken.jpg", id: 1, modified: 2)
        XCTAssertFalse(loader.isUnreadable(saved))
        want(loader, [saved])
        XCTAssertTrue(spin(5) { tries.value["broken.jpg"] == 2 }, "the version saved since was not tried")
    }

    /// A photo that is renamed keeps its picture (also one that was being made); one written in place gets a new one. Where
    /// the volume has no identities, the name tells files apart.
    func testARenamedFileKeepsItsPictureAndASavedOneGetsANewOne() {
        let recorder = ThumbnailRecorder()
        let loader = loader(recorder.maker)
        let photo = file("before.jpg", id: 5), renamed = file("after.jpg", id: 5)
        recorder.hold()
        want(loader, [photo])
        XCTAssertTrue(spin(5) { recorder.jobs.count == 1 })
        want(loader, [renamed])  // while its thumbnail is made
        recorder.release()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertNotNil(loader.picture(of: renamed))
        XCTAssertEqual(recorder.jobs.count, 1, "made again for another name")
        for saved in [file("after.jpg", id: 5, modified: 2), file("after.jpg", id: 5, modified: 2, bytes: 101),
                      file("after.jpg", id: 6, modified: 2, bytes: 101)] {
            XCTAssertNil(loader.picture(of: saved), "the picture of another version")
            let before = recorder.jobs.count
            want(loader, [saved])
            XCTAssertTrue(spin(5) { loader.picture(of: saved) != nil })
            XCTAssertEqual(recorder.jobs.count, before + 1)
        }
        let nameless = [file("a.jpg", id: 0), file("b.jpg", id: 0)]
        want(loader, nameless)
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(Set(recorder.jobs.suffix(2).map(\.name)), ["a.jpg", "b.jpg"])
        XCTAssertFalse(loader.picture(of: nameless[0]) === loader.picture(of: nameless[1]))
    }

    /// A photo that gets another name while the job that is to read it waits, for a thread or for the pipeline, or runs is not
    /// found by that job: it is made under its new name, without another `refresh`.
    func testAPhotoRenamedBeforeItsFileIsReadIsMadeUnderItsNewName() throws {
        for decodes in [false, true] {
            let opened = Locked<[String]>([])
            let read: @Sendable (URL) -> CGImage? = { url in
                opened.mutate { $0.append(url.lastPathComponent) }
                return FileManager.default.fileExists(atPath: url.path) ? ThumbnailRecorder.image(96, 64) : nil
            }
            let goes = DispatchSemaphore(value: 0)
            let loader = loader(ThumbnailLoader.Maker(cheap: { url, _, _, _ in
                if decodes { return .needsDecode }
                goes.wait()
                return read(url).map { .picture($0, isSharp: true) } ?? .unreadable
            }, decode: { url, _ in read(url) }))
            let idle = IdleWork()
            idle.attach(to: loader)
            let before = file("before-\(decodes).png", id: 5), after = file("after-\(decodes).png", id: 5)
            try Data("a photo".utf8).write(to: before.url)
            want(loader, [before])
            XCTAssertTrue(decodes ? spin(5) { idle.waiting.count == 1 } : !spin(0.05) { loader.pendingCount == 0 })
            try FileManager.default.moveItem(at: before.url, to: after.url)
            want(loader, [after])
            spin(0.03)
            if decodes {
                idle.runOne()
                guard spin(5, until: { !idle.waiting.isEmpty }) else { return XCTFail("the photo is not read under its new name") }
                idle.runOne()
            } else {
                goes.signal()
                goes.signal()
            }
            XCTAssertTrue(spin(5) { loader.picture(of: after) != nil }, "no picture, opened \(opened.value)")
            XCTAssertEqual(opened.value, [before.name, after.name])
            XCTAssertFalse(loader.isUnreadable(after))
        }
    }

    /// Two names of one file (hard links), one of them gone and still listed: the other gives the picture, and the loader does not
    /// go round between them.
    func testTwoNamesOfAFileOneOfThemGone() throws {
        let tries = Locked<[String: Int]>([:])
        let loader = loader(ThumbnailLoader.Maker(cheap: { url, _, _, _ in
            tries.mutate { $0[url.lastPathComponent, default: 0] += 1 }
            return FileManager.default.fileExists(atPath: url.path) ? .picture(ThumbnailRecorder.image(96, 64), isSharp: true) : .unreadable
        }, decode: { _, _ in nil }))
        let gone = file("gone.jpg", id: 9), here = file("here.jpg", id: 9)
        want(loader, [gone, here])
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 })
        XCTAssertEqual(tries.value, ["gone.jpg": 1, "here.jpg": 1])
        XCTAssertNil(loader.picture(of: here), "neither is there")
        try Data("a photo".utf8).write(to: here.url)
        want(loader, [gone, here])
        XCTAssertTrue(spin(5) { loader.picture(of: here) != nil })
        XCTAssertEqual(tries.value, ["gone.jpg": 2, "here.jpg": 2])
    }

    // MARK: Memory

    /// The pictures held stay within the bytes allowed, those wanted longest ago going first; `trim` keeps those wanted now,
    /// `clear` none, and what lands after it is not kept. They are really freed.
    func testTheCacheIsBoundedAndFreed() {
        let alive = Locked(0)
        let recorder = ThumbnailRecorder()
        let one = 96 * 64 * 4 + 1024
        let loader = loader(ThumbnailLoader.Maker(cheap: { url, tier, box, sharp in
            _ = recorder.maker.cheap(url, tier, box, sharp)
            return .picture(counted(96, 64, alive), isSharp: true)
        }, decode: { _, _ in nil }), cacheBytes: 40 * one)
        let files = files(200)
        for start in stride(from: 0, to: 200, by: 10) {
            want(loader, files, start..<start + 10)
            XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.picture(of: files[start + 9]) != nil })
            XCTAssertLessThanOrEqual(loader.bytes, 40 * one)
        }
        let held = files.indices.filter { loader.picture(of: files[$0]) != nil }
        XCTAssertGreaterThanOrEqual(held.count, 30, "too much was let go")
        XCTAssertLessThan(200 - held[0], held.count + 10, "photos wanted earlier than some let go are kept")
        XCTAssertEqual(loader.bytes, held.count * one)
        XCTAssertTrue(spin(5) { alive.value == held.count }, "\(alive.value) pictures in memory, \(held.count) held")
        loader.trim()
        XCTAssertEqual(files.indices.filter { loader.picture(of: files[$0]) != nil }, Array(190..<200))
        XCTAssertEqual(recorder.jobs.count, 200)

        recorder.hold()
        want(loader, files, 0..<10)
        XCTAssertTrue(spin(5) { recorder.jobs.count == 202 })
        loader.clear()
        XCTAssertEqual(loader.bytes, 0)
        XCTAssertNil(loader.picture(of: files[195]))
        recorder.release()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && alive.value == 0 }, "\(alive.value) pictures are still in memory")
        XCTAssertEqual(recorder.jobs.count, 202, "a thumbnail started after the list closed")
        XCTAssertEqual(loader.bytes, 0, "a picture that landed after the list closed is kept")
        // Open again.
        loader.refresh()
        XCTAssertTrue(spin(5) { loader.pendingCount == 0 && loader.picture(of: files[9]) != nil })
    }

    /// A folder of 100,000: what is asked, and what a picture that lands costs the main thread, depend on the photos wanted
    /// (here a screenful of a large grid, 375) and not on the folder; both stay far below a frame.
    func testAskingAndLandingCostTheSameInAFolderOf100000() throws {
        let recorder = ThumbnailRecorder()
        var costs: [Int: Int] = [:]
        for count in [1000, 100_000] {
            let files = files(count)
            let loader = loader(recorder.maker)
            want(loader, files, count - 375..<count)
            XCTAssertTrue(spin(20) { loader.pendingCount == 0 && loader.made == 375 })
            // The turn of a refresh, everything held already.
            var asked = 0
            let ranges = [count - 375..<count]
            loader.wanted = {
                asked += 1
                return ThumbnailLoader.Wanted(files: files, ranges: ranges)
            }
            costs[count] = try instructions(rounds: 30) {
                loader.refresh()
                let before = asked
                while asked == before { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            }
        }
        let small = try XCTUnwrap(costs[1000]), large = try XCTUnwrap(costs[100_000])
        print("thumbnail loader: a refresh with 375 photos wanted takes \(small / 1000) k instructions among 1,000 photos, "
              + "\(large / 1000) k among 100,000")
        XCTAssertLessThan(large, small * 3 / 2 + 50_000, "the cost of asking grows with the folder")
    }

    private func makeTier(_ layout: PixelLayout, width: Int = 192, height: Int = 128, hdr: Bool = false) throws -> DecodedImage {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let space = CGColorSpace(name: layout == .rgba16f ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)!
        let pixels = try XCTUnwrap(PixelBufferPool(device: device).make(width: width, height: height, layout: layout,
                                                                        alpha: layout == .rgba16f ? .premultiplied : .opaque,
                                                                        colorSpace: space))
        return DecodedImage(pixels: pixels, tier: .screen, fullWidth: 6000, fullHeight: 4000, orientation: .up, isHDR: hdr,
                            decodeNanos: 0)
    }

    private func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

/// A picture that counts itself in `alive` as long as it is in memory.
private func counted(_ width: Int, _ height: Int, _ alive: Locked<Int>) -> CGImage {
    let bytes = UnsafeMutableRawPointer.allocate(byteCount: width * height * 4, alignment: 16)
    alive.mutate { $0 += 1 }
    let provider = CGDataProvider(dataInfo: Unmanaged.passRetained(alive).toOpaque(), data: bytes, size: width * height * 4) {
        info, data, _ in
        UnsafeMutableRawPointer(mutating: data).deallocate()
        Unmanaged<Locked<Int>>.fromOpaque(info!).takeRetainedValue().mutate { $0 -= 1 }
    }!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpace(name: CGColorSpace.displayP3)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}
