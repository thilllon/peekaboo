import Foundation

/// Tunables of the decode/prefetch pipeline.
public struct PipelineConfig: Sendable, Equatable {
    /// Long side, in device pixels, that the `.screen` tier must cover (largest attached display).
    public var screenLongSide: Int
    /// Long side of the `.preview` tier.
    public var previewLongSide: Int
    /// Bytes of decoded pixels the cache may keep resident (all tiers together).
    public var memoryBudget: Int

    /// Per-tier budgets (bytes). Defaults: screen 2 GB, preview 256 MB, full 1 GB on a 48 GB Mac, scaled with RAM.
    public var screenBudget = PipelineConfig.scaledToRAM(2 << 30)
    public var previewBudget = PipelineConfig.scaledToRAM(256 << 20)
    public var fullBudget = PipelineConfig.scaledToRAM(1 << 30)
    /// Decode lanes (P-cores), of which `reservedLanes` are kept for the visible image.
    public var decodeLanes = 6
    public var reservedLanes = 1
    /// Concurrent decodes per resource: hardware JPEG/HEVC engines, other ImageIO work. CPU decodes fill the rest.
    public var hardwareLanes = 2
    public var generalLanes = 4
    /// Background preview-sweep lanes (QoS utility, efficiency cores). 0 disables the sweep threads.
    public var sweepLanes = 4
    /// `F_RDADVISE` read-ahead for files entering the prefetch windows.
    public var readAhead = true
    /// Let the background sweep take previews from QuickLook's persistent thumbnail cache for files whose own
    /// preview decode is expensive.
    public var quickLookSweep = true
    /// Listen to system memory pressure (`DispatchSource`) and trim automatically.
    public var monitorsMemoryPressure = true
    /// `[decode] embedded_jpeg`: a camera RAW's full tier is the full-size JPEG embedded in it, when it has one
    /// (`RAWSource`); false: its RAW decode. A file's own switch (`ImagePipeline.setDecodesRAW`) wins.
    public var embeddedJPEG = true
    /// `[general] wrap` (#118): the browsing set's ends join, so the files across them are neighbours like any other
    /// (`NavModel.ring`): prefetched, kept and stepped to as such.
    public var wraps = false
    /// Scheduler constants (windows, skim threshold, dwell, horizons, sweep).
    public var tuning = PrefetchTuning()

    public init(screenLongSide: Int = 3456, previewLongSide: Int = 512,
                memoryBudget: Int = Int(ProcessInfo.processInfo.physicalMemory / 11)) {
        self.screenLongSide = screenLongSide
        self.previewLongSide = previewLongSide
        self.memoryBudget = memoryBudget
    }

    /// `bytesAt48GB` scaled linearly with physical memory (factor clamped to 1/6…2).
    public static func scaledToRAM(_ bytesAt48GB: Int, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let factor = min(max(Double(physicalMemory) / Double(48 << 30), 1.0 / 6), 2)
        return Int(Double(bytesAt48GB) * factor)
    }

    /// Budget of one tier.
    public func budget(for tier: Tier) -> Int {
        switch tier {
        case .preview: return previewBudget
        case .screen: return screenBudget
        case .full: return fullBudget
        }
    }

    var laneLimits: LaneLimits {
        LaneLimits(decodeLanes: max(1, decodeLanes), reservedLanes: max(0, min(reservedLanes, decodeLanes - 1)),
                   hardware: max(1, hardwareLanes), general: max(1, generalLanes), sweepLanes: max(0, sweepLanes))
    }
}

public struct PipelineStats: Sendable, Equatable {
    /// Navigations that found a sharp tier (screen or full) cached.
    public var hits = 0
    /// Navigations that did not.
    public var misses = 0
    /// Successful decodes (all tiers, all lanes).
    public var decodes = 0
    /// Bytes of decoded pixels currently cached.
    public var cachedBytes = 0
    /// Misses that still had a preview to show immediately.
    public var previewHits = 0
    /// Decodes whose result was no longer wanted when it arrived (running decodes cannot be aborted).
    public var wasted = 0
    public var failures = 0
    public var evictions = 0
    /// Decodes done by the background preview sweep.
    public var sweepDecodes = 0
    /// Sweep previews served by QuickLook's thumbnail cache.
    public var quickLookPreviews = 0
    /// Files whose decoded tiers were dropped because the file changed on disk after it was decoded.
    public var changedOnDisk = 0
    /// Early, approximate renditions shown while the image's exact tier was still decoding.
    public var partials = 0
    /// Lookups of the whole browsing set built anew (`setFiles`, linear in the set); `appendFiles` builds none.
    public var positionRebuilds = 0
    public init() {}
}

/// Decodes, caches and prefetches the images of one browsing session, and reads the capture metadata of its browsing set
/// in the background (`sweepMetadata(of:)`).
///
/// Threading contract: every public member is main-thread only, but for the constants `decoder` and `pool`, `runWhenIdle`
/// and `cancelWhenIdle`; decoding runs on background lanes and results are delivered through `onDecoded` on the main
/// thread.
///
/// Scheduling is the "P4" predictive policy of docs/DESIGN.md §3: every (image, tier) gets a deadline from the
/// navigation model's ETA, velocity-scaled windows feed an earliest-deadline-first queue, skimming shows previews
/// only, the visible image gates prefetch, and retention evicts by ETA (not LRU) within per-tier budgets.
///
/// The cache follows the files on disk, not the listing: every decode is bracketed by `stat`, files written moments
/// before they were decoded are rechecked until they settle, and the image navigated to is re-stat'ed on arrival
/// (writes into an existing file raise no event on its folder). Dropped pixels are freed off the main thread.
///
/// It follows the files, not the browsing set either: the tiers of a file that leaves the set (as a filter or the
/// picks-only view begins) are set aside, within the budgets and first to go, and come back with the file (`setFiles`).
public final class ImagePipeline {
    public let decoder: ImageDecoder
    public let pool: PixelBufferPool
    public private(set) var config: PipelineConfig
    public private(set) var files: [ImageFile] = []
    /// Changes whenever `files` does: another set (`setFiles`), or a file restamped with the size and date `stat` saw.
    /// Comparing it tells a new set from the one shown without holding on to an array: a second reference would make
    /// every restamp copy the whole set, and free the replaced set where it is let go (the main thread).
    public private(set) var filesRevision = 0
    public private(set) var index = 0
    /// The photos selected in the thumbnail grid (#115), by their positions in `files`. It moves along with the set; change
    /// it in place, never put back a copy, which is of the set it was taken in. An action on it may be the Trash, so a
    /// selected photo is always one the user picked: what cannot be told for sure is dropped.
    /// - A photo stays while its URL lists the same version of the file (`FileStamp`: size, date, file ID). So photos of one
    ///   name in several folders, and links to one file, are each their own. A file listed twice, which no listing does,
    ///   is that photo at either place.
    /// - Another version under its URL drops it, however it got there: another photo that has the name now, the photo saved
    ///   anew, or written to in place. These look alike: `cp` over a file leaves its ID, and two cards may number their
    ///   files the same. Only what Peekaboo knows it made of the photo itself is that photo still (`ownVersions`).
    /// - A rename by the app (`setFiles(renamed:)`) keeps it, also when two photos swap names; by another app it drops it.
    /// - Of a RAW+JPEG pair (#107) the file listed is the one picked. When the other one is listed in its place, the photo
    ///   is dropped, and so is a JPEG that has got a RAW since, or another one than it had (a converter's `IMG_1.DNG` comes
    ///   before `IMG_1.NEF`): an action would take that one along. A listing knows a pair's RAW by its name only: one
    ///   replaced under the same name goes unseen here, and an action has to look at that file itself.
    /// - A photo that leaves the set, by a filter too, is dropped, and comes back unselected. Another folder or set
    ///   (`settingAside: false`) starts with nothing selected.
    /// What was selected before can be again (`selectAgain`).
    public var selection = PhotoSelection() {
        didSet {
            selectionRevision &+= 1
            if selectionChange != .own { selectionHistory.touched(extends: selectionChange == .extension) }
        }
    }
    /// Changes whenever `selection` may have: while it is the same, the same positions are selected.
    public private(set) var selectionRevision = 0
    /// Who changes `selection` now: the user, but for what the pipeline does itself.
    private var selectionChange = SelectionChange.user
    private enum SelectionChange { case user, `extension`, own }
    private var selectionHistory = SelectionHistory()
    /// The photos that the steps go through and no others (`stepOnly(among:)`), which move along with the set; nil, as by default:
    /// all of it. One that leaves the set is one of them again when it comes back.
    public private(set) var subset: PhotoSubset?
    /// Raised by each `stepOnly(among:)`: the `subset` is one of other photos, maybe as many.
    public private(set) var subsetRevision = 0
    /// What the app and the user's commands made of files: the photo selected before is the one there now. Shared with who writes.
    public let ownVersions = OwnVersions()
    public private(set) var stats = PipelineStats()
    /// Navigation model (cursor, direction, velocity, A/B toggle).
    public private(set) var navigation = NavModel()

    /// A tier of `file` finished decoding (main thread). Fires for prefetched files too, and for early renditions of the
    /// current image (`DecodedImage.isApproximate`, never cached) while its exact tier decodes. While the current image is
    /// shown in the range it was switched to (`switchRange`), its tiers of the usual range are for the way back
    /// (`isSwitched` tells them apart).
    public var onDecoded: ((ImageFile, DecodedImage) -> Void)?
    /// Decoding `file` failed (main thread); `RangeUnavailable`: in the range it was switched to alone.
    public var onFailed: ((ImageFile, Error) -> Void)?
    /// A selected photo turned out to be another version than the one listed, as it was decoded or looked at (main thread,
    /// halfway through that): it has left `selection` with no listing to tell so.
    public var onDeselected: (() -> Void)?
    /// `file` is gone, and a rename of the app's (#125) gave its name to another photo, which the next listing shows by it:
    /// until then the name stays the one's that is gone, with the pixels it has, or none, so that who acts on `file` is not
    /// handed the other. Asked on the main thread when `stat` saw another file under the name than the listed one, nothing else.
    public var isGone: ((ImageFile) -> Bool)?
    /// The app is writing to `file` (#126), and tells what became of it when that is done (`take`): until then the photo is the
    /// listed version, whatever `stat` sees. Asked on the main thread when it saw another one.
    public var isBeingWritten: ((ImageFile) -> Bool)?

    /// The capture metadata of the set given to `sweepMetadata(of:)` as far as the sweep and the decodes' probes have
    /// read it (#168). Replaced, never changed in place, as batches land: a value other threads may take.
    public private(set) var captureIndex = CaptureIndex()
    /// How far the metadata sweep has come through the set given last: the set's files, those known before it reached
    /// them (read for a set before, or probed by a decode) and those it read, as of its last batch.
    public private(set) var metadataPass = (files: 0, known: 0, read: 0)
    /// The sweep has read every file of the set given last (`captureIndex` holds them all, as listed).
    public var isMetadataComplete: Bool { metadataTaken == metadataGeneration && captureIndex.isComplete }
    /// A batch of the metadata sweep landed and `captureIndex` changed (main thread): when a set is given, at most every
    /// 0.5 s while it reads, and when it has read the whole set (`isMetadataComplete`). Never per file.
    public var onCaptureMetadata: (() -> Void)?
    /// Where a key may jump from photo `index` (positions in `files`): the first photos of the next and previous burst
    /// (#106). Their screen tiers are prefetched once the neighbours' windows have nothing left to decode and no decode
    /// runs, so they never delay a step, and kept while they are hints. Asked on the main thread at every plan (keep it
    /// to a few comparisons); nil, as by default, plans nothing more. Call `prefetchHintsChanged()` when its answers do.
    public var prefetchHints: ((Int) -> [Int])? {
        didSet { scheduleReplan() }
    }

    /// The answers of `prefetchHints` or `browsingOrder` changed (the bursts were made again): plan with them.
    public func prefetchHintsChanged() { scheduleReplan() }

    /// Which photos the next steps go to, asked on the main thread at every plan, landing and budget pass that evicts (keep
    /// it to a few comparisons); nil, as by default: those next to each other in `files`. Call `prefetchHintsChanged()` when
    /// the answer does.
    public var browsingOrder: (() -> BrowsingOrder)?

    /// The order the steps go in: through the `subset`, if there is one, else as `browsingOrder` says.
    private var order: BrowsingOrder? { subset.map(BrowsingOrder.subset) ?? browsingOrder?() }

    /// How many steps file `j` is from the current one (+ forwards).
    private func steps(to j: Int, in order: BrowsingOrder?) -> Int { order?.steps(from: index, to: j) ?? navigation.offset(j) }

    /// When the user gets to file `j` (`NavModel.eta`), in the order the steps go in.
    private func eta(_ j: Int, in order: BrowsingOrder?, now: UInt64) -> Double {
        guard let steps = order?.steps(from: index, to: j) else { return navigation.eta(j, now: now, tuning: config.tuning) }
        return navigation.eta(steps: steps, now: now, tuning: config.tuning)
    }

    /// The ratings the batch `onCaptureMetadata` announces found or changed (`MetadataSweep.Batch.ratings`): in the first
    /// batch of a set every rated file of it the sweep knew, then those it read since (#108).
    public private(set) var capturedRatings: [CapturedRating] = []
    /// While true the metadata sweep reads nothing (one file being read finishes): the viewer holds it while it reads the
    /// tags, which must not wait for it.
    public var holdsMetadataSweep = false {
        didSet { if holdsMetadataSweep != oldValue { updateMetadataGate() } }
    }

    /// Per-file state, parallel to `files` (index-based so planning never hashes URLs).
    private struct Slot {
        var preview: DecodedImage?
        var screen: DecodedImage?
        var full: DecodedImage?
        /// The file as it was when the tiers, metadata and failures were decoded (nil = nothing decoded yet, or the
        /// file could not be stat'ed).
        var stamp: FileStamp?
        /// When the pipeline itself last saw `files[i]`'s stamp on disk (`Trace.now()`; 0 = it comes from the listing).
        var stampedAt: UInt64 = 0
        var info: ImageInfo?
        /// `CostModel.megapixels(info)`, kept apart so estimates do not copy `info`.
        var megapixels: Double?
        var family: CostModel.Family?
        /// A camera RAW's extension and size bucket, made once (`rawKind(_:)`) and again with the metadata.
        var rawKind: CostModel.RAWKind?
        /// Tiers that failed (bit per tier): not retried while the file is unchanged.
        var failed: UInt8 = 0
        /// Tiers waiting for the file to stop changing (it was written during their decode, or they failed while it
        /// was being written): not planned until a recheck finds it quiet.
        var deferred: UInt8 = 0
        /// A tier in `failed` found no file (an app deletes a photo and writes it anew, say): that tells nothing of the file
        /// that is there once a recheck sees one.
        var failedWithoutFile = false
        /// It waits for a look at the file (`asksForFile`) and none is due: the last one found no file, or was asked for under
        /// another name (#125) or while the file was set aside. The next listing looks.
        var lacksLook = false
        /// The file was written shortly before it was decoded: it is rechecked until it is unchanged and settled.
        var unsettled = false
        /// Read-ahead issued: 1 = head, 2 = whole file.
        var advised: UInt8 = 0
        /// QuickLook had no thumbnail: the sweep does not ask again.
        var quickLookMissed = false
        /// Tiers let go of at rest (bit per tier) in round `letGoRound` (`ImagePipeline.Grounds`).
        var letGo: UInt8 = 0
        var letGoRound: UInt32 = 0
        var lanes: [DecodeLane?] = [nil, nil, nil]
        /// The file's own switch of a camera RAW's full tier (`setDecodesRAW`): its RAW decode (true) or its full-size
        /// JPEG (false); nil: as `PipelineConfig.embeddedJPEG` says.
        var raw: Bool?
        /// The switch of a RAW+JPEG pair's full tier (#107, `setDecodesRAW` on the JPEG entry): the RAW's decode (true)
        /// or the JPEG's pixels (false); nil: never switched, the JPEG's.
        var pairRAW: Bool?
        /// Whether the file (a camera RAW) holds a full-size JPEG, as far as its tiers decoded so far tell: true once a
        /// full tier came from one or was its RAW decode asked for beside one, false once a tier was its RAW decode for
        /// want of a JPEG (`RAWSource.rawOnly`); nil: not known (`holdsNoFullSizeJPEG`, `expectsFullSizeJPEG`).
        var fullSizeJPEG: Bool?

        subscript(tier: Tier) -> DecodedImage? {
            get { tier == .preview ? preview : tier == .screen ? screen : full }
            set {
                switch tier {
                case .preview: preview = newValue
                case .screen: screen = newValue
                case .full: full = newValue
                }
            }
        }

        var hasPixels: Bool { preview != nil || screen != nil || full != nil }
        /// Something was decoded from the file (that a change on disk makes stale).
        var hasDecoded: Bool { hasPixels || failed != 0 || deferred != 0 }
        var hasState: Bool { hasDecoded || info != nil || unsettled || advised != 0 || hasChoice }
        /// The user chose what the full tier comes from (`setDecodesRAW`).
        var hasChoice: Bool { raw != nil || pairRAW != nil }
        /// Something waits for the next `stat` of the file (`revalidate`).
        var asksForFile: Bool { unsettled || deferred != 0 || failedWithoutFile }

        mutating func forgetFailure() {
            (failed, failedWithoutFile, quickLookMissed) = (0, false, false)
        }

        /// The app turned the file (#126): what was decoded of the version before is of the one now, turned by as much.
        mutating func take(_ turned: FileOperations.Turned) {
            guard stamp == turned.was else { return }
            stamp = turned.now
            info = info?.turned(by: turned.by)
            for tier in Tier.allCases { self[tier] = self[tier]?.turned(by: turned.by) }
        }
    }

    private var slots: [Slot] = []
    /// Indices whose slot holds pixels (eviction and pressure scan only these).
    private var cachedIndices: Set<Int> = []
    /// Bytes cached per tier, set aside included.
    private var tierBytes = [0, 0, 0]

    /// The slot of a file that left the browsing set while it held pixels, or a choice of the user's (`Slot.hasChoice`), with the
    /// file as it was in that set.
    private struct SetAside {
        var file: ImageFile
        var slot: Slot
        /// A choice stays when an eviction has taken the pixels.
        var isKept: Bool { slot.hasPixels || slot.hasChoice }

        /// Tiers decoded where `stat` failed take the stamp of the listing the file leaves: what it comes back with is
        /// compared with that. The slot is moved in, not copied.
        init(_ file: ImageFile, _ slot: consuming Slot) {
            self.file = file
            self.slot = slot
            if self.slot.stamp == nil { self.slot.stamp = FileStamp(file) }
            self.slot.lacksLook = self.slot.asksForFile
        }
    }

    /// The slots of files that left the browsing set while they held pixels (a filter began, changed or ended, a photo
    /// left a filtered set, a removal), so that whatever stays near the photo on screen in the next set is still
    /// decoded (#149): a file that comes back (`setFiles`) has its tiers, metadata and lanes again if it is the same
    /// file (URL and file ID) and unchanged on disk. Their pixels count against the budgets and are the first to go
    /// (`enforceBudgets`), from the front: the oldest set aside first, and of one change, the files farthest from the
    /// photo on screen. The files that held pixels: the photo's neighbours and the sweep's previews, a few hundred at most
    /// (and the few whose RAW or JPEG was chosen, which come back with that choice, however long ago they were decoded).
    /// An entry an eviction leaves without pixels stays in place, skipped, until such entries are half of them or the set
    /// changes (`compactSetAside`).
    private var setAside: [SetAside] = []
    /// Bytes of `setAside`'s pixels per tier (part of `tierBytes`).
    private var setAsideBytes = [0, 0, 0]
    /// Entries of `setAside` that evictions or `redecode` left without pixels.
    private var setAsideEmptied = 0
    /// No entry of `setAside` before this one holds pixels: evictions, which go from the front, start here.
    private var setAsideHead = 0
    /// Index of each file by name, checked against its URL on lookup: names are unique within a folder, and hashing
    /// them costs a fifth of hashing URLs (a trash or an undo rebuilds this for every file: 50k files, 6 → 1.2 ms).
    /// A name that occurs again (several folders, camera cards that each start at IMG_0001.JPG) is the last such file's
    /// here, and each file of it names the one before in `earlierOfName`: every file costs one hash of its name, never
    /// one of its URL (50,000 files of ten cards that repeat every name: `setFiles` 12.1 → 4.5 ms).
    private var positionByName: [String: Int] = [:]
    /// Per file, by its position in the lookup, the file before it with the same name (−1: none), down from the one
    /// `positionByName` holds. Empty while no name occurs twice.
    private var earlierOfName: [Int32] = []
    /// The positions of files taken out of the set in place since the lookup was built (`removeFile`), in order.
    /// Positions keep their order, so position `p` is at `p` less the removed positions before it in `files`: a removal
    /// touches none of the others, where the lookup's dictionary would be walked or built again.
    private var removedPositions: [Int] = []
    private var fullRequested: URL?

    /// The photo on screen in the other dynamic range than `[decode] hdr` gives every photo (`switchRange`, #130). Its tiers
    /// are held here, beside those of its slot: the slot's are what anything else that asks for the photo gets, and what the
    /// way back shows. An object: while there is none, a step and a tier asked for test one pointer.
    private final class SwitchedRange {
        var url: URL
        let hdr: Bool
        /// The view shows more detail than a screen tier holds.
        var wantsFull: Bool
        var screen: DecodedImage?
        var full: DecodedImage?
        /// Whether a screen tier in this range is the whole image (nil: none came yet).
        var screenIsWhole: Bool?
        /// The version of the file they show (nil: none is there yet, or the file could not be stat'ed).
        var version: FileStamp?

        init(url: URL, hdr: Bool, wantsFull: Bool) {
            self.url = url
            self.hdr = hdr
            self.wantsFull = wantsFull
        }

        var best: DecodedImage? { full ?? screen }
    }

    /// Of the current file; nil, as nearly always: it is shown as every photo is.
    private var switched: SwitchedRange?
    /// Compare mode (#104, `setCompared`): the other files on screen, whether their full tiers are wanted, and their
    /// positions in `files` (the cursor's left out), looked up again before each plan and budget pass.
    private var comparedFiles: [ImageFile] = []
    private var comparedWantsFull = false
    private var comparedIndices: [Int] = []
    private var costs = CostModel()
    private var scheduler: DecodeScheduler!
    private var wakeTimer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure?
    /// Budgets are halved and the sweep paused until this time (`Trace.now()` nanos).
    private var pressureUntil: UInt64 = 0
    /// How long a memory-pressure warning halves the budgets and pauses the sweeps (ns; tests shorten it).
    var pressureHold: UInt64 = 60_000_000_000
    /// The set brought other photos next to the one on screen, which stayed: they are planned as after a step
    /// (`NavModel.takeNeighbours`) from this time on (`Trace.now()`), by when no listing brings more of them
    /// (`setFiles(oneOfMany:)`). 0: none are to come.
    private var neighboursDue: UInt64 = 0

    /// What decides which tiers the budgets hold for a user who rests. While it stays the same, a tier they let go of
    /// (`Slot.letGo`) would be let go of again, so no plan asks for it: where they hold less than the windows, the photos
    /// would else be decoded, evicted and decoded again for as long as the look takes, or whenever a listing far away or the
    /// bursts ask for a plan.
    private struct Grounds: Equatable {
        var navigation: UInt64
        var budgets: [Int]
        /// The photos next to the one on screen, in the order the steps go in, and those compared with it. Not the first ones
        /// of the bursts nearby (`prefetchHints`): under pressure, and until the bursts of a new listing are made, there are
        /// none, with nothing else changed.
        var near: [URL?], compared: [URL]
        var switched: Bool
        var redecoded: UInt64?
    }

    /// The grounds on which tiers were let go of in this round; nil: none was. Others begin the next round.
    private var letGoOn: Grounds?
    private var letGoRound: UInt32 = 1
    private var replanQueued = false
    /// `prefetchHints` as of the last plan: kept like the A/B partner's screen tier.
    private var hinted: [Int] = []
    private var averagePreviewBytes = 1 << 20
    /// Finished decodes waiting for the main thread (drained by a main-queue hop, or synchronously by `waitForCurrent`).
    private let inbox = OutcomeInbox()
    /// Pixels the cache let go of, freed off the main thread.
    private let releaser = Releaser()
    /// When the browsing set was last replaced (`Trace.now()`): its stamps are at least that recent.
    private var listedAt: UInt64 = 0
    /// When the last set after renames of the app's (`setFiles(renamed:)`) was given, and the one before that.
    private var renamedAt = (last: UInt64(0), before: UInt64(0))
    /// The name a photo was opened by before its folder was listed, in another letter case than its own, to its own (#217):
    /// the decodes that run under it are the photo's (`position(of:name:)`).
    private var openedAs: [URL: URL] = [:]
    /// The photos (file IDs) whose previews QuickLook was making when a set with renames came (all of them: which names passed
    /// on meanwhile is not looked up): it is not asked for them again. It opens the name a moment after it was asked and
    /// keeps the picture for the file that had the name then, so another photo that got the name in between (#125) would be
    /// the preview of this one, also under its own name.
    private var leftQuickLook: Set<UInt64> = []
    /// The last `redecode(where:)`: when it ran, and which tiers it made stale.
    private var staleRendition: (since: UInt64, matches: (ImageInfo, Tier) -> Bool)?
    /// Files to `stat` again and when (`Trace.now()` nanos): recently written ones, and the image navigated to.
    private var rechecks: [URL: UInt64] = [:]
    private var recheckTimer: DispatchSourceTimer?
    /// What `recheckTimer` is set to: no recheck is due before.
    private var recheckTimerDue = UInt64.max
    private static let statQueue = DispatchQueue(label: "peekaboo.recheck", qos: .userInitiated)
    /// Reaches the pipeline from other threads without keeping it alive.
    private let weakSelf = WeakPipeline()
    /// Reads the capture metadata of the browsing set on a thread of its own (#168), which starts once a set is given and
    /// the image on screen is sharp.
    private let metadata: MetadataSweep
    /// `sweepMetadata(of:)` was called: the plans keep the sweep's gate up to date.
    private var metadataStarted = false
    /// Counts the sets given to the sweep (a batch of a set given before the last one is not taken), and the set of the
    /// last batch taken.
    private var metadataGeneration = 0
    /// What the app did to files since the set of that generation was given (`followRenames`, `take`).
    private var metadataChanges: [(generation: Int, change: MetadataSweep.Change)] = []
    private var metadataTaken = 0

    public convenience init(decoder: ImageDecoder, pool: PixelBufferPool, config: PipelineConfig = PipelineConfig()) {
        self.init(decoder: decoder, pool: pool, config: config, quickLook: DecodeScheduler.systemQuickLook)
    }

    /// `quickLook`: where QuickLook previews come from; `metadataReader`: how the metadata sweep reads a file (tests
    /// substitute them).
    init(decoder: ImageDecoder, pool: PixelBufferPool, config: PipelineConfig,
         quickLook: @escaping DecodeScheduler.QuickLookSource,
         metadataReader: @escaping MetadataSweep.Reader = MetadataSweep.fileReader) {
        self.decoder = decoder
        self.pool = pool
        self.config = config
        costs.alpha = config.tuning.alpha
        let box = weakSelf
        let inbox = self.inbox
        let sweep = MetadataSweep(reader: metadataReader) { batch in
            DispatchQueue.main.async { box.pipeline?.receiveMetadata(batch) }
        }
        metadata = sweep
        scheduler = DecodeScheduler(decoder: decoder, pool: pool, limits: config.laneLimits, quickLook: quickLook) { outcome in
            // The probe of a first decode read what the metadata sweep reads: the sweep takes it rather than read the
            // file again (a file `stat` could not see goes by its listing).
            if outcome.probed, outcome.job.source == nil, !outcome.changedDuringDecode, let info = outcome.info,
               let stamp = outcome.stamp ?? FileStamp(outcome.job.file) {
                sweep.note(outcome.job.key.url, stamp: stamp, metadata: info.capture, began: outcome.started)
            }
            inbox.push(outcome)
            DispatchQueue.main.async { box.pipeline?.drainInbox() }
        }
        let scheduler = self.scheduler!
        // Weak: the scheduler's delivery holds the sweep, so a strong reference back would keep both (and the decoder
        // and the pool with its buffers) alive after the pipeline.
        sweep.isIdle = { [weak scheduler] in scheduler?.isIdle ?? false }
        box.pipeline = self
        if config.monitorsMemoryPressure { startPressureMonitoring() }
    }

    deinit {
        scheduler.stop()
        metadata.stop()
        wakeTimer?.cancel()
        recheckTimer?.cancel()
        pressureSource?.cancel()
    }

    public var currentFile: ImageFile? { files.indices.contains(index) ? files[index] : nil }

    /// The index `offset` files from the current one (−1: the previous): across an end of a set that wraps
    /// (`[general] wrap`, #118), else nil past it.
    public func neighbour(_ offset: Int) -> Int? {
        guard let subset else { return navigation.index(at: offset, count: files.count) }
        let place = subset.place(of: index) + offset
        guard navigation.ring > 0, abs(offset) < subset.count else { return subset.photo(at: place) }
        return subset.photo(at: (place + subset.count) % subset.count)
    }

    /// The photos the windows of a user who rests reach, by their places in the set (in the burst view of folders merged into
    /// one timeline a step may go to others).
    private var nearby: [URL?] { (-3...3).map { neighbour($0).map { files[$0].url } } }

    /// `[general] wrap` (#118): the set's ends join in the navigation model (`NavModel.ring`), or not.
    private func joinEnds() {
        navigation.wrap(around: config.wraps ? files.count : 0,
                        behind: max(config.tuning.screenBehind, config.tuning.previewBehind))
    }

    /// How far file `i` is from file `j` of a set of `count` files: the nearer way round when the set wraps (#118).
    private func distance(_ i: Int, _ j: Int, count: Int) -> Int {
        let d = abs(i - j)
        return navigation.ring == count && count > 0 ? min(d, count - d) : d
    }

    /// Replace the browsing set (e.g. after the folder scan, a sort change or a deletion).
    /// Cached tiers, metadata and running decodes of files that survive are kept, and so are the tiers of files that
    /// leave the set, set aside within the budgets (`setAside`): a file that comes back (a filter or the picks-only view
    /// ends, an undo) is decoded already, unless it changed on disk. `settingAside` false: the files that leave will not
    /// come back (another folder or set), and what they hold is released, with whatever was set aside before and does
    /// not come back now. Another file on screen than before is a navigation to it (a jump: the velocity starts over),
    /// unless `keepingDirection`: the set changed around the user (the file on screen left it, or an undo brought one
    /// back), which is no step of theirs, so the direction of travel and the rhythm stay (`NavModel.reposition`).
    /// `heading`: the way browsing goes on from such a jump (`NavModel.navigate`), where the set alone would not tell:
    /// the first images of a tree whose subfolders are still listing go on forwards from their last one, which is no end
    /// of the set. `renamed`: files the app renamed (#125), old URL to new: each keeps the pixels and the metadata it holds
    /// under its new name, as long as it is the same version of the file. With another folder (`settingAside` false): the name
    /// its photo was opened by, whose running decodes go on too (`openedAs`). `oneOfMany`: it is a listing that others may
    /// follow at once (an import): the photos it brings next to the one on screen are decoded for a user who rests once none
    /// has for `quietMs`, so that not each is decoded as it comes.
    public func setFiles(_ files: [ImageFile], index: Int, keepingDirection: Bool = false, heading: Int? = nil,
                         settingAside: Bool = true, renamed: [URL: URL] = [:], oneOfMany: Bool = false) {
        let previous = currentFile
        let around = nearby
        let previousIndex = self.index
        if !renamed.isEmpty {
            // Before any other photo gets one of the names: that takes another rename. (One opened before its folder was
            // listed was asked for without its file ID.)
            for file in scheduler.quickLookFiles {
                let i = file.fileID == 0 ? position(of: file.url, name: file.name) : nil
                let id = i.map { self.files[$0].fileID } ?? file.fileID
                if id != 0 { leftQuickLook.insert(id) }  // unknown: it would stand for every file without one
            }
        }
        var oldFiles = self.files
        var oldSlots = self.slots
        self.files = files
        filesRevision &+= 1
        listedAt = Trace.now()
        if !renamed.isEmpty { renamedAt = (listedAt, renamedAt.last) }
        if !settingAside { openedAs = renamed }
        rebuildPosition()
        moveSelection(from: oldFiles, renamed: renamed, settingAside: settingAside)
        moveSubset(from: oldFiles, renamed: renamed, settingAside: settingAside)
        slots = [Slot](repeating: Slot(), count: files.count)
        cachedIndices.removeAll(keepingCapacity: true)
        tierBytes = [0, 0, 0]
        // Slots are moved from one array to another, never copied: a copy retains and releases every reference in it.
        // The files that leave with pixels: how far each was from the file on screen, and where (their slots stay in
        // `oldSlots` until they are set aside below, in that order).
        var leaving: [(distance: Int, i: Int)] = []
        var looks: [URL] = []
        for i in oldSlots.indices where oldSlots[i].hasState {
            var j = position(of: oldFiles[i].url, name: oldFiles[i].name)
            // Renamed: nothing has its old name now, or another file has.
            if !renamed.isEmpty, j.map({ files[$0].fileID != oldFiles[i].fileID }) ?? true {
                if let to = renamed[oldFiles[i].url] {
                    j = position(of: to, name: to.lastPathComponent)
                    oldSlots[i].lacksLook = oldSlots[i].asksForFile
                } else if oldFiles[i].fileID != 0, !oldSlots[i].hasPixels {
                    j = nil  // gone (`isGone`): what waits for it says nothing of the photo that has its name now
                }
            }
            if let j, !slots[j].hasState {
                take(&oldSlots[i], at: j, looks: &looks)
            } else if settingAside, oldSlots[i].hasPixels || oldSlots[i].hasChoice {
                leaving.append((distance(i, previousIndex, count: oldFiles.count), i))
            } else {
                release(oldSlots[i])  // removed: pixels are released
                oldSlots[i] = Slot()
            }
        }
        if !renamed.isEmpty {
            for k in setAside.indices where renamed[setAside[k].file.url] != nil {
                setAside[k].file = setAside[k].file.following(renamed)
            }
            if let url = fullRequested, let to = renamed[url] { fullRequested = to }
            if let range = switched, let to = renamed[range.url] { range.url = to }
        }
        // Files set aside before that are back: their slot again if the set lists the same file (another file ID is
        // another file under that name; the stamps are compared as for every file), else they stay set aside. The
        // entries that leave `setAside` are emptied here and taken out in one pass, which keeps the others' order, with
        // those that evictions emptied before.
        var back = 0, emptied = false
        for k in setAside.indices where setAside[k].isKept {
            guard let j = position(of: setAside[k].file.url, name: setAside[k].file.name) else {
                guard !settingAside else { continue }
                Self.count(setAside[k].slot, in: &setAsideBytes, -1)
                release(setAside[k].slot)
                setAside[k].slot = Slot()
                emptied = true
                continue
            }
            Self.count(setAside[k].slot, in: &setAsideBytes, -1)
            emptied = true
            let id = files[j].fileID
            if !slots[j].hasState, setAside[k].file.fileID == id || setAside[k].file.fileID == 0 || id == 0 {
                take(&setAside[k].slot, at: j, looks: &looks)
                back += 1
                continue
            }
            // The set held the file meanwhile (`appendFiles`: its own state is newer), or it is another file now.
            if !slots[j].hasState { stats.changedOnDisk += 1 }
            release(setAside[k].slot)
            setAside[k].slot = Slot()
        }
        if emptied || setAsideEmptied > 0 { setAside.removeAll { !$0.isKept } }
        setAsideEmptied = 0
        setAsideHead = 0
        // The newest go last, and of them the nearest to the file on screen last of all: what the next set may show
        // first is what stays longest.
        if !leaving.isEmpty {
            leaving.sort { $0.distance > $1.distance }
            setAside.reserveCapacity(setAside.count + leaving.count)
        }
        for (_, i) in leaving {
            var slot = Slot()
            swap(&slot, &oldSlots[i])
            Self.count(slot, in: &setAsideBytes)
            setAside.append(SetAside(oldFiles[i], consume slot))
        }
        look(at: looks)
        for tier in Tier.allCases { tierBytes[tier.rawValue] += setAsideBytes[tier.rawValue] }
        countSwitched(1)
        if let range = switched, let version = range.version, let j = position(of: range.url, name: range.url.lastPathComponent),
           let listed = FileStamp(files[j]), listed != version {
            resetRange()  // saved anew, by a rename over it as most editors do: its tiers show the version before
        }
        if let url = fullRequested, position(of: url, name: url.lastPathComponent) == nil { fullRequested = nil }
        recountBytes()
        if Trace.enabled, back > 0 || !leaving.isEmpty {
            Trace.log("set: \(files.count) files, \(back) back with their tiers, \(leaving.count) set aside "
                      + "(\(setAside.count) in all, \(setAsideBytes.reduce(0, +) >> 20) MB)")
        }
        // The replaced arrays go with the batch: for a large folder freeing them is a millisecond of main-thread work.
        releaser.retire(oldSlots)
        releaser.retire(oldFiles)
        oldSlots = []
        oldFiles = []
        defer { flushReleases() }
        joinEnds()
        guard !files.isEmpty else {
            self.index = 0
            resetRange()
            scheduler.submit([], visible: [])
            return
        }
        let target = min(max(index, 0), files.count - 1)
        if let previous, files[target] == previous, navigation.lastNav != 0 {
            self.index = target
            navigation.reindex(to: target)
            if nearby != around { neighboursDue = listedAt + (oneOfMany ? UInt64(config.tuning.quietMs * 1e6) : 0) }
            replan()
        } else if keepingDirection, navigation.lastNav != 0 {
            navigation.reposition(to: target, now: Trace.now())
            neighboursDue = 0
            arrive(at: target)
        } else {
            navigation.startOver()
            navigate(to: target, isRepeat: false, heading: heading)
        }
    }

    // MARK: Photos selected before (#115)

    /// So many photos that are not selected any more are worth a word, and the way back to them.
    public static let manySelected = SelectionHistory.many

    /// What is selected is about to be replaced, or to go: `selectAgain` goes back to it. Returns how many that leads to, when
    /// they are `manySelected`.
    @discardableResult
    public func rememberSelection() -> Int? {
        defer { freeHistory() }
        return selectionHistory.remember(selection)
    }

    /// What `selectAgain` did.
    public enum SelectedAgain: Equatable {
        /// `count` photos of the `of` there were are selected; `changed` of the others are other versions of their files now. The
        /// next call selects `next` others (nil: there is nothing else).
        case selected(count: Int, of: Int, changed: Int, next: Int?)
        /// Nothing, or nothing else than what is selected now.
        case nothingBefore
        /// The set has none of the photos that were selected before and are not now, or other versions of some.
        case noneHere(changed: Bool)
    }

    /// Select the photos selected before, in place of what is: the newest others first, with the next call those before them,
    /// and round again. Only those of them that the set has, as they were (`selection`); with none, nothing changes.
    public func selectAgain() -> SelectedAgain {
        defer { freeHistory() }
        let (again, photos) = selectionHistory.again(selection, among: files.count, whereIs)
        if let photos { setSelection(photos) }
        return again
    }

    /// The mouse was pressed on the photos, before it changes what is selected; false: what was selected then is not asked for any
    /// more.
    public func pressSelection(_ isPressed: Bool = true) {
        selectionHistory.press(isPressed ? selection : nil)
        freeHistory()
    }

    /// Select what was selected as the mouse was pressed, those that the set still has. False when nothing was.
    @discardableResult
    public func selectPressed() -> Bool {
        guard let photos = selectionHistory.atPress(among: files.count, whereIs) else { return false }
        setSelection(photos)
        return !photos.isEmpty
    }

    /// The mouse has made another selection of the one it was pressed on: `selectAgain` goes back to that. `replaces`: in its
    /// place, not on top of it. Returns how many that leads to, when so many are others now.
    public func rememberPressed(replaces: Bool) -> Int? {
        defer { freeHistory() }
        return selectionHistory.rememberPress(selection, replaces: replaces, among: files.count, whereIs)
    }

    /// `PhotoSelection.extend(to:)`, after `begin(at:)` when `anchor` is not nil. When it adds many photos to many, or takes many
    /// back, `selectAgain` goes back to them: returns how many that leads to, once.
    public func extendSelection(to photo: Int, from anchor: Int? = nil) -> Int? {
        selectionHistory.extends(selection, begins: anchor != nil)
        selectionChange = .extension
        if let anchor { selection.begin(at: anchor) }
        selection.extend(to: photo)
        selectionChange = .user
        defer { freeHistory() }
        return selectionHistory.extended(selection, among: files.count, whereIs)
    }

    /// Photos selected left the set as it changed, and are in it now: they are selected again, unless somebody has changed the
    /// selection since. Returns how many are not, of those that were.
    @discardableResult
    public func selectWhatLeft() -> Int {
        guard let (photos, count) = selectionHistory.back(among: files.count, whereIs) else { return 0 }
        setSelection(photos)
        return count - photos.count
    }

    /// Nothing is selected, nor was anything before: another folder opens.
    public func forgetSelections() {
        ownVersions.clear()
        guard !selectionHistory.isIdle || !selection.isIdle else { return }
        selectionHistory.forget()
        setSelection(PhotoSelection(size: files.count))
        freeHistory()
    }

    /// How many photos have left the selection, since somebody last changed it, as their files are other versions now.
    public var deselectedAsChanged: Int { selectionHistory.left?.changed ?? 0 }

    /// The selection becomes `photos`, which the history knows of.
    private func setSelection(_ photos: PhotoSelection) {
        selectionChange = .own
        selection = photos
        selectionChange = .user
    }

    /// What the history let go of, freed off the main thread.
    private func freeHistory() {
        let dropped = selectionHistory.takeDropped()
        guard !dropped.isEmpty else { return }
        releaser.retire(dropped)
        flushReleases()
    }

    /// Where the set has `photo`, and whether that is it: listed as it was, or another version of it that the app knows.
    private func whereIs(_ photo: ImageFile) -> (place: Int, isSame: Bool)? {
        guard let i = position(of: photo.url, name: photo.name) else { return nil }
        guard let stamp = FileStamp(files[i]), let was = FileStamp(photo), ownVersions.isSame(was, stamp) else { return (i, false) }
        // A pair's RAW: gone, or the one it was.
        let raw = files[i].companions.first(where: ImageFile.isRAW)
        return (i, raw == nil || raw == photo.companions.first(where: ImageFile.isRAW))
    }

    /// `setFiles`: the selection, made in the set `old`, goes along to `files`, unless this is another folder or set.
    private func moveSelection(from old: [ImageFile], renamed: [URL: URL], settingAside: Bool) {
        let before = selection
        var changed = 0
        selectionChange = .own
        defer {
            selectionChange = .user
            selectionHistory.replaced(old, renamed: renamed, before, gone: before.count - selection.count, changed: changed)
        }
        guard settingAside else { return selection = PhotoSelection(size: files.count) }
        // Made only where many selected photos with companions meet renames: the URLs as strings, old to new, and the old ones
        // without their endings. They take as long as asking for the RAWs of one photo in 40 by their URLs.
        let isFew = selection.count * 40 < renamed.count
        lazy var renames = Dictionary(renamed.map { ($0.absoluteString, $1.absoluteString) }, uniquingKeysWith: { a, _ in a })
        lazy var stems = Set(renamed.keys.map { FolderScanner.stem($0.absoluteString) })
        var shift = 0
        selection.moved(count: files.count) { i in
            let photo = old[i]
            // Whether `files[j]`, listed by the name the photo had or was given, is the photo for sure (`selection`). Among
            // renames names have changed hands, so that only the file IDs say whose one is.
            func isThere(_ j: Int) -> Bool {
                guard let stamp = FileStamp(files[j]), let was = FileStamp(photo), ownVersions.isSame(was, stamp),
                      renamed.isEmpty || files[j].fileID != 0 && photo.fileID != 0 else { return false }
                // The RAW of a pair: gone, or the one it was. Nearly always nothing of the pair's name was renamed.
                let companions = files[j].companions
                if companions.isEmpty { return true }
                if companions == photo.companions,
                   renamed.isEmpty || !isFew && !stems.contains(FolderScanner.stem(photo.url.absoluteString)) { return true }
                guard let raw = companions.first(where: ImageFile.isRAW) else { return true }
                guard let was = photo.companions.first(where: ImageFile.isRAW) else { return false }
                if renamed.isEmpty { return raw == was }
                if isFew { return files[j].pairedRAW == photo.pairedRAW.map { renamed[$0] ?? $0 } }
                let from = Self.url(ofRAW: was, pairedWith: photo)
                return Self.url(ofRAW: raw, pairedWith: files[j]) == renames[from] ?? from
            }
            // Most photos stay together: as many places on as the one before. A lookup costs twice as much.
            let next = i + shift
            if files.indices.contains(next), isThere(next),
               files[next].url == photo.url || files[next].url == renamed[photo.url] { return next }
            var place = position(of: photo.url, name: photo.name)
            if place.map(isThere) != true, let to = renamed[photo.url] {
                place = position(of: to, name: to.lastPathComponent)
            }
            guard let place else { return nil }
            guard isThere(place) else {
                if before.contains(i) { changed += 1 }
                return nil
            }
            shift = place - i
            return place
        }
    }

    // MARK: Some photos and no others (#115)

    /// The steps go through `photos` and no others from now on, which the files ahead are decoded for; nil: through all of the
    /// set again. The caller goes to one of them, if the one on screen is not.
    public func stepOnly(among photos: PhotoSelection?) {
        guard photos != nil || subset != nil else { return }
        subset = photos.map(PhotoSubset.init)
        subsetRevision &+= 1
        scheduleReplan()
    }

    /// `setFiles`: the subset goes along to `files`, unless this is another folder or set.
    private func moveSubset(from old: [ImageFile], renamed: [URL: URL], settingAside: Bool) {
        guard subset != nil else { return }
        guard settingAside else { return subset = nil }
        var shift = 0
        subset?.moved(from: old, to: files, renamed: renamed) { photo, i in
            // Most photos stay together: as many places on as the one before. A lookup costs twice as much.
            if renamed.isEmpty, let i, files.indices.contains(i + shift), files[i + shift].url == photo.url { return i + shift }
            let place = place(of: photo, renamed: renamed)
            if let place, let i { shift = place - i }
            return place
        }
    }

    /// Where the file of a photo listed before is now, by its name, whatever version of it that is. Among files `renamed` names have
    /// changed hands: where its name is another file's now, or nobody's, it has the one it was given.
    private func place(of photo: ImageFile, renamed: [URL: URL]) -> Int? {
        let there = position(of: photo.url, name: photo.name)
        guard let to = renamed[photo.url], there.map({ files[$0].fileID != photo.fileID }) ?? true else { return there }
        return position(of: to, name: to.lastPathComponent)
    }

    /// The URL of the RAW `raw` as a string: that of the JPEG it is paired with, which has the same name stem, with the RAW's
    /// ending. `ImageFile.pairedRAW` takes several times as long.
    private static func url(ofRAW raw: String, pairedWith jpeg: ImageFile) -> String {
        String(FolderScanner.stem(jpeg.url.absoluteString) + raw[FolderScanner.stem(raw).endIndex...])
    }

    /// The same browsing set in another order: `files[k]` becomes the file at `order[k]` before, and the file on screen
    /// stays on screen at its new place (no navigation). `order` must name every position once; anything else changes
    /// nothing and returns false. Every slot moves with its file (tiers, metadata, running decodes; nothing is checked
    /// against a listing, since no file changed), the lookup keeps its names and only their positions change: nothing is
    /// hashed again. The slideshow's shuffle and its way back (#123), where `setFiles` of the same files would hash every
    /// name and look every slot up (5,000 files: 3–4 ms on a performance core). The plan follows at once, unless
    /// `replans` is false: the caller navigates next, which plans.
    @discardableResult
    public func permute(_ order: [Int], replans: Bool = true) -> Bool {
        let n = files.count
        guard order.count == n else { return false }
        guard n > 0 else { return true }
        // Where each file goes: one walk, which also checks that `order` names each position once.
        var inverse = [Int](repeating: -1, count: n)
        for (k, i) in order.enumerated() {
            guard i >= 0, i < n, inverse[i] < 0 else { return false }
            inverse[i] = k
        }
        let oldFiles = files
        files = order.map { oldFiles[$0] }
        filesRevision &+= 1
        // Slots are swapped in place along the permutation's cycles: never copied (a copy retains and releases every
        // reference in it), nothing allocated. Position `k` takes the slot at `order[k]`.
        var placed = [Bool](repeating: false, count: n)
        slots.withUnsafeMutableBufferPointer { slots in
            for start in 0..<n where !placed[start] {
                var k = start
                while true {
                    placed[k] = true
                    let j = order[k]
                    if j == start { break }
                    slots.swapAt(k, j)
                    k = j
                }
            }
        }
        if !cachedIndices.isEmpty {
            var cached = Set<Int>(minimumCapacity: cachedIndices.count)
            for j in cachedIndices { cached.insert(inverse[j]) }
            cachedIndices = cached
        }
        // The lookup's names stay where they are in its table (`mapValues` hashes nothing): only their positions change.
        if removedPositions.isEmpty {
            positionByName = positionByName.mapValues { inverse[$0] }
            if !earlierOfName.isEmpty {
                var earlier = [Int32](repeating: -1, count: n)
                for (p, e) in earlierOfName.enumerated() where e >= 0 { earlier[inverse[p]] = Int32(inverse[Int(e)]) }
                earlierOfName = earlier
            }
        } else {
            rebuildPosition()  // files taken out in place meanwhile: the lookup counts positions, not places
        }
        selectionHistory.replaced(oldFiles, selection, gone: 0, changed: 0)
        selectionChange = .own
        selection.moved(count: n) { inverse[$0] }
        selectionChange = .user
        subset?.permuted { inverse[$0] }
        releaser.retire(oldFiles)
        defer { flushReleases() }
        index = inverse[min(max(index, 0), n - 1)]
        navigation.reindex(to: index)
        neighboursDue = Trace.now()
        if replans { replan() }
        return true
    }

    /// Add the bytes of `slot`'s tiers to `bytes`, per tier, times `sign` (−1 takes them off), field by field: a copy of
    /// the whole slot would retain and release every reference in it.
    private static func count(_ slot: Slot, in bytes: inout [Int], _ sign: Int = 1) {
        if let image = slot.preview { bytes[Tier.preview.rawValue] += sign * image.pixels.allocatedBytes }
        if let image = slot.screen { bytes[Tier.screen.rawValue] += sign * image.pixels.allocatedBytes }
        if let image = slot.full { bytes[Tier.full.rawValue] += sign * image.pixels.allocatedBytes }
    }

    /// `setFiles`: move `source`, the slot of a file of the set before or set aside, to `j` in the new set (it is left
    /// empty); its tiers are dropped if the listing says the file changed since they were decoded.
    private func take(_ source: inout Slot, at j: Int, looks: inout [URL]) {
        var slot = Slot()
        swap(&slot, &source)
        if let listed = FileStamp(files[j]) {
            if let decoded = slot.stamp, decoded != listed {
                release(slot)
                slot = Slot()  // changed on disk: decode again
                stats.changedOnDisk += 1
            } else if slot.stamp == nil, slot.hasPixels {
                slot.stamp = listed  // decoded where `stat` failed: the listing is all there is
            }
        }
        // It is looked at again now, so that a partial decode goes once the file is quiet, and tiers deferred until then, or not
        // decoded for want of a file, are planned. (All in one go: a folder just copied has hundreds that wait.)
        if slot.lacksLook {
            slot.lacksLook = false
            looks.append(files[j].url)
        }
        if slot.hasPixels {
            cachedIndices.insert(j)
            Self.count(slot, in: &tierBytes)
        }
        slots[j] = consume slot
    }

    /// Take the file at `i` out of the browsing set in place, as the user moves on from a photo that left a filtered
    /// set: the other files keep their tiers, metadata and running decodes, and the file on screen stays on screen (one
    /// place lower when it came after `i`). The files and slots after `i` move down one place (memory moves), and so do
    /// the cached indices; the lookup notes the position that left (`removedPositions`) and takes it out of its name's
    /// chain, and nothing else is hashed or checked again. `setFiles` of the set without it would rebuild the lookup and check every slot that has state
    /// against the listing: ~1 ms for 4,401 files on a swept pipeline. The removed file's tiers are set aside, the
    /// last to go of them (the filter may end on the photo next to it), and the plan follows in the next turn. Not for
    /// the file on screen.
    public func removeFile(at i: Int) {
        guard files.indices.contains(i), i != index else { return }
        let file = files.remove(at: i)
        let slot = slots.remove(at: i)
        filesRevision &+= 1
        selectionHistory.removed(file, at: i, selection.contains(i) ? selection : nil)
        selectionChange = .own
        selection.removed(at: i)
        selectionChange = .user
        subset?.removed(file, at: i)
        // Its position leaves the lookup and its name's chain (a name other folders share: a few positions compared).
        if !unlink(file, at: i) { rebuildPosition() }
        if !cachedIndices.isEmpty {
            var cached = Set<Int>(minimumCapacity: cachedIndices.count)
            for j in cachedIndices where j != i { cached.insert(j > i ? j - 1 : j) }
            cachedIndices = cached
        }
        // Its bytes stay counted, as set aside.
        if slot.hasPixels || slot.hasChoice {
            Self.count(slot, in: &setAsideBytes)
            setAside.append(SetAside(file, slot))
        }
        if fullRequested == file.url { fullRequested = nil }
        rechecks[file.url] = nil
        if i < index { index -= 1 }
        navigation.reindex(to: index)
        joinEnds()
        scheduleReplan()
    }

    /// Add `added` at the end of the browsing set: the folders of a tree as they are listed (#120). O(added): the files
    /// already there keep their places, slots and decodes, the file on screen stays, and nothing is copied when the set
    /// has no other owner. The plan follows in a main-queue turn (the new files may be the next ones).
    public func appendFiles(_ added: [ImageFile]) {
        guard !added.isEmpty else { return }
        guard !files.isEmpty else { return setFiles(added, index: 0) }
        let start = files.count
        files.append(contentsOf: added)
        filesRevision &+= 1
        selectionHistory.appended(added.count)
        selectionChange = .own
        selection.appended(added.count)
        selectionChange = .user
        subset?.appended(added.count)
        joinEnds()
        // Their stamps are this listing's: a decode or a `stat` from before it is older.
        var slot = Slot()
        slot.stampedAt = Trace.now()
        slots.append(contentsOf: repeatElement(slot, count: added.count))
        // A lookup that files left in place (`removeFile`) counts positions, not places: built again. A filtered set is
        // never appended to, and a tree is appended to before any filter can be on.
        guard removedPositions.isEmpty else {
            rebuildPosition()
            return scheduleReplan()
        }
        // Sized once for the batch (a dictionary that grows hashes every name again at each doubling), one hash per
        // name, as `rebuildPosition`.
        positionByName.reserveCapacity(positionByName.count + added.count)
        if !earlierOfName.isEmpty { earlierOfName.append(contentsOf: repeatElement(-1, count: added.count)) }
        for (offset, file) in added.enumerated() {
            let i = start + offset
            if let earlier = positionByName.updateValue(i, forKey: file.name) { chain(i, to: earlier) }
        }
        scheduleReplan()
    }

    /// The user moved to `index`. `isRepeat` is true for key auto-repeat (skimming); `heading` is the way Home, End or
    /// a jump moves; `acrossEnd`: next or previous went round the end of a set that wraps (`NavModel.navigate`).
    public func navigate(to index: Int, isRepeat: Bool, heading: Int? = nil, acrossEnd: Bool = false) {
        guard !files.isEmpty else { return }
        let target = min(max(index, 0), files.count - 1)
        let steps = subset?.steps(from: self.index, to: target)
        // A jump to the last photo goes on backwards (`NavModel.navigate`): of a subset too.
        let isLast = steps.map { abs($0) > 1 } == true && subset?.photo(at: (subset?.count ?? 0) - 1) == target
        navigation.navigate(to: target, now: Trace.now(), count: files.count, isRepeat: isRepeat,
                            heading: heading ?? (isLast ? -1 : nil),
                            acrossEnd: acrossEnd && navigation.ring == files.count, steps: steps)
        arrive(at: target)
    }

    /// The cursor moved to `target` (a navigation, or a set change that put another file on screen): it becomes the
    /// current file, counted as a prefetch hit or miss, and the plan follows.
    private func arrive(at target: Int) {
        if files[target].url != currentFile?.url { fullRequested = nil }
        if let range = switched, range.url != files[target].url { resetRange() }
        self.index = target
        neighboursDue = 0
        // Rewritten in place since it was decoded? That raises no directory event: `stat` it on arrival (off-main).
        if slots[target].hasDecoded { scheduleRecheck(files[target].url, afterMs: 0) }
        if isCached(target, .screen) {
            stats.hits += 1
        } else {
            stats.misses += 1
            if isCached(target, .preview) { stats.previewHits += 1 }
        }
        replan()
    }

    /// The view needs more than the screen tier (zoom beyond fit) for the current image: decode `.full` next, ahead of
    /// all prefetch. Ignored until the screen tier is cached (a preview on screen always "wants" more pixels; the view
    /// asks again when the screen tier is shown).
    public func requestFullResolution() {
        if let range = switched {
            if !range.wantsFull {
                range.wantsFull = true
                replan()
            }
            if range.best != nil { return }  // what is on screen: the slot's full tier would not show
        }
        guard let file = currentFile, isCached(index, .screen), !isCached(index, .full), fullRequested != file.url else { return }
        fullRequested = file.url
        replan()
    }

    /// Compare mode (#104): `files` are on screen beside the current file. Their screen tiers decode as the current
    /// file's does, right after it (visible: the reserved lane may take them, and prefetch waits for them), and every
    /// tier of theirs is kept like the current file's (`pinnedFiles`). With `full` (the view shows more detail than a
    /// screen tier holds) their full tiers decode too, after the current file's, as many as `fullBudget` holds with it:
    /// pinned tiers are never evicted, so the budget bounds them. A camera RAW's full tier is its full-size JPEG first, as
    /// for the current file (#97). Empty: compare mode is over. Unchanged: nothing is planned. `replans` false: the
    /// navigation that follows in this turn plans them (a step in compare mode plans once, not twice).
    public func setCompared(_ files: [ImageFile], full: Bool, replans: Bool = true) {
        let wantsFull = full && !files.isEmpty
        guard files != comparedFiles || wantsFull != comparedWantsFull else { return }
        for file in files where !comparedFiles.contains(file) {
            // As a photo that is navigated to (`arrive`).
            if let j = position(of: file.url, name: file.name), slots[j].asksForFile { scheduleRecheck(file.url, afterMs: 0) }
        }
        comparedFiles = files
        comparedWantsFull = wantsFull
        guard replans else { return }
        resolveCompared()
        replan()
    }

    /// The compared files' full tiers are wanted (`setCompared`).
    public var comparesFull: Bool { comparedWantsFull }

    /// The compared files' positions now (a few lookups by name).
    private func resolveCompared() {
        guard !comparedFiles.isEmpty else { return comparedIndices.removeAll() }
        comparedIndices = comparedFiles.compactMap { position(of: $0.url, name: $0.name) }.filter { $0 != index }
    }

    /// Of the compared files, those whose full tier is planned: in their order, while the full tiers of the current
    /// file and of these fit `fullBudget` together (a file's size is known once its first tier decoded). None while a
    /// memory-pressure warning holds.
    private func comparedFullIndices(now: UInt64) -> [Int] {
        guard comparedWantsFull, now >= pressureUntil else { return [] }
        func bytes(_ j: Int) -> Int? { slots[j].info.map { $0.pixelWidth * $0.pixelHeight * 4 } }
        var room = budget(.full) - (isCached(index, .full) || fullRequested == files[index].url ? bytes(index) ?? 0 : 0)
        var planned: [Int] = []
        for j in comparedIndices {
            guard let size = bytes(j) else { continue }
            guard size <= room else { break }
            room -= size
            if !isCached(j, .full) { planned.append(j) }
        }
        return planned
    }

    /// Whether a camera RAW's full tier comes from its RAW data: the file's own switch (`setDecodesRAW`), else
    /// `PipelineConfig.embeddedJPEG` off. Only a RAW that holds a full-size JPEG has a choice (`RAWSource`). The JPEG
    /// entry of a RAW+JPEG pair (#107): its full tier is its RAW's decode, only once its switch asks for it.
    public func decodesRAW(_ file: ImageFile) -> Bool {
        guard let i = slotIndex(of: file) else { return file.pairedRAW == nil && !config.embeddedJPEG }
        return files[i].pairedRAW != nil ? slots[i].pairRAW == true : wantsRAW(i)
    }

    /// `decodesRAW` of any photo, also of one that a filter leaves out, for a job that asks for many of them on a thread of its own.
    public struct RAWChoices: Sendable {
        fileprivate var chosen: [ImageFile: (fileID: UInt64, raw: Bool?, pairRAW: Bool?)] = [:]
        fileprivate let decodesRAWs: Bool

        public func decodesRAW(_ file: ImageFile) -> Bool {
            var choice = chosen[file]
            if let own = choice, own.fileID != file.fileID, own.fileID != 0, file.fileID != 0 { choice = nil }  // another file's
            return file.pairedRAW != nil ? choice?.pairRAW == true : choice?.raw ?? decodesRAWs
        }
    }

    /// The choices as they are now: one look at each slot, for the few that have one.
    public var rawChoices: RAWChoices {
        var choices = RAWChoices(decodesRAWs: !config.embeddedJPEG)
        func add(_ file: ImageFile, _ slot: Slot) { choices.chosen[file] = (file.fileID, slot.raw, slot.pairRAW) }
        for k in setAside.indices where setAside[k].slot.hasChoice { add(setAside[k].file, setAside[k].slot) }
        for i in slots.indices where slots[i].hasChoice { add(files[i], slots[i]) }
        return choices
    }

    /// `file` (a camera RAW) holds no full-size JPEG, as far as its tiers decoded so far tell (`RAWSource.rawOnly`: no
    /// JPEG in it covers even its screen tier, or its full tier): its full tier is its RAW decode either way, and
    /// `setDecodesRAW` would change nothing.
    public func holdsNoFullSizeJPEG(_ file: ImageFile) -> Bool {
        slotIndex(of: file).map { slots[$0].fullSizeJPEG == false } ?? false
    }

    /// Switch the full tier of `file` (a camera RAW) to its RAW decode (`raw`) or to its full-size JPEG, whatever
    /// `PipelineConfig.embeddedJPEG` says, while the file stays as it is (`view.raw`). The JPEG entry of a RAW+JPEG pair
    /// (#107) switches between its RAW's decode and its own pixels the same way: the entry stays the JPEG (its tags, its
    /// moves), only the full tier comes from the RAW. The image on screen gets that full tier now (`now`), at any zoom:
    /// it is decoded next, and the tier shown stays until it lands; else when the view asks for full resolution. A full
    /// tier of the other kind that lands later is dropped.
    public func setDecodesRAW(_ raw: Bool, for file: ImageFile, now: Bool = true) {
        guard let i = slotIndex(of: file) else { return }
        if files[i].pairedRAW != nil {
            slots[i].pairRAW = raw
            slots[i].failed &= ~(1 << Tier.full.rawValue)  // a RAW that failed leaves the JPEG's full tier free, and back
        } else {
            slots[i].raw = raw
        }
        guard now, i == index else { return }
        fullRequested = file.url
        replan()
    }

    // MARK: One photo in the other dynamic range (#130)

    /// Decode the current file again in HDR (`hdr`) or in SDR, whatever `[decode] hdr` says, which every other decode
    /// follows as before. The choice travels with the decode's key. Its tiers come through `onDecoded` once they are ready
    /// (`best(for:)` until then: the ones it has), the screen tier, or with `full` (the view shows more detail than that one
    /// holds) the full one at once: a screen tier would blur what is on screen. They end, and free their memory, with
    /// `resetRange()`, when another file becomes the current one, and when this one changes on disk (before the first of them
    /// is there, the new version's come instead). A tier that cannot be decoded in that range ends it too, and `onFailed`
    /// says so (`RangeUnavailable`).
    public func switchRange(toHDR hdr: Bool, full: Bool) {
        guard let file = currentFile else { return }
        resetRange()
        switched = SwitchedRange(url: file.url, hdr: hdr, wantsFull: full)
        replan()
    }

    /// The range the current file was switched to (`switchRange`): HDR (true) or SDR; nil: as `[decode] hdr` says.
    public var switchedToHDR: Bool? { switched?.hdr }

    /// `image` is a tier of the current file in the range it was switched to.
    public func isSwitched(_ image: DecodedImage?) -> Bool {
        guard let switched, let image else { return false }
        return image.pixels === switched.full?.pixels || image.pixels === switched.screen?.pixels
    }

    /// The current file in the range of every photo again: `best(for:)` is its tier of that range, decoded already.
    public func resetRange() {
        guard let range = switched else { return }
        countSwitched(-1)
        switched = nil
        releaser.add(range.screen)
        releaser.add(range.full)
        (range.screen, range.full) = (nil, nil)  // the releaser's are the last references, off the main thread
        recountBytes()
        flushReleases()
        scheduleReplan()  // a decode of it still queued goes
    }

    /// Take the bytes of the switched range's tiers into those cached (`sign` 1), or out of them (−1).
    private func countSwitched(_ sign: Int) {
        guard let switched else { return }
        tierBytes[Tier.screen.rawValue] += sign * (switched.screen?.pixels.allocatedBytes ?? 0)
        tierBytes[Tier.full.rawValue] += sign * (switched.full?.pixels.allocatedBytes ?? 0)
    }

    /// The decode the switched range waits for, if any: once the file's own sharp tier is there (or cannot come), which
    /// the way back shows, and the file is not being written.
    private func switchedJob() -> DecodeJob? {
        guard let switched, !awaitsSharp(index), slots[index].deferred == 0 else { return nil }
        // A screen tier that is the whole image, below twice the screen's size, is the one decode either way. The photo's own
        // tells, until one in this range came: it may have been decoded for another screen, as when a display is unplugged.
        let isWhole = switched.screenIsWhole ?? (slots[index].screen.map(Self.isFullResolution) == true)
        let tier = switched.wantsFull && !isWhole ? Tier.full : .screen
        guard switched.full == nil, tier == .full || switched.screen == nil else { return nil }
        let info = slots[index].info
        let target = tier == .full ? info.map { max($0.pixelWidth, $0.pixelHeight) } : nil
        // HDR is one core's work for most of a second (24 MP), and goes on when the user steps on meanwhile: not in the place
        // of one of the two hardware engines, which the next photos need.
        return DecodeJob(key: JobKey(url: files[index].url, tier: tier, hdr: switched.hdr), file: files[index], prio: -2,
                         kind: .visible, lane: switched.hdr ? .general : lane(index, tier),
                         targetLongSide: target ?? config.screenLongSide, estimateMs: estimate(index, tier), info: info)
    }

    /// A decode of `file` in the range `hdr` landed, of the version of the file its slot has.
    private func handleSwitched(_ outcome: DecodeOutcome, hdr: Bool, file: ImageFile) {
        let tier = outcome.job.key.tier
        // Another photo is on screen, or this one is as every photo again; or its full tier came first.
        guard let range = switched, range.url == file.url, range.hdr == hdr, range.full == nil,
              tier == .full || range.screen == nil else {
            stats.wasted += 1
            return
        }
        if tier == .screen, case .success(let image) = outcome.result { range.screenIsWhole = Self.isFullResolution(image) }
        switch outcome.result {
        case .success(let image)
            where tier == .screen && range.wantsFull && isCached(index, .full) && !Self.isFullResolution(image):
            // The view was zoomed in meanwhile: it would take the place of the photo's own full tier, and blur the picture,
            // until the full tier in this range is there.
            stats.wasted += 1
        case .success(let image):
            stats.decodes += 1
            countSwitched(-1)
            if tier == .full {
                releaser.add(range.screen)
                range.screen = nil
                range.full = image
                // What the way back shows at this zoom, if the view was at a lower one when the photo was switched.
                if !isCached(index, .full) { fullRequested = file.url }
            } else {
                range.screen = image
            }
            range.version = FileStamp(file)
            countSwitched(1)
            enforceBudgets()
            onDecoded?(file, image)
        case .failure(let error):
            stats.failures += 1
            Trace.log("decode failed \(file.name) tier=\(tier) \(hdr ? "HDR" : "SDR"): \(error)")
            // A full tier too: the view is zoomed in, where the photo's own is sharp and the screen tier left would not be.
            resetRange()
            onFailed?(file, RangeUnavailable(hdr: hdr))
        }
    }

    /// Launch fast path: block the main thread for at most `timeout` until a tier of the current file is decoded and
    /// deliver it (with every other finished decode) synchronously through `onDecoded`, instead of waiting for a
    /// main-queue turn (during `NSApplication.finishLaunching` that turn comes ~70 ms late). Returns true when the
    /// current file has pixels; false on timeout, failure or an empty set.
    @discardableResult
    public func waitForCurrent(timeout: TimeInterval) -> Bool {
        guard let file = currentFile else { return false }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            drainInbox()
            guard let i = slotIndex(of: file), currentFile == file else { return false }
            if slots[i].hasPixels { return true }
            if (slots[i].failed | slots[i].deferred) & (1 << Tier.screen.rawValue) != 0 { return false }
            guard inbox.wait(until: deadline) else { return slots[i].hasPixels }
        }
    }

    /// Best tier decoded so far for `file`.
    public func best(for file: ImageFile) -> DecodedImage? {
        guard let i = slotIndex(of: file) else { return nil }
        if let range = switched, i == index, let best = range.best { return best }
        return slots[i].full ?? slots[i].screen ?? slots[i].preview
    }

    /// The best tier of every file that has pixels, set aside or not, found from the cached slots (a few dozen) and the
    /// entries set aside (a few hundred at most), not by looking up every file of the set (3,000 files: 2.5 ms).
    public var cachedBest: [DecodedImage] {
        cachedIndices.compactMap { slots[$0].full ?? slots[$0].screen ?? slots[$0].preview }
            + setAside.compactMap { $0.slot.full ?? $0.slot.screen ?? $0.slot.preview }
    }

    /// Metadata of `file`, probed with its first decode (nil until that decode is delivered).
    public func info(for file: ImageFile) -> ImageInfo? {
        guard let i = slotIndex(of: file) else { return nil }
        return slots[i].info
    }

    public func updateConfig(_ config: PipelineConfig) {
        self.config = config
        joinEnds()
        enforceBudgets()
        flushReleases()
        scheduleReplan()
    }

    /// A decoder setting changed what some tiers look like (`[decode] hdr`): drop every cached tier for which
    /// `stale(info, tier)` holds and decode it again, the visible image first. Decodes of such tiers that began
    /// before this call deliver the old rendition: their results are dropped when they land.
    public func redecode(where stale: @escaping (ImageInfo, Tier) -> Bool) {
        staleRendition = (Trace.now(), stale)
        for j in Array(cachedIndices) {
            guard let info = slots[j].info else { continue }
            for tier in Tier.allCases {
                guard let image = slots[j][tier], stale(info, tier) else { continue }
                tierBytes[tier.rawValue] -= image.pixels.allocatedBytes
                releaser.add(image)
                slots[j][tier] = nil
            }
            if !slots[j].hasPixels { cachedIndices.remove(j) }
        }
        // Set aside too: they would come back in the old rendition.
        for k in setAside.indices where setAside[k].slot.hasPixels {
            guard let info = setAside[k].slot.info else { continue }
            for tier in Tier.allCases {
                guard let image = setAside[k].slot[tier], stale(info, tier) else { continue }
                tierBytes[tier.rawValue] -= image.pixels.allocatedBytes
                setAsideBytes[tier.rawValue] -= image.pixels.allocatedBytes
                releaser.add(image)
                setAside[k].slot[tier] = nil
            }
            if !setAside[k].slot.hasPixels { setAsideEmptied += 1 }
        }
        compactSetAside()
        recountBytes()
        // The view asks again once the new sharp tier is on screen. A full tier the change leaves alone stays requested
        // (a queued decode of it would otherwise be dropped, and nothing would ask again).
        if fullRequested != nil || switched != nil, slots.indices.contains(index), let info = slots[index].info,
           stale(info, .full) {
            fullRequested = nil
            resetRange()
        }
        flushReleases()
        replan()
    }

    /// Trim the cache. `.warning`: drop full resolution of other images, keep screen tiers within ±4 and previews
    /// within ±128 (round the ends of a set that wraps, #118; in the order the steps go in, `browsingOrder`), pause the
    /// sweeps and halve the budgets for 60 s (`pressureHold`; its end plans again). `.critical`: keep only
    /// the current image's sharp tiers and previews within ±32. Either drops all pixels set aside.
    public func handleMemoryPressure(critical: Bool) {
        for k in setAside.indices {
            release(setAside[k].slot)
            for tier in Tier.allCases { setAside[k].slot[tier] = nil }
        }
        for tier in Tier.allCases { tierBytes[tier.rawValue] -= setAsideBytes[tier.rawValue] }
        setAside.removeAll { !$0.isKept }
        setAsideBytes = [0, 0, 0]
        setAsideEmptied = 0
        setAsideHead = 0
        resolveCompared()
        let order = order, partner = navigation.abPartner(in: order)
        let now = Trace.now()
        pressureUntil = now + pressureHold
        renewLetGo(order)
        for i in Array(cachedIndices) {
            let distance = order?.steps(from: index, to: i).map(abs) ?? self.distance(i, index, count: files.count)
            // A compared file's tiers stay with the current file's: its pane holds them anyway.
            let current = i == index || comparedIndices.contains(i)
            for tier in Tier.allCases where slots[i][tier] != nil {
                let keep: Bool
                switch (critical, tier) {
                case (true, .preview): keep = distance <= 32
                case (true, _): keep = current
                case (false, .preview): keep = distance <= 128
                case (false, .screen): keep = distance <= 4 || i == partner || current
                case (false, .full): keep = current
                }
                if !keep { letGo(i, tier, order, now: now) }  // at rest it is not taken again at once
            }
        }
        enforceBudgets()
        flushReleases(drainPool: true)
        Trace.log("memory pressure \(critical ? "critical" : "warning"): cached \(stats.cachedBytes >> 20) MB")
        scheduleReplan()
    }

    // MARK: Introspection (tests, bench, HUD)

    /// The smallest tier of `file` (as listed) the cache holds that has `longSide` pixels along its long side, else the
    /// largest: a preview, or a screen tier (the image on screen and its prefetched neighbours have one). The image list
    /// draws its thumbnail from it, without reading or decoding the file. Nil while the tiers are of another version of the
    /// file (one written in place keeps its old tiers until it is quiet). `position`: where the file was in `files` when it
    /// was listed; it is hardly ever elsewhere since, and many folders may have a file of its name to look through.
    public func tier(for file: ImageFile, at position: Int? = nil, atLeast longSide: Int) -> DecodedImage? {
        guard let i = slotIndex(of: file, at: position) else { return nil }
        if let decoded = slots[i].stamp, let listed = FileStamp(file), decoded != listed { return nil }
        func covers(_ tier: DecodedImage?) -> Bool { tier.map { max($0.pixels.width, $0.pixels.height) >= longSide } ?? false }
        if covers(slots[i].preview) { return slots[i].preview }
        if covers(slots[i].screen) { return slots[i].screen }
        return slots[i].full ?? slots[i].screen ?? slots[i].preview
    }

    /// The tier of `file` (as listed) its faces are looked for in (`FaceIndex`, #105): its screen tier, else its full
    /// resolution (an image no larger than the screen has no other); nil while it has neither, and while they are of
    /// another version of the file.
    public func faceTier(for file: ImageFile) -> DecodedImage? {
        guard let i = slotIndex(of: file) else { return nil }
        if let decoded = slots[i].stamp, let listed = FileStamp(file), decoded != listed { return nil }
        return slots[i].screen ?? slots[i].full
    }

    /// A sharp tier (screen or full resolution) of `file` is still to come: none is cached, and its screen tier neither
    /// failed nor waits for the file to stop changing. False once the screen tier failed while a preview decoded (the
    /// preview then stays on screen), and for a file outside the browsing set.
    public func awaitsSharpTier(_ file: ImageFile) -> Bool {
        guard let i = slotIndex(of: file) else { return false }
        return awaitsSharp(i)
    }

    private func awaitsSharp(_ i: Int) -> Bool {
        guard slots.indices.contains(i) else { return false }
        let screen: UInt8 = 1 << Tier.screen.rawValue
        return !isCached(i, .screen) && (slots[i].failed | slots[i].deferred) & screen == 0
    }

    /// Tiers of `file` currently cached.
    public func cachedTiers(for file: ImageFile) -> [Tier] {
        guard let i = slotIndex(of: file) else { return [] }
        return Tier.allCases.filter { slots[i][$0] != nil }
    }

    /// Bytes cached per tier.
    public func cachedBytes(for tier: Tier) -> Int { tierBytes[tier.rawValue] }

    /// Position of the file at `url` in `files`, through the pipeline's own lookup by name (O(1)); nil when it is not
    /// there.
    public func index(of url: URL) -> Int? { position(of: url, name: url.lastPathComponent) }

    /// `index(of:)` of a file whose name (`ImageFile.name`) is known: no name to take from the URL, a fifth of the cost.
    public func index(of url: URL, name: String) -> Int? { position(of: url, name: name) }

    /// The file of the set with `file`'s identity takes its companions (an XMP sidecar the app wrote, #108): O(1); the
    /// decodes, tiers and lookup stay, and so does `filesRevision`, since nothing shown depends on the companions (the
    /// HUD draws the neighbours' lines again for a new revision). False when the set does not have it.
    @discardableResult
    public func updateCompanions(of file: ImageFile) -> Bool {
        guard let i = position(of: file.url, name: file.name), files[i].companions != file.companions else { return false }
        files[i] = files[i].with(companions: file.companions)
        return true
    }

    /// The app turned the file of a photo (#126: a rotation saved in it, or taken back), and no pixel of it changed: what is
    /// decoded of it stays, turned by as much (but for the RAW of a pair, `DecodedImage.turned`), and so does what is known of its
    /// metadata; the photo is as selected as it was. False when the set does not have the photo, or has another version of it
    /// by now, which is decoded as any.
    public func take(_ turned: FileOperations.Turned) -> Bool {
        followChange(.turned(turned))
        ownVersions.add([(turned.was, turned.now)])
        guard let i = index(of: turned.url) else {
            // A filter leaves it out: what is kept of it for when it is back is of the version it is now too.
            if let k = setAside.firstIndex(where: { $0.file.url == turned.url }), FileStamp(setAside[k].file) == turned.was {
                setAside[k].file = setAside[k].file.restamped(turned.now)
                setAside[k].slot.take(turned)
            }
            return false
        }
        guard FileStamp(files[i]) == turned.was else { return false }
        files[i] = files[i].restamped(turned.now)
        filesRevision &+= 1
        slots[i].stampedAt = Trace.now()  // what was decoded or looked at before says nothing
        slots[i].take(turned)
        if let switched, switched.url == files[i].url, switched.version == turned.was {
            switched.version = turned.now
            switched.screen = switched.screen?.turned(by: turned.by)
            switched.full = switched.full?.turned(by: turned.by)
        }
        return true
    }

    /// The user is skimming (fast navigation or key repeat): only previews are decoded for the visible image.
    public var isSkimming: Bool { navigation.isSkimming(now: Trace.now(), tuning: config.tuning) }

    /// Decodes queued but not started.
    public var queuedDecodes: Int { scheduler.queuedCount }

    var schedulerState: String { scheduler.debugState }

    /// Nothing is queued or decoding, and the plan that followed the last decode asked for no more (tests). What the
    /// preview sweep decoded last may still be on its way to the main thread: no plan follows a sweep's decode.
    var isDecodingDone: Bool { scheduler.isIdle }

    /// For a job that goes from photo to photo for minutes on a thread of its own (a batch of exports, #127), which calls it
    /// between two of them: it returns once the viewer has decoded what is shown and its neighbours and the user does not skim, or
    /// when `ends` says that the job is to end; after `seconds` in any case, so that the job gets on beside a key held down for long.
    /// (Beside a held key each photo exported took the decoders from some that the next steps came to.)
    public func givingWay(atMost seconds: TimeInterval = 5) -> @Sendable (_ ends: () -> Bool) -> Void {
        let scheduler = scheduler!
        return { ends in
            let last = Date(timeIntervalSinceNow: seconds)
            while scheduler.isDecoding, !ends(), Date() < last { usleep(10_000) }
        }
    }

    /// Files whose cache entries are never evicted by budget: the current image, its A/B partner and the files compared
    /// beside it (`setCompared`).
    public var pinnedFiles: [ImageFile] {
        var result: [ImageFile] = []
        if let file = currentFile { result.append(file) }
        if let p = navigation.abPartner(in: order), files.indices.contains(p) { result.append(files[p]) }
        result += comparedIndices.compactMap { files.indices.contains($0) ? files[$0] : nil }
        return result
    }

    // MARK: Idle work

    /// Run `work` (blocking, on a utility thread of the pipeline's) once no decode is queued or running and the plan after
    /// the last one has nothing more, never in a skim: after the image on screen, its neighbours and any full resolution. The
    /// image list decodes a file for its thumbnail this way.
    /// `lane` is the resource the work occupies: it and a sweep job never take the hardware engines together. One job at
    /// a time, oldest first; one running when the user moves on finishes. `deferred` work (the face searches, #105) starts
    /// only when no other may, and does not hold the metadata sweep back while it waits. Work for a small picture of `file`
    /// waits while the preview sweep is about to make that file's preview, whose landing should drop it (for 20 ms after a
    /// step, before the sweep is planned again, it may be any file's); while any other work that is not deferred runs or may
    /// start, the sweep starts nothing. Returns a ticket for `cancelWhenIdle`. Any thread (a print's pages, #133, ask on
    /// AppKit's): it takes the scheduler's lock alone.
    @discardableResult
    public func runWhenIdle(lane: DecodeLane, deferred: Bool = false, for file: URL? = nil,
                            _ work: @escaping @Sendable () -> Void) -> Int {
        scheduler.submitIdle(lane: lane, deferred: deferred, for: file, work)
    }

    /// Drop the work of `ticket` unless it has started: true when it will not run. Any thread, as `runWhenIdle`.
    @discardableResult
    public func cancelWhenIdle(_ ticket: Int) -> Bool { scheduler.cancelIdle(ticket) }

    /// While true, no idle work (`runWhenIdle`) starts, however idle the pipeline is (one running finishes); the work
    /// stays queued, in its order. The image list holds it while the viewer decodes the image on screen, which a skim
    /// leaves gaps in. Setting it takes the scheduler's lock once.
    public var holdsIdleWork = false {
        didSet { if holdsIdleWork != oldValue { scheduler.holdIdle(holdsIdleWork) } }
    }

    // MARK: Metadata sweep

    /// Read the capture metadata of `files` (`CaptureMetadata`: capture time, rating, subject area, camera) in the
    /// background (#168), into `captureIndex`: from the file on screen onwards, then the files before it, on a thread of
    /// its own, one file at a time from its properties (no pixels), and only while nothing decodes (prefetch, the preview
    /// sweep and the image list's idle work included), the user does not skim, the image on screen is sharp (or cannot
    /// be) and `holdsMetadataSweep` is off. Files a decode has probed and files read for a set given before, unchanged
    /// since, are not read again; files outside `files` are forgotten. The sweep's thread starts once the image on screen
    /// is sharp: never before the first frame.
    public func sweepMetadata(of files: [ImageFile]) {
        guard metadataStarted || !files.isEmpty else { return }
        metadataStarted = true
        metadataGeneration += 1
        metadataPass = (files.count, 0, 0)
        if let replaced = metadata.sweep(files, from: currentFile, generation: metadataGeneration) {
            releaser.retire(replaced)  // possibly the last reference to a listing: freed off the main thread
            flushReleases()
        }
        updateMetadataGate()
    }

    /// Every tier that failed is tried again, once the next set is given: the app renamed files (#125), and a decode that began
    /// meanwhile found nothing under a name that a file had left, for good or until an undo.
    public func forgetFailures() {
        for i in slots.indices where slots[i].failed != 0 || slots[i].quickLookMissed { slots[i].forgetFailure() }
        for k in setAside.indices { setAside[k].slot.forgetFailure() }
    }

    /// The app renamed files (#125; `old`: new URL to old): what is known of their metadata counts under their new names at
    /// once (`captureIndex`), and for the sweep of the set given next, which reads none of them again. O(1): the sweep's
    /// thread moves its entries.
    public func followRenames(_ old: [URL: URL]) {
        guard !old.isEmpty else { return }
        followChange(.renamed(old))
    }

    private func followChange(_ change: MetadataSweep.Change) {
        guard metadataStarted else { return }
        captureIndex.follow(change)
        metadataChanges.append((metadataGeneration, change))
        metadata.follow(change)
    }

    /// Whether the metadata sweep may read now: once started, after every plan (the end of a skim and of the decodes
    /// that follow a step each come with one). `skimming`: the plan's.
    private func updateMetadataGate(skimming: Bool? = nil) {
        guard metadataStarted else { return }
        let now = Trace.now()
        let allowed = config.tuning.metadataSweep && !holdsMetadataSweep && files.indices.contains(index)
            && now >= pressureUntil && !(skimming ?? navigation.isSkimming(now: now, tuning: config.tuning))
            && !awaitsSharp(index)
        metadata.setAllowed(allowed)
    }

    /// The metadata sweep may read now (tests).
    var metadataGateOpen: Bool { metadata.isAllowed }

    /// The metadata sweep's thread was started (tests).
    var metadataThreadStarted: Bool { metadata.hasStarted }

    /// A batch of the sweep (main thread): the index replaces the one before, which is freed off the main thread. A batch
    /// of a set given before the last is dropped (freed off the main thread too): `isMetadataComplete` and `metadataPass`
    /// speak of the set given last.
    private func receiveMetadata(_ batch: MetadataSweep.Batch) {
        guard batch.generation == metadataGeneration else {
            releaser.retire(batch)
            flushReleases()
            return
        }
        releaser.retire(captureIndex)
        captureIndex = batch.index
        var names = true
        if !metadataChanges.isEmpty {
            // A batch made before the sweep's thread took the changes has the files as they were; that of a set given since not.
            metadataChanges.removeAll { $0.generation < batch.generation }
            for (_, change) in metadataChanges {
                captureIndex.follow(change)
                if case .renamed = change { names = false }
            }
        }
        metadataTaken = batch.generation
        metadataPass = (batch.files, batch.known, batch.read)
        // Of names that photos have left (#125): the first batch of the set given next has every rating.
        capturedRatings = names ? batch.ratings : []
        flushReleases()
        onCaptureMetadata?()
        guard Trace.enabled, batch.isComplete else { return }
        let found = batch.found.map { ", \($0.times) with a capture time, \($0.ratings) rated, \($0.areas) subject areas" } ?? ""
        Trace.log(String(format: "metadata: %d files, %d read in %.0f ms, %d known before (decoded or read)%@",
                         batch.files, batch.read, batch.ms, batch.known, found))
    }

    // MARK: Planning

    /// `position`: where it may be.
    private func slotIndex(of file: ImageFile, at position: Int? = nil) -> Int? {
        if let position, files.indices.contains(position), files[position].url == file.url { return position }
        if files.indices.contains(index), files[index].url == file.url { return index }
        return self.position(of: file.url, name: file.name)
    }

    /// Index of the file at `url` in the browsing set; `name` is its last path component (`ImageFile.name`). A name
    /// several folders share is followed through the files of that name (as many as the folders that have it).
    private func position(of url: URL, name: String) -> Int? {
        guard var p = positionByName[name] else {
            guard !openedAs.isEmpty, let own = openedAs[url] else { return nil }
            return position(of: own, name: own.lastPathComponent)
        }
        while true {
            let i = place(p)
            if files[i].url == url { return i }
            guard !earlierOfName.isEmpty else { return nil }
            p = Int(earlierOfName[p])
            guard p >= 0 else { return nil }
        }
    }

    /// Where position `p` of the lookup is in `files`: lower by the positions removed before it (`removedPositions`).
    private func place(_ p: Int) -> Int { removedPositions.isEmpty ? p : p - Self.lowerBound(removedPositions, p) }

    /// The first index of the sorted `values` whose value is `value` or more.
    private static func lowerBound(_ values: [Int], _ value: Int) -> Int {
        var low = 0, high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Take the position of `file`, which was at `i` in `files`, out of the lookup (`removeFile`): out of its name's
    /// chain, into `removedPositions`. False when the lookup does not hold it there.
    private func unlink(_ file: ImageFile, at i: Int) -> Bool {
        guard let head = positionByName[file.name] else { return false }
        var later = -1  // the position that leads to `p`
        var p = head
        while place(p) != i {
            guard !earlierOfName.isEmpty else { return false }
            later = p
            p = Int(earlierOfName[p])
            guard p >= 0 else { return false }
        }
        let earlier = earlierOfName.isEmpty ? -1 : Int(earlierOfName[p])
        if later < 0 {
            positionByName[file.name] = earlier < 0 ? nil : earlier
        } else {
            earlierOfName[later] = Int32(earlier)
        }
        removedPositions.insert(p, at: Self.lowerBound(removedPositions, p))
        return true
    }

    private func rebuildPosition() {
        stats.positionRebuilds += 1
        removedPositions = []
        // Sized once: a dictionary that grows hashes every name again at each doubling.
        var byName = [String: Int](minimumCapacity: files.count)
        earlierOfName = []
        for (i, file) in files.enumerated() {
            if let earlier = byName.updateValue(i, forKey: file.name) { chain(i, to: earlier) }
        }
        positionByName = byName
    }

    /// File `i` took its name's place in `positionByName` from `earlier`, a file of the same name before it (another
    /// folder's): it leads to that one now.
    private func chain(_ i: Int, to earlier: Int) {
        if earlierOfName.isEmpty { earlierOfName = [Int32](repeating: -1, count: files.count) }
        earlierOfName[i] = Int32(earlier)
    }

    private func scheduleReplan() {
        guard !replanQueued else { return }
        replanQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.replanQueued else { return }
            self.replan()
        }
    }

    private func replan() {
        replanQueued = false
        guard !files.isEmpty else {
            scheduler.submit([], visible: [])
            updateMetadataGate()
            return
        }
        let now = Trace.now()
        let tuning = config.tuning
        if neighboursDue > 0, now >= neighboursDue {
            navigation.takeNeighbours(now: now)
            neighboursDue = 0
        }
        if !comparedFiles.isEmpty { resolveCompared() }
        let snapshot = scheduler.snapshot()
        // Running / undelivered keys as index → tier bits (a handful of URL lookups per pass).
        var busyBits: [Int: UInt8] = [:]
        for key in snapshot.busy where key.hdr == nil {
            if let i = position(of: key.url, name: key.url.lastPathComponent) { busyBits[i, default: 0] |= 1 << key.tier.rawValue }
        }
        let underPressure = now < pressureUntil
        hinted = underPressure ? [] : (prefetchHints?(index) ?? []).filter { files.indices.contains($0) && $0 != index }
        let order = order ?? .positions
        // Where the ends join, the windows of a subset still end there: the photo across is the next to go to.
        if !underPressure, navigation.ring > 0, let subset, let across = neighbour(navigation.direction), across != index,
           subset.steps(from: index, to: across) != navigation.direction { hinted.append(across) }
        if let letGoOn, !order.isUnknown || letGoOn.navigation != navigation.epoch { renewLetGo(order) }
        let hasLetGo = letGoOn != nil
        // Previews set aside are room: they go first as the sweep's land.
        let previewHeadroom = budget(.preview) - (tierBytes[Tier.preview.rawValue] - setAsideBytes[Tier.preview.rawValue])
        let windowReserve = tuning.previewMaxAhead + tuning.previewBehind
        let sweepSlots = config.sweepLanes > 0 ? max(0, previewHeadroom / max(averagePreviewBytes, 1) - windowReserve) : 0
        let context = PlanContext(
            count: files.count, listingReady: true,
            cached: { [unowned self] j, tier in self.isCached(j, tier) },
            busy: { [unowned self] j, tier in
                let bit: UInt8 = 1 << tier.rawValue
                return (busyBits[j] ?? 0) & bit != 0 || (self.slots[j].failed | self.slots[j].deferred) & bit != 0
                    || hasLetGo && self.isLetGo(j, tier)
            },
            letGo: hasLetGo ? { [unowned self] j, tier in self.isLetGo(j, tier) } : nil,
            estimate: { [unowned self] j, tier in self.estimate(j, tier) },
            cheapPreview: { [unowned self] j in self.isCheapPreview(j) },
            quickLookSweep: { [unowned self] j in
                self.config.quickLookSweep && !self.slots[j].quickLookMissed && !self.leftQuickLook.contains(self.files[j].fileID)
            },
            fullRequested: fullRequested == files[index].url,
            runningWorkMs: snapshot.runningWorkMs, decodeBacklog: snapshot.decodeBacklog,
            sweepSlots: sweepSlots, sweepPaused: underPressure,
            decodeLanes: config.laneLimits.decodeLanes, reservedLanes: config.laneLimits.reservedLanes,
            compared: comparedIndices, comparedFull: comparedIndices.isEmpty ? [] : comparedFullIndices(now: now),
            hints: hinted, order: order, restHeld: neighboursDue > 0)
        let plan = planPrefetch(navigation, now: now, tuning: tuning, context: context)

        var jobs: [DecodeJob] = []
        jobs.reserveCapacity(plan.jobs.count)
        // The visible image's decodes gate prefetch only until it is sharp: a preview still decoding after the screen
        // tier landed is of no use and must not hold back the neighbours.
        let current = files[index].url
        var visible: Set<JobKey> = isCached(index, .screen) ? []
            : [JobKey(url: current, tier: .preview), JobKey(url: current, tier: .screen)]
        // The panes of compare mode (#104) are on screen too.
        for j in comparedIndices where !isCached(j, .screen) {
            visible.insert(JobKey(url: files[j].url, tier: .preview))
            visible.insert(JobKey(url: files[j].url, tier: .screen))
        }
        // Early renditions are worth their extra core only for what the user is waiting for: the current image's screen
        // tier, and its full resolution once asked for.
        var partial: Set<JobKey> = []
        if !isCached(index, .screen) { partial.insert(JobKey(url: current, tier: .screen)) }
        if fullRequested == current, !isCached(index, .full) { partial.insert(JobKey(url: current, tier: .full)) }
        // Its decodes may still run under the name it was opened by.
        if !openedAs.isEmpty, let opened = openedAs.first, opened.value == current, !isCached(index, .screen) {
            visible.formUnion([JobKey(url: opened.key, tier: .preview), JobKey(url: opened.key, tier: .screen)])
            partial.insert(JobKey(url: opened.key, tier: .screen))
        }
        for planned in plan.jobs {
            let j = planned.index
            let file = files[j]
            let target: Int
            switch planned.tier {
            case .preview: target = config.previewLongSide
            case .screen: target = config.screenLongSide
            case .full: target = slots[j].info.map { max($0.pixelWidth, $0.pixelHeight) } ?? config.screenLongSide
            }
            // A pair switched to its RAW (#107): the RAW's decode, a RAW's cost on a RAW's lane, its own probe.
            if planned.tier == .full, slots[j].pairRAW == true {
                if let raw = file.pairedRAW {
                    jobs.append(DecodeJob(
                        key: JobKey(url: file.url, tier: .full), file: file, prio: planned.prio, kind: planned.kind,
                        lane: decoder.lane(for: raw, info: nil, tier: .full), targetLongSide: target,
                        estimateMs: costs.estimate(family: .raw, megapixels: slots[j].megapixels, tier: .full),
                        fromRAW: true, source: raw))
                    continue
                }
                slots[j].pairRAW = nil  // its RAW left the pair: the JPEG's full tier
            }
            jobs.append(DecodeJob(
                key: JobKey(url: file.url, tier: planned.tier), file: file, prio: planned.prio, kind: planned.kind,
                lane: planned.quickLook ? .general : lane(j, planned.tier), targetLongSide: target,
                estimateMs: estimate(j, planned.tier), quickLook: planned.quickLook, info: slots[j].info,
                fromRAW: planned.tier == .full && wantsRAW(j)))
        }
        // (The pointer first: the call alone, which returns a whole job, costs every step ~2,000 instructions.)
        if switched != nil, let job = switchedJob() { jobs.append(job) }
        // The plan of a skim is followed by one at its end (`Plan.wakeAfterMs`), which lets the idle work go.
        let skimming = navigation.isSkimming(now: now, tuning: tuning)
        scheduler.submit(jobs, visible: visible, partial: partial, skimming: skimming, sweepFollows: plan.sweepFollows)
        // The end of a pressure window plans again: the budgets, the sweeps and the neighbours come back without a step. So
        // does the quiet after a listing.
        var wake = plan.wakeAfterMs
        let end = min(underPressure ? pressureUntil : .max, neighboursDue > 0 ? neighboursDue : .max)
        if end < .max {
            let left = Double(end - now) / 1e6
            wake = min(wake ?? left, left)
        }
        armWake(afterMs: wake)
        updateMetadataGate(skimming: skimming)
        if config.readAhead { issueReadAhead(plan, skimming: skimming) }
        if Trace.enabled {
            Trace.log("plan cursor=\(index) skim=\(skimming) jobs=\(jobs.count) "
                      + "visible=\(plan.jobs.filter { $0.kind == .visible }.map { $0.tier.rawValue }) "
                      + "ms=\(String(format: "%.3f", Trace.ms(since: now)))")
        }
    }

    private func lane(_ j: Int, _ tier: Tier) -> DecodeLane {
        if let lane = slots[j].lanes[tier.rawValue] { return lane }
        let lane = decoder.lane(for: files[j].url, info: slots[j].info, tier: tier)
        if slots[j].info != nil { slots[j].lanes[tier.rawValue] = lane }  // stable once metadata is known
        return lane
    }

    /// Whole files for the screen window, the first 256 KB for the preview window. While skimming most screen tiers
    /// are skipped, so the screen window only gets the head too (no gigabytes of RAW read-ahead at 30 images/s).
    private func issueReadAhead(_ plan: Plan, skimming: Bool) {
        var requests: [(url: URL, length: Int?)] = []
        let headOnly = skimming ? plan.screenWindow + plan.previewWindow : plan.previewWindow
        if !skimming {
            for j in plan.screenWindow where slots[j].advised < 2 {
                slots[j].advised = 2
                requests.append((files[j].url, nil))
            }
        }
        for j in headOnly where slots[j].advised < 1 {
            slots[j].advised = 1
            requests.append((files[j].url, ReadAhead.headBytes))
        }
        ReadAhead.advise(requests)
    }

    private func armWake(afterMs ms: Double?) {
        guard let ms else { wakeTimer?.schedule(deadline: .distantFuture); return }
        if wakeTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in self?.replan() }
            timer.resume()
            wakeTimer = timer
        }
        wakeTimer?.schedule(deadline: .now() + .microseconds(Int(ms * 1000) + 200), leeway: .microseconds(500))
    }

    // MARK: Results

    private func drainInbox() {
        var outcomes = inbox.take()
        guard !outcomes.isEmpty else { return }
        for outcome in outcomes { handle(outcome) }
        // Results that were not cached (late, wasted) are freed with the batch, off the main thread. The main thread
        // drops its own references first: the release queue may empty the batch before this function returns.
        releaser.add(outcomes)
        outcomes.removeAll()
        flushReleases()
    }

    private func handle(_ outcome: DecodeOutcome) {
        if outcome.partial { return handlePartial(outcome) }
        let key = outcome.job.key
        // Shown or dropped below, twice the size of every other buffer: nothing else would take it from the pool.
        if key.hdr != nil, case .success(let image) = outcome.result { image.pixels.leavePool() }
        scheduler.acknowledge(key)
        defer { scheduleReplan() }
        guard let i = position(of: key.url, name: outcome.job.file.name), !mayBeOfAnotherPhoto(outcome) else {
            stats.wasted += 1
            return
        }
        let tuning = config.tuning
        let bit: UInt8 = 1 << key.tier.rawValue
        // Written while it was decoded: the pixels match no version of the file. Decode again once it is quiet.
        if outcome.changedDuringDecode {
            stats.wasted += 1
            slots[i].deferred |= bit
            slots[i].unsettled = true
            scheduleRecheck(key.url, afterMs: tuning.recheckMs)
            return
        }
        var fresh = false
        if let stamp = outcome.stamp {
            if FileStamp(files[i]) != stamp {
                // The listing is stale (the file was written in place since, which raises no directory event), or it
                // is newer than this decode.
                guard outcome.stampedAt >= max(listedAt, slots[i].stampedAt) else { stats.wasted += 1; return }
                guard !isNotItsOwn(stamp, i, seenAt: outcome.stampedAt) else {
                    stats.wasted += 1
                    slots[i].deferred |= bit
                    scheduleRecheck(key.url, afterMs: tuning.recheckMs)
                    return
                }
                restamp(i, stamp, seenAt: outcome.stampedAt)
            }
            if let decoded = slots[i].stamp, decoded != stamp { dropDecoded(i) }  // tiers of an older version
            slots[i].stamp = stamp
            // Written moments ago, maybe still being written (a copy in progress lists a partial file, and ImageIO
            // decodes a truncated JPEG as complete): provisional until a recheck finds it settled.
            fresh = stamp.written(within: tuning.settleMs / 1000, now: Date().timeIntervalSince1970)
            if fresh {
                slots[i].unsettled = true
                scheduleRecheck(key.url, afterMs: tuning.recheckMs)
            }
        } else if let decodedFrom = FileStamp(outcome.job.file), let listed = FileStamp(files[i]), decodedFrom != listed {
            stats.wasted += 1  // no `stat` here, but the listing changed while it decoded
            return
        }
        let file = files[i]
        // (A decode in the switched range has it from the slot: gone now, it is of the version before.)
        if slots[i].info == nil, outcome.job.source == nil, key.hdr == nil, let info = outcome.info {
            slots[i].info = info
            slots[i].megapixels = CostModel.megapixels(info)
            slots[i].rawKind = nil  // its size bucket
            slots[i].lanes = [nil, nil, nil]  // lanes may depend on the metadata
        }
        // Begun before a decoder setting changed this tier: the replan decodes it again.
        if isStale(outcome, at: i) {
            stats.wasted += 1
            return
        }
        if let hdr = key.hdr { return handleSwitched(outcome, hdr: hdr, file: file) }
        switch outcome.result {
        case .success(let image):
            stats.decodes += 1
            if outcome.job.kind == .sweep { stats.sweepDecodes += 1 }
            // QuickLook's latency is not our decoder's cost: keep it out of the cost model. A RAW's full tier from its
            // full-size JPEG is learnt apart from its RAW decode (`fullFamily`).
            if !outcome.job.quickLook, outcome.job.source == nil {
                let jpeg = key.tier == .full && image.rawSource == .jpeg
                costs.record(family: jpeg ? .rawJPEG : family(i), megapixels: slots[i].megapixels, tier: key.tier,
                             ms: outcome.wallMs, concurrency: outcome.concurrency)
            }
            if let source = image.rawSource, outcome.job.source == nil, key.tier == .full || source == .rawOnly {
                noteFullSizeJPEG(source, at: i)
            }
            // A QuickLook preview that lands after a sharp tier is of no use, even for the image on screen; nor is a RAW's
            // full tier of the other kind than its switch now asks for (`setDecodesRAW`, `embeddedJPEG`).
            guard keep(i, key.tier), !(outcome.job.quickLook && isCached(i, .screen)),
                  key.tier != .full || accepts(image.rawSource, at: i) else { stats.wasted += 1; return }
            if outcome.job.quickLook { stats.quickLookPreviews += 1 }
            insert(image, at: i, tier: key.tier)
            onDecoded?(file, image)
        case .failure(_) where outcome.job.quickLook:
            slots[i].quickLookMissed = true
        case .failure(let error) where fresh:
            // Most likely an empty or truncated file still being written: retry once it is quiet, report nothing yet.
            slots[i].deferred |= bit | (key.tier == .screen ? 1 << Tier.full.rawValue : 0)
            Trace.log("decode failed \(file.name) tier=\(key.tier) while it is being written: retry later (\(error))")
        case .failure(let error):
            stats.failures += 1
            slots[i].failed |= bit
            if key.tier == .screen { slots[i].failed |= 1 << Tier.full.rawValue }
            if outcome.foundNoFile { (slots[i].failedWithoutFile, slots[i].lacksLook) = (true, true) }
            // The photo on screen may be back before anything tells of it, and a listing that came while this waited for the
            // main thread has told already: one more look. (Not for a pair's RAW: that look sees the JPEG, again and again.)
            if outcome.stamp == nil, i == index || comparedIndices.contains(i) || outcome.stampedAt < listedAt {
                scheduleRecheck(key.url, afterMs: tuning.recheckMs)
            }
            Trace.log("decode failed \(file.name) tier=\(key.tier): \(error)")
            // A failed preview is silent: the screen tier may still succeed.
            if key.tier != .preview { onFailed?(file, error) }
        }
    }

    /// An early rendition from a decode still running: shown while it is the current image's best, never cached (the
    /// job delivers the exact tier, which replaces it). Pixels of another version of the file than the listed one are
    /// dropped. The file the app opens is decoded before its folder is listed (a placeholder without size or date, and
    /// the listing lands during the decode): what the worker's `stat` saw before decoding is compared instead.
    private func handlePartial(_ outcome: DecodeOutcome) {
        let key = outcome.job.key
        guard case .success(let image) = outcome.result, let i = position(of: key.url, name: outcome.job.file.name),
              i == index, !isCached(i, key.tier), switched?.best == nil, !isStale(outcome, at: i),
              !mayBeOfAnotherPhoto(outcome) else { return }
        if let listed = FileStamp(files[i]), let decoded = outcome.stamp ?? FileStamp(outcome.job.file), decoded != listed {
            return
        }
        stats.partials += 1
        onDecoded?(files[i], image)
    }

    /// The name may have been another photo's when the decoder opened it, although `stat` saw the listed one before and
    /// after: that takes several renames (#125), each with a listing of its own.
    private func mayBeOfAnotherPhoto(_ outcome: DecodeOutcome) -> Bool { outcome.started < renamedAt.before }

    /// What `stat` saw at `time` under the name of file `i` is not to be taken for it: another photo, whose name it is from the
    /// next listing on (`isGone`), or what the app (`isBeingWritten`) or a command (`ownVersions`) was making of it.
    private func isNotItsOwn(_ stamp: FileStamp, _ i: Int, seenAt time: UInt64) -> Bool {
        files[i].fileID != 0 && stamp.fileID != files[i].fileID && isGone?(files[i]) == true
            || stamp != FileStamp(files[i]) && (isBeingWritten?(files[i]) == true || ownVersions.isWriting(files[i].url, at: time))
    }

    /// The decode began before `redecode(where:)` made its tier stale: it shows the old rendition.
    private func isStale(_ outcome: DecodeOutcome, at i: Int) -> Bool {
        guard let stale = staleRendition, outcome.started < stale.since, let info = slots[i].info ?? outcome.info else {
            return false
        }
        return stale.matches(info, outcome.job.key.tier)
    }

    /// Late results are cached only if still useful (research a2 §4 `keep`).
    private func keep(_ j: Int, _ tier: Tier) -> Bool {
        let order = order
        let pinned = isPinned(j, in: order)
        switch tier {
        case .preview:
            return !isCached(j, .screen) || pinned
        case .screen:
            if pinned || hinted.contains(j) { return true }
            if order?.isUnknown == true || abs(steps(to: j, in: order)) <= 3 { return true }
            return eta(j, in: order, now: Trace.now()) <= 2 * config.tuning.screenHorizonMs
        case .full:
            return pinned
        }
    }

    // MARK: Files changing on disk

    /// `stat` `url` again after `ms` (off the main thread), unless a recheck is due sooner.
    private func scheduleRecheck(_ url: URL, afterMs ms: Double) {
        let due = Trace.now() &+ UInt64(max(ms, 0) * 1e6)
        if let pending = rechecks[url], pending <= due { return }
        rechecks[url] = due
        if due < recheckTimerDue { armRecheckTimer() }
    }

    /// A listing found the set as it was, so that no `setFiles` follows: a photo on screen that went when it was to be decoded
    /// may be back.
    public func recheckShown() {
        for j in [index] + comparedIndices where slots.indices.contains(j) && slots[j].asksForFile {
            scheduleRecheck(files[j].url, afterMs: 0)
        }
    }

    private func armRecheckTimer() {
        let next = rechecks.values.min()
        recheckTimerDue = next ?? .max
        guard let next else {
            recheckTimer?.schedule(deadline: .distantFuture)
            return
        }
        if recheckTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in self?.runRechecks() }
            timer.resume()
            recheckTimer = timer
        }
        let now = Trace.now()
        recheckTimer?.schedule(deadline: .now() + .nanoseconds(next > now ? Int(next - now) : 0), leeway: .milliseconds(2))
    }

    private func runRechecks() {
        let now = Trace.now()
        let due = rechecks.compactMap { $0.value <= now ? $0.key : nil }
        for url in due { rechecks[url] = nil }
        armRecheckTimer()
        look(at: due)
    }

    /// `stat` the files off the main thread, and act on what they are now.
    private func look(at urls: [URL]) {
        guard !urls.isEmpty else { return }
        let box = weakSelf
        Self.statQueue.async {
            let observedAt = Trace.now()
            let stamps = urls.map { FileStamp.read($0) }
            let wall = Date().timeIntervalSince1970
            DispatchQueue.main.async { box.pipeline?.applyRechecks(urls, stamps, observedAt: observedAt, wall: wall) }
        }
    }

    private func applyRechecks(_ urls: [URL], _ stamps: [FileStamp?], observedAt: UInt64, wall: Double) {
        var changed = false
        for (url, stamp) in zip(urls, stamps) {
            if revalidate(url, observed: stamp, observedAt: observedAt, wall: wall) { changed = true }
        }
        flushReleases()
        if changed { scheduleReplan() }
    }

    /// Compare the file at `url`, as `stat` just saw it, with what was decoded from it. Tiers of an older version are
    /// dropped once nothing has been written for `quietMs`; until then they stay on screen, and the file stays listed as the
    /// version they show: who shows them would take them for the new one, and not take that one later (#230). Deferred
    /// tiers are planned again then. Returns true when the plan changes.
    private func revalidate(_ url: URL, observed: FileStamp?, observedAt: UInt64, wall: Double) -> Bool {
        guard let i = position(of: url, name: url.lastPathComponent) else { return false }
        guard observedAt >= max(listedAt, slots[i].stampedAt) else {
            // Seen before a newer listing or decode arrived: look again rather than act on it.
            if slots[i].asksForFile { scheduleRecheck(url, afterMs: 0) }
            return false
        }
        guard let observed else {  // gone: the folder watcher reports removals
            slots[i].lacksLook = slots[i].asksForFile
            return false
        }
        slots[i].lacksLook = false
        let tuning = config.tuning
        if isNotItsOwn(observed, i, seenAt: observedAt) {
            if slots[i].asksForFile { scheduleRecheck(url, afterMs: tuning.recheckMs) }
            return false
        }
        let writing = observed.written(within: tuning.quietMs / 1000, now: wall)
        let isOutdated = slots[i].stamp.map { $0 != observed } ?? false
        if isOutdated, writing {
            scheduleRecheck(url, afterMs: tuning.recheckMs)
            return false
        }
        if FileStamp(files[i]) != observed {
            restamp(i, observed, seenAt: observedAt)
        }
        if isOutdated {
            dropDecoded(i)
            return true
        }
        var changed = false
        if slots[i].failedWithoutFile {
            slots[i].forgetFailure()
            changed = true
        }
        if slots[i].deferred != 0 {
            if writing {
                scheduleRecheck(url, afterMs: tuning.recheckMs)
                return false
            }
            slots[i].deferred = 0
            changed = true
        }
        if slots[i].unsettled {
            if observed.written(within: tuning.settleMs / 1000, now: wall) {
                scheduleRecheck(url, afterMs: tuning.recheckMs)
            } else {
                slots[i].unsettled = false
            }
        }
        return changed
    }

    /// File `i` is listed as `stat` saw it: another version than the one listed until now, which is what was selected
    /// (`selection`), unless the app knows better.
    private func restamp(_ i: Int, _ stamp: FileStamp, seenAt: UInt64) {
        let wasSelected = selection.contains(i)
        let isOwn = FileStamp(files[i]).map { ownVersions.isSame($0, stamp) } ?? false
        if !isOwn {
            selectionHistory.replaced(files[i], at: i, wasSelected ? selection : nil)
            selectionChange = .own
            selection.replaced(at: i)
            selectionChange = .user
        }
        files[i] = files[i].restamped(stamp)
        filesRevision &+= 1
        slots[i].stampedAt = seenAt
        if wasSelected, !isOwn { onDeselected?() }
    }

    /// Forget what was decoded from file `j` (it changed on disk); its read-ahead hint and family stay.
    private func dropDecoded(_ j: Int) {
        let old = slots[j]
        for tier in Tier.allCases {
            if let image = old[tier] {
                tierBytes[tier.rawValue] -= image.pixels.allocatedBytes
                releaser.add(image)
            }
        }
        // Switched to the other range a moment ago and not shown in it yet: the new version will be.
        if j == index, switched?.best != nil { resetRange() }
        slots[j] = Slot()
        slots[j].stampedAt = old.stampedAt
        slots[j].family = old.family
        slots[j].advised = old.advised
        cachedIndices.remove(j)
        stats.changedOnDisk += 1
        recountBytes()
    }

    /// `stat`s scheduled and not yet run (tests).
    var pendingRechecks: Int { rechecks.count }

    /// The files set aside, in the order they go (tests).
    var setAsideFiles: [ImageFile] { setAside.compactMap { $0.slot.hasPixels ? $0.file : nil } }

    /// Entries of `setAside`, those evictions emptied included (tests).
    var setAsideEntries: Int { setAside.count }

    /// The bytes set aside as counted, and as their entries hold them (tests: the two agree).
    var setAsideBytesCounted: (counted: Int, held: Int) {
        var held = [0, 0, 0]
        for entry in setAside { Self.count(entry.slot, in: &held) }
        return (setAsideBytes.reduce(0, +), held.reduce(0, +))
    }

    /// Tiers of `file` set aside (tests).
    func setAsideTiers(for file: ImageFile) -> [Tier] {
        guard let entry = setAside.first(where: { $0.file.url == file.url && $0.slot.hasPixels }) else { return [] }
        return Tier.allCases.filter { entry.slot[$0] != nil }
    }

    // MARK: Cache

    private static func isFullResolution(_ image: DecodedImage) -> Bool {
        max(image.pixels.width, image.pixels.height) >= max(image.fullWidth, image.fullHeight)
    }

    /// `.screen` is satisfied by a cached `.full`, and `.full` by a screen tier that is already full resolution, each as
    /// far as a RAW's switch takes it (`accepts`): a full tier of the other kind stays on screen until its replacement
    /// lands, but is decoded anew, also where the screen tier is the full-size JPEG asked for (`best(for:)` would keep
    /// the full tier on screen).
    private func isCached(_ j: Int, _ tier: Tier) -> Bool {
        // Field by field: copying the whole slot retains and releases every reference in it (the planner asks this
        // thousands of times per pass on large folders).
        switch tier {
        case .preview: return slots[j].preview != nil
        case .screen: return slots[j].screen != nil || slots[j].full != nil
        case .full:
            if slots[j].full != nil { return accepts(slots[j].full?.rawSource, at: j) }
            return slots[j].screen.map { Self.isFullResolution($0) && accepts($0.rawSource, at: j) } == true
        }
    }

    /// Whether file `j`'s full tier may be pixels made from `source`: a RAW's full-size JPEG while its switch lets it
    /// (`wantsRAW`), a RAW decode made on request while the switch asks for it, and anything else always (a RAW decode
    /// of a file without a full-size JPEG is its only full tier either way).
    private func accepts(_ source: RAWSource?, at j: Int) -> Bool {
        // A pair's switch (#107): its RAW's decode, or the JPEG's own pixels (no RAW source).
        if let pair = slots[j].pairRAW { return pair == (source == .raw || source == .rawOnly) }
        switch source {
        case .jpeg?: return !wantsRAW(j)
        case .raw?: return wantsRAW(j)
        case .rawOnly?, nil: return true
        }
    }

    /// File `j`'s full tier comes from its RAW data: its own switch, else `PipelineConfig.embeddedJPEG` off.
    private func wantsRAW(_ j: Int) -> Bool { slots[j].raw ?? !config.embeddedJPEG }

    private func isPinned(_ j: Int, in order: BrowsingOrder?) -> Bool {
        j == index || j == navigation.abPartner(in: order) || comparedIndices.contains(j)
    }

    private func budget(_ tier: Tier) -> Int {
        let base = config.budget(for: tier)
        return Trace.now() < pressureUntil ? base / 2 : base
    }

    private func family(_ j: Int) -> CostModel.Family {
        if let family = slots[j].family { return family }
        let family = CostModel.family(of: files[j].url)
        slots[j].family = family
        return family
    }

    private func estimate(_ j: Int, _ tier: Tier) -> Double {
        costs.estimate(family: tier == .full ? fullFamily(j) : family(j), megapixels: slots[j].megapixels, tier: tier)
    }

    /// The cost family of file `j`'s full tier: a camera RAW's full-size JPEG costs about what a JPEG file of its size
    /// does, its RAW decode 4–8× more, so a RAW's full tier is estimated by the kind it is expected to be (#97). The
    /// speculative full tier of a pause (`fullMaxCostMs`) then takes a NEF or a ProRAW DNG once the files of its camera
    /// are known to hold one, never an ARW, a RAF or an HDR PQ CR3 on the strength of another file's JPEG.
    private func fullFamily(_ j: Int) -> CostModel.Family {
        let family = family(j)
        return family == .raw && expectsFullSizeJPEG(j) ? .rawJPEG : family
    }

    /// Whether file `j`'s full tier is expected to come from a full-size JPEG in it: not when its switch asks for the RAW
    /// decode, nor when its screen tier came from another rendition (a CR3's HEVC); else as its own tiers tell
    /// (`Slot.fullSizeJPEG`), or, before they do, as the last full tier of a RAW of its extension and size did. No by
    /// default.
    private func expectsFullSizeJPEG(_ j: Int) -> Bool {
        guard !wantsRAW(j) else { return false }
        if let known = slots[j].fullSizeJPEG { return known }
        if slots[j].screen != nil, slots[j].screen?.rawSource == nil { return false }
        return costs.fullSizeJPEG(kind: rawKind(j)) ?? false
    }

    /// A tier of file `j` (a camera RAW) was made from `source` (its full tier, or a RAW decode below it): what that
    /// tells about a full-size JPEG in it, for the file and for the RAWs of its extension and size.
    private func noteFullSizeJPEG(_ source: RAWSource, at j: Int) {
        let holds = source != .rawOnly
        slots[j].fullSizeJPEG = holds
        costs.noteFullSizeJPEG(holds, kind: rawKind(j))
    }

    private func rawKind(_ j: Int) -> CostModel.RAWKind {
        if let kind = slots[j].rawKind { return kind }
        let kind = CostModel.RAWKind(name: files[j].name, megapixels: slots[j].megapixels)
        slots[j].rawKind = kind
        return kind
    }

    private func isCheapPreview(_ j: Int) -> Bool {
        let tuning = config.tuning
        return estimate(j, .preview) <= max(tuning.cheapPreviewMs, tuning.cheapPreviewRatio * estimate(j, .screen))
    }

    private func insert(_ image: DecodedImage, at j: Int, tier: Tier) {
        if let old = slots[j][tier] {
            tierBytes[tier.rawValue] -= old.pixels.allocatedBytes
            releaser.add(old)
        }
        slots[j][tier] = image
        cachedIndices.insert(j)
        let bytes = image.pixels.allocatedBytes
        tierBytes[tier.rawValue] += bytes
        if tier == .preview { averagePreviewBytes = (averagePreviewBytes * 7 + bytes) / 8 }
        enforceBudgets()
    }

    private func evict(_ j: Int, _ tier: Tier) {
        guard let image = slots[j][tier] else { return }
        tierBytes[tier.rawValue] -= image.pixels.allocatedBytes
        releaser.add(image)
        slots[j][tier] = nil
        if !slots[j].hasPixels { cachedIndices.remove(j) }
        stats.evictions += 1
        recountBytes()
    }

    /// Evict a tier for want of room; at rest it is not planned again while the grounds are the same (`Grounds`).
    private func letGo(_ j: Int, _ tier: Tier, _ order: BrowsingOrder?, now: UInt64) {
        evict(j, tier)
        guard navigation.rests(now: now, tuning: config.tuning) else { return }
        if letGoOn == nil { letGoOn = grounds(order) }
        if slots[j].letGoRound != letGoRound { (slots[j].letGo, slots[j].letGoRound) = (0, letGoRound) }
        slots[j].letGo |= 1 << tier.rawValue
    }

    /// Whether the budgets let go of the tier in this round.
    private func isLetGo(_ j: Int, _ tier: Tier) -> Bool {
        slots[j].letGoRound == letGoRound && slots[j].letGo & (1 << tier.rawValue) != 0
    }

    /// Begin the next round if tiers were let go of on other grounds than now's: they may be planned again.
    private func renewLetGo(_ order: BrowsingOrder?) {
        guard let letGoOn, letGoOn != grounds(order) else { return }
        self.letGoOn = nil
        letGoRound &+= 1
    }

    private func grounds(_ order: BrowsingOrder?) -> Grounds {
        let photos = order?.photos(from: index)
        let near = photos.map { photos in (-3...3).map { photos($0).map { files[$0].url } } } ?? nearby
        return Grounds(navigation: navigation.epoch, budgets: Tier.allCases.map(budget) + [totalBudget], near: near,
                       compared: comparedFiles.map(\.url), switched: switched != nil, redecoded: staleRendition?.since)
    }

    private func recountBytes() { stats.cachedBytes = tierBytes.reduce(0, +) }

    /// Hand the pixels of a slot that is dropped to the releaser.
    private func release(_ slot: Slot) {
        for tier in Tier.allCases { releaser.add(slot[tier]) }
    }

    /// Bytes the cache, together with the pool's free buffers, may keep resident.
    private var totalBudget: Int { Trace.now() < pressureUntil ? config.memoryBudget / 2 : config.memoryBudget }

    /// Free what the cache dropped since the last flush, off the main thread. The pool's free buffers count against
    /// the memory budget: it is emptied once they exceed what the cache leaves unused.
    private func flushReleases(drainPool: Bool = false) {
        releaser.flush(pool: pool, poolLimit: max(0, totalBudget - stats.cachedBytes), drainPool: drainPool)
    }

    /// Wait until the pixels dropped so far are released (tests).
    func waitForReleases() { releaser.wait() }

    /// Evict by ETA (largest first, in the order the steps go in) until every tier and the total fit; the pinned images are
    /// never evicted.
    private func enforceBudgets() {
        let now = Trace.now()
        if !comparedFiles.isEmpty { resolveCompared() }
        let compared = comparedIndices
        lazy var order = order
        lazy var partner = navigation.abPartner(in: order)
        func victim(_ tier: Tier?) -> (Int, Tier)? {
            var best: (j: Int, tier: Tier, eta: Double)?
            if order?.isUnknown == true { return nil }  // for milliseconds: the next decode that lands evicts
            for j in cachedIndices where j != index && j != partner && !compared.contains(j) && !hinted.contains(j) {
                let eta = eta(j, in: order, now: now)
                for t in Tier.allCases where (tier == nil || tier == t) && slots[j][t] != nil {
                    // Among equal ETAs drop the most expensive tier first.
                    if best == nil || eta > best!.eta || (eta == best!.eta && t > best!.tier) { best = (j, t, eta) }
                }
            }
            return best.map { ($0.j, $0.tier) }
        }
        // What is set aside goes first: no file of the set loses a tier to it.
        for tier in Tier.allCases {
            let limit = budget(tier)
            while tierBytes[tier.rawValue] > limit, evictSetAside(tier) {}
            while tierBytes[tier.rawValue] > limit, let (j, t) = victim(tier) { letGo(j, t, order, now: now) }
        }
        let total = totalBudget
        while tierBytes.reduce(0, +) > total, evictSetAside(nil) {}
        while tierBytes.reduce(0, +) > total, let (j, t) = victim(nil) { letGo(j, t, order, now: now) }
        compactSetAside()
        recountBytes()
    }

    /// Evict a tier set aside: from the first entry of `setAside` (the oldest set aside, the farthest of its change)
    /// that holds `tier`, or with nil any tier, its most expensive one. False when none does.
    private func evictSetAside(_ tier: Tier?) -> Bool {
        for k in setAsideHead..<setAside.count {
            let held: Tier?
            if let tier {
                held = setAside[k].slot[tier] != nil ? tier : nil
            } else {
                held = Tier.allCases.last { setAside[k].slot[$0] != nil }
            }
            guard let t = held, let image = setAside[k].slot[t] else { continue }
            tierBytes[t.rawValue] -= image.pixels.allocatedBytes
            setAsideBytes[t.rawValue] -= image.pixels.allocatedBytes
            releaser.add(image)
            setAside[k].slot[t] = nil
            if !setAside[k].slot.hasPixels {
                setAsideEmptied += 1
                while setAsideHead < setAside.count, !setAside[setAsideHead].slot.hasPixels { setAsideHead += 1 }
            }
            stats.evictions += 1
            return true
        }
        return false
    }

    /// The entries set aside that evictions left without pixels go (their metadata alone is not kept, a choice is), once they are
    /// half of them: each taken out moves every entry after it, and the sweep's landings, as its previews take the place
    /// of those set aside, empty one at a time. Until then evictions skip them from `setAsideHead`.
    private func compactSetAside() {
        guard setAsideEmptied > 0, setAsideEmptied * 2 >= setAside.count else { return }
        setAside.removeAll { !$0.isKept }
        setAsideEmptied = 0
        setAsideHead = 0
    }

    private func startPressureMonitoring() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            if event.contains(.critical) {
                self.handleMemoryPressure(critical: true)
            } else if event.contains(.warning) {
                self.handleMemoryPressure(critical: false)
            }
        }
        source.resume()
        pressureSource = source
    }
}

/// The current file could not be decoded in the range it was switched to (`ImagePipeline.switchRange`): it is as every
/// photo again.
public struct RangeUnavailable: Error {
    public let hdr: Bool
}

/// Frees dropped pixels off the main thread. The last release of a 90–240 MB IOSurface or buffer unmaps it in the
/// kernel (1–5 ms for a full-resolution tier), and a memory-pressure trim frees gigabytes: done on the main thread,
/// that stalls the key press or frame behind it. Collected on the main thread, released in batches on a utility queue.
private final class Releaser: @unchecked Sendable {
    private final class Batch: @unchecked Sendable {
        var images: [DecodedImage] = []
        var outcomes: [DecodeOutcome] = []
        var retired: [Any] = []
        var isEmpty: Bool { images.isEmpty && outcomes.isEmpty && retired.isEmpty }
    }

    private let queue = DispatchQueue(label: "peekaboo.release", qos: .utility)
    /// Main thread only.
    private var batch = Batch()

    func add(_ image: DecodedImage?) { if let image { batch.images.append(image) } }
    func add(_ outcomes: [DecodeOutcome]) { batch.outcomes.append(contentsOf: outcomes) }
    /// Any other value whose last release is expensive (a large array the pipeline replaced).
    func retire(_ value: Any) { batch.retired.append(value) }

    /// Release what was collected, then empty `pool` if its free buffers no longer fit `poolLimit` (the memory budget
    /// the cache leaves unused) or `drainPool` is set. The batch is emptied on the queue, so its pixels are freed
    /// there whoever drops the last reference to the batch object.
    func flush(pool: PixelBufferPool, poolLimit: Int, drainPool: Bool = false) {
        guard !batch.isEmpty || drainPool else { return }
        let full = batch
        batch = Batch()
        queue.async {
            full.images.removeAll()
            full.outcomes.removeAll()
            full.retired.removeAll()
            // Released `.metal` buffers went back to the pool just now: the free list counts against the budget too.
            if drainPool || pool.pooledBytes > poolLimit { pool.drain() }
        }
    }

    /// Block until everything flushed so far has been released (tests).
    func wait() { queue.sync {} }
}

/// Decode outcomes handed from the worker threads to the main thread, in completion order.
private final class OutcomeInbox: @unchecked Sendable {
    private let condition = NSCondition()
    private var outcomes: [DecodeOutcome] = []

    func push(_ outcome: DecodeOutcome) {
        condition.lock()
        outcomes.append(outcome)
        condition.broadcast()
        condition.unlock()
    }

    func take() -> [DecodeOutcome] {
        condition.lock(); defer { condition.unlock() }
        let taken = outcomes
        outcomes.removeAll()
        return taken
    }

    /// Wait until an outcome is pending; false when `deadline` passed first.
    func wait(until deadline: Date) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while outcomes.isEmpty {
            if !condition.wait(until: deadline) { return !outcomes.isEmpty }
        }
        return true
    }
}

/// Lets worker threads reach the (main-thread) pipeline without keeping it alive; only dereferenced on main.
private final class WeakPipeline: @unchecked Sendable {
    weak var pipeline: ImagePipeline?
}
