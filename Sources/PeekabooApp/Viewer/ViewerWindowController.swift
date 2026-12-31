import AppKit
import PeekabooCore
import PeekabooRender

/// Borderless windows cannot become key by default; instant full screen needs them to.
final class ViewerWindow: NSWindow {
    /// Headless (tests): the frame stays where it is put, off every screen (`Presentation`).
    var staysOffScreen = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        staysOffScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// One rendered frame, for tracing and the self-test.
struct FrameRecord {
    /// File whose pixels the frame shows (nil = background only).
    let file: ImageFile?
    let tier: Tier?
    /// `Trace.now()` right after the frame was encoded and committed.
    let committed: UInt64
}

/// Finder tags of a file as the HUD shows them (stars, colour label, pick/reject).
struct FileTags: Equatable {
    var names: [String] = []
    var labelNumber = 0
    /// The version of the file they were read from: another app that saves it anew can drop them (#266). Nil: there was no file.
    var version: FileStamp?

    /// Whether they are those of `file` as it is listed now. Two numbers and an ID compared.
    func areOf(_ file: ImageFile) -> Bool {
        guard let version, let listed = FileStamp(file) else { return true }
        return version == listed
    }

    /// HUD text, e.g. `★★★ ⚑ Pick ● Red` (computed once when the tags are read).
    var summary: String { parts.joined(separator: " ") }

    /// Its parts, which VoiceOver says one by one.
    var parts: [String] { flags + (label.map { [$0] } ?? []) }

    /// The stars and the flag.
    var flags: [String] {
        guard !names.isEmpty else { return [] }
        var parts: [String] = []
        // Stars are a tag made of 1–5 copies of one symbol (★ by default, configurable).
        if let stars = names.first(where: { name in
            guard let c = name.first, name.count <= 5, !c.isLetter, !c.isNumber else { return false }
            return name.allSatisfy { $0 == c }
        }) { parts.append(stars) }
        if names.contains("Pick") { parts.append("⚑ Pick") }
        // ✗ is a glyph of the HUD's font: ✕ comes from another font, which costs every HUD update ~0.09 ms.
        if names.contains("Reject") { parts.append("✗ Reject") }
        return parts
    }

    /// The colour that Finder takes for the file's, of those it has.
    var label: String? {
        guard !names.isEmpty || labelNumber != 0 else { return nil }
        let labels = Self.labelNames
        if labelNumber > 0, labelNumber < labels.count { return "● \(labels[labelNumber])" }
        return names.first { labels.dropFirst().contains($0) }.map { "● \($0)" }
    }

    /// Localized Finder label names (index = label number); read once.
    static let labelNames = NSWorkspace.shared.fileLabels
}

extension FileTags {
    /// The tags that `marks`, read of a whole folder at once, come from.
    init(_ marks: CullMarks, star: String) {
        if marks.rating > 0 { names.append(String(repeating: star, count: marks.rating)) }
        if marks.pick { names.append("Pick") }
        if marks.reject { names.append("Reject") }
        labelNumber = marks.labels.numbers.first ?? 0
    }
}

/// One viewer window: owns the renderer, the pipeline and the browsing state, turns key
/// presses, gestures and menu items into actions, and draws the HUD above the image.
final class ViewerWindowController: NSWindowController, NSWindowDelegate, ViewerViewDelegate {
    /// One folder (the opened folder, or an opened file's), or a set opened from several URLs (#91).
    private enum BrowseSource { case none, folder(URL), set(BrowseSet) }

    private let rootView: ViewerRootView
    private let viewerView: ViewerView
    /// The single view's renderer; while compare mode is on it keeps its state and draws nothing.
    private let mainRenderer: Renderer
    /// Compare mode (#104; nil: off): 2 or 4 photos side by side, made when it begins.
    private var compare: ComparePanes? { didSet { hud.paneSize = compare?.paneSize } }
    /// The frame for the panes' canvases held back by the last one (`renderDeferredPanes`).
    private var deferredPanesFrame: DispatchWorkItem?
    /// The renderer of the photo on screen: the single view's, or in compare mode the selected pane's, which the other
    /// panes follow. Zoom, pan, the HUD's zoom and the keys' context go through it.
    private var renderer: Renderer { compare?.selectedRenderer ?? mainRenderer }
    let pipeline: ImagePipeline
    private let configStore: ConfigStore
    private var config: AppConfig { configStore.config }
    private lazy var fileActions: FileActions = {
        let actions = FileActions { [weak self] in self?.configStore.config ?? .default }
        fileActionsMade = actions
        actions.versions = pipeline.ownVersions
        // Work that finishes later (exec:, open-with, make-default) still updates the list and shows its toast.
        actions.onLateResult = { [weak self] result in
            guard let self else { return }
            // What they wait for failed (#125, #229): they go too, and its toast stays.
            if let since = result.endsUndos {
                self.dropWaitingUndos(since)
            } else if result.failed {
                self.dropWaitingUndos(Self.undoBeforeFailed)
            }
            self.tellMarks(result)
            self.handle(result, late: true)
            self.takeWaitingUndos()
        }
        actions.onIdle = { [weak self] in self?.onFileOperationsEnded?() }
        actions.onCommandEnded = { [weak self] in self?.commandEnded() }
        actions.patience = { [weak self] in self?.commandPatience ?? 60 }
        actions.onSidecarWriteBegins = { [weak self] folder in self?.watcher(of: folder)?.ownChangeBegins() }
        actions.onSidecarWritten = { [weak self] write in self?.sidecarWritten(write) }
        // A listing under way may see some of a rename's names (#125): stale, it lists again after the rename.
        actions.onRenameBegins = { [weak self] in
            self?.listingEpoch &+= 1
            self?.renamesFiles = true
        }
        // Tests answer it themselves: a headless viewer never shows the destination picker.
        if presentation == .headless {
            actions.pickDestination = { _ in nil }
            // Nor its delete alert: it asks `confirm`, which a test answers (no, unless it does).
            actions.confirmDelete = { [weak self] message, informative in
                self?.confirm(message, informative, "Delete") ?? false
            }
            // Nor writes over the user's pasteboard: it has one of this process.
            actions.pasteboard = { NSPasteboard(name: NSPasteboard.Name("Peekaboo-headless-\(getpid())")) }
            // Nor opens another app: a test sees what would open (`openedInApp`).
            actions.openFiles = { [weak self] urls, app, completion in
                self?.openedInApp?(urls, app)
                completion(nil)
            }
            // Nor asks for one in a menu (a test gives `pickApp` its answer), nor shows files in Finder.
            actions.pickApp = { _, _ in nil }
            actions.revealFiles = { _ in }
            // Nor the rename sheet: a test answers it (`answerRename`), else it is cancelled.
            actions.askRename = { [weak self] question, _, answer in answer(self?.answerRename?(question)) }
            // Nor the export sheet, likewise (`answerExport`).
            actions.askExport = { [weak self] question, _, answer in answer(self?.answerExport?(question)) }
            // Nor the print panel, and nothing goes to a printer: a test runs the print (`answerPrint`), else it is cancelled.
            actions.runPrint = { [weak self] operation, pages, _ in
                guard let answer = self?.answerPrint else {
                    return pages.printOperationDidRun(operation, success: false, contextInfo: nil)
                }
                answer(operation, pages)
            }
        }
        return actions
    }()
    /// `fileActions`, once a file action made them: nothing runs before that, and a launch does not make them to ask.
    private var fileActionsMade: FileActions?
    /// A headless viewer's rename sheet (#125): what a test types in it, nil to cancel. Tests only.
    var answerRename: ((FileActions.RenameQuestion) -> String?)?
    /// A headless viewer's export sheet (#127): the recipe that a test has it give, nil to cancel. Tests only.
    var answerExport: ((ExportQuestion) -> ExportRecipe?)?
    /// A headless viewer's print (#133): what a test does with it in the print panel's place, nil to cancel. Tests only.
    var answerPrint: ((_ operation: NSPrintOperation, _ pages: PrintPages) -> Void)?
    /// A headless viewer's `file.open_with` (and its batch): the files and the app it would open them in. Tests only.
    var openedInApp: ((_ urls: [URL], _ app: URL) -> Void)?
    /// Main thread: the last file operation running in the background has ended, and its result is shown.
    var onFileOperationsEnded: (() -> Void)?

    /// A file operation runs in the background: a copy, a move to another volume, an undo or redo that copies across
    /// volumes, copying the picks, trashing or moving every reject, and the undo or redo of such a batch.
    var isRunningFileOperation: Bool { fileActions.isBusy }

    /// What a quit waits for (`stopFileOperationsForQuit`): an import (#131) is in it too.
    var fileWork: FileActions.FileWork { fileActions.work }

    /// The app quits: see `FileActions.stopForQuit`. When it waits, no undo that waits begins after what it waits for: the app
    /// would end in the middle of it.
    func stopFileOperationsForQuit(_ done: @escaping @Sendable () -> Void) -> Bool {
        guard fileActions.stopForQuit(done) else { return false }
        dropWaitingUndos("Peekaboo quit before it ended")
        return true
    }
    private let hud: HUD
    private lazy var gate = InteractionGate(
        begin: { [weak self] in self?.renderer.beginInteraction() },
        end: { [weak self] in
            self?.renderer.endInteraction()
            self?.afterGeometryChange()
        })
    private lazy var motion = MotionDriver(view: viewerView)
    /// Paces the animation on screen (idle for stills).
    private let animationClock: AnimationClock
    /// The animated image on screen plays here; nil for stills, which pay nothing.
    private var player: AnimationPlayer?
    /// Frame of `player` on screen (nil: the pipeline's still of frame 0).
    private var shownFrame: Int?
    /// Playback paused because the window is hidden, occluded or minimised: it resumes when the window is visible.
    private var pausedWhileHidden = false
    /// Starts the animation on screen once a skim past it is over.
    private var startAnimationWork: DispatchWorkItem?
    /// The frame of the playing animation whose details full mode shows next (drawn ahead; nil: the next one shown). It
    /// follows playback at most 10 times a second.
    private var frameHUDRefresh: Int?
    /// When full mode last refreshed a playing animation's details, when the last frame was shown and how long after the
    /// one before (`Trace.now()` ns).
    private var frameHUDRefreshed: UInt64 = 0
    private var frameShownAt: UInt64 = 0
    private var framePace: UInt64 = 0

    /// Open requests from the window (drag & drop) and the `app.open` action.
    var onOpenURLs: (([URL]) -> Void)?
    /// Shows the open panel, and says once it is closed whether something was chosen in it.
    var onOpenPanel: ((_ ended: @escaping (Bool) -> Void) -> Void)?
    /// The open panel is up: neither a sheet nor modal, but a question of Peekaboo's too (#134).
    var isOpenPanelUp: () -> Bool = { false }
    /// `app.config` (⌘,): the app's Settings window. Without it, the config file opens in an editor.
    var onOpenSettings: (() -> Void)?
    /// `app.import` (⇧⌘I): the app's import window (#131).
    var onImport: (() -> Void)?

    private var pendingChords: [KeyChord] = []
    /// The swipes, clicks and mouse buttons the keymap has (#129): none by default, so that such an event costs one
    /// lookup in an empty set. Read from the keymap at the first pointer event after launch or a reload.
    private var pointerChords: Set<KeyChord> {
        if let pointerChordsRead { return pointerChordsRead }
        let read = config.keymap.pointerChords
        pointerChordsRead = read
        return read
    }
    private var pointerChordsRead: Set<KeyChord>?
    /// When the window last became key (`NSEvent.timestamp`'s clock): a press from before brought it forward.
    private var keySince: TimeInterval = 0
    private var keyMonitor: Any?
    /// `zoom.hold` held (#110): what ends it, the photo and the zoom and pan to go back to.
    private struct ZoomHold {
        enum Source: Equatable {
            /// The key-up of this key.
            case key(UInt16)
            /// The ⌘-click's button coming up.
            case mouse
            /// The action run again (from a list of actions, where no key is held); a move to another photo drops it.
            case toggle
        }
        var source: Source
        var file: ImageFile?
        let view: Renderer.ViewState
    }
    private var zoomHold: ZoomHold?
    /// File currently on screen and the tier shown for it (nil with a file: its error is shown).
    private var shownFile: ImageFile?
    private var shownTier: Tier?
    /// The shown tier is an early rendition (`DecodedImage.isApproximate`): its exact decode replaces it.
    private var shownApproximate = false
    /// What the shown tier of a camera RAW was made from: a full tier of the other kind replaces it (`view.raw`).
    private var shownRAWSource: RAWSource?
    /// Version of the shown file's contents (nil = not known: opened before its folder was listed).
    private var shownVersion: FileStamp?
    /// Bumped when the shown file's contents change on disk, so the renderer treats the new version as another image.
    private var contentRevision = 0
    /// Neighbours not prepared while skimming are prepared when the skim ends.
    private var prepareAfterSkim: DispatchWorkItem?

    // Browsing
    private var browseSource = BrowseSource.none
    private var openGeneration = 0
    private(set) var listingPending = false
    /// The folders of the set (by item; the folder browsed alone, and the first images of a set: 0) whose photos may lack their
    /// RAW or a sidecar (#217, `awaitsCompanions`) until the folder is listed again, which is asked for: the open's listing may
    /// have read it before the app changed files there, or halfway (`landed`), a photo came into the set without one
    /// (`openUnlistedFileOfSet`), or came back from a redo that failed while the open's was under way.
    private var outdated: Set<Int> = []
    /// Of the other folders, the photos that may lack them until the listing asked for is here: one that could not go and came
    /// back, and those of what was passed over (#229), whose folder may have been listed with one of them halfway there.
    private var outdatedPhotos: [ListedHalfway] = []
    /// What changed files since the open while its listing was under way, a tree's subfolders included.
    private var changedWhileListing: [ChangedFolders] = []
    /// One rescan at a time of what is open (concurrent ones could finish out of order); changes meanwhile list again
    /// after it. Another open ends both (`endTree`): the result of one in flight is dropped when it comes.
    private var rescanInFlight = false
    private var rescanQueued = false
    /// Bumped when a file action changes the browsing set here: a listing started before it is stale.
    private var listingEpoch = 0
    /// The opened file when its folder's listing does not include it (a type the scan skips, a hidden file): it stays
    /// in the set while it is on screen.
    private var unlistedFile: ImageFile?
    /// The browsed folder does not list (macOS privacy protection, its permissions, a card that went away): the text that
    /// says so and how to allow it. The set is the opened image alone: its ends show this instead of "First image" /
    /// "Last image", and the folder is listed again whenever the window becomes key (back from System Settings). nil once
    /// it lists.
    private var refusedListing: String?
    /// Files without pixels whose decode failed (the pipeline never retries them), for the version that failed.
    private var failures: [URL: Failure] = [:]
    private struct Failure {
        let version: FileStamp?
        let reason: String
    }
    private var tags: [URL: FileTags] = [:]
    private var tagSummaries: [URL: String] = [:]
    /// The app's renames (#125) since the set was listed, in order: the next listing takes them, and until then all that is
    /// known by URL (marks, tags, decoded pixels) stays with the names listed (`takeRenames`).
    private var landedRenames: [Renames] = []
    /// ⌘Z and ⇧⌘Z pressed while a rename runs, or before the listing after it (#125), or while the photo that the undo would
    /// bring back is still on its way (#229), in order: each comes after the change before it (`takeWaitingUndos`). One that
    /// fails drops the rest, at once or late. When it is that photo that fails, the undo for it goes and the rest behind it; what
    /// was passed over drops none, and they all go past it, also once it has ended (`FileActions.undosWait`). Another file action
    /// that goes ahead drops all (`runFileAction`), as it would be the one undone, and so does a photo handed to another app
    /// (`handOut`), which goes by its name. None waits longer than `commandPatience`.
    private var waitingUndos: [Pending] = []
    /// A file action runs, and may ask where to or whether to: they wait for the answer too.
    private var holdsUndos = false
    /// The app is renaming files (#125), or has and the browsing set does not list them by their new names yet. The metadata
    /// sweep waits meanwhile (`holdSweep`): it would find no file under the names it was given, and a capture-time order or a
    /// timeline (#205) made then would put those photos last until it had read them.
    private var renamesFiles = false { didSet { holdSweep() } }
    /// The latest tag read asked for each file: an older one that lands later is stale.
    private var tagReadSerials: [URL: Int] = [:]
    private var tagReadSerial = 0

    // Picks and the filter
    /// The browsing set's picks (the Finder tag "Pick") and every file's marks: read off the main thread once per
    /// listing and kept current as the user marks. Empty while `[rating] storage = "none"`.
    private var picks = PickSet()
    /// Moves whenever the flags of files in the browsing set may have changed (a file flagged or unflagged, a folder-wide
    /// read, the picks forgotten), not at a tag read that finds what was known nor when a file leaves the set: the image
    /// list looks up its rows' flags anew only when it moved.
    private var picksRevision = 0
    /// Moves whenever a mark known of a photo browsed may have changed: a flag, a rating or a colour set or read, a folder-wide
    /// read, the marks forgotten.
    private var marksRevision = 0 { didSet { if gridOpen { grid?.tiles.marksChanged() } } }
    /// The names of photos whose tags the app wrote many at a time (`batch.*:meta.*`, #115, its undo and redo): their size, date
    /// and inode are as they were, so the next folder-wide read, which is due, is told. Until it lands, a photo's own tag read
    /// leaves its marks to it: they show together, and a filtered set is made once.
    private var picksToRead: Set<String> = []
    /// They wait for that read since a batch, its undo or its redo ended: the marks known are those of before it (`marksKnown`).
    private var marksDue = false
    /// The toast of what set them, while it waits: when the filter keeps no photo by the new marks, that joins it.
    private var marksToast: (shown: Int, text: String, seconds: TimeInterval)?
    /// The filter (#98; nil: every photo): `pipeline.files` holds the photos of `allFiles` it keeps, in their order, plus
    /// the photo on screen when it does not match (its marks changed there, or the filter began on it) until the user
    /// moves on. The picks-only view (`view.picks_only`) is the filter `.picks`.
    private var filter: BrowseFilter?
    /// The filter began before the marks it goes by were known (`marksKnown`): how many photos it keeps, their read says.
    private var filterAwaitsMarks = false
    /// What the HUD and the toasts call the filter (`BrowseFilter.name`), made when it changes, never per navigation.
    private var filterName = ""
    /// The whole browsing set while a filter is on (otherwise that is `pipeline.files`).
    private var allFiles: [ImageFile] = []
    /// The listing the picks were last read for, as it was listed then (sizes, dates, inodes): the next read of the
    /// folder reads only the files that are new or changed since. Empty until the first read of the folder lands.
    private var picksListing: [ImageFile] = []
    /// Files the viewer took out of the browsing set (moved away, trashed) since the folder was opened: one that comes
    /// back (Finder, Put Back) is read again rather than taken for what it was before it left.
    private var picksForgotten: Set<URL> = []
    /// The same, for the files a batch took out (every reject): kept as the lookups the batch made, whose URLs the folder's
    /// read adds to `picksForgotten` on its own queue (4,000 URLs hashed: 1.8 ms of the main thread).
    private var picksForgottenBatches: [NamedFiles] = []
    /// The RAWs that give their tags to no JPEG any more (`FileOperations.readPicks`), of all that was browsed since the launch.
    private var settledRAWs: Set<URL> = []
    /// Drops the result of a folder-wide read that a newer listing (or another folder) replaced.
    private var picksReadGeneration = 0
    /// The read of the folder's tags begun last by `readPicks`, and the one that another is to follow (`readNewPicks`).
    private var picksRead = 0
    private var picksReadToFollow = 0
    /// The generation of the toast that shows the progress of copying the picks: a newer toast (another action's)
    /// stops the progress toasts, so they never hide what the user did meanwhile.
    private var progressToast: Int?
    private var lastAppliedRatingStorage: AppConfig.RatingStorage?
    private var lastAppliedRatingXMP: Bool?
    /// `[rating] auto_advance` for this session (`meta.auto_advance` flips it): the keymap is built with the config's
    /// value, and a key press adds or drops the step of a plain rating, label or flag key when the two differ.
    private var autoAdvance = false
    private var lastAppliedAutoAdvance: Bool?

    // Bursts (#106)
    /// The burst view (`view.bursts`): next, previous, Home, End and the jumps stay within the burst on screen, and the
    /// HUD says where in it the photo is. A flag of the session: the browsing set stays as it is, so nothing decoded is
    /// let go and the prefetch reaches across the burst's ends, where `nav.next_burst` goes.
    private(set) var burstView = false
    /// The bursts of `pipeline.files` as of its `revision`, the folder opened (`open`) and the gap they were made with;
    /// nil until a burst key, the burst view or the thumbnail grid first asks for them (`followsBursts`). Made off the main thread.
    private var madeBursts: (bursts: Bursts, revision: Int, open: Int, gap: Double)?
    /// A burst key or the burst view asked for bursts: from then on they are made again, off the main thread, as the set
    /// and the capture times the metadata sweep reads change, and the next and previous burst's first photos are
    /// prefetched (`ImagePipeline.prefetchHints`). Nothing is made or hinted before.
    private var burstsWanted = false {
        didSet {
            guard burstsWanted, !oldValue else { return }
            installPrefetchHints()
        }
    }
    private var makingBursts = false
    /// The thumbnail grid asked for bursts: they are begun in the next turn.
    private var gridAsksForBursts = false
    /// The set or the capture times changed while bursts were being made: make them again once they land.
    private var burstsOutdated = false
    /// Counts the bursts that landed and differ from those before, or are the first for another set (the neighbours'
    /// lines in the burst view follow it).
    private var burstsChanges = 0
    /// A burst key, or a step past the panes whose order is known (`step(to:)`), pressed before the bursts were made: it runs
    /// when they land.
    private var pendingBurstStep: Pending? { didSet { oldValue?.drop() } }
    private var lastAppliedBurstGap: Double?
    /// Where bursts are made: a walk of the set, one lookup per photo (~1 ms for 5,000), never on the main thread (internal
    /// for tests, which hold it to see the viewer before they land).
    static let burstQueue = DispatchQueue(label: "peekaboo.bursts", qos: .utility)

    // Capture-time order (#119)
    /// Seconds added to each camera's capture times for the capture-time order (`view.sync_clock`), by
    /// `CaptureMetadata.camera`: in memory only, for the session. Each in both bases, the cameras' clock times and their
    /// UTC moments (they differ by the cameras' time zones), as the photos of the set decide which one the order uses
    /// (`CaptureTimes.usesUTC`) and a photo read later can change it.
    private var clockOffsets: [String: Double] = [:]
    private var clockOffsetsUTC: [String: Double] = [:]
    /// The photo `view.sync_clock` took as the reference: its camera and its capture time with its camera's offset, on
    /// its clock and in UTC (the clock time when it gives no offset from UTC).
    private var clockReference: (file: ImageFile, camera: String, clock: Double, utc: Double)?

    // Slideshow (#123)
    /// The slideshow while it plays (`view.slideshow`); nil, as it is unless started, costs nothing: no timer runs.
    private var slideshow: Slideshow?
    private struct Slideshow {
        /// The next step, `[slideshow] interval` after the last.
        var step: DispatchWorkItem?
        /// Played shuffled: the browsing set in its own order, put back when the show stops. Folder changes wait until
        /// then (`rescanQueued`, `setRescans`), since they are compared with the set in its order.
        var shuffled: ShuffledSet?
        /// Keeps the display awake while nobody touches the Mac (`ProcessInfo.beginActivity`), until the show stops.
        var activity = DisplayActivity()
        /// Stops the show when the app is hidden (a minimized window stops it in `windowDidMiniaturize`).
        var hidden: NSObjectProtocol?
    }
    /// The slideshow's `ProcessInfo` activity, which keeps the display awake: begun and ended on a serial utility queue,
    /// in that order, since each call may wait for the power daemon (on the main thread, a start in order cost 3 ms more
    /// on an efficiency core with them).
    private final class DisplayActivity {
        private static let queue = DispatchQueue(label: "peekaboo.slideshow.activity", qos: .utility)
        private var token: NSObjectProtocol?

        func begin() {
            Self.queue.async { [self] in
                token = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated],
                                                              reason: "Slideshow")
            }
        }

        func end() {
            Self.queue.async { [self] in
                if let token { ProcessInfo.processInfo.endActivity(token) }
                token = nil
            }
        }
    }

    /// A trackpad gesture or wheel turn that stopped the slideshow, as `Trace.now()`: its later events (its momentum
    /// too) do nothing, until one comes after a pause (`swallowsGesture`); 0: none.
    private var stoppingGestureAt: UInt64 = 0

    private var loadingWork: DispatchWorkItem?
    private var navigationStart: UInt64 = 0
    /// The main thread's share of the last navigation before the image swap (internal for tests): the pipeline's
    /// navigation and the change of a filtered set the photo left (the trace's `nav main thread: pipeline`).
    private(set) var lastNavigationPipelineMs = 0.0
    private var lastAppliedHUDMode: AppConfig.HUDMode?
    private var lastAppliedBackground: String?
    private var lastAppliedKeepZoom: Bool?
    private var lastAppliedEmbeddedJPEG: Bool?
    private var lastAppliedPairRawJPEG: Bool?
    private var lastAppliedSort: FileOrder?
    private var lastAppliedMergeFolders: Bool?
    /// `[general] pair_raw_jpeg` or `sort` changed while a folder was listing, which may have read it before: listed
    /// again then.
    private var listingRulesChangedWhileListing = false
    private var lastAppliedPixelGrid: Bool?
    /// The faces found around the photo on screen (#105), made at the first search: nothing at launch.
    private var faceIndexMade: FaceIndex?
    /// How `FaceIndex` finds faces (tests give their own, before the first search).
    nonisolated(unsafe) var detectFaces: FaceIndex.Detect = { FaceDetector.faces(in: $0) }
    /// The face `zoom.face` zoomed in on last, by its place in the photo's faces (left to right).
    private var faceCursor: (url: URL, index: Int)?
    /// The zoom that waits for what it zooms to on this photo, not known yet when its key was pressed: `zoom.face` for
    /// the faces, `zoom.af_point` for the AF point (#117). Another key, a zoom, a pan or another photo drops it.
    private var pendingZoom: Pending? { didSet { oldValue?.drop() } }
    /// The AF points `zoom.af_point` read (#117), by file and version: in fractions of the picture as shown, nil when the
    /// photo has none. Read when the key is first pressed on a photo: nothing at launch or while browsing.
    private var afPoints: [URL: (version: String, area: CGRect?)] = [:]
    /// How `zoom.af_point` reads a file's AF point from its maker notes (tests give their own).
    nonisolated(unsafe) var readAFPoint: @Sendable (URL) -> CGRect? = { AFPoint.read($0) }
    /// Reads the tags of one photo (`loadTags`), off the main thread. Internal for tests.
    nonisolated(unsafe) var readTags: @Sendable (URL) -> FileOperations.Tags = { FileOperations.tags(of: $0) }
    /// Re-lists the browsed folder when Finder (or anything else) adds, removes or renames files (internal for tests).
    var folderWatcher: FolderWatcher?

    // Trees (#120)
    /// The subfolders of the folder opened are being listed (`[general] recursive`): their images join the set in
    /// batches (`appendTreeBatch`) and the HUD counts them (`12/340…`); what needs the whole set (the picks' read, the
    /// picks-only view, the watcher's rescans) waits for the end (`finishTree`). Nil when nothing is listed.
    private var treeListing: TreeListing?
    private struct TreeListing {
        /// When the folder was opened.
        let started: UInt64
    }
    /// Stops the listing of the tree opened last: another open cancels it.
    private var treeCancellation: ListingCancellation?
    /// The folder opened alone with its subfolders (`[general] recursive`), as opened: while it browses as one folder (it
    /// has no subfolder the tree lists), its rescans look for new ones; refused, it opens again once it may be read.
    private var openedTree: URL?
    /// Watches every folder of a tree, with one FSEvents stream (a vnode watcher per folder would hold a descriptor each).
    private var treeWatcher: TreeWatcher?
    /// The folders of the tree whose entries changed, by path (as FSEvents spells them; nil: every folder), found
    /// among the set's folders when their rescan starts.
    private var treeChanges: Set<String>? = []
    /// The folders the file operations of this session made (a move or a copy to a new folder): a tree leaves them out,
    /// so that a photo moved there leaves the set, as it leaves one folder (`FolderTree.Skips`). The slots' and the
    /// keymap's relative destinations (`./_keep`) are left out whatever made them.
    private var madeFolders = FolderTree.Skips()
    /// The bounds of a tree's listing (internal for tests).
    var treeBounds = (images: FolderTree.maximumImages, folders: FolderTree.maximumFolders)
    /// Called on the listing's thread as the rest of an open is about to be listed: a tree's subfolders after its first
    /// images, or a set after its first folder (tests hold the listing there, and look at what shows meanwhile).
    var beforeListingRest: (@Sendable () -> Void)?
    /// The subfolders of the folder opened are still listing (internal for tests).
    var isListingTree: Bool { treeListing != nil }
    /// How the listing of the tree opened last went (internal for tests and the trace): its batches and the most
    /// CPU time of the main thread one took, and once it ended, what it listed.
    private(set) var treeStats = TreeStats()
    struct TreeStats {
        var batches = 0
        var longestBatchMs = 0.0
        var ended = false
        var images = 0
        var folders = 0
        var capped = false
    }

    /// True while the app is still launching (until `applicationDidFinishLaunching`): `open` then lists the folder,
    /// waits for the first tier on the main thread and presents it at once, because AppKit's launch does not
    /// service the main queue for ~70 ms (`finishLaunching`, the open-documents event).
    var presentsSynchronously = false
    /// In front and key, or out of sight for tests (`.headless`).
    let presentation: Presentation

    // Image list
    /// Window state kept across launches (whether the image list is open): the app's defaults, in memory for tests.
    var uiState: ViewerUIState
    private var imageListOpen: Bool
    /// Built the first time the list opens, never at launch (`syncImageList`).
    private var imageList: ImageListPanel?
    private var imageListBuildScheduled = false
    /// Makes the list's thumbnails, off the main thread (tests pass their own).
    nonisolated private let thumbnailMaker: ThumbnailLoader.Maker?

    // Resume (#100)
    /// Where each folder was left: the photo on screen is remembered once it has been on screen a moment, when the
    /// window closes, before another folder opens and at quit, and opening the folder starts at it (`[view] resume`).
    /// nil: nothing is remembered (a headless viewer that is given none: tests; the self-test and scripted runs).
    private let resumeStore: ResumeStore?
    /// The folder browsed in the store (`ResumePositions.key(_:volume:)`), from its listing: nil before it is listed,
    /// for a set of several folders, and without a store.
    private var resumeKey: String?
    /// Tells the volume of the folder listed (internal for tests).
    var volumeIdentifier = VolumeIdentifier.system
    /// The photo remembered last for the folder browsed, as it was then (nil: none yet).
    private var rememberedFile: ImageFile?
    /// The browse leaves the folder's position as it is until the user moves to another photo: the open put the folder
    /// on a photo she did not browse to. A file opened from Finder, Open Recent or a drop (to send it, say) is not where
    /// a cull stopped; and when the photo the folder was left on is not there as it was (the next shoot imported into
    /// the folder, another card on a volume without an identity, the photo edited), the position stays for the folder
    /// that was there.
    private var holdsPosition = false
    /// The toast that says where the folder resumed, for the first frame of its photo (`show`).
    private var resumeToast: (file: ImageFile, index: Int, count: Int)?
    /// What is opened was browsed a moment ago (`Left`): the photo that showed then.
    private var returnsTo: URL?
    /// A pause is awaited (`afterPause`): the photo on screen is remembered then, and `pausedWork` runs.
    private var pauseScheduled = false
    private var pausedWork: [() -> Void] = []
    /// A pause: `pauseDelay` after the photo on screen changed (or work was queued), at a moment `quietTime` after the
    /// last navigation, so that nothing of it lands in a skim or between two quick steps (internal for tests).
    var pauseDelay: TimeInterval = 2
    var quietTime: TimeInterval = 0.5
    /// When what the watchers report is listed (`folderChanged`; internal for tests, as its clock is).
    var rescanPace: RescanPace
    var paceClock = Trace.now
    private let paceCheck = Reminder()
    /// The folders to look at once more (`lookAgain`), and when; `looksAgain`: the next listing does.
    private var foldersToLookAt: Set<String> = []
    private let nextLook = Reminder()
    private var looksAgain = false

    // Full screen and chrome
    private var instantFullscreen: (frame: NSRect, style: NSWindow.StyleMask)?
    private var lastPointerMove: UInt64 = 0
    private var idleTimer: Timer?
    private var chromeHidden = false

    // Gestures
    private var magnifying = false
    private var dragging = false
    private var dragVelocity = CGVector.zero
    private var lastDragEvent: UInt64 = 0
    /// The time of a drag's events, which its fling is as fast as (internal for tests).
    var dragClock = Trace.now
    /// How far a press that may still be a click has moved (`dragBy` `.mayBegin`), for the drag it may become to catch up;
    /// nil: there is no such press.
    private var pressMoved: CGVector?

    // Rendering
    private var renderScheduled = false
    private var frameCounter = 0
    private var frames: [Int: FrameRecord] = [:]
    /// Observers for the self-test / tracing (main thread). Presentation time is `CACurrentMediaTime`-based; 0 = dropped.
    var onFramePresented: ((FrameRecord, CFTimeInterval) -> Void)?
    var onFrameCommitted: ((FrameRecord) -> Void)?
    /// Attach presented handlers to every drawable (on with `PEEKABOO_TRACE=1` and in the self-test).
    var tracksFrames = false { didSet { configureFrameTracking() } }

    private var memoryPressure: DispatchSourceMemoryPressure?
    /// The window is closed and the app stays resident: the pipeline keeps a small cache and decodes nothing ahead
    /// until the next open (`pipelineConfig(_:base:closed:)`).
    private var isClosed = false
    private var observers: [NSObjectProtocol] = []
    /// Speaks the photo on screen and the toasts (#128); nil while VoiceOver is off.
    private var voiceOver: VoiceOver?
    private var voiceOverObserver: NSKeyValueObservation?

    /// The name the window's frame is saved and restored under: none when headless, so that no test's resize sizes
    /// the next tests' windows (#182).
    static func frameAutosaveName(for presentation: Presentation) -> String {
        presentation == .headless ? "" : "PeekabooViewer"
    }

    /// `uiState`: where window state is kept across launches; by default the app's defaults, in memory when headless.
    /// `resumeStore`: where each folder's position is kept (nil: nowhere). `thumbnailMaker`: how the image list makes its
    /// thumbnails, and `decoder` the pipeline's decoder (tests pass their own).
    init(configStore: ConfigStore, presentation: Presentation = .interactive, uiState: ViewerUIState? = nil,
         resumeStore: ResumeStore? = nil, thumbnailMaker: ThumbnailLoader.Maker? = nil,
         decoder: ImageDecoder = ImageIODecoder()) {
        self.configStore = configStore
        self.presentation = presentation
        self.uiState = uiState ?? (presentation == .headless ? .inMemory() : .standard)
        self.resumeStore = resumeStore
        self.thumbnailMaker = thumbnailMaker
        rescanPace = RescanPace(interval: presentation == .headless ? 0 : 2)
        imageListOpen = self.uiState.isImageListOpen()
        NSWindow.allowsAutomaticWindowTabbing = false
        let window = ViewerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        // Restores the frame saved under the name; named again after `super.init`, which clears it on macOS 26 (#189).
        window.setFrameAutosaveName(Self.frameAutosaveName(for: presentation))
        if window.frame.origin == .zero { window.center() }
        window.staysOffScreen = presentation == .headless

        rootView = ViewerRootView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        // Open at the last quit: the first frame already fits beside the list, which is built after it.
        if imageListOpen { rootView.sidebarWidth = ImageListPanel.width }
        viewerView = rootView.viewerView
        window.contentView = rootView
        let hearsPressure = presentation != .headless
        mainRenderer = Renderer(layer: viewerView.metalLayer, monitorsMemoryPressure: hearsPressure)
        hud = HUD(parent: viewerView.overlayLayer)
        animationClock = AnimationClock(view: viewerView)
        let pool = PixelBufferPool(device: RenderContext.shared.device)
        var pipelineConfig = Self.pipelineConfig(
            configStore.config, base: PipelineConfig(screenLongSide: Self.largestScreenLongSide()))
        pipelineConfig.monitorsMemoryPressure = hearsPressure
        pipeline = ImagePipeline(decoder: decoder, pool: pool, config: pipelineConfig)
        super.init(window: window)
        window.setFrameAutosaveName(Self.frameAutosaveName(for: presentation))
        // Tests answer it themselves: a headless viewer never shows an alert, the share picker or a drag.
        if presentation == .headless {
            confirm = { _, _, _ in false }
            showSharePicker = { _, _, _ in }
            viewerView.beginDragOut = { _, _ in }
        }
        window.delegate = self
        rootView.delegate = self
        viewerView.delegate = self
        mainRenderer.onNeedsDisplay = { [weak self] in self?.setNeedsRender() }
        mainRenderer.onPresent = { [layer = viewerView.metalLayer] in layer.track($0) }
        // The info overlay is drawn in the frame (in compare mode, in the selected pane's). A box drawn later (a line not
        // prepared ahead) asks for a frame, unless another one comes first (`overlayChanged`).
        hud.onOverlay = { [weak self] boxes in
            guard let self else { return }
            if let compare = self.compare { compare.overlay = boxes } else { self.mainRenderer.overlay = boxes }
        }
        hud.onNeedsFrame = { [weak self] in self?.overlayChanged() }
        pipeline.onDecoded = { [weak self] file, image in self?.decoded(image, for: file) }
        pipeline.onFailed = { [weak self] file, error in self?.failed(file, error) }
        pipeline.onDeselected = { [weak self] in
            DispatchQueue.main.async { if let self, self.gridOpen { self.syncGrid() } }
        }
        pipeline.isGone = { FileActions.gone($0) != nil }
        pipeline.isBeingWritten = { [weak self] in self?.fileActionsMade?.writing == $0.url }
        // A batch of capture times and ratings (at most every 0.5 s while the sweep reads, #168): the ratings it found
        // (#108), the bursts, if asked for (#106), and the capture-time order once every time is read (#119).
        pipeline.onCaptureMetadata = { [weak self] in
            guard let self else { return }
            self.takeCapturedRatings()
            self.makeBursts()
            if self.sortsByCapture { self.orderByCapture(again: FolderScanner.captures != nil) }
        }
        // In compare mode a pan key moves each pane by its own share (the panes follow the selected one).
        motion.viewport = { [weak self] in
            self?.compare?.paneSize ?? self?.viewerView.bounds.size ?? CGSize(width: 1000, height: 700)
        }
        motion.onPan = { [weak self] delta in
            guard let self else { return }
            self.renderer.pan(by: delta)
            self.renderFrame()
        }
        motion.onActiveChanged = { [weak self] active in
            if active { self?.gate.acquire() } else { self?.gate.release() }
        }
        animationClock.onTick = { [weak self] target, period in self?.animationTick(target: target, period: period) }
        installKeyMonitor()
        installSystemObservers()
        tracksFrames = Trace.enabled
        apply(configStore.config)
        viewerViewDidResize(viewerView)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    deinit {
        if pauseScheduled { ProcessInfo.processInfo.enableSuddenTermination() }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        memoryPressure?.cancel()
        motion.invalidate()
        animationClock.invalidate()
        player?.stop()
    }

    /// Apply a (re)loaded configuration.
    func apply(_ config: AppConfig) {
        applySwitches(config)
        pointerChordsRead = nil
        // Only a changed value overrides what the user picked at run time (`zoom.keep`, `view.background`, `view.hud`,
        // `view.pixel_grid`).
        if lastAppliedKeepZoom != config.keepZoom {
            lastAppliedKeepZoom = config.keepZoom
            renderer.keepZoom = config.keepZoom
        }
        let fit: ZoomMode = config.fit == .shrink ? .shrinkToFit : .fit
        if renderer.fit != fit {
            let showsFit = renderer.zoomMode == renderer.fit
            renderer.fit = fit
            // The photo on screen at the fit before takes the new one; the neighbours open at it (`updateHUD` below
            // draws their lines again). Before the first photo too: with `keep_zoom` the first one opens at the zoom
            // mode the renderer holds, which must then be this fit.
            if showsFit {
                if renderer.image != nil { zoom(fit) } else { renderer.setZoom(fit) }
            }
        }
        if lastAppliedBackground != config.background {
            lastAppliedBackground = config.background
            renderer.settings.background = Background(rawValue: config.background) ?? .black
        }
        if lastAppliedPixelGrid != config.pixelGrid {
            lastAppliedPixelGrid = config.pixelGrid
            renderer.settings.pixelGrid = config.pixelGrid
        }
        if renderer.settings.exposureStops != config.exposureBoost { renderer.settings.exposureStops = config.exposureBoost }
        if !config.faceZoom { faceIndexMade?.cancel(pipeline: pipeline) }
        let refine = Double(max(config.refineDelayMs, 0))
        if renderer.settings.refineDelayMs != refine { renderer.settings.refineDelayMs = refine }
        // The high-quality pass's kernel (#114): a change re-renders the canvas once, at the next frame.
        if renderer.settings.filter != config.resampleFilter { renderer.settings.filter = config.resampleFilter }
        if renderer.settings.sharpness != config.sharpness { renderer.settings.sharpness = config.sharpness }
        if renderer.settings.antiRinging != config.antiRinging { renderer.settings.antiRinging = config.antiRinging }
        if lastAppliedHUDMode != config.hud {
            hud.mode = config.hud
            lastAppliedHUDMode = config.hud
        }
        hud.style = HUDStyle(fontSize: config.hudFontSize)
        grid?.textSize = hud.style
        compare?.textStyle = hud.style
        if lastAppliedAutoAdvance != config.autoAdvance {
            lastAppliedAutoAdvance = config.autoAdvance
            autoAdvance = config.autoAdvance
        }
        if lastAppliedBurstGap != config.burstGap {
            // Bursts made before were made with the gap before: made again (only while somebody follows them).
            lastAppliedBurstGap = config.burstGap
            makeBursts()
        }
        if lastAppliedRatingStorage != config.ratingStorage {
            // Picks follow the tag storage: turned off, they are forgotten; turned on, the folder's tags are read.
            let changed = lastAppliedRatingStorage != nil
            lastAppliedRatingStorage = config.ratingStorage
            if changed, config.ratingStorage == .finderTags { readPicks() } else if changed { forgetPicks() }
        }
        if lastAppliedRatingXMP != config.ratingXMP {
            // The files' own ratings join the marks or leave them: every file's marks are read again (#108).
            let changed = lastAppliedRatingXMP != nil
            lastAppliedRatingXMP = config.ratingXMP
            if changed, config.ratingStorage == .finderTags {
                forgetPicks()
                readPicks()
            }
        }
        applyPipelineConfig(config)
        if lastAppliedPairRawJPEG != config.pairRawJPEG {
            // Every listing reads it (#107): the set is listed again, pairs joined or split, the photo on screen kept.
            let changed = lastAppliedPairRawJPEG != nil
            lastAppliedPairRawJPEG = config.pairRawJPEG
            FolderScanner.pairsRawJPEG = config.pairRawJPEG
            if changed, listingPending { listingRulesChangedWhileListing = true } else if changed { rescanFolder() }
        }
        if lastAppliedSort != config.sort {
            // Every listing arranges its folder in it (#118): the set is listed again, off the main thread, and taken in
            // one `setFiles` (the photo on screen and every decoded tier kept).
            let changed = lastAppliedSort != nil
            lastAppliedSort = config.sort
            FolderScanner.order = config.sort
            // By capture time (#119): the times the sweep has read, if it has read them all (else name order until then).
            setCaptureTimes(config.sort.isByCapture && pipeline.isMetadataComplete)
            setReorders = true
            if changed, listingPending { listingRulesChangedWhileListing = true } else if changed { rescanFolder() }
        }
        if lastAppliedMergeFolders != config.mergeFolders {
            // The folders of the set become one timeline, or lie one after another again (#205): sorted off the main
            // thread, nothing listed. A set that is still listing is merged once its capture times are read.
            let changed = lastAppliedMergeFolders != nil
            lastAppliedMergeFolders = config.mergeFolders
            if changed {
                setReorders = true
                rescanSet([])
            }
        }
        if lastAppliedEmbeddedJPEG != config.embeddedJPEG {
            // A RAW zoomed in on screen gets the other full tier; the one shown stays until it lands.
            lastAppliedEmbeddedJPEG = config.embeddedJPEG
            requestFullResolutionIfNeeded()
        }
        if hud.isHelpVisible { hud.setHelp(KeyLabels.helpSections(config.keymap)) }
        if instantFullscreen != nil, let screen = window?.screen { rootView.topInset = notchInset(screen) }
        updateHUD()
    }

    /// Show a toast (e.g. a config error) for `seconds`.
    func toast(_ text: String, seconds: TimeInterval = 1.2) { hud.showToast(text, seconds: seconds) }

    /// `[decode]` and `[debug]`: process-wide flags the decode lanes and the trace read, set here once per apply (the
    /// environment variables force them). A change of `hdr` decodes the gain-map and PQ / HLG photos again; the one on
    /// screen keeps its pixels until its new sharp tier lands, which swaps in place (same geometry).
    private func applySwitches(_ config: AppConfig) {
        if ImageIODecoder.usesFastPath != config.fastPath { ImageIODecoder.usesFastPath = config.fastPath }
        let trace = config.trace || Trace.forcedByEnvironment
        if Trace.enabled != trace {
            Trace.enabled = trace
            tracksFrames = trace || onFramePresented != nil
        }
        let hdr = config.decodeHDR || ImageIODecoder.hdrForcedByEnvironment
        guard ImageIODecoder.decodeHDR != hdr else { return }
        ImageIODecoder.decodeHDR = hdr
        pipeline.redecode { info, tier in info.hasHDRRendition && tier != .preview }
        if let file = shownFile, let tier = shownTier, tier > .preview, pipeline.info(for: file)?.hasHDRRendition == true {
            shownTier = .preview  // so that the new sharp tier replaces what is on screen
        }
        Trace.log("HDR decoding \(hdr ? "on" : "off"): gain-map and PQ / HLG images decode again")
    }

    /// The pipeline configuration for `config` and the window state.
    private func applyPipelineConfig(_ config: AppConfig) {
        let pipelineConfig = Self.pipelineConfig(config, base: pipeline.config, closed: isClosed)
        if pipelineConfig != pipeline.config { pipeline.updateConfig(pipelineConfig) }
    }

    /// The window is showing again: back to the full cache budgets and prefetch.
    private func wakeFromClosed() {
        guard isClosed else { return }
        isClosed = false
        applyPipelineConfig(config)
    }

    // MARK: Opening

    /// Show `urls`: one file browses its folder, a folder browses its images, several URLs browse the images of every
    /// folder and file among them (`openSet`).
    func open(_ urls: [URL]) { open(urls, front: true, at: nil) }

    /// `front`: bring the window to the front. `photo`: show what was left before (`Left`), on this photo; `asSet`: also one URL alone is a
    /// set's.
    private func open(_ urls: [URL], front: Bool, at photo: ImageFile?, asSet: Bool = false) {
        guard let first = urls.first else { return }
        // Before anything is looked up in the set, which a shuffled slideshow holds in another order (#123).
        stopSlideshow(toast: nil)
        rememberPosition()  // the photo browsed to, before this open takes its place (of the folder being left)
        wakeFromClosed()
        if urls.count == 1, !asSet, let index = indexInBrowsingSet(first) {
            openWithinBrowsingSet(index)
            return
        }
        if urls.count == 1, !asSet, openUnlistedFileOfSet(first) { return }
        let opened = Trace.now()
        leaveSet(undos: "A folder was opened first: nothing done")
        let generation = openGeneration
        listingPending = true
        returnsTo = photo?.url
        if urls.count > 1 || asSet { return openSet(urls, generation: generation, opened: opened, front: front) }
        // First pixel first: decode the opened file before listing its folder, and submit that decode before the
        // window is ordered in and flushed (window-server work it can overlap). Decide "file or folder" from the URL
        // alone (no file-system access on the main thread). A file of a type the folder listing skips (an SVG, a
        // document) is opened as itself too: it shows its error, not another image of its folder.
        let singleFile = urls.count == 1 && !first.hasDirectoryPath
        // The folder's position is looked up where it is listed, with its volume: a folder opened again starts at the
        // photo it was left on (`[view] resume`). A file opens as itself, and leaves the position as it is until the
        // user moves on from it.
        let resume = resumeStore.map {
            ResumeQuery(positions: $0.lookup, resumes: !singleFile && config.resume, volume: volumeIdentifier)
        }
        let position = singleFile ? nil : photo.map { ResumePosition($0, under: first.path) }
        if singleFile {
            holdsPosition = true
            browseSource = .folder(first.deletingLastPathComponent())
            beginNavigation()
            replaceFiles([Self.placeholder(for: first)], index: 0)
        } else {
            browseSource = .folder(first)
        }
        let folder = currentFolder
        // The watcher of another folder browsed before would only ask for a rescan meanwhile.
        if folderWatcher?.directory != folder { folderWatcher = nil }
        // A folder opened alone with `[general] recursive` (#120): its own images are listed first, as one folder's,
        // then its subfolders' (`listTree`). The lister is a value: building it touches nothing.
        let tree = singleFile || !config.recursive ? nil
            : FolderTree.Lister(root: first, config: config, skipping: madeFolders, maximumImages: treeBounds.images,
                                maximumFolders: treeBounds.folders)
        openedTree = tree == nil ? nil : first
        if tree != nil { treeCancellation = ListingCancellation() }
        let cancellation = treeCancellation
        if front {
            showWindow(nil)
            makeKeyAndOrderFront()
        }
        hud.setMessage(nil)
        let synchronous = presentsSynchronously
        if synchronous {
            // Hand the window to the window server now, so the first frame can reach the glass before AppKit
            // finishes launching.
            CATransaction.flush()
        }
        /// On the listing's thread, once the first images are handed over (`first`), or what is still to list before
        /// them (`pending`: the folders up to the photo a tree was left on, which shows meanwhile; at launch, the rest of
        /// the search for the first images), applied as the listing: the tree's other folders, in batches.
        let rest = { [weak self, beforeListingRest] (first: Listing?, pending: PendingStart?, lister: FolderTree.Lister?) in
            var lister = lister
            var listing = first
            // The event the tree's watcher starts from, taken before its subfolders are listed (`list`); at launch here,
            // after the first frame: it asks fseventsd (~10 µs, the first time in a process 0.1–0.2 ms).
            let since = (pending?.since ?? first?.tree?.since) ?? TreeWatcher.currentEvent
            if let pending, let folder {
                let prefix = Self.listPending(pending, folder: folder, since: since, tree: &lister,
                                              cancellation: cancellation)
                DispatchQueue.main.async {
                    guard let self, generation == self.openGeneration else { return }
                    self.applyListing(prefix, urls: urls, singleFile: false, opened: opened)
                }
                listing = prefix
            }
            guard var lister, let start = listing?.tree, start.continues, let cancellation else { return }
            beforeListingRest?()
            Self.listTree(&lister, after: start, since: since, cancellation: cancellation) { message in
                DispatchQueue.main.async { self?.treeListed(message, generation: generation) }
            }
        }
        if singleFile {
            presentCurrent()
            if synchronous { presentFirstFrameNow() }
        } else if synchronous {
            // Launched with a folder: list it in this turn (getattrlistbulk, ≈ 0.2 ms per 100 files) instead of
            // in a main-queue turn that AppKit's launch delays by ~70 ms. Its subfolders follow off the main thread,
            // and so does a long search for the first images of a folder that has none (`launchSearch`).
            var lister = tree
            var pending: PendingStart?
            let listing = Self.list(urls, folder: folder, resume: resume, at: position, tree: &lister, pending: &pending,
                                    cancellation: cancellation, launch: true)
            if let pending {
                if let photo = pending.photo { showResumed(photo) } else { updateHUD() }
            } else {
                applyListing(listing, urls: urls, singleFile: false, opened: opened)
            }
            presentFirstFrameNow()
            if pending != nil || listing.tree?.continues == true {
                let first = pending == nil ? listing : nil
                DispatchQueue.global(qos: .userInitiated).async { rest(first, pending, lister) }
            }
            return
        }
        updateHUD()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lister = tree
            var pending: PendingStart?
            let listing = Self.list(urls, folder: folder, resume: resume, at: position, tree: &lister, pending: &pending,
                                    cancellation: cancellation)
            DispatchQueue.main.async {
                guard let self, generation == self.openGeneration else { return }
                if let pending {
                    if let photo = pending.photo { self.showResumed(photo) }
                } else {
                    self.applyListing(listing, urls: urls, singleFile: singleFile, opened: opened)
                }
            }
            // The subfolders, on this thread: their batches follow the first images on the main queue.
            rest(pending == nil ? listing : nil, pending, lister)
        }
    }

    /// The set browsed is left: nothing that is known of it, or still comes of it, is another's. `undos`: what is said to those that
    /// wait for it.
    private func leaveSet(undos: String) {
        leaveCompare(present: false)  // another folder or set opens in the single view
        rememberedFile = nil
        resumeKey = nil
        holdsPosition = false
        resumeToast = nil
        returnsTo = nil
        openGeneration += 1
        endTree()  // another open stops the listing of the tree opened before, and the watchers of the set before
        failures.removeAll()
        unlistedFile = nil
        takenWhileListing = []
        restoredWhileListing = []
        changedWhileListing = []
        noneOutdated()
        refusedListing = nil
        if case .none = browseSource {} else {
            // The names the set before listed go with it (#125): the next one lists its files as they are called from now on.
            // It is replaced next: what it holds (of a tree past its bounds, each folder left out) is not freed here.
            Retired.release(landedRenames, browseSource)
            landedRenames = []
            if let dropped = dropWaitingUndos(undos) { hud.showToast(dropped, seconds: 3) }
            fileActions.renamesTaken()
        }
        forgetPicks(replacingFiles: true)
        forgetSelection()
        // Another set: in name order until the sweep has read its capture times (#119).
        setCaptureTimes(false)
    }

    // MARK: Cards (#131)

    /// What the viewer has to say to a card that was put in: nothing yet, while somebody steps, a slideshow plays, a menu is open or
    /// something is asked, also by a sheet of another window; else whether the import window may open by itself. Not in full screen,
    /// nor over the photo in the app that is in front (`isActive`), if anything of that can be seen (`isSeen`).
    func letsImportOpen(isActive: Bool, isSeen: Bool) -> Bool? {
        guard isQuiet, !isSlideshowPlaying, !isAsking, !NSApp.windows.contains(where: { $0.attachedSheet != nil }),
              RunLoop.current.currentMode.map({ $0 == .default }) ?? true else { return nil }
        return !isSeen || !isFullscreen && !(isActive && pipeline.currentFile != nil)
    }

    /// What was browsed when a card began to be ejected, and maybe another one after it. It is browsed again, all of it that can be, when
    /// a card stays, unless something else was opened since.
    private struct Left {
        /// What was opened (of one folder: the photo that showed), as a set or not, and the photo that showed.
        let urls: [URL], isSet: Bool, photo: ImageFile?
        /// The volumes that macOS is not done with yet, and those that went.
        var leaving: [URL], gone: [URL] = []
        /// The open that shows the rest of it (`openGeneration`).
        var generation = 0

        func isAway(_ url: URL) -> Bool { url.isIn(leaving) || url.isIn(gone) }
        var rest: [URL] { urls.filter { !isAway($0) } }
    }
    private var left: Left?

    /// `volumes`, one card's, are about to be ejected. When photos of it are browsed the viewer leaves them first, so that nothing is
    /// decoded, listed, watched or played from there any more; what was browsed with them stays. `done`, on the main thread, once
    /// the sidecars that are to be written there are: with what still reads or writes there (`copying the picks`), and then nothing
    /// is left, or with nil.
    func letGo(of volumes: [URL], _ done: @escaping (_ use: String?) -> Void) {
        if let use = fileActions.using(volumes) { return done(use) }
        leave(volumes)
        fileActions.afterSidecarWrites(on: volumes) { done(nil) }
    }

    private func leave(_ volumes: [URL]) {
        let photo = pipeline.currentFile
        var now: Left
        if let left, left.generation == openGeneration { now = left } else {
            switch browseSource {
            case .none: return
            case .folder(let folder): now = Left(urls: [openedTree == nil ? photo?.url ?? folder : folder], isSet: false, photo: photo, leaving: [])
            case .set(let set):
                now = Left(urls: set.tree.map { [$0.root] } ?? set.items.map(\.url), isSet: set.tree == nil, photo: photo, leaving: [])
            }
        }
        guard now.rest.contains(where: { $0.isIn(volumes) }) else { return }
        now.leaving += volumes
        stopSlideshow(toast: nil)
        rememberPosition()
        leaveSet(undos: "The card is being ejected: nothing done")
        browseSource = .none
        (folderWatcher, openedTree, listingPending, setRefusal) = (nil, nil, false, nil)
        // (At once, also when there are others: they are listed first, and nothing of the card may be decoded meanwhile.)
        if isClosed || photo.map({ now.isAway($0.url) }) ?? true {
            showEmpty(nil, saying: "“\(volumes[0].lastPathComponent)” is being ejected")
        }
        now.generation = openGeneration
        left = now
        if !isClosed { openLeft(front: false) }
    }

    /// Browse what of `left` is on no card that went or is being ejected; false when there is nothing of it. `returned`: these volumes
    /// stay.
    @discardableResult
    private func openLeft(front: Bool, returned: [URL] = []) -> Bool {
        guard var now = left, now.generation == openGeneration, !now.rest.isEmpty else { return false }
        // The photo that showed; the one on screen by now when that one was not on the card, or is still away.
        let isBack = now.photo.map { $0.url.isIn(returned) || pipeline.currentFile == nil && !now.isAway($0.url) } ?? false
        open(now.rest, front: front, at: isBack ? now.photo : pipeline.currentFile, asSet: now.isSet)
        now.generation = openGeneration
        left = now.leaving.isEmpty ? nil : now
        return true
    }

    /// `volumes` were ejected, or not: then what was left for them is browsed again, on the photo it was on. The window stays where it
    /// is; a closed one shows it when it is opened again (`reopen`).
    func ejected(_ volumes: [URL], _ end: CardEjector.End) {
        guard var now = left, volumes.allSatisfy(now.leaving.contains) else { return }
        guard now.generation == openGeneration else { return left = nil }
        now.leaving.removeAll(where: volumes.contains)
        if case .failed = end {} else { now.gone += volumes }
        left = now.leaving.isEmpty && now.rest.isEmpty ? nil : now
        if case .failed = end, !isClosed, openLeft(front: false, returned: volumes) { return }
        if !isClosed, now.leaving.isEmpty { left = nil }
        guard case .none = browseSource else { return }
        hud.setMessage(now.leaving.first.map { "“\($0.lastPathComponent)” is being ejected" }
            ?? (end == .out ? "“\(volumes[0].lastPathComponent)” was ejected\nDrop images here or press ⌘O" : Self.dropHint))
    }

    /// What the listing thread lists before a tree's first images are applied (#120, `listPending`): the folders up to
    /// the photo the tree was left on in a subfolder (`photo`, found by its path or in its folder before they are
    /// listed, which decodes meanwhile), or at launch the rest of the search for the first images of a folder without
    /// any, past the folders without images the launch's turn listed (`places`). With the root's images, the folder's
    /// position, and the event the tree's watcher starts from (nil at launch: `rest` takes it).
    private struct PendingStart: Sendable {
        let photo: ImageFile?
        let root: [ImageFile]
        let places: [FolderTree.Place]
        let key: String?
        let position: ResumePosition?
        let lookupMs: Double
        let since: FSEventStreamEventId?
    }

    /// At launch the search for the first images of a folder without any lists this many folders at most in the
    /// launch's turn, for this long at most; the listing thread goes on from there. A camera card's `DCIM/100CANON`
    /// shows in the launch's turn; a folder of folders without photos does not freeze it.
    static let launchSearchFolders = 32
    static let launchSearchMs: Double = 5

    /// The photo a tree was left on in a subfolder, before its folders are listed (`PendingStart`): it decodes first, on
    /// its own, as an opened file does before its folder is listed (the listing is still pending: `applyListing` brings
    /// the set it is in, which keeps it on screen).
    private func showResumed(_ photo: ImageFile) {
        beginNavigation()
        replaceFiles([photo], index: 0)
        presentCurrent()
        updateHUD()
        Trace.log("resume: \(photo.name) found before its folders are listed, decoded first")
    }

    /// What `open` lists: the browsing set or the error (`FolderScanner.browse`); when the folder did not list, the text
    /// that says so and how to allow it; the folder's key in the store (`resumeKey`); where its position was
    /// found; and for a folder with subfolders (#120), the tree listed so far.
    private typealias Listing = (result: Result<(files: [ImageFile], index: Int, unlisted: Bool), Error>,
                                 refusal: String?, resumeKey: String?, resume: ResumeMatch, tree: TreeStart?)

    /// The first images of a folder opened with its subfolders (#120): the folders listed for them (the root, and when
    /// it has no images or the folder was left on a photo of a subfolder, the folders depth first up to that one), the
    /// set they make when they reach past the root, whether more folders follow (`listTree`), and the event the tree's
    /// watcher starts from, taken before its subfolders were listed (nil at launch, in the open's turn: none taken).
    struct TreeStart: Sendable {
        let places: [FolderTree.Place]
        let withImages: Int
        let set: BrowseSet?
        let continues: Bool
        var since: FSEventStreamEventId?
    }

    /// The photo the folder was left on, in its listing: none (or none asked for), there (the set starts at it), or
    /// not there as it was.
    private enum ResumeMatch { case none, resumed, notThere }

    /// What the listing needs to find the folder's position (#100): the store's positions, whether the set starts at the
    /// photo the folder was left on (a folder opened with `[view] resume`), and how to tell the folder's volume.
    private struct ResumeQuery: Sendable {
        let positions: ResumeStore.Lookup
        let resumes: Bool
        let volume: VolumeIdentifier
    }

    /// The identity of a folder's volume, for its key in the store: `ResumePositions.volumeIdentity(of:)`, asked on the
    /// thread that lists the folder (tests give their own).
    struct VolumeIdentifier: Sendable {
        let identity: @Sendable (URL) -> String?

        static let system = VolumeIdentifier { ResumePositions.volumeIdentity(of: $0) }
    }

    /// `FolderScanner.browse(urls)`, and the refusal text when `folder` did not list: built here,
    /// with the listing (off the main thread but at launch) and only on failure, because naming a volume's switch
    /// asks the volume for its type. With `resume`, the folder's key (its volume is asked here too, after the listing),
    /// and the set starts at the photo the folder was left on (`at`, else what the store has) if it is still there as it
    /// was (one pass over the listing). With `tree` (a folder opened with its subfolders, #120), the folder is listed by it: a folder without
    /// subfolders is one folder as before (`tree` becomes nil), else the first images are the tree's (`treeStart`), and
    /// `tree` goes on from there. A tree left on a photo of a subfolder that is still there as it was sets `pending`
    /// instead (its folders up to the photo follow: `listPending`), and the listing holds that photo alone; so does a
    /// search for the first images that outlasts its share of the launch's turn (`launch`), and the listing holds none.
    /// The search stops between two folders once `cancellation` is set (another open).
    private static func list(_ urls: [URL], folder: URL?, resume: ResumeQuery? = nil, at left: ResumePosition? = nil,
                             tree: inout FolderTree.Lister?,
                             pending: inout PendingStart?, cancellation: ListingCancellation? = nil,
                             launch: Bool = false) -> Listing {
        var lister = tree
        tree = nil
        var result: Result<(files: [ImageFile], index: Int, unlisted: Bool), Error>
        if lister != nil {
            result = Result { (try lister!.listRoot(), 0, false) }
            // A directory path that names a file (`peekaboo photo.jpg/`): browsed as before.
            if case .failure(let error) = result, FolderScanner.posixCode(error) == ENOTDIR {
                lister = nil
                result = Result { try FolderScanner.browse(urls) }
            }
        } else {
            result = Result { try FolderScanner.browse(urls) }
        }
        switch result {
        case .failure(let error):
            return (result, folder.map { unreadableToast(error, folder: $0) }, nil, .none, nil)
        case .success(var browsed):
            var key: String?
            var position = left
            var lookupMs = 0.0
            if let resume, let folder {
                let started = Trace.now()
                key = ResumePositions.key(folder, volume: resume.volume.identity(folder))
                if resume.resumes, left == nil { position = resume.positions.position(for: key!) }
                // The time is taken before `Trace.log` formats its own timestamp, which would count in a µs-sized step.
                lookupMs = Trace.ms(since: started)
                if resume.resumes, position == nil, Trace.enabled {
                    Trace.log(String(format: "resume: no position in %.3f ms", lookupMs))
                }
            }
            var start: TreeStart?
            if var subfolders = lister, subfolders.hasSubfolders, let folder {
                // What changes in the subfolders from now on, as they are listed, reaches the tree's watcher, which starts
                // from this event. At launch it is taken after the first frame, off the main thread (`open`).
                let since = launch ? nil : TreeWatcher.currentEvent
                // Left on a photo of a subfolder that is still there as it was: it decodes before the folders up to it
                // are listed. One that is not (edited, removed, moved away) lists nothing for it: the set starts at the
                // tree's first images.
                if let position, position.isInSubfolder, let photo = Self.photo(position, under: folder) {
                    pending = PendingStart(photo: photo, root: browsed.files, places: [], key: key, position: position,
                                           lookupMs: lookupMs, since: since)
                    tree = subfolders
                    return (.success(([photo], 0, false)), nil, key, .none, nil)
                }
                let deadline = launch ? Trace.now() + UInt64(launchSearchMs * 1e6) : nil
                let first = treeStart(&subfolders, root: browsed.files, folder: folder, through: nil, since: since,
                                      cancellation: cancellation, deadline: deadline)
                if first.searching {
                    // The rest of the search is the listing thread's: nothing shows until it finds the first images.
                    pending = PendingStart(photo: nil, root: [], places: first.start.places, key: key, position: position,
                                           lookupMs: lookupMs, since: nil)
                    tree = subfolders
                    return (.success(([], 0, false)), nil, key, .none, nil)
                }
                browsed.files = first.files
                start = first.start
                if first.start.continues { tree = subfolders }
            }
            guard let position else { return (.success(browsed), nil, key, .none, start) }
            return resumed(browsed.files, start: start, key: key, position: position,
                           under: start == nil ? nil : folder?.path, lookupMs: lookupMs)
        }
    }

    /// The listing of `files`, a folder's (or a tree's, at `root`) with its key in the store: the set starts at the photo
    /// of `position` if it is there as it was (one pass over the files).
    private static func resumed(_ files: [ImageFile], start: TreeStart?, key: String?, position: ResumePosition,
                                under root: String?, lookupMs: Double) -> Listing {
        let started = Trace.now()
        let index = position.index(in: files, under: root)
        if Trace.enabled {
            let ms = lookupMs + Trace.ms(since: started)
            Trace.log(String(format: "resume: %@ %@ in %.3f ms", position.name,
                             index.map { "at \($0 + 1)/\(files.count)" } ?? "is not there as it was", ms))
        }
        guard let index else { return (.success((files, 0, false)), nil, key, .notThere, start) }
        guard index > 0 else { return (.success((files, 0, false)), nil, key, .none, start) }
        return (.success((files, index, false)), nil, key, .resumed, start)
    }

    /// The photo of `position` (its path under `folder`) as it is on disk, if it is still that photo: at its path with
    /// the size and date remembered (one `stat`), else renamed in its own folder (one listing of that folder: its file
    /// ID, size and date), as `ResumePosition.index(in:)` finds it in a listing. Nil when its folder no longer holds it
    /// as it was (edited, removed, moved away): the folders up to it are not listed for it then. (Another file of its size and
    /// date that got its name shows until the listing is there, which tells them apart: no folder is listed for that.)
    private static func photo(_ position: ResumePosition, under folder: URL) -> ImageFile? {
        let url = URL(fileURLWithPath: folder.path + "/" + position.name, isDirectory: false)
        guard FolderScanner.isSupported(url) else { return nil }
        let file = FileOperations.imageFile(at: url)
        if file.byteSize == position.byteSize, file.modified == position.modified, file.fileID != 0 { return file }
        guard position.fileID != 0, let files = try? FolderScanner.scan(url.deletingLastPathComponent()) else { return nil }
        return files.first {
            $0.fileID == position.fileID && $0.byteSize == position.byteSize && $0.modified == position.modified
        }
    }

    /// What is still to list before a tree's first images (`pending`, #120), and the listing they make: the folders up to
    /// the photo the tree was left on, which shows meanwhile (the set starts at it), or the rest of the search for the
    /// first images that the launch's turn began. `tree` goes on from there; the listing's watcher starts from `since`.
    private static func listPending(_ pending: PendingStart, folder: URL, since: FSEventStreamEventId,
                                    tree: inout FolderTree.Lister?, cancellation: ListingCancellation?) -> Listing {
        guard var lister = tree else {
            return (.success((pending.photo.map { [$0] } ?? [], 0, false)), nil, pending.key, .none, nil)
        }
        tree = nil
        let first = treeStart(&lister, root: pending.root, folder: folder,
                              through: pending.photo == nil ? nil : pending.position?.name, after: pending.places,
                              since: since, cancellation: cancellation)
        if first.start.continues { tree = lister }
        guard let position = pending.position else {
            return (.success((first.files, 0, false)), nil, pending.key, .none, first.start)
        }
        return resumed(first.files, start: first.start, key: pending.key, position: position, under: folder.path,
                       lookupMs: pending.lookupMs)
    }

    /// The first images of a folder with subfolders (#120): the root's own, or when it has none, the folders depth first
    /// up to the first that has images; and when the folder was left on a photo of a subfolder (`photo`, its path under
    /// the root, found there), up to that photo's folder too, so that the set starts at it (the folder is looked for by
    /// its path: one `stat` tells whether it is still there). `after`: the folders the search listed before, none with
    /// images. The walk stops between two folders once `cancellation` is set (another open), and while it finds no
    /// image, after `launchSearchFolders` folders or at `deadline` (`searching`: the launch's turn hands the rest of
    /// the search to the listing thread). The lister goes on from there. Internal for tests.
    static func treeStart(_ lister: inout FolderTree.Lister, root files: [ImageFile], folder: URL,
                          through photo: String?, after listed: [FolderTree.Place] = [],
                          since: FSEventStreamEventId?, cancellation: ListingCancellation?,
                          deadline: UInt64? = nil) -> (files: [ImageFile], start: TreeStart, searching: Bool) {
        var files = files
        var places = listed.isEmpty ? [lister.root] : listed
        var withImages = files.isEmpty ? 0 : 1
        var searching = false
        var target = photo.map(FolderTree.folder(ofRelative:))
        if let path = target {
            var info = stat()
            let found = stat(folder.appendingPathComponent(path, isDirectory: true).path, &info) == 0
            if !found || info.st_mode & S_IFMT != S_IFDIR { target = nil }  // gone: nothing to list it for
        }
        if files.isEmpty || target != nil {
            var searched = 0
            while cancellation?.isCancelled != true, let next = lister.next() {
                places.append(next.place)
                files += next.files
                if !next.files.isEmpty { withImages += 1 }
                guard let path = target else {
                    if !next.files.isEmpty { break }
                    searched += 1
                    if let deadline, searched >= launchSearchFolders || Trace.now() >= deadline {
                        searching = !lister.isDone
                        break
                    }
                    continue
                }
                // Its folder listed (or passed: renamed in letter case, say), and an image to show.
                if !files.isEmpty, next.place.relative == path || FolderTree.precedes(path, next.place.relative) { break }
            }
        }
        // Reaching past the root, the first images are a set's already: its folders, found under the root's resolved
        // paths too (Finder's, FSEvents'). Not while the search goes on elsewhere.
        let set = places.count > 1 && !searching
            ? BrowseSet(tree: places, rootPaths: BrowseSet.resolvedPaths(folder), spansFolders: withImages > 1,
                        beyond: lister.beyond) : nil
        // Stopped at a bound on the way to that photo: the listing's end says so.
        let start = TreeStart(places: places, withImages: withImages, set: set,
                              continues: !lister.isDone || (lister.capped && !files.isEmpty), since: since)
        return (files, start, searching)
    }

    private func applyListing(_ listing: Listing, urls: [URL], singleFile: Bool, opened: UInt64) {
        listingPending = false
        defer {
            seePhoto()
            // It may have read `[general] pair_raw_jpeg` (#107) or `sort` (#118) before it changed: listed again.
            if listingRulesChangedWhileListing {
                listingRulesChangedWhileListing = false
                rescanQueued = true
                if case .set(let set) = browseSource { outdated = Set(set.folders.map(\.item)) } else { outdated = [0] }
            }
            landed()
        }
        refusedListing = listing.refusal
        resumeKey = listing.resumeKey
        let previous = pipeline.currentFile
        // An undo brought a photo of the folder back meanwhile (#217), and it is on screen: it stays there, listed by now or not.
        let restored = previous.flatMap { restoredWhileListing.contains($0) ? $0 : nil }
        guard case .success(let browsed) = listing.result, !browsed.files.isEmpty || restored != nil else {
            if case .failure(let error) = listing.result {
                Trace.log("folder not readable: \(currentFolder?.lastPathComponent ?? "?") (\(error))")
            }
            // A folder that does not list still shows the opened file on its own. It says why and how to allow it in a
            // toast over the image (again at the ends of the set), or as the message of an opened folder (`showEmpty`).
            if singleFile {
                if let refusal = refusedListing { hud.showToast(refusal, seconds: Self.accessDeniedToastSeconds) }
                updateHUD()
                readPicks()
            } else {
                // A tree without images (#120): its folders are watched, so the photos an import brings show.
                if let start = listing.tree, let set = start.set, !start.continues { takeTree(set, since: start.since) }
                showEmpty(urls.count == 1 ? urls.first : nil)
            }
            watchFolder()
            return
        }
        var files = browsed.files
        var index = browsed.index
        if let restored, let folder = currentFolder {
            if let i = files.firstIndex(where: { $0.name == restored.name && isInBrowsedFolder($0.url) })
                ?? Rescan.place(of: restored, in: files) {  // (under another name: the undo of a rename came before it)
                index = i
            } else {
                // Spelled as the folder is now, as its next listing has it.
                let file = ImageFile(url: folder.appendingPathComponent(restored.name, isDirectory: false), name: restored.name,
                                     byteSize: restored.byteSize, modified: restored.modified, fileID: restored.fileID,
                                     companions: restored.companions)
                if let i = listing.tree?.set?.insertionIndex(for: file, in: files) {
                    files.insert(file, at: i)
                } else {
                    files = FolderScanner.order.sort(files + [file])
                }
                index = files.firstIndex(of: file) ?? 0
                unlistedFile = file
            }
        } else if singleFile, browsed.unlisted {
            // A hidden image, browsed at its Finder position with its size, date and inode: the folder's rescans leave
            // it out too, and keep it while it is on screen.
            unlistedFile = files[index]
        } else if singleFile, let url = urls.first,
           !(files.indices.contains(index) && files[index].goes(by: url.lastPathComponent)) {
            // The opened file is not in its folder's listing (a type the scan skips): it stays on screen, among the
            // folder's images. (The RAW of a pair opens the pair, #107: its JPEG takes its place.)
            let file = Self.placeholder(for: url)
            files = FolderScanner.order.sort(files + [file])
            index = files.firstIndex(of: file) ?? 0
            unlistedFile = file
        }
        if !takenWhileListing.isEmpty {
            // What a redo took away meanwhile (#217) is not there any more. Of the photo opened, or to show, its neighbour
            // shows, as after any removal.
            let before = withoutTaken(files[..<index]).count, leaves = withoutTaken(files[index...index]).isEmpty
            files = withoutTaken(files[...])
            index = leaves ? indexAfterRemoving(at: before, count: files.count) : before
        }
        // A tree whose subfolders are still listing goes on forwards from the last of its first images, which is no end
        // of the set (#120).
        if files.isEmpty { showEmpty(currentFolder) } else {
            // Opened by its name in another letter case, the photo keeps what is decoded of it, or being decoded, by its own,
            // and why it cannot be: nothing decodes it again.
            var renamed: [URL: URL] = [:]
            if singleFile, let previous, previous != files[index],
               previous.name.lowercased() == files[index].name.lowercased() {
                renamed = [previous.url: files[index].url]
                failures[files[index].url] = failures.removeValue(forKey: previous.url)
            }
            replaceFiles(files, index: index, heading: listing.tree?.continues == true ? 1 : nil, renamed: renamed)
            pipeline.selectWhatLeft()  // among the first images of a slow folder
            keepShown(renamed)
        }
        if singleFile, let url = urls.first { showsPair(ofRAW: url.lastPathComponent) }
        if singleFile, let previous { take(pipeline.currentFile, openedAs: previous) }
        if let start = listing.tree {
            // A folder with subfolders (#120): the first images reach past the root (it has none, or the folder was left
            // in a subfolder), and their set is a tree's already; more folders follow in batches.
            if start.continues {
                if let set = start.set {
                    Retired.release(browseSource)
                    browseSource = .set(set)
                }
                treeListing = TreeListing(started: opened)
            } else if let set = start.set {
                takeTree(set, since: start.since)
            }
        }
        switch listing.resume {
        case .resumed: if restored == nil { announceResume(at: index, of: files.count) }
        case .notThere: holdsPosition = true  // its position stays for that folder, until the user browses this one
        case .none: break
        }
        if let file = pipeline.currentFile, let version = FileStamp(file) {
            // The opened file was shown (or failed) before its version was known; the pipeline keeps its tiers as
            // that version, and so does the view.
            if shownFile == file, shownVersion == nil { shownVersion = version }
            if let failure = failures[file.url], failure.version == nil {
                failures[file.url] = Failure(version: version, reason: failure.reason)
            }
        }
        if pipeline.currentFile != previous { beginNavigation() }
        presentCurrent()
        updateHUD()
        // A tree's subfolders still listing: its watcher and its picks wait for the whole set (`finishTree`).
        if treeListing == nil {
            watchFolder()
            readPicks()
        }
        Trace.log("folder listed: \(browsed.files.count) files, \(String(format: "%.1f", Trace.ms(since: opened))) ms after open")
    }

    /// The RAW of a pair, opened on its own (#107): the pair is on screen, set to its RAW's decode (`view.raw`), which its
    /// full tier shows once zoomed in; at fit, the camera's JPEG, which the RAW's preview is too. Nothing more decodes now.
    private func showsPair(ofRAW name: String) {
        guard let file = pipeline.currentFile, file.pairedRAW?.lastPathComponent.lowercased() == name.lowercased() else { return }
        pipeline.setDecodesRAW(true, for: file, now: false)
    }

    /// `files` of the open's listing without those the app has taken away since (`takenWhileListing`): by name and folder, as
    /// only what exists loses its `/private` (`standardizedFileURL`). A RAW opened by its name that the listing did not find went
    /// with its JPEG, which is all that a redo names.
    private func withoutTaken(_ files: ArraySlice<ImageFile>) -> [ImageFile] {
        func folder(_ file: ImageFile) -> URL { file.url.deletingLastPathComponent().standardizedFileURL }
        func stem(_ file: ImageFile) -> String { (file.name as NSString).deletingPathExtension }
        let taken = Dictionary(grouping: takenWhileListing, by: \.name)
        lazy var stems = Dictionary(grouping: takenWhileListing, by: stem)
        return files.filter { file in
            let gone = taken[file.name] ?? (file.fileID == 0 ? stems[stem(file)] : nil)
            return gone?.contains { folder($0) == folder(file) } != true
        }
    }

    /// The opened file before its folder is listed (size, date and inode not known yet).
    private static func placeholder(for url: URL) -> ImageFile {
        ImageFile(url: url, name: url.lastPathComponent, byteSize: 0, modified: 0, fileID: 0)
    }

    /// Long enough to read the way to allow it (a confirmation toast lasts 1.2 s).
    static let accessDeniedToastSeconds: TimeInterval = 6

    /// The text for `folder` when listing it failed with `error` because access was refused, with the way to allow it:
    /// macOS privacy protection refuses with EPERM (`privacySetting`), the folder's permissions with EACCES. nil for
    /// any other error. A toast has no button, so it names the System Settings pane instead of opening it.
    static func accessDeniedToast(_ error: Error, folder: URL) -> String? {
        guard let code = FolderScanner.posixCode(error) else { return nil }
        let cannot = "Peekaboo cannot read “\(folder.lastPathComponent)”\n"
        switch code {
        case EPERM: return cannot + privacySetting(for: folder)
        case EACCES: return cannot + "Its permissions do not let you read it: Finder › Get Info › Sharing & Permissions"
        default: return nil
        }
    }

    /// The text for `folder`, which did not list for `error`, whatever it is.
    static func unreadableToast(_ error: Error, folder: URL) -> String {
        accessDeniedToast(error, folder: folder) ?? "Peekaboo cannot read “\(folder.lastPathComponent)”\n"
            + (FolderScanner.posixCode(error).map { String(cString: strerror($0)) } ?? error.localizedDescription)
    }

    /// Where System Settings lets Peekaboo read `folder`, which macOS privacy protection refuses: the Files & Folders
    /// switch of the protected place it is in (Desktop, Documents or Downloads Folder, Removable or Network Volumes),
    /// else Full Disk Access, the only setting for the rest (Mail, Messages, Time Machine backups, other apps' data).
    /// Asks the volume of a folder in /Volumes for its type: never on the main thread.
    static func privacySetting(for folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        let filesAndFolders = " for Peekaboo in System Settings › Privacy & Security › Files & Folders"
        if let place = FolderAccessRequest.folders.first(where: { isInside(path, $0.standardizedFileURL.path) }) {
            return "Turn on \(place.lastPathComponent) Folder" + filesAndFolders
        }
        let components = folder.standardizedFileURL.pathComponents
        if isInside(path, "/Volumes"), components.count > 2,
           !components.contains(".timemachine"), !components.contains("Backups.backupdb") {
            return "Turn on \(isOnNetworkVolume(path) ? "Network" : "Removable") Volumes" + filesAndFolders
        }
        return "Allow Peekaboo in System Settings › Privacy & Security › Full Disk Access"
    }

    /// `path` is `folder` or inside it, in any letter case (as the file system compares names).
    static func isInside(_ path: String, _ folder: String) -> Bool {
        path.caseInsensitiveCompare(folder) == .orderedSame
            || path.range(of: folder + "/", options: [.anchored, .caseInsensitive]) != nil
    }

    /// The file system of `path` is not local (`MNT_LOCAL`): a network volume. False when `statfs` fails.
    static func isOnNetworkVolume(_ path: String) -> Bool {
        var volume = statfs()
        return statfs(path, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) == 0
    }

    /// Show Photos of an import (#131), which may go on: `folders` have photos by now. When one of these is on screen and what comes
    /// into all of the folders shows by itself, as they are browsed or are in a tree that is, the viewer only comes to the front,
    /// as it is. A folder that the import has made since joins those browsed (a set of several is opened), and the photo stays.
    func open(imported folders: [URL]) {
        let photo = pipeline.currentFile?.url, place = photo?.deletingLastPathComponent().path
        guard let photo, folders.contains(where: { $0.path == place }) else { return open(folders) }
        var browsesThem = folders.count == 1
        if case .set(let set) = browseSource {
            // (Past its bounds a tree does not list what is made in it.)
            let root = treeStats.capped ? nil : set.tree?.root.path
            browsesThem = folders.allSatisfy { folder in
                set.folderItem(atPath: folder.path) != nil || root.map { Self.isInside(folder.path, $0) } == true
            }
        }
        if browsesThem { return reopen() }
        open(folders.count > 1 ? [photo] + folders : folders)
    }

    /// Index of `url` in the browsing set (`browsingSet`) when it is a listed file of the folder (or set) being browsed.
    private func indexInBrowsingSet(_ url: URL) -> Int? {
        guard !listingPending else { return nil }
        if case .set(let set) = browseSource { return set.index(of: url, in: browsingSet) }
        guard isInBrowsedFolder(url) else { return nil }
        let name = url.lastPathComponent
        return browsingSet.firstIndex { $0.name == name }
    }

    /// Finder (or a drop) opened another file of the folder being browsed: navigate to it and keep the listing and
    /// the cache, instead of starting over (which would free the cache on the main thread and decode it all again).
    /// As a file opened on its own, it leaves the folder's position as it is (`open` remembered the photo browsed to
    /// before) until the user moves on from it.
    private func openWithinBrowsingSet(_ index: Int) {
        showWindow(nil)
        makeKeyAndOrderFront()
        let before = pipeline.currentFile
        // With a filter on, the file is looked up among the filtered photos; one the filter leaves out ends it, on that
        // photo.
        let position = filter != nil ? pipeline.files.firstIndex(of: browsingSet[index]) : index
        if filter != nil, position == nil { clearFilter(showing: index, toast: "All photos") }
        if let position, position != pipeline.index {
            navigate(to: position, isRepeat: false)
        } else {
            presentCurrent()
            updateInfo()
            renderFrame()
            afterHUD()
        }
        if pipeline.currentFile != before { holdsPosition = true }
        // Pick up what the folder watcher cannot see (in-place edits while the window was closed).
        rescanFolder()
        Trace.log("opened \(pipeline.currentFile?.name ?? "?") within the browsed folder")
    }

    /// Replace the whole browsing set: another folder or set, whose files leave for good (nothing is set aside). The
    /// pixels it drops are freed off the main thread, 250 ms later (after the new set's first frames); an open image
    /// list makes its rows anew once the image on screen is sharp. `heading`: the way browsing goes on from `index`
    /// (`ImagePipeline.setFiles`, as `renamed`).
    private func replaceFiles(_ files: [ImageFile], index: Int, heading: Int? = nil, renamed: [URL: URL] = [:]) {
        if slideshow != nil { endSlideshow(restoring: false) }  // another folder: nothing of the show's set stays
        let dropped = DeferredRelease(cachedImages())
        pipeline.setFiles(files, index: index, heading: heading, settingAside: false, renamed: renamed)
        if imageListOpen { imageList?.setReplaced(revision: pipeline.filesRevision) }
        dropped.release(after: 0.25)
    }

    /// Smallest cache whose release is moved off the main thread: below it, freeing it there costs next to nothing.
    /// Internal for tests.
    var offMainReleaseMinimumBytes = 64 << 20

    /// The best tier of every cached file: what replacing the set or trimming the cache may free (a lower tier of the
    /// same file is small or rare). Collected from the cached files alone, whatever the size of the set.
    private func cachedImages() -> [DecodedImage] {
        guard pipeline.stats.cachedBytes >= offMainReleaseMinimumBytes else { return [] }
        return pipeline.cachedBest
    }

    /// Launch fast path: wait (bounded) for the first tier of the current file and present it in this run-loop turn.
    private func presentFirstFrameNow() {
        guard shownFile == nil, let file = pipeline.currentFile else { return }
        let start = Trace.now()
        // `onDecoded` → `show` → `renderFrame` runs inside the wait.
        let ready = pipeline.waitForCurrent(timeout: 0.25)
        if ready, !isShowing(file) { presentCurrent() }
        CATransaction.flush()
        Trace.log(String(format: "launch: first tier %@ after a %.1f ms main-thread wait",
                         ready ? "presented" : "not ready", Trace.ms(since: start)))
    }

    /// Nothing to show: an empty folder (or one Peekaboo may not read: `refusedListing`), or no file opened yet. Only
    /// the launch's drop hint orders the window in (`ordersIn`), never a closed one. Any other empty set's window was
    /// shown by `open` before, and it stays where the user left it: closed (a listing or a rescan that lands after the
    /// close, #154: it shows this when it comes back), minimized, behind the Settings window.
    func showEmpty(_ folder: URL?, ordersIn: Bool = false, saying message: String? = nil) {
        leaveCompare(present: false)
        stopAnimation()
        forgetPicks(replacingFiles: true)
        replaceFiles([], index: 0)
        pipeline.sweepMetadata(of: [])  // the metadata of the set before is let go (nothing if no sweep ran yet)
        shownFile = nil
        zoomHold = nil
        shownTier = nil
        shownApproximate = false
        shownVersion = nil
        renderer.setImage(nil, key: nil)
        setLoading(false)
        updateInfo()   // no line: nothing over the frame
        renderFrame()
        if let folder {
            hud.setMessage(refusedListing ?? "No images in “\(folder.lastPathComponent)”\nDrop images here or press ⌘O")
        } else if case .set(let set) = browseSource, !set.folders.isEmpty {
            hud.setMessage(setRefusal ?? Self.noImages(in: set))
        } else {
            hud.setMessage(message ?? Self.dropHint)
        }
        afterHUD()
        if ordersIn, !isClosed { showWindow(nil) }
        // An image list open since the last launch is built once this frame is on screen (launched without a document).
        syncImageList()
    }

    private static let dropHint = "Drop images or a folder here\nor press ⌘O to open"

    /// Re-show the window (Dock click) as it was kept: the last image, or the message of an empty set (the drop hint, a
    /// folder without images or one Peekaboo may not read), also one listed while the window was closed.
    func reopen() {
        wakeFromClosed()
        if openLeft(front: true) { return syncImageList() }
        showWindow(nil)
        makeKeyAndOrderFront()
        presentCurrent()   // an animation closed with the window shows its still again and plays from there
        renderFrame()
        syncImageList()    // an open list not built yet (the window closed before) is built now
    }

    /// In front and key; headless: ordered in out of sight (`Presentation`).
    override func showWindow(_ sender: Any?) {
        if presentation == .headless { window?.orderInOutOfSight() } else { super.showWindow(sender) }
    }

    /// `window.makeKeyAndOrderFront(nil)`; headless: ordered in out of sight, like `showWindow`.
    private func makeKeyAndOrderFront() {
        if presentation == .headless { window?.orderInOutOfSight() } else { window?.makeKeyAndOrderFront(nil) }
    }

    // MARK: Pipeline → screen

    private func decoded(_ image: DecodedImage, for file: ImageFile) {
        defer { findFaces() }
        // A thumbnail that waits for this file to be decoded is drawn from the new tier instead.
        if !image.isApproximate {
            imageList?.thumbnails.tierLanded(file)
            grid?.tiles.loader.tierLanded(file)
        }
        // Pixels arrived (another tier, or a new version of the file): it is no longer a failure.
        let hadFailed = failures.removeValue(forKey: file.url) != nil
        guard file == pipeline.currentFile else {
            if let compare {
                // Another pane of compare mode shows it: there if it is better than what that pane shows; a photo a
                // slide would bring in is prepared in its pane. The line drawn ahead for it is stale either way (below).
                if compare.offer(image, of: file, key: RenderKey(url: file.url, revision: contentRevision)) {
                    setNeedsRender()
                } else if image.tier != .preview {
                    let order = paneOrder(compare, showing: pipeline.index)
                    let isIncoming = [1, -1].contains { offset in
                        compare.incoming(offset, showing: pipeline.index, in: order).map { order.files[$0] } == file
                    }
                    if isIncoming { prepareNeighbours() }
                }
            } else {
                prepareIfNeighbour(image, for: file)
            }
            // Its first pixels, or a better tier: the line drawn ahead for it (its zoom, full mode's tier) is not the one a
            // step will show.
            if let prepared = neighbourInfo[file.url], let best = pipeline.best(for: file),
               prepared.pixels != ObjectIdentifier(best.pixels) { neighbourInfoChanged(file) }
            return
        }
        if hadFailed { hud.setMessage(nil) }
        // Another version than its tags are known of, which no listing said (a file written in place, #266).
        if !knowsTags(of: file), tagReadSerials[file.url] == nil { loadTags(for: file) }
        if pipeline.isSwitched(mainRenderer.image), !pipeline.isSwitched(image) {
            if image.tier != .preview { mainRenderer.prepare(image) }   // for the way back (`switchHDR`), which shows it at once
            updateHUD()
            return
        }
        if isShowing(file), let shownTier, !pipeline.isSwitched(image),
           !Self.improves(image, on: shownTier, approximate: shownApproximate, rawSource: shownRAWSource) {
            updateHUD()
            return
        }
        show(image, for: file)
    }

    /// Whether `image` is better than the shown tier: a higher tier, the exact decode of an early rendition, or a RAW's
    /// full tier of the other kind (`rawSource`: the shown one's), which the pipeline delivers only once it is asked for
    /// (`view.raw`, `[decode] embedded_jpeg`).
    static func improves(_ image: DecodedImage, on tier: Tier, approximate: Bool, rawSource: RAWSource?) -> Bool {
        image.tier > tier || (image.tier == tier && approximate && !image.isApproximate)
            || (image.tier == .full && tier == .full && image.rawSource != rawSource)
    }

    /// The screen shows `file` as it is now: that file (its pixels, or its error), and no other version of its
    /// contents was listed since (an edit saved in another app replaces the file under the same URL), nor another photo
    /// that has the name now (#125).
    private func isShowing(_ file: ImageFile) -> Bool {
        guard shownFile == file else { return false }
        guard let shownVersion, let version = FileStamp(file) else { return true }
        return shownVersion == version
    }

    /// Put `image` (nil: nothing, for an error) of `file` on the renderer and record it as shown.
    private func setShown(_ file: ImageFile, _ image: DecodedImage?) {
        // A new version of the file on screen is another image to the renderer: it must not keep the old version's
        // geometry, texture or canvas while the new one's pyramid builds.
        if shownFile == file, !isShowing(file) { contentRevision &+= 1 }
        // Another file, another version of it, or its error: the animation on screen ends.
        if let player, player.url != file.url || !isShowing(file) || image == nil { stopAnimation() }
        // A hold the action turned on ends with its photo (a held key or button ends its own).
        if let hold = zoomHold, hold.source == .toggle, hold.file != file { zoomHold = nil }
        let key = RenderKey(url: file.url, revision: contentRevision)
        if let compare {
            compare.show(image, of: file, key: key)
        } else {
            mainRenderer.setImage(image, key: key, kept: !pipeline.isSwitched(image))
        }
        shownFile = file
        shownTier = image?.tier
        shownApproximate = image?.isApproximate ?? false
        shownRAWSource = image?.rawSource
        shownVersion = FileStamp(file)
    }

    // Both fields are read by the synthesized Hashable conformance (periphery reports them as assign-only).
    private struct RenderKey: Hashable {
        let url: URL
        let revision: Int
    }

    /// Neighbours (`neighbour(_:)`) whose GPU resources (texture, colour transform, pyramid) are built ahead of
    /// navigation: ±1 and the next-but-one in the direction of travel. With the image on screen that is the renderer's
    /// limit of 4 prepared images, so preparing never evicts what the next key press will show.
    private func neighbourOffsets() -> [Int] {
        pipeline.navigation.direction >= 0 ? Self.forwardNeighbours : Self.backwardNeighbours
    }

    private static let forwardNeighbours = [1, -1, 2]
    private static let backwardNeighbours = [-1, 1, -2]

    /// The photos next to the one on screen in the set, those the next key presses go to first.
    private func nearPhotos() -> [ImageFile?] {
        neighbourOffsets().map { pipeline.neighbour($0).map { pipeline.files[$0] } }
    }

    /// The photo a step of `offset` goes to: that many positions away, or while the photos selected are compared that many of
    /// them away (`ImagePipeline.neighbour`), or in the burst view of a merged set (#205) that many photos away in the burst,
    /// since other cameras' photos lie between (`Bursts.neighbour`).
    private func neighbour(_ offset: Int) -> Int? {
        guard keepsInBurst, let bursts = burstsAsMade, bursts.isInterleaved else { return pipeline.neighbour(offset) }
        return bursts.neighbour(offset, of: pipeline.index)
    }

    /// Neighbours are prepared only once the current image shows a sharp tier: until then the renderer's LRU still
    /// holds the current preview, which it draws while the screen tier's pyramid builds.
    private var currentIsSharp: Bool {
        guard let file = pipeline.currentFile, isShowing(file), let tier = shownTier else { return false }
        return tier >= .screen && !shownApproximate
    }

    private func prepareIfNeighbour(_ image: DecodedImage, for file: ImageFile) {
        guard image.tier != .preview, currentIsSharp else { return }
        let files = pipeline.files
        let isNeighbour = neighbourOffsets().contains { offset in
            guard let j = neighbour(offset) else { return false }
            return files[j] == file
        }
        guard isNeighbour else { return }
        guard !pipeline.isSkimming else {
            prepareNeighboursWhenSkimEnds()
            return
        }
        // Only the best sharp tier (a late screen tier after a `.full` would be prepared for nothing).
        guard let best = pipeline.best(for: file), best.pixels === image.pixels else { return }
        renderer.prepare(image)
    }

    /// After the current image is shown: prepare the sharp tiers of the neighbours that are already decoded (the
    /// farthest first, so the next image is the most recently used entry of the renderer's LRU). The renderer makes
    /// the ones already prepared its most recent entries before it makes the missing ones (off the main thread), so a
    /// step makes and evicts one GPU image, not three (#147).
    private func prepareNeighbours() {
        guard currentIsSharp else { return }
        guard !pipeline.isSkimming else {
            prepareNeighboursWhenSkimEnds()
            return
        }
        // Compare mode: the panes show their photos themselves; what a slide would bring in is prepared in its pane.
        if let compare {
            compare.prepareIncoming(showing: pipeline.index, in: paneOrder(compare, showing: pipeline.index)) { [pipeline] file in
                pipeline.best(for: file).flatMap { $0.tier == .preview ? nil : $0 }
            }
            return
        }
        let files = pipeline.files
        var images: [DecodedImage] = []
        images.reserveCapacity(3)
        for offset in neighbourOffsets().reversed() {
            guard let j = neighbour(offset), let best = pipeline.best(for: files[j]), best.tier != .preview else {
                continue
            }
            images.append(best)
        }
        if !images.isEmpty { renderer.prepare(images) }
    }

    /// While skimming nothing is prepared (the cursor moves on before it would pay off), and no decode may land
    /// afterwards for a neighbour cached before or during the skim: prepare once the skim is over
    /// (`skimIntervalMs` after the last navigation), or again later if the user is still skimming then.
    private func prepareNeighboursWhenSkimEnds() {
        guard prepareAfterSkim == nil else { return }
        let sinceNav = pipeline.navigation.msSinceNav(now: Trace.now())
        let remainingMs = min(max(pipeline.config.tuning.skimIntervalMs - sinceNav, 0), 1000)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.prepareAfterSkim = nil
            self.prepareNeighbours()
            self.prepareNeighbourInfo()
            self.findFaces()
        }
        prepareAfterSkim = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(remainingMs.rounded(.up)) + 2), execute: work)
    }

    private func failed(_ file: ImageFile, _ error: Error) {
        if let error = error as? RangeUnavailable { return rangeFailed(file, hdr: error.hdr) }
        Trace.log("decode failed \(file.name): \(error)")
        // A face zoom waits for a sharp tier that will not come: it says so.
        if awaitsZoom(.zoomFace, of: file), !pipeline.awaitsSharpTier(file) { landZoom() }
        // Another tier (a preview) is still worth showing; only a file without any pixels has failed. On screen, it stays
        // there and no sharp tier will come: the image list stops waiting for one (`isDecodingCurrent`).
        guard pipeline.best(for: file) == nil else {
            if file == pipeline.currentFile { updateHUD() }
            return
        }
        // Recorded for every file, current or prefetched: the pipeline never retries it (and never reports it again),
        // so reaching it later must show this error.
        let reason = DecodeError.reason(error, for: file)
        failures[file.url] = Failure(version: FileStamp(file), reason: reason)
        guard file == pipeline.currentFile else {
            neighbourInfoChanged(file)   // its line says it cannot be opened
            if compare?.failed(file, reason: reason) == true { setNeedsRender() }
            return
        }
        showFailure(file, reason: reason)
    }

    /// Why `file` (as it is now) cannot be shown, if its decode failed.
    private func failureReason(for file: ImageFile) -> String? {
        guard let failure = failures[file.url] else { return nil }
        if let failed = failure.version, let version = FileStamp(file), failed != version { return nil }
        return failure.reason
    }

    /// `file` has no pixels and cannot be decoded: show its error, and never the previous image under its name.
    private func showFailure(_ file: ImageFile, reason: String) {
        if !isShowing(file) || shownTier != nil {
            setShown(file, nil)
            setLoading(false)
            updateInfo()   // in the frame; before the message, for which the details of the photo left would be drawn again
            hud.setMessage("Cannot open “\(file.name)”\n\(reason)")
            renderFrame()
            afterHUD()
            return
        }
        hud.setMessage("Cannot open “\(file.name)”\n\(reason)")
        updateHUD()
    }

    private func show(_ image: DecodedImage, for file: ImageFile) {
        let wasNewFile = !isShowing(file)
        let t0 = Trace.now()
        setShown(file, image)
        setLoading(false)
        if failureReason(for: file) == nil { hud.setMessage(nil) }
        // The info overlay is part of the frame: a neighbour's line drawn ahead is swapped in now (a lookup). Any other
        // line (a jump's) is built after the frame, which it would otherwise delay, and shows once drawn, in a frame of
        // its own: a box still kept from an earlier visit lands right after the step's frame.
        let state = wasNewFile && hud.drawsInfo ? hudState : nil
        let swapped = state.map { swapInPreparedInfo(for: file, showing: image, state: $0) } ?? false
        let t1 = Trace.now()
        renderFrame()
        let t2 = Trace.now()
        if !swapped { updateInfo() }
        let t3 = Trace.now()
        requestFullResolutionIfNeeded()
        prepareNeighbours()
        let t4 = Trace.now()
        startAnimationIfNeeded(file)
        let t5 = Trace.now()
        afterHUD()
        let t6 = Trace.now()
        prepareNeighbourInfo(state)
        let t7 = Trace.now()
        if resumeToast != nil { resumeToastShown(file) }
        if Trace.enabled {
            // `hud` is everything after the frame (scripts read it); the parentheses split it.
            func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b &- a) / 1e6 }
            let end = Trace.now()
            let split = lastHUDSplit
            Trace.log(String(format: "show main thread: setImage %.3f  render %.3f  hud %.3f ms (line drawn ahead: %@; "
                             + "after the frame: info %.3f [content %.3f  box %.3f]  fullres+prepare %.3f  animation %.3f  "
                             + "title %.3f  list %.3f  neighbour lines %.3f  rest %.3f)",
                             ms(t0, t1), ms(t1, t2), ms(t2, end), swapped ? "swapped in" : "no", ms(t2, t3), split.content,
                             split.info, ms(t3, t4), ms(t4, t5), split.title, split.list, ms(t6, t7), ms(t7, end)))
            Trace.log("shown \(file.name) tier=\(image.tier) \(image.pixels.width)x\(image.pixels.height) decode=\(String(format: "%.1f", Double(image.decodeNanos) / 1e6)) ms\(wasNewFile ? String(format: " +%.2f ms after nav", Trace.ms(since: navigationStart)) : "")")
        }
    }

    /// Show the best tier of the current file now (or its error), or keep the previous image and arm the progress line.
    private func presentCurrent() {
        guard let file = pipeline.currentFile else { return }
        let rendered = framesRendered
        if compare != nil { updateCompare() }
        defer {
            // The panes moved or show other photos while the photo on screen has nothing new to show: a frame of them.
            if compare != nil, framesRendered == rendered { renderFrame() }
        }
        if let best = pipeline.best(for: file) {
            if !isShowing(file)
                || shownTier.map({ Self.improves(best, on: $0, approximate: shownApproximate, rawSource: shownRAWSource) }) ?? true {
                show(best, for: file)
            }
        } else if let reason = failureReason(for: file) ?? FileActions.gone(file) {
            showFailure(file, reason: reason)
        } else if !isShowing(file) {
            armLoadingIndicator(for: file)
        }
        loadTags(for: file)
    }

    private func beginNavigation() { navigationStart = Trace.now() }

    /// Counts the steps from photo to photo (what a folder's listing does to the photo on screen is none), for VoiceOver and
    /// the thumbnail grid, which scrolls to a photo stepped to.
    private var steps: UInt64 = 0

    /// `heading`: the way Home, End or a jump moves, which sets the direction of travel; `acrossEnd`: a step round the end
    /// of a set that wraps (`NavModel.navigate`).
    private func navigate(to index: Int, isRepeat: Bool, heading: Int? = nil, acrossEnd: Bool = false) {
        guard !pipeline.files.isEmpty else { return }
        let target = min(max(index, 0), pipeline.files.count - 1)
        if target != index, target == pipeline.index {
            // A folder Peekaboo may not list browses the opened image alone: say why, not that it is the last one.
            if let refusal = refusedListing {
                if !isRepeat { refuse(refusal, seconds: Self.accessDeniedToastSeconds) }
            } else if treeListing != nil, index > target {
                if !isRepeat { refuse("Still listing the folders") }  // more images come (#120)
            } else if listingPending {
                if !isRepeat { refuse(stillReading) }  // neither the first nor the last is known; a mark refused just before says it too
            } else if filter == .picks {
                hud.showToast(index < 0 ? "First pick" : "Last pick")
            } else if filter != nil {
                hud.showToast(index < 0 ? "First in \(filterName)" : "Last in \(filterName)")
            } else {
                hud.showToast(index < 0 ? "First image" : "Last image")
            }
            return
        }
        guard target != pipeline.index || shownFile == nil else { return }
        endCompareOfSelected(showing: target)
        beginNavigation()
        steps &+= 1
        pendingZoom = nil
        if target != pipeline.index { holdsPosition = false }  // browsing: the folder is left on the photo gone to
        progressToast = nil  // back to judging photos: a copy's progress toasts stop covering them (its summary comes)
        let leaving = filter != nil ? pipeline.currentFile : nil
        let left = pipeline.index
        // Compare mode: the photos the panes will show beside the target, planned with it by this navigation.
        if let compare {
            let others = compare.files(showing: target, in: paneOrder(compare, showing: target)).filter { $0 != pipeline.files[target] }
            pipeline.setCompared(others, full: pipeline.comparesFull, replans: false)
        }
        pipeline.navigate(to: target, isRepeat: isRepeat, heading: heading, acrossEnd: acrossEnd)
        // Moving on from a photo the filter no longer keeps (one un-picked in the picks-only view) takes it out of the
        // filtered set: one lookup, and the pipeline's removal in place.
        if let leaving, leaving != pipeline.currentFile, !matches(leaving) { dropFromFilteredSet(leaving, at: left) }
        let t1 = Trace.now()
        lastNavigationPipelineMs = Double(t1 &- navigationStart) / 1e6
        let updates = hudUpdates
        presentCurrent()
        let t2 = Trace.now()
        // The HUD switches to the target in the same frame as the swap; `show` updated it already if it showed one.
        if hudUpdates == updates { updateHUD() }
        if Trace.enabled {
            let t3 = Trace.now()
            Trace.log(String(format: "nav main thread: pipeline %.3f  present %.3f  hud %.3f ms",
                             Double(t1 &- navigationStart) / 1e6, Double(t2 &- t1) / 1e6, Double(t3 &- t2) / 1e6))
        }
        if rescanPace.isWaiting { listAfterStep() }
    }

    private func armLoadingIndicator(for file: ImageFile) {
        loadingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pipeline.currentFile == file, !self.isShowing(file) else { return }
            self.hud.setLoading(true)
            Trace.log("progress line: \(file.name) has no pixels 150 ms after navigation")
        }
        loadingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func setLoading(_ loading: Bool) {
        if !loading { loadingWork?.cancel(); loadingWork = nil }
        hud.setLoading(loading)
    }

    // MARK: HUD

    /// Where the last `updateHUD` spent its time (ms), with `PEEKABOO_TRACE` only: building the info line's content, the
    /// info overlay taking it, the title, the image list.
    private struct HUDUpdateSplit { var content = 0.0, info = 0.0, title = 0.0, list = 0.0 }
    private var lastHUDSplit = HUDUpdateSplit()
    /// `updateInfo` calls, so that a navigation whose `show` updated the HUD does not update it again.
    private var hudUpdates = 0
    /// Lines built (`hudContent`), the photo on screen's and the neighbours' (tests: a step to a neighbour builds one, the
    /// new next-but-one's).
    private(set) var linesBuilt = 0
    /// The title's parts of the photo on screen, from its last info update (nil: none).
    private var hudTitle: (name: String, position: String)?

    /// The HUD of the photo on screen: its info overlay (drawn in the next frame), then the rest (`afterHUD`). Something
    /// every line shows may have changed without a step (the folder listed after the photo opened, the picks, a filter,
    /// the mode): the neighbours' lines are then drawn again at once, not at the next step, which still only swaps its
    /// line in. A step does not come here (`show` updates the HUD), nor a zoom or a resize: a zoom changes the
    /// neighbours' lines only with keep zoom on, and `afterGeometryChange` draws them again then; the step after a resize
    /// draws them for the new size.
    private func updateHUD() {
        updateInfo()
        afterHUD()
        redrawNeighbourInfoIfStale()
    }

    /// Something every line shows may have changed without a step: the neighbours' lines are drawn again at once if so
    /// (a `hudState` compared, when nothing did).
    private func redrawNeighbourInfoIfStale() {
        guard hud.drawsInfo, !pipeline.isSkimming else { return }
        let state = hudState
        if state != neighbourInfoState { prepareNeighbourInfo(state) }
    }

    /// The info overlay of the photo on screen, for the next frame: a line drawn ahead (a neighbour's) shows in it, one
    /// that is not is drawn off the main thread and shows once it is.
    private func updateInfo() {
        let tracing = Trace.enabled
        let started = tracing ? Trace.now() : 0
        hudUpdates &+= 1
        guard let file = pipeline.currentFile else {
            hudTitle = nil
            hud.setContent(HUDContent())
            return
        }
        let built = hudContent(ofCurrent: file)
        hudTitle = (built.name, built.position)
        let builtAt = tracing ? Trace.now() : 0
        hud.setContent(built.content)
        if tracing {
            lastHUDSplit.content = Double(builtAt &- started) / 1e6
            lastHUDSplit.info = Trace.ms(since: builtAt)
        }
    }

    /// The HUD of `file`, the photo on screen, as it is shown now.
    private func hudContent(ofCurrent file: ImageFile) -> (content: HUDContent, name: String, position: String) {
        hudContent(for: file, at: pipeline.index, onScreen: isShowing(file) ? renderer.image : nil, tier: shownTier,
                   zoom: renderer.effectiveScale, direction: pipeline.navigation.direction)
    }

    /// After the info overlay: the title, the pause that remembers the photo on screen, the image list, the thumbnail grid
    /// (all in the same turn as the frame).
    private func afterHUD() {
        let tracing = Trace.enabled
        let started = tracing ? Trace.now() : 0
        titleMayHaveChanged()
        // The metadata window follows the photo on screen at a pause (#121): closed, this is one branch.
        if metadataOpen { metadataMayHaveChanged() }
        // VoiceOver says it at a pause too (#128): off, this is one branch.
        voiceOver?.sceneMayHaveChanged()
        // Another photo on screen is remembered at the next pause: while one is awaited, this is one branch.
        if resumeStore != nil, !pauseScheduled, !holdsPosition, let file = pipeline.currentFile,
           !Self.sameStamp(file, rememberedFile), configStore.config.resume {
            schedulePause()
        }
        let listed = tracing ? Trace.now() : 0
        syncImageList()
        if gridOpen { syncGrid() }
        if tracing {
            lastHUDSplit.title = Double(listed &- started) / 1e6
            lastHUDSplit.list = Trace.ms(since: listed)
        }
    }

    /// The HUD of `file`, photo `index` of the browsing set, with `onScreen` of tier `tier` shown at `zoom` (nil: no
    /// pixels of it): the photo on screen's, or a neighbour's as it will be once a step shows it. With the title's parts.
    /// `frame`: the frame of the animation on screen its details name (nil: the player's). `leaving`: as it reads once a step
    /// has taken the photo on screen out of the filtered set (the places after it one lower, the set one smaller).
    private func hudContent(for file: ImageFile, at index: Int, onScreen: DecodedImage?, tier: Tier?, zoom: Double,
                            direction: Int, frame: Int? = nil,
                            leaving: Bool = false) -> (content: HUDContent, name: String, position: String) {
        linesBuilt &+= 1
        let compared = placeCompared(of: index, leaving: leaving).map { "\($0.number) of \($0.count) selected" }
        let index = leaving && index > pipeline.index ? index - 1 : index
        let position: String
        var counter: String?
        /// What is left of the filtered set while the photo on screen is not in it (the picks-only view: `counter`).
        var left: String?
        let target = configStore.config.cullTarget
        let count = pipeline.files.count - (leaving ? 1 : 0)
        /// `Picks 37`, or against the target: `Picks 37/40`.
        func picksCounter(_ count: Int) -> String { target > 0 ? "Picks \(count)/\(target)" : "Picks \(count)" }
        // Shown once the folder's first tag read has landed: before, it would count only the picks seen so far.
        let countsPicks = picksKnown && (!picks.isEmpty || target > 0)
        if listingPending {
            position = "…/…"
        } else if let filter {
            // Until the folder's first tag read lands, the filtered set's size is not known yet.
            let known = filterKnown
            if matches(file) {
                // The position counts the filtered set (`Picks 12/37`, `Yellow 12/120`); in the picks-only view, the
                // target shows on its own.
                let total = known ? "\(count)" : "…"
                if filter == .picks {
                    position = "Picks \(index + 1)/\(total)"
                    if target > 0 { counter = "Target \(target)" }
                } else {
                    position = "\(filterName) \(index + 1)/\(total)"
                    if countsPicks { counter = picksCounter(picks.count) }
                }
            } else {
                // A photo the filter does not keep (its marks changed on screen, or the filter began on it) stays until
                // the user moves on.
                let inSet = count - 1
                if filter == .picks {
                    position = "Not a pick"
                    counter = !known ? "Picks …" : inSet == 0 ? "No picks left" : picksCounter(inSet)
                } else {
                    position = "Filtered out"
                    if countsPicks { counter = picksCounter(picks.count) }
                    left = !known ? "\(filterName) …" : inSet == 0 ? "\(filterName): none left" : "\(filterName) \(inSet)"
                }
            }
        } else if treeListing != nil {
            // A tree whose subfolders are still listing: the images so far (#120).
            position = "\(index + 1)/\(count)…"
        } else {
            // A folder that may not be listed has images nobody counted.
            position = "\(index + 1)/\(refusedListing == nil ? "\(count)" : "?")"
            if countsPicks { counter = picksCounter(picks.count) }
        }
        let name = displayName(of: file)
        var parts = [name, position]
        // Which one of the photos compared it is comes first, where else its place in the set does (#115).
        if let compared { parts.insert(compared, at: 1) }
        // Where in its burst the photo is (#106): a binary search, in the burst view only.
        if burstView { parts.append(burstPosition(at: index)) }
        // The cull counter (#99), once the folder's tags are read: every count is kept as the tags change, so this is O(1).
        if picksKnown {
            let stars = configStore.config.cullMinRating
            let rated = picks.ratedCount(atLeast: stars)
            if rated > 0 { parts.append("★\(stars)+ \(rated)") }
            if picks.rejectCount > 0 { parts.append("✗ \(picks.rejectCount)") }
        }
        if let counter { parts.append(counter) }
        if let left { parts.append(left) }
        let info = pipeline.info(for: file)
        if let info {
            parts.append("\(info.orientedWidth)×\(info.orientedHeight)")
        } else if let onScreen {
            parts.append("\(onScreen.fullWidth)×\(onScreen.fullHeight)")
        }
        if onScreen != nil { parts.append("Zoom \(KeyLabels.percent(zoom))%") }
        // A camera RAW at 100 % and beyond: what is on screen, the camera's JPEG (its preview while the full tier decodes,
        // then the full-size one) or the RAW decode (#97). It comes with the pixels and the zoom the line shows anyway, so
        // the neighbours' lines drawn ahead have it, and a full tier of the kind shown changes nothing.
        if let source = onScreen?.rawSource, Self.isActualSizeOrBeyond(zoom) {
            parts.append(source == .jpeg ? "JPEG" : "RAW")
        }
        if let summary = tagSummaries[file.url], !summary.isEmpty { parts.append(summary) }
        if configStore.config.ratingXMP, let stars = fileRatingText(of: file) { parts.append(stars) }
        if failureReason(for: file) != nil { parts.append("cannot open") }
        var content = HUDContent(line: parts.joined(separator: "  ·  "))
        if hud.mode == .full { content.details = detailRows(file, info, onScreen, tier: tier, frame: frame) }
        // Where marking goes on to while auto-advance is on (#101, #102).
        content.badge = autoAdvanceBadge(direction: direction)
        return (content, name, compared ?? position)
    }

    /// Which one of the photos selected photo `i` of the set is, and of how many, while these are compared (#115: `3 of 40
    /// selected`); nil: they are not. `leaving`: as `hudContent`.
    private func placeCompared(of i: Int, leaving: Bool = false) -> (number: Int, count: Int)? {
        pipeline.subset.map { ($0.place(of: i) + (leaving && i > pipeline.index ? 0 : 1), $0.count - (leaving ? 1 : 0)) }
    }

    // MARK: Neighbours' info lines

    /// What the info line of every photo depends on besides the photo itself: when it changes, the lines drawn ahead for
    /// the neighbours are drawn again.
    private struct HUDState: Equatable {
        var open = 0, files = 0, filesRevision = 0
        var listing = false, tree = false, refused = false
        /// The photos are named after their folders (`spansFolders`).
        var folders = false
        var filter = "", picksKnown = false, picks = 0, rated = 0, rejects = 0, target = 0, minRating = 0
        var autoAdvance = false, mode = AppConfig.HUDMode.minimal
        /// The burst view's bursts (`burstsChanges`; -1 with the view off, whose lines name no burst).
        var bursts = -1
        /// The photos compared as they were selected (#115), whose lines say which of them each is: which these are
        /// (`ImagePipeline.subsetRevision`), and how many.
        var comparison = 0, compared = 0
        /// What the lines are laid out for besides the view: a compare pane's width, and the text's size.
        var pane: CGSize?, style = HUDStyle()
        var drawable = CGSize.zero, keepZoom = false, zoom = ZoomMode.fit
        /// The filter no longer keeps the photo on screen (one un-picked in the picks-only view): the next step takes it
        /// out of the filtered set (`navigate`), and the neighbours' lines are drawn as they read after that.
        var leaves = false

        /// The state once a step has taken the photo on screen out of the filtered set (`ImagePipeline.removeFile`: one
        /// file fewer, one revision more), which the neighbours' lines drawn while it `leaves` are drawn for.
        var afterLeaving: HUDState {
            var state = self
            state.files -= 1
            state.filesRevision &+= 1
            state.compared = max(state.compared - 1, 0)
            state.leaves = false
            return state
        }
    }

    private var hudState: HUDState {
        // The two settings read from the store's config, not a copy of all of it.
        let minRating = configStore.config.cullMinRating
        return HUDState(open: openGeneration, files: pipeline.files.count, filesRevision: pipeline.filesRevision,
                        listing: listingPending, tree: treeListing != nil, refused: refusedListing != nil,
                        folders: spansFolders,
                        filter: filter == nil ? "" : filterName, picksKnown: picksKnown, picks: picks.count,
                        rated: picks.ratedCount(atLeast: minRating), rejects: picks.rejectCount,
                        target: configStore.config.cullTarget, minRating: minRating, autoAdvance: autoAdvance, mode: hud.mode,
                        bursts: burstView ? burstsChanges : -1, comparison: pipeline.subsetRevision,
                        compared: pipeline.subset?.count ?? 0, pane: hud.paneSize, style: hud.style,
                        drawable: viewerView.metalLayer.drawableSize, keepZoom: renderer.keepZoom,
                        zoom: renderer.keepZoom ? renderer.zoomMode : renderer.fit,
                        leaves: filter != nil && pipeline.currentFile.map { !matches($0) } == true)
    }

    /// The state the neighbours' lines were drawn ahead for.
    private var neighbourInfoState = HUDState()
    /// The neighbours' lines drawn ahead, by file: the pixels it had then (the tier a step there shows), the line and
    /// the title's parts.
    private var neighbourInfo: [URL: PreparedInfo] = [:]
    /// The lines drawn ahead for the state before (`neighbourInfoState` just changed, a mark's counters say): a step
    /// before its new line is drawn shows this one, the photo's own (its counters one change behind, for a frame), not the
    /// line of the photo it leaves. A key that marks the photo and goes on does both in one turn (#101, #102); the next
    /// `prepareNeighbourInfo` (that step's) forgets them.
    private var previousNeighbourInfo: [URL: PreparedInfo] = [:]
    private struct PreparedInfo {
        let pixels: ObjectIdentifier?
        let content: HUDContent
        let name: String, position: String
    }

    /// Draw ahead, off the main thread, the info lines of the neighbours the renderer prepares (±1, +2), as each will
    /// be once a step shows it, so that the step only swaps its line in (#147). A step builds the line of the new
    /// next-but-one only; the others were drawn at an earlier step, unless something every line shows changed. Their tags
    /// are read now too, so that a rating or a label is in the line drawn. While skimming, only the next photo's in the
    /// direction of travel: the next key repeat shows it (the renderer prepares nothing then). While the photo on screen
    /// `leaves` the filtered set, as they read once a step has taken it out (their places after it one lower, the set one
    /// smaller).
    private func prepareNeighbourInfo(_ state: HUDState? = nil) {
        guard hud.drawsInfo else { return }
        let state = state ?? hudState
        if state != neighbourInfoState {
            neighbourInfoState = state
            // For a step in this very turn (a mark's), until the next call.
            if !neighbourInfo.isEmpty { previousNeighbourInfo = neighbourInfo }
            neighbourInfo.removeAll(keepingCapacity: true)
        } else if !previousNeighbourInfo.isEmpty {
            previousNeighbourInfo.removeAll()
        }
        let files = pipeline.files
        var contents: [HUDContent] = []
        contents.reserveCapacity(3)
        let offsets = pipeline.isSkimming ? (pipeline.navigation.direction >= 0 ? Self.skimForward : Self.skimBackward)
            : neighbourOffsets()
        for offset in offsets {
            guard let j = neighbour(offset) else { continue }
            contents.append(neighbourContent(files[j], at: j, leaving: state.leaves))
        }
        // Every neighbour's line, drawn or not: the HUD keeps their boxes (and draws one it had to drop again).
        if !contents.isEmpty { hud.prepare(contents) }
    }

    private static let skimForward = [1]
    private static let skimBackward = [-1]

    /// The line of neighbour `file` (photo `j`): the one drawn ahead while it is still its line, else built now.
    /// `leaving`: as it reads once a step has taken the photo on screen out of the filtered set.
    private func neighbourContent(_ file: ImageFile, at j: Int, leaving: Bool) -> HUDContent {
        let best = pipeline.best(for: file)
        let pixels = best.map { ObjectIdentifier($0.pixels) }
        if let prepared = neighbourInfo[file.url], prepared.pixels == pixels { return prepared.content }
        if !knowsTags(of: file), tagReadSerials[file.url] == nil { loadTags(for: file) }
        // A step there shows its best tier at the scale it opens with, heading that way.
        let zoom = best.map(renderer.openingScale(of:)) ?? 1
        let built = hudContent(for: file, at: j, onScreen: best, tier: best?.tier, zoom: zoom, direction: j - pipeline.index,
                               leaving: leaving)
        // Only the neighbours' lines matter (a long browse would keep every file it passed): the others go once there are a
        // few dozen, never the lines the next steps swap in.
        if neighbourInfo.count >= 32 { keepOnlyNeighboursInfo() }
        neighbourInfo[file.url] = PreparedInfo(pixels: pixels, content: built.content, name: built.name, position: built.position)
        return built.content
    }

    /// Forget the lines drawn ahead for files that are no neighbours any more (either way: ±1, ±2).
    private func keepOnlyNeighboursInfo() {
        let files = pipeline.files
        var neighbours = Set<URL>()
        for offset in Self.forwardNeighbours + Self.backwardNeighbours {
            if let j = neighbour(offset) { neighbours.insert(files[j].url) }
        }
        neighbourInfo = neighbourInfo.filter { neighbours.contains($0.key) }
    }

    /// A neighbour's pixels, tags or decode outcome changed after its line was drawn ahead: draw it again now (with the
    /// other neighbours' lines, which the HUD keeps).
    private func neighbourInfoChanged(_ file: ImageFile) { neighbourInfoChanged(file.url) }

    private func neighbourInfoChanged(_ url: URL) {
        guard neighbourInfo.removeValue(forKey: url) != nil, hud.drawsInfo else { return }
        prepareNeighbourInfo()
    }

    /// A step shows `image` of `file`: the line drawn ahead for it goes into this frame, if it was drawn for these very
    /// pixels and nothing every line shows changed since (`state`), or only the photo the step left went out of the
    /// filtered set, which the lines were drawn for (`HUDState.leaves`): a lookup, no line built for the step. Its tags,
    /// pixels and decode outcome changing since drew it again (`neighbourInfoChanged`), so it is the line `updateInfo`
    /// would build. True if it went in. Its box not drawn yet (the state changed in this very turn: a mark, then its
    /// step), the line drawn for the state before shows meanwhile. Drawn for another state (the step's turn changed
    /// the set otherwise: the photo on screen moved or trashed, a resize), the line is built after the frame
    /// (`updateInfo`), and the step's frame shows the one drawn before for the same pixels (its position or zoom one
    /// change behind, for a frame) rather than the line of the photo left.
    private func swapInPreparedInfo(for file: ImageFile, showing image: DecodedImage, state: HUDState) -> Bool {
        let pixels = ObjectIdentifier(image.pixels)
        guard let prepared = neighbourInfo[file.url], prepared.pixels == pixels else { return false }
        // The badge follows the direction of travel the step set (Home and End head the way they go on, not the way
        // they move); everything else is the line's.
        let badge = autoAdvanceBadge(direction: pipeline.navigation.direction)
        func before(_ info: PreparedInfo?) -> HUDContent? {
            guard let info, info.pixels == pixels else { return nil }
            var content = info.content
            content.badge = badge
            return content
        }
        if state != neighbourInfoState {
            guard neighbourInfoState.leaves, state == neighbourInfoState.afterLeaving else {
                for meanwhile in [before(prepared), before(previousNeighbourInfo[file.url])] {
                    if let meanwhile, hud.showMeanwhile(meanwhile) { break }
                }
                return false
            }
            // Drawn for the set without the photo just left: the lines drawn ahead are this state's.
            neighbourInfoState = state
        }
        hudUpdates &+= 1
        hudTitle = (prepared.name, prepared.position)
        if Trace.enabled { lastHUDSplit.content = 0; lastHUDSplit.info = 0 }
        var content = prepared.content
        content.badge = badge
        let interim = previousNeighbourInfo.isEmpty ? nil : before(previousNeighbourInfo[file.url])
        hud.setContent(content, frameFollows: true, interim: interim)
        return true
    }

    /// A step to every neighbour would swap its line in (tests): each has its sharp tier and its tags read, its line is
    /// drawn ahead for them in the state of now, and the HUD draws nothing more.
    var neighbourLinesDrawnForTests: Bool {
        guard !hud.isDrawing else { return false }
        guard hud.drawsInfo else { return true }
        let files = pipeline.files
        let state = hudState
        return neighbourOffsets().allSatisfy { offset in
            guard let j = neighbour(offset) else { return true }
            let url = files[j].url
            guard let best = pipeline.best(for: files[j]), best.tier != .preview, tagReadSerials[url] == nil else { return false }
            return state == neighbourInfoState && neighbourInfo[url]?.pixels == ObjectIdentifier(best.pixels)
        }
    }

    /// The HUD `updateInfo` would build for the photo on screen now (tests: a line swapped in must be it).
    var builtHUDContentForTests: HUDContent? {
        guard let file = pipeline.currentFile else { return nil }
        return hudContent(for: file, at: pipeline.index, onScreen: isShowing(file) ? renderer.image : nil, tier: shownTier,
                          zoom: renderer.effectiveScale, direction: pipeline.navigation.direction).content
    }

    /// Where marking goes on to while auto-advance is on (#101, #102); nil while it is off.
    private func autoAdvanceBadge(direction: Int) -> String? {
        guard autoAdvance else { return nil }
        return direction < 0 ? "Auto-advance ←" : "Auto-advance →"
    }

    // MARK: VoiceOver (#128)

    /// Follow VoiceOver being turned on and off (KVO, 0.2 ms to set up): from a second after launch, never on the launch
    /// path. `workspace`: tests pass their own.
    func followVoiceOver(_ workspace: NSWorkspace = .shared) {
        voiceOverObserver = workspace.observe(\.isVoiceOverEnabled, options: .initial) { [weak self] workspace, _ in
            let isOn = workspace.isVoiceOverEnabled
            DispatchQueue.main.async { self?.setVoiceOver(isOn) }
        }
    }

    /// `post` tells VoiceOver (tests listen themselves).
    func setVoiceOver(_ isOn: Bool, post: ((VoiceOver.Event) -> Void)? = nil) {
        guard isOn else {
            voiceOver = nil
            hud.onToast = nil
            return
        }
        guard voiceOver == nil else { return }
        voiceOver = VoiceOver(
            scene: { [weak self] in
                guard let self, !self.isClosed else { return nil }
                return .init(photo: self.pipeline.currentFile?.url, message: self.hud.messageText,
                             panes: self.compare?.count ?? 0, help: self.hud.isHelpVisible, awaits: self.awaitedWords,
                             step: self.steps, cells: self.gridInFront ? self.grid?.cells : nil)
            },
            photo: { [weak self] in self.map { $0.viewer($0.viewerView, photoIn: nil).sentence } ?? "" },
            sinceStep: { [weak self, pipeline] in
                min(pipeline.navigation.msSinceNav(now: Trace.now()), self?.grid?.tiles.msSinceMoved ?? .infinity)
            },
            post: post ?? { [weak self] event in
                guard let self else { return }
                VoiceOver.post(event, of: self.gridInFront ? self.grid?.page ?? self.viewerView : self.viewerView)
            })
        hud.onToast = { [weak self] text, seconds in
            guard let self else { return }
            self.voiceOver?.toastShown(self.inWords(text), seconds: seconds)
        }
    }

    private func inWords(_ text: String, counts: Bool = false) -> String {
        VoiceOver.words(text, star: config.starCharacter, counts: counts)
    }

    /// What the words of the photo on screen lack yet: its place while the set is listed or the filter's tags are read, its
    /// marks while its own are.
    private var awaitedWords: VoiceOver.Awaited {
        var awaited: VoiceOver.Awaited = []
        if listingPending || treeListing != nil || filter != nil && !filterKnown { awaited.insert(.count) }
        if let file = pipeline.currentFile, tagReadSerials[file.url] != nil || picksToRead.contains(file.name) {
            awaited.insert(.marks)
        }
        return awaited
    }

    /// Worked out at each call: VoiceOver asks when it reads, and a pause says it. The state says what the info line does
    /// of this photo: its position, its place in a burst if the bursts are made, its marks, why it cannot be shown.
    func viewer(_: ViewerView, photoIn pane: Int?) -> PhotoInWords {
        var index: Int? = pipeline.index
        var photo = PhotoInWords(name: "No photo")
        if let pane {
            index = nil
            if let compare, compare.frames.indices.contains(pane) {
                photo.isSelected = pane == compare.selected
                photo.frame = compare.frames[pane]
                index = compare.panes[pane].file.flatMap { pipeline.index(of: $0.url, name: $0.name) }
            }
        }
        guard let index, pipeline.files.indices.contains(index) else {
            if pane == nil, let message = hud.messageText { photo.name = inWords(message) }
            return photo
        }
        photo.name = displayName(of: pipeline.files[index])
        photo.state = stateInWords(of: index, inGrid: gridInFront)
        return photo
    }

    /// What there is to say of photo `index` of the set, in the grid or in the viewer.
    private func stateInWords(of index: Int, inGrid: Bool) -> String {
        let file = pipeline.files[index]
        var parts = [positionInWords(of: file, at: index)]
        if inGrid {
            if pipeline.selection.contains(index) { parts.insert("selected", at: 0) }
        } else if let compared = placeCompared(of: index) {
            parts.insert("\(Self.grouped(compared.number)) of \(Self.grouped(compared.count)) selected", at: 0)
        }
        if let bursts = burstsAsMade, bursts.state(of: index) == .timed {
            let place = bursts.number(of: index)
            if place.count > 1 { parts.append("\(place.number) of \(place.count) in its burst") }
        }
        // (Its own tags are read only of a photo that was on screen, or next to it.)
        let marks = picks.marks(of: file), own = tags[file.url] ?? FileTags(marks, star: config.starCharacter)
        parts += own.flags.map { inWords($0) }
        // Of several colours all, as its cell shows them, and not Finder's alone.
        let colors = marks.labels.numbers.compactMap { FileTags.labelNames.indices.contains($0) ? FileTags.labelNames[$0] : nil }
        if colors.count > 1, let last = colors.last {
            parts.append("labels \(colors.dropLast().joined(separator: ", ")) and \(last)")
        } else if let label = own.label {
            parts.append(inWords(label))
        }
        if config.ratingXMP, let stars = fileRatingText(of: file) { parts.append(inWords(stars)) }
        if file.pairedRAW != nil { parts.append("RAW and JPEG") }
        if let reason = failureReason(for: file) ?? FileActions.gone(file) { parts.append("cannot be opened: \(reason)") }
        return parts.joined(separator: ", ")
    }

    /// `5,000`
    static func grouped(_ n: Int) -> String {
        n.magnitude < 1000 ? "\(n)" : n.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    /// The info line's position of `file`, photo `index` of the set, in words: `42 of 5,000`, `3 of 40 in Yellow`.
    private func positionInWords(of file: ImageFile, at index: Int) -> String {
        let number = Self.grouped
        if listingPending { return "still listing the folder" }
        if filter != nil, !matches(file) { return filter == .picks ? "not a pick" : "filtered out" }
        let count = refusedListing == nil && (filter == nil || filterKnown) ? pipeline.files.count : nil
        let position = "\(number(index + 1)) of \(count.map(number) ?? "an unknown number")"
        if filter == .picks { return position + (count.map { $0 == 1 ? " pick" : " picks" } ?? " of picks") }
        if filter != nil { return position + " in " + inWords(filterName) }
        return position + (treeListing == nil ? "" : " so far")
    }

    func viewerParts(_: ViewerView) -> [ViewerView.Part] {
        if let help = hud.helpSections {
            let lines = help.flatMap { section in
                [section.title] + section.lines.map { "\(inWords($0.title)): \(VoiceOver.keys($0.keys))" }
            }
            return lines.enumerated().map { .line($0.offset, $0.element) }
        }
        return (0..<(compare?.count ?? 0)).map { .pane($0) }
    }

    func viewer(_: ViewerView, frameOfHelpLine line: Int) -> CGRect { hud.helpLineFrame(line) }

    func viewerDetails(_: ViewerView) -> [(label: String, value: String)] {
        guard let file = pipeline.currentFile else { return [] }
        // The name as it is, the counts after it in words; of the details only the animation's frame is a count.
        let (content, name, _) = hudContent(ofCurrent: file)
        var details = [(label: "Info", value: name + inWords(String(content.line.dropFirst(name.count)), counts: true))]
        let image = isShowing(file) ? renderer.image : nil
        details += detailRows(file, pipeline.info(for: file), image, tier: shownTier).map {
            ($0.label, inWords($0.value, counts: $0.label == "Frame"))
        }
        if autoAdvance {
            let direction = pipeline.navigation.direction < 0 ? "previous" : "next"
            details.append(("Auto-advance", "on, to the \(direction) photo"))
        }
        return details
    }

    // MARK: Title

    /// How long browsing must pause before the window's title follows the photo on screen (internal for tests).
    var titleQuietTime: TimeInterval = 1.5
    /// A pause is awaited to title the window with the photo on screen (`titleCheck`).
    private var titleCheckScheduled = false

    // MARK: Metadata window (#121)

    /// Built the first time `view.metadata` opens it, never at launch (tests read it).
    private(set) var metadataWindow: MetadataWindowController?
    /// The metadata window is open: it follows the photo on screen at pauses.
    private var metadataOpen = false
    /// A pause is awaited to show the photo on screen in the metadata window (`metadataCheck`).
    private var metadataCheckScheduled = false
    /// How long browsing must pause before the metadata window follows the photo on screen (internal for tests): its
    /// AppKit update runs on the main thread, so never in a skim or between two steps of a cull at 3 Hz (the pause's
    /// `quietTime`).
    var metadataQuietTime: TimeInterval = 0.5

    /// `view.metadata`: open the metadata window on the photo on screen (built the first time), or close it.
    private func toggleMetadata() {
        if metadataOpen {
            metadataWindow?.close()
            return
        }
        let started = Trace.now()
        let building = metadataWindow == nil
        if building {
            let controller = MetadataWindowController(uiState: uiState, presentation: presentation)
            // Its close button too.
            controller.onClose = { [weak self] in self?.metadataOpen = false }
            controller.listView.onCopy = { [weak self] in self?.fileActions.copyString($0) }
            metadataWindow = controller
        }
        metadataOpen = true
        metadataWindow?.open()
        metadataWindow?.display(pipeline.currentFile)
        Trace.log(String(format: "metadata window %@ in %.2f ms", building ? "built and opened" : "opened",
                         Trace.ms(since: started)))
    }

    /// The photo on screen may have changed: the metadata window shows it once browsing pauses for
    /// `metadataQuietTime`. A step costs this one branch while a pause is awaited.
    private func metadataMayHaveChanged() {
        guard !metadataCheckScheduled else { return }
        metadataCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + metadataQuietTime) { [weak self] in self?.metadataCheck() }
    }

    /// The pause, unless the user navigated within `metadataQuietTime`: then a little later (as `titleCheck`).
    private func metadataCheck() {
        let quietMs = metadataQuietTime * 1000
        let since = pipeline.navigation.msSinceNav(now: Trace.now())
        if since < quietMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + (quietMs - since) / 1000 + 0.005) { [weak self] in
                self?.metadataCheck()
            }
            return
        }
        metadataCheckScheduled = false
        guard metadataOpen else { return }
        metadataWindow?.display(pipeline.currentFile)
    }

    /// The window's title names the photo on screen for the Window menu, Mission Control and VoiceOver, which read it
    /// rarely, while setting it costs the main thread 2–4 ms in one turn (the setter and the commit it causes: 1.9 ms
    /// 0.1 s after a step, 3.7–3.9 ms after a pause, on an efficiency core slowed down meanwhile; #147): it follows the
    /// photo once browsing pauses for `titleQuietTime`, and at once when the Window menu is about to show
    /// (`updateTitleNow`), never at every step. So does the image list's own selection, which VoiceOver reads too
    /// (`ImageListPanel.syncTableSelection`). A step costs this one branch while a pause is awaited.
    private func titleMayHaveChanged() {
        guard !titleCheckScheduled else { return }
        titleCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + titleQuietTime) { [weak self] in self?.titleCheck() }
    }

    /// The pause, unless the user navigated within `titleQuietTime`: then a little later (as `pauseCheck`).
    private func titleCheck() {
        let quietMs = titleQuietTime * 1000
        let since = pipeline.navigation.msSinceNav(now: Trace.now())
        if since < quietMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + (quietMs - since) / 1000 + 0.005) { [weak self] in
                self?.titleCheck()
            }
            return
        }
        titleCheckScheduled = false
        updateTitleNow()
        imageList?.syncTableSelection()
    }

    /// Title the window with the photo on screen now: at a pause, and when the Window menu is about to show.
    func updateTitleNow() {
        titleGrid()
        let title = hudTitle.map { "\($0.name) — \($0.position)" } ?? "Peekaboo"
        guard let window, window.title != title else { return }
        window.title = title
    }

    /// Full mode's rows of `file`, with `image` of tier `tier` shown (the photo on screen, or a neighbour once shown), and
    /// of an animation on screen frame `frame` (nil: the player's).
    private func detailRows(_ file: ImageFile, _ info: ImageInfo?, _ image: DecodedImage?, tier: Tier?,
                            frame: Int? = nil) -> [HUDContent.Row] {
        var rows: [HUDContent.Row] = []
        let exif = info?.exif ?? [:]
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append(.init(label: label, value: value)) }
        }
        add("Camera", exif["camera"])
        add("Lens", exif["lens"])
        // The decoder formats each value ("35 mm", "f/2.8", "1/250 s", "ISO 100"): one exposure row.
        let exposure = ["focal", "aperture", "shutter", "iso"].compactMap { exif[$0] }.filter { !$0.isEmpty }
        if !exposure.isEmpty { add("Exposure", exposure.joined(separator: "  ")) }
        add("Date", exif["date"])
        add("Profile", exif["profile"] ?? info?.colorProfileName)
        var format = exif["format"] ?? info.map { Self.formatName($0.typeIdentifier) }
        if let info, info.hasGainMap { format = (format ?? "") + " · HDR gain map" }
        if let info, info.frameCount > 1 { format = (format ?? "") + " · \(info.frameCount) frames" }
        add("Format", format)
        if let player, player.url == file.url {
            add("Frame", "\((frame ?? player.index) + 1)/\(player.frameCount)"
                + (player.isPlaying ? "" : player.isFinished ? " · ended" : " · paused"))
        }
        if let info {
            let mp = Double(info.pixelWidth * info.pixelHeight) / 1e6
            add("Pixels", "\(info.orientedWidth)×\(info.orientedHeight) (\(String(format: "%.1f", mp)) MP)")
        }
        if file.byteSize > 0 { add("Size", ByteCountFormatter.string(fromByteCount: file.byteSize, countStyle: .file)) }
        if let image, let tier {
            add("Shown", "\(tier) \(image.pixels.width)×\(image.pixels.height)\(image.isHDR ? " HDR" : "")"
                + (image.isApproximate ? " (first scans)" : "")
                + (image.rawSource.map { $0 == .jpeg ? " · camera JPEG" : " · RAW decode" } ?? ""))
        }
        return rows
    }

    private static func formatName(_ uti: String) -> String {
        let known = ["public.jpeg": "JPEG", "public.png": "PNG", "public.heic": "HEIC", "public.heif": "HEIF",
                     "public.avif": "AVIF", "org.webmproject.webp": "WebP", "public.tiff": "TIFF",
                     "public.jpeg-xl": "JPEG XL", "com.compuserve.gif": "GIF", "com.adobe.raw-image": "DNG"]
        if let name = known[uti] { return name }
        return uti.split(separator: ".").last.map { $0.uppercased() } ?? uti
    }

    /// The tags of `file` have been read, of the version listed now. One lookup.
    private func knowsTags(of file: ImageFile) -> Bool { tags[file.url]?.areOf(file) ?? false }

    private func loadTags(for file: ImageFile, force: Bool = false) {
        if !force, knowsTags(of: file) { return }
        let url = file.url
        // Two reads of one file can land out of order (a tag written between them): only the last one asked for counts.
        tagReadSerial &+= 1
        let serial = tagReadSerial, listing = FileActions.listing
        tagReadSerials[url] = serial
        // A folder-wide read that begins meanwhile (a copy's, say) is newer, and what lands during it keeps its state.
        let picksGeneration = picksReadGeneration
        let star = configStore.config.starCharacter.first ?? "★", readTags = readTags
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // The tag attribute itself, as the folder-wide read does: the tags' colours too, which the filter reads. Its
            // label number from a fresh URL: NSURL caches resource values, which would hide a tag just written.
            // A file that a rename has been past (#125) is read under its new name, never as one without tags.
            let none = FileOperations.Tags()
            var version = FileStamp(file)
            let isListed = version != nil
            let read = FileActions.reading(url, of: listing) {
                // Opened before its folder was listed: the version there is now, before its tags are read.
                if !isListed { version = FileStamp(FileOperations.imageFile(at: $0)) }
                let tags = readTags(URL(fileURLWithPath: $0.path, isDirectory: false))
                return tags == none ? nil : tags
            }
            // No file at that name (#264): a rename has just taken it away and is not noted yet, say.
            let isMissing = read.map { $0.result == nil && access($0.place.path, F_OK) != 0 } ?? false
            let tags = read?.result ?? none
            let result = FileTags(names: tags.names, labelNumber: tags.label, version: version)
            let marks = FileOperations.marks(of: tags, star: star)
            DispatchQueue.main.async {
                guard let self, self.tagReadSerials[url] == serial else { return }
                self.tagReadSerials[url] = nil
                // Read before it, this read must not undo what the folder's read finds: the file is read again (a tag
                // read ahead for a neighbour can still be in flight when a copy reads the folder's tags).
                // Nor is anything known of it when the photos were listed by new names meanwhile.
                guard picksGeneration == self.picksReadGeneration, read != nil else { return self.loadTags(for: file, force: true) }
                // That says nothing of the photo: its marks stay, and its tags are read when they are needed next, by the name
                // it is listed by then. Those read before may be from before a mark. Its line stays as it is until then.
                guard !isMissing else {
                    self.tags[url] = nil
                    return
                }
                if self.tags.count > self.tagCacheLimit { self.trimTagCache() }
                let changed = self.tags[url].map { $0.names != result.names || $0.labelNumber != result.labelNumber } ?? true
                let summary = result.summary
                let summaryChanged = (self.tagSummaries[url] ?? "") != summary
                self.tags[url] = result
                self.tagSummaries[url] = summary
                // The read also says whether the file is a pick or a reject and how it is rated (e.g. one an undo
                // brought back). Of one that may be of a batch of marks, the read at its end does.
                if self.fileActionsMade?.isMarking == true { self.picksToRead.insert(file.name) }
                let marksChanged = self.configStore.config.ratingStorage == .finderTags && !self.picksToRead.contains(file.name)
                    && (marks == CullMarks() || self.isOfThisOpen(file)) && self.setMarks(file, marks)
                if changed || marksChanged, self.pipeline.currentFile?.url == url {
                    // Its line drawn ahead when it was a neighbour (a label or the stars changed on screen, which no
                    // count every line shows may follow) is not the one a step back to it must show.
                    if summaryChanged { self.neighbourInfo[url] = nil }
                    self.updateHUD()
                }
                // A neighbour's tags, read ahead: its line drawn without them is drawn again with them.
                else if summaryChanged { self.neighbourInfoChanged(file) }
            }
        }
    }

    /// The set lists the photo opened as `before` as `file` (#217: opened in another letter case, or as the RAW of a pair). Tags
    /// still being read by the name before would count as one more photo's, and marks set by it are on the file alone: a
    /// folder's read takes the photo for unchanged. They are read by its own name. A command that waits (#134) is about it.
    private func take(_ file: ImageFile?, openedAs before: ImageFile) {
        guard let file, file != before else { return }
        if commands.first?.photo == before.url { commands[0].photo = file.url }
        tagReadSerials[before.url] = nil
        loadTags(for: file, force: true)
    }

    /// `file` as the set lists it: an undo, and a sidecar written, know a photo opened in another letter case (#217) by the
    /// name it was opened by. One lookup, unless the set browsed has nothing by that name.
    private func listed(_ file: ImageFile) -> ImageFile { found(file) ?? file }

    /// `listed(_:)`, nil when the set browsed does not have it.
    private func found(_ file: ImageFile) -> ImageFile? {
        if let i = pipeline.index(of: file.url, name: file.name) { return pipeline.files[i] }
        guard isBrowsed(file), let i = Rescan.place(of: file, in: browsingSet) else { return nil }
        return browsingSet[i]
    }

    /// How many files' tags are kept (internal for tests): past it, `trimTagCache`.
    var tagCacheLimit = 4096

    /// The photo on screen and the two on each side of it, as the steps go (`ImagePipeline.neighbour`).
    private var near: [Int] { (-2...2).compactMap(pipeline.neighbour) }

    /// Forget the tags read, but the photo on screen's and its neighbours' (`near`): their lines show them, and a neighbour's
    /// read ahead, now the most frequent, would otherwise drop the stars of the photo on screen until it is read again at
    /// the next visit. The tables let go are freed off the main thread.
    private func trimTagCache() {
        let files = pipeline.files
        var kept: [URL: FileTags] = [:], keptSummaries: [URL: String] = [:]
        for j in near {
            let url = files[j].url
            if let t = tags[url] { kept[url] = t }
            if let s = tagSummaries[url] { keptSummaries[url] = s }
        }
        Retired.release(tags, tagSummaries)
        tags = kept
        tagSummaries = keptSummaries
    }

    // MARK: Picks and the filter

    /// The filter keeps the picks: the picks-only view, or another filter with the picks (View › Filter › Picks's check
    /// mark).
    var isPicksOnly: Bool { filter?.flag == .picks }

    /// Auto-advance is on for this session (the Edit menu's check mark).
    var isAutoAdvance: Bool { autoAdvance }

    /// Every file browsed: `allFiles` while a filter is on, else the pipeline's set.
    private var browsingSet: [ImageFile] { filter != nil ? allFiles : pipeline.files }

    /// The filter keeps `file` (any file, without a filter): one lookup.
    private func matches(_ file: ImageFile) -> Bool {
        guard let filter else { return true }
        return picks.matches(file, filter)
    }

    /// The folder's first tag read has landed: every pick of the listing is known (until then the counter would count
    /// only the picks seen so far, such as the photo on screen).
    private var picksKnown: Bool { !picksListing.isEmpty }

    /// The marks known are those of now: not while the tags a batch has just written are read (`picksToRead`), when what is done
    /// with every photo of a mark would be done with those that had it before.
    private var marksKnown: Bool { picksKnown && !marksDue }

    /// How many photos the filter keeps is known. One that was on when a batch wrote the marks keeps its photos, and their count,
    /// until these are read.
    private var filterKnown: Bool { picksKnown && !filterAwaitsMarks }

    /// Which files of the browsing set are picks, rejects, rated and coloured (the same tag read): read off the main thread
    /// (utility QoS) after this run-loop turn, so at launch after the first frame. Files of the listing read last keep
    /// their known state while they are unchanged on disk; new, changed and returning files are read. The metadata sweep
    /// (#168) waits for the read, then covers the same listing; without tags it starts in the next turn.
    /// Where the folder-wide tag read runs (internal for tests, which hold it to see the viewer before it lands).
    var picksReadQueue = DispatchQueue.global(qos: .utility)

    private func readPicks() {
        guard config.ratingStorage == .finderTags, !browsingSet.isEmpty else { return sweepMetadataSoon() }
        let listing = browsingSet
        picksReadGeneration &+= 1
        let generation = picksReadGeneration
        picksRead = generation
        let previous = picksListing
        let known = picks
        let settled = settledRAWs
        let forgotten = picksForgotten
        let forgottenBatches = picksForgottenBatches
        // While a batch marks its photos, or an undo puts their marks back, a read would find some of each: they wait for the one
        // at its end.
        let marked = fileActionsMade?.isMarking == true ? [] : picksToRead
        let star = config.starCharacter
        let sidecars = config.ratingXMP
        picks.beginRead()
        holdSweep()
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.picksReadGeneration else {
                Retired.release(listing, previous)  // possibly the last references to a replaced listing
                return
            }
            self.picksReadQueue.async { [weak self] in
                let started = Trace.now()
                var unknown = forgotten
                for batch in forgottenBatches { unknown.formUnion(batch.urls) }
                if !marked.isEmpty { unknown.formUnion(listing.lazy.filter { marked.contains($0.name) }.map(\.url)) }
                // A photo renamed meanwhile (#125: the listing that has its new name is read again) is read where it is.
                let read = FileOperations.readPicks(of: listing, previous: previous, known: known, unknown: unknown,
                                                    settled: settled, star: star, sidecars: sidecars,
                                                    place: { FileActions.current($0) })
                let ms = Trace.ms(since: started)
                DispatchQueue.main.async {
                    self?.settledRAWs.formUnion(read.settled)
                    guard let self, generation == self.picksReadGeneration else {
                        Retired.release(read)
                        return
                    }
                    self.finishReadingPicks(read, marked: marked.count, ms: ms)
                }
            }
        }
    }

    /// Photos came, or went: `readPicks`, once the read that runs has landed. Thousands of photos on a server take longer to read
    /// than the next ones to come, and each read would begin where the one it replaced began.
    private func readNewPicks() {
        guard picks.isReading, picksRead == picksReadGeneration else { return readPicks() }
        picksReadToFollow = picksRead
    }

    /// The rating `file` carries itself (`[rating] xmp`, #108) when it has no Finder tag rating: `★★★ XMP` from a RAW's
    /// sidecar, `★★★ in file` from the camera or an editor. One lookup.
    private func fileRatingText(of file: ImageFile) -> String? {
        let marks = picks.marks(of: file)
        guard marks.rating == 0, marks.fileRating > 0 else { return nil }
        return String(repeating: configStore.config.starCharacter, count: Int(marks.fileRating))
            + (marks.fromSidecar ? " XMP" : " in file")
    }

    /// A batch of the metadata sweep landed (#108): with `[rating] xmp`, the ratings it found in the files (or found
    /// changed) join their marks, unless a RAW's sidecar has one, which Lightroom reads instead. Nothing without the
    /// setting. A large batch (the first of a pass lists every rated file of the set, most of which the marks hold
    /// already after a rescan) is compared with a copy of the marks off the main thread first, so that the main thread
    /// takes only what changed. While the folder's tags are read none is taken: the listing read may lack photos the batch
    /// has, and the sweep that follows the read brings every rating again.
    private func takeCapturedRatings() {
        let ratings = pipeline.capturedRatings
        guard configStore.config.ratingXMP, configStore.config.ratingStorage == .finderTags, !ratings.isEmpty,
              picksKnown, !picks.isReading else { return }
        guard ratings.count > capturedRatingsOnMainThread else { return applyCapturedRatings(ratings) }
        let known = picks, generation = picksReadGeneration
        ratingsCompared += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let changed = ratings.filter { rating in
                let marks = known.marks(of: rating.url)
                return !marks.fromSidecar && marks.fileRating != rating.stars
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.ratingsCompared -= 1
                // A folder listed meanwhile may have other photos under these names (#125): its own set brings their ratings.
                guard !changed.isEmpty, self.configStore.config.ratingXMP, self.picksKnown,
                      generation == self.picksReadGeneration else { return }
                self.applyCapturedRatings(changed)
            }
        }
    }

    /// Batches of the sweep's ratings being compared off the main thread (`takeCapturedRatings`).
    private var ratingsCompared = 0

    /// Up to this many ratings of a batch are compared with the marks on the main thread (~0.5 µs each). Internal for tests.
    var capturedRatingsOnMainThread = 256

    /// `takeCapturedRatings`' main-thread part: as many lookups as `ratings`, and with a filter on one rebuild of the
    /// filtered set at most, when a photo joins or leaves it.
    private func applyCapturedRatings(_ ratings: [CapturedRating]) {
        let started = Trace.now()
        let current = pipeline.currentFile?.url
        var changed = 0
        var refilter = false
        // The photos of these ratings that the set has though a filter may leave them out: one pass over its names, for the
        // first of them that left once (0.1 ms for 5,000 photos, 2 ms for 100,000).
        lazy var browsed: NamedFiles = {
            let names = Set(ratings.map(\.url.lastPathComponent))
            return NamedFiles(allFiles.filter { names.contains($0.name) })
        }()
        for rating in ratings {
            var marks = picks.marks(of: rating.url)
            guard !marks.fromSidecar, marks.fileRating != rating.stars else { continue }
            // A file the browsing set no longer has (moved away since the sweep listed it) gets no marks.
            if pipeline.index(of: rating.url) == nil,
               filter == nil || (isForgotten(rating.url) && !browsed.contains(rating.url)) { continue }
            marks.fileRating = rating.stars
            guard let flips = setMarks(rating.url, marks, refiltering: false) else { continue }
            changed += 1
            if flips { refilter = true }
            if rating.url != current, marks.rating == 0 { neighbourInfoChanged(rating.url) }
        }
        guard changed > 0 else { return }
        if refilter { refreshFilteredSet() }
        // The cull counter may count them, and the photo on screen show one.
        updateHUD()
        Trace.log(String(format: "xmp: %d of %d file ratings from the metadata sweep taken in %.3f ms", changed,
                         ratings.count, Trace.ms(since: started)))
    }

    /// Whether the viewer took the photo at `url` out of the browsing set (it may have come back since): a lookup for the
    /// photos that left alone, and one for each batch.
    private func isForgotten(_ url: URL) -> Bool {
        picksForgotten.contains(url) || picksForgottenBatches.contains { $0.contains(url) }
    }

    /// The watcher of `folder` when it is one the viewer watches alone (the folder browsed, a folder of a set of
    /// several); a tree's stream needs none (`TreeWatcher.expectOwnWrite`).
    private func watcher(of folder: URL) -> FolderWatcher? {
        let path = folder.path
        if let watcher = folderWatcher, watcher.directory.path == path { return watcher }
        return folderWatchers.values.first { $0.directory.path == path }
    }

    /// An XMP sidecar write ended (#108): its folder's watcher takes its events for the app's own, so no rescan follows;
    /// the photo's companions name a sidecar it made, as a listing would, so that a move, a copy or the Trash take it
    /// along; and its rating is the file's own.
    private func sidecarWritten(_ write: FileActions.SidecarWrite) {
        watcher(of: write.folder)?.ownChange(from: write.before, left: write.after)
        guard write.wrote else { return }
        let name = write.file.lastPathComponent
        if let sidecar = write.created {
            // A listing in flight may predate it: it is stale (`listingEpoch`), and lists again.
            listingEpoch &+= 1
            if listingPending || treeListing != nil { changedWhileListing.append(ChangedFolders { [write.folder] }) }
            if let i = pipeline.index(of: write.file, name: name), !pipeline.files[i].companions.contains(sidecar) {
                let file = pipeline.files[i]
                pipeline.updateCompanions(of: file.with(companions: file.companions + [sidecar]))
            }
            // With a filter on, every photo of the set too (the filter's end returns to it): a walk of the names, once
            // per sidecar made.
            if filter != nil, let j = allFiles.firstIndex(where: { $0.name == name && $0.url == write.file }),
               !allFiles[j].companions.contains(sidecar) {
                allFiles[j] = allFiles[j].with(companions: allFiles[j].companions + [sidecar])
            }
        }
        // An undo can reach a photo of the folder browsed before, whose marks are not this set's; nor are those of a photo that
        // left before this was heard of.
        guard configStore.config.ratingXMP, picksKnown,
              let file = found(ImageFile(url: write.file, name: name, byteSize: 0, modified: 0, fileID: 0)),
              isBrowsed(file) else { return }
        var marks = picks.marks(of: file)
        if let rating = write.rating {
            marks = marks.sidecarRating(rating)
        } else {
            marks.fileRating = 0
            marks.fromSidecar = false
        }
        guard setMarks(file.url, marks, refiltering: true) != nil else { return }
        if file == pipeline.currentFile { updateHUD() } else { neighbourInfoChanged(file) }
    }

    /// The metadata sweep waits for the folder's tag read (`readPicks`), and while files are renamed (`renamesFiles`).
    private func holdSweep() { pipeline.holdsMetadataSweep = picks.isReading || renamesFiles }

    /// The metadata sweep over the browsing set without a tag read before it (`[rating] storage = "none"`, an empty set),
    /// in the next main-queue turn: at launch after the first frame.
    private func sweepMetadataSoon() {
        sweepIsDue = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sweepIsDue = false
            self.pipeline.sweepMetadata(of: self.browsingSet)
        }
    }

    /// The metadata sweep starts over the set in the next turn: until then the pipeline speaks of the set before.
    private var sweepIsDue = false

    /// `marked`: how many of the photos of `picksToRead` it read. All of them, or none.
    private func finishReadingPicks(_ read: PicksRead, marked: Int, ms: Double) {
        let before = picks.urls
        let wasKnown = picksKnown
        // The marks the read replaces (a folder's rejects, say) are freed off the main thread.
        Retired.release(picks)
        picks.finishRead(read)
        picksRevision &+= 1
        marksRevision &+= 1
        Retired.release(picksListing)
        picksListing = read.listing
        let isMarked = marked > 0 && marked == picksToRead.count
        let summary = isMarked ? marksToast.flatMap { hud.isShowingToast($0.shown) ? $0 : nil } : nil
        if isMarked {
            Retired.release(picksToRead)
            (picksToRead, marksDue, marksToast) = ([], false, nil)
            // Every line drawn ahead, those of the photos passed too, shows the marks before, and no count may say so.
            neighbourInfo.removeAll(keepingCapacity: true)
        }
        if !read.given.isEmpty {
            for url in read.given { tags[url] = nil }
            neighbourInfo.removeAll(keepingCapacity: true)
        }
        let beganBefore = filterAwaitsMarks
        filterAwaitsMarks = beganBefore && marksDue
        // The lines of the photo on screen and of its neighbours show their tags too.
        defer {
            if picksReadToFollow == picksReadGeneration { readPicks() }
            if isMarked || !read.given.isEmpty {
                if let file = pipeline.currentFile { loadTags(for: file) }
                if !pipeline.isSkimming { prepareNeighbourInfo() }
            }
        }
        // The tags are read: the metadata sweep goes on over the same listing (the array `picksListing` keeps, so the
        // sweep adds no reference to the pipeline's set).
        holdSweep()
        pipeline.sweepMetadata(of: read.listing)
        Trace.log(String(format: "picks: %d of %d files, %d rejects, %d rated (%d read in %.1f ms)", picks.count,
                         read.listing.count, picks.rejectCount, picks.ratedCount(atLeast: 1), read.read, ms))
        if let filter, !filterAwaitsMarks {
            let place = spansFolders ? "these folders" : "this folder"
            /// No photo has the marks the filter goes by. The summary of what took them, the last thing said, goes on with that.
            func endFilter(_ alone: String) {
                let left = nothingLeft
                clearFilter(toast: nil)
                if beganBefore { pipeline.selectWhatLeft() }
                hud.showToast(summary.map { "\($0.text) · \(left)" } ?? alone, seconds: summary?.seconds ?? 1.2)
            }
            if filter == .picks, picks.isEmpty { return endFilter("No picks in \(place)") }
            // The picks-only view follows the picks; another filter any file's marks, which the read may have changed.
            if filter == .picks {
                if picks.urls != before || !wasKnown || beganBefore { refreshFilteredSet() }
            } else if !refreshFilteredSet(unlessEmpty: true) {
                return endFilter("No photos in \(place) match \(filterName)")
            }
            // Before the marks were known it left out photos that it keeps: those that were selected are again.
            if beganBefore { sayDeselected(pipeline.selectWhatLeft(), "the filter leaves them out") }
        }
        // The cull counter's counts may have changed without the picks.
        updateHUD()
    }

    /// What the tags of `file` say now (a mark written, a tag read): the picks, the cull counter and the filter follow.
    /// With a filter on, another photo joins or leaves the filtered set at once; the photo on screen stays until the user
    /// moves on. Returns whether anything changed.
    @discardableResult
    private func setMarks(_ file: ImageFile, _ marks: CullMarks) -> Bool {
        // The tags say nothing of the rating the file carries (#108), unless a sidecar was just written.
        let marks = configStore.config.ratingXMP ? marks.keepingFileRating(of: picks.marks(of: file)) : marks
        return setMarks(file.url, marks, refiltering: true) != nil
    }

    /// `setMarks(_:_:)` of the file at `url`, with these very marks. Nil when nothing changed, else whether the photo
    /// joins or leaves the filtered set (not the photo on screen), which `refiltering` rebuilds at once.
    @discardableResult
    private func setMarks(_ url: URL, _ marks: CullMarks, refiltering: Bool) -> Bool? {
        let before = picks.set(url, marks: marks)
        guard before != marks else { return nil }
        if before.pick != marks.pick { picksRevision &+= 1 }
        marksRevision &+= 1
        guard let filter, filter.matches(before) != filter.matches(marks), url != pipeline.currentFile?.url else {
            return false
        }
        if refiltering { refreshFilteredSet() }
        return true
    }

    /// `view.picks_only` (`picks`) and `view.filter:<criterion>`: turn a criterion of the filter on or off, filter by the
    /// photo on screen (`same`: its colours, else its flag; again: every photo), or clear the filter (`none`).
    private func changeFilter(_ criterion: String) {
        let next: BrowseFilter?
        switch criterion {
        case "none":
            next = nil
        case "same":
            guard let file = pipeline.currentFile else { return }
            if marksDue, picksToRead.contains(file.name) {
                return refuse("Still reading the \(spansFolders ? "folders'" : "folder's") tags: try again in a moment")
            }
            let same = BrowseFilter.same(as: picks.marks(of: file))
            next = same == filter ? nil : same
        default:
            guard let toggled = (filter ?? BrowseFilter()).toggling(criterion) else { return }
            next = toggled.isEmpty ? nil : toggled
        }
        let selected = pipeline.selection.count
        if let next { setFilter(next) } else { clearFilter(toast: "All photos: \(allFiles.count)") }
        // The photos it leaves out are not selected any more, nor once it is off again (`select.again` has them all). Which they
        // are is not known before the tags are.
        if !filterAwaitsMarks { sayDeselected(selected - pipeline.selection.count, "the filter leaves them out") }
    }

    /// Browse only the photos `next` keeps (from every photo, or from another filter). The photo on screen stays either
    /// way: one the filter does not keep stays until the user moves on (→ goes to the next photo it keeps after it).
    private func setFilter(_ next: BrowseFilter) {
        guard next != filter else { return }
        let picksOnly = next == .picks
        guard config.ratingStorage == .finderTags else {
            refuse("\(picksOnly ? "Picks" : "Filters") are off ([rating] storage = \"none\")")
            return
        }
        guard let current = pipeline.currentFile else { return }
        guard !listingPending, treeListing == nil else {
            refuse(spansFolders || treeListing != nil ? "Still listing the folders" : "Still listing the folder")
            return
        }
        if picksOnly, picks.isEmpty, marksKnown {
            refuse("No picks yet: P picks the photo on screen")
            return
        }
        let started = Trace.now()
        let all: [ImageFile]
        let set: PickSet.Subset
        if filter == nil {
            all = pipeline.files
            // Found through the pipeline's lookup by name: the cost is the marked files', not a hash of every file.
            set = picks.subset(of: all, by: next, keeping: current) { self.pipeline.index(of: $0, name: $1) }
        } else {
            // From another filter: a walk of every photo, which hashes their names.
            mergeViewIntoAllFiles()
            all = allFiles
            set = picks.subset(of: all, by: next, keeping: current)
        }
        let count = picks.matches(current, next) ? set.files.count : set.files.count - 1
        if !picksOnly, marksKnown, count == 0 {
            refuse("No photos match \(next.name)")
            return
        }
        filter = next
        filterAwaitsMarks = !marksKnown
        filterName = next.name
        allFiles = all
        pipeline.setFiles(set.files, index: set.kept ?? 0)
        prepareNewNeighbours()
        presentCurrent()
        updateHUD()
        if picksOnly {
            hud.showToast(marksKnown ? "Picks only: \(picks.count)" : "Picks only (reading the tags…)")
        } else {
            hud.showToast(marksKnown ? "Filter: \(filterName) · \(count)" : "Filter: \(filterName) (reading the tags…)")
        }
        Trace.log(String(format: "filter %@: %d of %d files, %.2f ms", filterName, set.files.count, all.count,
                         Trace.ms(since: started)))
    }

    /// Back to every photo, on the photo at `showing` in `allFiles` (default: the photo on screen).
    private func clearFilter(showing: Int? = nil, toast: String?) {
        guard filter != nil else { return }
        if slideshow?.shuffled != nil { stopSlideshow(toast: nil) }  // `[rating] storage` turned off during the show
        let started = Trace.now()
        let current = pipeline.currentFile
        // One walk of the folder puts the filtered set's newer stamps back and says where the photo on screen is in it.
        let positions = mergeViewIntoAllFiles()
        let all = allFiles
        filter = nil
        filterName = ""
        allFiles = []
        let target: Int
        if let showing {
            target = showing
            beginNavigation()
        } else if positions.count == pipeline.files.count, positions.indices.contains(pipeline.index) {
            target = positions[pipeline.index]
        } else {
            target = current.flatMap { all.firstIndex(of: $0) } ?? 0  // not expected: the set is a part of the folder
        }
        pipeline.setFiles(all, index: target)
        if pipeline.currentFile == current { prepareNewNeighbours() }
        presentCurrent()
        updateHUD()
        if let toast { hud.showToast(toast) }
        Trace.log(String(format: "all photos: %d files, %.2f ms", all.count, Trace.ms(since: started)))
    }

    /// Rebuild the filtered set after the marks of photos not on screen changed (an undo, a redo, a read), keeping the
    /// photo on screen. Returns whether the filter keeps any photo; when it keeps none, `unlessEmpty` leaves the set as it is, for
    /// the caller to end the filter: the whole folder then follows it in one change.
    @discardableResult
    private func refreshFilteredSet(unlessEmpty: Bool = false) -> Bool {
        guard let filter, let current = pipeline.currentFile else { return false }
        if slideshow?.shuffled != nil { stopSlideshow() }  // the filtered set is made in the folder's order
        mergeViewIntoAllFiles()
        let set = picks.subset(of: allFiles, by: filter, keeping: current)
        let isEmpty = set.files.count < 2 && !set.files.contains(where: matches)
        guard set.files != pipeline.files, !(isEmpty && unlessEmpty) else { return !isEmpty }
        let selected = pipeline.selection.count
        pipeline.setFiles(set.files, index: set.kept ?? 0)
        sayDeselected(selected - pipeline.selection.count, "the filter leaves them out")
        reorderPanes()  // another pane's photo may have left, and nothing else presents
        prepareNewNeighbours()
        updateHUD()
        return !isEmpty
    }

    /// The browsing set changed around the photo on screen: the pipeline decodes its new neighbours, and those the set kept
    /// decoded (#149) are prepared in the next turn, after this one's frame: 0.28 ms on an efficiency core, long before the
    /// next key press.
    private func prepareNewNeighbours() {
        DispatchQueue.main.async { [weak self] in self?.prepareNeighbours() }
    }

    /// The filtered set's newer stamps back in `allFiles` (`PickSet.merge`); returns where each of its entries is in it.
    @discardableResult
    private func mergeViewIntoAllFiles() -> [Int] { PickSet.merge(pipeline.files, into: &allFiles) }

    /// The user moved on from `file`, at `i` in the filtered set, which the filter no longer keeps (no longer a pick,
    /// in the picks-only view): it leaves the filtered set in place (`ImagePipeline.removeFile`), never through a new
    /// set of thousands of files on the key press. An open image list moves that one row.
    private func dropFromFilteredSet(_ file: ImageFile, at i: Int) {
        guard pipeline.files.indices.contains(i), pipeline.files[i] == file else { return }
        let before = pipeline.filesRevision
        pipeline.removeFile(at: i)
        if imageListOpen { imageList?.setChanged(.removed(i), from: before, to: pipeline.filesRevision) }
    }

    /// `pipeline.setFiles` for a set that differs from the browsing set by `change` alone (one file gone or come in, or
    /// none): an open image list moves that one row instead of making every row in view again. The set changed around
    /// the user: another photo it puts on screen keeps the direction of travel.
    private func setFiles(_ files: [ImageFile], index: Int, change: ImageListPanel.SetChange) {
        let before = pipeline.filesRevision
        pipeline.setFiles(files, index: index, keepingDirection: true)
        if imageListOpen { imageList?.setChanged(change, from: before, to: pipeline.filesRevision) }
    }

    /// Forget the picks: another folder opens, or `[rating] storage` became "none". The filter ends; with
    /// `replacingFiles` the caller replaces the browsing set next, so the filtered set's files are not put back first.
    private func forgetPicks(replacingFiles: Bool = false) {
        if filter != nil, !replacingFiles { clearFilter(toast: nil) }
        // Often the last references to the previous folder's lists: freed off the main thread, since an open's first
        // decode is submitted next.
        Retired.release(allFiles, picksListing, picks, picksForgotten, picksForgottenBatches, picksToRead)
        filter = nil
        filterName = ""
        allFiles = []
        picks = PickSet()
        picksRevision &+= 1
        marksRevision &+= 1
        picksListing = []
        picksForgotten = []
        picksForgottenBatches = []
        (picksToRead, marksDue, marksToast, filterAwaitsMarks) = ([], false, nil, false)
        picksReadGeneration &+= 1
        holdSweep()  // no tag read is in flight any more
        if replacingFiles {
            renamesFiles = false  // nor does a rename of the files browsed before concern the set that replaces them
            // A tag read of the previous folder's photo that lands late is not about this set.
            tagReadSerials.removeAll()
        } else {
            updateHUD()
        }
    }

    /// `file.copy_picks`: every pick of the browsing set, in its order, to the target's folder.
    private func copyPicks(_ target: String) {
        guard config.ratingStorage == .finderTags else {
            refuse("Picks are off ([rating] storage = \"none\")")
            return
        }
        copy(.picks, count: picks.count, to: target)
    }

    /// `file.copy_filtered`: every photo of the browsing set the filter keeps, in its order, to the target's folder.
    private func copyFiltered(_ target: String) {
        guard let filter, let file = pipeline.currentFile else {
            refuse("No filter on: View › Filter chooses one")
            return
        }
        copy(.filtered(filter), count: matches(file) ? pipeline.files.count : pipeline.files.count - 1, to: target)
    }

    /// `file.trash_rejects` (`target` nil) and `file.move_rejects:<target>`: every photo of the browsing set flagged Reject
    /// to the Trash, once the confirmation that says how many is answered, or to a folder (a relative one next to each
    /// photo). They leave the browsing set at once, in one change of it; their files go in the background, one after
    /// another (`FileActions.removeRejects`), each only while it is still flagged Reject; the folder's rescans wait for the
    /// batch's end, which lists it again; and one undo puts them all back. The rejects are those the viewer knows (the
    /// folder's tag read and every mark since): never more than the confirmation named.
    private func removeRejects(to target: String?) {
        guard config.ratingStorage == .finderTags else {
            refuse("Rejects are off ([rating] storage = \"none\")")
            return
        }
        guard let file = pipeline.currentFile else { return }
        guard !listingPending, marksKnown else {
            refuse("Still reading the \(spansFolders ? "folders'" : "folder's") tags: try again in a moment")
            return
        }
        guard listsPresentNames() else { return }
        if let busy = fileActions.busyBatch {
            refuse(busy)
            return
        }
        let rejects = browsingRejects()
        guard !rejects.isEmpty else {
            refuse("No rejects: X rejects the photo on screen")
            return
        }
        if let still = stillHeld(rejects) { return refuse(still) }  // before it asks
        let destination: FileActions.BatchDestination
        if let target {
            let context = FileActionContext(file: file, index: pipeline.index, count: pipeline.files.count, window: frontWindow)
            let (chosen, refusal) = fileActions.batchDestination(target, count: rejects.count, context: context)
            guard let chosen else {
                return refuse(refusal)
            }
            destination = chosen
        } else {
            let noun = rejects.count == 1 ? "reject" : "rejects"
            let place = spansFolders ? "these folders" : "this folder"
            guard confirm("Move \(rejects.count) \(noun) to the Trash?",
                          "Every photo of \(place) flagged Reject goes to the Trash. Undo (⌘Z) puts them all back.",
                          "Move to Trash") else { return refuse(nil) }
            destination = .trash
        }
        handle(fileActions.removeAll(rejects, to: destination))
    }

    /// `file.print` and `batch.*:file.print` (#133): `files` in the print panel, a sheet on the window in front, laid out as
    /// the last ones printed (one photo, and several, each have their own). The photo on screen prints as it is turned there, and
    /// alone it turns the paper when it is a landscape photo. Two photos of one name, from two folders, are captioned with their
    /// folders.
    private func printPhotos(_ files: [ImageFile]) {
        guard let window = frontWindow, window.isVisible, let first = files.first else { return }
        // Right after a step the photo before is still on screen, turned its own way.
        let shown = pipeline.currentFile.flatMap { isShowing($0) ? $0 : nil }
        func turn(_ file: ImageFile) -> CGImagePropertyOrientation { file == shown ? renderer.userOrientation : .up }
        var isLandscape = false
        if files.count == 1, let info = pipeline.info(for: first) {
            isLandscape = turn(first).rawValue < 5 ? info.orientedWidth > info.orientedHeight : info.orientedHeight > info.orientedWidth
        }
        let several = files.count > 1
        let title = several ? BrowseSet.folderName(of: first.url) : (first.name as NSString).deletingPathExtension
        // By the names they have now; the marks are kept by those they are listed by.
        let renames = FileActions.renamesInFlight, now = renames.isEmpty ? files : files.map { $0.following(renames) }
        let names = SheetName.names(of: now.map(\.name), path: several && spansFolders ? { now[$0].url.path } : nil)
        let photos = files.indices.map {
            SheetPhoto(url: now[$0].url, name: names[$0], marks: picks.marks(of: files[$0]), turn: turn(files[$0]))
        }
        fileActions.print(photos, layout: uiState.printLayout(several), isLandscape: isLandscape, title: title,
                          pipeline: pipeline, window: window) { [uiState] in uiState.setPrintLayout(several, $0) }
    }

    /// So many photos selected open in another app without a question, and are shown in so many windows of Finder.
    private static let opensUnasked = 20, revealsUnasked = 5

    /// `batch.picks:<action>` / `batch.filtered:<action>` (#124): `action` (`Action.isBatchable`) on every photo of the
    /// browsing set flagged Pick, that the filter keeps or that is selected in the thumbnail grid (`batch.selected:`, #115; a
    /// key of the grid means that too, `onSelection`), in its order, in the background with progress toasts and a
    /// summary; Esc stops it before its next photo. A copy is the picks' copy (`file.copy_picks`); a trash (after a
    /// confirmation that says how many) or a move takes the photos out of the browsing set at once and is one undo, as
    /// the rejects' are; an open with hands every photo to the app at once (of many selected, after a question); an `exec:` runs
    /// once per photo, each waited for, `{index}` and `{count}` counting among them; an export (#127) makes a new file of each,
    /// not turned as on screen, and is one undo; a rating, a label or a flag (#115) asks nothing, is one undo, and shows on all of
    /// them at once when it ends. Those selected can also be shared, shown in Finder, copied and opened in an app chosen in a menu
    /// (`Action.handsOut`), which changes no file: a batch may run meanwhile, unless it renames. The folder's rescans wait for a
    /// trash, a move or an `exec:` to end, which lists the folder once. The picks and the filter's photos are those the viewer knows
    /// (the folder's tag read and every mark since); of those selected, one whose file is another by its turn, but for what an
    /// `exec:` made of it, is left alone (`FileActions.Noun.check`).
    private func runBatch(_ scope: Action.BatchScope, _ action: Action) {
        guard config.ratingStorage == .finderTags || scope == .selected && !action.marks else {
            refuse("\(scope == .selected ? "Ratings" : "Picks and filters") are off ([rating] storage = \"none\")")
            return
        }
        guard let file = pipeline.currentFile else { return }
        /// What the filter of `scope` keeps; nil: the selection.
        let kept: BrowseFilter?
        let photos: FileActions.Noun
        switch scope {
        case .picks:
            kept = .picks
            photos = .picks
        case .filtered:
            guard let filter else {
                refuse("No filter on: View › Filter chooses one")
                return
            }
            kept = filter
            photos = filter == .picks ? .picks : .photos
        case .selected:
            guard !pipeline.selection.isEmpty else {
                refuse(gridOpen ? "Nothing is selected in the thumbnail grid" : whereToSelect)
                return
            }
            kept = nil
            photos = .selected
        }
        if let still = whyNotNow(action, kept) { return refuse(still) }
        let files = kept.map(browsing) ?? selectedPhotos()
        guard !files.isEmpty else {
            refuse(scope == .picks ? "No picks: P picks the photo on screen" : "No photo matches \(filterName)")
            return
        }
        let context = FileActionContext(file: file, index: pipeline.index, count: pipeline.files.count, window: frontWindow)
        let which = kept == .picks ? "flagged Pick" : kept == nil ? "selected in the grid" : "that \(filterName) keeps"
        if let still = whyNotNow(action, files) { return refuse(still) }  // before it asks
        /// A key of the grid, perhaps after ⌘A: nothing takes back thousands of files handed to an app.
        func opens(in app: String) -> Bool {
            kept != nil || files.count <= Self.opensUnasked
                || confirm("Open \(photos.counted(files.count)) in \(app)?", "Every photo \(which) opens at once.", "Open")
        }
        switch action {
        case .copy(let target):
            copy(kept.map { .filtered($0) } ?? .selected(files), count: files.count, to: target)
        case .move(let target):
            let (chosen, refusal) = fileActions.batchDestination(target, count: files.count, of: photos, context: context)
            guard let chosen else {
                return refuse(refusal)
            }
            handle(fileActions.removeAll(files, to: chosen, photos: photos))
        case .trash:
            let place = spansFolders ? "these folders" : "this folder"
            guard confirm("Move \(photos.counted(files.count)) to the Trash?",
                          "Every photo of \(place) \(which) goes to the Trash. Undo (⌘Z) puts them all back.",
                          "Move to Trash") else { return refuse(nil) }
            handle(fileActions.removeAll(files, to: .trash, photos: photos))
        case .openWith(let app):
            if let name = fileActions.appName(app), !opens(in: name) { return refuse(nil) }
            handle(fileActions.openWith(app, files, photos: photos))
        case .share:
            let point = menuPoint
            fileActions.handOut(files) { [weak self] _, urls in
                self?.presentSharePicker(urls, at: point)
                return FileActionResult(toast: urls.count == files.count ? nil : "Sharing \(photos.counted(urls.count, of: files.count))")
            }
        case .reveal, .copyImage, .copyPath, .copyName, .openWithChooser:
            if action == .reveal {
                let folders = FileActions.folders(of: files).count
                guard folders <= Self.revealsUnasked
                    || confirm("Show \(photos.counted(files.count)) in \(folders) Finder windows?",
                               "Finder opens a window for each folder they are in.", "Show in Finder") else { return refuse(nil) }
            }
            fileActions.handOut(action, files, in: frontWindow, opens: opens)
        case .exec(let template):
            handle(fileActions.execAll(template, on: files, photos: photos))
        case .print:
            printPhotos(files)
        case .rate, .label, .flag:
            handle(fileActions.markAll(action, files, photos: photos))
        case .export(nil):
            let open = openGeneration
            askExport(files, photos.counted(files.count).capitalized, id: Action.batch(scope, action).id) { [weak self] recipe in
                guard let self else { return }
                // From the start, as a rename; the filter may have been changed behind the sheet too.
                guard open == self.openGeneration else { return self.refuse("Nothing exported: a folder was opened first") }
                guard kept != nil || self.isSelected(files.map(\.url)) else {
                    return self.refuse("Nothing exported: other photos are selected now")
                }
                guard scope != .filtered || self.filter == kept else { return self.refuse("Nothing exported: the filter was changed first") }
                self.runBatch(scope, .export(recipe))
            }
        case .export(let recipe?):
            // A turn on screen is of one photo there, not of the photos of a set.
            handle(fileActions.exportAll(files, fromRAW: pipeline.rawChoices, as: recipe, captures: pipeline.captureIndex, of: photos,
                                         givingWay: pipeline.givingWay(), context: context))
        case .rename(let template?):
            handle(fileActions.renameAll(files, as: template, captures: pipeline.captureIndex, photos: photos))
        case .rename(nil):
            let noun = photos.counted(files.count).capitalized
            // A photo opened as a file stands for itself alone (#91): no listing pairs it.
            var ownFiles = false
            if case .set(let set) = browseSource { ownFiles = set.hasFileItems }
            let question = FileActions.RenameQuestion(
                title: "Rename \(noun)", informative: "One template names them all, in the order browsed; each keeps its "
                    + "extension, and its RAW and sidecars take the new name along"
                    + (ownFiles ? " (the RAW beside a JPEG opened on its own keeps its name)" : "") + ". Placeholders: "
                    + RenameTemplate.placeholderList + ". Nothing is renamed over another file. Undo (⌘Z) puts back every name.",
                text: fileActions.lastRenameTemplate)
            let open = openGeneration
            askRename(question) { [weak self] text in
                guard let self else { return }
                // From the start: a sheet stays up while the folder changes. The photos of an open since are not those it named.
                guard open == self.openGeneration else { return self.refuse("Nothing renamed: a folder was opened first") }
                guard kept != nil || self.isSelected(files.map(\.url)) else {
                    return self.refuse("Nothing renamed: other photos are selected now")
                }
                self.runBatch(scope, .rename(text))
            }
        default:
            refuse("\(KeyLabels.title(action)): not available on many photos")
        }
    }

    /// Why `action` cannot be done now to many photos: those that `kept` keeps, or that are selected (nil).
    private func whyNotNow(_ action: Action, _ kept: BrowseFilter?) -> String? {
        guard !listingPending, kept == nil || marksKnown else {
            return kept == nil ? stillReading : "Still reading the \(spansFolders ? "folders'" : "folder's") tags: try again in a moment"
        }
        return oldNames ?? (action.handsOut ? fileActions.busyRename : fileActions.busyBatch)
    }

    /// Why `action` cannot be done now to one of `files`, so that it is done to none of them.
    private func whyNotNow(_ action: Action, _ files: @autoclosure () -> [ImageFile]) -> String? {
        switch action {
        case .move, .trash, .rename: return stillHeld(files())
        // As a mark on one of them is (`waitsForCompanions`).
        case .rate, .label, .flag, .export, .copy:
            return fileActions.stillParts(files()) ?? (awaitsListing(files()) ? stillReading : nil)
        default: return nil
        }
    }

    /// `file.rename` (#125): rename the photo on screen in a sheet prefilled with its name without the extension, which it
    /// keeps (`template` nil), or to what `template` makes of it without asking. It runs in the background with its RAW and
    /// sidecars (#107); the photo stays on screen under its new name, with what is decoded of it, and ⌘Z puts it back.
    private func rename(as template: String?) {
        guard let file = pipeline.currentFile, canRename() else { return }
        guard let template else {
            let stem = (file.name as NSString).deletingPathExtension
            let ext = (file.name as NSString).pathExtension
            let with = file.companions.isEmpty ? "" : " Its \(FileActions.names(file.companions)) "
                + "\(file.companions.count == 1 ? "takes" : "take") the new name along."
            let question = FileActions.RenameQuestion(
                title: "Rename “\(file.name)”",
                informative: (ext.isEmpty ? "" : "It keeps its extension (.\(ext)).") + with
                    + " Placeholders: \(RenameTemplate.placeholderList)"
                    + (stem.contains { $0 == "{" || $0 == "}" } ? "; {{ and }} are the braces of its name." : "."),
                text: RenameTemplate.escaped(stem))
            askRename(question) { [weak self] text in
                guard let self else { return }
                // Return on the name as it is renames nothing: a no.
                guard text != question.text else { return self.refuse(nil) }
                guard self.canRename() else { return }
                // The photo it was asked for, as it is listed now (its RAW may have come; another app may have renamed it).
                guard let shown = self.pipeline.currentFile, Self.isSame(shown, file) else {
                    self.refuse("Nothing renamed: another photo is on screen now")
                    return
                }
                self.rename(shown, as: text)
            }
            return
        }
        rename(file, as: template)
    }

    /// `shown` is the photo `asked`, which another app may have renamed since.
    private static func isSame(_ shown: ImageFile, _ asked: ImageFile) -> Bool {
        shown == asked || (asked.fileID != 0 && shown.fileID == asked.fileID && shown.byteSize == asked.byteSize)
    }

    /// Before the photo on screen is listed with them, its RAW and sidecars are not known, and would stay behind.
    private func canRename() -> Bool {
        guard listsPresentNames() else { return false }
        guard !awaitsCompanions else {
            refuse(stillReading)
            return false
        }
        return true
    }

    /// Asks for a name or a template in the sheet, then runs `rename` with it. A command (#134) is answered once that has
    /// ended: a sheet cancelled is a no.
    private func askRename(_ question: FileActions.RenameQuestion, _ rename: @escaping (String) -> Void) {
        let asked = Pending(.rename(nil), for: fileActions.followed)
        fileActions.askRename(question, frontWindow) { [weak self] text in
            self?.land(asked) {
                if let text { rename(text) } else { self?.refuse(nil) }
            }
        }
    }

    private func rename(_ file: ImageFile, as text: String) {
        let capture = pipeline.captureIndex.metadata(of: file) ?? pipeline.info(for: file)?.capture
        handle(fileActions.rename(file, as: text, capture: capture))
    }

    /// Asks in the sheet, which starts from its last answers, what to make of `files` (`which`: `37 Picks`, or a photo's name),
    /// then runs `export` with it. `id`: the action that asked.
    private func askExport(_ files: [ImageFile], _ which: String, id: String, _ export: @escaping (String) -> Void) {
        guard let window = frontWindow, window.isVisible else { return }
        let isOne = files.count == 1
        let question = ExportQuestion(
            title: "Export \(which)",
            informative: "\(isOne ? "A copy" : "Copies") in a new format. Smaller photos keep their size, HDR photos are exported in SDR, "
                + "and nothing is ever replaced. Undo (⌘Z) puts the \(isOne ? "copy" : "copies") in the Trash.",
            id: id, start: uiState.exportRecipe(), first: files[0], count: files.count,
            capture: pipeline.captureIndex.metadata(of: files[0]) ?? pipeline.info(for: files[0])?.capture)
        fileActions.askExport(question, window) { [weak self] recipe in
            guard let self, let recipe else { return }
            self.uiState.setExportedRecipe(recipe.text)
            export(recipe.text)
        }
    }

    /// `file.export` (#127): a new file from the photo on screen (in compare mode, the selected pane's) as it is turned there, and
    /// from its RAW data when it shows these: as `recipe` says, or the sheet (nil).
    private func export(_ recipe: String?) {
        guard let file = pipeline.currentFile else { return }
        guard let recipe else {
            return askExport([file], "“\(file.name)”", id: Action.export(nil).id) { [weak self] recipe in
                guard let self else { return }
                // The photo it was asked for, as `rename` has it.
                guard let shown = self.pipeline.currentFile, Self.isSame(shown, file) else {
                    return self.refuse("Nothing exported: another photo is on screen now")
                }
                self.export(recipe)
            }
        }
        // Right after a step the photo before is still on screen, turned its own way.
        let turn = isShowing(file) ? renderer.userOrientation : .up
        let photo = ExportPhoto(file: file, fromRAW: pipeline.decodesRAW(file), turn: turn)
        let capture = pipeline.captureIndex.metadata(of: file) ?? pipeline.info(for: file)?.capture
        runFileAction(.export(recipe)) {
            fileActions.export(photo, as: recipe, capture: capture, context: FileActionContext(
                file: file, index: pipeline.index, count: pipeline.files.count, window: frontWindow))
        }
    }

    /// `file.save_rotation` (#126): the rotation and flips of the photo on screen (in compare mode, of the selected pane's) go
    /// into its JPEG in the background, without decoding it.
    private func saveRotation() {
        guard let file = pipeline.currentFile else { return }
        guard !awaitsCompanions else { return refuse(stillReading) }  // whether it has a RAW, which keeps its own
        guard isShowing(file), let image = renderer.image, let shownVersion else { return refuse(whyNotShown(file)) }
        guard file.pairedRAW == nil || (image.rawSource == nil && !pipeline.decodesRAW(file)) else {
            // Its own orientation may be another than the JPEG's, which would get one that nobody has seen.
            return refuse("The RAW keeps its orientation: J shows the JPEG")
        }
        let turn = renderer.userOrientation
        guard turn != .up else { return refuse("No rotation to save") }
        handle(fileActions.saveRotation(file, by: turn, shown: shownVersion))
    }

    /// The file of a photo took the rotation it was shown with (#126), or an undo gave it back: it is the same picture, so what
    /// is decoded of it stays, and the view turns it by that much less, or more. Nothing on screen moves, however the user turned
    /// it meanwhile (but for the RAW of a pair and a photo that was left, `Renderer.imageTook`). Its marks and its capture time are the ones it had, so that
    /// neither is read again and a filter and a capture-time order stay as they are. Not when its new version is known already
    /// (a listing, a decode): that one shows as any does.
    private func take(_ turned: FileOperations.Turned) {
        let before = pipeline.filesRevision
        // The set and the listing its marks were read for are one array, as a rule: let go of here, else writing one entry
        // copies it all.
        let isOne = Self.isOne(picksListing, browsingSet)
        if isOne { picksListing = [] }
        let isTaken = pipeline.take(turned)
        if filter != nil { Self.take(turned, in: &allFiles) }
        if isOne { picksListing = browsingSet } else { Self.take(turned, in: &picksListing) }
        guard isTaken, let i = pipeline.index(of: turned.url) else { return }
        let file = pipeline.files[i]
        if imageListOpen { imageList?.setChanged(.changed(i), from: before, to: pipeline.filesRevision) }
        var turns = compare?.take(turned, as: file) ?? false
        if shownFile == file, shownVersion == turned.was {
            if compare == nil { turns = mainRenderer.imageTook(turned.by) }
            shownFile = file
            shownVersion = turned.now
            faceCursor = nil  // the faces are looked for anew
        }
        if turns { afterGeometryChange() }  // the picture turned on screen
        updateHUD()
        prepareNeighbours()
        makeBursts()  // of the set as it is now: the same
        // A read of the marks under way has the version before, and a sweep may have met the file while it was written.
        if picks.isReading || !pipeline.isMetadataComplete || pipeline.captureIndex.metadata(of: file) == nil { readPicks() }
    }

    private static func isOne(_ a: [ImageFile], _ b: [ImageFile]) -> Bool {
        a.count == b.count && a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { a.baseAddress == $0.baseAddress } }
    }

    /// The photo in `files`, a set or a listing of it, is the version it is now. One walk, comparing names before URLs.
    private static func take(_ turned: FileOperations.Turned, in files: inout [ImageFile]) {
        let name = turned.url.lastPathComponent
        if let i = files.firstIndex(where: { $0.name == name && $0.url == turned.url }), FileStamp(files[i]) == turned.was {
            files[i] = files[i].restamped(turned.now)
        }
    }

    /// Files the app renamed (#125): the set lists them by their old names until the listing asked for now, and so does all
    /// that is known of them, which follows them then (`takeRenames`). Only what that listing sorts by, and what the metadata
    /// sweep reads next, goes by the new names from now on: their capture times (a capture-time order keeps their places).
    private func followRenames(_ renames: Renames) {
        guard !renames.isEmpty else { return }
        // A listing under way may have begun before the last of them.
        listingEpoch &+= 1
        landedRenames.append(renames)
        pipeline.followRenames(renames.old)
        if sortsByCapture, let captures = FolderScanner.captures { FolderScanner.captures = captures.following(renames.old) }
    }

    /// The listing that has the new names of the files the app renamed (#125) is here: their marks follow them (the
    /// picks-only view and the filters keep them), and so do their tags read for the HUD. The names come made: two lookups
    /// by name per file. Returns the renames, the URL listed to the one the file has, for what the pipeline decoded.
    private func takeRenames() -> [URL: URL] {
        // A photo opened by the name a batch had given it: the set lists it by that one from now on.
        if let file = unlistedFile, FileActions.isNewName(file.url) { unlistedFile = nil }
        let taken = fileActions.renamesTaken()
        // The photo the first command is about (#134), or those selected, by the names they have now.
        if let photo = commands.first?.photo, let now = taken[photo] { commands[0].photo = now }
        if commands.first?.selected.isEmpty == false, !taken.isEmpty {
            commands[0].selected = commands[0].selected.map { taken[$0] ?? $0 }
        }
        guard !landedRenames.isEmpty else { return [:] }
        let landed = landedRenames
        landedRenames = []
        defer { Retired.release(landed) }
        unlistedFile = Self.following(taken, unlistedFile)
        if let reference = clockReference, let file = Self.following(taken, reference.file) { clockReference?.file = file }
        // A decode that found nothing under a name that was not the photo's for a moment is no failure of the photo: all
        // that failed is tried again.
        failures.removeAll()
        pipeline.forgetFailures()
        for renames in landed {
            // A tag read on its way is of the old name, and newer than what is known (a mark set meanwhile): read again.
            for url in Array(tagReadSerials.keys) where renames.map[url] != nil {
                tagReadSerials[url] = nil
                tags[url] = nil
                tagSummaries[url] = nil
            }
            for file in renames.files { picks.rename(from: file.from, fromName: file.fromName, to: file.to, toName: file.toName) }
            // The tags read for the HUD (the photo on screen's, its neighbours', a few thousand at most): the smaller side.
            guard !tags.isEmpty || !tagSummaries.isEmpty else { continue }
            let moving = tags.count + tagSummaries.count < renames.count
                ? Set(tags.keys).union(tagSummaries.keys).compactMap { from in renames.map[from].map { (from, $0) } }
                : renames.files.map { ($0.from, $0.to) }
            for (from, to) in moving {
                let t = tags.removeValue(forKey: from), summary = tagSummaries.removeValue(forKey: from)
                // Known by the new name too (a photo opened by it while its batch ran, say): read again.
                let isNew = tags[to] == nil
                tags[to] = isNew ? t : nil
                tagSummaries[to] = isNew ? summary : nil
            }
        }
        return taken
    }

    /// The set lists its files as they are called now, companions included: its listing is there, no rename waits for another
    /// (#125), and no undo waits, which may give a name to another photo. Else a toast says what to wait for.
    private func listsPresentNames() -> Bool {
        guard let oldNames else { return true }
        refuse(oldNames)
        return false
    }

    /// Why the set may not list its files as they are called now, and what to wait for (`listsPresentNames`); nil when it does.
    private var oldNames: String? {
        guard listingPending || !outdated.isEmpty || !landedRenames.isEmpty || !waitingUndos.isEmpty else { return nil }
        return stillReading
    }

    /// What waits for a listing says so, or names the file operation that the listing, or an undo, waits for.
    private var stillReading: String {
        let reads = listingPending || !landedRenames.isEmpty || (waitingUndos.isEmpty && !hasPhotosHalfway)
        let runs = reads ? nil : fileActions.holding ?? fileActions.undoAwaits.map { "Still \($0): wait for it to finish" }
        return runs ?? "Still reading the \(spansFolders ? "folders" : "folder"): try again in a moment"
    }

    /// The open's listing is on screen (#217), of a tree the folders from item `first` on: those the app changed since the
    /// open, or changes now, are listed again, once nothing has photos halfway there, and until then their photos may lack
    /// companions (`outdated`). Asked wherever the open's listing lands; a later one is never taken halfway (`hasPhotosHalfway`).
    private func landed(from first: Int = 0) {
        listAgain(folders(of: changedMeanwhile).filter { $0 >= first })
    }

    /// What the app changed since the open, or changes now: the open's listing may have read it before that, or halfway.
    private var changedMeanwhile: [ChangedFolders] { changedWhileListing + (fileActionsMade?.changing ?? []) }

    /// The photos of `folders` (`outdated`), or only `photos` of them (`outdatedPhotos`), wait until these are listed again.
    private func listAgain(_ folders: Set<Int>, for photos: ListedHalfway? = nil) {
        if let photos {
            guard !folders.isEmpty else { return }
            outdatedPhotos.append(photos)
        } else {
            outdated.formUnion(folders)
        }
        guard rescanQueued || !outdated.isEmpty || !outdatedPhotos.isEmpty else { return }
        if case .set = browseSource, !rescanQueued { return rescanSet(Array(outdated.union(folders))) }
        rescanQueued = false
        rescanFolder()
    }

    /// The listing asked for is here, so the photos have their companions now, or another set opens.
    private func noneOutdated() {
        if !outdatedPhotos.isEmpty { Retired.release(outdatedPhotos) }  // thousands of a batch
        (outdated, outdatedPhotos) = ([], [])
    }

    /// One of `files` may lack its RAW or a sidecar until the listing asked for is here (`outdatedPhotos`).
    private func awaitsListing(_ files: @autoclosure () -> [ImageFile]) -> Bool {
        guard !outdatedPhotos.isEmpty else { return false }
        let files = files()
        return outdatedPhotos.contains { $0.has(oneOf: files) }
    }

    /// Why none of `files` can be taken away or renamed now: `FileActions.stillCopies`, or one waits for its folder's listing.
    private func stillHeld(_ files: [ImageFile]) -> String? {
        fileActions.stillCopies(files) ?? (awaitsListing(files) ? stillReading : nil)
    }

    /// The folders browsed that `changes` name, by item (the folder browsed alone: 0).
    private func folders(of changes: [ChangedFolders]) -> Set<Int> {
        if case .set(let set) = browseSource { return Set(changes.flatMap { $0.paths.compactMap(set.folderItem(atPath:)) }) }
        return Self.folder(currentFolder, of: changes)
    }

    /// `folder`, as the only one (0), when `changes` name it. Its path is resolved here.
    private static func folder(_ folder: URL?, of changes: [ChangedFolders]) -> Set<Int> {
        guard let folder, !changes.isEmpty else { return [] }
        let paths = BrowseSet.resolvedPaths(folder)
        return changes.contains { !$0.paths.isDisjoint(with: paths) } ? [0] : []
    }

    /// What runs in the background may have photos of the folders browsed halfway now (#217): no listing of them is taken.
    private var hasPhotosHalfway: Bool { !folders(of: fileActionsMade?.changing ?? []).isEmpty }

    /// The rescans wait for the end of the file operation that runs: one that changes a folder browsed, and any other
    /// (`FileActions.isChangingFolders`) unless a photo waits for its folder's listing.
    private var holdsRescans: Bool {
        (fileActionsMade?.isChangingFolders == true && outdated.isEmpty && outdatedPhotos.isEmpty) || hasPhotosHalfway
    }

    /// The RAW and the sidecars of the photo on screen are not known yet (#217): its folder is not listed, right after the
    /// open, or its listing is out of date (`outdated`), or this photo in it (`outdatedPhotos`). A photo opened as a file of a
    /// set stands for itself (#91) and has none, unless its own folder was opened with it, by any path (one `stat` each, asked
    /// for with a file action). Until the first photo opened shows, the one on screen is left alone.
    private var awaitsCompanions: Bool {
        if let file = pipeline.currentFile, awaitsListing([file]) { return true }
        guard let file = pipeline.currentFile, case .set(let set) = browseSource else { return listingPending || !outdated.isEmpty }
        guard listingPending else { return set.item(of: file.url).map(outdated.contains) ?? false }
        guard setShown, outdated.isEmpty else { return true }
        let folder = file.url.deletingLastPathComponent()
        return urlsOpenedOnFile.contains { $0.hasDirectoryPath && Self.isSameFolder($0, folder) }
    }

    private static func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        var (x, y) = (stat(), stat())
        return stat(a.path, &x) == 0 && stat(b.path, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }

    /// Why `action` waits, as it would treat the photo on screen as if it had no RAW and no sidecar, which are not known yet
    /// (`awaitsCompanions`), or are on their way with it or without it (`FileActions.stillParts`); nil when it goes ahead. The
    /// Trash, a delete, a move and a copy would leave them behind; the first three wait for a copy of the photo too
    /// (`FileActions.stillCopies`). A mark goes to the photo's own file, which is right for a JPEG, but not for the RAW of a pair
    /// (the pair has its JPEG's marks) nor with `[rating] xmp` (they go to its RAW's sidecar too, which may be on its way); on a
    /// photo that is taken away, put back or written to (#126) it waits in any case. All else is about the file on screen alone,
    /// listed or not: share, drag out, reveal, open with, `exec:`, the copied path, name and image.
    private func waitsForCompanions(_ action: Action) -> String? {
        let isMark: Bool, takes: Bool
        switch action {
        case .trash, .delete, .move: (isMark, takes) = (false, true)
        case .copy: (isMark, takes) = (false, false)
        case .rate, .label, .flag: (isMark, takes) = (true, false)
        default: return nil
        }
        let file = pipeline.currentFile
        if !isMark || (config.pairRawJPEG && (config.ratingXMP || file?.isRAW == true)), awaitsCompanions { return stillReading }
        guard let file, let actions = fileActionsMade else { return nil }
        return takes ? actions.stillCopies([file]) : actions.stillParts([file])
    }

    /// A listing or a file operation is done: the undo or redo that waited for it (#125, #229), once the names after a rename
    /// are listed and the change before it is made. The next one comes after it.
    private func takeWaitingUndos() {
        guard !waitingUndos.isEmpty, !holdsUndos else { return }
        holdsUndos = true  // each comes here again
        defer { holdsUndos = false }
        while let undo = waitingUndos.first, !awaitsRename, fileActions.undoWaits(undo.action == .undo) == nil {
            waitingUndos.removeFirst()
            land(undo) { perform(undo.action) }
        }
        fileActions.undosWait = !waitingUndos.isEmpty
    }

    /// A rename runs, or is not listed yet (#125).
    private var awaitsRename: Bool { !landedRenames.isEmpty || fileActions.busyRename != nil }

    /// What `action`, an undo or a redo, waits for in line if it is pressed now, as its toast says it: a rename; the photo it
    /// would bring back, still on its way (#229), a redo behind the undos that wait for that. nil: for nothing, or it is
    /// refused (a batch, an undo or a redo runs). Two flags when nothing runs.
    private func whatHolds(_ action: Action) -> String? {
        if awaitsRename { return "for the last rename" }
        guard let doing = fileActions.undoAwaits, action == .undo || (!waitingUndos.isEmpty && !holdsUndos) else { return nil }
        return "· still \(doing)"
    }

    /// `action`, an undo or a redo, waits in line for `what`; for `commandPatience` at most.
    private func wait(_ action: Action, _ what: String) {
        let undo = Pending(action, for: fileActions.followed)
        waitingUndos.append(undo)
        fileActions.undosWait = true
        hud.showToast("\(action == .undo ? "Undo" : "Redo") waits \(what)")
        DispatchQueue.main.asyncAfter(deadline: .now() + commandPatience) { [weak self, weak undo] in
            guard let self, let undo, waitingUndos.contains(where: { $0 === undo }) else { return }
            // What it waits for may never end (a share that went away). None waits any more, as the toast says: the undos
            // pass over a photo that is still on its way from now on, and the listing after a rename does not wait for one,
            // but not over a rename that runs, whose names nobody knows yet.
            let why = fileActions.passOverAwaited(lists: !landedRenames.isEmpty) ?? stillReading
            dropWaitingUndos(why)
            resumeHeldRescans()
            hud.showToast(why, seconds: 6)
        }
    }

    private static let undoBeforeFailed = "The change before it failed: nothing done"

    /// They do nothing any more; the commands among them (#134) are told `why`. Returns what a toast says of it; nil when none
    /// waited.
    @discardableResult
    private func dropWaitingUndos(_ why: String = Pending.superseded) -> String? {
        guard !waitingUndos.isEmpty else { return nil }
        let dropped = waitingUndos
        waitingUndos = []
        fileActions.undosWait = false
        for undo in dropped { undo.drop(why) }
        let what = dropped.allSatisfy { $0.action == .redo } ? "redo" : "undo"
        return dropped.count > 1 ? "The \(what)s that waited are dropped" : "The \(what) that waited is dropped"
    }

    /// Nothing came of a change that `since` came after: the undo in line for it goes, or the redo of what was undone before it,
    /// with all behind that, which would change older things. Those before it, for newer changes, stay.
    private func dropWaitingUndos(_ since: FileOperations.Since) {
        var undone = 0  // by those looked at, less what they do again
        let place = waitingUndos.firstIndex { undo in
            let isUndo = undo.action == .undo
            if undone == (isUndo ? since.undos : -since.redos) { return true }
            undone += isUndo ? 1 : -1
            return false
        }
        guard let place else { return }
        let dropped = waitingUndos[place...]
        waitingUndos.removeSubrange(place...)
        fileActions.undosWait = !waitingUndos.isEmpty
        for undo in dropped { undo.drop(Self.undoBeforeFailed) }
    }

    /// Runs a file action (`FileActions`), then the undos that wait (#125), unless it drops them (`waitingUndos`): one that did
    /// nothing, or is not about a photo, leaves them.
    private func runFileAction(_ action: Action, _ run: () -> FileActionResult) {
        let held = holdsUndos
        holdsUndos = true
        var result = run()
        holdsUndos = held
        switch action {
        case .undo, .redo:
            if result.failed { dropWaitingUndos(Self.undoBeforeFailed) }
            tellMarks(result)
            // It changes marks that are being read since the batch that set them: that read is dropped, as it would find some
            // before and some after. The one at the end of this has them all.
            if marksDue, fileActions.isMarking { picksReadGeneration &+= 1 }
        case .configFile, .reloadConfig, .makeDefault: break
        default:
            if !result.failed, let dropped = dropWaitingUndos() {
                result.toast = result.toast.map { "\($0) · \(dropped.prefix(1).lowercased() + dropped.dropFirst())" } ?? dropped
            }
        }
        handle(result)
        takeWaitingUndos()
    }

    /// `result` is of an undo or a redo: when it is a mark's, its toast says no more than that tags are undone.
    private func tellMarks(_ result: FileActionResult) {
        guard let voiceOver, let shown = pipeline.currentFile else { return }
        switch result.outcome {
        case .changed(let file, _) where file.url == shown.url: voiceOver.marksChanged()
        case .marked(let names) where names.contains(shown.name): voiceOver.marksChanged()
        default: break
        }
    }

    /// The browsing set's photos flagged Reject, in its order.
    private func browsingRejects() -> [ImageFile] { browsing(flagged: .rejects) }

    /// The browsing set's photos with `flag`, in its order: through the pipeline's lookup when no filter is on (the cost
    /// of the marked files, while they are fewer than half the folder), else a walk that hashes each photo's name.
    private func browsing(flagged flag: BrowseFilter.Flag) -> [ImageFile] { browsing(BrowseFilter(flag: flag)) }

    /// The browsing set's photos `flagged` keeps, in its order (`browsing(flagged:)`).
    private func browsing(_ flagged: BrowseFilter) -> [ImageFile] {
        guard filter != nil else {
            return picks.subset(of: pipeline.files, by: flagged, keeping: nil) { self.pipeline.index(of: $0, name: $1) }.files
        }
        mergeViewIntoAllFiles()
        return picks.filter(allFiles, by: flagged)
    }

    // MARK: Share, drag out, context menu (#122)

    /// Shows the macOS share picker for `urls` at `rect` of `view`. Made when asked for, never before; a headless viewer
    /// shows none (tests see what it would share).
    var showSharePicker: (_ urls: [URL], _ rect: NSRect, _ view: NSView) -> Void = { urls, rect, view in
        NSSharingServicePicker(items: urls).show(relativeTo: rect, of: view, preferredEdge: .minY)
    }

    /// The photo on screen for another app, by the name it has now (#125). Nil when it is no longer there, and said in a toast.
    private func handOut() -> URL? {
        guard let file = pipeline.currentFile else { return nil }
        if let gone = FileActions.gone(file) {
            refuse(gone)
            return nil
        }
        // One could give that name to another photo while the app has it.
        if let dropped = dropWaitingUndos() { hud.showToast(dropped) }
        return FileActions.current(file.url)
    }

    /// `file.share_picks`: every pick of the browsing set, in its order, to the share picker. The picks are those the
    /// viewer knows (the folder's tag read and every mark since), as for the rejects.
    private func sharePicks() {
        guard config.ratingStorage == .finderTags else {
            refuse("Picks are off ([rating] storage = \"none\")")
            return
        }
        guard pipeline.currentFile != nil else { return }
        guard !listingPending, marksKnown else {
            refuse("Still reading the \(spansFolders ? "folders'" : "folder's") tags: try again in a moment")
            return
        }
        guard handsOutNames() else { return }
        let shared = browsing(flagged: .picks)
        guard !shared.isEmpty else {
            refuse("No picks: P picks the photo on screen")
            return
        }
        presentSharePicker(shared.map(\.url), at: nil)
    }

    /// Files can go to other apps by the names they are listed by; false, and said, while a rename is under way.
    private func handsOutNames() -> Bool {
        guard listsPresentNames() else { return false }
        guard let busy = fileActions.busyRename else { return true }
        refuse(busy)
        return false
    }

    /// The share picker in the window in front: at `point` of its view (a context menu's click), else under the pointer, else at
    /// the top of the view.
    private func presentSharePicker(_ urls: [URL], at point: CGPoint?) {
        let view: NSView = gridInFront ? grid?.host ?? viewerView : viewerView, bounds = view.bounds
        let pointer = view.window.map { view.convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        let at = point ?? pointer.flatMap { bounds.contains($0) ? $0 : nil } ?? CGPoint(x: bounds.midX, y: bounds.minY + 40)
        showSharePicker(urls, NSRect(x: at.x, y: at.y, width: 1, height: 1), view)
    }

    func viewer(_: ViewerView, dragOutFileAt point: CGPoint) -> URL? {
        // The title-bar strip moves the window, as on any Mac window.
        inTitleBarStrip(point) ? nil : handOut()
    }

    /// `point` of the viewer view is in the strip the title bar takes at the top of a window out of full screen.
    private func inTitleBarStrip(_ point: CGPoint) -> Bool {
        guard !isFullscreen, let window else { return false }
        return point.y < window.frame.height - window.contentLayoutRect.height
    }

    /// What a context menu is about, as it was at the click: that is what its items are done to, or nothing.
    private struct MenuTarget {
        /// The photo on screen, or those selected in the grid.
        let photos: [ImageFile], areSelected: Bool
        /// Where it was opened: of the grid's `host`, or of the viewer's view.
        let point: CGPoint, inGrid: Bool
    }

    /// An item of a context menu: what it does, and to what.
    private final class MenuAction: ActionBox {
        let target: MenuTarget
        init(_ action: Action, _ target: MenuTarget) {
            self.target = target
            super.init(action)
        }
    }

    /// The viewer's context menu, for the photo under the pointer (in compare mode, its pane is selected first).
    func viewer(_ view: ViewerView, menuAt point: CGPoint) -> NSMenu? {
        // The title-bar strip is the window's, as for the drag out: no menu, and no pane selected.
        if inTitleBarStrip(point) { return nil }
        if compare != nil { viewer(view, mouseDownAt: point) }
        guard let file = pipeline.currentFile else { return nil }
        return contextMenu(MenuTarget(photos: [file], areSelected: false, point: point, inGrid: false))
    }

    /// The grid's: on a photo that is selected for all that are, and the border stays where it is. Another photo gets the border,
    /// as at any click, and is what the menu is about: photos selected before stay so, as a menu may be closed again. None on the
    /// ground. `point` of the page; nil: a key asks, which means the photos selected, else the one with the border.
    private func gridMenu(at point: CGPoint?) -> NSMenu? {
        guard let grid, !grid.page.isDrawing else { return nil }
        var isSelected = !pipeline.selection.isEmpty
        if let point {
            guard let photo = grid.tiles.photo(at: point), let place = pipeline.index(of: photo.url, name: photo.name) else { return nil }
            isSelected = pipeline.selection.contains(place)
            if !isSelected {
                select(photo)
                chosen = photo
            }
        }
        guard let file = pipeline.currentFile else { return nil }
        let at = point ?? grid.tiles.layout.frame(of: photoForMenu).origin
        return contextMenu(MenuTarget(photos: isSelected ? selectedPhotos() : [file], areSelected: isSelected,
                                      point: grid.host.convert(at, from: grid.page), inGrid: true))
    }

    /// The photo that the menu a key asks for is beside: the one with the border, or if others are selected the nearest of them, as
    /// it is about these.
    private var photoForMenu: Int {
        let border = pipeline.index, selection = pipeline.selection
        guard !selection.isEmpty, !selection.contains(border) else { return border }
        var nearest: Int?
        selection.forEach { photo in if nearest.map({ abs(photo - border) < abs($0 - border) }) ?? true { nearest = photo } }
        return nearest ?? border
    }

    /// The file actions, and a rating, a label and a flag (checked as they are on one photo), each enabled if it would work now.
    /// Made at the click: nothing of it exists before. In the grid it says at its top what it is about while photos are selected:
    /// how many of them, or which other one.
    private func contextMenu(_ target: MenuTarget) -> NSMenu {
        let one = target.photos.count == 1 ? target.photos[0] : nil
        let name = one.map(displayName(of:)) ?? "\(Self.photos(target.photos.count)) selected"
        func item(_ action: Action, _ title: String? = nil, on: Bool = false) -> NSMenuItem {
            let item = MainMenu.item(action, title, keymap: config.keymap, target: self, selector: #selector(performMenuAction))
            item.representedObject = MenuAction(action, target)
            if !action.marks { item.isEnabled = works(action, on: target) }  // (else that of its submenu)
            if on { item.state = .on }
            return item
        }
        var items = [item(.openWithChooser), item(.reveal), item(.share), item(.print), NSMenuItem.separator(),
                     item(.copyImage), item(.copyPath), item(.copyName), .separator(),
                     item(.move("ask"), "Move to…"), item(.copy("ask"), "Copy to…"), item(.export(nil)), .separator()]
        if target.areSelected {
            items.insert(.sectionHeader(title: "\(Self.photos(target.photos.count)) selected"), at: 0)
        } else if target.inGrid, !pipeline.selection.isEmpty {
            items.insert(.sectionHeader(title: "Only \(name)"), at: 0)
        }
        if config.ratingStorage == .finderTags {
            // Known once the folder's tag read or the photo's own has landed (the HUD shows the latter's at once).
            let marks = one.flatMap { picksKnown || tags[$0.url] != nil ? picks.marks(of: $0) : nil }
            let submenus = [
                MainMenu.submenu("Rating", (0...5).map { item(.rate($0), on: $0 > 0 && marks?.stars == $0) }),
                MainMenu.submenu("Label", Action.labels.map { color in
                    item(.label(color), on: ColorLabels(color: color).map { marks?.labels.contains($0) == true } ?? false)
                }),
                MainMenu.submenu("Flag", [
                    item(.flag("pick"), on: marks?.pick == true), item(.flag("reject"), on: marks?.reject == true),
                    item(.flag("none"), on: marks.map { !$0.pick && !$0.reject } ?? false),
                ]),
            ]
            let works = works(.flag("none"), on: target)
            for submenu in submenus { submenu.isEnabled = works }
            items += submenus + [.separator()]
        }
        items.append(item(.trash))
        let menu = NSMenu(title: name)
        menu.autoenablesItems = false
        for item in items { menu.addItem(item) }
        return menu
    }

    /// Whether `action`, of a context menu, would do something, as far as is known before it is tried.
    private func works(_ action: Action, on target: MenuTarget) -> Bool {
        switch action {
        // There is no picture of any of them. (Copy Image copies the file itself then.)
        case .print, .export: if target.photos.allSatisfy({ failureReason(for: $0) != nil }) { return false }
        default: break
        }
        if target.areSelected { return whyNotNow(action, nil) == nil && whyNotNow(action, target.photos) == nil }
        guard let file = target.photos.first, waitsForCompanions(action) == nil else { return false }
        guard let actions = fileActionsMade else { return true }  // nothing was done to a file yet
        guard actions.refusal(of: action, file) == nil else { return false }
        switch action {
        case .print: return actions.busyBatch == nil
        case .export: return actions.stillParts([file]) == nil && actions.busyRename == nil
        default: return true
        }
    }

    /// The click of the context menu whose item runs, for the picker of its Share….
    private var menuPoint: CGPoint?

    /// Not on another photo that came on screen while the menu was open, nor on others selected since. The window it was opened in
    /// comes forward: the questions and the toasts are there.
    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? MenuAction else { return }
        let target = item.target
        if !target.inGrid, gridInFront { bringViewerForward() }
        if target.inGrid, gridOpen, !gridInFront { openGrid() }
        if target.areSelected {
            guard isSelected(target.photos.map(\.url)) else { return refuse("Nothing done: other photos are selected now") }
        } else {
            guard let shown = pipeline.currentFile, let file = target.photos.first, Self.isSame(shown, file) else {
                return refuse("Nothing done: another photo is on screen now")
            }
        }
        menuPoint = target.point
        defer { menuPoint = nil }
        perform(target.areSelected ? .batch(.selected, item.action) : item.action)
    }

    /// Asks before every reject goes to the Trash (`message`, `information`, the button that goes on): true goes on. An
    /// alert, app-modal; a headless viewer answers no unless a test answers it, so that a test never shows one.
    lazy var confirm: (_ message: String, _ information: String, _ button: String) -> Bool = {
        [unowned self] message, information, button in
        fileActions.question(message, information, button).runModal() == .alertFirstButtonReturn
    }

    /// Copy `photos` (`count` of them, as far as the viewer knows) to the target's folder. The copy reads the tags again
    /// first (another app may have changed them) and hands that read back: the counter and the filter follow it. Photos chosen by
    /// hand (`exact`) need no tag.
    private func copy(_ photos: FileActions.CopiedPhotos, count: Int, to target: String) {
        guard let file = pipeline.currentFile else { return }
        let exact = photos.exact
        // Not none of them by the marks before those a batch has just written.
        guard !listingPending, exact != nil || picksKnown && (marksKnown || count > 0) else {
            refuse("Still reading the \(spansFolders ? "folders'" : "folder's") tags: try again in a moment")
            return
        }
        guard listsPresentNames() else { return }
        guard !awaitsListing(exact ?? browsing(photos.filter)) else { return refuse(stillReading) }
        if fileActions.busyBatch == nil, let still = fileActions.stillParts(exact ?? browsing(photos.filter)) { return refuse(still) }
        let context = FileActionContext(file: file, index: pipeline.index, count: pipeline.files.count, window: frontWindow)
        // What it asks about: a folder opened while the question is up (from Finder, by a script) is another matter.
        let asked = (open: openGeneration, listing: browsingSet, picks: picks, incomplete: outdatedPhotos)
        let folder: URL
        let made: Bool
        switch fileActions.copyDestination(target, count: count, of: photos, context: context) {
        case .folder(let url, let chosenNew):
            folder = url
            made = chosenNew || !fileActions.isThere(url)
        case .none(let result):
            handle(result)
            return
        }
        // The copies are the copy's, not photos of the tree to cull (#120): before they are written.
        noteDestination(folder, made: made)
        guard asked.open == openGeneration, exact == nil else {
            return handle(fileActions.copy(photos, of: exact ?? asked.listing, count: count, to: folder, known: asked.picks,
                                           incomplete: asked.incomplete) { Retired.release($0) })
        }
        // The copy's read is the folder's newest: it replaces a read in flight, and what changes while it runs keeps
        // its newer state.
        picksReadGeneration &+= 1
        let generation = picksReadGeneration, marked = picksToRead.count
        picks.beginRead()
        let started = Trace.now()
        handle(fileActions.copy(photos, of: browsingSet, count: count, to: folder, known: picks,
                                incomplete: outdatedPhotos) { [weak self] read in
            guard let self, generation == self.picksReadGeneration else {
                Retired.release(read)
                return
            }
            self.finishReadingPicks(read, marked: marked, ms: Trace.ms(since: started))
        })
    }

    // MARK: Rendering

    private func setNeedsRender() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.setNeedsRender() }
            return
        }
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.renderScheduled else { return }
            self.renderFrame()
        }
    }

    /// Frames rendered: a frame drawn after an overlay change showed it.
    private var framesRendered = 0
    /// The latest overlay change not drawn by its own frame: when a frame for it is due, and the frames rendered then.
    private var overlayChange: (due: UInt64, rendered: Int)?
    /// When the pending check for it runs (nil: none).
    private var overlayCheckDue: UInt64?

    /// The HUD's overlay changed outside a frame (a line drawn off the main thread landed, a mark, `hud_hide`): a frame
    /// must show it, the next one whatever draws it. The latest change counts: once its wait is over, a frame is drawn
    /// unless one came since it, so a change is never lost behind an earlier one, nor drawn twice. One check is pending
    /// at a time.
    private func overlayChanged() {
        let due = Trace.now() &+ UInt64(overlayFrameDelay * 1e9)
        overlayChange = (due, framesRendered)
        scheduleOverlayCheck(at: due)
    }

    private func scheduleOverlayCheck(at due: UInt64) {
        if let pending = overlayCheckDue, pending <= due { return }   // it comes first, and looks at the latest change
        overlayCheckDue = due
        let check: () -> Void = { [weak self] in self?.overlayCheck(due) }
        let now = Trace.now()
        if due <= now {
            DispatchQueue.main.async(execute: check)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(due - now) / 1e9, execute: check)
        }
    }

    private func overlayCheck(_ scheduled: UInt64) {
        guard overlayCheckDue == scheduled else { return }   // an earlier check took over
        overlayCheckDue = nil
        guard let change = overlayChange, change.rendered == framesRendered else {
            overlayChange = nil   // a frame came since the latest change: it showed it
            return
        }
        guard change.due <= Trace.now() else { return scheduleOverlayCheck(at: change.due) }   // it waits longer
        overlayChange = nil
        renderFrame()
    }

    /// How long a frame for the overlay alone waits for another frame to show it instead (seconds):
    /// - a gesture that draws a frame at every event (a pinch, a drag, momentum, held pan keys): its next event's frame
    ///   or the one its end draws, unless the gesture holds still (the button held, the fingers resting) for three
    ///   refreshes; a pinch's zoom % lands at every event, and one check is pending at a time, so this wakes the main
    ///   thread at most once per wait, not once per event;
    /// - a playing animation whose next frame is due within two refreshes: that frame's, if it comes;
    /// - an image frame on its way (the pixels of an open or of a navigation to a photo still decoding, the pyramid level
    ///   the frame on screen waits for) or a mouse-wheel zoom's next notch: about a display refresh;
    /// - nothing else coming (a mark, a tag read or a key zoom on a sharp still): none, the frame is drawn in this turn.
    private var overlayFrameDelay: TimeInterval {
        if magnifying || dragging || motion.isActive { return 0.025 }
        if renderer.isAnimating, let player, let deadline = player.deadline {
            let lead = deadline - CACurrentMediaTime()
            if lead < 0.02 { return max(lead, 0) + 0.008 }
            return 0
        }
        return renderer.isInteracting || imageFrameExpected ? 0.008 : 0
    }

    /// A frame of the image on screen is on its way: its pixels (an open, a navigation to a photo still decoding, the
    /// exact or sharp tier after an early rendition or a preview), or the pyramid level its last frame waits for.
    private var imageFrameExpected: Bool {
        guard let file = pipeline.currentFile else { return false }
        guard isShowing(file) else { return true }
        guard let tier = shownTier else { return false }   // its error is shown
        return tier == .preview || shownApproximate || renderer.isWaitingForLevel
    }

    /// Encode and present one frame now (every frame of the window goes through here).
    private func renderFrame() {
        renderScheduled = false
        framesRendered &+= 1
        guard tracksFrames else {
            if let compare {
                if compare.render(tag: nil) { renderDeferredPanes() }
            } else {
                mainRenderer.render()
            }
            return
        }
        frameCounter += 1
        let tag = frameCounter
        if let compare {
            if compare.render(tag: tag) { renderDeferredPanes() }
        } else {
            viewerView.metalLayer.nextTag = tag
            let drawn = mainRenderer.frames
            mainRenderer.render()
            if mainRenderer.frames == drawn { return }  // (there was no drawable for it)
        }
        let record = FrameRecord(file: renderer.image == nil ? nil : shownFile, tier: shownTier, committed: Trace.now())
        frames[tag] = record
        lastCommittedFrame = record
        if frames.count > 512 { frames = frames.filter { $0.key > tag - 256 } }
        onFrameCommitted?(record)
    }

    /// File whose pixels are on screen (may lag `pipeline.currentFile` until its first tier lands).
    var displayedFile: ImageFile? { shownFile }
    private(set) var lastCommittedFrame: FrameRecord?

    /// Present the current state again.
    func redraw() {
        compare?.invalidate()
        renderFrame()
    }

    private func configureFrameTracking() {
        guard tracksFrames else {
            viewerView.metalLayer.onPresented = nil
            compare?.onPresented = nil
            return
        }
        let presented: (Int, CFTimeInterval) -> Void = { [weak self] tag, time in
            guard let self, let record = self.frames.removeValue(forKey: tag) else { return }
            self.onFramePresented?(record, time)
        }
        viewerView.metalLayer.onPresented = presented
        compare?.onPresented = presented
    }

    // MARK: Keys

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, event.window === self.window || event.window != nil && event.window === self.grid?.window else {
                return event
            }
            if event.type == .keyUp { return self.handleKeyUp(event) ? nil : event }
            return self.handleKey(event) ? nil : event
        }
    }

    /// A key-up from the local monitor (internal for tests): a held pan key stops, a held `zoom.hold` key goes back to
    /// the zoom before it. True when it was one of those.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        if motion.releasePanKey(event.keyCode) { return true }
        guard let hold = zoomHold, hold.source == .key(event.keyCode) else { return false }
        endZoomHold()
        return true
    }

    /// A key-down from the local monitor (internal for tests); true when it was handled.
    func handleKey(_ event: NSEvent) -> Bool {
        // Any key stops the slideshow, and does nothing else: a stray key never marks, moves or trashes a photo while
        // others watch (#123).
        if slideshow != nil {
            if !event.isARepeat { stopSlideshow() }
            return true
        }
        // A held pan key moves at display rate from key state; its auto-repeats are noise.
        if event.isARepeat, motion.isHolding(keyCode: event.keyCode) { return true }
        if event.isARepeat, let hold = zoomHold, hold.source == .key(event.keyCode) { return true }
        guard let chord = KeyChord(event: event) else { return false }
        let context = keyContext
        if event.isARepeat {
            // Auto-repeat repeats what is meant to be held (navigation, zoom steps) and never completes or starts a
            // sequence: holding ⌘⌫ must not trash a run of images, nor Esc leave full screen and then close the window.
            guard pendingChords.isEmpty else { return true }
            switch config.keymap.resolve([chord], context: context) {
            case .actions(let actions):
                if actions.allSatisfy(Self.repeats) { run(actions, chord: chord, isRepeat: true) }
                return true
            case .pending:
                return true
            case .unbound:
                return extendSelection(with: chord, isRepeat: true)
            }
        }
        return press(chord, context: context, keyCode: event.keyCode)
    }

    /// `chord` pressed: a key of code `keyCode`, or a pointer event bound like one (nil: nothing is held, so a pan moves
    /// one step and `zoom.hold` stays until it is run again). True when it was handled.
    private func press(_ chord: KeyChord, context: KeyContext, keyCode: UInt16?) -> Bool {
        pendingChords.append(chord)
        var result = config.keymap.resolve(pendingChords, context: context)
        if case .unbound = result, pendingChords.count > 1 {
            // A broken sequence: the last chord may still be a binding on its own.
            pendingChords = [chord]
            result = config.keymap.resolve(pendingChords, context: context)
        }
        switch result {
        case .actions(var actions):
            let sequence = pendingChords
            pendingChords.removeAll()
            if let keyCode, actions.count == 1, case .pan(let direction) = actions[0] {
                if gridInFront { bringViewerForward() }
                motion.pressPanKey(keyCode, direction: direction)
                return true
            }
            if let keyCode, actions == [.zoomHold] {
                if gridInFront { bringViewerForward() }
                beginZoomHold(.key(keyCode), anchor: mouseInView())
                return true
            }
            // Auto-advance turned on or off for the session (`meta.auto_advance`): a plain rating, label or flag key gains
            // or loses its step where `auto_advance` gives it (not on `[keys.zoomed]`'s keys, an override file's own
            // keys or the user's lists that end in `nav.next`).
            if autoAdvance != config.autoAdvance {
                actions = config.keymap.autoAdvance(actions, of: sequence, context: context, on: autoAdvance)
            }
            // Marking, then going on, goes on in the direction of travel (#102).
            run(Action.inDirectionOfTravel(actions, direction: pipeline.navigation.direction),
                chord: sequence.count == 1 ? chord : nil)
            return true
        case .pending:
            return true
        case .unbound:
            pendingChords.removeAll()
            return extendSelection(with: chord, isRepeat: false)
        }
    }

    /// Shift with a key that goes to another photo, in the thumbnail grid (#115): the photos from the border to there are selected.
    /// Where the keymap has nothing for the key with Shift, and one such action for it without. True when it did.
    private func extendSelection(with chord: KeyChord, isRepeat: Bool) -> Bool {
        guard gridInFront, chord.modifiers.contains(.shift) else { return false }
        let plain = KeyChord(key: chord.key, modifiers: chord.modifiers.subtracting(.shift))
        guard case .actions(let actions) = config.keymap.resolve([plain], context: keyContext), actions.count == 1, actions[0].moves else {
            return false
        }
        run(actions, chord: plain, extending: true, isRepeat: isRepeat)
        return true
    }

    /// The layer of the keymap the keys are looked up in: a zoom is the picture's, not the thumbnail grid's.
    private var keyContext: KeyContext { renderer.isZoomedBeyondFit && !gridInFront ? .zoomed : .normal }

    /// Run what a key, a menu item or a script asks for, as the window in front means it: in the thumbnail grid a step goes
    /// the way its key points (`chord`), what is about the picture is done in the viewer, which comes forward, and what is done
    /// to photos is done to those selected (`onSelection`). The list ends at a mark, a copy, a move, a delete or a Trash that is
    /// refused as the photo's companions are not known yet (#217), or as the photo is on its way (#244) or its rotation is being
    /// saved (#126), and at an action that asks in a sheet, whose answer is for what is on screen then. `extending`: a key that
    /// moves, with Shift.
    func run(_ asked: [Action], chord: KeyChord? = nil, extending: Bool = false, isRepeat: Bool = false) {
        if asked != [.escape], grid?.page.endRectangle() == true { rectangleEnded() }  // it is about what the rectangle holds now
        guard let actions = onSelection(asked) else { return }
        for action in actions {
            let waits = waitsForCompanions(action) != nil
            if gridInFront {
                performInGrid(action, chord: actions.count == 1 ? chord : nil, extending: extending, isRepeat: isRepeat)
            } else {
                perform(action, isRepeat: isRepeat)
            }
            if waits || Self.asksInSheet(action) { break }
        }
    }

    private static func asksInSheet(_ action: Action) -> Bool {
        switch action {
        case .rename(nil), .export(nil), .batch(_, .rename(nil)), .batch(_, .export(nil)): return true
        default: return false
        }
    }

    // MARK: Swipes, clicks and mouse buttons as keys (#129)

    /// A bound swipe, click or mouse button does what a key bound to the same does, on the same path: during the
    /// slideshow it stops it, and does nothing else. Behind a sheet, which takes the keys (the print panel), it does nothing:
    /// AppKit keeps clicks from the window there, but no swipe and no other button.
    func viewer(_: NSView, pointer chord: KeyChord) -> Bool {
        guard pointerChords.contains(chord) else { return false }
        if frontWindow?.attachedSheet != nil { return true }
        if slideshow != nil {
            stopSlideshow()
            return true
        }
        return press(chord, context: keyContext, keyCode: nil)
    }

    /// A press in the title-bar strip stays the window's, one in compare mode the panes', and one that brought the window
    /// forward does only that.
    func viewer(_: ViewerView, clickOf event: NSEvent, at point: CGPoint) -> KeyChord? {
        guard !pointerChords.isEmpty, let chord = KeyChord(pointer: event), pointerChords.contains(chord), compare == nil,
              event.timestamp > keySince, !inTitleBarStrip(point) else { return nil }
        // Bound where the viewer is now (zoomed in or not), on its own or after the keys of a sequence?
        let context: KeyContext = renderer.isZoomedBeyondFit ? .zoomed : .normal
        guard config.keymap.resolve([chord], context: context) != .unbound
            || config.keymap.resolve(pendingChords + [chord], context: context) != .unbound else { return nil }
        return chord
    }

    /// Asked at a bound click's press only. A fling that holds the photo at its edge moves nothing, or next to nothing:
    /// the drag of a hand is never quite straight, so the photo still creeps along the edge.
    func viewerGlides(_: ViewerView) -> Bool {
        let velocity = motion.velocity
        guard velocity != .zero else { return false }
        func moving(_ speed: CGFloat) -> CGFloat { abs(speed) < MotionDriver.stillSpeed ? 0 : speed }
        let view = renderer.viewState
        renderer.pan(by: CGVector(dx: moving(velocity.dx), dy: moving(velocity.dy)))
        defer { renderer.restore(view) }
        return renderer.viewState != view
    }

    /// Two fingers pan a photo larger than the view, to its edge and no further; a gesture that stops the slideshow (or
    /// goes on after it) does only that.
    func viewerSwipes(_: ViewerView) -> Bool {
        pointerChords.contains(where: \.isSwipe) && !renderer.isZoomedBeyondFit && !swallowsGesture()
    }

    /// Actions that run again on key auto-repeat (a held pan key moves from key state instead).
    private static func repeats(_ action: Action) -> Bool {
        switch action {
        case .next, .previous, .jump, .nextFolder, .previousFolder, .nextBurst, .previousBurst, .zoomIn, .zoomOut, .frameNext,
             .framePrevious:
            return true
        default: return false
        }
    }

    // MARK: Inspection overlays (#116)

    /// Turn an inspection overlay on or off for the session: a flag the renderer reads per frame (compare's panes take
    /// it from it), nothing written or decoded again. The first one on has the renderer compile their pipelines on a
    /// utility thread, the frames drawing without them until then.
    private func toggleInspection(_ action: Action) {
        var settings = renderer.settings
        let toast: String
        switch action {
        case .histogram:
            settings.histogram.toggle()
            toast = settings.histogram ? "Histogram: on (of the image on screen)" : "Histogram: off"
        case .clipping:
            settings.clipping.toggle()
            toast = settings.clipping ? "Clipping: on (as displayed: red at white, blue at black)" : "Clipping: off"
        case .focusPeaking:
            settings.focusPeaking.toggle()
            toast = settings.focusPeaking ? "Focus peaking: on (sharp edges on screen in green)" : "Focus peaking: off"
        default:
            settings.exposureBoost.toggle()
            let stops = settings.exposureStops.formatted(.number.precision(.fractionLength(0...2)))
            toast = settings.exposureBoost ? "Exposure boost: +\(stops) EV (the view only; the file is unchanged)"
                                           : "Exposure boost: off"
        }
        renderer.settings = settings
        renderFrame()
        hud.showToast(toast)
    }

    // MARK: Actions

    /// Whether a menu item for `action` should be enabled (`keyWindow`: the app's key window).
    func canPerform(_ action: Action, plainKeyEquivalent: Bool, keyWindow: NSWindow? = NSApp.keyWindow) -> Bool {
        if plainKeyEquivalent, frontWindow?.isKeyWindow != true { return false }
        // Typing in another window (a Settings text field): the text gets the keys the menu shares with text editing,
        // such as ⌘⌫ (delete to the start of the line, not Move to Trash) and ⌘↑ / ⌘↓ (not First / Last Image).
        if let keyWindow, keyWindow !== window, keyWindow.firstResponder is NSText, !Self.appMenuActions.contains(action) {
            return false
        }
        // Behind the print panel (or a sheet it opens, to save a PDF) nothing happens to the photo either.
        if frontWindow?.attachedSheet != nil, !Self.appMenuActions.contains(action) { return false }
        let isHidden = frontWindow?.isVisible != true
        switch action {
        case .print where isHidden, .export(nil) where isHidden, .batch(_, .print) where isHidden, .batch(_, .export(nil)) where isHidden:
            return false
        case .open, .importPhotos, .quit, .config, .configFile, .reloadConfig, .makeDefault, .help, .hud, .hudHide, .undo, .redo,
             .background, .autoAdvance, .pixelGrid, .bursts, .histogram, .clipping, .focusPeaking, .exposureBoost:
            return true
        case .fullscreen, .fullscreenNative, .close, .escape, .imageList, .metadata, .grid:
            return !isHidden  // (the viewer, if it is minimized, comes back for what is its own)
        case .filter("none"), .copyFiltered, .batch(.filtered, _):
            return filter != nil && pipeline.currentFile != nil
        default:
            return pipeline.currentFile != nil
        }
    }

    /// The check mark of `action`'s menu item: the filter's criteria (View › Filter, the picks-only view's included), the
    /// image list, the thumbnail grid, the pixel grid, auto-advance, the burst view; nil for an item without one.
    func menuState(for action: Action) -> NSControl.StateValue? {
        switch action {
        case .picksOnly: return isPicksOnly ? .on : .off
        case .filter(let criterion): return filter?.includes(criterion) == true ? .on : .off
        case .imageList: return imageListOpen ? .on : .off
        case .grid: return gridOpen ? .on : .off
        case .metadata: return metadataOpen ? .on : .off
        case .compare(let panes): return compare?.count == panes ? .on : .off
        case .pixelGrid: return renderer.settings.pixelGrid ? .on : .off
        case .histogram: return renderer.settings.histogram ? .on : .off
        case .clipping: return renderer.settings.clipping ? .on : .off
        case .focusPeaking: return renderer.settings.focusPeaking ? .on : .off
        case .exposureBoost: return renderer.settings.exposureBoost ? .on : .off
        case .autoAdvance: return autoAdvance ? .on : .off
        case .bursts: return burstView ? .on : .off
        case .slideshow: return slideshow != nil ? .on : .off
        case .raw:
            // On while the photo is set to its RAW decode, or holds nothing else (no full-size JPEG); a RAW+JPEG pair's
            // while it is set to its RAW's decode (#107).
            guard let file = pipeline.currentFile else { return .off }
            if file.pairedRAW != nil { return pipeline.decodesRAW(file) ? .on : .off }
            guard pipeline.info(for: file)?.isCameraRAW == true else { return .off }
            return pipeline.decodesRAW(file) || pipeline.holdsNoFullSizeJPEG(file) ? .on : .off
        case .hdr:
            guard let file = pipeline.currentFile, pipeline.info(for: file)?.hasHDRRendition == true else { return .off }
            return pipeline.switchedToHDR ?? ImageIODecoder.decodeHDR ? .on : .off
        default: return nil
        }
    }

    /// Menu items about the app, not the image: enabled whichever window is in front.
    private static let appMenuActions: Set<Action> = [.open, .importPhotos, .quit, .config, .configFile, .reloadConfig,
                                                      .makeDefault, .close]

    func perform(_ action: Action, isRepeat: Bool = false) {
        // A menu item, a script's action: the slideshow stops, then the action runs (on the set in its own order).
        if slideshow != nil, action != .slideshow { stopSlideshow(toast: nil) }
        if action != pendingZoom?.action { pendingZoom = nil }  // another key: the zoom waiting for its photo's data is dropped
        if fileActions.handles(action) {
            if action == .undo || action == .redo, let what = whatHolds(action) {
                // It may put another photo back under a name that a renamed one is still listed by (#125), or it would take
                // back the change before the one it is meant for (#229).
                return wait(action, what)
            }
            if let file = pipeline.currentFile {
                if let still = waitsForCompanions(action) { return refuse(still) }
                runFileAction(action) {
                    fileActions.perform(action, context: FileActionContext(
                        file: file, index: pipeline.index, count: pipeline.files.count, window: frontWindow))
                }
                if case .exec = action { rescanPace.startOver(at: paceClock()) }
                return
            }
            switch action {
            case .undo: runFileAction(action, fileActions.undo); return
            case .redo: runFileAction(action, fileActions.redo); return
            case .configFile, .reloadConfig, .makeDefault: break  // app-level fallbacks below
            default: return
            }
        }
        if let filter, pipeline.files.count == 1, filterKnown, let current = pipeline.currentFile, !matches(current) {
            // The filtered set holds no photo it keeps any more (its one photo, on screen, was un-picked in the picks-only
            // view): a move goes on among every photo instead of finding nothing to go to.
            switch action {
            case .next, .previous, .first, .last, .jump, .nextFolder, .previousFolder, .nextBurst, .previousBurst:
                clearFilter(toast: filter == .picks ? "No picks left: all photos" : "Nothing left in \(filterName): all photos")
            default: break
            }
        }
        if let photos = stepped, step(action, among: photos, isRepeat: isRepeat) { return }
        switch action {
        // In the burst view, within the burst on screen (#106).
        case .next: step(by: 1, isRepeat: isRepeat)
        case .previous: step(by: -1, isRepeat: isRepeat)
        case .nextFolder: goToFolder(forward: true, isRepeat: isRepeat)
        case .previousFolder: goToFolder(forward: false, isRepeat: isRepeat)
        case .nextBurst: goToBurst(forward: true, isRepeat: isRepeat)
        case .previousBurst: goToBurst(forward: false, isRepeat: isRepeat)
        // Home and End go on forwards and backwards from where they land, a jump the way it moves (#102).
        case .first: step(to: 0, isRepeat: false, heading: 1, edge: true)
        case .last: step(to: pipeline.files.count - 1, isRepeat: false, heading: -1, edge: true)
        case .jump(let n):
            // Any number, from the config or another app: no further than the set is long.
            let count = pipeline.files.count
            step(to: pipeline.index + min(max(n, -count), count), isRepeat: isRepeat, heading: n.signum(), edge: true)
        case .zoomFit: zoom(renderer.fit)
        case .zoomFill: zoom(.fill)
        case .zoomActual: zoom(.scale(1), anchor: mouseInView())
        case .zoomSet(let factor):
            zoom(.scale(min(max(factor, Self.minimumZoom), Self.maximumZoom)), anchor: mouseInView())
        case .zoomIn: zoomStep(Self.zoomFactor(config.zoomStep))
        case .zoomOut: zoomStep(1 / Self.zoomFactor(config.zoomStep))
        case .zoomToggle: zoom(renderer.toggledZoom, anchor: mouseInView())
        case .zoomHold:
            // No key is held (a menu, a list of actions): 100 %, and back when run again.
            if zoomHold == nil { beginZoomHold(.toggle, anchor: mouseInView()) } else { endZoomHold() }
        case .zoomFace: zoomToFace()
        case .zoomAFPoint: zoomToAFPoint()
        case .zoomKeep:
            renderer.keepZoom.toggle()
            hud.showToast(renderer.keepZoom ? "Keep zoom: on" : "Keep zoom: off")
            redrawNeighbourInfoIfStale()   // the neighbours open at the zoom kept, or at their fit
        case .raw: switchRAW()
        case .hdr: switchHDR()
        case .pan(let direction): motion.tap(direction)
        case .panEdge(let edge): panToEdge(edge)
        case .panCenter: centerImage()
        case .rotateClockwise: renderer.rotate(clockwise: true); afterGeometryChange()
        case .rotateCounterClockwise: renderer.rotate(clockwise: false); afterGeometryChange()
        case .flipHorizontal: renderer.flip(horizontal: true); renderFrame()
        case .flipVertical: renderer.flip(horizontal: false); renderFrame()
        case .playPause: togglePlayback()
        case .frameNext: stepFrame(1)
        case .framePrevious: stepFrame(-1)
        case .picksOnly: changeFilter("picks")
        case .filter(let criterion): changeFilter(criterion)
        case .imageList: toggleImageList()
        case .grid: openGrid()
        case .metadata: toggleMetadata()
        case .compare(let panes): toggleCompare(panes)
        case .copyPicks(let target): copyPicks(target)
        case .copyFiltered(let target): copyFiltered(target)
        case .trashRejects: removeRejects(to: nil)
        case .moveRejects(let target): removeRejects(to: target)
        case .batch(let scope, let action): runBatch(scope, action)
        case .selectAll, .selectNone, .selectInvert, .selectAgain: select(action)
        case .rename(let template): rename(as: template)
        case .export(let recipe): export(recipe)
        case .saveRotation: saveRotation()
        case .print:
            if let busy = fileActions.busyBatch { return refuse(busy) }
            if let file = pipeline.currentFile, handOut() != nil { printPhotos([file]) }
        case .share: if let url = handOut() { presentSharePicker([url], at: menuPoint) }
        case .sharePicks: sharePicks()
        case .bursts: toggleBurstView()
        case .slideshow: if slideshow != nil { stopSlideshow() } else { startSlideshow() }
        case .syncClock: syncClock()
        case .autoAdvance:
            // A flag of the session, checked as keys are handled: nothing is written, reloaded or rebuilt.
            autoAdvance.toggle()
            hud.showToast(autoAdvance ? "Auto-advance: on" : "Auto-advance: off")
            updateHUD()
        case .background:
            let all = Background.allCases
            let next = all[((all.firstIndex(of: renderer.settings.background) ?? 0) + 1) % all.count]
            renderer.settings.background = next
            renderFrame()
            hud.showToast("Background: \(next.rawValue)")
        case .pixelGrid:
            // A flag of the session, read by the present pass at a zoom of 800 % and beyond (not at fit or fill):
            // nothing is written or rasterised again.
            renderer.settings.pixelGrid.toggle()
            renderFrame()
            hud.showToast(renderer.settings.pixelGrid ? "Pixel grid: on (from 800 %, not at fit or fill)"
                                                      : "Pixel grid: off")
        case .histogram, .clipping, .focusPeaking, .exposureBoost:
            toggleInspection(action)
        case .hud:
            hud.hidesAll = false
            let all = AppConfig.HUDMode.allCases
            hud.mode = all[((all.firstIndex(of: hud.mode) ?? 0) + 1) % all.count]
            updateHUD()
        case .hudHide:
            if hud.hidesAll, hud.mode != .off {
                // To show again: nothing was built while it was hidden (a playing animation's details stopped at the frame
                // it was hidden on, `showFrame`). The photo's line is built for what is on screen first, so that only it
                // shows once its box lands, never an older one meanwhile.
                updateInfo()
                frameHUDRefreshed = Trace.now()
            }
            hud.hidesAll.toggle()
            // Shown again: the steps made while it was hidden drew no neighbour's line ahead, nor a playing animation the
            // details of its next refresh.
            if hud.drawsInfo {
                prepareNeighbourInfo()
                if hud.mode == .full { frameHUDRefresh = prepareFrameHUD() }
            }
        case .help: toggleHelp()
        case .fullscreen:
            if config.fullscreen == .native { toggleNativeFullscreen() } else { toggleInstantFullscreen() }
        case .fullscreenNative: toggleNativeFullscreen()
        case .escape:
            if fileActions.stopBatch() {
                // A batch runs (#124): Esc stops it before its next photo, and does nothing else.
                hud.showToast("Stopping…")
            } else if hud.isHelpVisible {
                setHelp(nil)
            } else if compare != nil {
                leaveCompare()
            } else if instantFullscreen != nil {
                toggleInstantFullscreen()
            } else if window?.styleMask.contains(.fullScreen) == true {
                window?.toggleFullScreen(nil)
            } else if gridOpen {
                openGrid()
            } else {
                window?.performClose(nil)
            }
        case .close:
            // Instant full screen is borderless: without a close button `performClose` only beeps.
            if instantFullscreen != nil { window?.close() } else { window?.performClose(nil) }
        case .quit: NSApp.terminate(nil)
        case .open:
            guard let onOpenPanel else { return }
            let work = fileActions.followed
            work?.begins()
            onOpenPanel { chose in
                if !chose { work?.notes(.dismissed) }
                work?.ends()
            }
        case .importPhotos: onImport?()
        case .undo: handle(fileActions.undo())
        case .redo: handle(fileActions.redo())
        case .config:
            if let onOpenSettings { onOpenSettings() } else { handle(fileActions.openConfigFile()) }
        case .configFile: handle(fileActions.openConfigFile())
        case .reloadConfig:
            // With no file open (FileActions reports it otherwise): the error, or the skipped keys, not a success.
            configStore.load()
            if let error = configStore.lastError { return refuse(error) }
            hud.showToast(configStore.lastWarning.map { "Config reloaded · \($0)" } ?? "Config reloaded")
        case .none: break
        default:
            refuse("\(KeyLabels.title(action)): not available")
            Trace.log("action not implemented: \(action.id)")
        }
    }

    // MARK: Commands of other apps (#134)

    /// How the action performed last ended; a command of another app is told.
    private var ending = FileActionResult.Ending.done

    /// The action cannot run, or failed, and `text` says why; nil: the user said no.
    private func refuse(_ text: String?, seconds: TimeInterval = 1.2) {
        ending = text == nil ? .dismissed : .failed
        if let text { hud.showToast(text, seconds: seconds) }
    }

    /// `action`, with the toast it showed (nil: none) and how it ended.
    private func told(_ action: () -> Void) -> FileActionResult {
        let toast = hud.toastGeneration, outer = ending  // another command's, whose question is open
        ending = .done
        defer { ending = outer }
        action()
        return FileActionResult(toast: hud.toastGeneration == toast ? nil : hud.toastText, ending: ending)
    }

    /// What a key or a command left for later: a zoom until the faces or the AF point are known, a burst step until the
    /// bursts are made, an undo until the last rename is listed (#125), a rename until its sheet is answered. The command
    /// (`work`) is answered once it lands, and that nothing happened when it is dropped.
    private final class Pending {
        let action: Action
        /// The photo to zoom in on.
        let url: URL?
        /// A burst step with Shift in the thumbnail grid: the selection goes along.
        var extends = false
        private var work: FileActions.Work?

        init(_ action: Action, of url: URL? = nil, for work: FileActions.Work?) {
            self.action = action
            self.url = url
            self.work = work
            work?.begins()
        }

        /// It lands now: the work to end after it.
        func lands() -> FileActions.Work? {
            defer { work = nil }
            return work
        }

        static let superseded = "Another action came first: nothing done"

        func drop(_ why: String = superseded) {
            guard let work = lands() else { return }
            work.notes(.failed(why))
            work.ends()
        }

        /// It is the command's whose work is `other`.
        func serves(_ other: FileActions.Work) -> Bool { work === other }
    }

    /// `pending` happens now, in `action`, and its command is told how it went.
    private func land(_ pending: Pending, _ action: () -> Void) {
        guard let work = pending.lands() else { return action() }
        fileActions.follow(work) { work.notes(told(action)) }
        work.ends()
    }

    /// A command that waits for its turn.
    private struct Command {
        /// nil: a list of what `filter` keeps, which changes nothing.
        var action: Action?
        let filter: BrowseFilter?
        /// When it stops waiting.
        let end: Date
        /// `openGeneration` as it came: it is about what was open then.
        let open: Int
        let done: (CommandAnswer) -> Void
        /// The photo on screen when its turn came, once that is known (`seePhoto`); by its present name (`takeRenames`).
        var photo: URL?
        /// The photos selected then, if it is done to these; by their present names too.
        var selected: [URL] = []
        var sawPhoto = false

        /// The app's own actions are about nothing that is open.
        var isAppAction: Bool { action.map(ViewerWindowController.appMenuActions.contains) ?? false }
    }

    /// In the order they came; a look at them is due while there are any (`runCommands`).
    private var commands: [Command] = []
    /// How long a command, or an undo in line (`wait`), waits at most, in seconds: less than the two minutes AppleScript waits
    /// for an answer (tests set it).
    var commandPatience: TimeInterval = 60
    /// No id and no filter is longer, in bytes: a longer text of another app is not looked into.
    static let longestCommand = 4_096

    /// `perform` for another app: `done` gets the toast it showed, once what it left for later has ended.
    func run(_ id: String, done: @escaping (CommandAnswer) -> Void) {
        guard id.utf8.count <= Self.longestCommand else {
            return done(.failed("Unknown action: longer than \(Self.longestCommand) bytes"))
        }
        guard let action = Action(id: id) else {
            return done(.failed("Unknown action \"\(id)\"" + Action.suggestion(for: id)))
        }
        if action != .slideshow { stopSlideshow(toast: nil) }  // as a key does: a shuffled set is in its own order again
        add(action, nil, done)
    }

    /// Why `action` runs for no other app: `exec:`; a print and an import, where a Return typed for the viewer prints in
    /// macOS's panel or imports in Peekaboo's window (every other question a command raises has no key: `FileActions.question`);
    /// and a folder or an app that the config does not name, where Peekaboo would bring photos that only it may read. What the
    /// config names is the user's choice, and so is `ask`; but the folder of a slot with a relative path is next to a photo,
    /// on the path the other app opened that by, and `last` may be such a one. Never whether a name looks like a path or an app
    /// is there.
    private func refusal(of action: Action) -> String? {
        var each = action
        if case .batch(_, let batched) = action { each = batched }
        let named: String
        switch each {
        case .exec: return "exec: does not run for another app: run the command yourself"
        case .print: return "\(action.id) does not run for another app: press its key, as Return prints in the panel it opens"
        case .export(nil):
            return "\(action.id) does not run for another app, as it asks in a sheet: say what to make and a slot to put it in, as in "
                + "\(action.id):size=2048 to=web"
        case .importPhotos: return "\(action.id) does not run for another app: press its key, as Return imports in the window it opens"
        case .openWith(let app):
            guard config.apps[app] == nil else { return nil }
            named = "an app under [apps]"
        default:
            guard let target = each.target, target != "ask" else { return nil }
            if target != "last", let slot = config.slots[target], !FileOperations.isRelative(slot: slot) { return nil }
            named = "a folder by its full path under [slots]"
        }
        return "\(action.id) does not run for another app: name \(named) in config.toml"
    }

    /// The photos browsed, or those `criteria` keep, in their order, whatever filter the window has on.
    func list(_ criteria: String?, done: @escaping (CommandAnswer) -> Void) {
        guard criteria?.utf8.count ?? 0 <= Self.longestCommand else {
            return done(.failed("Unknown filter: longer than \(Self.longestCommand) bytes"))
        }
        let filter = criteria.flatMap(BrowseFilter.init(criteria:))
        if let criteria, filter == nil {
            return done(.failed("Unknown filter \"\(criteria)\": use picks, unflagged, rejects, no_rejects, "
                                + "rating:1 … rating:5, unrated, label:<colour>, joined by commas"))
        }
        add(nil, filter, done)
    }

    private func photos(_ filter: BrowseFilter?) -> CommandAnswer {
        guard !isClosed, refusedListing == nil, !browsingSet.isEmpty else { return .failed(nothingOpen) }
        if let missingPhotos { return .failed(missingPhotos) }
        guard let filter else { return .files(browsingSet.map(\.url)) }
        guard config.ratingStorage == .finderTags else {
            return .failed("Picks and filters are off ([rating] storage = \"none\")")
        }
        return .files(browsing(filter).map(\.url))
    }

    /// Why the set browsed is only a part of what was opened: a folder that does not list, or a tree past its bounds.
    private var missingPhotos: String? {
        if case .set(let set) = browseSource, !set.refused.isEmpty { return setRefusal }
        return treeBound
    }

    /// Why there is no photo on screen.
    private var nothingOpen: String { refusedListing ?? missingPhotos ?? "No image is open" }

    /// Why nothing can be done with the pixels of `file`, on screen.
    private func whyNotShown(_ file: ImageFile) -> String {
        failureReason(for: file).map { "Cannot open “\(file.name)”: \($0)" }
            ?? "Still opening “\(file.name)”: try again in a moment"
    }

    private func add(_ action: Action?, _ filter: BrowseFilter?, _ done: @escaping (CommandAnswer) -> Void) {
        commands.append(Command(action: action, filter: filter, end: Date(timeIntervalSinceNow: commandPatience),
                                open: openGeneration, done: done))
        guard commands.count == 1 else { return }
        seePhoto()
        runCommands(in: 0)
    }

    /// The first command's turn has come: the photo on screen now is the one it is about. Later while a listing or a burst
    /// step is still to bring one, which the command waits for (`missing`).
    private func seePhoto() {
        guard commands.first?.sawPhoto == false, !listingPending, pendingBurstStep == nil else { return }
        commands[0].photo = pipeline.currentFile?.url
        commands[0].selected = selected(for: commands[0].action)
        commands[0].sawPhoto = true
    }

    /// The photos that `action` would be done to as those selected in the grid, now (`scoped`).
    private func selected(for action: Action?) -> [URL] {
        guard let action, case .batch(.selected, _) = scoped(action) else { return [] }
        return selectedPhotos().map(\.url)
    }

    /// The next look at the commands. A timer, not the main queue, which stands still while a question an action asks is
    /// open: a command that comes then is answered.
    private func runCommands(in seconds: TimeInterval) {
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.runCommand() }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Run the first command, once nothing is `missing` for it: until then it is looked at every 20 ms, and those after it
    /// wait too. Past `commandPatience` it is refused with what it still waits for: nothing runs on less. It means what was
    /// open when it came and the photo on screen when its turn did: when the user has gone on meanwhile, nothing happens.
    /// The names it gives are looked up in the turn it runs in, by `refusal(of:)` and then by the action: the same config.
    private func runCommand() {
        seePhoto()
        guard var command = commands.first else { return }
        // In the grid with photos selected it means what its key would, and is held to the rules of that.
        if let action = command.action { command.action = scoped(action) }
        if command.action == nil, slideshow?.shuffled != nil { stopSlideshow(toast: nil) }  // the set is in another order
        var refusal: String?
        if let why = command.action.flatMap({ self.refusal(of: $0) }) {
            refusal = why
        } else if command.action != nil, isAsking {
            refusal = "Peekaboo is asking something: answer it first"
        } else if !command.isAppAction, command.open != openGeneration {
            refusal = "A folder was opened first: nothing done"
        } else if let action = command.action, isAboutPhoto(action), command.sawPhoto,
                  command.photo != pipeline.currentFile?.url {
            refusal = "Another photo came on screen first: nothing done"
        } else if let missing = missing(for: command) {
            guard Date() >= command.end else { return runCommands(in: 0.02) }
            refusal = missing
        } else if command.sawPhoto, !Self.areSame(command.selected, selected(for: command.action)) {
            refusal = "Other photos were selected first: nothing done"
        }
        commands.removeFirst()
        if !commands.isEmpty { runCommands(in: 0) }  // first: this one may ask, and they are answered meanwhile
        if let refusal {
            command.done(.failed(refusal))
        } else if let action = command.action {
            answer(action, command.done)
        } else {
            command.done(photos(command.filter))
        }
        seePhoto()  // the next one's, which this one may have brought
    }

    /// An alert, a sheet or the open panel waits for the user.
    private var isAsking: Bool {
        NSApp.modalWindow != nil || window?.attachedSheet != nil || grid?.window?.attachedSheet != nil || isOpenPanelUp()
    }

    /// What `command` needs and is not there yet, as its refusal says it; nil: it finds what a user who waits would. An
    /// open menu, which is about the photo on screen, holds every action. The app's own need nothing else, and in a closed
    /// window nothing more comes. All others need the folder listed, the photo on screen shown, and a zoom, a burst step or
    /// a rescan on its way done; those not about that photo's file alone, the subfolders and the tags too, and some what
    /// the metadata sweep reads. A rescan is held until a batch has moved its photos: an action does not wait for that, a
    /// list does, or it would have a part of them. What goes by the names of files waits for those on their way (#125): of a
    /// rename that runs or is not listed yet, of an undo that waits. What takes photos waits while any
    /// photo awaits its folder's listing (`outdatedPhotos`), as it may be about that one. An undo or redo itself waits for a
    /// rename, or for the photo it would bring back, in that line, where what the user does next drops it.
    private func missing(for command: Command) -> String? {
        let action = command.action
        if action != nil, let mode = RunLoop.current.currentMode, mode != .default {
            return "A menu of Peekaboo is open: close it first"
        }
        guard !command.isAppAction, !isClosed else { return nil }
        let isFileAction = action.map(isAboutFile) ?? false
        let joinsUndos = action.map { ($0 == .undo || $0 == .redo) && whatHolds($0) != nil } ?? false
        let isRescanHeld = treeListing != nil || holdsRescans || slideshow?.shuffled != nil
        let what: String
        if listingPending || treeListing != nil && !isFileAction {
            what = "the folder"
        } else if pendingZoom != nil || pipeline.currentFile.map(isShowing) == false {
            what = "the photo"
        } else if picks.isReading, !isFileAction {
            what = "the \(spansFolders ? "folders'" : "folder's") tags"
        } else if !joinsUndos, action.map(goesByNames) ?? true, let names = oldNames ?? fileActions.busyRename {
            return names
        } else if !outdatedPhotos.isEmpty, action.map(takesPhotos) == true {
            return stillReading
        } else if !joinsUndos, isRescanHeld ? action == nil : rescanInFlight || rescanQueued {
            what = "the folder"
        } else if pendingBurstStep != nil || !browsingSet.isEmpty && needsMetadata(command) && !isMetadataTaken {
            what = "the photos' ratings and capture times"
        } else {
            return nil
        }
        return "Still reading \(what): try again in a moment"
    }

    /// The metadata sweep has been through the set as it is, and what the viewer makes of it is there: the ratings among
    /// the marks, the bursts. (The rescan that puts the set in capture order is on its way from the same turn on.)
    private var isMetadataTaken: Bool {
        !sweepIsDue && pipeline.isMetadataComplete && ratingsCompared == 0 && !makingBursts
    }

    /// `command` would do half its work, or go to a wrong photo, before the metadata sweep has read every photo: a list in
    /// capture order, a filter by the ratings in the files (`[rating] xmp`) and what runs on its photos, a burst step. The
    /// keys do what they can and say `so far`; a script cannot see that. A step in capture order goes to the photo the
    /// window has next, as its key does, and a batch of the picks has the same photos in any order, but a rename numbers
    /// them in it, and so does an export whose names count them.
    private func needsMetadata(_ command: Command) -> Bool {
        let kept: BrowseFilter?
        switch command.action.map(scoped) {
        case nil:
            if sortsByCapture { return true }
            kept = command.filter
        case .nextBurst?, .previousBurst?: return true
        case .filter("same")?: kept = filter
        case .filter(let criterion)?: kept = (filter ?? BrowseFilter()).toggling(criterion)
        case .picksOnly?: kept = (filter ?? BrowseFilter()).toggling("picks")
        case .batch(_, .rename)? where sortsByCapture: return true
        case .batch(_, .export(let recipe?))? where sortsByCapture && (try? ExportRecipe(recipe))?.numbers == true: return true
        case .copyFiltered?, .batch(.filtered, _)?: kept = filter
        default: return false
        }
        return kept?.rating != nil && config.ratingXMP
    }

    /// `action` changes how the photo on screen shows, not its file.
    private static func isAboutPixels(_ action: Action) -> Bool {
        switch action {
        case .zoomKeep: return false
        case .rotateClockwise, .rotateCounterClockwise, .flipHorizontal, .flipVertical, .raw, .hdr, .playPause,
             .frameNext, .framePrevious:
            return true
        default: return ["zoom", "pan"].contains(action.namespace)
        }
    }

    /// `action` is about the photo on screen, its file or its pixels, not about the folder, the window or the app.
    private func isAboutPhoto(_ action: Action) -> Bool {
        switch action {
        case .undo, .redo, .configFile, .reloadConfig, .makeDefault: return false
        case .share, .syncClock, .filter("same"): return true
        default: return Self.isAboutPixels(action) || isAboutFile(action)
        }
    }

    /// `action` is about the file of the photo on screen, or an undo: nothing of the photos around it.
    private func isAboutFile(_ action: Action) -> Bool {
        switch action {
        case .rename, .export, .saveRotation: return true  // the viewer's own
        default: return fileActions.handles(action)
        }
    }

    /// `action` takes files by their names, hands them out, or changes them.
    private func goesByNames(_ action: Action) -> Bool {
        action == .undo || action == .redo || action == .slideshow || takesPhotos(action)
    }

    /// `action` is about the photo on screen as a file, or about many.
    private func takesPhotos(_ action: Action) -> Bool { ["file", "meta", "batch"].contains(action.namespace) }

    /// Run `action`, for which nothing is `missing`, and tell its command how it ended (`runCommand` alone calls this).
    private func answer(_ action: Action, _ done: @escaping (CommandAnswer) -> Void) {
        if action == .quit {
            done(.text(""))  // now: later there is nobody left to answer
            return perform(.quit)
        }
        // A closed window keeps its photo (the Dock brings it back): nothing happens to a photo nobody sees.
        let isOpen = !isClosed && pipeline.currentFile != nil
        var runs = canPerform(action, plainKeyEquivalent: false, keyWindow: nil)
        switch action {
        case .filter("none"), .copyFiltered, .batch(.filtered, _): runs = isOpen  // these say that no filter is on
        default: break
        }
        guard runs, !isClosed || Self.appMenuActions.contains(action) else {
            return done(.failed(isOpen ? "\(KeyLabels.title(action)): not available now" : nothingOpen))
        }
        if let file = pipeline.currentFile, Self.isAboutPixels(action), renderer.image == nil {
            return done(.failed(whyNotShown(file)))
        }
        var now = FileActionResult()
        let work = fileActions.follow { now = told { run([action]) } }
        if pendingZoom?.serves(work) == true {
            // It may wait for a file that never answers (a share that went away).
            DispatchQueue.main.asyncAfter(deadline: .now() + commandPatience) { [weak self] in
                guard let self, let pendingZoom, pendingZoom.serves(work) else { return }
                pendingZoom.drop("Still reading the photo: try again in a moment")
                self.pendingZoom = nil
            }
        }
        work.whenEnded {
            let last = now.ending == .done ? work.result ?? now : now
            let says = last.toast ?? now.toast ?? ""
            done(last.ending == .dismissed ? .cancelled : last.ending.isError ? .failed(says) : .text(says))
        }
    }

    private func toggleHelp() {
        setHelp(hud.isHelpVisible ? nil : KeyLabels.helpSections(config.keymap))
    }

    private func setHelp(_ sections: [(title: String, lines: [(keys: String, title: String)])]?) {
        hud.setHelp(sections)
        voiceOver?.sceneMayHaveChanged()
    }

    /// A move or a copy puts photos into `folder` (`made`: it made the folder, or the folder panel did): the folders of
    /// such destinations are left out of a tree from now on (#120), so that a photo moved there leaves the set, as it
    /// leaves one folder, and copies never join it (copying the picks would double them). That is a folder made for
    /// them, anywhere (a folder opened later this session leaves it out too), and one inside the tree browsed that holds
    /// none of its photos, nor do its subfolders (an empty `Selects`, a folder made in the panel); one that holds some is
    /// a folder of the set, where a moved photo stays. While the tree is still listing (copying the picks waits for it),
    /// only a folder made is: the listing may bring photos of any other. A lookup and two binary searches (a merged set,
    /// #205: a walk to the first photo it holds).
    private func noteDestination(_ folder: URL, made: Bool) {
        guard !made else { return madeFolders.add(folder.path) }
        guard case .set(let set) = browseSource, let tree = set.tree, treeListing == nil else { return }
        let path = folder.standardizedFileURL.path
        let inside = tree.allRootPaths.contains { root in
            path.range(of: (root.hasSuffix("/") ? root : root + "/"), options: [.anchored, .caseInsensitive]) != nil
        }
        guard inside else { return }
        if let k = set.folderItem(atPath: path) ?? set.folderItem(atPath: folder.path),
           set.holdsImages(under: k, in: browsingSet) { return }
        madeFolders.add(path)
        Trace.log("tree: \(folder.lastPathComponent) holds none of its photos, left out as a destination")
    }

    /// Update the browsing set after a file action, or (`late`) when its work in the background ended, or tells how far it is.
    private func handle(_ result: FileActionResult, late: Bool = false) {
        if !late, result.ending != .done { ending = result.ending }
        if !late { comparisonOver = nil }  // another action: what it says when it is done is not about that
        // A result that lands during a shuffled slideshow (an action started just before it) changes the set in its
        // own order.
        if slideshow?.shuffled != nil, result.outcome != .unchanged { stopSlideshow() }
        let isListing = listingPending || treeListing != nil
        if let changed = result.changed {
            // A listing under way may have read the folders before this was done (#217): the open's asks as it lands
            // (`landed`), a later one is stale.
            if isListing { changedWhileListing.append(changed) } else { listingEpoch &+= 1 }
        }
        // The folders a move or a copy put its files into (#120): left out of a tree when they are destinations.
        for destination in result.destinations { noteDestination(destination.folder, made: destination.made) }
        var toast = result.toast
        let picksBefore = picks.count
        switch result.outcome {
        case .removed(let file):
            let left = nothingLeft
            if isListing { takenWhileListing.append(file) }
            if remove(file), let text = toast { toast = text + " · " + left }
        case .removedAll(let files):
            let left = nothingLeft
            if isListing { takenWhileListing += files }
            if removeAll(files), let text = toast { toast = text + " · " + left }
        case .batchEnded(let inPlace):
            // The rescans it held go on, and the folder is listed again: what the batch left in place or put back shows,
            // and the new neighbours of the photo on screen are prefetched (`listingEndsBatch`). A set of several also
            // looks at the files among them it opened on their own (#91), which no folder listing shows.
            if !inPlace.isEmpty, case .set(let set) = browseSource, set.hasFileItems { setFilesBack.append(inPlace) }
            if !takenWhileListing.isEmpty {
                let back = Set(inPlace)
                takenWhileListing.removeAll { back.contains($0.url) }
            }
            listingEndsBatch = true
            rescanQueued = false
            rescanFolder()
        case .marked(let names):
            if picksToRead.isEmpty { picksToRead = names } else { picksToRead.formUnion(names) }
            marksDue = true
            // The tags read before are not theirs any more; the lines on screen stay as they are until they are read again.
            trimTagCache()
            tags = [:]
            if !isListing { readPicks() }  // else the open's listing does
        case .renamed(let renames):
            // The folder is listed again: the photos show under their new names, the photo on screen stays.
            followRenames(renames)
            listingEndsBatch = renames.count > 1
            if renames.count == 1, case .set(let set) = browseSource,
               let folder = set.folderItem(atPath: renames.files[0].from.deletingLastPathComponent().path) {
                setRescans.insert(folder)  // one photo's: its folder alone, listed below (`resumeHeldRescans`)
            } else {
                rescanQueued = false
                rescanFolder()
            }
        case .turned(let turned):
            take(turned)
        case .restored(let file):
            restore(file)
            takenWhileListing.removeAll { $0 == file }
            // One that could not go: its folder has no event to list it again for, and a redo does not know what goes with it.
            if listingPending {
                restoredWhileListing.append(file)
                if result.failed, isInBrowsingSet(file) { outdated.insert(0) }  // (a set's first folder shows, say)
            } else if result.failed, let changed = result.changed {
                let photos = PhotosOnTheWay { [PhotosOnTheWay.Photo(file, to: nil)] }
                listAgain(folders(of: [changed]), for: ListedHalfway(photos: photos, folders: changed))
            }
        case .changed(let file, let marks):
            // The undo stack outlives a folder: an undo can reach a photo of the folder browsed before, whose tags are
            // not this set's.
            guard isBrowsed(file) else { break }
            let photo = listed(file)
            // Of the RAW of a pair they are not the pair's, which has its JPEG's.
            if let marks, config.ratingStorage == .finderTags, photo.name.lowercased() == file.name.lowercased() {
                setMarks(photo, marks)
            }
            loadTags(for: photo, force: true)
            updateHUD()
        case .unchanged:
            break
        }
        if let photos = result.listedHalfway, !isListing, let changed = result.changed {
            listAgain(folders(of: [changed]), for: ListedHalfway(photos: photos, folders: changed))
        }
        // What was not done to a photo that is selected may be as its file is another than the one listed, which nothing told of
        // (it was written in place, far from the photo on screen): the folder is listed again, and it is not selected any more.
        if late, result.ending != .done, !pipeline.selection.isEmpty { rescanFolder() }
        resumeHeldRescans()
        // The cull can stop here: say so when this action brought the picks to the target, from either side.
        let target = config.cullTarget
        if target > 0, picksKnown, picksBefore != target, picks.count == target, let text = toast {
            toast = text + " · Target reached: \(target) \(target == 1 ? "pick" : "picks")"
        }
        guard var toast else { return }
        var seconds = result.toastSeconds ?? 1.2
        if late, let over = comparisonOver {
            if Trace.now() < over.until { (toast, seconds) = ("\(toast) · Compare: off, \(over.why)", max(seconds, 2.5)) }
            if result.progress == nil { comparisonOver = nil }
        }
        switch result.progress {
        case .start?:
            progressToast = hud.showToast(toast)
        case .update?:
            // Only while the progress toast is still the one on screen: another toast, or a move to another photo, ends
            // them, so they never cover what the user did meanwhile.
            guard let shown = progressToast, hud.isShowingToast(shown) else { return }
            progressToast = hud.showToast(toast, isProgress: true)
        case nil:
            let shown = hud.showToast(toast, seconds: seconds)
            if case .marked = result.outcome { marksToast = (shown, toast, seconds) }
        }
    }

    /// How a summary ends that took the last photo the filter kept.
    private var nothingLeft: String { filter == .picks ? "no picks left" : "nothing left in \(filterName)" }

    /// The rescans a photo moving with its companions held (#107: `FileActions.isChangingFolders`), once it is done: the
    /// folder, or the folders of the set its changes named. A batch's end lists them all instead (`.batchEnded`).
    private func resumeHeldRescans() {
        // A rename that renamed nothing: no listing with new names follows for the metadata sweep to wait for.
        if renamesFiles, landedRenames.isEmpty, !fileActions.isChangingFolders { renamesFiles = false }
        guard !holdsRescans, treeListing == nil, slideshow?.shuffled == nil else { return }
        if rescanQueued {
            rescanQueued = false
            rescanFolder()
        } else if case .set = browseSource,
                  setReorders || !setRescans.isEmpty || treeChanges.map({ !$0.isEmpty }) ?? true {
            rescanSet([])
        }
    }

    /// A file action took `file` out of the browsing set (trash, a move, delete). Returns true when that emptied the
    /// filtered set, which then ends on the photo that took the last one's place. One that waits for the marks waits on, with that
    /// photo: which ones it keeps is not known yet.
    private func remove(_ file: ImageFile) -> Bool {
        var indexInAll: Int?
        if filter != nil, let k = allFiles.firstIndex(of: file) {
            allFiles.remove(at: k)
            indexInAll = k
        }
        var files = pipeline.files
        let index = files.firstIndex(of: file)
        guard index != nil || indexInAll != nil else { return false }
        listingEpoch &+= 1
        if file == unlistedFile { unlistedFile = nil }
        tags[file.url] = nil
        tagSummaries[file.url] = nil
        // A tag read in flight must not bring its tags, or its pick, back; and if the file comes back (Finder, Put
        // Back), its tags are read again.
        tagReadSerials[file.url] = nil
        // No row shows it any more: the image list's flags need no new look-up (`picksRevision`).
        picks.remove(file)
        picksForgotten.insert(file.url)
        guard let i = index else {
            updateHUD()  // a photo the filter leaves out: only the counters change
            return false
        }
        files.remove(at: i)
        if files.isEmpty {
            if filter != nil, !allFiles.isEmpty {
                let all = allFiles, next = indexAfterRemoving(at: indexInAll ?? 0, count: all.count), ends = !filterAwaitsMarks
                if ends { (filter, filterName, allFiles) = (nil, "", []) }
                beginNavigation()
                pipeline.setFiles(ends ? all : [all[next]], index: ends ? next : 0, keepingDirection: true)
                presentCurrent()
                updateHUD()
                return ends
            }
            showEmpty(currentFolder)
            return false
        }
        // The file on screen went: show its neighbour in the direction of travel. Another one (a redo, a background move
        // that finished late): stay on the image being viewed.
        let current = pipeline.index
        var next = current > i ? current - 1 : current
        if current == i {
            beginNavigation()
            next = nextStaying().map { $0 > i ? $0 - 1 : $0 } ?? indexAfterRemoving(at: i, count: files.count)
        }
        setFiles(files, index: next, change: .removed(i))
        presentCurrent()
        updateHUD()
        return false
    }

    /// Where browsing goes on after the photo on screen, at `i`, left a set that holds `count` files now (#102): the
    /// photo before it while the user browses backwards, else the one after it (which took its place); the other one at
    /// an end of the set. Either is prefetched: the scheduler orders the neighbours by when the user reaches them.
    private func indexAfterRemoving(at i: Int, count: Int) -> Int {
        pipeline.navigation.direction < 0 ? max(i - 1, 0) : min(i, count - 1)
    }

    /// Where browsing goes on when the photo on screen leaves the set, with those `leaves` names, if the photo beside it is not
    /// one that a step goes to: in the burst view of a merged set (#205) within its burst, since the photos around it are other
    /// cameras' (`Bursts.next`; its place in the set as it is before they left); in compare mode in the pane beside it, there and
    /// where the photos selected are compared (#115). Nil anywhere else, and when none stays.
    private func nextStaying(leaves: (Int) -> Bool = { _ in false }) -> Int? {
        guard burstView || pipeline.subset != nil else { return nil }
        let backward = pipeline.navigation.direction < 0
        if let compare, isMerged || pipeline.subset != nil {
            return paneOrder(compare, showing: pipeline.index).next(from: pipeline.index, backward: backward, leaves: leaves)
        }
        guard let bursts = burstsAsMade, bursts.isInterleaved else { return nil }
        return bursts.next(from: pipeline.index, backward: backward, leaves: leaves)
    }

    /// `nextStaying` when a listing comes without the photo on screen, which another app took away: where the photo that takes
    /// over is in `files`, the set to come (with the names of `renames`, #125). Nil where the photo in its place does.
    private func nextStaying(in files: [ImageFile], _ renames: [URL: URL]) -> Int? {
        guard burstView && isMerged || pipeline.subset != nil, pipeline.files.indices.contains(pipeline.index) else { return nil }
        func place(_ i: Int) -> Int? {
            let file = pipeline.files[i].following(renames)
            return files.firstIndex { $0.name == file.name && $0.url == file.url }
        }
        // The photo beside it is there nearly always: a pass over the names. Where the first few went too (a card's whole
        // folder), the listing is hashed once.
        var looks = 0
        lazy var listed = NamedFiles(files)
        return nextStaying(leaves: { i in
            looks += 1
            return looks > 3 ? !listed.contains(pipeline.files[i].following(renames)) : place(i) == nil
        }).flatMap(place)
    }

    /// A batch takes `gone` out of the browsing set as it begins (every reject trashed or moved, the redo of such a
    /// batch): one pass over the set and one `setFiles`, where a file at a time costs a pass and a `setFiles` each
    /// (`remove`: 4,000 rejects of 5,000 photos, seconds of the main thread). The photo on screen, when it goes, gives way
    /// to its neighbour in the direction of travel; when it stays, its new neighbours are prefetched as after a key press.
    /// A filtered set left with nothing the filter keeps (but the photo on screen it began on, at most) ends, on the photo
    /// on screen or the one that takes its place. The counts drop them at once, and a file that comes back is read again.
    /// What the batch leaves in place comes back with the listing at its end (`.batchEnded`). Returns true when it emptied
    /// the filtered set.
    @discardableResult
    private func removeAll(_ gone: [ImageFile]) -> Bool {
        guard !gone.isEmpty else { return false }
        let started = Trace.now()
        let leaving = NamedFiles(gone)
        let files = pipeline.files
        let current = pipeline.index
        var kept: [ImageFile] = []
        kept.reserveCapacity(files.count)
        // The set's own entries of the files that leave: the marks are kept with their URLs, which compare as the same
        // objects (a redo's placeholders compare by value, three times each in `PickSet.set`).
        var left: [ImageFile] = []
        left.reserveCapacity(gone.count)
        var currentLeaves = false
        // Where the photo on screen is among those kept (the first one after it, when it leaves).
        var place = 0
        // Where each photo is among those kept, -1 for one that leaves.
        var places: [Int] = []
        places.reserveCapacity(files.count)
        for (i, file) in files.enumerated() {
            if leaving.contains(file) {
                if i == current { currentLeaves = true }
                if filter == nil { left.append(file) }
                places.append(-1)
            } else {
                if i < current { place += 1 }
                places.append(kept.count)
                kept.append(file)
            }
        }
        var all = allFiles
        var placeInAll = 0
        if filter != nil {
            let shown = pipeline.currentFile
            var reached = false
            all.removeAll { file in
                if !reached, file.name == shown?.name, file == shown { reached = true }
                let leaves = leaving.contains(file)
                if leaves { left.append(file) } else if !reached { placeInAll += 1 }
                return leaves
            }
        }
        guard !left.isEmpty else { return false }
        listingEpoch &+= 1
        if let unlisted = unlistedFile, leaving.contains(unlisted) { unlistedFile = nil }
        // Their marks leave the counts; one that comes back (Put Back, an undo) is read again (`picksForgottenBatches`:
        // the folder's read hashes their URLs, off the main thread). A tag read in flight must not bring its tags, or its
        // marks, back.
        for file in left { picks.remove(file) }
        picksForgottenBatches.append(leaving)
        for url in Array(tagReadSerials.keys) where leaving.contains(url) { tagReadSerials[url] = nil }
        var emptied = false
        if filter != nil {
            Retired.release(allFiles)
            allFiles = all
        }
        // The filtered set held only photos that left, or keeps but the photo on screen, which it began on and no longer
        // matches (it stays until the user moves on): every photo again, at the photo on screen or at its place.
        let filterEnds = filter != nil && !all.isEmpty
            && (kept.isEmpty || (kept.count == 1 && kept.count < files.count && !currentLeaves && !matches(kept[0])))
        if filterEnds {
            filter = nil
            filterName = ""
            allFiles = []
            if currentLeaves { beginNavigation() }
            pipeline.setFiles(all, index: currentLeaves ? indexAfterRemoving(at: placeInAll, count: all.count) : placeInAll,
                              keepingDirection: true)
            if !currentLeaves { prepareNewNeighbours() }
            presentCurrent()
            updateHUD()
            emptied = true
        } else if kept.isEmpty {
            showEmpty(currentFolder)
        } else if kept.count < files.count {
            if currentLeaves { beginNavigation() }
            let next = currentLeaves
                ? nextStaying { places[$0] < 0 }.map { places[$0] } ?? indexAfterRemoving(at: place, count: kept.count) : place
            pipeline.setFiles(kept, index: next, keepingDirection: true)
            if !currentLeaves { prepareNewNeighbours() }
            presentCurrent()
            updateHUD()
        } else {
            updateHUD()  // photos the filter leaves out: only the counters change
        }
        // The tags read for the files that left go with the others' but the photo on screen's and its neighbours'
        // (`trimTagCache`: a few lookups, where looking up every cached file cost ~1 ms); a photo shown later is read
        // again, one `getxattr` off the main thread.
        if !tags.isEmpty { trimTagCache() }
        // The replaced set and the list are possibly the last references to thousands of entries.
        Retired.release(files, left)
        Trace.log(String(format: "batch: %d of %d files left the set, main thread %.2f ms", files.count - kept.count,
                         files.count, Trace.ms(since: started)))
        return emptied
    }

    /// An undo (or a move that failed) brought `file` back: it shows again.
    private func restore(_ file: ImageFile) {
        // Back where it was, but only into the set it belongs to: an undo after opening another folder (or a
        // background move failing after the user moved on) must not inject a file of another folder. Nor a sidecar, which an
        // undo of its own puts back when a card was pulled in the photo's (#216).
        guard isInBrowsingSet(file), file.url.pathExtension.lowercased() != "xmp" else { return }
        if filter != nil { mergeViewIntoAllFiles() }
        var files = browsingSet
        listingEpoch &+= 1
        let inserted = !files.contains(file)
        if inserted {
            if case .set(let set) = browseSource, let i = set.insertionIndex(for: file, in: files) {
                files.insert(file, at: i)  // among its folder's files, or at its own place in the set
            } else {
                files.append(file)
                files = FolderScanner.order.sort(files)
            }
        }
        hud.setMessage(nil)
        beginNavigation()
        if let filter {
            // With a filter on it shows as the photo on screen (in the filtered set once its tags are read: they travel
            // with the file); the photo on screen before is left behind if the filter no longer kept it.
            Retired.release(allFiles)
            allFiles = files
            let set = picks.subset(of: files, by: filter, keeping: file)
            pipeline.setFiles(set.files, index: set.kept ?? 0, keepingDirection: true)
        } else {
            let index = files.firstIndex(of: file) ?? pipeline.index
            setFiles(files, index: index, change: inserted ? .inserted(index) : .same)
        }
        // What was known of it went when it left. The folder's tags are read again (of the other photos only what changed),
        // then the rating its file carries (#108). A folder still being listed is read once it is.
        if inserted, !listingPending, treeListing == nil { readPicks() }
        presentCurrent()
        updateHUD()
    }

    private var currentFolder: URL? {
        if case .folder(let url) = browseSource { return url }
        return nil
    }

    /// `url` is a file of the folder being browsed.
    private func isInBrowsedFolder(_ url: URL) -> Bool {
        guard let folder = currentFolder, !url.hasDirectoryPath else { return false }
        return url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
    }

    /// `file` belongs to what is browsed: a file of its folder, or of a folder or file of the set opened.
    private func isInBrowsingSet(_ file: ImageFile) -> Bool {
        if case .set(let set) = browseSource { return set.item(of: file.url) != nil }
        return isInBrowsedFolder(file.url)
    }

    /// `file` is one of the files browsed now: a file of the folder browsed (its path says so), or of the set opened.
    private func isBrowsed(_ file: ImageFile) -> Bool {
        switch browseSource {
        case .folder: return isInBrowsedFolder(file.url)
        case .set(let set): return set.item(of: file.url) != nil
        case .none: return false
        }
    }

    /// `file` is one of the files browsed, or being opened: until the first of them shows, the photo of the set before is still
    /// on screen, whose marks are not to be counted here.
    private func isOfThisOpen(_ file: ImageFile) -> Bool {
        if listingPending, case .set = browseSource { return setShown }  // (what is in the set is not known yet)
        return isBrowsed(file)
    }

    // MARK: Animation

    /// Decoded frames an animation keeps: all of them when they fit (later loops decode nothing), else a window ahead.
    private var animationBudget: Int { min(pipeline.config.screenBudget / 8, 256 << 20) }

    /// `file` shows its first pixels: play it if it is an animation, once a skim past it is over and while the window is
    /// visible (`visibilityChanged` starts it later), on an exact tier (an early rendition's exact decode shows, and
    /// starts it, next). `asked`: a play / step action, which starts it in any case.
    private func startAnimationIfNeeded(_ file: ImageFile, asked: Bool = false) {
        guard player == nil, compare == nil, file == pipeline.currentFile, let info = pipeline.info(for: file), info.isAnimated,
              AnimationPlayer.fits(info, budgetBytes: animationBudget) else { return }
        startAnimationWork?.cancel()
        startAnimationWork = nil
        guard asked || (isWindowVisible && !shownApproximate) else { return }
        if !asked, pipeline.isSkimming {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isShowing(file) else { return }
                self.startAnimationIfNeeded(file)
            }
            startAnimationWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(pipeline.config.tuning.skimIntervalMs) + 2),
                                          execute: work)
            return
        }
        let player = AnimationPlayer(url: file.url, info: info, device: pipeline.pool.device, budgetBytes: animationBudget)
        player.onFrameDecoded = { [weak self, weak player] i in
            guard let self, let player, player === self.player else { return }
            if player.isPlaying {
                self.animationClock.schedule(player.deadline)   // the first frame also brings the timing
                // With the timing known, full mode's details of the frame it shows next are drawn ahead.
                if self.frameHUDRefresh == nil, self.hud.mode == .full { self.frameHUDRefresh = self.prepareFrameHUD() }
            } else if i == player.index, self.shownFrame != i, let frame = player.frame(i) {
                self.showFrame(frame, index: i, playing: false)   // the frame a step asked for
            }
        }
        player.onFailed = { [weak self, weak player] _ in
            guard let self, let player, player === self.player else { return }
            self.animationStateChanged()
        }
        self.player = player
        shownFrame = nil
        frameShownAt = Trace.now()   // its first frame, the still, is on screen
        player.start(at: CACurrentMediaTime())
        animationStateChanged()
        Trace.log("animation \(file.name): \(info.frameCount) frames, \(player.keepsAllFrames ? "every frame kept" : "a window kept")")
    }

    private func stopAnimation() {
        startAnimationWork?.cancel()
        startAnimationWork = nil
        guard let player else { return }
        player.stop()
        self.player = nil
        // A frame of the player is on screen: the pipeline's still replaces it on the next present.
        if shownFrame != nil {
            shownTier = nil
            shownApproximate = false
        }
        shownFrame = nil
        frameHUDRefresh = nil
        pausedWhileHidden = false
        animationClock.schedule(nil)
        renderer.isAnimating = false
    }

    /// Playing, paused or finished: pace the clock, present vsync-aligned while playing, refine the frame on screen to
    /// full quality when it stops, refresh the HUD.
    private func animationStateChanged() {
        guard let player else { return }
        renderer.isAnimating = player.isPlaying
        animationClock.schedule(player.isPlaying ? player.deadline : nil)
        if !player.isPlaying, let i = shownFrame, let frame = player.frame(i) {
            renderer.setFrame(frame, playing: false)
            setNeedsRender()
        }
        updateHUD()
        // Playing on: full mode's details of the frame it refreshes next are drawn ahead (nil: the next frame refreshes).
        frameHUDRefresh = hud.mode == .full ? prepareFrameHUD() : nil
    }

    private func animationTick(target: CFTimeInterval, period: CFTimeInterval) {
        guard let player else {
            animationClock.schedule(nil)
            return
        }
        if let frame = player.advance(to: target, tolerance: period / 2) {
            showFrame(frame, index: player.index, playing: true)
        }
        if player.isPlaying { animationClock.schedule(player.deadline) } else { animationStateChanged() }
    }

    private func showFrame(_ frame: DecodedImage, index: Int, playing: Bool) {
        renderer.setFrame(frame, playing: playing)
        // Frames are exact: an early rendition shown before must not outlive them (neighbours would stay unprepared, and
        // its exact tier would replace the frame).
        shownTier = .full
        shownApproximate = false
        shownFrame = index
        let now = Trace.now()
        framePace = now &- frameShownAt
        frameShownAt = now
        // Full mode shows the frame's number in the frame: while playing, at frames about 100 ms apart, whose details are
        // drawn ahead (a box drawn after its frame would show with the next one). A frame shown 100 ms or more after the
        // last refresh refreshes too: frames that come late (a slow decode, a stalled display) are each that far apart.
        // Nothing while the info is hidden (`hud_hide`): the first frame after it shows again refreshes.
        let refreshesHUD = hud.mode == .full && hud.drawsInfo
            && (!playing || frameHUDRefresh.map { $0 == index } ?? true || now &- frameHUDRefreshed >= 100_000_000)
        if refreshesHUD {
            updateInfo()
            frameHUDRefreshed = now
        }
        renderFrame()
        guard refreshesHUD else { return }
        afterHUD()
        frameHUDRefresh = playing ? prepareFrameHUD() : nil
    }

    /// Draw ahead the details of the frame of the playing animation that full mode shows next: the first one due 100 ms
    /// or more from now, or the next one while frames come 100 ms or more apart (late ones: the player's timeline
    /// re-anchors at each, so its deadlines say nothing about when the next one shows). Returns its index (nil: its
    /// timing is not known yet).
    private func prepareFrameHUD() -> Int? {
        guard let player, player.isPlaying, let timing = player.timing, var due = player.deadline,
              timing.delays.count == player.frameCount, player.frameCount > 1, hud.drawsInfo,
              let file = pipeline.currentFile, player.url == file.url else { return nil }
        let now = CACurrentMediaTime()
        var k = (player.index + 1) % player.frameCount, passed = 0
        while due - now < 0.1, passed < 64, framePace < 100_000_000 {
            due += timing.delays[k]
            k = (k + 1) % player.frameCount
            passed += 1
        }
        // As that frame will show: one of the player's frames (exact, the full tier), not the pipeline's still of frame 0.
        guard let shows = player.frame(k) ?? (shownFrame != nil ? renderer.image : nil) else { return nil }
        let built = hudContent(for: file, at: pipeline.index, onScreen: shows, tier: .full, zoom: renderer.effectiveScale,
                               direction: pipeline.navigation.direction, frame: k)
        hud.prepare([built.content], pin: false)
        return k
    }

    /// The player of the image on screen, started now if it is an animation that has not started yet.
    private func currentPlayer() -> AnimationPlayer? {
        if player == nil, let file = pipeline.currentFile, isShowing(file) { startAnimationIfNeeded(file, asked: true) }
        return player
    }

    private func togglePlayback() {
        // An animation that has not started yet (a skim just ended on it, the window was hidden) starts playing.
        let wasPlaying = self.player?.isPlaying ?? false
        guard let player = currentPlayer() else {
            refuse(noPlayerToast)
            return
        }
        pausedWhileHidden = false
        if wasPlaying {
            player.pause()
            hud.showToast("Paused · frame \(player.index + 1)/\(player.frameCount)")
        } else {
            if !player.isPlaying, let frame = player.play(at: CACurrentMediaTime()) {
                showFrame(frame, index: player.index, playing: true)
            }
            hud.showToast("Playing")
        }
        animationStateChanged()
    }

    private func stepFrame(_ delta: Int) {
        guard let player = currentPlayer() else {
            refuse(noPlayerToast)
            return
        }
        pausedWhileHidden = false
        if let frame = player.step(delta) { showFrame(frame, index: player.index, playing: false) }
        animationStateChanged()
    }

    /// Why a play / step key found no player: the image is a still, or an animation too large to play.
    private var noPlayerToast: String {
        guard let file = pipeline.currentFile, let info = pipeline.info(for: file), info.isAnimated,
              !AnimationPlayer.fits(info, budgetBytes: animationBudget) else { return "Not an animation" }
        return "Too large to animate"
    }

    private var isWindowVisible: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    private func visibilityChanged() {
        guard let player else {
            if isWindowVisible, let file = pipeline.currentFile, isShowing(file) { startAnimationIfNeeded(file) }
            return
        }
        if !isWindowVisible, player.isPlaying {
            player.pause()
            pausedWhileHidden = true
            animationStateChanged()
        } else if isWindowVisible, pausedWhileHidden {
            pausedWhileHidden = false
            if let frame = player.play(at: CACurrentMediaTime()) { showFrame(frame, index: player.index, playing: true) }
            animationStateChanged()
        }
    }

    // MARK: Zoom & pan

    private func zoom(_ mode: ZoomMode, anchor: CGPoint? = nil) {
        renderer.setZoom(mode, anchor: anchor)
        afterGeometryChange()
    }

    /// 100 % around `anchor` (the pointer; nil: the middle of the view stays) until `endZoomHold()`, which goes back to
    /// the zoom and pan on screen now (#110). The renderer's own zoom path: the full tier is asked for as by `z`. A held
    /// key takes over a hold the action turned on (its key-up then ends it); any other hold meanwhile is no new one.
    /// True when the hold is on.
    @discardableResult
    private func beginZoomHold(_ source: ZoomHold.Source, anchor: CGPoint?) -> Bool {
        guard renderer.image != nil else { return false }
        pendingZoom = nil
        if let hold = zoomHold {
            guard hold.source == .toggle, case .key = source else { return false }
            zoomHold?.source = source
            return true
        }
        zoomHold = ZoomHold(source: source, file: shownFile, view: renderer.viewState)
        zoom(.scale(1), anchor: anchor)
        return true
    }

    /// The hold is over: the zoom and pan from before it, while the same photo is on screen; once another photo is (a
    /// move meanwhile), it keeps the zoom it opened with, unless keep zoom carried the hold's 100 % to it. `present`
    /// false: the caller presents the new geometry (the ⌘-drag's end, in one pass).
    private func endZoomHold(present: Bool = true) {
        guard let hold = zoomHold else { return }
        zoomHold = nil
        motion.stopMomentum()   // a ⌘-drag's fling would move the view gone back to
        if hold.file == shownFile {
            renderer.restore(hold.view)
        } else if renderer.keepZoom {
            renderer.setZoom(hold.view.zoomMode, anchor: nil)
        } else {
            return
        }
        if present { afterGeometryChange() }
    }

    /// `zoom.face` (#105): 100 % on the first face of the photo, left to right; again (still zoomed in on this photo), on
    /// the next, round to the first. Faces not found yet are looked for now, and the zoom follows when they are.
    private func zoomToFace() {
        pendingZoom = nil
        guard let file = pipeline.currentFile else { return }
        guard config.faceZoom else {
            refuse("Face zoom is off ([view] face_zoom)")
            return
        }
        guard let faces = faceIndex.faces(of: file) else {
            let tier = pipeline.faceTier(for: file)
            // No sharp tier, nor one to come (it failed; the preview stays): nothing to look in.
            guard tier != nil || pipeline.awaitsSharpTier(file) else {
                refuse("No faces found")
                return
            }
            pendingZoom = Pending(.zoomFace, of: file.url, for: fileActions.followed)
            hud.showToast("Looking for faces…")
            // At once, unless the photo has no sharp tier yet: `findFaces` looks as soon as it has.
            if let tier { faceIndex.find(file, in: tier, pipeline: pipeline, now: true) }
            return
        }
        guard !faces.isEmpty else {
            faceCursor = nil
            refuse("No faces found")
            return
        }
        var next = 0
        if let faceCursor, faceCursor.url == file.url, !renderer.zoomMode.isFit { next = (faceCursor.index + 1) % faces.count }
        renderer.zoom(toRegion: faces[next])
        guard renderer.isZoomedBeyondFit else {
            // The photo is shown whole at 100 % or more (smaller than the view): no face to zoom in on.
            faceCursor = nil
            zoom(renderer.fit)
            hud.showToast(faces.count == 1 ? "1 face, the whole photo in view" : "\(faces.count) faces, the whole photo in view")
            return
        }
        faceCursor = (file.url, next)
        afterGeometryChange()
        hud.showToast(faces.count == 1 ? "Face" : "Face \(next + 1) of \(faces.count)")
    }

    private var faceIndex: FaceIndex {
        if let faceIndexMade { return faceIndexMade }
        let made = FaceIndex(detect: detectFaces)
        made.onFound = { [weak self] file in
            guard let self, self.awaitsZoom(.zoomFace, of: file), self.pipeline.currentFile == file else { return }
            self.landZoom()
        }
        faceIndexMade = made
        return made
    }

    /// The zoom that waits has what it waited for, or will never have it: it goes there now, or says why it does not.
    private func landZoom() {
        guard let pending = pendingZoom else { return }
        land(pending) {
            pendingZoom = nil  // answered: a stale version's answer reads the file again
            if pending.action == .zoomFace { zoomToFace() } else { zoomToAFPoint() }
        }
    }

    /// `pendingZoom` is `action`'s, on `file`.
    private func awaitsZoom(_ action: Action, of file: ImageFile) -> Bool {
        pendingZoom?.action == action && pendingZoom?.url == file.url
    }

    /// `zoom.af_point` (#117): 100 % on the AF point the camera focused with, in the middle of the window as far as the
    /// photo's edges allow (the face zoom's `Renderer.zoom(toRegion:)`). The first press on a photo reads it on a thread
    /// of its own: the maker notes of a Canon, Nikon or Sony file (a few KB; the RAW of a RAW+JPEG pair when the JPEG has
    /// none), else the subject area the probe read (iPhones); the zoom follows when it lands. A press while that read
    /// runs (key repeat, a slow card or share) waits for the same read; one that takes long says `Reading the AF point…`.
    private func zoomToAFPoint() {
        let reading = pendingZoom.map { $0.action == .zoomAFPoint && $0.url == pipeline.currentFile?.url } ?? false
        pendingZoom = nil
        guard let file = pipeline.currentFile else { return }
        guard renderer.image != nil, let info = pipeline.info(for: file) else { return refuse(whyNotShown(file)) }
        guard let known = afPoints[file.url], known.version == file.version else {
            pendingZoom = Pending(.zoomAFPoint, of: file.url, for: fileActions.followed)
            if reading { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.awaitsZoom(.zoomAFPoint, of: file) else { return }
                self.hud.showToast("Reading the AF point…")
            }
            let read = readAFPoint, orientation = info.orientation, listing = FileActions.listing
            let subject = info.capture.subjectArea.flatMap {
                AFPoint.region(of: $0, width: info.pixelWidth, height: info.pixelHeight)
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let start = Trace.now()
                let own = FileActions.reading(file.url, of: listing, read)
                let keep = own.map { $0.result != nil || FileManager.default.fileExists(atPath: $0.place.path) } ?? false
                let region = own?.result ?? file.pairedRAW.flatMap { FileActions.reading($0, of: listing, read)?.result } ?? subject
                let area = region.map { AFPoint.oriented($0, orientation) }
                let isStale = FileActions.listing != listing
                let ms = Trace.ms(since: start)
                DispatchQueue.main.async { self?.found(afPoint: area, of: file, keep: keep && !isStale, isStale: isStale, ms: ms) }
            }
            return
        }
        guard let area = known.area else {
            refuse("No AF point recorded")
            return
        }
        renderer.zoom(toRegion: area)
        guard renderer.isZoomedBeyondFit else {
            // The photo is shown whole at 100 % or more (smaller than the view): nothing to zoom in on.
            zoom(renderer.fit)
            hud.showToast("AF point, the whole photo in view")
            return
        }
        afterGeometryChange()
        hud.showToast("AF point")
    }

    /// `keep`: remember it. Not what is found of a file that is not there any more (`FileActions.reading`). `isStale`: the
    /// photos were listed by new names meanwhile, so it says nothing: who waits for it has the file read again.
    private func found(afPoint area: CGRect?, of file: ImageFile, keep: Bool, isStale: Bool, ms: Double) {
        Trace.log("af point \(file.name): \(area.map { "\($0)" } ?? "none") in \(String(format: "%.2f", ms)) ms")
        if afPoints.count >= 512 { afPoints.removeAll() }
        afPoints[file.url] = isStale ? nil : (file.version, area)
        defer { if !keep { afPoints[file.url] = nil } }
        guard awaitsZoom(.zoomAFPoint, of: file), pipeline.currentFile == file else { return }
        landZoom()
    }

    /// Look for the faces of the photo on screen and the two on each side (#105) in their screen tiers once they are
    /// decoded, after every decode and at the end of a skim: only while the photo on screen is sharp and the user does not
    /// skim (searches still waiting are dropped then, and those of photos left behind), and each when the pipeline is
    /// idle, unless `zoom.face` waits for it. A few lookups per decode.
    private func findFaces() {
        guard config.faceZoom else { return }
        guard currentIsSharp, !pipeline.isSkimming else {
            faceIndexMade?.cancel(pipeline: pipeline)
            return
        }
        let files = pipeline.files
        var kept = Set<URL>()
        for j in near {
            let file = files[j]
            kept.insert(file.url)
            guard let tier = pipeline.faceTier(for: file) else { continue }
            faceIndex.find(file, in: tier, pipeline: pipeline, now: awaitsZoom(.zoomFace, of: file))
        }
        faceIndex.cancel(except: kept, pipeline: pipeline)
    }

    /// Largest magnification, as `Renderer.zoom(by:)` allows (`zoom.set` accepts any positive factor).
    static let maximumZoom = 64.0
    /// Smallest `zoom.set`: a photo 100,000 pixels wide is 100 there. The renderer has no answer for 1e-310.
    static let minimumZoom = 0.001

    /// `view.zoom_step`, guarded against values that would not zoom (≤ 1) or jump absurdly.
    static func zoomFactor(_ step: Double) -> Double {
        step.isFinite && step > 1.001 ? min(step, 16) : 1.25
    }

    private func zoomStep(_ factor: Double) {
        let size = compare?.paneSize ?? viewerView.bounds.size
        renderer.zoom(by: factor, anchor: mouseInView() ?? CGPoint(x: size.width / 2, y: size.height / 2))
        afterGeometryChange()
    }

    /// Present the new geometry (with the zoom % of the info line, once drawn), ask for full resolution when the view
    /// needs it. With keep zoom on, the neighbours open at this zoom: their lines are drawn again (a zoom key, a
    /// gesture's end; one branch otherwise).
    private func afterGeometryChange() {
        updateInfo()
        renderFrame()
        requestFullResolutionIfNeeded()
        afterHUD()
        if renderer.keepZoom { redrawNeighbourInfoIfStale() }
    }

    /// Ask for `.full` only when the view shows more detail than the tier on screen holds — never when that tier
    /// already is full resolution (small images: the screen tier is the whole image). A camera RAW on its full
    /// resolution asks as well when zoomed in, or at 100 % and beyond where its HUD line names what is on screen (a RAW
    /// smaller than the view, whose screen tier is its full-size JPEG): the pipeline decodes it anew when the tier shown
    /// is of the other kind than the photo's switch now asks for (`view.raw`, `[decode] embedded_jpeg`), and returns at
    /// its first guard otherwise.
    private func requestFullResolutionIfNeeded() {
        if let compare { requestComparedTiers(compare) }
        guard let image = renderer.image else { return }
        // (The photo's own full tier on screen while its HDR one decodes, `switchHDR`: a screen tier must not follow it.)
        if wantsFullTier(image, renderer, file: pipeline.currentFile)
            || image.tier == .full && pipeline.switchedToHDR != nil && showsMoreThanScreenTier(of: image) {
            pipeline.requestFullResolution()
        }
    }

    /// Whether `renderer`, showing `image` of `file`, wants its photo's full tier (`requestFullResolutionIfNeeded`).
    private func wantsFullTier(_ image: DecodedImage, _ renderer: Renderer, file: ImageFile?) -> Bool {
        let full = Self.isFullResolution(image)
        // (A photo with companions, #107, likewise: a pair's switch may ask for its RAW's decode where the JPEG is on
        // screen. Tested last, and only for being non-empty: most photos have none.)
        return renderer.wantsFullResolution && !full
            || (full || image.tier == .full)
                && (renderer.isZoomedBeyondFit || Self.isActualSizeOrBeyond(renderer.effectiveScale))
                && (image.rawSource != nil || file?.companions.isEmpty == false)
    }

    /// Compare mode (#104): the other panes' photos are on screen too (their screen tiers decode as the current one's),
    /// and their full tiers are wanted when the locked zoom shows more detail than a screen tier holds in any of them.
    private func requestComparedTiers(_ compare: ComparePanes) {
        let current = pipeline.currentFile
        let others = compare.files.filter { $0 != current }
        let full = compare.panes.contains { pane in
            pane.renderer.image.map { wantsFullTier($0, pane.renderer, file: pane.file) } ?? false
        }
        pipeline.setCompared(others, full: full)
    }

    /// `zoom` (device pixels per image pixel) is 100 % or more as the HUD line rounds it: a camera RAW's line names what
    /// is on screen there (`JPEG` / `RAW`), and its full tier follows the photo's switch there (#97).
    static func isActualSizeOrBeyond(_ zoom: Double) -> Bool { (zoom * 100).rounded() >= 100 }

    /// `view.raw` (#97): the camera RAW on screen at full resolution from its RAW data, or from the full-size JPEG the
    /// camera embedded in it again, whatever `[decode] embedded_jpeg` says and at any zoom. The full tier shown stays
    /// until the other one lands, and the HUD names the one on screen. A RAW without a full-size JPEG (Sony ARW, Fujifilm
    /// RAF) shows its RAW decode either way: once its tiers tell (an ARW's screen tier already is a RAW decode, a RAF's
    /// full tier), the key says so and decodes nothing. A RAW+JPEG pair (#107) switches between its RAW's decode and
    /// its JPEG the same way: the photo stays the pair's JPEG entry, only its full tier comes from the RAW.
    private func switchRAW() {
        guard let file = pipeline.currentFile else { return }
        if file.pairedRAW != nil {
            // Its rotation is on its way from the view into the JPEG alone (#126): the RAW would turn as it lands.
            if fileActionsMade?.writing == file.url { return refuse(fileActions.busy) }
            resetRange(of: file)
            let raw = !pipeline.decodesRAW(file)
            pipeline.setDecodesRAW(raw, for: file)
            hud.showToast(raw ? "RAW decode" : "Camera JPEG")
            return
        }
        guard let info = pipeline.info(for: file) else { return refuse(whyNotShown(file)) }
        guard info.isCameraRAW else { refuse("Not a RAW file"); return }
        guard !pipeline.holdsNoFullSizeJPEG(file) else { refuse("RAW decode: no full-size JPEG in this file"); return }
        let raw = !pipeline.decodesRAW(file)
        pipeline.setDecodesRAW(raw, for: file)
        hud.showToast(raw ? "RAW decode" : "Camera JPEG")
    }

    /// `view.hdr` (#130): the photo on screen in the other dynamic range than `[decode] hdr` gives every photo (in HDR, by
    /// default), until the user leaves it; again: as every photo. What is on screen stays until the other rendition is
    /// decoded, which replaces it in place (same geometry). At a zoom beyond the screen tier it is the full tier at once.
    /// A photo that has no HDR (a camera RAW never has), or that is not one picture of its own on screen, says so and
    /// decodes nothing, and so does a display that shows none.
    private func switchHDR() {
        guard let file = pipeline.currentFile else { return }
        let usual = ImageIODecoder.decodeHDR
        guard pipeline.switchedToHDR == nil else {
            resetRange(of: file)
            hud.showToast(usual ? "HDR" : "SDR")
            return
        }
        guard compare == nil else { return refuse("HDR: for one photo on screen, not in compare mode") }
        guard let info = pipeline.info(for: file) else { return refuse(whyNotShown(file)) }
        guard info.hasHDRRendition else { return refuse("No HDR in this photo") }
        guard !info.isAnimated else { return refuse("HDR: not for an animation") }
        guard file.pairedRAW == nil || !pipeline.decodesRAW(file) else { return refuse("No HDR in the RAW decode") }
        if !usual, let headroom = displayHeadroom(), headroom <= 1 { return refuse("This display shows no HDR") }
        pipeline.switchRange(toHDR: !usual, full: renderer.image.map(showsMoreThanScreenTier) ?? false)
        hud.showToast(usual ? "SDR" : "HDR")
    }

    /// The view shows more detail of the photo of `image` than a screen tier has to hold.
    private func showsMoreThanScreenTier(of image: DecodedImage) -> Bool {
        renderer.effectiveScale * Double(max(image.fullWidth, image.fullHeight)) > Double(pipeline.config.screenLongSide) * 1.01
    }

    /// How many times brighter than SDR white the display can show (1: it shows no HDR); nil: the window is on none, and
    /// nothing is known (internal for tests).
    lazy var displayHeadroom: () -> CGFloat? = { [weak self] in
        self?.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue
    }

    /// `file`, on screen, as `[decode] hdr` says again, if it was switched (`switchHDR`): its tiers are decoded already.
    private func resetRange(of file: ImageFile) {
        guard pipeline.switchedToHDR != nil else { return }
        pipeline.resetRange()
        showBest(of: file)
    }

    /// `file`, on screen, cannot be decoded in the range it was switched to: it is as every photo again, and says so.
    private func rangeFailed(_ file: ImageFile, hdr: Bool) {
        showBest(of: file)
        hud.showToast("\(hdr ? "HDR" : "SDR"): decoding failed")
    }

    /// What is decoded of `file`, on screen, in its place; nothing, when its tiers are decoded anew at this moment: the next
    /// sharp one then takes the place of the picture on screen.
    private func showBest(of file: ImageFile) {
        guard let best = pipeline.best(for: file) else {
            if shownFile == file { shownTier = .preview }
            return
        }
        if best.pixels !== renderer.image?.pixels { show(best, for: file) }
    }

    /// The tier holds every pixel of the image (`fullWidth`/`fullHeight` are oriented, the pixels may not be yet:
    /// compare long and short sides).
    static func isFullResolution(_ image: DecodedImage) -> Bool {
        max(image.pixels.width, image.pixels.height) >= max(image.fullWidth, image.fullHeight)
            && min(image.pixels.width, image.pixels.height) >= min(image.fullWidth, image.fullHeight)
    }

    private func panToEdge(_ edge: Action.Edge) {
        let far: CGFloat = 1e7
        switch edge {
        case .left: renderer.pan(by: CGVector(dx: far, dy: 0))
        case .right: renderer.pan(by: CGVector(dx: -far, dy: 0))
        case .top: renderer.pan(by: CGVector(dx: 0, dy: far))
        case .bottom: renderer.pan(by: CGVector(dx: 0, dy: -far))
        }
        renderFrame()
    }

    private func centerImage() {
        guard let image = renderer.image else { return }
        let scale = renderer.effectiveScale
        let backing = Double(window?.backingScaleFactor ?? 2)
        var w = Double(image.fullWidth), h = Double(image.fullHeight)
        if renderer.quarterTurns % 2 == 1 { swap(&w, &h) }
        let size = compare?.paneSize ?? viewerView.bounds.size
        let vw = Double(size.width) * backing, vh = Double(size.height) * backing
        renderer.pan(by: CGVector(dx: 1e7, dy: 1e7))  // top-left corner
        renderer.pan(by: CGVector(dx: -max(w * scale - vw, 0) / (2 * backing), dy: -max(h * scale - vh, 0) / (2 * backing)))
        renderFrame()
    }

    /// The pointer in the view (in compare mode, in its pane: every pane zooms around that point of its own); nil
    /// outside.
    private func mouseInView() -> CGPoint? {
        guard let window else { return nil }
        let p = viewerView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard viewerView.bounds.contains(p) else { return nil }
        return compare?.local(p) ?? p
    }

    /// A point of the view where the renderer on screen takes it: in compare mode, in its pane.
    private func anchor(_ point: CGPoint) -> CGPoint { compare?.local(point) ?? point }

    // MARK: Full screen

    private var isFullscreen: Bool { instantFullscreen != nil || window?.styleMask.contains(.fullScreen) == true }

    private func notchInset(_ screen: NSScreen) -> CGFloat { config.avoidNotch ? screen.safeAreaInsets.top : 0 }

    /// Borderless, screen-sized window with auto-hidden menu bar and Dock: no Space animation,
    /// takes effect on the next frame.
    private func toggleInstantFullscreen() {
        guard let window else { return }
        if instantFullscreen != nil {
            exitInstantFullscreen(reorder: true)
        } else {
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil); return }
            guard let screen = window.screen ?? NSScreen.main else { return }
            instantFullscreen = (window.frame, window.styleMask)
            window.setFrameAutosaveName("")  // never persist the full-screen frame
            NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
            window.styleMask = [.borderless]
            var frame = screen.frame
            if presentation == .headless { frame.origin = NSWindow.offScreenOrigin(for: frame.size) }
            window.setFrame(frame, display: true)
            rootView.topInset = notchInset(screen)
            makeKeyAndOrderFront()
            window.makeFirstResponder(viewerView)
            lastPointerMove = Trace.now()
            scheduleIdleCheck()
        }
    }

    /// Restore the window's style and frame. `reorder` is false while the window is closing.
    private func exitInstantFullscreen(reorder: Bool) {
        guard let window, let saved = instantFullscreen else { return }
        instantFullscreen = nil
        NSApp.presentationOptions = []
        window.styleMask = saved.style
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.setFrame(saved.frame, display: reorder)
        window.setFrameAutosaveName(Self.frameAutosaveName(for: presentation))
        rootView.topInset = 0
        if reorder {
            makeKeyAndOrderFront()
            window.makeFirstResponder(viewerView)
        }
        showChrome()
    }

    private func toggleNativeFullscreen() {
        if instantFullscreen != nil { toggleInstantFullscreen() }
        // A Space of its own on a screen: never for a headless window.
        if presentation == .interactive { window?.toggleFullScreen(nil) }
    }

    // MARK: Compare (#104)

    /// `view.compare`: that many panes, or the single view again when they are on screen already.
    private func toggleCompare(_ count: Int) {
        if let compare {
            let same = compare.count == count
            leaveCompare(present: same, switches: !same)
            if same { return }
        }
        enterCompare(count)
    }

    /// `view.compare` in the thumbnail grid with two photos or more selected (#115): these are compared, and the steps go through
    /// them and no others until compare mode ends (`ImagePipeline.subset`), whatever is selected meanwhile. The photo with the
    /// border comes first if it is selected, else the next one after it that is, else the last one before it. With fewer selected
    /// now than that, while those selected before are compared: the photo with the border and its neighbours.
    private func compareSelected(_ count: Int) {
        if slideshow != nil { stopSlideshow(toast: nil) }
        (pendingZoom, pendingBurstStep) = (nil, nil)
        leaveCompare(present: false)
        if pipeline.selection.count > 1 { pipeline.stepOnly(among: pipeline.selection) }
        if let photos = pipeline.subset, !photos.contains(pipeline.index),
           let first = photos.photo(at: min(photos.place(of: pipeline.index), photos.count - 1)) {
            navigate(to: first, isRepeat: false)
        }
        enterCompare(count)
    }

    /// The photos the steps go through, and no others: those selected, while they are compared; nil: all of the set. In the grid
    /// too, where the border goes from photo to photo as ever.
    private var stepped: PhotoSubset? { gridInFront ? nil : pipeline.subset }

    /// The toast compare mode began with (`HUD.toastGeneration`).
    private var compareHint = 0
    /// Why the comparison ended, and until when (`Trace.now`) it goes along with what the operation that took its photos away says
    /// next: how far it is, that it is done (`handle`), unless another action begins before. For that long a toast shows
    /// (`comparisonOverSeconds`, internal for tests).
    private var comparisonOver: (why: String, until: UInt64)?
    var comparisonOverSeconds = 2.5

    /// The photos selected are compared no longer once another photo comes on screen, `i` of the set (clicked in the grid or in
    /// the image list, brought back by an undo, opened from another app), or fewer than two of them are left: that one photo
    /// shows, and a toast says why. True when it was so.
    @discardableResult
    private func endCompareOfSelected(showing i: Int) -> Bool {
        guard let photos = pipeline.subset, photos.count < 2 || !photos.contains(i) else { return false }
        let why = photos.count > 1 ? "this photo is not one of those compared"
            : "\(photos.count == 1 ? "only one" : "none") of the photos selected is left"
        leaveCompare(present: i == pipeline.index && pipeline.currentFile.map(isShowing) == true)
        // After what the action that did it says in this turn (`handle`), but not after what compare mode began with.
        DispatchQueue.main.async { [weak self, hint = compareHint] in
            guard let self, self.compareHint == hint else { return }  // (it began again in this turn)
            let alone = "Compare: off · \(why)", isProgress = self.progressToast.map(self.hud.isShowingToast) == true
            guard self.hud.toastGeneration != hint else { self.hud.showToast(alone, seconds: 2.5); return }
            let toast = self.hud.addToToast("Compare: off, \(why)", alone: alone)
            if isProgress { self.progressToast = toast }
            self.comparisonOver = (why, Trace.now() + UInt64(self.comparisonOverSeconds * 1e9))
        }
        return true
    }

    /// Compare `count` photos side by side: the photo on screen in the first pane (or as far along as the end of the set, or
    /// of the photos selected, lets it be), the ones after it beside it, at the zoom and pan it has now. The panes' layers
    /// and renderers are made now, and the single view's neighbours and canvases are let go of meanwhile (`Renderer.trim`).
    private func enterCompare(_ count: Int) {
        guard let file = pipeline.currentFile, pipeline.files.count > 1 else {
            refuse("Compare: needs two photos or more")
            return
        }
        let start = Trace.now()
        endZoomHold(present: false)
        stopAnimation()
        resetRange(of: file)
        let view = mainRenderer.sharedView
        let panes = ComparePanes(count: count, in: viewerView) { [pipeline] in pipeline.index(of: $0.url, name: $0.name) }
        for renderer in panes.renderers { Self.copyViewOptions(from: mainRenderer, to: renderer) }
        panes.textStyle = hud.style
        panes.onNeedsDisplay = { [weak self] in self?.setNeedsRender() }
        panes.layout(size: viewerView.bounds.size, scale: window?.backingScaleFactor ?? 2,
                     flipped: viewerView.overlayLayer.isGeometryFlipped)
        panes.overlay = mainRenderer.overlay
        mainRenderer.overlay = []
        compare = panes
        configureFrameTracking()
        mainRenderer.trim(critical: false)
        updateCompare(view: view)
        // The photo on screen as the pane shows it (its best tier now), turned and flipped as it was.
        if isShowing(file), let best = pipeline.best(for: file) { setShown(file, best) }
        if isShowing(file) {
            Self.copyOrientation(from: mainRenderer, to: panes.selectedRenderer)
            panes.selectedRenderer.follow(view, interacting: false)
        }
        updateInfo()
        renderFrame()
        requestFullResolutionIfNeeded()
        prepareNeighbours()
        afterHUD()
        redrawNeighbourInfoIfStale()
        let what = pipeline.subset.map { ($0.count > count ? "\(count) of " : "") + "the \(Self.grouped($0.count)) selected" }
        comparisonOver = nil
        compareHint = hud.showToast("Compare \(what ?? "\(count)") · click or arrows select · Esc: one photo")
        Trace.log(String(format: "compare %d on: %.3f ms", count, Trace.ms(since: start)))
    }

    /// Back to the single view, of the selected pane's photo at the zoom and pan the panes share, turned and flipped as
    /// that pane shows it. `present` false: the caller shows what comes next (another folder, nothing); `closing`: the
    /// window closes, so the single view is given nothing (no GPU image made for a window going away); `switches`: to another
    /// number of panes, of the same photos.
    private func leaveCompare(present: Bool = true, closing: Bool = false, switches: Bool = false) {
        guard let panes = compare else { return }
        let start = Trace.now()
        let selected = panes.selectedRenderer
        let view = selected.sharedView
        let image = selected.image
        Self.copyViewOptions(from: selected, to: mainRenderer)
        mainRenderer.overlay = panes.overlay
        compare = nil
        panes.remove()
        pipeline.setCompared([], full: false)
        if !switches { pipeline.stepOnly(among: nil) }
        guard !closing else { return }
        mainRenderer.setImage(image, key: shownFile.map { RenderKey(url: $0.url, revision: contentRevision) })
        Self.copyOrientation(from: selected, to: mainRenderer)
        mainRenderer.follow(view, interacting: false)
        guard present else { return }
        renderFrame()
        updateInfo()
        requestFullResolutionIfNeeded()
        prepareNeighbours()
        if let file = shownFile { startAnimationIfNeeded(file) }
        afterHUD()
        redrawNeighbourInfoIfStale()
        Trace.log(String(format: "compare off: %.3f ms", Trace.ms(since: start)))
    }

    /// The order the panes go by with photo `index` selected: the set's, of the photos compared if these are some of it (#115),
    /// or in the burst view of a merged set (#239) burst after burst; while those bursts are being made again, the one the
    /// panes hold (`ComparePanes.held`).
    private func paneOrder(_ compare: ComparePanes, showing index: Int) -> ComparePanes.Order {
        guard keepsInBurst, isMerged else {
            return ComparePanes.Order(pipeline.files, subset: pipeline.subset, revision: pipeline.filesRevision)
        }
        guard let bursts = burstsAsMade else { return compare.held(pipeline.files, showing: index) }
        return ComparePanes.Order(pipeline.files, bursts: bursts)
    }

    /// The panes after the browsing set, the photo on screen (`presentCurrent`) or the order they go by changed: they show
    /// the photos around it, and the pipeline decodes theirs. `view`: the zoom and pan they take (nil: those they have).
    /// True when one moved or shows another photo.
    @discardableResult
    private func updateCompare(view: Renderer.SharedView? = nil) -> Bool {
        endCompareOfSelected(showing: pipeline.index)
        guard let compare else { return false }
        let revision = contentRevision
        let changed = compare.update(paneOrder(compare, showing: pipeline.index), index: pipeline.index,
                                     view: view ?? compare.selectedRenderer.sharedView,
                                     image: { [pipeline] in pipeline.best(for: $0) },
                                     key: { RenderKey(url: $0.url, revision: revision) },
                                     failure: { [weak self] in self?.failureReason(for: $0) })
        requestComparedTiers(compare)
        return changed
    }

    /// The order the panes go by changed, and maybe nothing else (the burst view turned on or off, bursts that landed): they
    /// follow it, in a frame of theirs if one does.
    private func reorderPanes() { if updateCompare() { setNeedsRender() } }

    /// What a renderer takes from the one before it when the view switches between the single view and the panes: the
    /// render settings (background, pixel grid…), the fit and keep zoom.
    private static func copyViewOptions(from source: Renderer, to target: Renderer) {
        if target.settings != source.settings { target.settings = source.settings }
        if target.fit != source.fit { target.fit = source.fit }
        target.keepZoom = source.keepZoom
    }

    /// The rotation and flips of the photo on screen, from the renderer that showed it to the one that shows it next.
    private static func copyOrientation(from source: Renderer, to target: Renderer) {
        target.setOrientation(quarterTurns: source.quarterTurns, flippedHorizontally: source.flippedHorizontally,
                              flippedVertically: source.flippedVertically, byUser: source.isTurnedByUser)
    }

    /// Some panes held their canvas back for a later frame (`ComparePanes.render`): a frame one display refresh from
    /// now makes them, so that its GPU work lands in the next refresh interval, not in this one.
    private func renderDeferredPanes() {
        guard deferredPanesFrame == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deferredPanesFrame = nil
            if self.compare != nil { self.setNeedsRender() }
        }
        deferredPanesFrame = work
        let interval = window?.screen?.minimumRefreshInterval ?? 1.0 / 120
        DispatchQueue.main.asyncAfter(deadline: .now() + max(interval, 1.0 / 240), execute: work)
    }

    /// The panes of compare mode (tests; nil: off).
    var comparePanesForTests: ComparePanes? { compare }

    // MARK: Image list

    /// The image list is open (the View menu's check mark).
    var isImageListOpen: Bool { imageListOpen }

    /// `view.image_list`: open or close the list at the right edge. The viewer view gives it its width and the image
    /// refits (`viewerViewDidResize`), drawn again from the tier on screen: nothing is decoded again. Built the first time
    /// it opens; whether it is open is kept across launches.
    private func toggleImageList() {
        let started = Trace.now()
        let building = imageList == nil
        imageListOpen.toggle()
        uiState.setImageListOpen(imageListOpen)
        if imageListOpen {
            buildImageList()
            rootView.sidebarWidth = ImageListPanel.width
            // Then the selected row comes into view at once, also one a navigation left waiting while it was open.
            syncImageList()
            imageList?.opened()
        } else {
            imageList?.closed()
            rootView.sidebarWidth = 0
            holdThumbnails(isClosed || isDecodingCurrent)
        }
        Trace.log(String(format: "image list %@ in %.2f ms", imageListOpen ? (building ? "built and opened" : "opened") : "closed",
                         Trace.ms(since: started)))
    }

    private func buildImageList() {
        guard imageList == nil else { return }
        let panel = ImageListPanel(thumbnails: thumbnailLoader(cacheBytes: ImageListPanel.thumbnailBytes))
        // The rows are `pipeline.files`, read when the table needs them: a row is a position in the browsing set.
        panel.source = { [weak self] in self?.pipeline.files ?? [] }
        panel.position = { [weak self] url in self?.pipeline.index(of: url) }
        panel.onSelect = { [weak self] row in
            guard let self, self.pipeline.files.indices.contains(row) else { return }
            self.select(self.pipeline.files[row])
        }
        panel.isPick = { [weak self] file in self?.picks.contains(file) ?? false }
        panel.displayName = { [weak self] file in self?.displayName(of: file) ?? file.name }
        imageList = panel
        rootView.sidebar = panel
    }

    /// The pictures of the image list or of the thumbnail grid.
    private func thumbnailLoader(cacheBytes: Int) -> ThumbnailLoader {
        let decoder = pipeline.decoder
        let loader = ThumbnailLoader(maker: thumbnailMaker ?? ThumbnailLoader.standard(decoder: decoder, pool: pipeline.pool),
                                     cacheBytes: cacheBytes)
        // A tier the pipeline holds (a preview of its sweep, the screen tiers of the image on screen and its neighbours)
        // makes a thumbnail without reading the file; a file that must be decoded waits until the pipeline is idle.
        loader.tier = { [weak self] file, position, longSide in self?.pipeline.tier(for: file, at: position, atLeast: longSide) }
        loader.whenIdle = { [weak self] url, work in
            self?.pipeline.runWhenIdle(lane: decoder.lane(for: url, info: nil, tier: .screen), for: url, work) ?? 0
        }
        loader.cancelIdle = { [weak self] ticket in self?.pipeline.cancelWhenIdle(ticket) ?? false }
        return loader
    }

    /// The list follows the browsing set, the image on screen and the picks. `updateHUD` calls it, so it changes in the
    /// frame of the change; closed, it costs a branch. Its thumbnails wait while the viewer decodes the image on screen
    /// and while the window is closed.
    private func syncImageList() {
        guard imageListOpen else { return }
        guard let imageList else {
            // Open since the last launch: its width was kept for the first frame, and it is built in a main-queue turn of
            // its own once that frame is on screen (the window is) and the image there is sharp (or failed, or there is
            // none), never before. Launched without a document, `showEmpty` asks again once the window is in.
            guard !imageListBuildScheduled, window?.isVisible == true, !isDecodingCurrent else { return }
            imageListBuildScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.imageListBuildScheduled = false
                // An image opened meanwhile (at launch: after this was scheduled) is decoded first; the `updateHUD` that
                // shows it sharp schedules the build again.
                guard self.imageListOpen, self.imageList == nil, self.window?.isVisible == true, !self.isDecodingCurrent
                else { return }
                let started = Trace.now()
                self.buildImageList()
                self.syncImageList()
                Trace.log(String(format: "image list built after launch in %.2f ms", Trace.ms(since: started)))
            }
            return
        }
        let busy = isClosed || isDecodingCurrent
        imageList.update(revision: pipeline.filesRevision, index: pipeline.index, viewerBusy: busy, picks: picksRevision)
        holdThumbnails(busy)
    }

    /// While the image list or the thumbnail grid is open and the viewer `busy` (it decodes the image on screen, or its window
    /// is closed): no thumbnail starts, and the pipeline holds the decodes handed to it, so that none starts in a gap between
    /// the viewer's own. In the grid, once it is in front, only the decodes wait: its pictures are what the user looks at.
    /// Everything stays queued: a pause and its end cost a lock, whatever the number of photos waiting. Closed, neither holds
    /// anything, nor does a closed window: a print (#133) goes on without it.
    private func holdThumbnails(_ busy: Bool) {
        imageList?.thumbnails.isPaused = busy && imageListOpen
        if gridOpen { grid?.waitsForViewer = busy && !gridInFront }
        if imageList != nil || grid != nil { pipeline.holdsIdleWork = busy && (imageListOpen || gridOpen) && !isClosed }
    }

    /// The viewer is decoding the image on screen: no exact sharp tier is shown yet and one is still to come (its decode
    /// has not failed; with a preview decoded, that preview stays on screen). The list starts no thumbnail meanwhile.
    private var isDecodingCurrent: Bool {
        guard let file = pipeline.currentFile else { return false }
        return !currentIsSharp && failureReason(for: file) == nil && pipeline.awaitsSharpTier(file)
    }

    // MARK: Grid (#115)

    /// The thumbnail grid's window, made by the first `view.grid`, never at launch (tests read it).
    private(set) var grid: GridWindowController?
    private var gridOpen = false
    /// The keys, the menus and the toasts are for the grid, not for the viewer's window: it was brought to the front last.
    private(set) var gridInFront = false {
        didSet {
            guard gridInFront != oldValue else { return }
            pendingChords.removeAll()
            grid?.isInFront = gridInFront
            holdThumbnails(isClosed || isDecodingCurrent)
        }
    }

    /// The window a question about the photo on screen, or a sheet, belongs to.
    private var frontWindow: NSWindow? { gridInFront ? grid?.window : window }

    /// Open the grid at the photo on screen, or bring it to the front.
    private func openGrid() {
        let started = Trace.now()
        let grid = grid ?? makeGrid()
        self.grid = grid
        let opens = !gridOpen
        gridOpen = true
        gridInFront = true
        if opens {
            syncGrid()
            titleGrid()
        }
        grid.bringForward()
        if opens { Trace.log(String(format: "grid opened in %.2f ms", Trace.ms(since: started))) }
    }

    private func bringViewerForward() {
        gridInFront = false
        makeKeyAndOrderFront()
    }

    private func makeGrid() -> GridWindowController {
        let tiles = PhotoTiles(loader: thumbnailLoader(cacheBytes: GridWindowController.pictureBytes))
        tiles.files = { [weak self] in self?.pipeline.files ?? [] }
        tiles.describe = { [weak self] file in
            (self?.displayName(of: file) ?? file.name, file.pairedRAW != nil ? .rawAndJPEG : file.isRAW ? .raw : .none)
        }
        tiles.marks = { [weak self] file in self?.picks.marks(of: file) ?? CullMarks() }
        tiles.bursts = { [weak self] in self?.burstsForGrid() }
        let grid = GridWindowController(tiles: tiles, beside: window, textSize: hud.style, side: uiState.gridCellSide(),
                                        presentation: presentation)
        grid.onSide = { [weak self] in self?.uiState.setGridCellSide($0) }
        grid.position = { [weak self] file in self?.pipeline.index(of: file.url, name: file.name) }
        grid.photoForMenu = { [weak self] in self?.pipeline.files.isEmpty == false ? self?.photoForMenu : nil }
        tiles.isSelected = { [weak self] in self?.pipeline.selection.contains($0) ?? false }
        grid.page.onPress = { [weak self] in self?.gridPressed(at: $0, $1) }
        grid.page.onClick = { [weak self] in
            guard let self else { return }
            let chosen = self.chosen
            self.clearSelection()
            self.chosen = chosen  // the photo clicked
        }
        grid.page.onPull = { [weak self] in self?.dragOut($0, pull: $1) }
        grid.page.onMenu = { [weak self] in self?.gridMenu(at: $0) }
        grid.page.onRectangle = { [weak self] in self?.select(in: $0, begins: $1) }
        grid.page.onRectangleEnd = { [weak self] in self?.rectangleEnded() }
        grid.page.onDoubleClick = { [weak self] file in
            guard let self, self.pipeline.currentFile == file else { return }  // gone since the first click
            // A look at one of the photos selected: the first click let them go.
            if self.putBackPressed() { _ = self.grid?.toast.takeAway() }
            self.bringViewerForward()
        }
        grid.page.inWords = { [weak self] file in
            guard let self, let index = self.pipeline.index(of: file.url, name: file.name) else { return nil }
            return PhotoInWords(name: self.displayName(of: file), state: self.stateInWords(of: index, inGrid: true))
        }
        grid.page.messageInWords = { [weak self] in
            guard let self, self.pipeline.files.isEmpty else { return nil }
            return self.hud.messageText.map { self.inWords($0) }
        }
        grid.page.onChoose = { [weak self] in self?.select($0) }
        grid.onShow = { [weak self] in self?.voiceOver?.sceneMayHaveChanged() }
        grid.host.onPointer = { [weak self] chord in self.map { $0.viewer($0.viewerView, pointer: chord) } ?? false }
        grid.onFront = { [weak self] in
            self?.gridInFront = true
            self?.listRefusedAgain()
        }
        grid.onKeysGone = { [weak self] in self?.pendingChords.removeAll() }
        grid.onClose = { [weak self] in
            guard let self else { return }
            // The last toast ("Moved to Trash", and what undoes it) is in the grid if that is in front.
            if self.gridInFront, let toast = self.grid?.toast { self.hud.takeOver(toast) }
            self.gridInFront = false
            self.clearSelection()  // (said in the viewer)
            self.pipeline.pressSelection(false)
            self.gridOpen = false
            self.holdThumbnails(self.isClosed || self.isDecodingCurrent)
        }
        hud.toastElsewhere = { [weak self] in
            guard let self, self.gridInFront else { return nil }
            return self.grid?.toast
        }
        return grid
    }

    /// The grid follows the browsing set and the photo on screen: in the step's turn a border moves.
    private func syncGrid() {
        holdThumbnails(isClosed || isDecodingCurrent)
        grid?.follow(revision: pipeline.filesRevision, cursor: pipeline.index, step: steps)
        if grid?.page.isDrawing == true { takeEnclosed() }  // photos came or went under the rectangle
        selectionMayHaveChanged()
    }

    /// The grid's title names the folder and says where in it the photo on screen is, and how many are selected. Set as rarely as
    /// the viewer's own title (`titleMayHaveChanged`), and once the selection rests.
    private func titleGrid() {
        guard gridOpen, let window = grid?.window else { return }
        var title = currentFolder?.lastPathComponent ?? "Peekaboo"
        if case .set(let set) = browseSource, let first = set.firstFolder {
            let others = set.tree == nil ? set.folderCount - 1 : 0
            title = first.lastPathComponent + (others > 0 ? " and \(others) more" : "")
        }
        let selected = pipeline.selection.count
        let subtitle = (pipeline.currentFile.map { positionInWords(of: $0, at: pipeline.index) } ?? "No photos")
            + (selected > 0 ? " · \(Self.grouped(selected)) selected" : "")
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
    }

    /// `run`, with the grid in front.
    private func performInGrid(_ action: Action, chord: KeyChord?, extending: Bool, isRepeat: Bool) {
        switch action {
        case _ where action.moves:
            followedBySelection(extending) {
                // With Shift never round the end (`[general] wrap`): everything between would be selected.
                if extending, pipeline.index == (action == .next ? pipeline.files.count - 1 : action == .previous ? 0 : nil) { return }
                stepInGrid(action, chord: chord, isRepeat: isRepeat)
            }
        case .grid: bringViewerForward()
        case .zoomIn, .zoomOut: grid?.zoom(larger: action == .zoomIn)
        case .zoomFit:
            if grid?.showWholeSet() == false {
                hud.showToast("\(Self.photos(pipeline.files.count)) do not all fit in the window, even at the smallest size", seconds: 2.5)
            }
        case .escape:
            if grid?.page.endPull() == true { return }
            if grid?.page.endRectangle() == true { return cancelRectangle() }
            if fileActions.stopBatch() { hud.showToast("Stopping…") } else if !clearSelection() { grid?.close() }
        case .close: grid?.window?.performClose(nil)
        default:
            if action.concernsPicture {
                bringViewerForward()
                // From here full screen is a way to look at the photo, never the way back.
                if isFullscreen, action == .fullscreen || action == .fullscreenNative { return }
            }
            if case .compare(let panes) = action, pipeline.selection.count > 1 || pipeline.subset != nil {
                return compareSelected(panes)
            }
            perform(action, isRepeat: isRepeat)
        }
    }

    /// `nav.next` or `nav.previous` goes the way its key points, where the photos are in rows: the way the key pans a photo
    /// zoomed in, if it does (the arrows, vim's h j k l), else its arrow; page up and page down go by the rows in view. Any
    /// other key goes to the next or the previous photo, and any other move is the viewer's.
    private func stepInGrid(_ action: Action, chord: KeyChord?, isRepeat: Bool) {
        guard action == .next || action == .previous, let chord, let grid else { return perform(action, isRepeat: isRepeat) }
        var way = Action.Direction(rawValue: chord.key), rows = 1
        if case .actions(let pans) = config.keymap.resolve([chord], context: .zoomed), case .pan(let direction)? = pans.first {
            way = direction
        } else if chord.key == "pageup" || chord.key == "pagedown" {
            (way, rows) = (chord.key == "pageup" ? .up : .down, grid.rowsInView)
        }
        switch way {
        case nil: perform(action, isRepeat: isRepeat)
        case .left: perform(.previous, isRepeat: isRepeat)
        case .right: perform(.next, isRepeat: isRepeat)
        case .up, .down:
            // A filter that keeps nothing any more is over with any step (`perform`).
            if filter != nil, pipeline.files.count == 1 { return perform(action, isRepeat: isRepeat) }
            let index = pipeline.index, layout = grid.tiles.layout
            let left = way == .up ? index / layout.perTile : layout.tiles - 1 - index / layout.perTile
            guard left > 0, let target = layout.moved(from: index, rows: (way == .up ? -1 : 1) * min(rows, left)) else {
                return
            }
            perform(.jump(target - index), isRepeat: isRepeat)
        }
    }

    // MARK: Selection in the grid (#115)

    /// In the set's order.
    private func selectedPhotos() -> [ImageFile] {
        let files = pipeline.files  // (for this turn alone: `ImagePipeline.filesRevision`)
        var photos: [ImageFile] = []
        photos.reserveCapacity(pipeline.selection.count)
        pipeline.selection.forEach { photos.append(files[$0]) }
        return photos
    }

    /// `photos` are those selected now, in whatever order: a rename may have given them another.
    private func isSelected(_ photos: [URL]) -> Bool { Self.areSame(photos, selectedPhotos().map(\.url)) }

    private static func areSame(_ some: [URL], _ others: [URL]) -> Bool {
        some == others || some.count == others.count && Set(some) == Set(others)
    }

    /// The photos in the rectangle that is drawn, of the set of `revision`.
    private var enclosed: (rectangle: CGRect, photos: [Range<Int>], revision: Int) = (.zero, [], 0)
    /// The photo the last click with ⌘ or Shift, or key with Shift, came to. With another one on screen since (a step in the
    /// viewer), or none, the next Shift starts from that.
    private var selectedLast: ImageFile?
    /// The photo that a click or a key in the grid put the border on, until photos selected are let go: it looks chosen.
    private var chosen: ImageFile?
    /// The selection the grid shows (`ImagePipeline.selectionRevision`), how often it changed, the number VoiceOver was told, and
    /// that of the photos that a toast said are not selected any more as they changed.
    private var shownSelection = 0, selectionChanges = 0, saidSelection = 0, saidChanged = 0

    /// `actions` as the window in front means them: in the grid with photos selected, what is done to photos is done to all of
    /// these (`batch.selected:`), never to the one with the border alone. The photos stay selected, so nothing that goes to another
    /// photo comes with it (auto-advance). Nil when it is refused, and said: what works on one photo only, and a key with several
    /// actions, of which the first would keep the others from running. (Internal for tests.)
    func onSelection(_ actions: [Action]) -> [Action]? {
        guard gridInFront, !pipeline.selection.isEmpty else { return actions }
        func refused(_ actions: [Action], _ why: String) -> [Action]? {
            let titles = actions.map { KeyLabels.title($0).replacingOccurrences(of: "…", with: "") }
            refuse(titles.joined(separator: " + ") + ": " + why, seconds: 2.5)
            return nil
        }
        let count = pipeline.selection.count, isShown = count == 1 && pipeline.selection.contains(pipeline.index)
        if !isShown, let action = actions.first(where: Self.takesOnePhoto) {
            return refused([action], count == 1 ? "another photo is selected than the one with the border"
                           : "one photo at a time, and \(Self.grouped(count)) are selected")
        }
        let taking = actions.filter { $0.runs(on: .selected) }
        guard taking.count < 2 else { return refused(taking, "one at a time while photos are selected") }
        guard !taking.isEmpty else { return actions }
        return actions.compactMap { $0.moves ? nil : scoped($0) }
    }

    /// `action` on the photos selected, if it is done to photos and the grid is in front with some selected.
    private func scoped(_ action: Action) -> Action {
        gridInFront && !pipeline.selection.isEmpty && action.runs(on: .selected) ? .batch(.selected, action) : action
    }

    /// What is done to one photo and never to many.
    private static func takesOnePhoto(_ action: Action) -> Bool {
        switch action {
        case .delete, .saveRotation, .syncClock: return true
        default: return false
        }
    }

    /// `select.all`, `select.none`, `select.invert`, `select.again`: in the grid alone, where it shows what is selected.
    private func select(_ action: Action) {
        guard gridInFront else { return refuse(whereToSelect, seconds: 2.5) }
        switch action {
        case .selectNone:
            if !clearSelection() { refuse("Nothing is selected") }
            return
        case .selectAgain:
            selectAgain()
        default:
            guard !listingPending, treeListing == nil else {
                return refuse("Still listing the \(spansFolders || treeListing != nil ? "folders" : "folder")")
            }
            guard action == .selectInvert || pipeline.selection.count < pipeline.files.count else { return }
            let before = pipeline.rememberSelection()
            if action == .selectInvert { pipeline.selection.invert() } else { pipeline.selection.selectAll() }
            sayWayBack(before)
        }
        selectedLast = nil
        selectionMayHaveChanged()
    }

    /// `select.again`: one selection further back with each press.
    private func selectAgain() {
        let isEmpty = pipeline.selection.isEmpty
        switch pipeline.selectAgain() {
        case .nothingBefore: refuse(isEmpty ? "Nothing was selected before" : "Nothing else was selected before")
        case .noneHere(let changed):
            refuse(changed ? "The \(isEmpty ? "photos" : "others") selected before have changed since"
                   : isEmpty ? "None of the photos selected before is here" : "The others selected before are not here", seconds: 2.5)
        case .selected(let count, let of, let changed, let next):
            let others = of - count
            var text = (others > 0 ? "\(Self.grouped(count)) of \(Self.grouped(of))" : Self.photos(count)) + " selected again"
            if others > 0 {
                text += changed == 0 ? ": the others are not here" : changed == others ? ": the others have changed since"
                    : ": \(Self.grouped(changed)) of the others have changed since"
            }
            if let next {
                text += " · \(key(.selectAgain, "Edit › Select Again")) once more: \(Self.grouped(next)) \(next == 1 ? "other" : "others")"
            }
            if others > 0 || next != nil { hud.showToast(text, seconds: 2.5) }
        }
    }

    private static func photos(_ count: Int) -> String { "\(grouped(count)) \(count == 1 ? "photo" : "photos")" }

    /// So many photos selected before (nil: too few to say) are not any more, or not they alone.
    private func sayWayBack(_ count: Int?) {
        guard let count else { return }
        hud.showToast("\(key(.selectAgain, "Edit › Select Again")) goes back to the \(Self.grouped(count)) photos selected before",
                      seconds: 2.5)
    }

    /// `count` photos are not selected any more, with none said to be let go: `why`.
    private func sayDeselected(_ count: Int, _ why: String) {
        guard count >= ImagePipeline.manySelected else { return }
        hud.addToToast("\(Self.grouped(count)) not selected any more", alone: "\(Self.photos(count)) not selected any more: \(why)")
    }

    private var whereToSelect: String { key(.grid, "View › Thumbnail Grid") + " opens the thumbnail grid: photos are selected there" }

    /// The key of `action`, or where it is in the menus.
    private func key(_ action: Action, _ menu: String) -> String {
        KeyLabels.menuChord(for: action, in: config.keymap).map { KeyLabels.label($0) } ?? menu
    }

    /// Lets go of every photo selected; false when there is none.
    @discardableResult
    private func clearSelection() -> Bool {
        chosen = nil
        let count = pipeline.selection.count
        guard count > 0 else {
            if pipeline.selection.anchor != nil { pipeline.selection.clear() }  // the next one starts anew
            return false
        }
        pipeline.rememberSelection()
        pipeline.selection.clear()
        if count >= ImagePipeline.manySelected {
            let again = (gridInFront ? "" : key(.grid, "View › Thumbnail Grid") + ", then ") + key(.selectAgain, "Edit › Select Again")
            hud.showToast("\(Self.photos(count)) deselected · \(again) selects them again", seconds: 2.5)
            saidSelection = 0
        }
        selectionMayHaveChanged()
        return true
    }

    /// Another folder opens: nothing of this one is selected, nor was.
    private func forgetSelection() {
        pipeline.forgetSelections()
        (selectedLast, chosen) = (nil, nil)
    }

    /// `step` goes to another photo in the grid: with Shift (`extends`) the photos up to there are selected, from the anchor or
    /// the photo with the border on; without, those that are selected are let go, unless there is nowhere to go.
    private func followedBySelection(_ extends: Bool, _ step: () -> Void) {
        guard gridInFront else { return step() }
        let before = steps, start = extends ? extensionStart : nil
        step()
        if extends {
            pendingBurstStep?.extends = true  // (it goes there once the bursts are known)
            extendSelection(from: start)
        } else if steps != before {
            clearSelection()
            chosen = pipeline.currentFile
        }
    }

    /// What an extension goes on from: the anchor, or the photo with the border if it `begins` there. Asked before that moves.
    private typealias ExtensionStart = (photo: ImageFile, place: Int, begins: Bool)
    private var extensionStart: ExtensionStart? {
        if let anchor = pipeline.selection.anchor, selectedLast == pipeline.currentFile {
            return (pipeline.files[anchor], anchor, false)
        }
        return pipeline.currentFile.map { ($0, pipeline.index, true) }
    }

    /// To the photo on screen.
    private func extendSelection(from start: ExtensionStart?) {
        var anchor: Int?
        if let start, start.begins || pipeline.selection.anchor == nil {
            // A photo that a filter no longer keeps leaves the set as the border leaves it: from where it was, then.
            anchor = pipeline.index(of: start.photo.url, name: start.photo.name)
                ?? (pipeline.index >= start.place ? start.place : start.place - 1)
        }
        sayWayBack(pipeline.extendSelection(to: pipeline.index, from: anchor))
        selectedLast = pipeline.currentFile
        selectionMayHaveChanged()
    }

    /// The mouse was pressed in the grid: the photo there shows, and ⌘ takes it into the selection or out of it, Shift takes all
    /// up to it. What a press without them lets go it lets go once it proves a click, not a drag.
    private func gridPressed(at point: CGPoint, _ press: GridPage.Press) -> ImageFile? {
        let before = pipeline.currentFile, start = press == .shift ? extensionStart : nil, photo = grid?.tiles.photo(at: point)
        let wasInView = grid?.shows(pipeline.index) == true
        if let photo { select(photo) }
        pipeline.pressSelection()
        if press == .plain { chosen = photo }
        guard let photo, press != .plain, let place = pipeline.index(of: photo.url, name: photo.name) else { return photo }
        if press == .shift {
            extendSelection(from: start)
            return photo
        }
        // The first one takes the photo with the border along if the user went there in the grid and sees it.
        if pipeline.selection.isEmpty, pipeline.selection.anchor == nil, let before, before == chosen, before != photo, wasInView,
           let i = pipeline.index(of: before.url, name: before.name) {
            pipeline.selection.toggle(i)
        }
        pipeline.selection.toggle(place)
        selectedLast = photo
        selectionMayHaveChanged()
        return photo
    }

    /// `photo` is pulled out of the grid: it goes to another app, with all the others selected if it is one of them. If it is not it
    /// goes alone, and they stay selected: a drag, which may miss, changes no selection.
    private func dragOut(_ photo: ImageFile, pull: Int) {
        guard let grid, handsOutNames() else { return }
        let isSelected = pipeline.index(of: photo.url, name: photo.name).map(pipeline.selection.contains) == true
        let files = isSelected ? selectedPhotos() : [photo]
        // Of those that come along the ones in view, whose pictures are there.
        var under = [photo]
        for (file, _) in grid.tiles.photosInView where isSelected && under.count < min(DragPile.most, files.count) {
            guard file != photo, let place = pipeline.index(of: file.url, name: file.name) else { continue }
            if pipeline.selection.contains(place) { under.append(file) }
        }
        let sheets = min(DragPile.most, files.count), scale = grid.window?.backingScaleFactor ?? 2
        let pictures = under.map(grid.tiles.loader.picture) + Array(repeating: nil, count: sheets - under.count)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let pile = DragPile.draw(pictures, scale: scale)
            DispatchQueue.main.async {
                self?.fileActions.handOut(files) { _, urls in
                    guard grid.page.dragOut(urls, pile, pull: pull) else { return .dismissed }
                    return FileActionResult(toast: urls.count == files.count ? nil
                                            : "Dragging \(FileActions.Noun.selected.counted(urls.count, of: files.count))")
                }
            }
        }
    }

    /// The selection is as it was when the mouse was pressed; the next Shift starts from the photo on screen. False when none was.
    @discardableResult
    private func putBackPressed() -> Bool {
        let isSelected = pipeline.selectPressed()
        selectionMayHaveChanged()
        return isSelected
    }

    /// The rectangle drawn in the grid, in points of its page: its photos are selected on their own, with Shift too, or with ⌘
    /// the other way round than they were.
    private func select(in rectangle: CGRect, begins: Bool) {
        if begins {
            putBackPressed()
            if grid?.page.press == .plain { pipeline.selection.clear() }
            pipeline.selection.begin(at: nil)
            enclosed.revision = -1
        }
        enclosed.rectangle = rectangle
        takeEnclosed()
    }

    /// The rectangle holds other photos than before, or the set has others in their places.
    private func takeEnclosed() {
        guard let grid else { return }
        let photos = grid.tiles.layout.ranges(in: enclosed.rectangle)
        guard photos != enclosed.photos || enclosed.revision != pipeline.filesRevision else { return }
        (enclosed.photos, enclosed.revision) = (photos, pipeline.filesRevision)
        pipeline.selection.take(photos, toggling: grid.page.press == .command)
        selectionMayHaveChanged()
    }

    private func rectangleEnded() {
        sayWayBack(pipeline.rememberPressed(replaces: grid?.page.press == .plain))
        titleSelection()
    }

    /// Escape while it is drawn.
    private func cancelRectangle() {
        putBackPressed()
        titleSelection()
    }

    /// Show the selection as it is by now, however it changed: its number in this turn, the photos in the next, and, once it rests,
    /// the title.
    private func selectionMayHaveChanged() {
        guard shownSelection != pipeline.selectionRevision else { return }
        shownSelection = pipeline.selectionRevision
        let count = pipeline.selection.count
        guard gridOpen, let grid, count > 0 || grid.selected > 0 else { return }
        grid.selected = count
        grid.tiles.marksChanged()
        titleSelection()
    }

    /// Setting a title costs the main thread 2–4 ms: 0.15 s after the last change, and never while a rectangle is drawn. VoiceOver
    /// says the number then, and a toast that photos changed on disk are not selected any more, as nothing else shows why.
    private func titleSelection() {
        selectionChanges &+= 1
        let change = selectionChanges
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, change == self.selectionChanges, self.gridOpen, self.grid?.page.isDrawing != true else { return }
            self.titleGrid()
            let changed = self.pipeline.deselectedAsChanged
            if changed != self.saidChanged { self.sayDeselected(changed, "their files have changed") }
            self.saidChanged = changed
            let count = self.pipeline.selection.count
            guard count != self.saidSelection else { return }
            self.saidSelection = count
            self.voiceOver?.selectionChanged(count == 0 ? "Nothing selected" : "\(Self.grouped(count)) selected")
        }
    }

    // MARK: Resume (#100)

    /// Remember the photo on screen for the folder browsed: at a pause, when the window closes, before another folder
    /// opens and at quit (the app delegate). A folder left on its first photo needs no position, so its own is
    /// forgotten. Nothing for a set of several folders, while the folder lists or may not be listed, for a file its
    /// listing leaves out, while the browse leaves the position as it is (`holdsPosition`: a file opened, a folder whose
    /// photo is not there as it was, until the user moves on), while the window is closed (its close remembered the
    /// photo; only a rescan changes it after, which nobody saw), or with `[view] resume` off; nothing is written when
    /// the photo is the one remembered.
    func rememberPosition() {
        guard let resumeStore, let resumeKey, !holdsPosition, !isClosed, !listingPending,
              refusedListing == nil, let file = pipeline.currentFile, file != unlistedFile,
              !Self.sameStamp(file, rememberedFile), config.resume else { return }
        // One folder, or a folder with its subfolders (#120), whose photos are named by their path under it.
        let root: String?
        switch browseSource {
        case .folder: root = nil
        case .set(let set):
            guard let tree = set.tree else { return }
            root = tree.root.path
        case .none: return
        }
        rememberedFile = file
        // A shuffled slideshow plays the set in another order: the folder's first photo is the first of its own (#123).
        // Folders merged into one timeline (#205) open folder after folder again: any photo is remembered.
        let first = isMerged ? nil
            : filter == nil ? slideshow?.shuffled?.firstInOrder ?? browsingSet.first : browsingSet.first
        resumeStore.remember(first?.url == file.url ? nil : file, key: resumeKey, under: root)
    }

    /// `a` is `b` as it was: the same file with the same size, modification time and file ID.
    private static func sameStamp(_ a: ImageFile, _ b: ImageFile?) -> Bool {
        guard let b else { return false }
        return a.byteSize == b.byteSize && a.modified == b.modified && a.fileID == b.fileID && a.url == b.url
    }

    /// Run `work` on the main thread at the next pause (`pauseDelay` from now, `quietTime` after the last navigation),
    /// with the photo on screen remembered then: the app notes its recent items there, after an open's first frame and
    /// never in a skim.
    func afterPause(_ work: @escaping () -> Void) {
        pausedWork.append(work)
        schedulePause()
    }

    /// Await a pause. Until it comes, macOS may not end the app without asking it to quit, which remembers the photo on
    /// screen (`applicationWillTerminate`).
    private func schedulePause() {
        guard !pauseScheduled else { return }
        pauseScheduled = true
        ProcessInfo.processInfo.disableSuddenTermination()
        DispatchQueue.main.asyncAfter(deadline: .now() + pauseDelay) { [weak self] in self?.pauseCheck() }
    }

    /// Nobody steps through photos just now: the last step is `quietTime` ago.
    var isQuiet: Bool { pipeline.navigation.msSinceNav(now: Trace.now()) >= quietTime * 1000 }

    /// The pause, unless the user navigated within `quietTime`: then a little later.
    private func pauseCheck() {
        let quietMs = quietTime * 1000
        let since = pipeline.navigation.msSinceNav(now: Trace.now())
        if since < quietMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + (quietMs - since) / 1000 + 0.005) { [weak self] in
                self?.pauseCheck()
            }
            return
        }
        pauseScheduled = false
        rememberPosition()
        let work = pausedWork
        pausedWork = []
        for block in work { block() }
        ProcessInfo.processInfo.enableSuddenTermination()
    }

    /// The folder opened at the photo it was left on (photo `index` of `count`): that photo is the one remembered, and a
    /// toast says where browsing resumed and which key goes to the first image, after that photo's first frame
    /// (`resumeToastShown`). Nothing of it runs before the frame, also when the app is running and the photo's decode
    /// lands turns after the listing.
    private func announceResume(at index: Int, of count: Int) {
        rememberedFile = pipeline.currentFile
        // (Nobody asks how the viewer comes back to where it was a moment ago.)
        guard let file = pipeline.currentFile, returnsTo == nil else { return }
        resumeToast = (file, index, count)
        // Already on screen (the folder opened again on it): no new frame of it may come.
        if isShowing(file), shownTier != nil { resumeToastShown(file) }
    }

    /// A frame of `file` was drawn: the resume toast follows in the next main-queue turn (at launch after AppKit's
    /// launch, which `open`'s first frame precedes), if `file` is the photo the folder resumed at. Another photo first
    /// (the user moved on before it was decoded) drops the toast.
    private func resumeToastShown(_ file: ImageFile) {
        guard let toast = resumeToast else { return }
        resumeToast = nil
        guard toast.file == file else { return }
        let generation = openGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.openGeneration else { return }
            // A tree whose subfolders are still listing counts the images so far (#120).
            let count = self.treeListing == nil ? "\(toast.count)" : "\(self.pipeline.files.count)…"
            var text = "Resumed at \(toast.index + 1)/\(count)"
            if let chord = KeyLabels.menuChord(for: .first, in: self.config.keymap) {
                text += " · \(KeyLabels.label(chord)) goes to the first image"
            }
            self.hud.showToast(text, seconds: 3)
        }
    }

    // MARK: Cursor & chrome auto-hide

    func viewerPointerMoved(_: NSView) {
        lastPointerMove = Trace.now()
        if chromeHidden { showChrome() }
        scheduleIdleCheck()
    }

    private func scheduleIdleCheck(after seconds: Double = 1.5) {
        guard idleTimer == nil else { return }
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.idleCheck() }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func idleCheck() {
        idleTimer = nil
        let idle = Trace.ms(since: lastPointerMove)
        if idle < 1500 {
            scheduleIdleCheck(after: (1500 - idle) / 1000 + 0.01)
            return
        }
        guard let window, window.isKeyWindow else { return }
        if isFullscreen {
            NSCursor.setHiddenUntilMouseMoves(true)
        } else {
            let p = window.mouseLocationOutsideOfEventStream
            let inTitlebar = p.y > window.frame.height - 32 && p.y <= window.frame.height && p.x >= 0 && p.x <= window.frame.width
            if !inTitlebar { hideChrome() }
        }
    }

    private var titlebarControls: NSView? { window?.standardWindowButton(.closeButton)?.superview }

    private func hideChrome() {
        guard !chromeHidden, let controls = titlebarControls else { return }
        chromeHidden = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            controls.animator().alphaValue = 0
        }
    }

    private func showChrome() {
        guard chromeHidden else { return }
        chromeHidden = false
        guard let controls = titlebarControls else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            controls.animator().alphaValue = 1
        }
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        stopSlideshow(toast: nil)
        // The metadata window goes with the viewer, and the thumbnail grid; they open again with their keys.
        if metadataOpen { metadataWindow?.close() }
        if gridOpen { grid?.close() }
        rememberPosition()
        leaveCompare(present: false, closing: true)
        stopAnimation()
        exitInstantFullscreen(reorder: false)
        motion.releaseAllKeys()
        motion.stopMomentum()
        pendingZoom = nil  // nobody sees it land; its command is told
        hud.setHelp(nil)
        // Stay resident but give back the big caches; the current image stays for a Dock reopen. Not through
        // `handleMemoryPressure`, which would halve the budgets and pause the preview sweep of the next session.
        isClosed = true
        // Nothing is made for the image list while the window is closed (`syncImageList` resumes it).
        holdThumbnails(true)
        // The renderer's too: the prepared neighbours with their pyramids and fit canvases (each canvas the drawable's
        // size: 155 MB at 6016×3384), the scratch textures. It frees them 20 ms from now, off the main thread, and some
        // hold their pixels last: the pool is drained after that.
        mainRenderer.trim(critical: false)
        let trimmed = DeferredRelease(cachedImages())
        applyPipelineConfig(config)
        trimmed.release(after: 0.05, drainingPool: pipeline.pool)
    }

    /// Minimized: the slideshow stops (nobody sees it; it would decode and present every interval meanwhile).
    func windowDidMiniaturize(_ notification: Notification) {
        stopSlideshow(toast: nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        motion.releaseAllKeys()
        // Its key-up goes to the window in front now.
        endZoomHold()
        pendingChords.removeAll()
        showChrome()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        lastPointerMove = Trace.now()
        keySince = ProcessInfo.processInfo.systemUptime
        gridInFront = false
        scheduleIdleCheck()
        listRefusedAgain()
    }

    /// Back in the viewer or the grid from System Settings, where a folder that was refused may have been allowed: list it
    /// again (off the main thread).
    private func listRefusedAgain() {
        if refusedListing != nil { rescanFolder() }
        if case .set(let set) = browseSource, !set.refused.isEmpty { rescanSet(set.refused) }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        motion.screenChanged()
        animationClock.screenChanged()
        if instantFullscreen != nil, let screen = window?.screen {
            window?.setFrame(screen.frame, display: true)
            rootView.topInset = notchInset(screen)
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        lastPointerMove = Trace.now()
        scheduleIdleCheck()
    }

    // MARK: Folder refresh

    /// Watch the browsed folder (vnode events, debounced 50 ms): `folderChanged` lists it again.
    private func watchFolder() {
        guard case .folder(let folder) = browseSource else {
            folderWatcher = nil
            watchFolders()  // a set of several: each of its folders; a tree: one stream for all of them
            return
        }
        folderWatchers = [:]
        treeWatcher = nil
        if folderWatcher?.directory == folder { return }
        folderWatcher = FolderWatcher(directory: folder) { [weak self] in self?.folderChanged() }
        if folderWatcher == nil { Trace.log("cannot watch \(folder.lastPathComponent)") }
    }

    /// A watcher reports a change of the folder, of folders of the set (`items`) or of the tree (`treeChanges`): it is listed when
    /// `rescanPace` says so. What asks for a listing itself (`rescanFolder`, `rescanSet`) gets it at once. Internal for tests.
    func folderChanged(_ items: [Int] = []) {
        setRescans.formUnion(items)
        rescanPace.changed(at: paceClock())
        listChanges()
    }

    /// A listing that follows from another one (`RescanPace.followUp`): of folders of the set (`items`), or of all there is.
    private func listOnceMore(_ items: [Int] = [], isLook: Bool = false) {
        setRescans.formUnion(items)
        rescanPace.followUp(at: paceClock(), isLook: isLook)
        listChanges()
    }

    /// A command of the user's own (`exec:`) has ended. Only the watchers tell what it did, those of a folder that never rests
    /// up to a second later: they do now, and it is listed.
    private func commandEnded() {
        rescanPace.startOver(at: paceClock())
        folderWatcher?.reportNow()
        for watcher in folderWatchers.values { watcher.reportNow() }
        listChanges()
    }

    /// Lists what waits, or looks again when it may be listed (internal for tests).
    func listChanges() {
        let now = paceClock()
        let pause = quietTime - pipeline.navigation.msSinceNav(now: now) / 1000
        guard let wait = rescanPace.wait(at: now, pause: pause) else { return }
        guard wait > 0 else { return listChangesNow() }
        paceCheck.comes(in: wait + 0.005) { [weak self] in self?.listChanges() }
    }

    private func listChangesNow() {
        rescanPace.begins(at: paceClock())
        if case .set = browseSource { rescanSet([]) } else { rescanFolder() }
    }

    /// The user steps, and changes wait for a pause: after so many steps, or before the last photo, they are listed without one,
    /// in a turn of its own once this step is on its way to the screen.
    private func listAfterStep() {
        let left = pipeline.navigation.direction > 0 ? pipeline.files.count - 1 - pipeline.index : pipeline.index
        guard rescanPace.isDueAfterStep(at: paceClock(), photosLeft: left) else { return }
        DispatchQueue.main.async { [weak self] in
            if let self, self.rescanPace.isWaiting { self.listChangesNow() }
        }
    }

    /// A listing brought photos into `folders` that were written less than `settleMs` before: when it caught one halfway, nothing
    /// tells of its end (no folder changes with it), and its capture time and its small picture would stay those of a part. So
    /// the folders are listed once more when that time has passed.
    private func lookAgain(at folders: Set<String>) {
        guard !folders.isEmpty, rescanPace.interval > 0 else { return }
        foldersToLookAt.formUnion(folders)
        nextLook.comes(in: rescanPace.untilNextLook(settle: pipeline.config.tuning.settleMs / 1000)) { [weak self] in
            guard let self else { return }
            let folders = self.foldersToLookAt
            self.foldersToLookAt = []
            self.looksAgain = true
            guard case .set(let set) = self.browseSource else { return self.listOnceMore(isLook: true) }
            self.listOnceMore(folders.compactMap(set.folderItem(atPath:)), isLook: true)
        }
    }

    /// What a rescan's listing is compared with, taken on the main thread as it begins; the browsing set itself goes to
    /// the listing thread as array references (`browsingSnapshot`, O(1)), never back. Another session or a file action
    /// since (each bumps `listingEpoch`) makes the result stale. Anything else that changes the set changes only stamps
    /// (the pipeline's `stat`) or the filtered set (the picks-only view's included), never its files: one folder's new
    /// set is its listing, whatever changed meanwhile, while a set of several keeps the folders it did not list as they
    /// were (`revision`).
    private struct RescanBase {
        let generation: Int
        let epoch: Int
        let revision: Int
        let unlisted: ImageFile?
        let shown: ImageFile?
        /// When it began, by the wall clock: photos written just before may not be whole (`lookAgain`).
        let time: TimeInterval
    }

    private func rescanBase() -> RescanBase {
        RescanBase(generation: openGeneration, epoch: listingEpoch, revision: pipeline.filesRevision,
                   unlisted: Self.following(FileActions.renamesInFlight, unlistedFile), shown: pipeline.currentFile,
                   time: Date().timeIntervalSince1970)
    }

    /// The browsing set for the listing thread: the pipeline's files, or while a filter is on every file and the
    /// filtered set, whose newer stamps `merged` puts back there.
    private var browsingSnapshot: (files: [ImageFile], view: [ImageFile]?) {
        filter != nil ? (allFiles, pipeline.files) : (pipeline.files, nil)
    }

    /// The browsing set as `browsingSnapshot` had it, with the filtered set's newer stamps (`PickSet.merge`): off the
    /// main thread.
    private static func merged(_ snapshot: (files: [ImageFile], view: [ImageFile]?)) -> [ImageFile] {
        guard let view = snapshot.view else { return snapshot.files }
        var all = snapshot.files
        PickSet.merge(view, into: &all)
        return all
    }

    /// The rescans whose listing was compared with the browsing set (internal for tests): how many, how many replaced
    /// it, how many were compared on the main thread (none: #148), and the main thread's share of the last one, freeing
    /// what its result still held there included (`take`).
    private(set) var rescanStats = RescanStats()
    struct RescanStats {
        var compared = 0
        var changed = 0
        var comparedOnMainThread = 0
        var mainThreadMs = 0.0
    }

    /// Re-list the browsed folder off the main thread, and compare the listing there with the browsing set as it was
    /// when the listing began (#148): the main thread takes what changed (additions, removals, renames, new versions),
    /// keeping the photo on screen, or nothing. The app's own moves, trashes and undos come back as such folder events:
    /// the set already reflects them. At once: the watchers go by `rescanPace` (`folderChanged`).
    func rescanFolder() {
        if case .set = browseSource { return rescanSet() }
        // A tree's subfolders are still listing: its set is not whole yet, and is listed again once it is. A batch takes
        // files out of the folder or puts them back: its end lists the folder again (`.batchEnded`), not each of its
        // folder events halfway.
        guard treeListing == nil, !holdsRescans, slideshow?.shuffled == nil else {
            rescanQueued = true
            return
        }
        guard case .folder(let folder) = browseSource else { return }
        guard !listingPending, !rescanInFlight else {
            rescanQueued = true
            return
        }
        rescanInFlight = true
        rescanPace.covered()
        let base = rescanBase()
        // The photo on screen, under its new name when the app renamed it (#125).
        let renames = FileActions.renamesInFlight
        let shown = Self.following(renames, base.shown)
        let renamed = !landedRenames.isEmpty
        let snapshot = browsingSnapshot
        let refused = refusedListing != nil  // a folder that was refused lists now: its set, whatever it holds
        let config = self.config
        let made = madeFolders
        let settle = pipeline.config.tuning.settleMs / 1000
        // A folder opened with its subfolders that browses as one folder (#120): it becomes a tree once it has a
        // subfolder the tree lists (an import made one). One refused until now that has such subfolders opens again
        // once it lists: its subfolders are listed as at any open (first images first, its position).
        let asTree = openedTree == folder && config.recursive
        let bounds = treeBounds
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let browsing = Self.merged(snapshot)
            var since: FSEventStreamEventId?
            var reopens = false
            var rescan: Rescan?
            if asTree {
                var skips = FolderTree.Skips(config)
                skips.formUnion(made)
                since = TreeWatcher.currentEvent  // before the subfolders are listed: what changes in them meanwhile shows
                let relisted = try? FolderTree.relisted(folder, browsing: browsing, skips: skips, unlisted: base.unlisted,
                                                        growing: !refused, maximumImages: bounds.images,
                                                        maximumFolders: bounds.folders)
                reopens = refused && relisted?.hasSubfolders == true
                rescan = reopens ? nil : relisted.map { relisted in
                    relisted.tree.map { Rescan(tree: $0, browsing: browsing, unlisted: base.unlisted, shown: shown, always: renamed) }
                        ?? Rescan(folder: relisted.files, browsing: browsing, unlisted: base.unlisted, shown: shown,
                                  always: refused || renamed)
                }
            } else {
                rescan = (try? FolderScanner.scan(folder)).map {
                    Rescan(folder: $0, browsing: browsing, unlisted: base.unlisted, shown: shown, always: refused || renamed)
                }
            }
            // A folder that cannot be listed after a rename (#125) keeps its photos (`Rescan.kept`).
            let keeps = renamed && rescan == nil && !reopens
            if keeps {
                let kept = FolderScanner.order.sort(Rescan.kept(browsing, renames))
                rescan = Rescan(set: [], browsing: kept, in: BrowseSet(items: [.folder(folder)]), unlisted: base.unlisted,
                                shown: shown, always: !kept.isEmpty)
            }
            let result = RescanHandover(rescan), written = rescan?.folders(writtenWithin: settle, now: base.time) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                let started = Trace.now()
                guard base.generation == self.openGeneration else { return self.take(result, since: started) { _ in nil } }
                self.rescanInFlight = false
                self.lookAgain(at: written)
                if reopens, self.refusedListing != nil {
                    self.rescanQueued = false
                    // Closed meanwhile (#154), minimized or hidden: `open` would order the window in, so nothing
                    // opens out of sight. The window says the folder is refused until it is key again, which lists
                    // the folder again and opens it then.
                    guard self.window?.isVisible == true else {
                        Trace.log("folder readable now: \(folder.lastPathComponent), opened once the window is back")
                        return
                    }
                    Trace.log("folder readable now: \(folder.lastPathComponent), opened again with its subfolders")
                    return self.open([folder])
                }
                // A file action during the scan: the listing may still hold a file just moved away, or a pair halfway.
                let current = base.epoch == self.listingEpoch && !self.hasPhotosHalfway
                if current { self.noneOutdated() }
                self.take(result, since: started) {
                    guard current else { return nil }
                    return keeps ? self.applyRescan($0, of: nil, shown: base.shown)
                        : self.applyFolderRescan($0, of: folder, since: since, shown: base.shown)
                }
                // Stale, or changes arrived meanwhile: list again.
                if self.rescanQueued || !current {
                    self.rescanQueued = false
                    self.rescanFolder()
                }
            }
        }
    }

    /// The main thread's part of a rescan of the folder browsed alone (`applyRescan`). A folder opened with its
    /// subfolders whose rescan found subfolders the tree lists (#120) browses as a tree from now on, watched by one
    /// stream from `since`, the event taken before they were listed.
    private func applyFolderRescan(_ rescan: Rescan, of folder: URL, since: FSEventStreamEventId?,
                                   shown: ImageFile?) -> Bool {
        guard let set = rescan.set else {
            treeStats.capped = false  // it has no subfolder that a bound could leave out
            return applyRescan(rescan, of: folder, shown: shown)
        }
        Retired.release(browseSource)
        browseSource = .set(set)
        treeEvent = since ?? Self.sinceNow
        watchFolder()
        if set.spansFolders { refreshNames() }
        Trace.log("tree: \(folder.lastPathComponent) has subfolders now, \(set.items.count) folders")
        let replaced = applyRescan(rescan, of: nil, shown: shown)
        if !replaced { updateHUD() }
        treeRegrown(set)
        return replaced
    }

    /// The main thread's part of a rescan's result, from `started`, when its turn began: `apply` takes the result when
    /// it is current (true: it replaced the browsing set; nil: stale), and the sets it does not take are freed off the
    /// main thread. The result's last reference here goes before that share is measured, so the span counts whatever
    /// the result still holds and frees on the main thread. Counted (tests) and traced.
    private func take(_ result: RescanHandover, since started: UInt64, apply: (Rescan) -> Bool?) {
        let taken: (replaced: Bool, onMainThread: Bool)?
        do {
            guard let rescan = result.take() else { return }
            taken = apply(rescan).map { ($0, rescan.comparedOnMainThread) }
            if rescan.holdsFiles { Retired.release(rescan) }
        }
        guard let taken else { return }
        pipeline.recheckShown()
        rescanStats.compared += 1
        if taken.replaced { rescanStats.changed += 1 }
        if taken.onMainThread { rescanStats.comparedOnMainThread += 1 }
        rescanStats.mainThreadMs = Trace.ms(since: started)
        Trace.log(String(format: "rescan compared %@ the main thread: %@, main thread %.3f ms",
                         taken.onMainThread ? "on" : "off", taken.replaced ? "new set" : "nothing changed",
                         rescanStats.mainThreadMs))
        takeWaitingUndos()
    }

    /// The main thread's part of a rescan, whose result was made and compared off it (`Rescan`); true when it replaced
    /// the browsing set. `shown`: the photo on screen as the listing began (`folder` nil: a set of several, whose
    /// folders `applySetRescan` took, or a folder that could not be listed).
    private func applyRescan(_ rescan: Rescan, of folder: URL?, shown: ImageFile?) -> Bool {
        let oneOfMany = !listingEndsBatch  // an import, folders merged by capture time
        listingEndsBatch = false
        // The app's own renames (#125): each photo keeps what is decoded and known of it under its new name. This listing
        // began after the last of them (`listingEpoch`) and has the names of them all (`setRescans` keeps the folders of one that
        // went stale; one that could not be listed has its photos by their new names): none is left for a later one. It is a
        // new set, also when the names are as they were (`always`).
        let renamed = takeRenames()
        defer { renamesFiles = false }  // the metadata sweep goes on, with the set that has the new names (`readPicks`)
        let current = pipeline.currentFile
        // A folder that was refused lists now (allowed in System Settings, its permissions changed): browse it, and
        // watch it, which needed the same access.
        if refusedListing != nil, let folder {
            refusedListing = nil
            watchFolder()
            Trace.log("folder readable now: \(folder.lastPathComponent)")
        }
        var outcome = rescan.outcome
        let opened = unlistedFile
        // Opened before its folder listed it: nothing but this listing asks for its tags and its metadata.
        let joined = opened != nil && rescan.listsUnlisted
        let looked = looksAgain
        looksAgain = false
        if let unlisted = opened, rescan.listsUnlisted || unlisted != Self.following(renamed, current) {
            unlistedFile = nil  // listed now, or the user moved on: it leaves the set with this listing
            if let without = rescan.withoutUnlisted { outcome = without }
        }
        guard case .changed(let files, let place) = outcome else {
            if joined || looked { readNewPicks() }  // decoded meanwhile, it has the size and date listed: no new set
            return false
        }
        if files.isEmpty {
            showEmpty(folder)
            return true
        }
        // Found off the main thread for the photo on screen as the listing began (renamed in Finder, by another app:
        // the same file under its new name stays on screen); the user may have moved on since.
        let index = current == shown ? place : Rescan.place(of: Self.following(renamed, current), in: files)
        let around = nearPhotos().map { Self.following(renamed, $0) }
        var ended: String?
        if let filter {
            // The filtered set follows the new listing: the photos the filter keeps, and the photo on screen if it is
            // still there.
            let before = allFiles
            Retired.release(allFiles)
            allFiles = files
            let kept = index.map { files[$0] }
            let set = picks.subset(of: files, by: filter, keeping: kept)
            if set.files.isEmpty {
                // The last photo it kept (and the photo on screen) left the folder: every photo again, at the photo on
                // screen's place in the folder (the pipeline's index was a place in the filtered set).
                ended = filter == .picks ? "No picks left: all photos" : "Nothing left in \(filterName): all photos"
                self.filter = nil
                filterName = ""
                allFiles = []
                let place = current.flatMap { before.firstIndex(of: $0) } ?? 0
                pipeline.setFiles(files, index: index ?? min(place, files.count - 1), keepingDirection: true,
                                  renamed: renamed, oneOfMany: oneOfMany)
            } else {
                let inSet = set.kept ?? nextStaying(in: set.files, renamed) ?? min(pipeline.index, set.files.count - 1)
                pipeline.setFiles(set.files, index: inSet, keepingDirection: true, renamed: renamed, oneOfMany: oneOfMany)
            }
        } else {
            // The photo on screen may have gone (another app moved it): the one in its place shows, or the one beside it in
            // its burst (`nextStaying`), and the direction of travel stays.
            pipeline.setFiles(files, index: index ?? nextStaying(in: files, renamed) ?? min(pipeline.index, files.count - 1),
                              keepingDirection: true, renamed: renamed, oneOfMany: oneOfMany)
        }
        if let current, pipeline.currentFile != current { showsPair(ofRAW: current.name) }
        if let opened { take(rescan.unlistedNow, openedAs: opened) }
        if pipeline.currentFile != current {
            beginNavigation()
        } else if nearPhotos() != around {
            prepareNewNeighbours()
        }
        keepShown(renamed)
        // The message was about the previous state (an empty folder, a removed file's error); `presentCurrent`
        // shows the current file's error again if it still has one.
        hud.setMessage(nil)
        presentCurrent()
        updateHUD()
        if let ended { hud.showToast(ended) }
        // New files may carry tags: read them. A rename gives files new names, and a batch other marks: a read that runs has the
        // old ones.
        if renamed.isEmpty, picksToRead.isEmpty { readNewPicks() } else { readPicks() }
        Trace.log("folder rescanned: \(files.count) files")
        return true
    }

    /// The set lists the photo on screen by the name the app gave it (`renames`, #125): it stays as it is, its zoom and pan,
    /// its rotation and a playing animation included, and so do the panes of compare mode.
    private func keepShown(_ renames: [URL: URL]) {
        guard !renames.isEmpty else { return }
        let revision = contentRevision
        compare?.follow(renames) { RenderKey(url: $0.url, revision: revision) }
        guard let shown = shownFile, let file = pipeline.currentFile, file != shown, renames[shown.url] == file.url else { return }
        shownFile = file
        if zoomHold?.file == shown { zoomHold?.file = file }
        if faceCursor?.url == shown.url { faceCursor?.url = file.url }
        if compare == nil { mainRenderer.rename(key: RenderKey(url: file.url, revision: revision)) }
        // What a zoom waits for is asked for again: its answer would be of the old name.
        if pendingZoom?.url == shown.url { landZoom() }
        guard let player, player.url == shown.url else { return }
        player.url = file.url
        guard player.timing == nil else { return }
        stopAnimation()  // it may have looked for the file under its old name
        startAnimationIfNeeded(file)
    }

    /// `file` under its new name when `renames` (old URL to new) has it.
    private static func following(_ renames: [URL: URL], _ file: ImageFile?) -> ImageFile? {
        renames.isEmpty ? file : file?.following(renames)
    }

    // MARK: Several folders and files (#91)

    /// The folders of a set of several, each watched on its own, by item.
    private var folderWatchers: [Int: FolderWatcher] = [:]
    /// Folders of the set to list again: their watcher fired, they were refused, a file of the set was opened.
    private var setRescans: Set<Int> = []
    /// The files batches left in place or put back (`.batchEnded`), in a set that opened files on their own (#91): no
    /// folder listing shows those, so the next rescan of the set looks at each of them that is such a file (one `stat`).
    /// Kept as the batches' lists: their items are found on the listing's thread.
    private var setFilesBack: [[URL]] = []
    /// A merged set's capture times or clock offsets changed (#205): its next rescan sorts it again, listed or not.
    private var setReorders = false
    /// The next listing ends a batch (`.batchEnded`; its undo brings thousands of photos back): when the photo on screen
    /// stays, its new neighbours are prefetched at once, as no other listing follows (`ImagePipeline.setFiles(oneOfMany:)`).
    private var listingEndsBatch = false
    /// `listingEpoch` when the set began to show: a file action since then changed what the listing in flight hands
    /// over (a file moved away would come back), which then lists again.
    private var setListingEpoch = 0
    /// The set's first image (or the file opened first) is on screen: the whole listing keeps it there.
    private var setShown = false
    /// The URLs of a set that opened on a file, until it is listed: that file's folder may be among them (`awaitsCompanions`).
    private var urlsOpenedOnFile: [URL] = []
    /// What the app took away since the open, while its listing was under way, and did not put back: the listing may have it
    /// (`applyListing`, `applySetListing`, `appendTreeBatch`).
    private var takenWhileListing: [ImageFile] = []
    /// What an undo brought back since then: the listing may not have it.
    private var restoredWhileListing: [ImageFile] = []
    /// What a folder of the set that did not list says, and how to allow it: a toast when the set lists, the message of a
    /// set left without images.
    private var setRefusal: String?
    /// A vnode watcher holds a descriptor: a set of more folders watches the first ones (the others list again when a
    /// file of the set is opened).
    static let maximumWatchedFolders = 64

    /// What the last rescan of the set listed and whose files it replaced (by item): a change lists only its folder, and
    /// a folder whose files did not change leaves the set alone.
    private(set) var lastSetRescan = SetRescan()
    struct SetRescan: Equatable {
        var serial = 0
        var listed: [Int] = []
        var replaced: [Int] = []
    }

    /// Several URLs: the images of every folder and file among them, item after item (`BrowseSet`). First pixel first:
    /// the first image file before any folder (a video or a document may come before it) decodes before anything is
    /// listed; else the first folder is listed first, and its first image decodes while the rest is listed. Nothing per
    /// URL on the main thread: the set's shape and the image files before its first folder come from another thread
    /// (`applyUnlistedSet`), then the whole set. At launch the first image (or folder) is in this turn, as one file's or
    /// folder's is.
    private func openSet(_ urls: [URL], generation: Int, opened: UInt64, front: Bool) {
        Retired.release(browseSource)  // the previous set's lookups are freed off the main thread
        browseSource = .set(BrowseSet(items: []))
        folderWatcher = nil
        folderWatchers = [:]
        setRescans = []
        setFilesBack = []
        setRefusal = nil
        let first = returnsTo ?? urls.lazy.prefix { !$0.hasDirectoryPath }.first(where: FolderScanner.isSupported)
        setShown = first != nil
        urlsOpenedOnFile = first == nil ? [] : urls
        if let first {
            beginNavigation()
            replaceFiles([Self.placeholder(for: first)], index: 0)
        }
        setListingEpoch = listingEpoch
        if front {
            showWindow(nil)
            makeKeyAndOrderFront()
        }
        hud.setMessage(nil)
        let synchronous = presentsSynchronously
        if synchronous { CATransaction.flush() }
        var lister = BrowseSet.Lister(urls)
        let fileFirst = setShown
        if fileFirst {
            presentCurrent()
            if synchronous { presentFirstFrameNow() }
        } else if synchronous, let images = lister.firstImages() {
            showFirstImages(images, opened: opened)
            presentFirstFrameNow()
        }
        updateHUD()
        listSet(lister, urls: urls, unlisted: true, firstImages: !fileFirst && !synchronous, generation: generation,
                opened: opened)
    }

    /// List the set off the main thread: its first folder as soon as it is listed (`firstImages`), then all of it. The
    /// set's shape from its URLs (`unlisted`) is built alongside, on another thread: it needs no file-system access and
    /// is ready long before the listing (3,000 files: ~8 ms against ~28 ms), which it does not delay.
    private func listSet(_ lister: BrowseSet.Lister, urls: [URL], unlisted: Bool, firstImages: Bool, generation: Int,
                         opened: UInt64) {
        if unlisted {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let set = BrowseSet(unlisted: urls)
                let leading = set.leadingFiles()
                DispatchQueue.main.async {
                    guard let self, generation == self.openGeneration, self.listingPending else { return }
                    self.applyUnlistedSet(set, leading: leading, opened: opened)
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, beforeListingRest] in
            var lister = lister
            if firstImages, let images = lister.firstImages() {
                DispatchQueue.main.async {
                    guard let self, generation == self.openGeneration, self.listingPending else { return }
                    self.showFirstImages(images, opened: opened)
                }
            }
            beforeListingRest?()
            let listing = lister.finish()
            // Built here, with the listing: naming a volume's switch asks the volume for its type.
            let refusal = listing.failures.first.map { Self.unreadableToast($0.error, folder: $0.folder) }
            DispatchQueue.main.async {
                guard let self, generation == self.openGeneration else { return }
                self.applySetListing(listing, refusal: refusal, urls: urls, generation: generation, opened: opened)
            }
        }
    }

    /// The first folder of the set is listed: its first image decodes now, while the rest is listed.
    private func showFirstImages(_ images: [ImageFile], opened: UInt64) {
        beginNavigation()
        replaceFiles(images, index: 0)
        setShown = true
        outdated = Self.folder(images.first?.url.deletingLastPathComponent(), of: changedMeanwhile)
        setListingEpoch = listingEpoch
        presentCurrent()
        updateHUD()
        Trace.log(String(format: "first folder listed: %d files, %.1f ms after open", images.count, Trace.ms(since: opened)))
    }

    /// The set's shape from its URLs, before anything is stat'ed: the HUD names the folders, a file action knows what is
    /// part of the set, and the image files before the first folder browse already (several files dropped together:
    /// all of them), around the one on screen.
    private func applyUnlistedSet(_ set: BrowseSet, leading: [ImageFile], opened: UInt64) {
        guard case .set(let current) = browseSource, current.items.isEmpty else { return }
        browseSource = .set(set)
        if leading.count > 1, setListingEpoch == listingEpoch, pipeline.files.count == 1,
           let shown = pipeline.currentFile, let index = leading.firstIndex(of: shown) {
            pipeline.setFiles(leading, index: index)
            Trace.log(String(format: "%d files browse before they are listed, %.1f ms after open", leading.count,
                             Trace.ms(since: opened)))
        }
        updateHUD()
    }

    /// The whole set is listed: browse it, on the image on screen if the set showed one already. A folder that did not list
    /// says so in a toast; a set left without images says it in its message, as one folder does.
    private func applySetListing(_ listing: BrowseSet.Listing, refusal: String?, urls: [URL], generation: Int,
                                 opened: UInt64) {
        guard setListingEpoch == listingEpoch else {
            setListingEpoch = listingEpoch
            return listSet(BrowseSet.Lister(urls), urls: urls, unlisted: false, firstImages: false, generation: generation,
                           opened: opened)
        }
        let started = Trace.now()
        browseSource = .set(listing.set)
        outdated = []  // asked of each of its folders now (`landed`)
        setRefusal = refusal
        Retired.release(urlsOpenedOnFile)
        urlsOpenedOnFile = []
        // Without what the app took away meanwhile (#217): no rescan looks at the files opened on their own. (One that another
        // app took is listed as a file that cannot be read.) Its item stays in the set, where an undo puts it back.
        let files = takenWhileListing.isEmpty ? listing.files : withoutTaken(listing.files[...])
        takenWhileListing = []
        // A rename (#125) may have ended while the set was listed (its undo: F2 is refused until then): the image on screen
        // is listed under its new name with its folder, or still under the old one as a file opened on its own.
        let current = setShown ? pipeline.currentFile : nil
        let index = [Self.following(FileActions.renamesInFlight, current), current].lazy.compactMap { $0 }
            .compactMap { listing.set.index(of: $0.url, in: files) }.first ?? 0
        applyListing((.success((files, index, false)), nil, nil, .none, nil), urls: urls, singleFile: false, opened: opened)
        if let refusal, !files.isEmpty { hud.showToast(refusal, seconds: Self.accessDeniedToastSeconds) }
        Trace.log(String(format: "set listed: %d items, %d files, main thread %.2f ms", listing.set.items.count,
                         files.count, Trace.ms(since: started)))
    }

    /// Finder (or a drop) opened a file of the set that the set does not list: one saved into a folder of the set since
    /// (a folder past the watched ones, or before its watcher's rescan), or a file opened with the set that came back.
    /// It shows within the set, at its place, and its folder lists again (which brings its size and date); a file the
    /// listing leaves out (a hidden one) stays while it is on screen, as in one folder. The main thread only looks it up
    /// (no file-system access). False when `url` is not part of the set: it opens on its own.
    private func openUnlistedFileOfSet(_ url: URL) -> Bool {
        guard case .set(let set) = browseSource, !listingPending, !url.hasDirectoryPath, let k = set.item(of: url) else {
            return false
        }
        let folder: URL?
        switch set.items[k] {
        case .folder(let directory): folder = directory
        case .file: folder = nil
        }
        // Spelled as the set lists its folder (opened through a link, say): the folder's listing finds it.
        let file = Self.placeholder(for: folder?.appendingPathComponent(url.lastPathComponent, isDirectory: false) ?? url)
        if filter != nil { clearFilter(toast: "All photos") }
        var files = pipeline.files
        guard let index = set.insertionIndex(for: file, in: files) else { return false }
        files.insert(file, at: index)
        listingEpoch &+= 1  // a rescan in flight may have listed the folder before the file was there: list it again
        if folder != nil {
            unlistedFile = file
            outdated.insert(k)
        }
        showWindow(nil)
        makeKeyAndOrderFront()
        hud.setMessage(nil)
        beginNavigation()
        setFiles(files, index: index, change: .inserted(index))
        presentCurrent()
        updateHUD()
        if folder != nil { rescanSet([k]) }
        Trace.log("opened \(file.name) within the set, which did not list it")
        return true
    }

    /// The set spans several folders: the HUD names the folder of the image on screen.
    private var spansFolders: Bool {
        if case .set(let set) = browseSource { return set.spansFolders }
        return false
    }

    /// The folders of the set are one timeline by capture time (#205).
    private var isMerged: Bool {
        if case .set(let set) = browseSource { return set.isMerged }
        return false
    }

    /// The set's next rescan merges its folders into one timeline (#205): `[general] merge_folders` with a capture-time
    /// order, once every capture time is read. A set merged already stays so while the sweep reads photos that joined
    /// it, which follow the others until then.
    private var mergesFolders: Bool {
        config.mergeFolders && sortsByCapture && FolderScanner.captures != nil && (isMerged || pipeline.isMetadataComplete)
    }

    /// The name of `file`, after its folder's when the set spans several folders (`Trip › IMG_0042.jpg`); in a tree
    /// (#120), after its folder's path under the folder opened (`Ceremony/Card A › IMG_0042.jpg`), the opened folder's
    /// own images after its name.
    private func displayName(of file: ImageFile) -> String {
        guard case .set(let set) = browseSource, set.spansFolders else { return file.name }
        if let tree = set.tree, let k = set.item(of: file.url) { return tree.label(of: k) + " › " + file.name }
        return BrowseSet.folderName(of: file.url) + " › " + file.name
    }

    /// The message of a set of several without images, or of a tree's (`No images in “Wedding”`).
    private static func noImages(in set: BrowseSet) -> String {
        let folders = set.folders
        let place = folders.count == 1 || set.tree != nil
            ? "“\(folders[0].url.lastPathComponent)”" : "these \(folders.count) folders"
        return "No images in \(place)\nDrop images here or press ⌘O"
    }

    /// Watch each folder of the set that lists (the first `maximumWatchedFolders`): a change lists that folder again.
    /// A tree's folders are watched by one stream (`watchTree`).
    private func watchFolders() {
        guard case .set(let set) = browseSource else {
            folderWatchers = [:]
            treeWatcher = nil
            return
        }
        if let tree = set.tree { return watchTree(tree) }
        treeWatcher = nil
        for (k, url) in set.folders where folderWatchers[k] == nil && !set.refused.contains(k) {
            guard folderWatchers.count < Self.maximumWatchedFolders else {
                Trace.log("watching \(Self.maximumWatchedFolders) of \(set.folders.count) folders")
                return
            }
            folderWatchers[k] = FolderWatcher(directory: url) { [weak self] in self?.folderChanged([k]) }
            if folderWatchers[k] == nil { Trace.log("cannot watch \(url.lastPathComponent)") }
        }
    }

    /// List folders of the set again off the main thread (by item; all of them by default), one batch at a time, and
    /// merge what changed into the set there (`Rescan(set:)`), compared with the set as it was when the listing began:
    /// the main thread takes the result (`applySetRescan`). Folders merged into one timeline (`mergesFolders`, #205) are
    /// merged again there; that alone, or the end of it, lists nothing (`rescanSet([])`).
    private func rescanSet(_ folders: [Int]? = nil) {
        // A tree's subfolders are still listing: its set is not whole yet. The folders of it that are named are listed
        // again once it is (their items stay), every folder when none is named. Items of any other set (a watcher of the
        // set opened before) are not its folders.
        guard treeListing == nil else {
            guard let folders, !folders.isEmpty else {
                rescanQueued = true
                return
            }
            if case .set(let set) = browseSource, set.tree != nil {
                setRescans.formUnion(folders.lazy.filter(set.items.indices.contains))
            }
            return
        }
        guard case .set(let set) = browseSource else { return }
        guard !listingPending else {
            rescanQueued = true
            return
        }
        setRescans.formUnion(folders ?? set.folders.map(\.item))
        // A batch's end lists every folder of the set again (`rescanFolder`). A rename (#125) or a photo moving with its
        // companions (#107) holds these until it is done (`resumeHeldRescans`; a tree keeps its changes by path). Every folder
        // (another order) is held by item too: a rescan in flight as the rename began clears `rescanQueued` when it lands.
        guard !holdsRescans, slideshow?.shuffled == nil else { return }
        guard !rescanInFlight else {
            rescanQueued = true
            return
        }
        // A tree's changes are kept by path until now: a rescan in flight may have changed its folders.
        if set.tree != nil { setRescans.formUnion(takeTreeChanges(in: set)) }
        // Only the set's own items are listed (`set.list(k)` reads `items[k]`).
        let batch = setRescans.filter(set.items.indices.contains).sorted()
        setRescans.removeAll()
        let back = setFilesBack
        setFilesBack = []
        // After a rename (#125) also with nothing to list (files alone): what waits for its names goes on.
        let renames = FileActions.renamesInFlight
        let always = !landedRenames.isEmpty
        let merges = mergesFolders
        let reorders = merges != set.isMerged || (merges && setReorders)
        setReorders = false
        guard !batch.isEmpty || !back.isEmpty || always || reorders else { return }
        rescanInFlight = true
        rescanPace.covered()
        let base = rescanBase()
        let shown = Self.following(renames, base.shown)
        let snapshot = browsingSnapshot
        let isTree = set.tree != nil
        let bounds = treeBounds
        // What a tree leaves out, worked out on the listing's thread (a walk of the keymap).
        let config = self.config
        let made = madeFolders
        let settle = pipeline.config.tuning.settleMs / 1000
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Files of the set opened on their own that the app renamed: no folder listing shows them either.
            let (set, renamed) = set.following(renames)
            // A tree's folders are listed with their subfolders (#120): one made, removed or renamed regrows the tree.
            func list(_ k: Int) -> Result<FolderTree.Listing, Error> {
                isTree ? set.listTree(k) : set.list(k).map { FolderTree.Listing(files: $0, subfolders: []) }
            }
            var listed = batch.map { (item: $0, result: list($0)) }
            if !back.isEmpty || !renamed.isEmpty {
                // The set's own files that a batch left in place or put back, or renamed: each looked at where it is now.
                var files = Set(renamed)
                for urls in back {
                    for url in urls {
                        guard let k = set.item(of: url), case .file = set.items[k] else { continue }
                        files.insert(k)
                    }
                }
                files.subtract(batch)
                if !files.isEmpty {
                    listed += files.map { (item: $0, result: list($0)) }
                    listed.sort { $0.item < $1.item }
                }
            }
            // The photo on screen left its folder for another folder of the set (a Finder move, which both see): that
            // folder lists in this batch too, so the photo stays on screen at its new place, as a rename keeps it within
            // one folder, whichever folder's watcher fires first.
            if let shown, let k = set.item(of: shown.url),
               case .success(let listing)? = listed.first(where: { $0.item == k })?.result,
               let to = set.folder(whereMoved: shown, from: listing.files), !batch.contains(to) {
                listed.append((to, list(to)))
                listed.sort { $0.item < $1.item }
            }
            let refusal = listed.lazy.compactMap { entry -> String? in
                guard case .failure(let error) = entry.result, case .folder(let folder) = set.items[entry.item] else {
                    return nil
                }
                return Self.unreadableToast(error, folder: folder)
            }.first
            let items = listed.map(\.item)
            var browsing = Self.merged(snapshot)
            let unread = listed.compactMap { entry -> Int? in
                if case .failure = entry.result { return entry.item } else { return nil }
            }
            if !renames.isEmpty, !renamed.isEmpty || !unread.isEmpty {
                // Those files, and the photos of a folder that could not be listed.
                browsing = Rescan.kept(browsing, renames)
                if set.isMerged { browsing = set.apart(browsing) }  // folder after folder (#205), as `range(of:in:)` has them
                for k in unread {
                    let range = set.range(of: k, in: browsing)
                    browsing.replaceSubrange(range, with: FolderScanner.order.sort(Array(browsing[range])))
                }
            }
            var skips = FolderTree.Skips()
            if isTree {
                skips = FolderTree.Skips(config)
                skips.formUnion(made)
            }
            let regrown = isTree
                ? FolderTree.regrown(set, listed: listed, browsing: browsing, skips: skips, unlisted: base.unlisted,
                                     maximumImages: bounds.images, maximumFolders: bounds.folders) : nil
            let rescan = regrown.map {
                Rescan(tree: $0, browsing: browsing, unlisted: base.unlisted, shown: shown, always: always, merges: merges)
            } ?? Rescan(set: listed.map { ($0.item, $0.result.map(\.files)) }, browsing: browsing, in: set,
                        unlisted: base.unlisted, shown: shown, renamed: !renamed.isEmpty, always: always, merges: merges)
            let result = RescanHandover(rescan), written = rescan.folders(writtenWithin: settle, now: base.time)
            DispatchQueue.main.async {
                guard let self else { return }
                let started = Trace.now()
                guard base.generation == self.openGeneration else { return self.take(result, since: started) { _ in nil } }
                self.rescanInFlight = false
                self.lookAgain(at: written)
                // The folders not listed again keep their files as the set had them when the listing began: once the
                // pipeline has restamped one since (or the filtered set changed), those are stale too. So is an order made
                // before the last capture time arrived or the setting changed: the folders merge in one change (#205).
                let current = base.epoch == self.listingEpoch && base.revision == self.pipeline.filesRevision
                    && merges == self.mergesFolders && !self.hasPhotosHalfway
                if !current {
                    self.setRescans.formUnion(items)  // a file action during the listing, or stale stamps: list again
                    if reorders { self.setReorders = true }
                }
                if current { self.noneOutdated() }  // they were among `items`
                self.take(result, since: started) {
                    current ? self.applySetRescan($0, items: items, refusal: refusal, shown: base.shown) : nil
                }
                if self.rescanQueued || !current {
                    self.rescanQueued = false
                    if case .set = self.browseSource { self.rescanSet([]) } else { self.rescanFolder() }
                }
            }
        }
    }

    /// New listings of some folders of the set (`items`), merged into the set's files off the main thread: each
    /// replaced its folder's files where they changed (a folder that may be read now joins, and is watched); the other
    /// folders keep theirs as they are. True when the browsing set was replaced.
    private func applySetRescan(_ rescan: Rescan, items: [Int], refusal: String?, shown: ImageFile?) -> Bool {
        guard case .set(var set) = browseSource else { return false }
        let named = set.spansFolders, merged = set.isMerged
        var changed = !rescan.replaced.isEmpty
        if let new = rescan.set {
            // A tree's folders changed (#120), files opened on their own were renamed (#125), or the set was merged or taken
            // apart (#205): its new set, made off the main thread. A tree's folders waiting to be listed again are found in
            // it by their paths; any other set keeps its items' places.
            if set.tree != nil {
                let waiting = setRescans.compactMap { set.items.indices.contains($0) ? set.items[$0].url.path : nil }
                setRescans = Set(waiting.compactMap(new.folderItem(atPath:)))
            }
            Retired.release(browseSource)
            set = new
            changed = true
            Trace.log("new set: \(set.items.count) folders\(set.isMerged ? ", merged by capture time" : "")")
        }
        for k in rescan.readable.reversed() {
            guard let i = set.refused.firstIndex(of: k) else { continue }
            set.refused.remove(at: i)
            changed = true
            Trace.log("folder readable now: \(set.items[k].url.lastPathComponent)")
        }
        lastSetRescan = SetRescan(serial: lastSetRescan.serial + 1, listed: items, replaced: rescan.replaced)
        Trace.log("set rescanned: items \(items) listed, \(rescan.replaced) changed")
        if changed {
            browseSource = .set(set)
            setRefusal = set.refused.isEmpty ? nil : refusal ?? setRefusal
            watchFolders()
        }
        // Unchanged, it takes nothing (O(1)), unless the user has moved on from the unlisted file: it leaves the set
        // with this listing, as in one folder.
        let replaced = applyRescan(rescan, of: nil, shown: shown)
        if replaced {
            respanTree()
        } else if spansFolders != named {
            namesChanged()  // the new set alone: the last photo of a folder moved out, or back by an undo (#205)
        }
        // Merged or taken apart with no photo moved: a burst is another run of photos now.
        if !replaced, set.isMerged != merged { makeBursts() }
        if rescan.set != nil { treeRegrown(set) }
        return replaced
    }

    /// A tree names each photo's folder once its photos come from more than one (#120): a rescan brought the first
    /// photos of a subfolder (an import), or took the last ones of every other away. Two lookups. A merged tree's rescan
    /// (#205) says so itself.
    private func respanTree() {
        guard case .set(let set) = browseSource, set.tree != nil, !set.isMerged else { return }
        let spans = set.treeSpans(browsingSet)
        guard spans != set.spansFolders else { return }
        browseSource = .set(set.spanning(spans))
        namesChanged()
    }

    /// The photos are named after their folders now, or no more: the list's rows, the HUD and the title, and the
    /// neighbours' lines drawn ahead (`HUDState.folders`).
    private func namesChanged() {
        refreshNames()
        updateHUD()
    }

    /// The names the image list and the thumbnail grid show.
    private func refreshNames() {
        if imageListOpen { imageList?.refreshNames() }
        grid?.namesChanged()
    }

    // MARK: A folder and its subfolders (#120)

    /// What the listing of a tree's subfolders hands the main thread.
    enum TreeMessage: Sendable {
        /// More images, and the set of every folder listed so far, which they belong to (built on the listing's thread).
        case batch(set: BrowseSet, files: [ImageFile])
        /// Every folder is listed: the last images and the tree's whole set (its folders without images too, which its
        /// watcher's rescans must know, so that the photos an import brings into one show), nil when the tree lists no
        /// subfolder (one folder, as before); whether a bound stopped the listing, the counts, and the event the tree's
        /// watcher starts from.
        case end(set: BrowseSet?, files: [ImageFile], capped: Bool, images: Int, folders: Int, since: FSEventStreamEventId)
    }

    /// A batch of a tree's images is handed over once it holds this many, or `treeBatchInterval` after the last one: the
    /// count grows while a slow volume lists, and no main-queue turn appends more than this (`appendTreeBatch`, O(batch)).
    static let treeBatchImages = 5_000
    static let treeBatchInterval: Double = 50  // ms

    /// List the rest of a tree depth first after its first images (`start`), on the calling thread (never the main
    /// one), and `deliver` its images in batches, each with the set of every folder so far; then the end, with `since`,
    /// the event the tree's watcher starts from (taken before the subfolders were listed). Stops between two folders
    /// once `cancellation` is set (another open).
    static func listTree(_ lister: inout FolderTree.Lister, after start: TreeStart, since: FSEventStreamEventId,
                         cancellation: ListingCancellation, deliver: (TreeMessage) -> Void) {
        let rootPaths = start.set?.tree?.rootPaths ?? BrowseSet.resolvedPaths(lister.root.url)
        var places = start.places
        var withImages = start.withImages
        var pending: [ImageFile] = []
        var last = Trace.now()
        while !cancellation.isCancelled, let folder = lister.next() {
            places.append(folder.place)
            guard !folder.files.isEmpty else { continue }
            withImages += 1
            pending += folder.files
            guard pending.count >= treeBatchImages || Trace.ms(since: last) >= treeBatchInterval else { continue }
            deliver(.batch(set: BrowseSet(tree: places, rootPaths: rootPaths, spansFolders: withImages > 1), files: pending))
            pending = []
            last = Trace.now()
        }
        guard !cancellation.isCancelled else { return }
        // A folder with subfolders is a tree even while they hold no images: they are watched with it.
        let set = places.count > 1 ? BrowseSet(tree: places, rootPaths: rootPaths, spansFolders: withImages > 1,
                                               beyond: lister.beyond) : nil
        deliver(.end(set: set, files: pending, capped: lister.capped, images: lister.images, folders: lister.folders,
                     since: since))
    }

    /// A message of the tree opened last (`generation`); one of a tree another open replaced is freed off the main
    /// thread.
    private func treeListed(_ message: TreeMessage, generation: Int) {
        guard generation == openGeneration, treeListing != nil else { return Retired.release(message) }
        switch message {
        case .batch(let set, let files):
            appendTreeBatch(set, files)
        case .end(let set, let files, let capped, let images, let folders, let since):
            if let set, !files.isEmpty { appendTreeBatch(set, files) }
            finishTree(set, capped: capped, images: images, folders: folders, since: since)
        }
    }

    /// More images of the tree, but for what the app took away meanwhile: at the end of the set (`ImagePipeline.appendFiles`,
    /// O(batch): the photo on screen and its decodes stay), the set of the folders listed so far in its place (O(1), the one
    /// it replaces freed off the main thread), the image list's rows below the others, and the HUD's count.
    private func appendTreeBatch(_ set: BrowseSet, _ files: [ImageFile]) {
        let started = Trace.now(), startedCPU = CPUClusters.threadNanos()
        let named = spansFolders
        let listed = if case .set(let before) = browseSource { before.items.count } else { 1 }
        let files = takenWhileListing.isEmpty ? files : withoutTaken(files[...])
        Retired.release(browseSource)
        browseSource = .set(set)
        let before = pipeline.filesRevision
        let wasEmpty = pipeline.files.isEmpty
        pipeline.appendFiles(files)
        if imageListOpen { imageList?.setChanged(.appended(files.count), from: before, to: pipeline.filesRevision) }
        // The folder's own images name their folder now that a subfolder's join them.
        if spansFolders != named { refreshNames() }
        if wasEmpty, !files.isEmpty {
            // Every image listed before left the set meanwhile (moved away): these show.
            beginNavigation()
            hud.setMessage(nil)
            presentCurrent()
        }
        updateHUD()
        landed(from: listed)
        treeStats.batches += 1
        treeStats.longestBatchMs = max(treeStats.longestBatchMs, Double(CPUClusters.threadNanos() - startedCPU) / 1e6)
        if Trace.enabled {
            Trace.log(String(format: "tree: %d more images, %d in %d folders, main thread %.3f ms", files.count,
                             pipeline.files.count, set.items.count, Trace.ms(since: started)))
        }
    }

    /// The tree is listed: its whole set (`set`: every folder, those without images too, which leaves the photos of
    /// one folder named as before while no other has any; nil when the tree lists no subfolder: one folder, as
    /// before), then what waited for it: the watcher (from the event its listing began at, so nothing that changed
    /// meanwhile is missed), the picks' read, the rescans asked for meanwhile. A tree past a bound says so.
    private func finishTree(_ set: BrowseSet?, capped: Bool, images: Int, folders: Int, since: FSEventStreamEventId) {
        let started = treeListing?.started ?? Trace.now()
        let batches = treeStats.batches
        treeListing = nil
        treeCancellation = nil
        if let set {
            Retired.release(browseSource)
            browseSource = .set(set)
        }
        treeEvent = since
        treeStats.ended = true
        treeStats.images = images
        treeStats.folders = folders
        treeStats.capped = capped
        watchFolder()
        readPicks()
        updateHUD()
        if let treeBound { hud.showToast(treeBound, seconds: Self.accessDeniedToastSeconds) }
        Trace.log(String(format: "tree listed: %d images in %d folders%@, %d batches, %.1f ms after open", images, folders,
                         capped ? " (bounded)" : "", batches, Trace.ms(since: started)))
        // The rescans asked for while it listed: of every folder, or of the folders it named (their items stay: the
        // batches only added folders after them).
        if rescanQueued {
            rescanQueued = false
            rescanFolder()
        } else if !setRescans.isEmpty {
            rescanSet([])
        }
    }

    /// A rescan made the tree anew (`set`): what it holds now, and that it is past a bound if it was not before.
    private func treeRegrown(_ set: BrowseSet) {
        guard let tree = set.tree else { return }
        let wasCapped = treeStats.capped
        treeStats.images = browsingSet.count
        treeStats.folders = tree.places.count
        treeStats.capped = !tree.beyond.isEmpty
        if !wasCapped, let treeBound { hud.showToast(treeBound, seconds: Self.accessDeniedToastSeconds) }
    }

    /// What the tree on screen says when it is past its bounds: a part of it shows.
    private var treeBound: String? {
        guard treeStats.capped else { return nil }
        let name: String
        switch browseSource {
        case .set(let set): name = set.tree?.root.lastPathComponent ?? ""
        case .folder(let url): name = url.lastPathComponent
        case .none: name = ""
        }
        return Self.treeBoundToast(name, images: treeStats.images, folders: treeStats.folders, bounds: treeBounds)
    }

    /// What a tree past its bounds (`FolderTree.maximumImages`, `maximumFolders`) says: how much it shows, and how to
    /// see the rest.
    static func treeBoundToast(_ name: String, images: Int, folders: Int,
                               bounds: (images: Int, folders: Int)) -> String {
        let shown = folders >= bounds.folders
            ? "the images of its first \(folders.formatted()) folders" : "its first \(images.formatted()) images"
        return "“\(name)” holds more than Peekaboo lists at once: showing \(shown)\nOpen a subfolder for the rest"
    }

    /// Stop listing and watching the tree opened before, watching the folders of the set before and the rescans of either
    /// (another open): what they would ask for meanwhile is about another set, whose items are not this one's.
    private func endTree() {
        treeCancellation?.cancel()
        treeCancellation = nil
        treeListing = nil
        treeWatcher = nil
        treeChanges = []
        treeEvent = Self.sinceNow
        treeStats = TreeStats()
        folderWatchers = [:]
        rescanInFlight = false
        rescanQueued = false
        setRescans = []  // folders of the set before, by item
        setFilesBack = []
        setReorders = false
        rescanPace = RescanPace(interval: rescanPace.interval)
        paceCheck.cancel()
        nextLook.cancel()
        (foldersToLookAt, looksAgain) = ([], false)
    }

    /// The event a tree's watcher starts from: the one its listing began at.
    private var treeEvent = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private static let sinceNow = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)

    /// A tree listed whole with the open's first listing (#120): its set, and the event its watcher starts from (`since`;
    /// nil at launch, where none was taken: from now).
    private func takeTree(_ set: BrowseSet, since: FSEventStreamEventId?) {
        Retired.release(browseSource)
        browseSource = .set(set)
        treeEvent = since ?? Self.sinceNow
    }

    /// Watch every folder of a tree with one FSEvents stream: a change lists the folders it names again (`rescanSet`).
    private func watchTree(_ tree: BrowseSet.Tree) {
        folderWatchers = [:]
        if treeWatcher?.root == tree.root { return }
        let started = Trace.now()
        treeWatcher = TreeWatcher(root: tree.root, since: treeEvent) { [weak self] paths in self?.treeChanged(paths) }
        if treeWatcher == nil { return Trace.log("cannot watch \(tree.root.lastPathComponent)") }
        Trace.log(String(format: "watching %d folders with one stream, set up in %.3f ms", tree.places.count,
                         Trace.ms(since: started)))
    }

    /// The tree's watcher: the entries of these folders changed (nil: any folder may have).
    private func treeChanged(_ paths: Set<String>?) {
        if let paths { treeChanges?.formUnion(paths) } else { treeChanges = nil }
        folderChanged()
    }

    /// The folders of the tree whose entries changed (`treeChanges`), as items of `set`: each one the set holds, and for
    /// a folder it does not (one just made, or one it leaves out), the nearest folder of the set it is in, whose listing
    /// shows its subfolders. Nothing for what is under a hidden folder (FSEvents names those too).
    private func takeTreeChanges(in set: BrowseSet) -> [Int] {
        defer { treeChanges = [] }
        guard let changes = treeChanges else { return set.folders.map(\.item) }
        var items = Set<Int>()
        for path in changes {
            var current = Substring(path)
            while true {
                if let k = set.folderItem(atPath: String(current)) {
                    items.insert(k)
                    break
                }
                guard let slash = current.lastIndex(of: "/"), slash != current.startIndex,
                      !current[current.index(after: slash)...].hasPrefix(".") else { break }
                current = current[..<slash]
            }
        }
        return items.sorted()
    }

    /// `[general] wrap` (#118): `nav.next` past the last photo of the set goes on at its first, `nav.prev` before the
    /// first at its last, and a toast says so. Not while the key repeats (holding it stops at the end, a new press goes
    /// round), in the burst view (which keeps within its burst), nor while the set is not whole yet (a tree still
    /// listing, a folder not listed or refused). The step across the end is a step of one image for the navigation
    /// model (direction and rhythm kept), not a jump.
    private func step(by delta: Int, isRepeat: Bool) {
        let index = pipeline.index + delta
        let count = pipeline.files.count
        guard index < 0 || index >= count, pipeline.config.wraps, !isRepeat, count > 1, !burstView, treeListing == nil,
              !listingPending, refusedListing == nil else { return step(to: index, isRepeat: isRepeat) }
        let first = index >= count
        let what = filter == .picks ? "pick" : filter != nil ? "photo in \(filterName)" : "image"
        hud.showToast(first ? "Wrapped to the first \(what)" : "Wrapped to the last \(what)")
        navigate(to: first ? 0 : count - 1, isRepeat: isRepeat, acrossEnd: true)
    }

    /// While the photos selected are compared (#115), `action` goes through `photos`, these, and past whatever lies between them:
    /// no further than either end, round it with `[general] wrap`. The burst view keeps no step in its burst then. False when
    /// `action` is no such step.
    private func step(_ action: Action, among photos: PhotoSubset, isRepeat: Bool) -> Bool {
        let from = photos.place(of: pipeline.index), last = photos.count - 1
        let way: (to: Int, heading: Int?)
        switch action {
        case .next: way = (from + 1, nil)
        case .previous: way = (from - 1, nil)
        case .first: way = (0, 1)
        case .last: way = (last, -1)
        case .jump(let n): way = (from + min(max(n, -last), last), n.signum())
        default: return false
        }
        var target = min(max(way.to, 0), last)
        let isPast = target != way.to, wraps = isPast && way.heading == nil && pipeline.config.wraps && !isRepeat
        if wraps {
            target = way.to < 0 ? last : 0
            hud.showToast("Wrapped to the \(target == 0 ? "first" : "last") selected photo")
        } else if isPast, target == from {
            hud.showToast(way.to < 0 ? "First selected photo" : "Last selected photo")
        }
        if target != from, let photo = photos.photo(at: target) {
            navigate(to: photo, isRepeat: isRepeat, heading: way.heading, acrossEnd: wraps)
        }
        return true
    }

    // MARK: Slideshow (#123)

    /// The slideshow plays (internal for tests).
    var isSlideshowPlaying: Bool { slideshow != nil }

    /// `view.slideshow`: play whatever is browsed (every photo, a filter, the picks-only view, within the burst in the
    /// burst view) from the photo on screen, a step every `[slideshow] interval` seconds, as `nav.next` steps, so each
    /// next photo is the one the prefetch decoded. Shuffled: the browsing set in a random order from the photo on
    /// screen, put in that order in place (`ImagePipeline.permute`: every decoded photo kept, nothing hashed), so
    /// `nav.next` and its prefetch work unchanged; not in the burst view, whose bursts follow the set's order.
    private func startSlideshow() {
        guard pipeline.files.count > 1, pipeline.currentFile != nil else {
            refuse(listingPending ? "Still listing the folder" : "Slideshow: only one photo")
            return
        }
        // The burst view plays the burst on screen: a photo that is a burst of its own has nothing to play.
        if keepsInBurst, let bursts = currentBursts, bursts.state(of: pipeline.index) == .timed,
           bursts.number(of: pipeline.index).count == 1 {
            refuse("Slideshow: only one photo in this burst")
            return
        }
        var show = Slideshow()
        let shuffle = config.slideshowShuffle && !keepsInBurst
        if shuffle {
            // As for a filter: the set is whole first.
            guard !listingPending, treeListing == nil else {
                refuse(spansFolders || treeListing != nil ? "Still listing the folders" : "Still listing the folder")
                return
            }
            // It holds the rescans until it stops.
            guard listsPresentNames() else { return }
            let started = Trace.now()
            let shuffled = ShuffledSet(pipeline.files, first: pipeline.index)
            // A rescan in flight compared the set in its own order: stale, it lists again once the show stops.
            listingEpoch &+= 1
            pipeline.permute(shuffled.order, replans: false)  // planned by the navigation below
            show.shuffled = shuffled
            Trace.log(String(format: "slideshow shuffled %d files, %.2f ms", shuffled.order.count, Trace.ms(since: started)))
        }
        // Nobody touches the Mac while it plays: the display stays awake. Hidden or minimized, it stops.
        show.activity.begin()
        show.hidden = NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil,
                                                             queue: .main) { [weak self] _ in self?.stopSlideshow(toast: nil) }
        slideshow = show
        installPrefetchHints()
        // The next photo is decoded now, forwards, however long the photo on screen was looked at or whichever way the
        // user browsed (a step of 0 with a heading).
        pipeline.navigate(to: pipeline.index, isRepeat: false, heading: 1)
        prepareNewNeighbours()
        updateHUD()
        let interval = config.slideshowInterval.formatted(.number.precision(.fractionLength(0...1)))
        hud.showToast("Slideshow: \(interval) s" + (shuffle ? " · shuffled" : "") + " · any key stops it")
        scheduleSlideshowStep()
    }

    /// The slideshow stops (a key, a click, the end, another action); `toast`: what the HUD says.
    private func stopSlideshow(toast: String? = "Slideshow stopped") {
        guard slideshow != nil else { return }
        endSlideshow(restoring: true)
        if let toast { hud.showToast(toast) }
    }

    /// The slideshow's next step is cancelled; a shuffled set goes back to its own order around the photo on screen
    /// (`restoring`; in place, `ImagePipeline.permute`, which keeps every decoded photo), and the folder changes held
    /// meanwhile go on.
    private func endSlideshow(restoring: Bool) {
        guard let show = slideshow else { return }
        slideshow = nil
        show.step?.cancel()
        show.activity.end()
        if let hidden = show.hidden { NotificationCenter.default.removeObserver(hidden) }
        // The hints were the show's alone unless the bursts want them: none again, as before it started.
        if burstsWanted { pipeline.prefetchHintsChanged() } else { pipeline.prefetchHints = nil }
        guard let shuffled = show.shuffled else { return }
        listingEpoch &+= 1  // as when it began
        guard restoring else { return }
        let started = Trace.now()
        if let back = shuffled.unshuffling(pipeline.files) {
            pipeline.permute(back)
        } else {
            let back = shuffled.restored(pipeline.files, index: pipeline.index)
            pipeline.setFiles(back.files, index: back.index)
        }
        prepareNewNeighbours()
        presentCurrent()
        updateHUD()
        Trace.log(String(format: "slideshow order restored: %d files, %.2f ms", pipeline.files.count, Trace.ms(since: started)))
        resumeHeldRescans()
    }

    private func scheduleSlideshowStep() {
        let step = DispatchWorkItem { [weak self] in self?.slideshowStep() }
        slideshow?.step?.cancel()  // a step run by hand (tests) leaves the one it replaces waiting
        slideshow?.step = step
        DispatchQueue.main.asyncAfter(deadline: .now() + config.slideshowInterval, execute: step)
    }

    /// One step of the slideshow (internal for tests): the next photo as `nav.next` goes; after the last, the first
    /// again (`[slideshow] loop`) or the end. A tree still listing its subfolders waits for more photos.
    func slideshowStep() {
        guard slideshow != nil else { return }
        let i = pipeline.index
        if let next = slideshowNext(after: i) {
            navigate(to: next, isRepeat: false)
        } else if treeListing == nil {
            guard config.slideshowLoop, let first = slideshowFirst(from: i), first != i else {
                return stopSlideshow(toast: "Slideshow ended")
            }
            navigate(to: first, isRepeat: false, heading: 1)
        }
        scheduleSlideshowStep()
    }

    /// Where the slideshow goes from photo `i`: the next, within the burst in the burst view (`Bursts.step`), of those
    /// selected while they are compared; nil at the end.
    private func slideshowNext(after i: Int) -> Int? {
        if let photos = pipeline.subset { return photos.photo(at: photos.place(of: i) + 1) }
        if burstView, let bursts = currentBursts {
            if case .go(let target) = bursts.step(from: i, to: i + 1, toEnd: false) { return target }
            return nil
        }
        return i + 1 < pipeline.files.count ? i + 1 : nil
    }

    /// Where a loop starts again: the first photo, of the burst in the burst view, of those selected while they are compared.
    private func slideshowFirst(from i: Int) -> Int? {
        if let photos = pipeline.subset { return photos.photo(at: 0) }
        if burstView, let bursts = currentBursts {
            if case .go(let target) = bursts.step(from: i, to: 0, toEnd: true) { return target }
            return nil
        }
        return pipeline.files.isEmpty ? nil : 0
    }

    /// A photo was clicked in the image list or in the thumbnail grid. The slideshow stops first: the photo is where it is once
    /// the set is in its own order again.
    private func select(_ file: ImageFile) {
        if slideshow != nil { stopSlideshow(toast: nil) }
        if let i = pipeline.index(of: file.url, name: file.name) { navigate(to: i, isRepeat: false) }
    }

    /// The pipeline's prefetch hints (`ImagePipeline.prefetchHints`), set once the bursts are wanted or a slideshow
    /// starts: the first photos of the next and previous burst, and the first photo while a looping slideshow shows the
    /// last one (outside the burst view, whose burst's first is near).
    private func installPrefetchHints() {
        guard pipeline.prefetchHints == nil else { return pipeline.prefetchHintsChanged() }
        // In the burst view of a merged set the next photos are the burst's (#205); none is planned while the bursts are being
        // made again, a few milliseconds, or other cameras' would decode.
        pipeline.browsingOrder = { [weak self] in
            guard let self, self.burstView, self.isMerged else { return .positions }
            return self.currentBursts.map { .bursts($0) } ?? .unknown
        }
        pipeline.prefetchHints = { [weak self] i in
            guard let self else { return [] }
            let bursts = self.burstHints(at: i)
            guard self.slideshow != nil, !self.keepsInBurst, self.config.slideshowLoop, self.slideshowNext(after: i) == nil,
                  let first = self.slideshowFirst(from: i) else { return bursts }
            return bursts + [first]
        }
    }

    // MARK: Capture-time order (#119)

    /// `[general] sort` is by capture time, as applied.
    private var sortsByCapture: Bool { lastAppliedSort?.isByCapture == true }

    /// `[general] sort = "captured"` (or `"captured-desc"`): the metadata sweep has read the whole browsing set (a batch
    /// that completes a pass, or a set given again whose files it knew): the listings arrange by these times from now on,
    /// and the set is listed again off the main thread (`rescanFolder`), which keeps the photo on screen and every decoded
    /// tier, and takes nothing when the order is the same. Batches while the sweep reads change nothing: an order of the
    /// photos read so far would put those before the photo on screen, not read yet, after the others. Folders to merge into
    /// one timeline (#205) are sorted as they are: none is listed again.
    /// `again`: the set was in this order, and photos came: they get their places when `rescanPace` says so.
    private func orderByCapture(again: Bool = false) {
        guard pipeline.isMetadataComplete, !listingPending else { return }
        setCaptureTimes(true)
        guard case .set(let set) = browseSource else { return again ? listOnceMore() : rescanFolder() }
        if config.mergeFolders {
            setReorders = true
            if again { listOnceMore() } else { rescanSet([]) }
        } else if again { listOnceMore(set.folders.map(\.item)) } else { rescanFolder() }
    }

    /// The capture times the listings arrange by (`FolderScanner.captures`): the sweep's index with the clocks' offsets, or
    /// none. The times replaced are freed off the main thread. Clearing none costs one lock read (every launch's first
    /// apply, every open).
    private func setCaptureTimes(_ on: Bool) {
        guard on || FolderScanner.captures != nil else { return }
        let replaced = FolderScanner.captures
        FolderScanner.captures = on ? CaptureTimes(index: pipeline.captureIndex, offsets: clockOffsets, utcOffsets: clockOffsetsUTC)
            : nil
        Retired.release(replaced)
    }

    /// `view.sync_clock`: on a photo, take its capture time as the reference; on a photo of another camera taken at the
    /// same moment, set that camera's clock offset so that the two agree; on the reference photo again, clear its
    /// camera's offset. A capture-time order follows at once (the set is listed again off the main thread).
    private func syncClock() {
        guard let file = pipeline.currentFile else { return }
        let index = pipeline.captureIndex
        guard let metadata = index.metadata(of: file) ?? pipeline.info(for: file)?.capture, metadata.time != nil else {
            refuse("No capture time in this photo")
            return
        }
        let camera = metadata.camera ?? ""
        let time = metadata.time!
        let name = camera.isEmpty ? "this camera" : camera
        guard let reference = clockReference, reference.file != file, reference.camera != camera else {
            if clockReference?.file == file {
                clockReference = nil
                clockOffsetsUTC[camera] = nil
                guard clockOffsets.removeValue(forKey: camera) != nil else {
                    hud.showToast("Clock reference cleared")
                    return
                }
                hud.showToast("Clock of \(name): as the camera set it")
                return clockOffsetsChanged()
            }
            clockReference = (file, camera, time.local + (clockOffsets[camera] ?? 0),
                              (time.utc ?? time.local) + (clockOffsetsUTC[camera] ?? 0))
            hud.showToast("Clock reference: \(name) · go to a photo of another camera taken at the same moment and sync again",
                          seconds: 3)
            return
        }
        clockReference = nil
        clockOffsets[camera] = reference.clock - time.local
        clockOffsetsUTC[camera] = reference.utc - (time.utc ?? time.local)
        // The offset in the basis the order uses now.
        let offset = CaptureTimes(index: index, offsets: clockOffsets, utcOffsets: clockOffsetsUTC).offsets[camera]!
        let match = reference.camera.isEmpty ? "the reference" : reference.camera
        // Another order shows nothing of it: the toast says where it shows.
        let unused = sortsByCapture ? "" : " (for Sort by: Capture time)"
        hud.showToast("Clock of \(name): \(Self.clockOffsetText(offset)) to match \(match)\(unused)", seconds: 3)
        clockOffsetsChanged()
    }

    /// A camera's clock offset changed: a capture-time order takes it at once.
    private func clockOffsetsChanged() {
        Trace.log("clock offsets: \(clockOffsets)")
        guard sortsByCapture else { return }
        orderByCapture()
    }

    /// `+1 h 02 min 03 s`, `-4.5 s`: an offset as a toast says it.
    static func clockOffsetText(_ seconds: Double) -> String {
        let sign = seconds < 0 ? "−" : "+"
        var rest = abs(seconds)
        guard rest >= 60 else { return sign + String(format: rest == rest.rounded() ? "%.0f s" : "%.2f s", rest) }
        rest = rest.rounded()
        let days = Int(rest) / 86_400, hours = Int(rest) / 3_600 % 24, minutes = Int(rest) / 60 % 60, secs = Int(rest) % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days) d") }
        if days > 0 || hours > 0 { parts.append("\(hours) h") }
        parts.append(String(format: "%02d min", minutes))
        parts.append(String(format: "%02d s", secs))
        return sign + parts.joined(separator: " ")
    }

    // MARK: Bursts (#106)

    /// The burst view keeps the steps in the burst on screen: not while the photos selected are compared (#115), which they go
    /// through whatever burst they are of.
    private var keepsInBurst: Bool { burstView && pipeline.subset == nil }

    /// A step to photo `index` (`nav.next`, `nav.prev`, Home and End with `edge`, a jump with `edge`): in the burst view,
    /// within the burst on screen (`Bursts.step`: a photo in no burst, or a neighbour not read yet, lets it through). A
    /// step past its end stays and says so; Home, End and a jump go as far as its ends. With the bursts not made yet (the
    /// set just changed: they come within milliseconds) it goes where it would without the view, in compare mode to the
    /// pane beside (`ComparePanes.held`); where that is not known it waits for them. A binary search.
    private func step(to index: Int, isRepeat: Bool, heading: Int? = nil, edge: Bool = false) {
        // The way asked is the direction of travel: the next photo of an interleaved burst may be several on, and that of
        // another burst before this one in the set.
        let heading = burstView ? heading ?? (index < pipeline.index ? -1 : 1) : heading
        guard burstView, let bursts = currentBursts, pipeline.files.indices.contains(pipeline.index) else {
            guard burstView, isMerged, !edge, let compare else {
                return navigate(to: index, isRepeat: isRepeat, heading: heading)
            }
            let order = paneOrder(compare, showing: pipeline.index)
            if let place = order.place(of: pipeline.index), let beside = order.photo(at: place + index - pipeline.index) {
                navigate(to: beside, isRepeat: isRepeat, heading: heading)
            } else if !isRepeat {
                pendingBurstStep = Pending(index < pipeline.index ? .previous : .next, for: fileActions.followed)
            }
            return
        }
        switch bursts.step(from: pipeline.index, to: index, toEnd: edge) {
        case .go(let target):
            navigate(to: target, isRepeat: isRepeat, heading: heading)
        case .stay(let back, let soFar):
            guard !isRepeat else { return }
            if soFar {
                hud.showToast((back ? "First" : "Last") + " in burst so far (reading capture times…)")
                return
            }
            // Names the key that goes on to the next (previous) burst.
            let key = KeyLabels.menuChord(for: back ? .previousBurst : .nextBurst, in: config.keymap)
                .map { " · \(KeyLabels.label($0)): \(back ? "previous" : "next") burst" } ?? ""
            hud.showToast((back ? "First in burst" : "Last in burst") + key)
        }
    }

    /// `nav.next_burst` / `nav.prev_burst`: the first photo of the next or previous burst of the browsing set (with a
    /// filter on, of the photos it keeps), as a jump that way. Asked before the bursts are made, the step waits for them
    /// (milliseconds, off the main thread). While the photos selected are compared (#115): to the first of these in the next
    /// or previous burst that has one.
    private func goToBurst(forward: Bool, isRepeat: Bool) {
        guard pipeline.currentFile != nil else { return }
        guard let bursts = currentBursts else {
            if !isRepeat { pendingBurstStep = Pending(forward ? .nextBurst : .previousBurst, for: fileActions.followed) }
            return
        }
        let i = pipeline.index, photos = stepped
        guard let target = forward ? bursts.start(after: i, among: photos) : bursts.start(before: i, among: photos) else {
            guard !isRepeat else { return }
            // The sweep starts at the photo on screen (a resumed folder mid-way): either end may be one so far.
            let end = (forward ? "Last burst" : "First burst") + (photos == nil ? "" : " with selected photos")
            hud.showToast(pipeline.isMetadataComplete ? end : end + " so far (reading capture times…)")
            return
        }
        navigate(to: target, isRepeat: isRepeat, heading: forward ? 1 : -1)
    }

    /// `view.bursts`: the burst view on or off.
    private func toggleBurstView() {
        burstView.toggle()
        if burstView { burstsWanted = true; _ = currentBursts }
        if isMerged {  // a step goes to other photos than without the view (#205), and so do compare mode's panes (#239)
            reorderPanes()
            pipeline.prefetchHintsChanged()
            prepareNeighbours()
        }
        hud.showToast(!burstView ? "Bursts: off" : keepsInBurst ? "Bursts: on (within the burst on screen)"
                      : "Bursts: on (through all selected until compare mode ends)")
        updateHUD()
    }

    /// The bursts of the browsing set as it is now; nil while they are being made (asked for the first time, or the set,
    /// the folder or the gap changed since), which this starts once asked for. A few comparisons.
    private var currentBursts: Bursts? {
        burstsWanted = true  // (the thumbnail grid may have made them, with nothing prefetched for a key)
        if let bursts = burstsAsMade { return bursts }
        makeBursts()
        return nil
    }

    /// The bursts made for the browsing set as it is now, if they are; asking starts nothing. A few comparisons.
    private var burstsAsMade: Bursts? {
        guard let made = madeBursts, made.revision == pipeline.filesRevision, made.open == openGeneration,
              made.bursts.fileCount == pipeline.files.count, made.gap == configStore.config.burstGap,
              made.bursts.isInterleaved == isMerged else { return nil }
        return made.bursts
    }

    /// Where the burst keys go from photo `i`: the first photos of the next and previous burst, by the bursts made for the
    /// set as it is (none while they are being made again); in the burst view of a merged set (#205), the burst's own
    /// neighbours of it first (those the renderer prepares; in compare mode those next to the panes, which slides bring in),
    /// which other photos may keep out of the prefetch window. A few binary searches, at every plan of the pipeline. None while
    /// the photos selected are compared (#115): those of the next bursts are among the next of them.
    private func burstHints(at i: Int) -> [Int] {
        guard burstsWanted, pipeline.subset == nil, let made = madeBursts, made.revision == pipeline.filesRevision, made.open == openGeneration,
              made.bursts.fileCount == pipeline.files.count else { return [] }
        let keys = [made.bursts.start(after: i), made.bursts.start(before: i)].compactMap { $0 }
        guard burstView, made.bursts.isInterleaved else { return keys }
        let near: [Int]
        if let compare {
            let order = ComparePanes.Order(pipeline.files, bursts: made.bursts)
            near = neighbourOffsets().compactMap { compare.incoming($0, showing: i, in: order) }
        } else {
            near = neighbourOffsets().compactMap { made.bursts.neighbour($0, of: i) }
        }
        return near + keys.filter { !near.contains($0) }
    }

    /// The bursts whose numbers the tiles of the thumbnail grid show (#115), asked for as these are painted; nil while there are
    /// none: then they are made, begun in a turn of its own.
    private func burstsForGrid() -> Bursts? {
        if let bursts = burstsAsMade { return bursts }
        if !makingBursts, !gridAsksForBursts {
            gridAsksForBursts = true
            DispatchQueue.main.async { [weak self] in
                self?.gridAsksForBursts = false
                self?.makeBursts()
            }
        }
        return nil
    }

    /// Somebody follows the bursts: they are made again as the set, the capture times or the gap change.
    private var followsBursts: Bool { burstsWanted || gridOpen && grid?.isCovered == false }

    /// The bursts made last, whatever set they were made for (tests).
    var burstsForTests: Bursts? { madeBursts?.bursts }

    /// The HUD's `Burst 3/7`: photo `index` is the third of a burst of seven (`Burst …`: its capture time is not read
    /// yet, or the bursts are being made; `No capture time`: it has none, so it is in no burst).
    private func burstPosition(at index: Int) -> String {
        guard let bursts = currentBursts, bursts.isKnown(index) else { return "Burst …" }
        guard bursts.state(of: index) == .timed else { return "No capture time" }
        let place = bursts.number(of: index)
        return "Burst \(place.number)/\(place.count)"
    }

    /// Make the bursts of the browsing set off the main thread, with the capture times known now (one at a time: asked
    /// again meanwhile, they are made again once these land). The main thread takes the set, the index and the result. While nobody
    /// follows them those there are count for no set any more instead: a grid that shows again asks for new ones.
    private func makeBursts() {
        if makingBursts { burstsOutdated = true; return }
        guard followsBursts else {
            guard madeBursts != nil else { return }
            madeBursts?.revision = -1
            if gridOpen { grid?.tiles.marksChanged() }
            return
        }
        makingBursts = true
        burstsOutdated = false
        let files = pipeline.files, index = pipeline.captureIndex, gap = configStore.config.burstGap
        let revision = pipeline.filesRevision, open = openGeneration, interleaved = isMerged
        let before = madeBursts?.bursts
        Self.burstQueue.async { [weak self] in
            let started = Trace.now()
            let bursts = Bursts(files, index: index, gap: gap, interleaved: interleaved)
            let changed = before.map { !$0.isSame(as: bursts) } ?? true
            let ms = Trace.ms(since: started)
            DispatchQueue.main.async { [weak self] in
                self?.burstsMade(bursts, revision: revision, open: open, gap: gap, changed: changed, ms: ms)
            }
        }
    }

    private func burstsMade(_ bursts: Bursts, revision: Int, open: Int, gap: Double, changed: Bool, ms: Double) {
        makingBursts = false
        guard open == openGeneration else { pendingBurstStep = nil; return makeBursts() }
        // The prefetch hints follow bursts that differ, or that are for another set (none were given meanwhile).
        let hintsMoved = changed || madeBursts.map { $0.revision != revision || $0.open != open } ?? true
        // (The number of a photo alone is none. The tiles may show those of a set two before: these have never seen the last one's.)
        let renumbers = (changed || burstsAsMade == nil)
            && (bursts.count < bursts.fileCount || grid?.tiles.showsBursts == true)
        madeBursts = (bursts, revision, open, gap)
        Trace.log(String(format: "bursts: %d in %d photos (gap %.2f s), %.2f ms off the main thread%@", bursts.count,
                         bursts.fileCount, gap, ms, changed ? "" : ", as before"))
        if burstsOutdated || revision != pipeline.filesRevision || gap != configStore.config.burstGap {
            makeBursts()
            if revision != pipeline.filesRevision { return }  // a pending step waits for the set as it is
        }
        if let step = pendingBurstStep {
            land(step) {
                pendingBurstStep = nil
                followedBySelection(step.extends) {
                    switch step.action {
                    case .next: self.step(by: 1, isRepeat: false)
                    case .previous: self.step(by: -1, isRepeat: false)
                    default: goToBurst(forward: step.action == .nextBurst, isRepeat: false)
                    }
                }
            }
            seePhoto()
        }
        if renumbers, gridOpen { grid?.tiles.marksChanged() }
        if hintsMoved, burstsWanted { pipeline.prefetchHintsChanged() }
        if hintsMoved {
            // For another set the HUD and the neighbours' lines said `Burst …` meanwhile, its bursts the same or not (a
            // rename, #125).
            burstsChanges &+= 1
            if burstView { updateHUD() }
        }
        guard hintsMoved, burstView else { return }
        reorderPanes()
        if bursts.isInterleaved {  // a step goes to other photos than before they landed (#205)
            prepareNeighbours()
            prepareNeighbourInfo()
        }
    }

    /// `nav.next_folder` / `nav.prev_folder`: the first image of the next or previous folder of the set (with a filter
    /// on, the first photo it keeps there: in the picks-only view, its first pick), as a jump that way. At an end the
    /// toast says so; going on while the folders are still listing, that more come. In folders merged into one timeline
    /// (#205), the nearest photo of another folder, after or before the one on screen. While the photos selected are compared
    /// (#115), likewise among these.
    private func goToFolder(forward: Bool, isRepeat: Bool) {
        guard pipeline.currentFile != nil else { return }
        guard case .set(let set) = browseSource else {
            guard !isRepeat else { return }
            // A tree's first images are its root's while its subfolders list (#120): it is the first folder.
            if treeListing != nil {
                if forward { refuse("Still listing the folders") } else { hud.showToast("First folder") }
            } else if listingPending {
                refuse("Still listing the folder")
            } else {
                hud.showToast("No other folder")
            }
            return
        }
        let files = pipeline.files, photos = stepped
        let target = set.isMerged ? set.otherFolder(from: pipeline.index, forward: forward, in: files, among: photos)
            : forward ? set.startOfFolder(after: pipeline.index, in: files, among: photos)
            : set.startOfFolder(before: pipeline.index, in: files, among: photos)
        guard let target else {
            guard !isRepeat else { return }
            if forward, photos == nil, treeListing != nil || listingPending {
                refuse("Still listing the folders")
            } else {
                let kept = photos != nil || filter == nil ? "" : filter == .picks ? " with picks" : " in \(filterName)"
                let what = photos == nil ? "photo" : "selected photo"
                hud.showToast(set.isMerged ? "No \(what) of another folder \(forward ? "after" : "before") this one\(kept)"
                              : (forward ? "Last folder" : "First folder") + (photos == nil ? kept : " with selected photos"))
            }
            return
        }
        navigate(to: target, isRepeat: isRepeat, heading: forward ? 1 : -1)
    }

    // MARK: System events

    private func installSystemObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensChanged()
        })
        // Hidden, occluded (another window, a locked screen) or minimised: the animation pauses.
        observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            self?.visibilityChanged()
        })
        if presentation == .headless {
            if let window { observers.append(window.keepOffScreen()) }
            return
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let critical = source.data.contains(.critical)
            Trace.log("memory pressure: \(critical ? "critical" : "warning")")
            self.player?.trimToCurrent()
            self.pipeline.handleMemoryPressure(critical: critical)
            self.imageList?.thumbnails.trim()
            self.grid?.tiles.releaseMemory()
        }
        source.activate()
        memoryPressure = source
    }

    /// Displays were added, removed or changed resolution: the screen tier must cover the largest one.
    private func screensChanged() {
        var pipelineConfig = pipeline.config
        let side = Self.largestScreenLongSide()
        if pipelineConfig.screenLongSide != side {
            pipelineConfig.screenLongSide = side
            pipeline.updateConfig(pipelineConfig)
            Trace.log("screen tier long side → \(side)")
        }
        motion.screenChanged()
        if instantFullscreen != nil, let screen = window?.screen {
            window?.setFrame(screen.frame, display: true)
            rootView.topInset = notchInset(screen)
        }
    }

    // MARK: ViewerViewDelegate

    func viewerViewDidResize(_ view: ViewerView) {
        let scale = window?.backingScaleFactor ?? 2
        mainRenderer.setViewSize(view.bounds.size, backingScale: scale)
        compare?.layout(size: view.bounds.size, scale: scale, flipped: view.overlayLayer.isGeometryFlipped)
        hud.paneSize = compare?.paneSize
        hud.layout(size: view.bounds.size, topInset: instantFullscreen == nil ? 28 : 0, scale: scale)
        updateInfo()
        renderFrame()
        afterHUD()
    }

    func viewer(_: ViewerView, magnifyBy factor: Double, at point: CGPoint, phase: NSEvent.Phase) {
        if swallowsGesture() { return }
        pendingZoom = nil  // the user zooms: a face or AF point zoom still waiting would jump over it
        if phase.contains(.began) || !magnifying {
            if !magnifying { magnifying = true; gate.acquire() }
            motion.stopMomentum()
        }
        renderer.zoom(by: factor, anchor: anchor(point))
        updateInfo()
        renderFrame()
        afterHUD()
        if phase.contains(.ended) || phase.contains(.cancelled) {
            magnifying = false
            gate.release()
        }
    }

    func viewer(_: ViewerView, scrollBy delta: CGVector, at point: CGPoint, precise: Bool,
                modifiers: NSEvent.ModifierFlags, phase: NSEvent.Phase) {
        if swallowsGesture() { return }
        gate.touch()
        pendingZoom = nil
        if modifiers.contains(.command) || !precise {
            // Mouse wheel or ⌘-scroll: zoom around the pointer.
            renderer.zoom(by: pow(1.0025, Double(delta.dy) * (precise ? 1 : 20)), anchor: anchor(point))
            updateInfo()
            renderFrame()
            afterHUD()
        } else {
            if phase.contains(.began) { motion.stopMomentum() }
            renderer.pan(by: delta)
            renderFrame()
        }
    }

    func viewer(_: ViewerView, dragBy delta: CGVector, phase: NSEvent.Phase) {
        let now = dragClock()
        pendingZoom = nil
        switch phase {
        case .began, .mayBegin:
            motion.stopMomentum()
            if phase == .began, !dragging { dragging = true; gate.acquire() }
            pressMoved = phase == .began ? nil : .zero
            dragVelocity = .zero
            lastDragEvent = now
        case .ended, .cancelled:
            pressMoved = nil
            // A click ends a drag too, one whose button-up never came.
            guard dragging else { return }
            dragging = false
            // Momentum only if the pointer was still moving when released.
            if phase == .ended, Double(now &- lastDragEvent) / 1e6 < 50 { motion.fling(dragVelocity) }
            gate.release()
        default:
            let dt = max(Double(now &- lastDragEvent) / 1e9, 1.0 / 240)
            lastDragEvent = now
            let v = CGVector(dx: delta.dx / dt, dy: delta.dy / dt)
            dragVelocity = CGVector(dx: 0.6 * v.dx + 0.4 * dragVelocity.dx, dy: 0.6 * v.dy + 0.4 * dragVelocity.dy)
            var delta = delta
            if let moved = pressMoved {
                delta = CGVector(dx: moved.dx + delta.dx, dy: moved.dy + delta.dy)
                pressMoved = phase == .stationary ? delta : nil
                if phase == .stationary { return }
                if !dragging { dragging = true; gate.acquire() }
            }
            renderer.pan(by: delta)
            renderFrame()
        }
    }

    /// Windowed only: the title-bar strip always moves the window; elsewhere a drag moves it when there is nothing to
    /// pan (no image, or the image fits).
    func viewer(_: ViewerView, dragMovesWindowAt point: CGPoint) -> Bool {
        guard !isFullscreen, window != nil else { return false }
        if inTitleBarStrip(point) { return true }
        return renderer.image == nil || !renderer.isZoomedBeyondFit
    }

    /// A ⌘-click: 100 % around `point` while the button is down, unless it is in the title-bar strip (a ⌘-drag there
    /// moves the window without bringing it forward, as on any Mac window) or there is no image.
    func viewer(_: ViewerView, beginHoldZoomAt point: CGPoint) -> Bool {
        if inTitleBarStrip(point) { return false }
        return beginZoomHold(.mouse, anchor: anchor(point))
    }

    /// The ⌘-click's button came up: back to the view before it, presented once. A ⌘-drag's interaction ends with it
    /// (no fling: the view goes back), and the gate's end presents the restored view, not display-synced.
    func viewerEndHoldZoom(_ view: ViewerView) {
        guard zoomHold?.source == .mouse else {
            viewer(view, dragBy: .zero, phase: .ended)
            return
        }
        guard dragging else { return endZoomHold() }
        dragging = false
        endZoomHold(present: false)
        gate.release()
        // Another interaction holds the gate still (a trackpad gesture at once): its end presents too late for this.
        if renderer.isInteracting { afterGeometryChange() }
    }

    func viewer(_: ViewerView, doubleClickAt point: CGPoint) {
        zoom(renderer.toggledZoom, anchor: anchor(point))
    }

    func viewerSmartMagnify(_: ViewerView, at point: CGPoint) {
        if swallowsGesture() { return }
        zoom(renderer.toggledZoom, anchor: anchor(point))
    }

    /// In compare mode, a click selects its pane: that photo is on screen (a navigation to it); a drag from there pans
    /// every pane. One check otherwise. True: the click stopped the slideshow, and does nothing else (#123): no drag, no
    /// hold, no move of the window, no double click (`ViewerView` swallows the rest of the press).
    @discardableResult
    func viewer(_: ViewerView, mouseDownAt point: CGPoint) -> Bool {
        if slideshow != nil { stopSlideshow(); return true }
        guard let compare else { return false }
        // A press in the title-bar strip moves the window, as on any Mac window: it selects nothing.
        if inTitleBarStrip(point) { return false }
        guard let hit = compare.pane(at: point), hit.index != compare.selected,
              let file = compare.panes[hit.index].file, let i = pipeline.index(of: file.url, name: file.name) else { return false }
        navigate(to: i, isRepeat: false)
        return false
    }

    /// A scroll, a pinch or a smart zoom during the slideshow stops it and does nothing else (#123), nor do the events of
    /// that gesture that follow, its momentum included: those that come within 0.25 s of the one before. One check
    /// otherwise.
    private func swallowsGesture() -> Bool {
        if slideshow != nil {
            stopSlideshow()
            stoppingGestureAt = Trace.now()
            return true
        }
        guard stoppingGestureAt != 0 else { return false }
        let now = Trace.now()
        if now &- stoppingGestureAt < 250_000_000 {
            stoppingGestureAt = now
            return true
        }
        stoppingGestureAt = 0
        return false
    }

    func viewer(_: NSView, didDrop urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        if let onOpenURLs { onOpenURLs(urls) } else { open(urls) }
        return true
    }

    // MARK: Helpers

    /// `base` with the cache budgets of `config`: `cache_budget_mb` sets the total and scales the per-tier budgets
    /// with it (so a larger budget is not capped by the automatic tier sizes); no value restores the automatic sizes.
    ///
    /// `closed` (the window is closed, the app stays resident): keep the current image, the previews and a quarter
    /// of the screen tiers (the nearest by ETA), no other full resolution, and decode nothing ahead (nor read any
    /// metadata) until the window opens again. Unlike memory pressure this leaves no 60 s penalty (halved budgets,
    /// paused sweep) for the next open.
    static func pipelineConfig(_ config: AppConfig, base: PipelineConfig, closed: Bool = false) -> PipelineConfig {
        let automatic = PipelineConfig(screenLongSide: base.screenLongSide, previewLongSide: base.previewLongSide)
        var result = base
        result.tuning = automatic.tuning
        result.memoryBudget = automatic.memoryBudget
        result.screenBudget = automatic.screenBudget
        result.previewBudget = automatic.previewBudget
        result.fullBudget = automatic.fullBudget
        if let mb = config.cacheBudgetMB, mb > 0 {
            let total = mb << 20
            let factor = Double(total) / Double(max(automatic.memoryBudget, 1))
            result.memoryBudget = total
            result.screenBudget = Int(Double(automatic.screenBudget) * factor)
            result.previewBudget = Int(Double(automatic.previewBudget) * factor)
            result.fullBudget = Int(Double(automatic.fullBudget) * factor)
        }
        result.embeddedJPEG = config.embeddedJPEG
        result.wraps = config.wrap
        if closed {
            result.screenBudget /= 4
            result.fullBudget = 0  // the current image (pinned) keeps its own
            result.tuning.screenHorizonMs = 0
            result.tuning.previewHorizonMs = 0
            result.tuning.fullMaxCostMs = 0
            result.tuning.sweepEnabled = false
            result.tuning.metadataSweep = false
        }
        return result
    }

    /// Long side in device pixels of the largest attached screen (the screen tier must cover it).
    static func largestScreenLongSide() -> Int {
        let sides = NSScreen.screens.map { screen -> Int in
            let size = screen.frame.size
            return Int(max(size.width, size.height) * screen.backingScaleFactor)
        }
        return max(sides.max() ?? 3456, 1024)
    }
}

extension URL {
    /// It is one of `folders`, or inside one, by its path, in any letter case: no disk is asked.
    func isIn(_ folders: [URL]) -> Bool {
        let path = path
        return folders.contains { ViewerWindowController.isInside(path, $0.path) }
    }
}

/// Keeps decoded images alive past a cache replacement or trim and frees them on a utility queue: releasing a warm
/// cache (gigabytes of IOSurfaces and buffers) costs 13–23 ms, which must not stall the main thread on an open.
private final class DeferredRelease: @unchecked Sendable {
    private var images: [DecodedImage]

    init(_ images: [DecodedImage]) { self.images = images }

    /// Free the images `delay` seconds from now (after the next frames), then drain `pool` (its buffers too).
    func release(after delay: TimeInterval = 0, drainingPool pool: PixelBufferPool? = nil) {
        guard !images.isEmpty || pool != nil else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            self.images.removeAll()
            pool?.drain()
        }
    }
}

/// A listing another open stops (a tree's subfolders, #120): set on the main thread, read by the listing's thread
/// between two folders.
final class ListingCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() { lock.withLock { cancelled = true } }
}

/// Frees lists the viewer replaced (a folder's files, the listing its picks were read for) off the main thread: when
/// the viewer held their last reference, releasing them costs the main thread 0.65 ms for 5,000 files and 18 ms for
/// 50,000 (every URL is released, cold in the cache), before the first decode of an open or after every rescan.
private final class Retired: @unchecked Sendable {
    private var values: [Any]

    private init(_ values: [Any]) { self.values = values }

    /// Keep `values` and free them on a utility queue 100 ms from now. Call it before the main thread drops its own
    /// references: by then they are gone, and the values' last release happens there.
    static func release(_ values: Any...) {
        let retired = Retired(values)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) { retired.values.removeAll() }
    }
}

/// Files to find among many (a batch's, in the browsing set): by name, then URL, as the pipeline's lookup does (hashing a
/// name costs a fifth of hashing its URL); a name that more than one of them has (several folders) is found by URL.
private struct NamedFiles {
    private var byName: [String: URL] = [:]
    private var sharing: Set<URL> = []

    init(_ files: [ImageFile]) {
        byName.reserveCapacity(files.count)
        for file in files {
            if let first = byName.updateValue(file.url, forKey: file.name), first != file.url {
                byName[file.name] = first
                sharing.insert(file.url)
            }
        }
    }

    /// Every file's.
    var urls: Set<URL> { sharing.union(byName.values) }

    func contains(_ file: ImageFile) -> Bool { contains(file.url, name: file.name) }

    func contains(_ url: URL) -> Bool { contains(url, name: url.lastPathComponent) }

    private func contains(_ url: URL, name: String) -> Bool {
        if let found = byName[name], found == url { return true }
        return !sharing.isEmpty && sharing.contains(url)
    }
}

/// Carries a rescan's result from the thread that made it to the main thread, which takes it out (`take`): a block
/// that captured the result itself would release it only after it ran, past the span that measures the main thread's
/// share (`rescanStats`). Filled before the main-queue block is submitted, taken in it.
private final class RescanHandover: @unchecked Sendable {
    private var rescan: Rescan?

    init(_ rescan: Rescan?) { self.rescan = rescan }

    func take() -> Rescan? {
        let taken = rescan
        rescan = nil
        return taken
    }
}
