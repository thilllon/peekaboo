import CoreGraphics
import Foundation
import PeekabooCore

/// The pictures of a view of many photos (the image list, the thumbnail grid), made off the main thread and kept for the
/// files' versions.
///
/// The loader asks: the view says what it wants (`wanted`, the most wanted first) and when that may have changed
/// (`refresh`); no row requests or cancels anything. For each photo wanted, in up to three steps:
/// 1. `first`: a tier the viewer holds (`tier`: a preview its sweep made, the screen tier of the image on screen and of its
///    prefetched neighbours) drawn smaller, else the smallest rendition in the file (`Thumbnail.embedded`: 0.4–40 ms);
/// 2. `better`, once every photo wanted has had its first step, for a picture made from too few pixels for the box
///    (`Thumbnail.isSharp`): a larger tier, else a larger rendition in the file;
/// 3. `decode`, for a file with nothing (larger) in it: the image itself, through the viewer's decoder and only as the
///    viewer's pipeline allows it (`whenIdle`: once nothing of its own is queued or decoding and the plan after its last
///    decode has nothing more, one at a time, never on the hardware engines beside a sweep job). Whole-file decodes
///    beside the prefetch took the HEVC engine the next image needs: on the corpus's HEICs its screen tier came 26 % later
///    (44 against 35 ms). A tier that lands for such a file while it waits is used instead (`tierLanded`).
///
/// The first two run on a utility queue, two at a time, and none starts while the viewer decodes the image on screen
/// (`isPaused`). Each step has a place in the list of what is wanted that only moves on, so what follows a picture that
/// lands costs the same however many are wanted; `wanted` is asked again only after a `refresh`.
///
/// Kept by file and version (`Key`), up to `cacheBytes`, those wanted longest ago let go first; a file without a picture is
/// remembered too and not tried again.
///
/// Main thread only, except the jobs.
final class ThumbnailLoader {
    /// How pictures are made, blocking, off the main thread: the standard sources (`standard`), or a test's.
    struct Maker: Sendable {
        /// From `tier` (when one is given and can be drawn), else from a rendition in the file, with `sharp` one large enough
        /// for the box; never decoding the image: `.needsDecode` when only that would make one.
        var cheap: @Sendable (_ url: URL, _ tier: DecodedImage?, _ box: PictureBox, _ sharp: Bool) -> Thumbnail.Embedded
        /// From the image, decoded: run only when the pipeline is idle (`whenIdle`).
        var decode: @Sendable (_ url: URL, _ box: PictureBox) -> CGImage?
    }

    /// `decoder` and `pool`: the viewer's.
    static func standard(decoder: ImageDecoder, pool: PixelBufferPool) -> Maker {
        Maker(cheap: { url, tier, box, sharp in
            if let tier, let image = Thumbnail.make(from: tier, in: box) {
                return .picture(image, isSharp: Thumbnail.isSharp(tier, in: box))
            }
            return Thumbnail.embedded(url, in: box, sharp: sharp)
        }, decode: { url, box in Thumbnail.decode(url, in: box, decoder: decoder, pool: pool) })
    }

    /// A file as it is now: its picture belongs to these contents. The volume's identity of the file stands for its path,
    /// so a photo that is renamed keeps its picture; the path does where the volume has none.
    struct Key: Hashable {
        private let fileID: UInt64
        private let modified: TimeInterval
        private let byteSize: Int64
        private let path: String?

        init(_ file: ImageFile) {
            fileID = file.fileID
            modified = file.modified
            byteSize = file.byteSize
            path = file.fileID == 0 ? file.url.path : nil
        }

        /// The identity alone: two versions of a file are hardly ever held at once, and every photo wanted is looked up in
        /// every `ask`.
        func hash(into hasher: inout Hasher) {
            if let path { hasher.combine(path) } else { hasher.combine(fileID) }
        }
    }

    /// Photos of a browsing set: those in `ranges` of `files`, the most wanted first. (Positions, not a list of the photos: a
    /// list of 375 costs as much to make and free as everything else that is asked of them.)
    struct Wanted {
        var files: [ImageFile] = []
        var ranges: [Range<Int>] = []
    }

    /// `first` and `better` jobs running at once, and decodes handed to the pipeline at once.
    static let lanes = 2

    /// The size pictures are made for, in pixels. One made for another box stands in until there is a better one, and stays if
    /// it is large enough (`step`).
    var box = PictureBox(width: 96, height: 96) {
        didSet {
            guard box != oldValue, !isCleared else { return }
            tickets.removeAll { cancelIdle($0.ticket) }  // another decode may be needed now, or none
            refresh()
        }
    }
    /// What the view wants, asked when a thread is free after a `refresh` (main thread).
    var wanted: () -> Wanted = { Wanted() }
    /// Main thread: `file` has a picture, or a better one, or turned out to have none (`isUnreadable`).
    var onLoaded: ((ImageFile) -> Void)?
    /// The smallest tier the viewer holds of a file with that many pixels, else its largest, asked when a job starts (main
    /// thread). `position`: where the file was in the browsing set when it was asked for, if it was.
    var tier: (_ file: ImageFile, _ position: Int?, _ atLeast: Int) -> DecodedImage? = { _, _, _ in nil }
    /// Runs `work`, which decodes the file at `url`, once the viewer's pipeline is idle (`ImagePipeline.runWhenIdle`); returns
    /// its ticket. Without a pipeline (tests of the loader alone): at once, on a utility queue.
    var whenIdle: (_ url: URL, _ work: @escaping @Sendable () -> Void) -> Int = { _, work in
        DispatchQueue.global(qos: .utility).async(execute: work)
        return 0
    }
    /// Drops the work of a ticket `whenIdle` returned unless it started: true when it will not run.
    var cancelIdle: (Int) -> Bool = { _ in false }
    /// Nothing starts (a job already running finishes), and nothing is dropped. The decodes already handed to the pipeline
    /// wait there: who pauses the loader holds them too (`ImagePipeline.holdsIdleWork`), but for a closed window's.
    var isPaused = false {
        didSet { if oldValue, !isPaused { schedule() } }
    }
    /// Pictures made (and files found to have none): in all, from the viewer's tiers, and by decoding the file.
    private(set) var made = 0
    private(set) var madeFromTiers = 0
    private(set) var madeByDecoding = 0
    /// Bytes of the pictures held.
    private(set) var bytes = 0

    private enum Step { case first, better, decode }

    /// What is known of a file.
    private final class Entry {
        let key: Key
        var picture: CGImage?
        /// `picture` was made from enough pixels for its size.
        var isSharp = false
        /// From a box this long on there is nothing large enough in the file, which is not read for a sharp picture then.
        var needsDecodeFrom = Int.max
        /// The box that `next` is for.
        var box: PictureBox
        /// Nil: `picture` is the best there is, or there is none.
        var next: Step?
        /// A tier landed for a file that waits for its decode: a job draws the picture from it.
        var hasTier = false
        var bytes = Entry.emptyBytes
        /// The last `ask` that wanted it, or that it landed after.
        var asked: Int

        /// What a file without a picture counts for, so that a folder of them does not grow without end.
        static let emptyBytes = 1 << 10

        init(_ key: Key, box: PictureBox, asked: Int) {
            self.key = key
            self.box = box
            self.asked = asked
        }
    }

    /// (`position`: in the browsing set, when it was asked for.)
    private typealias Item = (file: ImageFile, position: Int, key: Key)

    /// Where a job takes the pixels from (it crosses to the queue; a `CGImage` is immutable).
    private enum Pixels: @unchecked Sendable {
        case file(sharp: Bool)
        case tier(DecodedImage, sharp: Bool)
        /// The picture of a much larger box.
        case picture(CGImage)
    }

    /// What came of a job.
    private struct Delivery: @unchecked Sendable {
        var made: Thumbnail.Embedded
        /// No file was there: that says nothing of the photo, which may have another name by now.
        var isMissing = false
        var ms = 0.0
    }

    private let maker: Maker
    let cacheBytes: Int
    private let jobs = DispatchQueue(label: "peekaboo.thumbnails", qos: .utility, attributes: .concurrent)
    private var entries: [Key: Entry] = [:]
    /// The photos wanted at the last `ask` that were not done then, in order.
    private var queue: [Item] = []
    /// How far each step is in `queue`: every photo before it has had the step, or needs none. `decode` never passes a photo
    /// that has a cheap job to come.
    private var at = (first: 0, better: 0, decode: 0)
    /// The names the photos in `queue` had then (`FileActions.listing`).
    private var listing = 0
    private var asks = 0
    /// Cheap jobs on `jobs`, with the box each draws for, and decodes handed to the pipeline: waiting for it to be idle, or
    /// running.
    private var running: [Key: PictureBox] = [:]
    private var tickets: [(key: Key, ticket: Int)] = []
    /// `wanted` is to be asked anew.
    private var isStale = false
    private var isScheduled = false
    /// Since `clear`, nothing is wanted: what lands is not kept.
    private var isCleared = true

    init(maker: Maker, cacheBytes: Int) {
        self.maker = maker
        self.cacheBytes = cacheBytes
    }

    // MARK: For the view

    /// What is wanted may have changed. `wanted` is asked in a main-queue turn of its own, once however many ask for it.
    func refresh() {
        isStale = true
        isCleared = false
        schedule()
    }

    /// The picture held of `file`, made for `box` or for another one.
    func picture(of file: ImageFile) -> CGImage? { entries[Key(file)]?.picture }

    /// `file` has no picture and will have none.
    func isUnreadable(_ file: ImageFile) -> Bool {
        entries[Key(file)].map { $0.picture == nil && $0.next == nil } ?? false
    }

    /// The viewer decoded a tier of `file`: a decode of it still waiting for the pipeline is dropped, and the picture is drawn
    /// from the tier instead.
    func tierLanded(_ file: ImageFile) {
        guard !entries.isEmpty, let entry = entries[Key(file)], step(entry) == .decode,
              usableTier(file, at: nil, sharp: true) != nil else { return }
        if let i = tickets.firstIndex(where: { $0.key == entry.key }) {
            guard cancelIdle(tickets[i].ticket) else { return }
            tickets.remove(at: i)
        }
        entry.hasTier = true
        // Its place in the queue, if it is wanted, may lie behind.
        at.first = 0
        at.decode = 0
        schedule()
    }

    /// The view closed: nothing more starts, and every picture is let go.
    func clear() {
        isCleared = true
        isStale = false
        queue = []
        at = (0, 0, 0)
        tickets.removeAll { cancelIdle($0.ticket) }
        asks += 1
        release(downTo: 0)
    }

    /// Memory is short: only the pictures wanted last are kept.
    func trim() { release(downTo: 0) }

    /// Steps that run or are still to come, `wanted` to be asked anew counted as one (tests).
    var pendingCount: Int {
        let toCome = queue.indices.filter { i in
            let key = queue[i].key
            guard running[key] == nil, !tickets.contains(where: { $0.key == key }) else { return false }
            switch step(entries[key]) {
            case .first: return i >= at.first
            case .better: return i >= at.better
            case .decode: return i >= at.decode
            case nil: return false
            }
        }
        return toCome.count + running.count + tickets.count + (isStale ? 1 : 0)
    }

    // MARK: Steps

    private func schedule() {
        guard !isScheduled, !isPaused else { return }
        isScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isScheduled = false
            self?.startJobs()
        }
    }

    private func startJobs() {
        guard !isPaused else { return }
        if isStale, running.count < Self.lanes { ask() }
        startCheap()
        handDecodes()
    }

    /// The photos wanted now that are not done, in order; the decodes of others that did not start are taken back.
    private func ask() {
        isStale = false
        asks += 1
        queue.removeAll(keepingCapacity: true)
        at = (0, 0, 0)
        listing = FileActions.listing
        let wanted = self.wanted()
        for range in wanted.ranges {
            queue.reserveCapacity(queue.count + range.count)
            for i in range {
                let file = wanted.files[i], key = Key(file), entry = entries[key]
                entry?.asked = asks
                if step(entry) != nil { queue.append((file, i, key)) }
            }
        }
        tickets.removeAll { entries[$0.key]?.asked != asks && cancelIdle($0.ticket) }
    }

    /// The step the photo of `entry` is at; nil when it is done. That a file has no picture, or none without a decode, holds for
    /// every box. A sharp picture of another box is kept while it is no smaller than nine tenths of its size in this one, and
    /// less than twice as large: so a grid whose cells grow and shrink again reads nothing twice. A larger one is drawn smaller,
    /// for the memory; for a smaller one a better one is made, never a first one, which would be worse than what is there.
    private func step(_ entry: Entry?) -> Step? {
        guard let entry else { return .first }
        guard entry.box != box, let picture = entry.picture else { return entry.next }
        let size = box.fit(picture.width, picture.height)
        let share = Double(max(picture.width, picture.height)) / Double(max(size.width, size.height))
        guard entry.isSharp else { return share > 1 ? .first : entry.next ?? .better }
        return share < 0.9 ? .better : share < 2 ? nil : .first
    }

    /// Start `first` and `better` jobs while a thread is free: one is left for `better` only once every photo has had its
    /// first step, or has it now.
    private func startCheap() {
        while running.count < Self.lanes, at.first < queue.count {
            let item = queue[at.first]
            at.first += 1
            guard running[item.key] == nil else { continue }
            let entry = entries[item.key], step = step(entry)
            if step == .decode, let entry, entry.hasTier {
                // Its tier, unless it is gone or too small: then `decode`, which waits at this photo, goes on.
                entry.hasTier = false
                if let tier = usableTier(item, sharp: true) { start(item, .tier(tier, sharp: true)) }
            } else if step == .first {
                if let entry, let picture = entry.picture, entry.isSharp {
                    start(item, .picture(picture))
                } else {
                    start(item, usableTier(item, sharp: false).map { .tier($0, sharp: false) } ?? .file(sharp: false))
                }
            }
        }
        while running.count < Self.lanes, at.better < queue.count {
            let item = queue[at.better]
            let made = running[item.key]
            guard made != box else { return }  // its first picture is on the way
            at.better += 1
            guard made == nil, let entry = entries[item.key], step(entry) == .better else { continue }
            if let tier = usableTier(item, sharp: true) {
                start(item, .tier(tier, sharp: true))
            } else if box.longSide >= entry.needsDecodeFrom {
                (entry.box, entry.next, entry.hasTier) = (box, .decode, false)  // (one that landed for a smaller box will not do)
            } else {
                start(item, .file(sharp: true))
            }
        }
    }

    /// Hand decodes to the pipeline, which runs them once it is idle, while fewer than `lanes` wait there.
    private func handDecodes() {
        while tickets.count < Self.lanes, at.decode < at.better {
            let item = queue[at.decode]
            guard running[item.key] == nil, entries[item.key]?.hasTier != true else { return }
            at.decode += 1
            guard step(entries[item.key]) == .decode, !tickets.contains(where: { $0.key == item.key }) else { continue }
            let url = item.file.url, listing = listing, box = box, decode = maker.decode
            let loader = WeakLoader(self)
            let ticket = whenIdle(url) {
                let result = Self.timed(url, of: listing) { decode($0, box).map { .picture($0, isSharp: true) } ?? .unreadable }
                DispatchQueue.main.async { loader.loader?.decoded(item, result, for: box) }
            }
            tickets.append((item.key, ticket))
        }
    }

    /// The tier the viewer holds of `file`, if a picture can be drawn from it (`Thumbnail.canMake`: not from half floats, as
    /// a half-float OpenEXR or TIFF and `[decode] hdr`'s screen tiers decode to); `sharp`: if it is large enough for the box.
    private func usableTier(_ file: ImageFile, at position: Int?, sharp: Bool) -> DecodedImage? {
        guard let tier = tier(file, position, box.longSide), Thumbnail.canMake(from: tier),
              !sharp || Thumbnail.isSharp(tier, in: box) else { return nil }
        return tier
    }

    private func usableTier(_ item: Item, sharp: Bool) -> DecodedImage? {
        usableTier(item.file, at: item.position, sharp: sharp)
    }

    private func start(_ item: Item, _ pixels: Pixels) {
        running[item.key] = box
        let url = item.file.url, listing = listing, box = box, cheap = maker.cheap
        // A tier is let go on the queue, after the draw: a screen tier the cache dropped meanwhile is freed there.
        jobs.async { [weak self] in
            let result = Self.timed(url, of: listing) { url in
                switch pixels {
                case .file(let sharp): return cheap(url, nil, box, sharp)
                case .tier(let tier, let sharp): return cheap(url, tier, box, sharp)
                case .picture(let picture):
                    return Thumbnail.redraw(picture, in: box).map { .picture($0, isSharp: true) } ?? .unreadable
                }
            }
            let fromTier = if case .tier = pixels { true } else { false }
            DispatchQueue.main.async { self?.finished(item, result, fromTier: fromTier, for: box) }
        }
    }

    /// The one place a photo's file is opened: `make` gets the name it has then, `place`, a rename that runs counted
    /// (`FileActions.reading`, #125), which is also the one it is missing under. Nil when `url`, a name of `listing`, may be
    /// another photo's by now: a job waits (a decode until the pipeline is idle) while renames and their undos are listed.
    private static func timed(_ url: URL, of listing: Int, _ make: (URL) -> Thumbnail.Embedded) -> Delivery? {
        let started = Trace.now()
        let read = FileActions.reading(url, of: listing) { place -> Thumbnail.Embedded? in
            let made = make(place)
            if case .unreadable = made { return nil }
            return made
        }
        guard let (made, place) = read else { return nil }
        var delivery = Delivery(made: made ?? .unreadable, ms: Trace.ms(since: started))
        if made == nil { delivery.isMissing = access(place.path, F_OK) != 0 }
        return delivery
    }

    // MARK: Landing

    /// `delivery` is nil when the photos were listed by new names meanwhile (`timed`): the view is asked for them.
    private func finished(_ item: Item, _ delivery: Delivery?, fromTier: Bool, for box: PictureBox) {
        running[item.key] = nil
        guard let delivery else { return askAgain() }
        if box != self.box { at = (0, 0, 0) }  // made for the box before: its next step may have passed it while it ran
        guard !isTooLate(item, for: box) else { return startJobs() }
        switch delivery.made {
        case .picture(_, let isSharp):
            if fromTier { madeFromTiers += 1 }
            store(item, delivery, for: box, next: isSharp ? nil : .better, source: fromTier ? "the viewer's tier" : "the file")
        case .needsDecode:
            guard !isCleared else { break }
            let entry = entry(item.key)
            entry.box = box
            entry.next = .decode
            entry.needsDecodeFrom = min(entry.needsDecodeFrom, box.longSide)
            // One that landed while the job ran without it is used, one it could make nothing of is not tried again.
            entry.hasTier = !fromTier && box == self.box && usableTier(item, sharp: true) != nil
            if entry.hasTier { at.first = 0 }
        case .unreadable:
            store(item, delivery, for: box, next: nil, source: "the file")
        }
        if delivery.isMissing { lookAgain(item) }
        startJobs()
    }

    private func decoded(_ item: Item, _ delivery: Delivery?, for box: PictureBox) {
        tickets.removeAll { $0.key == item.key }
        guard let delivery else { return askAgain() }
        madeByDecoding += 1
        if box != self.box { at = (0, 0, 0) }
        guard !isTooLate(item, for: box) else { return startJobs() }
        store(item, delivery, for: box, next: nil, source: "the file decoded")
        if delivery.isMissing { lookAgain(item) }
        startJobs()
    }

    private func askAgain() {
        if !isCleared { refresh() }
    }

    /// What a job made for the box before is not kept once the photo is done for this one (the box changed and changed back
    /// while it ran): the photo is in no queue any more, and nothing would replace that picture. Nor is a small one, for a box
    /// that has grown since, in place of a larger one that was to be drawn smaller.
    private func isTooLate(_ item: Item, for box: PictureBox) -> Bool {
        guard box != self.box, let entry = entries[item.key] else { return false }
        return step(entry) == nil || box.longSide < self.box.longSide && entry.picture.map { max($0.width, $0.height) > box.longSide } ?? false
    }

    /// The file was not there under the name the job had. Where the photo is wanted under another one by now (another app
    /// renamed it while the job waited or ran), it starts anew with that: the steps passed it while the job was out. The old
    /// name leaves the queue, so that of two names of one file (hard links), one of them gone, neither brings the other back
    /// for ever.
    private func lookAgain(_ item: Item) {
        guard queue.contains(where: { $0.key == item.key && $0.file.url != item.file.url }) else { return }
        queue.removeAll { $0.key == item.key && $0.file.url == item.file.url }
        at = (0, 0, 0)
    }

    /// Keep what a job made. A file that cannot be read keeps a picture made of it before (a JPEG whose EXIF thumbnail is
    /// all there is to see of it), and one that was not there is not remembered.
    private func store(_ item: Item, _ delivery: Delivery, for box: PictureBox, next: Step?, source: String) {
        guard !isCleared, !delivery.isMissing else { return }
        made += 1
        let entry = entry(item.key)
        entry.box = box
        entry.next = next
        entry.hasTier = false
        if case .picture(let image, let isSharp) = delivery.made {
            (entry.picture, entry.isSharp) = (image, isSharp)
            let size = Entry.emptyBytes + image.bytesPerRow * image.height
            bytes += size - entry.bytes
            entry.bytes = size
        }
        if bytes > cacheBytes { release(downTo: cacheBytes - cacheBytes / 8) }
        if Trace.enabled {
            Trace.log(String(format: "list thumbnail %@: %@ from %@ in %.2f ms", item.file.name,
                             entry.picture.map { "\($0.width)x\($0.height)" } ?? "none", source, delivery.ms))
        }
        onLoaded?(item.file)
    }

    private func entry(_ key: Key) -> Entry {
        if let entry = entries[key] {
            entry.asked = asks
            return entry
        }
        let entry = Entry(key, box: box, asked: asks)
        entries[key] = entry
        bytes += entry.bytes
        return entry
    }

    /// Let go of the pictures not wanted now, those wanted longest ago first, until at most `limit` bytes are held. They are
    /// freed off the main thread.
    private func release(downTo limit: Int) {
        var freed: [CGImage] = []
        for entry in entries.values.filter({ $0.asked != asks }).sorted(by: { $0.asked < $1.asked }) {
            guard bytes > limit else { break }
            entries[entry.key] = nil
            bytes -= entry.bytes
            if let picture = entry.picture { freed.append(picture) }
        }
        if !freed.isEmpty { jobs.async { [freed] in _ = freed } }
    }

    /// Reaches the loader from the pipeline's idle thread without keeping it alive; dereferenced on the main queue only.
    private final class WeakLoader: @unchecked Sendable {
        weak var loader: ThumbnailLoader?
        init(_ loader: ThumbnailLoader) { self.loader = loader }
    }
}
