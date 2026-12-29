import Darwin
import Foundation

/// Identity of one decode: a tier of a file.
struct JobKey: Hashable, Sendable {
    let url: URL
    let tier: Tier
    /// The dynamic range the photo on screen was switched to (`ImagePipeline.switchRange`, #130), for its decodes alone; nil:
    /// as `[decode] hdr` says.
    var hdr: Bool?

    /// Without `hdr`, which is nil in nearly every key.
    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(tier)
    }
}

struct DecodeJob: Sendable {
    let key: JobKey
    let file: ImageFile
    var prio: Double
    var kind: JobKind
    /// Resource the job is charged to. Planned from the metadata the pipeline holds (before a file's first decode only
    /// its extension), then settled by the worker once it has probed the file.
    var lane: DecodeLane
    let targetLongSide: Int
    /// Estimated cost (ms), for the feasibility test.
    let estimateMs: Double
    var sequence: UInt64 = 0
    /// Serve the preview from QuickLook's thumbnail cache (sweep only).
    var quickLook = false
    /// Metadata the pipeline already holds for the file; nil before its first decode (the worker probes it).
    var info: ImageInfo?
    /// A camera RAW's full tier from its RAW data, not from a full-size JPEG in the file (`ImageDecoder.decode`).
    var fromRAW = false
    /// The file decoded instead of `key.url`'s: the RAW of the RAW+JPEG pair the entry stands for, whose full tier the
    /// pair's `view.raw` switch asks for (#107). The entry's file is still the one `stat`ed: its listing is the pair's.
    var source: URL?
}

struct DecodeOutcome: Sendable {
    let job: DecodeJob
    let result: Result<DecodedImage, Error>
    /// Metadata of the file: the job's, or probed by the worker before the decode (nil only when that probe failed).
    let info: ImageInfo?
    /// The file as `stat` saw it before and after the decode, when both agreed: what was decoded. Nil when the file
    /// could not be stat'ed, or changed while it was decoded (see `changedDuringDecode`). For a `partial`: before.
    let stamp: FileStamp?
    /// Size or modification time changed while the file was decoded (it is being written), or another file got its name (a
    /// rename): the pixels match no version.
    let changedDuringDecode: Bool
    /// When `stamp` was read (`Trace.now()`), to tell whether it is newer than the listing.
    let stampedAt: UInt64
    /// When the job began (`Trace.now()`), before anything of the file was read: it saw the decoder settings of that moment.
    let started: UInt64
    let wallMs: Double
    /// Decodes running when this one started, itself included.
    let concurrency: Int
    /// An early, approximate rendition delivered while the job still runs (`DecodedImage.isApproximate`); the job's
    /// own outcome follows.
    var partial = false
    /// The worker probed the file for this job (`info` is the probe's): its capture metadata goes to the metadata sweep.
    var probed = false
    /// The decode failed and there was no file to read: neither the entry's, nor (`DecodeJob.source`) the pair's RAW.
    var foundNoFile = false
}

/// Lane limits (docs/DESIGN.md §3 "Lanes").
struct LaneLimits: Sendable, Equatable {
    /// Decode lanes (dedicated threads, QoS user-initiated; visible jobs run at user-interactive).
    var decodeLanes = 6
    /// Lanes prefetch may never occupy (kept for the visible image).
    var reservedLanes = 1
    /// Concurrent jobs per decode resource.
    var hardware = 2
    var general = 4
    /// Background sweep lanes (QoS utility: efficiency cores).
    var sweepLanes = 4

    func cap(_ lane: DecodeLane) -> Int {
        switch lane {
        case .hardware: return hardware
        case .general: return general
        case .cpu: return decodeLanes
        }
    }
}

/// Earliest-deadline-first job queue served by a fixed set of worker threads.
///
/// The main thread replaces the queued set on every replan (`submit`), which cancels queued work instantly;
/// running decodes cannot be aborted and finish normally. Workers pick the best runnable job under the lock:
/// - visible jobs may use every decode lane, including the reserved one (and one slot above the CPU/general caps);
/// - prefetch waits while any visible decode is queued or running (foreground gate; QuickLook probes excluded),
///   never holds the reserved lane and respects the per-resource caps (hardware engines ≤ 2, general ImageIO ≤ 4,
///   CPU fills the rest);
/// - sweep jobs run on their own utility lanes only while no decode-lane work is queued or gated, and start only while no
///   idle job other than a deferred one runs or is next (`idleGoesFirst`);
/// - idle work from outside the pipeline (`submitIdle`) runs on a thread of its own only while no decode-lane work is
///   queued or running, the plan after the last decode queued none, the user does not skim and it is not held
///   (`holdIdle`), one job at a time, deferred jobs last;
/// - the metadata sweep (`MetadataSweep`, a thread of its own outside the scheduler) reads a file only while nothing
///   at all is queued or running but deferred idle jobs that wait (`isIdle`).
final class DecodeScheduler: @unchecked Sendable {
    private struct Active {
        var job: DecodeJob
        var running: Bool
    }

    private let condition = NSCondition()
    private var queued: [JobKey: DecodeJob] = [:]
    private var active: [JobKey: Active] = [:]
    private var visibleKeys: Set<JobKey> = []
    /// Tiers whose early renditions are still wanted (the image on screen, not yet decoded at that tier).
    private var partialKeys: Set<JobKey> = []
    /// Jobs per resource on the decode lanes, and on the sweep lanes (counted apart so a starved utility thread
    /// never holds capacity the visible image's neighbours need).
    private var runningByLane: [DecodeLane: Int] = [:]
    private var sweepByLane: [DecodeLane: Int] = [:]
    private var runningPrefetch = 0
    private var runningSweep = 0
    private var runningTotal = 0
    private var sequence: UInt64 = 0
    private var stopped = false
    /// Idle work waiting to start, oldest first (`submitIdle`).
    private var idle: [IdleJob] = []
    private var idleSequence = 0
    /// The last plan (`submit`) queued no decode-lane work and came after the pipeline had seen (`acknowledge`) the
    /// outcome of every decode-lane job that finished, and none finished since. A finished decode clears it until the
    /// pipeline has seen its outcome and planned again (the image on screen sharp, it plans the neighbours), so idle work
    /// never starts in the moment between a decode and the plan that follows it, not even after a plan made before the
    /// pipeline saw that outcome (two decodes end together: the plan the first outcome queued is submitted after the
    /// second decode ended and before its outcome is handled). Nor is a plan made in a skim idle: the next key repeat is
    /// some 30 ms away.
    private var planIsIdle = false
    /// The last plan left the sweep out, and the one that has it comes within `sweepAfterNavMs` by itself (`Plan.sweepFollows`).
    private var sweepFollows = false
    /// No idle work starts, whatever the lanes (`holdIdle`: the viewer decodes the image on screen).
    private var idleHeld = false
    /// The idle-work thread was started (with the first job: a pipeline whose idle work is never used has none).
    private var idleThreadStarted = false
    /// The idle-work thread waits on the condition (it is not running a job, nor between two): only then can a
    /// broadcast on its behalf start anything.
    private var idleThreadWaits = false
    /// The idle job that runs.
    private var idleRunning: IdleJob?
    private let limits: LaneLimits
    private let decoder: ImageDecoder
    private let pool: PixelBufferPool
    private let quickLook: QuickLookSource
    private let deliver: @Sendable (DecodeOutcome) -> Void

    /// Where QuickLook previews come from (`systemQuickLook`; a seam for tests).
    typealias QuickLookSource = @Sendable (_ url: URL, _ longSide: Int, _ info: ImageInfo?, _ pool: PixelBufferPool,
                                           _ timeout: TimeInterval) -> DecodedImage?

    static let systemQuickLook: QuickLookSource = { url, longSide, info, pool, timeout in
        QuickLookPreview.preview(url, longSide: longSide, info: info, pool: pool, timeout: timeout)
    }

    init(decoder: ImageDecoder, pool: PixelBufferPool, limits: LaneLimits,
         quickLook: @escaping QuickLookSource = DecodeScheduler.systemQuickLook,
         deliver: @escaping @Sendable (DecodeOutcome) -> Void) {
        self.decoder = decoder
        self.pool = pool
        self.quickLook = quickLook
        self.limits = limits
        self.deliver = deliver
        for n in 0..<max(1, limits.decodeLanes) {
            spawn(name: "peekaboo.decode.\(n)", qos: .userInitiated, sweep: false)
        }
        for n in 0..<max(0, limits.sweepLanes) {
            spawn(name: "peekaboo.sweep.\(n)", qos: .utility, sweep: true)
        }
    }

    /// Stop the workers (they exit after their current job).
    func stop() {
        condition.lock()
        stopped = true
        queued.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Main-thread side

    struct Snapshot {
        var busy: Set<JobKey>
        var runningWorkMs: Double
        var decodeBacklog: Bool
    }

    /// Keys running or awaiting delivery, the estimated work on the decode lanes and whether any is queued.
    func snapshot() -> Snapshot {
        condition.lock(); defer { condition.unlock() }
        var work = 0.0
        for entry in active.values where entry.running && entry.job.kind != .sweep { work += entry.job.estimateMs }
        let backlog = queued.values.contains { $0.kind != .sweep }
        return Snapshot(busy: Set(active.keys), runningWorkMs: work, decodeBacklog: backlog)
    }

    /// Replace the queued set with `jobs` (keys already running or awaiting delivery are skipped).
    /// `visible` names the visible image's tiers: while one of them runs, prefetch is gated. `partial` names the tiers
    /// whose decodes should hand over an early rendition (queued or already running). `skimming`: no idle work starts before
    /// the next plan, however little there is to decode (over photos decoded already the plans of a skim are empty).
    /// `sweepFollows`: the sweep's jobs are left out of this plan alone (`Plan.sweepFollows`).
    func submit(_ jobs: [DecodeJob], visible: Set<JobKey>, partial: Set<JobKey> = [], skimming: Bool = false,
                sweepFollows: Bool = false) {
        condition.lock()
        var next: [JobKey: DecodeJob] = [:]
        next.reserveCapacity(jobs.count)
        for var job in jobs where active[job.key] == nil && next[job.key] == nil {
            if let old = queued[job.key] {
                job.sequence = old.sequence
            } else {
                sequence &+= 1
                job.sequence = sequence
            }
            next[job.key] = job
        }
        queued = next
        visibleKeys = visible
        partialKeys = partial
        self.sweepFollows = sweepFollows
        // A decode that ended without its outcome seen yet was not planned on: idle work waits for the plan after it.
        planIsIdle = !skimming && !next.values.contains { $0.kind != .sweep }
            && !active.values.contains { !$0.running && $0.job.kind != .sweep }
        condition.broadcast()
        condition.unlock()
    }

    /// Whether `key`'s decode should still produce an early rendition (asked from the decoding thread).
    private func wantsPartial(_ key: JobKey) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return !stopped && partialKeys.contains(key)
    }

    /// The main thread consumed the outcome of `key`.
    func acknowledge(_ key: JobKey) {
        condition.lock()
        active[key] = nil
        condition.unlock()
    }

    /// The files QuickLook makes a preview of now, as they were listed.
    var quickLookFiles: [ImageFile] {
        condition.lock(); defer { condition.unlock() }
        return active.values.filter(\.job.quickLook).map(\.job.file)
    }

    var queuedCount: Int { condition.lock(); defer { condition.unlock() }; return queued.count }

    /// Nothing is queued or running (decodes, the preview sweep, idle work other than deferred jobs that wait) and the plan
    /// after the last decode is made: the metadata sweep may read a file on its thread now (#168). Asked from that thread
    /// before each file.
    var isIdle: Bool {
        condition.lock(); defer { condition.unlock() }
        return !stopped && planIsIdle && runningTotal == 0 && queued.isEmpty && idleWaiting == 0 && idleRunning == nil
    }

    /// The viewer decodes what is shown, or soon is, or the user skims: idle work does not start, and a batch of exports waits
    /// between two photos (`ImagePipeline.givingWay`). Any thread.
    var isDecoding: Bool {
        condition.lock(); defer { condition.unlock() }
        return !stopped && !lanesAreIdle
    }

    /// No decode-lane work is queued or running, and the plan after the last decode is made and queued none (`planIsIdle`).
    private var lanesAreIdle: Bool {
        planIsIdle && runningTotal == runningSweep && !queued.values.contains { $0.kind != .sweep }
    }

    var debugState: String {
        condition.lock(); defer { condition.unlock() }
        let q = queued.values.map { "\($0.key.url.lastPathComponent):\($0.key.tier.rawValue):\($0.kind):\($0.lane)" }
        return "queued=\(q) active=\(active.count) running=\(runningTotal) lanes=\(runningByLane) sweepLanes=\(sweepByLane) prefetch=\(runningPrefetch) sweep=\(runningSweep) idle=\(idle.count)"
    }

    // MARK: Idle work

    private struct IdleJob {
        let id: Int
        let lane: DecodeLane
        /// Starts only once no other idle job may start, and does not keep the metadata sweep waiting while it waits.
        let deferred: Bool
        /// The file it makes a small picture of, for which a preview does as well.
        let file: URL?
        let work: @Sendable () -> Void
    }

    /// Idle jobs that wait and are not deferred.
    private var idleWaiting: Int { idle.lazy.filter { !$0.deferred }.count }

    /// The sweep has a preview of `job`'s file queued or in the making, which makes the job useless (whoever handed it over
    /// drops it): the job waits, so that the file is not read and decoded for both. For the moment that a step leaves the
    /// sweep out of the plan (`sweepFollows`), every file may be one of its.
    private func sweepMakes(_ job: IdleJob) -> Bool {
        guard let file = job.file else { return false }
        if sweepFollows { return true }
        let key = JobKey(url: file, tier: .preview)
        return (queued[key] ?? active[key]?.job)?.kind == .sweep
    }

    /// An idle job that is neither deferred nor the sweep's to make runs, or is the next to start (now, or once the jobs that
    /// run are done): the sweep starts no job. The kernel holds back the reads of a utility thread, each one, as long as
    /// another reads, and beside the sweep QuickLook's processes always do: of 19 rows of 71 MB TIFFs the first had its
    /// thumbnail after up to 10 s. The idle thread keeps that priority, so that its reads do give way to the viewer's. Not
    /// in a skim, nor while idle work is held: it waits for the viewer then.
    private var idleGoesFirst: Bool {
        if let job = idleRunning, !job.deferred { return true }
        return planIsIdle && !idleHeld && idle.contains { !$0.deferred && !sweepMakes($0) }
    }

    /// Run `work` on the idle-work thread (QoS utility) once no decode-lane work is queued or running and the plan after
    /// the last decode queued none (`planIsIdle`): after the visible image, its neighbours and any full resolution, as the
    /// image list's thumbnails that decode their file. One job at a time, oldest first; a `deferred` job (the face
    /// searches, #105) only when no other may start, and one for a small picture of `file` not while the sweep is about to
    /// make its preview (`sweepMakes`). It counts with the sweep on `lane`, so it and a sweep job never take the hardware
    /// engines together. A job already running when decode-lane work arrives finishes. Returns the job's id for
    /// `cancelIdle`.
    ///
    /// Wakes the threads only when that starts the job (`wakeIdleThreadLocked`).
    func submitIdle(lane: DecodeLane, deferred: Bool = false, for file: URL? = nil,
                    _ work: @escaping @Sendable () -> Void) -> Int {
        condition.lock()
        idleSequence += 1
        let id = idleSequence
        idle.append(IdleJob(id: id, lane: lane, deferred: deferred, file: file, work: work))
        let startThread = !idleThreadStarted && !stopped
        idleThreadStarted = true
        wakeIdleThreadLocked()
        condition.unlock()
        if startThread {
            let thread = Thread { [self] in self.idleLoop() }
            thread.name = "peekaboo.idle"
            thread.qualityOfService = .utility
            thread.stackSize = 1 << 20
            thread.start()
        }
        return id
    }

    /// Drop idle job `id` unless it has started: true when it will not run.
    func cancelIdle(_ id: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard let i = idle.firstIndex(where: { $0.id == id }) else { return false }
        let wentFirst = idleGoesFirst
        idle.remove(at: i)
        if wentFirst, !idleGoesFirst, !queued.isEmpty { condition.broadcast() }  // the sweep waited for it
        return true
    }

    /// Hold idle work (`held`: none starts, one running finishes) or let it go. The jobs stay queued, in their order: a
    /// hold and its end take the lock once each, whatever the number of jobs. The sweep, which may go on when idle work
    /// is held, is not woken: the decode it is held for ends in a plan, which wakes all.
    func holdIdle(_ held: Bool) {
        condition.lock()
        defer { condition.unlock() }
        guard idleHeld != held else { return }
        idleHeld = held
        if !held { wakeIdleThreadLocked() }
    }

    /// Wake the idle-work thread if it waits and may start a job now. The condition is the decode and sweep workers'
    /// too: a broadcast wakes all ten for one thread, which a job running already (it picks the next one itself) or a
    /// busy pipeline makes useless. Every later change that lets idle work start (a plan, a decode or idle job that
    /// ends, `holdIdle(false)`) broadcasts anyway.
    private func wakeIdleThreadLocked() {
        if idleThreadWaits, pickIdleLocked() != nil { condition.broadcast() }
    }

    private func idleLoop() {
        while true {
            condition.lock()
            var picked: Int?
            while !stopped {
                picked = pickIdleLocked()
                if picked != nil { break }
                idleThreadWaits = true
                condition.wait()
                idleThreadWaits = false
            }
            guard !stopped, let index = picked else { condition.unlock(); return }
            let job = idle.remove(at: index)
            sweepByLane[job.lane, default: 0] += 1
            idleRunning = job
            condition.unlock()
            autoreleasepool { job.work() }
            condition.lock()
            sweepByLane[job.lane, default: 0] -= 1
            idleRunning = nil
            condition.broadcast()  // the sweep may go on
            condition.unlock()
        }
    }

    /// The oldest idle job that may start now, deferred jobs last: none while held, while decode-lane work is queued or
    /// running or a decode's outcome awaits its plan, none on the hardware engines while a sweep job is on them, and none
    /// for a picture of a file whose preview the sweep makes.
    private func pickIdleLocked() -> Int? {
        guard !idleHeld, !idle.isEmpty, lanesAreIdle else { return nil }
        let enginesBusy = sweepByLane[.hardware, default: 0] > 0
        func mayStart(_ job: IdleJob) -> Bool { (job.lane != .hardware || !enginesBusy) && !sweepMakes(job) }
        return idle.firstIndex { !$0.deferred && mayStart($0) } ?? idle.firstIndex(where: mayStart)
    }

    // MARK: Workers

    private func spawn(name: String, qos: QualityOfService, sweep: Bool) {
        let thread = Thread { [self] in self.workerLoop(sweep: sweep) }
        thread.name = name
        thread.qualityOfService = qos
        thread.stackSize = 1 << 20
        thread.start()
    }

    private func workerLoop(sweep: Bool) {
        while true {
            condition.lock()
            var picked: DecodeJob?
            while !stopped {
                picked = sweep ? pickSweepLocked() : pickDecodeLocked()
                if picked != nil { break }
                condition.wait()
            }
            guard !stopped, var job = picked else { condition.unlock(); return }
            queued[job.key] = nil
            active[job.key] = Active(job: job, running: true)
            chargeLocked(job, 1)
            runningTotal += 1
            if job.kind == .prefetch { runningPrefetch += 1 }
            if job.kind == .sweep { runningSweep += 1 }
            let concurrency = runningTotal
            condition.unlock()

            let outcome = run(&job, concurrency: concurrency)

            condition.lock()
            active[job.key]?.running = false
            chargeLocked(job, -1)
            runningTotal -= 1
            if job.kind == .prefetch { runningPrefetch -= 1 }
            if job.kind == .sweep { runningSweep -= 1 } else { planIsIdle = false }  // until the plan that follows it
            condition.broadcast()
            condition.unlock()
            deliver(outcome)
        }
    }

    /// Count `job` in (`delta` 1) or out of (−1) its lane: the sweep lanes are counted apart.
    private func chargeLocked(_ job: DecodeJob, _ delta: Int) {
        if job.kind == .sweep {
            sweepByLane[job.lane, default: 0] += delta
        } else {
            runningByLane[job.lane, default: 0] += delta
        }
    }

    /// Move a running job to the lane its decode path uses (it may briefly exceed that lane's cap; later picks
    /// respect the corrected counts).
    private func recharge(_ job: inout DecodeJob, to lane: DecodeLane) {
        condition.lock()
        chargeLocked(job, -1)
        job.lane = lane
        chargeLocked(job, 1)
        active[job.key]?.job.lane = lane
        condition.broadcast()  // the lane it left has room now
        condition.unlock()
    }

    private func run(_ job: inout DecodeJob, concurrency: Int) -> DecodeOutcome {
        if job.kind == .visible { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) }
        defer { if job.kind == .visible { pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0) } }
        let url = job.source ?? job.key.url
        let began = Trace.now()
        // `stat` before and after (~2 µs each): a file written meanwhile, or since it was listed, is caught here. (The
        // entry's file: a pair's RAW decoded in its place is not what its listing stamps.)
        let before = FileStamp.read(job.key.url)
        // First decode of the file: read its metadata before decoding (0.03–0.09 ms; the decode reuses the parse), so
        // the outcome carries it to the planner, and charge the job to the lane its decode path really takes. The
        // planner only knew the extension: a progressive JPEG decodes with libjpeg-turbo on a CPU lane, not on the
        // two hardware engines it would otherwise hold for 300 ms.
        var probed = false
        if job.info == nil, let info = try? decoder.probe(url) {
            job.info = info
            probed = true
            if !job.quickLook {
                let lane = decoder.lane(for: url, info: info, tier: job.key.tier)
                if lane != job.lane { recharge(&job, to: lane) }
            }
        }
        let start = Trace.now()
        let tier = job.key.tier
        let interval = Trace.signposter.beginInterval("decode", id: Trace.signposter.makeSignpostID(),
                                                      "\(url.lastPathComponent) tier \(tier.rawValue)")
        let result: Result<DecodedImage, Error>
        if job.quickLook {
            // Full size for layout comes from the metadata; QuickLook applies the EXIF orientation itself.
            let preview = autoreleasepool {
                quickLook(url, job.targetLongSide, job.info, pool, job.kind == .visible ? 0.5 : 2)
            }
            result = preview.map { .success($0) } ?? .failure(QuickLookPreview.Miss())
        } else {
            // Screen and full tiers may hand over an early rendition (progressive JPEG) while the image is on screen.
            let key = job.key, snapshot = job, fromPair = job.source != nil
            // Its stamp is the file as `stat` saw it before the decode (the job's may be a placeholder without one).
            let partial = tier == .preview ? nil : PartialSink(
                wanted: { [weak self] in self?.wantsPartial(key) ?? false },
                deliver: { [weak self] image in
                    self?.deliver(DecodeOutcome(job: snapshot, result: .success(image), info: snapshot.info, stamp: before,
                                                changedDuringDecode: false, stampedAt: Trace.now(), started: began,
                                                wallMs: 0, concurrency: 0, partial: true))
                })
            result = Result {
                try autoreleasepool {
                    if let hdr = key.hdr {
                        return try decoder.decode(url, tier: tier, targetLongSide: job.targetLongSide, pool: pool, hdr: hdr)
                    }
                    return try decoder.decode(url, tier: tier, targetLongSide: job.targetLongSide, pool: pool,
                                              partial: partial, fromRAW: job.fromRAW)
                }
            }.map { image in
                // A pair's RAW (#107) is the RAW's pixels to the pair's switch, whatever rendition it gave.
                guard fromPair, image.rawSource == nil else { return image }
                return DecodedImage(pixels: image.pixels, tier: image.tier, fullWidth: image.fullWidth,
                                    fullHeight: image.fullHeight, orientation: image.orientation, isHDR: image.isHDR,
                                    decodeNanos: image.decodeNanos, isApproximate: image.isApproximate, rawSource: .raw)
            }
        }
        Trace.signposter.endInterval("decode", interval)
        let wallMs = Trace.ms(since: start)
        let stampedAt = Trace.now()
        let after = FileStamp.read(job.key.url)
        var foundNoFile = false
        if case .failure = result { foundNoFile = after == nil || job.source != nil && FileStamp.read(url) == nil }
        return DecodeOutcome(job: job, result: result, info: job.info, stamp: before == after ? after : nil,
                             changedDuringDecode: before != after, stampedAt: stampedAt, started: began, wallMs: wallMs,
                             concurrency: concurrency, probed: probed, foundNoFile: foundNoFile)
    }

    /// The visible image's own decodes are queued or running. A QuickLook probe does not count: it waits on
    /// QuickLook's processes (up to 0.5 s) without using a decode resource, and holding prefetch back for it would
    /// delay the neighbours long after the visible image is sharp.
    private var foregroundBusyLocked: Bool {
        if queued.values.contains(where: { $0.kind == .visible && !$0.quickLook }) { return true }
        for key in visibleKeys {
            if let entry = active[key], entry.running, !entry.job.quickLook { return true }
        }
        return false
    }

    private func better(_ a: DecodeJob, than b: DecodeJob?) -> Bool {
        guard let b else { return true }
        return a.prio < b.prio || (a.prio == b.prio && a.sequence < b.sequence)
    }

    private func pickDecodeLocked() -> DecodeJob? {
        var best: DecodeJob?
        var gated: Bool?
        let prefetchRoom = runningPrefetch < max(0, limits.decodeLanes - limits.reservedLanes)
        for job in queued.values where job.kind != .sweep {
            let inLane = runningByLane[job.lane, default: 0]
            if job.kind == .visible {
                // The hardware engines are a hard limit (they serialise anyway); CPU-bound ImageIO and libjpeg-turbo
                // work may exceed its cap by one so the visible image never queues behind prefetch.
                guard inLane < limits.cap(job.lane) + (job.lane == .hardware ? 0 : 1) else { continue }
            } else {
                guard prefetchRoom, inLane < limits.cap(job.lane) else { continue }
                if gated == nil { gated = foregroundBusyLocked }
                if gated == true { continue }
            }
            if better(job, than: best) { best = job }
        }
        return best
    }

    private func pickSweepLocked() -> DecodeJob? {
        guard runningSweep < limits.sweepLanes, !idleGoesFirst else { return nil }
        var best: DecodeJob?
        for job in queued.values {
            if job.kind != .sweep { return nil }  // decode-lane work first
            // At most one sweep job (or idle job) on the hardware engines: they belong to the visible image and its
            // neighbours.
            let cap = job.lane == .hardware ? 1 : limits.sweepLanes
            guard sweepByLane[job.lane, default: 0] < cap else { continue }
            if better(job, than: best) { best = job }
        }
        if best != nil, foregroundBusyLocked { return nil }
        return best
    }
}
