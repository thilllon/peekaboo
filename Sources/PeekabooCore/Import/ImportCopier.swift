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
    }

    public let plan: ImportPlan
    private let pieceSize: Int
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
    /// A file is through, copied or not.
    var afterFile: ((_ source: URL) -> Void)?
    /// The lane of a source instead of its disk's.
    var lane: ((ImportSource) -> Int)?

    /// `pieceSize`: what is read at a time.
    public init(_ plan: ImportPlan, pieceSize: Int = 8 << 20) {
        self.plan = plan
        self.pieceSize = pieceSize
        state = OSAllocatedUnfairLock(initialState: State(destinations: plan.request.destinations.count))
    }

    private struct State {
        var isStopped = false
        /// By destination: how many files it got, and why it takes no more.
        var placed: [Int]
        var ends: [(name: String, reason: String)?]
        /// By source that was taken out: the files not copied from it.
        var gone: [Int: Int] = [:]
        /// Files that are through, copied or not, and those of them that every destination which lacked them got.
        var through = 0, whole = 0
        var lanes: [Load] = []
        var report = ImportReport()

        init(destinations: Int) {
            placed = Array(repeating: 0, count: destinations)
            ends = Array(repeating: nil, count: destinations)
        }
    }

    /// How far a lane is.
    private struct Load {
        let bytes: Int64
        var done: Int64 = 0
        var started: UInt64?
        var isOver = false
    }

    /// Ends it from any thread: each lane at its next piece. What has a name stays.
    public func stop() { state.withLock { $0.isStopped = true } }

    public var progress: Progress {
        state.withLock { state in
            var speed = 0.0, left: Double?
            for lane in state.lanes where !lane.isOver && lane.done > 0 {
                guard let started = lane.started else { continue }
                let perSecond = Double(lane.done) / max(0.001, Trace.ms(since: started) / 1000)
                speed += perSecond
                left = max(left ?? 0, Double(lane.bytes - lane.done) / perSecond)
            }
            return Progress(files: state.report.copied, bytes: state.lanes.reduce(0) { $0 + $1.done }, bytesPerSecond: speed,
                            secondsLeft: left)
        }
    }

    /// Stopped, or no destination takes files any more: nothing more is read.
    private var isOver: Bool { state.withLock { $0.isStopped || !$0.ends.contains { $0 == nil } } }

    /// Copies everything and says what happened. Blocks: call it on a utility queue, once.
    public func run() -> ImportReport {
        let started = Trace.now()
        destinations = plan.request.destinations.map(Destination.init)
        state.withLock { $0.report.total = plan.items.count }
        for (n, destination) in destinations.enumerated() {
            guard let refused = destination.begin() else { continue }
            destinations[..<n].forEach { _ = $0.end() }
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
        let away = state.withLock { $0.ends.map { $0?.reason == Destination.takenOut } }
        let notes = zip(destinations, away).flatMap { $0.end(isKnownAway: $1) }
        return state.withLock { state in
            state.report.notes += notes
            // (What Stop left is not missing, unless there was no place for it any more.)
            let isLeft = state.isStopped && state.ends.contains { $0 == nil }
            state.report.missing = (isLeft ? state.through : plan.items.count) - state.whole
            state.report.isStopped = state.isStopped && state.through < plan.items.count
            for (n, end) in state.ends.enumerated() {
                guard let end else { continue }
                let files = plan.items.count { $0.needs[n] } - state.placed[n]
                state.report.ended.append(.init(name: end.name, reason: end.reason, files: files))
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
        let name: String
        let volume: String
        private let work: String
        private let device: dev_t
        private let inode: ino_t
        static let takenOut = "was taken out"
        /// The file `lock` in the working folder, held while the import runs.
        private var lock: Int32 = -1
        /// The folders that got files or folders, open, by inode: one that is renamed in Finder meanwhile is flushed all the same.
        private struct Changed {
            var folders: [ino_t: Int32] = [:]
            var isEmpty = true
            /// Why something may not be kept.
            var error: Int32 = 0

            mutating func flushed(_ code: Int32) { if code != 0, ![ENOTSUP, EINVAL, ENOTTY].contains(errno) { error = errno } }

            mutating func flush(_ inode: ino_t) {
                guard let folder = folders.removeValue(forKey: inode) else { return }
                flushed(fsync(folder))
                close(folder)
            }
        }
        private let changed = OSAllocatedUnfairLock(initialState: Changed())

        init(_ root: URL) {
            self.root = root
            name = root.lastPathComponent
            volume = ImportPlan.volumeName(of: root)
            work = root.path + "/.peekaboo-import"
            var st = stat()
            (device, inode) = stat(root.path, &st) == 0 ? (st.st_dev, st.st_ino) : (-1, 0)
        }

        /// It is still the folder that it was: its disk is not taken out, and nobody moved it.
        var isThere: Bool {
            var st = stat()
            return stat(root.path, &st) == 0 && st.st_dev == device && st.st_ino == inode
        }

        /// Makes the working folder and takes its lock, or says why not. Only who holds the lock deletes what a crash left there.
        func begin() -> String? {
            guard isThere else { return "\(name) is not there. Its disk may not be connected." }
            for _ in 0..<10 {
                var st = stat()
                guard mkdir(work, 0o755) == 0 || errno == EEXIST else { return "Cannot write into \(name): \(reason(errno))" }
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
                        return "Another Peekaboo is importing into this folder."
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
            return "Another Peekaboo is importing into this folder."
        }

        /// Has the disk keep what it got and takes the working folder away. What may not have been kept is said, but for a disk
        /// whose end the report has already (`isKnownAway`).
        func end(isKnownAway: Bool = false) -> [String] {
            guard lock >= 0 else { return [] }
            defer { close(lock) }
            let isThere = isThere
            let (isEmpty, error) = changed.withLock { [lock] changed in
                for inode in Array(changed.folders.keys) { changed.flush(inode) }
                if isThere, !changed.isEmpty, fcntl(lock, F_FULLFSYNC) != 0 { changed.flushed(fsync(lock)) }
                return (changed.isEmpty, changed.error)
            }
            guard isThere else {
                guard !isEmpty, !isKnownAway else { return [] }
                return ["\(name) \(Self.takenOut) before everything was written to it. Import again to see what is missing."]
            }
            unlink(work + "/lock")
            rmdir(work)
            return error == 0 ? [] : ["\(volume) may not have kept everything: \(reason(error)). Import again to see what is missing."]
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
            if file < 0, errno == ENOENT, isThere, mkdir(work, 0o755) == 0 { file = make() }
            guard file >= 0 else { return .failure(Failure(code: errno)) }
            _ = fcntl(file, F_NOCACHE, 1)
            return .success((url, file))
        }

        /// Gives the finished copy at `url` its name in `folder`, which is made when it is not there: 0, or why not.
        func place(_ url: URL, as name: String, in folder: String, _ names: FileOperations.StemIndex, before: ((URL) -> Void)?) -> Int32 {
            func once() -> Int32 {
                var at = root, made: [String] = []
                for part in folder.split(separator: "/") {
                    let item = names.item(String(part), in: at)
                    if mkdir(item.path, 0o755) == 0 { made.append(item.path) } else if errno != EEXIST { return undone(errno) }
                    at = item.url
                }
                func undone(_ code: Int32) -> Int32 {
                    for path in made.reversed() { rmdir(path) }
                    return code
                }
                before?(at)
                let code = FileOperations.renameExclusively(url.path, to: names.item(name, in: at).path)
                guard code == 0 else { return undone(code) }
                for path in [at.path] + made.map({ ($0 as NSString).deletingLastPathComponent }) { gotSomething(path) }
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

        func drop() {
            close(file)
            unlink(url.path)
        }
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
        /// The file at work: its copies, its checksum, what went wrong with it in a destination, and the bytes up to it and of it.
        private var at = -1
        private var copies: [Copy] = []
        private var hash = SHA256()
        private var problem: String?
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
                autoreleasepool { take(piece) }
                if piece.file >= 0 { close(piece.file) }
                free.put(piece)
            }
            dropCopies()
            for (n, files) in unread { ended(files, of: n) }
            copier.state.withLock { [number, timing] state in
                state.lanes[number].isOver = true
                state.report.timing.add(timing)
            }
        }

        private func take(_ piece: Piece) {
            guard !copier.isOver else { return dropCopies() }
            if piece.item != at { begin(piece) }
            timed(\.hashing) { hash.update(bufferPointer: piece.data) }
            timed(\.writing) { copies.removeAll { !write(piece, to: $0) } }
            within += Int64(piece.count)
            let done = before + within
            copier.state.withLock { [number] in $0.lanes[number].done = done }
            guard piece.isLast else { return }
            end(piece)
            copier.afterFile?(item(at).file.url)
        }

        private func begin(_ piece: Piece) {
            dropCopies()
            if at >= 0 { before += item(at).file.byteSize }
            at = piece.item
            within = 0
            hash = SHA256()
            problem = nil
            let takes = copier.state.withLock { [number] state in
                if state.lanes[number].started == nil { state.lanes[number].started = Trace.now() }
                return state.ends.map { $0 == nil }
            }
            for (n, destination) in copier.destinations.enumerated() where takes[n] && item(at).needs[n] && piece.error == nil {
                switch destination.makeFile() {
                case .success(let made): copies.append(Copy(destination: n, url: made.url, file: made.file))
                case .failure(let failure): failed(n, failure.code)
                }
            }
        }

        private func dropCopies() {
            copies.forEach { $0.drop() }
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
                    copy.drop()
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
            let end: (name: String, reason: String)
            switch code {
            case _ where !isThere: end = (destination.name, Destination.takenOut)
            case ENOSPC, EDQUOT: end = (destination.volume, "is full")
            case EROFS: end = (destination.volume, "can only be read")
            case EEXIST: return problem = "its name was taken meanwhile"
            default: return problem = reason(code)
            }
            copier.state.withLock { if $0.ends[n] == nil { $0.ends[n] = end } }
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

        /// The file is written whole, or could not be read.
        private func end(_ piece: Piece) {
            let item = item(at), title = source(item.source).title(of: item.file.url)
            if let error = piece.error {
                dropCopies()
                unread[item.source, default: []].append("\(title): \(error)")
                if !source(item.source).isThere, let files = unread.removeValue(forKey: item.source) { lost(item.source, files.count) }
                return
            }
            if let files = unread.removeValue(forKey: item.source) { ended(files, of: item.source) }
            let digest = hash.finalize()
            var placed: [Int] = [], notes: [String] = []
            while let copy = copies.popLast() {
                switch finish(copy, item, piece, digest) {
                case .placed(let withoutAttributes):
                    close(copy.file)
                    placed.append(copy.destination)
                    if let withoutAttributes { notes.append("\(title): copied without its Finder tags (\(reason(withoutAttributes)))") }
                case .stopped: return copy.drop()
                case .different:
                    copy.drop()
                    problem = "the copy on \(copier.destinations[copy.destination].volume) was not the same"
                case .failed(let code):
                    copy.drop()
                    failed(copy.destination, code)
                }
            }
            let isWhole = placed.count == item.needs.count { $0 }
            copier.state.withLock { [problem, placed, notes] state in
                state.through += 1
                if isWhole { state.whole += 1 }
                for n in placed { state.placed[n] += 1 }
                state.report.notes += notes
                if let problem {
                    state.report.failures.append("\(title): \(problem)")
                } else if !placed.isEmpty {
                    state.report.copied += 1
                    state.report.bytes += item.file.byteSize
                }
            }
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
            guard timed(\.flushing, { fcntl(copy.file, F_BARRIERFSYNC) == 0 || fsync(copy.file) == 0 }) else { return .failed(errno) }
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
