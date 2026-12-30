import Foundation

/// Constants of the P4 predictive scheduler (docs/DESIGN.md §3; research a2 §9).
public struct PrefetchTuning: Sendable, Equatable {
    /// `I_eff` below this is skimming (≈ 8 images/s).
    public var skimIntervalMs = 120.0
    /// Adaptive dwell before the visible screen tier starts while skimming: clamp(k·EMA, min, max).
    public var dwellMinMs = 40.0
    public var dwellMaxMs = 120.0
    public var dwellK = 1.5
    /// Screen-tier window ahead: clamp(2 + ⌈lookMs / I_eff⌉, 2, max); behind: fixed.
    public var screenLookMs = 250.0
    public var screenMaxAhead = 12
    public var screenBehind = 2
    /// Preview window ahead: clamp(4 + ⌈lookMs / I_eff⌉, 4, max); behind: fixed.
    public var previewLookMs = 1000.0
    public var previewMaxAhead = 48
    public var previewBehind = 4
    /// Prefetch horizons: candidates with a larger ETA are not scheduled.
    public var screenHorizonMs = 2500.0
    public var previewHorizonMs = 1500.0
    /// A look longer than `screenHorizonMs` is a rest: longer than any rhythm (the EMA holds 2 s at most), it says nothing
    /// of when the next step comes. The windows are then those of a user at this pace, however long the look takes: within
    /// the horizons at it are the screen tiers 3 ahead and 2 behind, and the previews of the images next to this one.
    public var restIntervalMs = 800.0
    /// Extra ETA of images behind the direction of travel (reversal cost); behind images use I ≥ 300 ms.
    public var reversalMs = 600.0
    public var behindMinIntervalMs = 300.0
    /// While skimming, the screen tier of an image already passed is prefetched only if its decode takes at most this
    /// long with every lane busy (estimate × processor-sharing slowdown). Its reversal ETA (≥ 900 ms) makes nearly any
    /// decode look feasible, but a decode cannot be aborted: a long one (progressive JPEG 160–900 ms, 24 MP PNG
    /// ~150 ms, both on cores) started for every image passed fills the lanes and is still running beside the decode of
    /// the image the user stops on. Hardware decodes of baseline JPEG and HEIC (screen tier 25–95 ms) stay.
    public var skimBehindMaxMs = 150.0
    /// Speculative full resolution for the current image after this dwell, if estimated ≤ `fullMaxCostMs`. While the
    /// user steps at a steady rhythm the dwell is `fullDwellRhythm`·EMA instead (at most `fullDwellMaxMs`): it must
    /// mean "stays longer than usual", or every image's full tier is decoded just before the user leaves it.
    public var fullDwellMs = 400.0
    public var fullMaxCostMs = 150.0
    public var fullDwellRhythm = 1.5
    public var fullDwellMaxMs = 1500.0
    /// Processor-sharing slowdown per extra concurrent decode (measured).
    public var alpha = 0.12
    /// Folder-wide background preview sweep (E-cores), in ring order around the cursor.
    public var sweepEnabled = true
    public var sweepBatch = 24
    public var sweepRadius = Int.max
    /// The ring scan (up to 2×1024 files) is left out of the passes within this long after a navigation, so the key
    /// press does not wait for it; a wake runs it afterwards.
    public var sweepAfterNavMs = 20.0
    /// The metadata sweep (`ImagePipeline.sweepMetadata(of:)`, #168) may read: off while the window is closed.
    public var metadataSweep = true
    /// A preview counts as cheap (sweepable, worth decoding before the screen tier) when its estimate is at most
    /// this many ms or at most `cheapPreviewRatio` of the screen-tier estimate.
    public var cheapPreviewMs = 8.0
    public var cheapPreviewRatio = 0.25
    /// Inside the screen-tier window, prefetch a neighbour's preview only when it is cheap (false = always, the
    /// previous behaviour; kept for A/B runs of `peekaboo-bench pipeline --all-previews`).
    public var screenWindowCheapPreviewsOnly = true
    /// Files on disk change without a directory event while written in place (a copy in progress, an editor saving
    /// over the file). A file written less than `settleMs` before it was decoded is rechecked every `recheckMs` until
    /// it is unchanged and that old; its failures are retried rather than reported meanwhile. Changed tiers are
    /// decoded again once nothing has been written for `quietMs`.
    public var settleMs = 2000.0
    public var quietMs = 500.0
    public var recheckMs = 500.0

    public init() {}

    /// Adaptive dwell for an interval EMA.
    public func dwellMs(ema: Double) -> Double { min(max(dwellK * ema, dwellMinMs), dwellMaxMs) }

    /// Dwell on the current image before its speculative full decode. Relative to the rhythm while the user steps
    /// through the folder; `fullDwellMs` after a jump (no rhythm yet) and while toggling A/B (both full tiers stay
    /// pinned, so they are never wasted).
    public func fullDwellMs(for nav: NavModel) -> Double {
        guard !nav.history.isEmpty, !nav.isAB else { return fullDwellMs }
        return min(max(fullDwellMs, fullDwellRhythm * nav.emaIntervalMs), max(fullDwellMs, fullDwellMaxMs))
    }
}

/// Navigation model: cursor, direction, EMA of the inter-navigation interval and A/B toggle detection.
///
/// `I_eff = max(EMA, now − neighboursSince)`: the longer the user dwells, the slower they are assumed to move, until they
/// rest (`PrefetchTuning.restIntervalMs`).
public struct NavModel: Sendable, Equatable {
    public private(set) var cursor = 0
    /// +1 forward, −1 backward.
    public private(set) var direction = 1
    public private(set) var emaIntervalMs = 1000.0
    /// `Trace.now()` of the last navigation (0 = never navigated).
    public private(set) var lastNav: UInt64 = 0
    /// Since when the user could go on to the photos next to the cursor: `lastNav`, or later, as other ones came there
    /// (`takeNeighbours`). A look says how soon they will only as far as they had these to go to.
    public private(set) var neighboursSince: UInt64 = 0
    /// Last unit steps (±1), newest last, at most 6.
    public private(set) var history: [Int8] = []
    /// The last navigation came from key auto-repeat.
    public private(set) var lastWasRepeat = false
    /// Increments on every navigation (generation counter of the visible image).
    public private(set) var epoch: UInt64 = 0
    /// `[general] wrap` (#118): the number of files of a browsing set whose ends join (the last file's next is the
    /// first), so distances and directions are taken around the ring; 0 when the set has two ends.
    public private(set) var ring = 0
    /// How far behind the cursor a file of the ring still counts as behind (`PrefetchTuning`'s behind windows, less in
    /// a small ring); every other file counts as ahead, so the window in the direction of travel keeps its reach.
    public private(set) var ringBehind = 0

    public init() {}

    /// The set wraps at its ends (`count` files), or with 0 not. `behind`: the farthest file behind that the prefetch
    /// windows plan (`max(screenBehind, previewBehind)`).
    public mutating func wrap(around count: Int, behind: Int = 4) {
        ring = count
        ringBehind = count > 1 ? min(max(behind, 1), (count - 1) / 2) : 0
    }

    /// How far `j` is from the cursor, signed (+ ahead in index order). Around the ring: up to `ringBehind` files
    /// against the direction of travel count as behind, every other file as ahead (each file one way only).
    public func offset(_ j: Int) -> Int {
        let d = j - cursor
        guard ring > 1, d != 0 else { return d }
        var ahead = (d * direction) % ring
        if ahead < 0 { ahead += ring }
        return (ahead <= ring - 1 - ringBehind ? ahead : ahead - ring) * direction
    }

    /// The index `cursor + offset` stands for: around the ring when the set wraps; nil past an end of one that does
    /// not, or for a ring smaller than that offset reaches (no file is its own neighbour).
    public func index(at offset: Int, count: Int) -> Int? {
        let j = cursor + offset
        if j >= 0 && j < count { return j }
        guard ring == count, abs(offset) < count else { return nil }
        return j < 0 ? j + count : j - count
    }

    /// The user moved to `j`. `heading`: the way Home, End or a jump moves (+1 / −1); it sets the direction, also for
    /// a move of one image the other way (Home from the second image), and the velocity starts over. Without one, a
    /// move of ±1 is a step, which sets the direction and the rhythm, and any other move is a jump (first open, an
    /// image opened or clicked): forwards, backwards on the last image. `acrossEnd`: next or previous went round the
    /// end of a set that wraps (`[general] wrap`, #118), a step of one image the way it went (last → first: +1); a
    /// click or a jump to the file across the end stays a jump. No move with a heading sets the direction alone. `steps`:
    /// how many steps it is, where that is not the distance in the set (`PhotoSubset`).
    public mutating func navigate(to j: Int, now: UInt64, count: Int, isRepeat: Bool, heading: Int? = nil,
                                  acrossEnd: Bool = false, steps: Int? = nil) {
        let step = acrossEnd && j != cursor ? (j < cursor ? 1 : -1) : steps ?? j - cursor
        if lastNav != 0 && abs(step) == 1 && (heading ?? step) == step {
            direction = step
            let interval = min(Double(now &- lastNav) / 1e6, 2000)
            emaIntervalMs = 0.5 * emaIntervalMs + 0.5 * interval
            history.append(Int8(step))
            if history.count > 6 { history.removeFirst() }
        } else if step != 0 || lastNav == 0 {
            // Home/End, random jump or first open: unknown velocity.
            emaIntervalMs = 1000
            if let heading {
                direction = heading < 0 ? -1 : 1
            } else {
                direction = (count > 1 && j == count - 1) ? -1 : 1
            }
            history.removeAll()
        } else if let heading {
            // No move, only the way browsing goes on from here (the slideshow starts, #123): the direction, nothing else.
            direction = heading < 0 ? -1 : 1
        }
        cursor = j
        lastNav = now
        neighboursSince = now
        lastWasRepeat = isRepeat
        epoch &+= 1
    }

    /// Another browsing set comes, and the navigation after this starts in it as the first one does: its places are not those
    /// of the set before, so a photo one place from the cursor is no step (#231).
    public mutating func startOver() { lastNav = 0 }

    /// Same image, new index (the browsing set changed around it).
    public mutating func reindex(to j: Int) { cursor = j }

    /// Another image is on screen at `j` because the browsing set changed around the cursor (the image on screen left
    /// it, or one came back to it): no step of the user's, so the direction, the rhythm and the A/B history stay. The
    /// navigation clock starts again, as for a navigation. Only after a first navigation (`lastNav` ≠ 0).
    public mutating func reposition(to j: Int, now: UInt64) {
        cursor = j
        lastNav = now
        neighboursSince = now
        lastWasRepeat = false
        epoch &+= 1
    }

    /// The set changed around the image on screen, which stays, and brought others next to it: they are planned as after a
    /// step here, while the look at the image goes on (its full tier does not wait again).
    public mutating func takeNeighbours(now: UInt64) { neighboursSince = now }

    public func msSinceNav(now: UInt64) -> Double { lastNav == 0 ? .infinity : Double(now &- lastNav) / 1e6 }

    func msSinceNeighbours(now: UInt64) -> Double { lastNav == 0 ? .infinity : Double(now &- neighboursSince) / 1e6 }

    /// The user rests on the image (`PrefetchTuning.restIntervalMs`).
    public func rests(now: UInt64, tuning: PrefetchTuning) -> Bool { msSinceNeighbours(now: now) > tuning.screenHorizonMs }

    public func iEff(now: UInt64, tuning: PrefetchTuning) -> Double {
        rests(now: now, tuning: tuning) ? tuning.restIntervalMs : max(emaIntervalMs, msSinceNeighbours(now: now))
    }

    /// Skimming: fast navigation (or key auto-repeat that has not paused).
    public func isSkimming(now: UInt64, tuning: PrefetchTuning) -> Bool {
        let since = msSinceNav(now: now)
        return max(emaIntervalMs, since) < tuning.skimIntervalMs || (lastWasRepeat && since < tuning.skimIntervalMs)
    }

    public var isAB: Bool {
        let n = history.count
        return n >= 3 && history[n - 1] == -history[n - 2] && history[n - 2] == -history[n - 3]
    }

    /// The other image of an A/B toggle.
    public var abPartner: Int? {
        guard isAB, let last = history.last else { return nil }
        let partner = cursor - Int(last)
        guard ring > 0 else { return partner }
        return partner < 0 ? partner + ring : partner >= ring ? partner - ring : partner
    }

    /// The same in the order the steps go in.
    func abPartner(in order: BrowsingOrder?) -> Int? {
        guard isAB, let last = history.last, let photos = order?.photos(from: cursor) else { return abPartner }
        return photos(-Int(last))
    }

    /// Predicted milliseconds until the user arrives at image `j`.
    public func eta(_ j: Int, now: UInt64, tuning: PrefetchTuning) -> Double {
        eta(j, pace: iEff(now: now, tuning: tuning), tuning: tuning)
    }

    /// The same at a pace (`iEff`) known already.
    func eta(_ j: Int, pace: Double, tuning: PrefetchTuning) -> Double {
        let offset = offset(j)
        if offset != 0, let partner = abPartner, j == partner { return pace }
        return eta(steps: offset, pace: pace, tuning: tuning)
    }

    /// Predicted milliseconds until the user arrives at the image `steps` away (+ forwards, − backwards).
    public func eta(steps: Int, now: UInt64, tuning: PrefetchTuning) -> Double {
        eta(steps: steps, pace: iEff(now: now, tuning: tuning), tuning: tuning)
    }

    func eta(steps: Int, pace: Double, tuning: PrefetchTuning) -> Double {
        guard steps != 0 else { return 0 }
        let distance = Double(abs(steps))
        if steps.signum() == direction { return distance * pace }
        return distance * max(pace, tuning.behindMinIntervalMs) + tuning.reversalMs
    }
}

/// Which photos a step goes to from which (`ImagePipeline.browsingOrder`): the windows, what is kept and what is evicted
/// first go by it.
public enum BrowsingOrder: Sendable {
    /// The next one in the browsing set.
    case positions
    /// The next one burst after burst: in the burst view of folders merged into one timeline (#205) other cameras' photos lie
    /// between. It has two ends, whether the set wraps or not.
    case bursts(Bursts)
    /// The next one of these photos (#115). It has two ends too.
    case subset(PhotoSubset)
    /// Those bursts are being made again: for the moment nothing is planned ahead, and what is decoded stays
    /// (`ImagePipeline.prefetchHintsChanged()` ends it).
    case unknown

    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }

    /// How many steps it is from photo `i` to photo `j`, where that is not `NavModel.offset`.
    func steps(from i: Int, to j: Int) -> Int? {
        switch self {
        case .bursts(let bursts): return bursts.place(of: j) - bursts.place(of: i)
        case .subset(let subset): return subset.steps(from: i, to: j)
        case .positions, .unknown: return nil
        }
    }

    /// The photo so many steps from photo `i` (nil past an end), where that is not `NavModel.index(at:count:)`.
    func photos(from i: Int) -> ((Int) -> Int?)? {
        switch self {
        case .bursts(let bursts):
            let from = bursts.place(of: i), places = 0..<bursts.fileCount
            return { places.contains(from + $0) ? bursts.photo(at: from + $0) : nil }
        case .subset(let subset):
            let from = subset.place(of: i)
            return { subset.photo(at: from + $0) }
        case .positions, .unknown: return nil
        }
    }
}

/// Which pool of lanes a job runs on and how it is gated.
enum JobKind: Int, Sendable, Comparable {
    /// The visible image (any of the decode lanes, including the reserved one; gates prefetch).
    case visible = 0
    /// Prefetch inside the velocity windows (decode lanes minus the reserved one).
    case prefetch = 1
    /// Folder-wide background preview sweep (utility QoS lanes).
    case sweep = 2

    static func < (a: JobKind, b: JobKind) -> Bool { a.rawValue < b.rawValue }
}

struct PlannedJob: Sendable, Hashable {
    let index: Int
    let tier: Tier
    /// Deadline in ms (earliest first); negative for the visible image.
    let prio: Double
    let kind: JobKind
    /// Sweep job served from QuickLook's thumbnail cache instead of our own (expensive) preview decode.
    var quickLook = false
}

struct Plan: Sendable {
    var jobs: [PlannedJob] = []
    /// Milliseconds from now at which the plan changes by itself (dwell end, skim end, full-res dwell).
    var wakeAfterMs: Double?
    /// Indices that entered the preview / screen windows (read-ahead hints); at rest those whose screen tier is planned.
    var previewWindow: [Int] = []
    var screenWindow: [Int] = []
    /// The sweep was left out of this pass, which answers a navigation; the pass that has it follows (`wakeAfterMs`).
    var sweepFollows = false

    mutating func wake(after ms: Double) {
        let ms = max(ms, 1)
        wakeAfterMs = min(wakeAfterMs ?? ms, ms)
    }
}

/// Inputs of one planning pass, as closures over the pipeline's main-thread state.
struct PlanContext {
    var count: Int
    var listingReady: Bool
    /// Tier is in the cache (a cached `.full` also satisfies `.screen`).
    var cached: (Int, Tier) -> Bool
    /// Tier is running, awaiting delivery, failed before, or `letGo`: do not plan it again.
    var busy: (Int, Tier) -> Bool
    /// The budgets let go of the tier while the user rested, and would again (`ImagePipeline.Grounds`); nil: of none.
    var letGo: ((Int, Tier) -> Bool)?
    var estimate: (Int, Tier) -> Double
    var cheapPreview: (Int) -> Bool
    /// QuickLook may serve this file's preview (its own preview is not cheap): the sweep and the visible image ask it.
    var quickLookSweep: (Int) -> Bool = { _ in false }
    /// The view asked for full resolution of the current image.
    var fullRequested: Bool
    /// Sum of the estimates of decodes running on the decode lanes.
    var runningWorkMs: Double
    /// Decode-lane work is queued (the sweep yields to it).
    var decodeBacklog: Bool
    /// Upper bound on sweep jobs this pass (preview budget headroom).
    var sweepSlots: Int
    var sweepPaused: Bool
    var decodeLanes: Int
    var reservedLanes: Int
    /// Compare mode (#104): the other photos on screen (not the cursor's), and those of them whose full tier is wanted.
    var compared: [Int] = []
    var comparedFull: [Int] = []
    /// Where a key may jump next (`ImagePipeline.prefetchHints`): screen tiers planned once nothing else is.
    var hints: [Int] = []
    var order = BrowsingOrder.positions
    /// The windows of a user who rests wait: a plan follows once they do not (`ImagePipeline.neighboursDue`).
    var restHeld = false
}

/// The pure body of the P4 scheduler's replan (research a2 §4): what should be queued right now.
/// Earliest deadline first; a preview runs just before the screen tier of the same image.
func planPrefetch(_ nav: NavModel, now: UInt64, tuning t: PrefetchTuning, context c: PlanContext) -> Plan {
    var plan = Plan()
    guard c.count > 0 else { return plan }
    let i = min(max(nav.cursor, 0), c.count - 1)
    let since = nav.msSinceNav(now: now)
    let pace = nav.iEff(now: now, tuning: t), ie = max(pace, 1)
    let rests = nav.rests(now: now, tuning: t)
    let skim = nav.isSkimming(now: now, tuning: t)
    let inRange = { (j: Int) in j >= 0 && j < c.count }
    // A set that wraps (`nav.ring`, #118): the windows and the sweep reach across its ends, each file once; the windows
    // the way `nav.offset` counts it: up to `ringBehind` behind, every other file ahead (the window ahead keeps its
    // reach in a small set).
    // In another order than the set's they reach along the steps there (`BrowsingOrder.photos`), which do not wrap.
    let steps = c.order.photos(from: i), byPositions = steps == nil
    let ring = nav.ring == c.count && byPositions ? c.count : 0
    let behindReach = ring > 0 ? nav.ringBehind : Int.max
    let aheadReach = ring > 0 ? ring - 1 - nav.ringBehind : Int.max
    let place = steps ?? { offset in
        let j = i + offset
        if inRange(j) { return j }
        guard ring > 0, abs(offset) < ring else { return nil }
        return j < 0 ? j + ring : j - ring
    }
    let sharp = { (j: Int) in c.cached(j, .screen) || c.cached(j, .full) }

    // Visible image.
    if !sharp(i) {
        if !c.cached(i, .preview) && !c.busy(i, .preview) {
            if c.cheapPreview(i) {
                plan.jobs.append(PlannedJob(index: i, tier: .preview, prio: -3, kind: .visible))
            } else if c.quickLookSweep(i) {
                // Our own preview would cost about as much as the screen tier: probe QuickLook's cache in parallel
                // (a hit is ≈ 1 ms, for files seen before, even by other apps).
                plan.jobs.append(PlannedJob(index: i, tier: .preview, prio: -3, kind: .visible, quickLook: true))
            }
        }
        if !c.busy(i, .screen) && !c.busy(i, .full) {
            let dwell = t.dwellMs(ema: nav.emaIntervalMs)
            if !skim || since >= dwell {
                plan.jobs.append(PlannedJob(index: i, tier: .screen, prio: -2, kind: .visible))
            } else {
                plan.wake(after: dwell - since)
            }
        }
    }
    if skim && since.isFinite { plan.wake(after: t.skimIntervalMs - since) }
    // Compare mode (#104): the other photos on screen are visible too, right after the cursor's, gated by the same dwell
    // while skimming; then their full tiers, after the cursor's.
    for j in c.compared where inRange(j) && j != i && !sharp(j) {
        if !c.cached(j, .preview) && !c.busy(j, .preview) && c.cheapPreview(j) {
            plan.jobs.append(PlannedJob(index: j, tier: .preview, prio: -1.9, kind: .visible))
        }
        if !c.busy(j, .screen) && !c.busy(j, .full) {
            let dwell = t.dwellMs(ema: nav.emaIntervalMs)
            if !skim || since >= dwell {
                plan.jobs.append(PlannedJob(index: j, tier: .screen, prio: -1.8, kind: .visible))
            } else {
                plan.wake(after: dwell - since)
            }
        }
    }
    for j in c.comparedFull where inRange(j) && j != i && !c.cached(j, .full) && !c.busy(j, .full) {
        plan.jobs.append(PlannedJob(index: j, tier: .full, prio: -0.9, kind: .prefetch))
    }
    // Zoom intent: full resolution first among prefetch work (it does not gate the neighbours).
    if c.fullRequested && !c.cached(i, .full) && !c.busy(i, .full) {
        plan.jobs.append(PlannedJob(index: i, tier: .full, prio: -1, kind: .prefetch))
    }
    guard c.listingReady else { return plan }

    // Speculative full resolution for cheap formats once the user dwells (longer than their rhythm).
    let fullDwell = t.fullDwellMs(for: nav)
    if !skim && !c.fullRequested && c.estimate(i, .full) <= t.fullMaxCostMs {
        if since >= fullDwell {
            if !c.cached(i, .full) && !c.busy(i, .full) {
                plan.jobs.append(PlannedJob(index: i, tier: .full, prio: t.fullDwellMs, kind: .prefetch))
            }
            if let p = nav.abPartner(in: c.order), inRange(p), !c.cached(p, .full), !c.busy(p, .full),
               c.estimate(p, .full) <= t.fullMaxCostMs {
                plan.jobs.append(PlannedJob(index: p, tier: .full, prio: t.fullDwellMs + 50, kind: .prefetch))
            }
        } else if since.isFinite {
            plan.wake(after: fullDwell - since)
        }
    }

    // Velocity-scaled windows, deadline ordered.
    let k1 = min(max(2 + Int((t.screenLookMs / ie).rounded(.up)), 2), t.screenMaxAhead)
    let k0 = min(max(4 + Int((t.previewLookMs / ie).rounded(.up)), 4), t.previewMaxAhead)
    // The nearest screen tier of them that the budgets let go of at rest: they would let go of any farther one too.
    var noRoomFrom = Double.infinity
    var candidates: [(eta: Double, j: Int, tier: Tier, behind: Bool)] = []
    candidates.reserveCapacity(2 * (k0 + k1))
    let reach = c.order.isUnknown || (rests && c.restHeld)
        ? 0 : min(max(k0, k1, t.previewBehind, t.screenBehind), max(aheadReach, behindReach))
    if reach >= 1 {
        for k in 1...reach {
            for (offset, behind) in [(nav.direction * k, false), (-nav.direction * k, true)] {
                guard k <= (behind ? behindReach : aheadReach), let j = place(offset) else { continue }
                let e = byPositions ? nav.eta(j, pace: pace, tuning: t) : nav.eta(steps: offset, pace: pace, tuning: t)
                let isNear = k <= (behind ? t.screenBehind : k1)
                let inScreen = isNear && e <= t.screenHorizonMs
                let inPreview = k <= (behind ? t.previewBehind : k0) && e <= t.previewHorizonMs
                if inScreen {
                    if !rests { plan.screenWindow.append(j) }  // at rest: those planned (below)
                } else if inPreview {
                    plan.previewWindow.append(j)
                }
                if isNear && !sharp(j) {
                    if !c.busy(j, .screen) {
                        if inScreen {
                            candidates.append((e, j, .screen, behind))
                        } else if !rests {
                            // Too far off at this pace: planned once the user rests.
                            plan.wake(after: t.screenHorizonMs - nav.msSinceNeighbours(now: now))
                        }
                    } else if rests && inScreen && c.letGo?(j, .screen) == true {
                        noRoomFrom = min(noRoomFrom, e)
                    }
                }
                // Inside the screen window a preview only helps when it is cheap (embedded thumbnail): an expensive
                // one (a reduced hardware decode) costs as much as the screen tier, lands after it and takes the
                // engine slot another neighbour's screen tier needed. While skimming the preview is what is shown.
                let previewWorthIt = !inScreen || skim || !t.screenWindowCheapPreviewsOnly || c.cheapPreview(j)
                if inPreview && previewWorthIt && !sharp(j) && !c.cached(j, .preview) && !c.busy(j, .preview) {
                    candidates.append((e - 0.01, j, .preview, behind))
                }
            }
        }
    }
    candidates.sort { $0.eta < $1.eta || ($0.eta == $1.eta && $0.j < $1.j) }
    var work = c.runningWorkMs
    // A user who rests is in no hurry: the screen tiers past the next photo's come one after another, each once no decode runs
    // (a plan follows each). All at once would share a slow card or volume with the step that ends the rest.
    var restIsFree = work == 0
    let lanes = Double(max(1, c.decodeLanes - c.reservedLanes))
    let slow = 1 + t.alpha * Double(max(0, c.decodeLanes - 1))
    for candidate in candidates {
        let cost = c.estimate(candidate.j, candidate.tier)
        if candidate.tier == .screen && skim {
            // Feasibility: a screen tier that would land after the user has passed the image is waste.
            if work / lanes + cost * slow > candidate.eta + ie { continue }
            // An image already passed: only a short decode (`skimBehindMaxMs`).
            if candidate.behind && cost * slow > t.skimBehindMaxMs { continue }
        }
        if candidate.tier == .screen && rests {
            if candidate.eta > noRoomFrom || (!restIsFree && candidate.eta > ie) { continue }
            restIsFree = false
            if sharp(i) { plan.screenWindow.append(candidate.j) }  // read ahead in the same order, after the photo on screen
        }
        work += cost
        plan.jobs.append(PlannedJob(index: candidate.j, tier: candidate.tier, prio: candidate.eta, kind: .prefetch))
    }

    // Where a key may jump next (the next and previous burst's first photo, #106): their screen tiers, only once the
    // image on screen is sharp, the windows have nothing left to plan, all of it kept, and no decode runs, so they never
    // delay a step.
    if !skim && candidates.isEmpty && noRoomFrom == .infinity && c.runningWorkMs == 0 && sharp(i) {
        for (n, j) in c.hints.enumerated() where inRange(j) && j != i && !sharp(j) && !c.busy(j, .screen) {
            plan.jobs.append(PlannedJob(index: j, tier: .screen, prio: 1e5 + Double(n), kind: .prefetch))
        }
    }

    // Folder-wide preview sweep on the utility lanes, ring order, cheap previews only. Not in the pass that answers a
    // navigation: the key press would wait for the ring scan (a wake runs it a moment later).
    if t.sweepEnabled && !skim && !c.decodeBacklog && !c.sweepPaused && c.sweepSlots > 0 {
        if since < t.sweepAfterNavMs {
            plan.sweepFollows = true
            plan.wake(after: t.sweepAfterNavMs - since)
        } else {
            let limit = min(t.sweepBatch, c.sweepSlots)
            var added = 0, r = 1
            let planned = Set(plan.jobs.lazy.filter { $0.tier == .preview }.map(\.index))
            // Bounded ring scan keeps the pass O(1) on huge folders (the preview budget is far smaller anyway).
            // Around a ring that wraps it reaches half way each side (each file once): the folder-wide previews go
            // the nearer way, whatever the windows count as ahead.
            let radius = min(t.sweepRadius, 1024, ring > 0 ? ring / 2 : .max)
            while added < limit && r < c.count && r <= radius {
                for (offset, behind) in [(nav.direction * r, false), (-nav.direction * r, true)] where added < limit {
                    guard let j = place(offset), !(behind && 2 * r == ring) else { continue }
                    if planned.contains(j) || sharp(j) || c.cached(j, .preview) || c.busy(j, .preview) { continue }
                    if c.cheapPreview(j) {
                        plan.jobs.append(PlannedJob(index: j, tier: .preview, prio: 1e6 + Double(r), kind: .sweep))
                    } else if c.quickLookSweep(j) {
                        plan.jobs.append(PlannedJob(index: j, tier: .preview, prio: 1e6 + Double(r), kind: .sweep,
                                                    quickLook: true))
                    } else {
                        continue
                    }
                    added += 1
                }
                r += 1
            }
        }
    }
    return plan
}
