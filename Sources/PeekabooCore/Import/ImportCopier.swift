import CryptoKit
import Darwin
import Foundation
import os

/// Copies what an `ImportPlan` names (#131). Every file is read once, written to each destination that lacks it, read back from
/// the disk and compared, and only then gets its name: a file with a real name is always whole. Until then it is in the hidden
/// folder `.peekaboo-import` of the destination, which goes at the end. Nothing is overwritten, and a source is only read.
///
/// Each disk that photos come from has a lane, all at once: a reader that fills up to four pieces ahead, and a worker that hashes
/// and writes them. Everything is read and written past the page cache, which stays the viewer's, and which would give a copy
/// back without asking the disk.
public final class ImportCopier: @unchecked Sendable {
    /// What an import has done so far.
    public struct Progress: Equatable, Sendable {
        public let files: Int
        public let bytes: Int64
        public let bytesPerSecond: Double
        /// The slowest card's; nil until its speed is known.
        public let secondsLeft: Double?
        /// The destinations that take nothing more, while another one still does: `Backup is full`.
        public let ended: [String]
    }

    public let plan: ImportPlan
    /// Is told of each file that has its name, once its disk was told to keep it.
    private let record: ImportRecord?
    private let pieceSize: Int
    private let isForSecond: Bool
    /// By item: the other sources that rely on it (`ImportPlan.relies`).
    private let reliers: [Int: [Int]]
    /// Made by `run`, before its lanes: that looks at their disks.
    private var destinations: [Destination] = []
    private let state: OSAllocatedUnfairLock<State>

    // For tests. `reads` and `writes` give the error of reading a source's file or of writing a copy of it (0: none).
    var reads: ((_ source: URL) -> Int32)?
    var writes: ((_ copy: URL, _ source: URL) -> Int32)?
    /// A copy is written, but neither checked nor named.
    var afterWriting: ((_ copy: URL, _ source: URL) -> Void)?
    /// The folder of a checked copy is there, and the copy is about to get its name in it.
    var beforeNaming: ((_ folder: URL) -> Void)?
    /// Gives the error of having the disk keep a file (0: none): a copy, or at the end `lock`, for all that the disk got.
    var flushes: ((_ file: URL) -> Int32)?
    /// A destination that is not at its path any more went with its disk; else it was moved, if the disk still answers.
    var wentWithItsDisk: ((_ destination: URL) -> Bool)?
    /// A file is through, copied or not.
    var afterFile: ((_ source: URL) -> Void)?
    /// The lane of a source instead of its disk's.
    var lane: ((ImportSource) -> Int)?
    /// How long, in ms, what a disk got waits until the disk is told to keep it: what a crash takes from the record.
    var keepsAfter = 60_000.0

    /// `pieceSize`: what is read at a time.
    public init(_ plan: ImportPlan, record: ImportRecord? = nil, pieceSize: Int = 8 << 20) {
        self.plan = plan
        self.record = record
        self.pieceSize = pieceSize
        isForSecond = !plan.items.isEmpty && plan.items.allSatisfy(\.isGone)
        reliers = Dictionary(grouping: plan.relies.enumerated().flatMap { n, items in items.map { (item: $0, source: n) } }, by: \.item)
            .mapValues { $0.map(\.source) }
        state = OSAllocatedUnfairLock(initialState: State(destinations: plan.request.destinations.count))
    }

    private struct State {
        var isStopped = false
        /// By destination: how many files it got, those it did not get though the card gave them, each with the reason, and why it
        /// takes no more.
        var placed: [Int]
        var failures: [[String]]
        var ends: [End?]
        /// By source that was taken out: the files not copied from it.
        var gone: [Int: Int] = [:]
        /// Files that are through, copied or not, and those of them that every destination which lacked them got.
        var through = 0, whole = 0
        /// By source: how many files the plan has of it, and how many of these, and of those of others that it relies on, are not whole.
        var files: [Int: Int] = [:], lacking: [Int: Int] = [:]
        var done: Set<Int> = []
        /// Of the whole ones, those that To does not get again (`Item.isGone`); and how many it got again, whatever the second place did.
        var wholeGone = 0, again = 0
        /// The folders of the plan, and by destination how many of its photos each has, copied there or there before.
        var folders: [String] = []
        var photos: [[String: Int]]
        var lanes: [Load] = []
        var report = ImportReport()

        init(destinations: Int) {
            placed = Array(repeating: 0, count: destinations)
            failures = Array(repeating: [], count: destinations)
            ends = Array(repeating: nil, count: destinations)
            photos = Array(repeating: [:], count: destinations)
        }

        /// The destination to look through the photos in: the first that still takes files, else the one that has the most.
        var toLookAt: Int {
            if let open = ends.firstIndex(where: { $0 == nil }) { return open }
            let counts = zip(photos, ends).map { $1?.isGone == true ? 0 : $0.values.reduce(0, +) }
            return counts.firstIndex(of: counts.max() ?? 0) ?? 0
        }
    }

    /// Why a destination takes no more.
    private struct End {
        let name: String
        let reason: String
        /// The folder itself is not at its path any more.
        var isGone = false
        var wasMoved = false
    }

    /// How far a lane is.
    private struct Load {
        let bytes: Int64
        /// What was read and written, and what is not even read, as no destination takes it any more.
        var done: Int64 = 0
        var skipped: Int64 = 0
        /// Since when its speed counts, and what was done by then: its start, or the end of a destination, which may have been the
        /// slowest.
        var mark: (time: UInt64, done: Int64)?
        var isOver = false
    }

    /// Ends it from any thread: each lane at its next piece. What has a name stays.
    public func stop() { state.withLock { $0.isStopped = true } }

    public var progress: Progress {
        state.withLock { state in
            var speed = 0.0, left: Double?
            for lane in state.lanes where !lane.isOver {
                guard let mark = lane.mark, lane.done > mark.done else { continue }
                let perSecond = Double(lane.done - mark.done) / max(0.001, Trace.ms(since: mark.time) / 1000)
                speed += perSecond
                left = max(left ?? 0, Double(lane.bytes - lane.done - lane.skipped) / perSecond)
            }
            return Progress(files: state.report.copied, bytes: state.lanes.reduce(0) { $0 + $1.done + $1.skipped }, bytesPerSecond: speed,
                            secondsLeft: left, ended: state.ends.compactMap { $0.map { "\($0.name) \($0.reason)" } })
        }
    }

    /// To still lacks some of the files that it is to get again: only Import Anyway goes on with those.
    public var needsAnyway: Bool { state.withLock { $0.again < plan.again } }

    /// The sources, by their place in the request, that may be taken out though the import goes on, and how many files of each were
    /// copied. Every one of these was checked and has its name in each destination that lacked it, whose disk has been told to keep
    /// it, and nothing more is read from there. So was every file of another source that is copied for both (the two slots of a camera):
    /// until then this one may be the only other place that has it. A source without any file of either kind is done from the start.
    public var done: [Int: Int] {
        state.withLock { state in Dictionary(uniqueKeysWithValues: state.done.map { ($0, state.files[$0] ?? 0) }) }
    }

    /// The item `n` is whole, and its file closed. When it was the last one that a source waited for and other sources are not
    /// through, the disks are told to keep what they got: else that waits for the end.
    private func isThrough(with n: Int) {
        let due = state.withLock { state in
            ([plan.items[n].source] + (reliers[n] ?? [])).filter { source in
                state.lacking[source, default: 0] -= 1
                return state.lacking[source] == 0 && state.through < plan.items.count
            }
        }
        guard !due.isEmpty, destinations.allSatisfy({ $0.keepsAll() }) else { return }
        state.withLock { $0.done.formUnion(due) }
    }

    /// The folders with photos that Peekaboo shows, in the order of the plan: those of the `place`th destination so far, or of the
    /// first one that still takes files (once none does, of the one with the most photos). No look at the disk: one may have gone
    /// since.
    public func folders(in place: Int? = nil) -> [URL] {
        state.withLock { state in
            // (Not in To when it neither gets nor has any, as it had them all before.)
            let n = isForSecond ? 1 : place ?? state.toLookAt, root = plan.request.destinations[n]
            return state.folders.filter { state.photos[n][$0] != nil }.map {
                $0.isEmpty ? root : root.appendingPathComponent($0, isDirectory: true)
            }
        }
    }

    /// Stopped, or no destination takes files any more: nothing more is read.
    private var isOver: Bool { state.withLock { $0.isStopped || !$0.ends.contains { $0 == nil } } }

    /// Copies everything and says what happened. Blocks: call it on a utility queue, once.
    public func run() -> ImportReport {
        let started = Trace.now()
        destinations = zip(plan.request.destinations, plan.places).map {
            Destination($0, $1, isOnly: plan.places.count == 1, record: record, wentWithItsDisk: wentWithItsDisk, flushes: flushes)
        }
        var seen: Set<String> = []
        let folders = plan.items.map(\.folder).filter { seen.insert($0).inserted }
        let files = Dictionary(plan.items.lazy.map { ($0.source, 1) }, uniquingKeysWith: +)
        let relied = plan.relies.enumerated().filter { !$1.isEmpty }.map { ($0, $1.count) }
        let lacking = files.merging(relied, uniquingKeysWith: +)
        state.withLock {
            ($0.report.total, $0.report.left, $0.folders) = (plan.items.count, plan.lacking - plan.before, folders)
            ($0.files, $0.lacking) = (files, lacking)
            $0.done = Set(plan.request.sources.indices).subtracting(lacking.keys)
        }
        for (n, destination) in destinations.enumerated() {
            guard let refused = destination.begin() else { continue }
            destinations[...n].forEach { _ = $0.end() }
            return state.withLock {
                $0.report.refused = refused
                return $0.report
            }
        }
        let sources = plan.request.sources
        let lanes = Dictionary(grouping: plan.items.indices) { index -> Int in
            let source = sources[plan.items[index].source]
            return lane?(source) ?? Int(source.device)
        }.sorted { $0.key < $1.key }.map(\.value)
        state.withLock {
            $0.lanes = lanes.map { Load(bytes: $0.reduce(0) { $0 + plan.items[$1].file.byteSize }) }
        }
        let group = DispatchGroup()
        for (n, items) in lanes.enumerated() {
            // (A queue for each: a busy pool could run the lanes one after another.)
            DispatchQueue(label: "peekaboo.import.copy", qos: .utility).async(group: group) { Lane(self, n, items).run() }
        }
        group.wait()
        let gone = state.withLock { $0.ends.map { $0?.isGone == true } }
        let notes = zip(destinations, gone).map { $0.end(isKnownGone: $1) }
        return state.withLock { state in
            state.report.notes += notes.compactMap { $0 }
            (state.report.before, state.report.beforeFolder, state.report.to) = (plan.before, plan.beforeFolder, plan.places[0].folder)
            state.report.needsAnyway = state.again < plan.again
            // (What Stop left is not missing, unless there was no place for it any more.)
            let isLeft = state.isStopped && state.ends.contains { $0 == nil }
            state.report.missing = (isLeft ? state.through : plan.items.count) - state.whole
            state.report.left = plan.lacking - plan.before - (state.whole - state.wholeGone)
            state.report.isStopped = state.isStopped && state.through < plan.items.count
            for (n, end) in state.ends.enumerated() {
                guard let end else { continue }
                let place = plan.places[n], files = place.needs - state.placed[n]
                // (The disk of both ended: the folder says which files.)
                let folder = end.wasMoved ? "it" : plan.places.count > 1 && end.name != place.name ? place.name : nil
                state.report.ended.append(.init(name: end.name, reason: end.reason, files: files, folder: folder))
            }
            if plan.places.count > 1 {
                state.report.places = plan.places.enumerated().map { n, place in
                    .init(name: place.name, needed: place.needs, got: state.placed[n], failures: state.failures[n], isKept: notes[n] == nil)
                }
                state.report.areTwoDisks = plan.isOneDisk == false
            }
            state.report.gone = state.gone.sorted { $0.key < $1.key }.map { .init(source: sources[$0.key].name, files: $0.value) }
            state.report.seconds = Trace.ms(since: started) / 1000
            let timing = state.report.timing
            Trace.log("import copied=\(state.report.copied)/\(plan.items.count) bytes=\(state.report.bytes) "
                + String(format: "s=%.1f waiting=%.1f hashing=%.1f writing=%.1f flushing=%.1f checking=%.1f", state.report.seconds,
                         timing.waiting, timing.hashing, timing.writing, timing.flushing, timing.checking))
            return state.report
        }
    }

    // MARK: Where to

    /// One folder that photos are copied into.
    private final class Destination: @unchecked Sendable {
        let root: URL
        let place: ImportPlan.Place
        /// What it is called when something is wrong with the folder.
        private var name: String { place.name }
        /// The working folder: its name in `root`, and its path.
        private static let workName = ".peekaboo-import"
        private let work: String
        private let isBusy: String
        private let record: ImportRecord?
        private let wentWithItsDisk: ((URL) -> Bool)?
        private let flushes: ((URL) -> Int32)?
        /// `root`, open while the import runs. Folders are made by it: once the disk is gone, a path could lead to another one.
        private var top: Int32 = -1
        /// The file `lock` in the working folder, held while the import runs.
        private var lock: Int32 = -1
        /// The folders that got files or folders, open, by inode: one that is renamed in Finder meanwhile is flushed all the same.
        private struct Changed {
            var folders: [ino_t: Int32] = [:]
            var isEmpty = true
            /// Why something may not be kept.
            var error: Int32 = 0
            /// The files that got their names since the disk was last told to keep what it has, at `kept`.
            var named: [ImportRecord.Entry] = []
            var kept = Trace.now()

            /// `code`: the error of a flush. (Servers and some disks flush files and no folders.)
            mutating func flushed(_ code: Int32) { if code != 0, !cannotFlush.contains(code) { error = code } }

            mutating func flush(_ inode: ino_t) {
                guard let folder = folders.removeValue(forKey: inode) else { return }
                flushed(fsync(folder) == 0 ? 0 : errno)
                close(folder)
            }
        }
        private let changed = OSAllocatedUnfairLock(initialState: Changed())

        init(_ root: URL, _ place: ImportPlan.Place, isOnly: Bool, record: ImportRecord?, wentWithItsDisk: ((URL) -> Bool)?,
             flushes: ((URL) -> Int32)?) {
            self.root = root
            self.place = place
            self.record = record
            self.wentWithItsDisk = wentWithItsDisk
            self.flushes = flushes
            isBusy = "Another Peekaboo is importing into \(isOnly ? "this folder" : place.name)."
            work = root.path + "/" + Self.workName
        }

        private func isOwn(_ st: stat) -> Bool { st.st_dev == place.device && st.st_ino == place.inode }

        /// It is still the folder of the plan: its disk is not taken out, and nobody moved it.
        var isThere: Bool {
            var st = stat()
            return stat(root.path, &st) == 0 && isOwn(st)
        }

        /// Why it is not there any more. Of a disk that is gone the open folder says nothing; one that was moved is still that folder.
        var gone: End {
            var st = stat()
            if wentWithItsDisk?(root) ?? (fstat(top, &st) != 0) { return End(name: name, reason: "was taken out", isGone: true) }
            return End(name: place.folder, reason: "was moved or renamed", isGone: true, wasMoved: true)
        }

        /// Makes the working folder and takes its lock, or says why not. Only who holds the lock deletes what a crash left there.
        func begin() -> String? {
            var st = stat()
            top = open(root.path, O_SEARCH | O_CLOEXEC)
            let error = errno
            guard top >= 0 ? fstat(top, &st) == 0 && isOwn(st) : isThere else {
                return "\(place.folder) is not there. Its disk may not be connected."
            }
            guard top >= 0 else { return "Cannot write into \(name): \(reason(error))" }
            for _ in 0..<10 {
                guard mkdirat(top, Self.workName, 0o755) == 0 || errno == EEXIST else {
                    return "Cannot write into \(name): \(reason(errno))"
                }
                // (Not through a link, which could lead anywhere.)
                guard lstat(work, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
                    return "Cannot write into \(name): \(work) is in the way"
                }
                let file = open(work + "/lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o644)
                if file < 0 {
                    if errno == ENOENT { continue }
                    return "Cannot write into \(name): \(reason(errno))"
                }
                if flock(file, LOCK_EX | LOCK_NB) != 0 {
                    if errno == EWOULDBLOCK {
                        close(file)
                        return isBusy
                    }
                    lock = file  // a server that knows no locks
                    return nil
                }
                var now = stat()
                if fstat(file, &st) == 0, lstat(work + "/lock", &now) == 0, st.st_ino == now.st_ino {
                    lock = file
                    for left in (try? FileManager.default.contentsOfDirectory(atPath: work)) ?? []
                    where UUID(uuidString: left.hasPrefix("._") ? String(left.dropFirst(2)) : left) != nil {
                        unlink(work + "/" + left)
                    }
                    return nil
                }
                close(file)  // that of an import which ended just now
            }
            return isBusy
        }

        /// Has the disk keep what it got and takes the working folder away. What may not have been kept is said, but for a folder
        /// whose end the report has already (`isKnownGone`).
        func end(isKnownGone: Bool = false) -> String? {
            defer { for file in [lock, top] where file >= 0 { close(file) } }
            guard lock >= 0 else { return nil }
            let (isEmpty, error) = keep()
            // (By the open folder, which somebody may have moved.)
            unlinkat(top, Self.workName + "/lock", 0)
            unlinkat(top, Self.workName, AT_REMOVEDIR)
            // (Asked again: a slow disk flushes for a while, and somebody who sees that all is copied may take it out.)
            guard isThere else {
                guard !isEmpty, !isKnownGone else { return nil }
                let gone = gone
                return "\(gone.name) \(gone.reason) before everything was written to it. Import again to see what is missing."
            }
            return error == 0 ? nil : "\(place.disk) may not have kept everything: \(reason(error)). Import again to see what is missing."
        }

        /// Has the disk keep what it got, and then has the record know it. Not before: a power cut could take a photo whose name is in the
        /// record already, and no import would bring it again. (One that is there and not in the record may come once more.)
        @discardableResult
        private func keep() -> (isEmpty: Bool, error: Int32) {
            let (isEmpty, error, named) = changed.withLock { changed -> (Bool, Int32, [ImportRecord.Entry]) in
                for inode in Array(changed.folders.keys) { changed.flush(inode) }
                if isThere, !changed.isEmpty {
                    changed.flushed(flush(lock, F_FULLFSYNC, flushes?(URL(fileURLWithPath: work + "/lock", isDirectory: false))))
                }
                changed.kept = Trace.now()
                guard changed.error == 0, isThere else { return (changed.isEmpty, changed.error, []) }
                defer { changed.named = [] }
                return (changed.isEmpty, 0, changed.named)
            }
            if !named.isEmpty { record?.add(named) }
            return (isEmpty, error)
        }

        /// Has the disk keep what it got, and says whether it does, for certain.
        func keepsAll() -> Bool { keep().error == 0 && isThere }

        /// `file` has its name; it is for the record, at the latest `limit` ms from now.
        func got(_ file: ImageFile, _ content: UInt64, keepsAfter limit: Double) {
            guard let id = place.id else { return }
            let isDue = changed.withLock { changed in
                changed.named.append(.init(file: ImportRecord.key(file, in: id), content: content))
                return Trace.ms(since: changed.kept) >= limit
            }
            if isDue { keep() }
        }

        /// The folder at `path` got something that the disk is to keep. It is flushed at the end, or when many are open.
        private func gotSomething(_ path: String) {
            changed.withLock { changed in
                changed.isEmpty = false
                var st = stat()
                guard stat(path, &st) == 0 else { return changed.error = errno }
                guard changed.folders[st.st_ino] == nil else { return }
                let folder = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard folder >= 0 else { return changed.error = errno }
                if changed.folders.count == 16, let any = changed.folders.keys.first { changed.flush(any) }
                changed.folders[st.st_ino] = folder
            }
        }

        /// A new, empty file in the working folder.
        func makeFile() -> Result<(url: URL, file: Int32), Failure> {
            let url = URL(fileURLWithPath: work, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: false)
            func make() -> Int32 { open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o644) }
            var file = make()
            // (Without a lock, another import may have taken the folder away.)
            if file < 0, errno == ENOENT, isThere, mkdirat(top, Self.workName, 0o755) == 0 { file = make() }
            guard file >= 0 else { return .failure(Failure(code: errno)) }
            _ = fcntl(file, F_NOCACHE, 1)
            return .success((url, file))
        }

        /// Takes a copy without a name away, also when the folder was moved.
        func remove(_ url: URL) { unlinkat(top, Self.workName + "/" + url.lastPathComponent, 0) }

        /// Gives the finished copy at `url` its name in `folder`, which is made when it is not there: 0, or why not.
        func place(_ url: URL, as name: String, in folder: String, _ names: FileOperations.StemIndex, before: ((URL) -> Void)?) -> Int32 {
            func once() -> Int32 {
                // `inside`, `made`: paths in `root`.
                var at = root, inside = "", made: [String] = []
                for part in folder.split(separator: "/") {
                    let item = names.item(String(part), in: at)
                    inside += (inside.isEmpty ? "" : "/") + item.name
                    if mkdirat(top, inside, 0o755) == 0 { made.append(inside) } else if errno != EEXIST { return undone(errno) }
                    at = item.url
                }
                func undone(_ code: Int32) -> Int32 {
                    for path in made.reversed() { unlinkat(top, path, AT_REMOVEDIR) }
                    return code
                }
                before?(at)
                let code = FileOperations.renameExclusively(url.path, to: names.item(name, in: at).path)
                guard code == 0 else { return undone(code) }
                for path in [at.path] + made.map({ (root.path + "/" + $0 as NSString).deletingLastPathComponent }) { gotSomething(path) }
                return 0
            }
            let code = once()
            // Somebody renamed the folder at that moment: it is made again, as it is for the next file.
            return code == ENOENT && access(url.path, F_OK) == 0 && isThere ? once() : code
        }
    }

    private struct Failure: Error { let code: Int32 }

    // MARK: A lane

    /// Hands values from one thread to another, in order.
    private final class Belt<Value>: @unchecked Sendable {
        private let condition = NSCondition()
        private var values: [Value]
        init(_ values: [Value] = []) { self.values = values }

        func put(_ value: Value) {
            condition.lock()
            values.append(value)
            condition.signal()
            condition.unlock()
        }

        func take() -> Value {
            condition.lock()
            defer { condition.unlock() }
            while values.isEmpty { condition.wait() }
            return values.removeFirst()
        }
    }

    /// A piece of a file, in memory that the drive can write from directly (16 KB pages).
    private final class Piece: @unchecked Sendable {
        let memory: UnsafeMutableRawBufferPointer
        var item = 0
        var count = 0
        var isLast = false
        /// Why the file cannot be read: its last piece.
        var error: String?
        /// The file itself, with its last piece: for its attributes and times.
        var file: Int32 = -1
        var info = stat()

        init(size: Int) { memory = .allocate(byteCount: size, alignment: 16 << 10) }
        deinit { memory.deallocate() }
        var data: UnsafeRawBufferPointer { UnsafeRawBufferPointer(rebasing: memory[0..<count]) }
    }

    /// A copy that has no name yet.
    private struct Copy {
        let destination: Int
        let url: URL
        let file: Int32
    }

    /// The files of one disk, one after another: `run` hashes, writes, checks and names them on the thread that calls it, `read`
    /// reads them on another.
    private final class Lane: @unchecked Sendable {
        private let copier: ImportCopier
        private let number: Int
        private let items: [Int]
        private let free: Belt<Piece>
        private let filled = Belt<Piece?>()
        private let own: Piece
        private let names = FileOperations.StemIndex()
        private var timing = ImportReport.Timing()
        /// The file at work: its copies, its checksum, what went wrong with it by destination, and the bytes up to it and of it.
        private var at = -1
        private var copies: [Copy] = []
        private var hash = SHA256()
        /// What the record keeps of it.
        private var sample: ImportRecord.Sample?
        private var problems: [Int: String] = [:]
        private var before: Int64 = 0, within: Int64 = 0
        /// By source, files that could not be read since the last one that could: a card that was pulled fails like a bad file until
        /// macOS sees that it is gone.
        private var unread: [Int: [String]] = [:]

        init(_ copier: ImportCopier, _ number: Int, _ items: [Int]) {
            self.copier = copier
            self.number = number
            self.items = items
            free = Belt((0..<4).map { _ in Piece(size: copier.pieceSize) })
            own = Piece(size: copier.pieceSize)
        }

        private func item(_ n: Int) -> ImportPlan.Item { copier.plan.items[n] }
        private func source(_ n: Int) -> ImportSource { copier.plan.request.sources[n] }

        // MARK: Reading

        private func read() {
            defer { filled.put(nil) }
            ImportSource.withoutAccessTimes {
                var gone: Set<Int> = []
                for n in items {
                    if copier.isOver { return }
                    let item = item(n)
                    if gone.contains(item.source) {
                        lost(item.source, 1)
                    } else if !copier.state.withLock({ state in state.ends.indices.contains { item.needs[$0] && state.ends[$0] == nil } }) {
                        // Only a disk that takes nothing more lacks it.
                        copier.state.withLock { [number] state in
                            state.through += 1
                            state.lanes[number].skipped += item.file.byteSize
                        }
                    } else if !read(n, item), !source(item.source).isThere {
                        gone.insert(item.source)
                    }
                }
            }
        }

        /// Reads a file into pieces; false when that failed.
        private func read(_ n: Int, _ item: ImportPlan.Item) -> Bool {
            let file = open(FileOperations.Item(item.file.url, name: item.file.name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            var error = file < 0 ? reason(errno) : nil, info = stat(), left = Int(item.file.byteSize)
            /// It is as it was listed.
            func isUnchanged() -> Bool {
                fstat(file, &info) == 0 && info.st_size == item.file.byteSize
                    && FolderScanner.seconds(info.st_mtimespec) == item.file.modified
            }
            if file >= 0 {
                _ = fcntl(file, F_NOCACHE, 1)
                if !isUnchanged() { error = "it changed since it was listed" }
            }
            while true {
                if copier.isOver {
                    if file >= 0 { close(file) }
                    return true
                }
                let piece = free.take()
                var count = 0
                while error == nil, left > 0, count < piece.memory.count {
                    let planned = copier.reads?(item.file.url) ?? 0
                    let got = planned == 0 ? Darwin.read(file, piece.memory.baseAddress! + count, min(left, piece.memory.count - count)) : -1
                    if got < 0 { error = reason(planned == 0 ? errno : planned) } else if got == 0 { error = "it changed while it was read" }
                    count += max(0, got)
                    left -= max(0, got)
                }
                if error == nil, left == 0, !isUnchanged() { error = "it changed while it was read" }
                piece.item = n
                piece.count = count
                piece.isLast = error != nil || left == 0
                piece.error = error
                piece.info = info
                piece.file = piece.isLast ? file : -1
                let isLast = piece.isLast
                filled.put(piece)
                if isLast { return error == nil }
            }
        }

        // MARK: Writing

        func run() {
            DispatchQueue(label: "peekaboo.import.read", qos: .utility).async { self.read() }
            while let piece = timed(\.waiting, { filled.take() }) {
                let isWhole = autoreleasepool { take(piece) }
                if piece.file >= 0 { close(piece.file) }
                if isWhole { timed(\.flushing) { copier.isThrough(with: piece.item) } }
                free.put(piece)
            }
            dropCopies()
            for (n, files) in unread { ended(files, of: n) }
            copier.state.withLock { [number, timing] state in
                state.lanes[number].isOver = true
                state.report.timing.add(timing)
            }
        }

        /// True when it was the last piece of a file that has its name in each destination that lacked it now.
        private func take(_ piece: Piece) -> Bool {
            guard !copier.isOver else {
                dropCopies()
                return false
            }
            if piece.item != at { begin(piece) }
            timed(\.hashing) {
                hash.update(bufferPointer: piece.data)
                sample?.add(piece.data, at: within)
            }
            timed(\.writing) { copies.removeAll { !write(piece, to: $0) } }
            within += Int64(piece.count)
            let done = before + within
            copier.state.withLock { [number] in $0.lanes[number].done = done }
            guard piece.isLast else { return false }
            let isWhole = end(piece)
            copier.afterFile?(item(at).file.url)
            return isWhole
        }

        private func begin(_ piece: Piece) {
            dropCopies()
            if at >= 0 { before += item(at).file.byteSize }
            at = piece.item
            within = 0
            hash = SHA256()
            sample = copier.record == nil ? nil : .init(of: item(at).file)
            problems = [:]
            let takes = copier.state.withLock { [number] state in
                if state.lanes[number].mark == nil { state.lanes[number].mark = (Trace.now(), 0) }
                return state.ends.map { $0 == nil }
            }
            for (n, destination) in copier.destinations.enumerated() where takes[n] && item(at).needs[n] && piece.error == nil {
                switch destination.makeFile() {
                case .success(let made): copies.append(Copy(destination: n, url: made.url, file: made.file))
                case .failure(let failure): failed(n, failure.code)
                }
            }
        }

        private func drop(_ copy: Copy) {
            close(copy.file)
            copier.destinations[copy.destination].remove(copy.url)
        }

        private func dropCopies() {
            copies.forEach(drop)
            copies = []
        }

        /// Writes a piece to a copy; false when that failed, and the copy is gone.
        private func write(_ piece: Piece, to copy: Copy) -> Bool {
            var data = piece.data[...]
            while !data.isEmpty {
                let planned = copier.writes?(copy.url, item(at).file.url) ?? 0
                let count = planned == 0 ? Darwin.write(copy.file, UnsafeRawBufferPointer(rebasing: data).baseAddress, data.count) : -1
                guard count > 0 else {
                    let code = planned != 0 ? planned : count < 0 ? errno : EIO
                    drop(copy)
                    failed(copy.destination, code)
                    return false
                }
                data = data.dropFirst(count)
            }
            return true
        }

        /// Something failed in a destination. One that is full, locked or away takes nothing more, and the others go on; anything
        /// else is this file's.
        private func failed(_ n: Int, _ code: Int32) {
            let destination = copier.destinations[n], isThere = destination.isThere
            let end: End
            switch code {
            case _ where !isThere: end = destination.gone
            case ENOSPC, EDQUOT: end = End(name: destination.place.disk, reason: "is full")
            case EROFS: end = End(name: destination.place.disk, reason: "can only be read")
            case EEXIST: return problems[n] = "its name was taken meanwhile"
            default: return problems[n] = reason(code)
            }
            copier.state.withLock { state in
                guard state.ends[n] == nil else { return }
                state.ends[n] = end
                for lane in state.lanes.indices where state.lanes[lane].mark != nil {
                    state.lanes[lane].mark = (Trace.now(), state.lanes[lane].done)
                }
            }
        }

        /// `count` more files of a card that was taken out.
        private func lost(_ n: Int, _ count: Int) {
            copier.state.withLock { state in
                state.through += count
                state.gone[n, default: 0] += count
            }
        }

        /// Files of a source that could not be read: each by its name, unless the whole card is gone.
        private func ended(_ files: [String], of n: Int) {
            guard source(n).isThere else { return lost(n, files.count) }
            copier.state.withLock { state in
                state.through += files.count
                state.report.failures += files
            }
        }

        /// The file is written whole, or could not be read. True when it has its name in each destination that lacked it.
        private func end(_ piece: Piece) -> Bool {
            let item = item(at), title = source(item.source).title(of: item.file.url)
            if let error = piece.error {
                dropCopies()
                unread[item.source, default: []].append("\(title): \(error)")
                if !source(item.source).isThere, let files = unread.removeValue(forKey: item.source) { lost(item.source, files.count) }
                return false
            }
            if let files = unread.removeValue(forKey: item.source) { ended(files, of: item.source) }
            let digest = hash.finalize(), isPhoto = FolderScanner.isSupported(name: item.name), content = sample?.content
            var placed = 0
            while let copy = copies.popLast() {
                let n = copy.destination, place = copier.destinations[n].place
                switch finish(copy, item, piece, digest) {
                case .placed(let withoutAttributes):
                    close(copy.file)
                    placed += 1
                    copier.state.withLock { state in
                        state.placed[n] += 1
                        if n == 0, item.isAgain { state.again += 1 }
                        if isPhoto { state.photos[n][item.folder, default: 0] += 1 }
                        guard let withoutAttributes else { return }
                        let onto = copier.destinations.count > 1 ? " to \(place.name)" : ""
                        state.report.notes.append("\(title): copied\(onto) without its Finder tags (\(reason(withoutAttributes)))")
                    }
                    if let content { timed(\.flushing) { copier.destinations[n].got(item.file, content, keepsAfter: copier.keepsAfter) } }
                case .stopped:
                    drop(copy)
                    return false
                case .different:
                    drop(copy)
                    problems[n] = "the copy on \(place.disk) was not the same"
                case .failed(let code):
                    drop(copy)
                    failed(n, code)
                }
            }
            let isWhole = placed == item.needs.count { $0 }
            copier.state.withLock { [problems, placed] state in
                state.through += 1
                if isWhole { state.whole += 1 }
                if isWhole, item.isGone { state.wholeGone += 1 }
                for n in item.needs.indices where isPhoto && !item.needs[n] && !(n == 0 && item.isGone) {
                    state.photos[n][item.folder, default: 0] += 1
                }
                for (n, problem) in problems {
                    if state.failures.count > 1 { state.failures[n].append("\(title): \(problem)") } else {
                        state.report.failures.append("\(title): \(problem)")
                    }
                }
                if problems.isEmpty, placed > 0 {
                    state.report.copied += 1
                    state.report.bytes += item.file.byteSize
                }
            }
            return isWhole
        }

        private enum Outcome {
            /// With the error that kept its attributes from it.
            case placed(withoutAttributes: Int32?)
            case different, stopped, failed(Int32)
        }

        /// All of the file is written: its attributes and times, then what the disk itself holds of it, then its name.
        private func finish(_ copy: Copy, _ item: ImportPlan.Item, _ piece: Piece, _ digest: SHA256.Digest) -> Outcome {
            copier.afterWriting?(copy.url, item.file.url)
            var withoutAttributes: Int32?
            if flistxattr(piece.file, nil, 0, 0) > 0, fcopyfile(piece.file, copy.file, nil, copyfile_flags_t(COPYFILE_XATTR)) != 0 {
                let code = errno
                if [ENOSPC, EDQUOT, EROFS, EIO, ENXIO].contains(code) { return .failed(code) }
                withoutAttributes = code
            }
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), piece.info.st_mtimespec]
            guard futimens(copy.file, &times) == 0 else { return .failed(errno) }
            var made = piece.info.st_birthtimespec
            if made.tv_sec > 0 {  // where the disk keeps it: APFS, HFS+
                var request = attrlist()
                request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
                request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
                fsetattrlist(copy.file, &request, &made, MemoryLayout<timespec>.size, 0)
            }
            let unkept = timed(\.flushing) { flush(copy.file, F_BARRIERFSYNC, copier.flushes?(copy.url)) }
            guard unkept == 0 else { return .failed(unkept) }
            if let outcome = timed(\.checking, { check(copy, digest) }) { return outcome }
            let code = copier.destinations[copy.destination].place(copy.url, as: item.name, in: item.folder, names, before: copier.beforeNaming)
            return code == 0 ? .placed(withoutAttributes: withoutAttributes) : .failed(code)
        }

        /// Reads the copy back: nil when it is what the card gave.
        private func check(_ copy: Copy, _ digest: SHA256.Digest) -> Outcome? {
            var hash = SHA256(), offset: off_t = 0
            while true {
                if copier.isOver { return .stopped }
                let count = pread(copy.file, own.memory.baseAddress, own.memory.count, offset)
                if count < 0 { return .failed(errno) }
                if count == 0 { return hash.finalize() == digest ? nil : .different }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: own.memory[0..<count]))
                offset += off_t(count)
            }
        }

        private func timed<T>(_ part: WritableKeyPath<ImportReport.Timing, Double>, _ body: () -> T) -> T {
            let started = Trace.now()
            defer { timing[keyPath: part] += Trace.ms(since: started) / 1000 }
            return body()
        }
    }
}

private func reason(_ code: Int32) -> String { String(cString: strerror(code)) }

/// What a file system without a flush of that kind says: a server's, some that are no macOS's own.
private let cannotFlush: Set<Int32> = [ENOTSUP, EOPNOTSUPP, EINVAL, ENOTTY, ENOSYS]

/// Has the disk keep `file`, by `command` (`F_BARRIERFSYNC`, `F_FULLFSYNC`), or by `fsync` only where there is no such command: 0,
/// or why it may not have kept it. After any other error `fsync` can say that all is well. `planned`: a test's error.
private func flush(_ file: Int32, _ command: Int32, _ planned: Int32?) -> Int32 {
    let code = planned.flatMap { $0 == 0 ? nil : $0 } ?? (fcntl(file, command) == 0 ? 0 : errno)
    guard cannotFlush.contains(code) else { return code }
    return fsync(file) == 0 ? 0 : errno
}
