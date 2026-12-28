import Foundation

/// The capture metadata (`CaptureMetadata`) of the browsing set as far as it is known (#168): what the metadata sweep read
/// and what the decoder's probes found, each file with the version it was read from (`FileStamp`). A value: the pipeline
/// replaces it as batches land and never changes it in place, so a consumer can take it to another thread (grouping
/// bursts, #106; sorting by capture time, #119) while the sweep goes on.
public struct CaptureIndex: Sendable {
    struct Entry: Sendable {
        let stamp: FileStamp
        let metadata: CaptureMetadata
    }

    var entries: [URL: Entry] = [:]
    /// What was known of the files of the set that were written since, until they are read again.
    var outdated: [URL: CaptureMetadata] = [:]
    /// The sweep has been through every file of its set (`ImagePipeline.isMetadataComplete` says it of the set given
    /// last). A file written while it was read has no entry: it is read again when the set is given next.
    var isComplete = false
    /// Files renamed since the entries were made (#125), new URL to the one their entry has.
    private var renamed: [URL: URL] = [:]
    /// Photos whose file the app turned since (#126), which changes nothing of what is known of them: the version each is now,
    /// by the URL its entry has.
    private var turned: [URL: FileStamp] = [:]

    public init() {}

    init(entries: [URL: Entry], outdated: [URL: CaptureMetadata] = [:], isComplete: Bool) {
        self.entries = entries
        self.outdated = outdated
        self.isComplete = isComplete
    }

    /// Files whose metadata is known.
    public var count: Int { entries.count }

    /// What `file`'s properties say: nil until the sweep or a decode has read them, and for a version of the file other
    /// than the one listed (written since). One hash of its URL (two while files renamed since are not in the entries).
    public func metadata(of file: ImageFile) -> CaptureMetadata? {
        let key = key(of: file)
        guard let entry = entries[key] else { return nil }
        if let listed = FileStamp(file), listed != entry.stamp, listed != turned[key] { return nil }
        return entry.metadata
    }

    /// `metadata(of:)`, and for a file written since what the version before said: a photo saved again in another app keeps
    /// its place by capture time and in its burst until it is read again, which nearly always says the same.
    public func lastMetadata(of file: ImageFile) -> CaptureMetadata? {
        let key = key(of: file)
        return entries[key]?.metadata ?? outdated[key]
    }

    private func key(of file: ImageFile) -> URL { (renamed.isEmpty ? nil : renamed[file.url]) ?? file.url }

    /// Files were renamed (`old`: new URL to old): their entries are found under the new names. O(1), unless some were
    /// renamed since the entries were made: then O(`old`).
    mutating func follow(_ old: [URL: URL]) {
        guard !renamed.isEmpty else { renamed = old; return }
        for (to, from) in old { renamed[to] = renamed[from] ?? from }
    }

    /// The app turned the file of a photo (#126): its entry is of the version it is now too. O(1).
    mutating func follow(_ photo: FileOperations.Turned) {
        let url = renamed[photo.url] ?? photo.url
        if let stamp = entries[url]?.stamp, photo.was == stamp || photo.was == turned[url] { turned[url] = photo.now }
    }

    mutating func follow(_ change: MetadataSweep.Change) {
        switch change {
        case .renamed(let old): follow(old)
        case .turned(let photo): follow(photo)
        }
    }

    /// The entries themselves are of the files as `change` left them.
    mutating func take(_ change: MetadataSweep.Change) {
        switch change {
        case .renamed(let old): move(old)
        case .turned(let photo):
            guard let entry = entries[photo.url], entry.stamp == photo.was else { return }
            entries[photo.url] = Entry(stamp: photo.now, metadata: entry.metadata)
        }
    }

    /// The entry of each file renamed moves to its new URL.
    private mutating func move(_ old: [URL: URL]) {
        // Taken out first, then put in: a name one file left may be another's now.
        let moved = old.compactMap { to, from in entries.removeValue(forKey: from).map { (to, $0) } }
        let movedOutdated = old.compactMap { to, from in outdated.removeValue(forKey: from).map { (to, $0) } }
        for (to, entry) in moved { entries[to] = entry }
        for (to, metadata) in movedOutdated { outdated[to] = metadata }
    }
}

/// A rating the metadata sweep found in a file (`CaptureMetadata.rating`), for `[rating] xmp` (#108).
public struct CapturedRating: Sendable, Equatable {
    public let url: URL
    /// 1–5; 0: none (unrated, rejected, or no rating at all).
    public let stars: Int8

    public init(url: URL, stars: Int8) {
        self.url = url
        self.stars = stars
    }

    static func stars(_ rating: Int?) -> Int8 {
        guard let rating, (1...5).contains(rating) else { return 0 }
        return Int8(rating)
    }
}

/// Reads the capture metadata of every file of a browsing set on a thread of its own (QoS utility), one file at a time
/// from its properties (`CaptureMetadata.read`: no pixels; cold from the internal SSD 0.3–2.7 ms for a JPEG, 0.8 ms for a
/// HEIC, 1.5–2.7 ms for a RAW file), so the whole set's capture times, ratings and subject areas are known without
/// decoding it (#168).
///
/// It never delays a decode, a prefetch or the tag read: it reads only while the decode scheduler has nothing queued or
/// running (`isIdle`, asked before every file) and the pipeline allows it (`setAllowed`: not while the user skims or the
/// image on screen is not yet sharp, nor while the viewer reads the tags); a file being read when that changes finishes
/// (≤ 3 ms). A file a decode probed first (`note`) is not read again, and a set given again (a rescan, another filter)
/// reads only what is new or changed since: the index keeps each file's metadata with the version it was read from, for
/// the files of the set given last only (another folder's are let go). Results reach the main thread in batches
/// (`publish`): a new `CaptureIndex` at most every `batchInterval`, when a set is given and when a pass ends, never per
/// file. The thread starts the first time the pipeline allows reading after a set was given: after the first frame, which
/// the image on screen being sharp (or failing) implies; nothing runs before.
final class MetadataSweep: @unchecked Sendable {
    typealias Reader = @Sendable (URL) -> CaptureMetadata?

    /// The file's own properties (`CaptureMetadata.read`).
    static let fileReader: Reader = { CaptureMetadata.read($0) }

    /// What the app did to files that leaves what is known of them as it is: it gave them other names (#125; new URL to old),
    /// or turned one (#126).
    enum Change: Sendable {
        case renamed([URL: URL])
        case turned(FileOperations.Turned)
    }

    /// What a batch hands the main thread: the index, and the pass over the set given last so far.
    struct Batch: Sendable {
        let index: CaptureIndex
        /// The `sweep(_:from:generation:)` of the set.
        let generation: Int
        /// Files of the set, those known when the pass began or probed by a decode before the sweep reached them, those
        /// read, and the time since the pass began (ms).
        let files: Int
        let known: Int
        let read: Int
        let ms: Double
        /// At the end of a pass: the files with a capture time, a rating, a subject area.
        let found: (times: Int, ratings: Int, areas: Int)?
        /// The files whose rating (1–5; 0: none) is new since the batch before: in the first batch of a set, every rated
        /// file of it known then; later, those read or probed since whose rating differs from what the index had.
        /// `[rating] xmp` shows and counts them (#108).
        let ratings: [CapturedRating]

        var isComplete: Bool { index.isComplete }
    }

    private struct Probed {
        let url: URL
        let stamp: FileStamp
        let metadata: CaptureMetadata
    }

    private let condition = NSCondition()
    // Under `condition`:
    private var incoming: [ImageFile]?
    private var incomingStart: ImageFile?
    private var incomingGeneration = 0
    private var probed: [Probed] = []
    /// The changes since the set given last, and those before it that the thread has not taken with it yet.
    private var changes: [Change] = []
    private var incomingChanges: [Change] = []
    /// When the last renames came: what a read or a decode that began before found may be of another photo.
    private var renamedAt: UInt64 = 0
    private var allowed = false
    private var hasWork = false
    private var waitsForIdle = false
    private var started = false
    private var stopped = false
    // The sweep thread's own:
    private var index = CaptureIndex()
    /// The files of the set given last (a probe of another file is no business of the index).
    private var members: Set<URL> = []
    private var work: [ImageFile] = []
    private var next = 0
    /// One string per camera, shared by the entries of its photos.
    private var cameras: [String: String] = [:]
    /// The ratings the next batch hands over (`Batch.ratings`).
    private var ratingChanges: [CapturedRating] = []
    private var pass = (files: 0, known: 0, read: 0, began: UInt64(0))
    private var generation = 0
    private var unpublished = false
    private var publishNow = false
    private var publishedAt: UInt64 = 0

    private let reader: Reader
    private let publish: @Sendable (Batch) -> Void
    /// Whether the decode scheduler has nothing queued or running. Set before the thread starts.
    var isIdle: @Sendable () -> Bool = { true }
    /// Batches are at least this far apart (ns), but those of a new set and of the end of a pass.
    var batchInterval: UInt64 = 500_000_000
    /// While the scheduler is busy the thread looks again after this long at the latest (s): the plan that leaves the
    /// scheduler idle wakes it sooner, this catches the end of idle work (the image list's thumbnails), which plans
    /// nothing.
    var idleRecheck: TimeInterval = 0.1
    /// Probes kept for the thread while it sleeps (beyond them a file is read again rather than kept).
    static let probedCapacity = 4096

    init(reader: @escaping Reader = MetadataSweep.fileReader, publish: @escaping @Sendable (Batch) -> Void) {
        self.reader = reader
        self.publish = publish
    }

    // MARK: Other threads

    /// Read the metadata of `files` (main thread): the files after `start` (the image on screen) first, then those before
    /// it. Replaces the set given before; the files of both keep what is known of them. Its batches carry `generation`.
    /// Returns the set given before if the thread had not taken it yet: the caller lets it go off the main thread.
    func sweep(_ files: [ImageFile], from start: ImageFile?, generation: Int) -> [ImageFile]? {
        condition.lock()
        let replaced = incoming
        incoming = files
        incomingStart = start
        incomingGeneration = generation
        incomingChanges += changes
        changes.removeAll()
        let spawn = allowed && !started && !stopped
        if spawn { started = true }
        condition.signal()
        condition.unlock()
        if spawn { startThread() }
        return replaced
    }

    /// A decode probed the file at `url` (as `stamp` says it is) and found `metadata`: the sweep does not read it again.
    /// Any thread (the decode workers); takes the lock to append, never wakes the thread: it takes the probes with its
    /// next read or set, so probes alone never make a batch (once a pass is over, they wait for the next set). `began`: when
    /// the decode did (`Trace.now()`).
    func note(_ url: URL, stamp: FileStamp, metadata: CaptureMetadata, began: UInt64) {
        condition.lock()
        if probed.count < Self.probedCapacity, began >= renamedAt {
            probed.append(Probed(url: url, stamp: stamp, metadata: metadata))
        }
        condition.unlock()
    }

    /// The app changed files: the next set given keeps what is known of them. Main thread; never wakes the thread.
    func follow(_ change: Change) {
        condition.lock()
        changes.append(change)
        if case .renamed = change { renamedAt = Trace.now() }
        condition.unlock()
    }

    /// Whether the sweep may read now (main thread, every plan): the thread wakes when it may start, and when it waits
    /// for the scheduler and the scheduler is idle (a plan follows every decode: ~100 a second while the preview sweep
    /// runs, each of which would otherwise wake it to look and sleep again). One lock, and the scheduler's while the
    /// thread waits for it (the scheduler never takes this lock).
    func setAllowed(_ value: Bool) {
        condition.lock()
        let wake = value && hasWork && (!allowed || (waitsForIdle && isIdle()))
        allowed = value
        let spawn = value && !started && !stopped && incoming != nil
        if spawn { started = true }
        if wake { condition.signal() }
        condition.unlock()
        if spawn { startThread() }
    }

    /// The thread was started (tests).
    var hasStarted: Bool { condition.lock(); defer { condition.unlock() }; return started }

    private func startThread() {
        let thread = Thread { [self] in run() }
        thread.name = "peekaboo.metadata"
        thread.qualityOfService = .utility
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// The pipeline allows reading now (tests).
    var isAllowed: Bool { condition.lock(); defer { condition.unlock() }; return allowed }

    /// Stop the thread (after the file it reads).
    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }

    // MARK: The sweep thread

    private func run() {
        while true {
            condition.lock()
            var set: [ImageFile]?
            var start: ImageFile?
            var setGeneration = 0
            var fed: [Probed] = []
            var changed: [Change] = []
            var reads = false
            // The probes are taken with a new set or before a read: never on their own, so they never make a batch.
            while !stopped {
                if incoming != nil {
                    set = incoming
                    start = incomingStart
                    setGeneration = incomingGeneration
                    incoming = nil
                    incomingStart = nil
                    swap(&fed, &probed)
                    swap(&changed, &incomingChanges)
                    break
                }
                if allowed && hasWork {
                    swap(&fed, &probed)
                    reads = true
                    break
                }
                condition.wait()
            }
            guard !stopped else { condition.unlock(); return }
            condition.unlock()
            if let set {
                // The probes first: the set tells which of them, and of the entries, are of the files it lists.
                for probe in fed where index.entries[probe.url]?.stamp != probe.stamp {
                    index.entries[probe.url] = CaptureIndex.Entry(stamp: probe.stamp, metadata: interned(probe.metadata))
                }
                for change in changed { index.take(change) }
                begin(set, from: start, generation: setGeneration)
            } else if !fed.isEmpty {
                take(fed)
            }
            if reads {
                if isIdle() { readNext() } else { waitForIdle() }
            }
            publishIfDue()
        }
    }

    /// The scheduler is busy: sleep until the plan that leaves it idle wakes the thread (`setAllowed`), or `idleRecheck`
    /// passes.
    private func waitForIdle() {
        condition.lock()
        if !stopped, incoming == nil, allowed {
            waitsForIdle = true
            _ = condition.wait(until: Date(timeIntervalSinceNow: idleRecheck))
            waitsForIdle = false
        }
        condition.unlock()
    }

    /// Probes of the decodes since the set was given: kept for its files, unless the index knows that version of the file
    /// already (a probe that lands after another set was given, of a file of the set before, is dropped). A file of the pass
    /// the probe is kept for is skipped when the pass reaches it.
    private func take(_ fed: [Probed]) {
        for probe in fed where members.contains(probe.url) && index.entries[probe.url]?.stamp != probe.stamp {
            noteRating(probe.url, probe.metadata, replacing: index.entries[probe.url])
            index.entries[probe.url] = CaptureIndex.Entry(stamp: probe.stamp, metadata: interned(probe.metadata))
            index.outdated[probe.url] = nil
            unpublished = true
        }
    }

    /// A new set: the index keeps the files of it it knows as listed (the others' entries go: another folder's, files
    /// that left it; those of changed ones are `outdated`), and the rest is read, from the file after `start` on, then the
    /// files before it.
    private func begin(_ set: [ImageFile], from start: ImageFile?, generation: Int) {
        let began = Trace.now()
        var kept = [URL: CaptureIndex.Entry](minimumCapacity: set.count)
        var outdated: [URL: CaptureMetadata] = [:]
        var todo: [ImageFile] = []
        var split = 0
        members = Set(minimumCapacity: set.count)
        for file in set {
            members.insert(file.url)
            if let start, file.name == start.name, file.url == start.url { split = todo.count }
            let entry = index.entries[file.url]
            if let entry, FileStamp(file).map({ $0 == entry.stamp }) ?? true {
                kept[file.url] = entry
            } else {
                todo.append(file)
                if let known = entry?.metadata ?? index.outdated[file.url] { outdated[file.url] = known }
            }
        }
        if split > 0 { todo = Array(todo[split...] + todo[..<split]) }
        ratingChanges = []
        for (url, entry) in kept {
            let stars = CapturedRating.stars(entry.metadata.rating)
            if stars > 0 { ratingChanges.append(CapturedRating(url: url, stars: stars)) }
        }
        // The index replaced is freed here, or with the main thread's copy (off the main thread too).
        index = CaptureIndex(entries: kept, outdated: outdated, isComplete: todo.isEmpty)
        work = todo
        next = 0
        pass = (set.count, set.count - todo.count, 0, began)
        self.generation = generation
        condition.lock()
        hasWork = !todo.isEmpty
        condition.unlock()
        unpublished = true
        publishNow = true
    }

    /// Read the next file of the pass (unless a decode probed it meanwhile), `stat`ed before and after: a file written
    /// during its read gets no entry, nor one that is not there (a rename may be past it, #125: "no metadata" would follow it
    /// to its new name).
    private func readNext() {
        let file = work[next]
        next += 1
        if let entry = index.entries[file.url], FileStamp(file).map({ $0 == entry.stamp }) ?? true {
            pass.known += 1
        } else {
            let began = Trace.now()
            let before = FileStamp.read(file.url)
            let metadata = reader(file.url)
            let after = FileStamp.read(file.url)
            pass.read += 1
            if metadata != nil || before != nil, !wasRenamed(since: began),
               let stamp = Self.stamp(before: before, after: after, listed: FileStamp(file)) {
                noteRating(file.url, metadata ?? CaptureMetadata(), replacing: index.entries[file.url])
                index.entries[file.url] = CaptureIndex.Entry(stamp: stamp, metadata: interned(metadata ?? CaptureMetadata()))
                index.outdated[file.url] = nil
                unpublished = true
            }
        }
        guard next == work.count else { return }
        work = []
        next = 0
        index.isComplete = true
        condition.lock()
        hasWork = false
        condition.unlock()
        unpublished = true
        publishNow = true
    }

    /// The app renamed files since `began` (#125): a set with their new names comes, and is read.
    private func wasRenamed(since began: UInt64) -> Bool { condition.lock(); defer { condition.unlock() }; return renamedAt > began }

    /// The version a read saw: the file's as `stat` saw it before and after (nil when it changed between: being
    /// written), or the listed one when it could not be `stat`ed at all.
    static func stamp(before: FileStamp?, after: FileStamp?, listed: FileStamp?) -> FileStamp? {
        if let before { return before == after ? before : nil }
        return after == nil ? listed : nil
    }

    /// The next batch hands over the rating of `metadata` when it is not the one of the entry it replaces.
    private func noteRating(_ url: URL, _ metadata: CaptureMetadata, replacing entry: CaptureIndex.Entry?) {
        let stars = CapturedRating.stars(metadata.rating)
        if stars != CapturedRating.stars(entry?.metadata.rating) { ratingChanges.append(CapturedRating(url: url, stars: stars)) }
    }

    /// `metadata` with the camera string shared by every photo of that camera.
    private func interned(_ metadata: CaptureMetadata) -> CaptureMetadata {
        guard let camera = metadata.camera else { return metadata }
        if let known = cameras[camera] {
            var shared = metadata
            shared.camera = known
            return shared
        }
        if cameras.count < 256 { cameras[camera] = camera }
        return metadata
    }

    private func publishIfDue() {
        guard unpublished else { return }
        let now = Trace.now()
        guard publishNow || now &- publishedAt >= batchInterval else { return }
        var found: (times: Int, ratings: Int, areas: Int)?
        if index.isComplete, publishNow, Trace.enabled {
            var counts = (times: 0, ratings: 0, areas: 0)
            for entry in index.entries.values {
                if entry.metadata.time != nil { counts.times += 1 }
                if entry.metadata.rating != nil { counts.ratings += 1 }
                if entry.metadata.subjectArea != nil { counts.areas += 1 }
            }
            found = counts
        }
        unpublished = false
        publishNow = false
        publishedAt = now
        let ratings = ratingChanges
        ratingChanges = []
        publish(Batch(index: index, generation: generation, files: pass.files, known: pass.known, read: pass.read,
                      ms: Double(now &- pass.began) / 1e6, found: found, ratings: ratings))
    }
}
