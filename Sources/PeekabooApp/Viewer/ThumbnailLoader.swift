import CoreGraphics
import Foundation
import PeekabooCore

/// Thumbnails for the image list, made off the main thread and kept for the files' versions.
///
/// - From the cheapest source there is, decided when the job starts (so what landed meanwhile counts):
///   1. A tier of the file the viewer holds (`tier`: the pipeline's smallest, a preview its sweep made or the screen tier
///      of the image on screen and of its prefetched neighbours), drawn smaller: no file read, no decode (a 15–24 MP
///      screen tier is sampled first: 0.6–1.5 ms, `Thumbnail.make(from:)`). An HDR or half-float tier counts as none.
///   2. The file's embedded preview (JPEG EXIF thumbnail, HEIC thumbnail item, RAW preview, CR3 rendition).
///   Both on a utility queue, two at a time, never while the viewer decodes the image on screen or its window is closed
///   (`isPaused`).
///   3. A file without either is decoded, QuickLook's thumbnail cache first, only as the viewer's pipeline allows it
///      (`whenIdle`: once nothing of its own is queued or decoding and the plan after its last decode has nothing more,
///      one at a time, never on the hardware engines beside a sweep job). Whole-file decodes beside the prefetch took
///      the HEVC engine the next image needs: on the corpus's HEICs its screen tier came 26 % later (44 against 35 ms).
///      A tier that lands for such a file while it waits is used instead (`tierLanded`).
/// - Asked for only by the rows on screen; a row that leaves takes its waiting job with it.
/// - Cached by file version (`NSCache`, 32 MB: about 1,200 rows), so a file saved anew gets a new one; a file without a
///   thumbnail is remembered too and not tried again. Small images only: at most `maxPixelSize` on their long side, in
///   the layout Core Animation shows as it is.
///
/// Main thread only, except the jobs.
final class ThumbnailLoader {
    /// How thumbnails are made, blocking, off the main thread: the standard sources (`standard`), or a test's.
    struct Maker: Sendable {
        /// From `tier` (when one is given and can be drawn), else from the file's embedded preview; never decoding the
        /// image: `.needsDecode` when only that would make one.
        var cheap: @Sendable (_ url: URL, _ tier: DecodedImage?, _ maxPixelSize: Int) -> Cheap
        /// QuickLook's thumbnail, else the image decoded: run only when the pipeline is idle (`whenIdle`).
        var decode: @Sendable (_ url: URL, _ maxPixelSize: Int) -> CGImage?
    }

    /// What `Maker.cheap` made.
    enum Cheap {
        /// The thumbnail, or nil when the file has none (unreadable, a RAW without preview).
        case made(CGImage?)
        /// The file has no embedded preview: only decoding it makes one.
        case needsDecode
    }

    static let standard = Maker(
        cheap: { url, tier, size in
            if let tier, let image = Thumbnail.make(from: tier, maxPixelSize: size) { return .made(image) }
            switch Thumbnail.embedded(url, maxPixelSize: size) {
            case .image(let image, _): return .made(image)
            case .needsDecode: return .needsDecode
            case .unreadable: return .made(nil)
            }
        },
        decode: { url, size in
            Thumbnail.quickLook(url, maxPixelSize: size, timeout: 2) ?? Thumbnail.fromImage(url, maxPixelSize: size)
        })

    /// Cheap jobs running at once.
    static let lanes = 2

    /// A thumbnail looked up or made: its image, or nil when the file has none (unreadable, a RAW without preview).
    final class Entry {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    let maxPixelSize: Int
    /// Main thread: `file`'s thumbnail was made.
    var onLoaded: ((ImageFile, Entry) -> Void)?
    /// The smallest tier of a file the viewer holds, asked when its job starts (main thread).
    var tier: (ImageFile) -> DecodedImage? = { _ in nil }
    /// Runs `work` once the viewer's pipeline is idle (`ImagePipeline.runWhenIdle`) on `lane`, the resource it occupies;
    /// returns its ticket. Without a pipeline (tests of the loader alone): at once, on a utility queue.
    var whenIdle: (_ lane: DecodeLane, _ work: @escaping @Sendable () -> Void) -> Int = { _, work in
        DispatchQueue.global(qos: .utility).async(execute: work)
        return 0
    }
    /// Drops the work of a ticket `whenIdle` returned unless it started: true when it will not run.
    var cancelIdle: (Int) -> Bool = { _ in false }
    /// Holds the work handed to `whenIdle` (true: none of it starts) or lets it go (`ImagePipeline.holdsIdleWork`).
    var holdIdle: (Bool) -> Void = { _ in }
    /// While the viewer decodes the image on screen no job starts (one already running finishes), and the decodes that
    /// wait for the pipeline are held there (`holdIdle`), so none starts in a gap between its decodes (a skim's dwell).
    /// They stay queued: a pause and its end cost a lock each, whatever the number of rows waiting.
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            holdIdle(isPaused)
            if !isPaused { startJobs() }
        }
    }
    /// Thumbnails made: in all, from the viewer's tiers, and by decoding the file; requests dropped before they started.
    private(set) var made = 0
    private(set) var madeFromTiers = 0
    private(set) var madeByDecoding = 0
    private(set) var cancelled = 0
    /// Jobs asked for and not finished.
    var pendingCount: Int { waiting.count + running.count + decoding.count }
    /// Thumbnails the cache let go of: `NSCache` evicts on its own under memory pressure (a row on screen keeps its
    /// thumbnail in its layer; one configured again makes it again).
    var evicted: Int { evictions.count }

    private let maker: Maker
    private let queue = DispatchQueue(label: "peekaboo.thumbnails", qos: .utility, attributes: .concurrent)
    private let cache = NSCache<NSString, Entry>()
    /// The cache's delegate (`NSCache` does not retain it).
    private let evictions = Evictions()
    /// Crosses to the queue and the pipeline's idle thread and back (an `NSString` key is immutable).
    private struct Job: @unchecked Sendable {
        let file: ImageFile
        let key: NSString
        /// The file has no embedded preview (a cheap job found out): without a tier, it goes to the pipeline at once.
        var needsDecode = false
        /// A cheap job had a tier and made nothing of it either: only a decode makes this thumbnail, never another cheap
        /// job (which would make nothing again, over and over).
        var onlyDecode = false
    }
    /// Asked for, not started.
    private var waiting: [Job] = []
    /// Cheap jobs on the queue.
    private var running: Set<NSString> = []
    /// Their rows left while they ran: a file that turns out to need a decode is not decoded for them.
    private var abandoned: Set<NSString> = []
    /// Decodes handed to the pipeline (`whenIdle`), by key: waiting for it to be idle, or running.
    private var decoding: [NSString: (job: Job, ticket: Int)] = [:]

    init(maxPixelSize: Int, maker: Maker = ThumbnailLoader.standard) {
        self.maxPixelSize = maxPixelSize
        self.maker = maker
        cache.totalCostLimit = 32 << 20
        cache.delegate = evictions
    }

    /// The cache key of `file` as it is now: its path and version.
    static func key(_ file: ImageFile) -> NSString { "\(file.url.path)|\(file.version)" as NSString }

    func cached(_ key: NSString) -> Entry? { cache.object(forKey: key) }

    /// Make the thumbnail of `file` (whose key is `key`) unless it is cached or on its way; `onLoaded` delivers it.
    func request(_ file: ImageFile, key: NSString) {
        if running.contains(key) {
            abandoned.remove(key)  // its row is back: a decode it turns out to need is made
            return
        }
        guard decoding[key] == nil, cache.object(forKey: key) == nil, !waiting.contains(where: { $0.key == key }) else { return }
        waiting.append(Job(file: file, key: key))
        startJobs()
    }

    /// The row of `key` left the screen: its job does not start (one running finishes, and is kept).
    func cancel(_ key: NSString) {
        if let i = waiting.firstIndex(where: { $0.key == key }) {
            waiting.remove(at: i)
            cancelled += 1
        } else if let pending = decoding[key] {
            guard cancelIdle(pending.ticket) else { return }
            decoding[key] = nil
            cancelled += 1
        } else if running.contains(key) {
            abandoned.insert(key)
        }
    }

    /// The list closed: nothing more starts.
    func cancelAll() {
        cancelled += waiting.count
        waiting.removeAll()
        for (key, pending) in decoding where cancelIdle(pending.ticket) {
            decoding[key] = nil
            cancelled += 1
        }
        abandoned.formUnion(running)
    }

    /// The viewer decoded a tier of `file`: a decode of it still waiting for the pipeline is dropped, and the thumbnail
    /// is drawn from the tier instead.
    func tierLanded(_ file: ImageFile) {
        guard !decoding.isEmpty else { return }
        let key = Self.key(file)
        guard let pending = decoding[key], cancelIdle(pending.ticket) else { return }
        decoding[key] = nil
        waiting.insert(pending.job, at: 0)
        startJobs()
    }

    private func startJobs() {
        while !isPaused, !waiting.isEmpty {
            let job = waiting[0]
            // Only a tier a thumbnail can be drawn from counts (`Thumbnail.canMake`): not an HDR or half-float one
            // (OpenEXR, a float TIFF, `[decode] hdr`'s screen tiers), from which a file without an embedded preview
            // would come back `.needsDecode` from every cheap job.
            let tier = job.onlyDecode ? nil : tier(job.file).flatMap { Thumbnail.canMake(from: $0) ? $0 : nil }
            if tier == nil, job.needsDecode {
                waiting.removeFirst()
                decodeWhenIdle(job)
                continue
            }
            guard running.count < Self.lanes else { return }
            waiting.removeFirst()
            running.insert(job.key)
            let fromTier = tier != nil
            let url = job.file.url, size = maxPixelSize, cheap = maker.cheap
            // The tier is let go on the queue, after the draw: a screen tier the cache dropped meanwhile is freed there.
            queue.async { [weak self] in
                let started = Trace.now()
                let made = Delivery(url) { cheap($0, tier, size) }
                let ms = Trace.ms(since: started)
                DispatchQueue.main.async { self?.finishCheap(job, made, fromTier: fromTier, ms: ms) }
            }
        }
    }

    private func finishCheap(_ job: Job, _ made: Delivery, fromTier: Bool, ms: Double) {
        running.remove(job.key)
        let left = abandoned.remove(job.key) != nil
        switch made.cheap {
        case .made where made.isMissing:
            break
        case .made(let image):
            store(job.file, key: job.key, image: image, ms: ms, source: fromTier ? "the viewer's tier" : "the file")
            if fromTier { madeFromTiers += 1 }
        case .needsDecode where !left:
            // `startJobs` hands it to the pipeline, or draws it from a tier of the viewer's that landed while it ran; a
            // job that had a tier and still made nothing is decoded.
            var next = job
            next.needsDecode = true
            if fromTier { next.onlyDecode = true }
            waiting.insert(next, at: 0)
        case .needsDecode:
            break  // its row left: asked for again when it comes back
        }
        startJobs()
    }

    /// Hand `job` to the pipeline, which runs it once it is idle.
    private func decodeWhenIdle(_ job: Job) {
        let url = job.file.url, size = maxPixelSize, decode = maker.decode
        let loader = WeakLoader(self)
        let ticket = whenIdle(Thumbnail.decodeLane(for: url)) {
            let started = Trace.now()
            let made = Delivery(url) { .made(decode($0, size)) }
            let ms = Trace.ms(since: started)
            DispatchQueue.main.async { loader.loader?.finishDecode(job, made, ms: ms) }
        }
        decoding[job.key] = (job, ticket)
    }

    /// Reaches the loader from the pipeline's idle thread without keeping it alive; dereferenced on the main queue only.
    private final class WeakLoader: @unchecked Sendable {
        weak var loader: ThumbnailLoader?
        init(_ loader: ThumbnailLoader) { self.loader = loader }
    }

    private func finishDecode(_ job: Job, _ made: Delivery, ms: Double) {
        decoding[job.key] = nil
        if case .made(let image) = made.cheap, !made.isMissing {
            madeByDecoding += 1
            store(job.file, key: job.key, image: image, ms: ms, source: "the file decoded")
        }
        startJobs()
    }

    private func store(_ file: ImageFile, key: NSString, image: CGImage?, ms: Double, source: String) {
        made += 1
        let entry = Entry(image)
        cache.setObject(entry, forKey: key, cost: image.map { $0.bytesPerRow * $0.height } ?? 64)
        if Trace.enabled {
            Trace.log(String(format: "list thumbnail %@: %@ from %@ in %.2f ms", file.name,
                             image.map { "\($0.width)x\($0.height)" } ?? "none", source, ms))
        }
        onLoaded?(file, entry)
    }

    /// Carries a result from the queue to the main thread (a `CGImage` is immutable).
    private struct Delivery: @unchecked Sendable {
        let cheap: Cheap
        /// Nothing was made, and no file is there to make it from: not to be remembered.
        let isMissing: Bool

        /// What `make` makes of the file listed at `url`, where a rename has it now (`FileActions.reading`, #125).
        init(_ url: URL, _ make: (URL) -> Cheap) {
            let (made, place) = FileActions.reading(url) { place -> Cheap? in
                let made = make(place)
                if case .made(nil) = made { return nil }
                return made
            }
            cheap = made ?? .made(nil)
            isMissing = made == nil && !FileManager.default.fileExists(atPath: place.path)
        }
    }

    /// Counts the cache's evictions, which it reports from any thread.
    private final class Evictions: NSObject, NSCacheDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
            lock.lock()
            value += 1
            lock.unlock()
        }
    }
}
