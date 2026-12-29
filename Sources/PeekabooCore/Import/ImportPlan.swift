import Darwin
import Foundation

/// The folder that an import makes inside To (#131): a template of the day a shot was taken, by the time the camera wrote its
/// file, and of its card's name. `/` makes a folder inside a folder. Empty: To itself. Nothing of a photo is read for it.
public struct ImportFolder: Equatable, Sendable {
    private static let day: [String: RenameTemplate.Part] = ["date": .date, "year": .year, "month": .month, "day": .day]
    /// Every placeholder, as the import window and docs/CONFIG.md list them.
    public static let placeholderList = "{date} {year} {month} {day} {card}"

    private let parts: [String]

    /// Throws `RenameTemplate.Invalid` for a placeholder there is not, and for a part that is no name of a visible folder (`..`).
    public init(_ text: String) throws {
        parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/").map(String.init)
        _ = try path(for: 0, card: "card")
    }

    /// The path inside To, `2026/12-26`, for a shot of `time` (seconds since 1970) from the card named `card`. Throws when that
    /// name makes no folder's.
    public func path(for time: Double, card: String) throws -> String {
        let allowed = Self.day.merging(["card": .literal(card)]) { day, _ in day }
        return try parts.map {
            try RenameTemplate($0, allowed: allowed).name(for: URL(fileURLWithPath: "/-"), index: 0, count: 1, capture: nil, modified: time)
        }.joined(separator: "/")
    }
}

/// What an import copies, where to and under which names (#131), worked out before anything is written.
public struct ImportPlan: Sendable {
    /// What the import window shows.
    public struct Request: Equatable, Sendable {
        public var sources: [ImportSource]
        /// To, and later a second place for the same photos.
        public var destinations: [URL]
        public var folder: ImportFolder

        public init(sources: [ImportSource], destinations: [URL], folder: ImportFolder) {
            self.sources = sources
            self.destinations = destinations
            self.folder = folder
        }
    }

    /// A file to copy.
    public struct Item: Sendable {
        /// Which of the sources it comes from.
        public let source: Int
        public let file: ImageFile
        /// Its folder in each destination (`2026-12-26`; empty: the destination itself), and the name it gets there.
        public let folder: String
        public let name: String
        /// Which destinations lack it.
        public let needs: [Bool]
    }

    /// The disk of one or more destinations.
    public struct Space: Equatable, Sendable {
        public let volume: String
        /// What the import takes there, and what it can take.
        public let needed: Int64
        public let free: Int64
        public var isEnough: Bool { needed <= free }
    }

    public struct Count: Equatable, Sendable {
        public let files: Int
        public let bytes: Int64
        /// Neither there already nor on a source before it.
        public let new: Int
    }

    /// Two files whose content was compared: their paths and times.
    public struct Pair: Hashable, Sendable {
        let a: URL, aTime: Double, b: URL, bTime: Double
    }

    /// Why nothing can be imported as requested.
    public struct Refused: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    public let request: Request
    public let items: [Item]
    /// Where the first photo goes, inside To: `2026-12-26/IMG_0042.CR3`.
    public let example: String?
    /// By source.
    public let counts: [Count]
    public let spaces: [Space]

    /// Of all items.
    public let bytes: Int64

    /// The plan for `files`, what each source holds. A file is there already when its folder has one of its name (or
    /// `IMG_0042 2.CR3`), size and time; only when those cannot tell are the first and last 64 KB of both read, once for the
    /// life of `compared`. nil once `isStopped` says so. Throws `Refused` and `RenameTemplate.Invalid`. Reads the disks: never on the
    /// main thread.
    public static func make(_ request: Request, files: [[ImageFile]], compared: inout [Pair: Bool],
                            isStopped: () -> Bool = { false }) throws -> ImportPlan? {
        try ImportSource.withoutAccessTimes {
            try check(request)
            var planner = Planner(request: request, compared: compared)
            defer { compared = planner.compared }
            let named = files.map { $0.map(Named.init) }
            for list in named { planner.vague.formUnion(vagueSizes(list)) }
            for (n, list) in named.enumerated() {
                for shot in shots(list) {
                    if isStopped() { return nil }
                    try planner.add(shot, from: n)
                }
            }
            let items = planner.items, example = items.first.map { ($0.folder, $0.name) } ?? planner.first
            return ImportPlan(
                request: request, items: items, example: example.map { $0.0.isEmpty ? $0.1 : $0.0 + "/" + $0.1 },
                counts: files.enumerated().map { n, list in
                    Count(files: list.count, bytes: list.reduce(0) { $0 + $1.byteSize }, new: items.count { $0.source == n })
                },
                spaces: spaces(for: items, in: request.destinations), bytes: items.reduce(0) { $0 + $1.file.byteSize })
        }
    }

    // MARK: Where to

    /// Each destination is a folder that may be written into, outside the sources. One that is missing is never made: that could
    /// fill the wrong disk.
    private static func check(_ request: Request) throws {
        for to in request.destinations {
            let name = to.lastPathComponent
            var st = stat()
            guard stat(to.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
                throw Refused(description: "\(name) is not there. Its disk may not be connected.")
            }
            try checkIsOutside(to, request.sources)
            guard access(to.path, W_OK) == 0 else { throw Refused(description: "Peekaboo may not write into \(name).") }
        }
    }

    private static func checkIsOutside(_ folder: URL, _ sources: [ImportSource]) throws {
        guard !sources.contains(where: { $0.holds(folder) }) else {
            throw Refused(description: "Choose a folder outside the ones the photos come from.")
        }
    }

    /// The disks of `destinations`: what `items` take there, in whole blocks, and what is free.
    private static func spaces(for items: [Item], in destinations: [URL]) -> [Space] {
        var spaces: [(device: dev_t, space: Space)] = []
        for (d, to) in destinations.enumerated() {
            var st = stat(), volume = statfs()
            guard stat(to.path, &st) == 0, statfs(to.path, &volume) == 0 else { continue }
            let block = max(1, Int64(volume.f_bsize))
            let needed = items.reduce(Int64(0)) { $1.needs[d] ? $0 + ($1.file.byteSize + block - 1) / block * block : $0 }
            if let n = spaces.firstIndex(where: { $0.device == st.st_dev }) {
                let known = spaces[n].space
                spaces[n].space = Space(volume: known.volume, needed: known.needed + needed, free: known.free)
                continue
            }
            let values = try? to.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            var free = Int64(volume.f_bavail) * Int64(volume.f_bsize)
            // What macOS can make free (only the startup disk has a number here), less the room it needs itself.
            if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
                free = max(0, max(free, important) - 1_000_000_000)
            }
            spaces.append((st.st_dev, Space(volume: volumeName(of: to), needed: needed, free: free)))
        }
        return spaces.map(\.space)
    }

    /// The name of the disk that `folder` is on, as Finder shows it.
    static func volumeName(of folder: URL) -> String {
        (try? folder.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? folder.lastPathComponent
    }

    // MARK: Names

    /// A file and its name in two: a `.xmp` after a photo's extension belongs to it, `IMG_0042.CR3.xmp` is `IMG_0042` and
    /// `CR3.xmp`.
    struct Named {
        let file: ImageFile
        let stem: String
        let ext: String
        /// `stem` and `ext` as a disk that ignores letter case tells names apart.
        let stemKey: String
        let extKey: String

        init(_ file: ImageFile) {
            self.file = file
            var split = Self.split(file.name)
            if split.ext.lowercased() == "xmp", FolderScanner.isSupported(name: String(split.stem)) {
                split.stem = Self.split(split.stem).stem
                split.ext = file.name[split.stem.endIndex...].dropFirst()
            }
            stem = String(split.stem)
            ext = String(split.ext)
            stemKey = FileOperations.folded(stem)
            extKey = FileOperations.folded(ext)
        }

        private static func split<S: StringProtocol>(_ name: S) -> (stem: Substring, ext: Substring) where S.SubSequence == Substring {
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name[...], name[name.endIndex...]) }
            return (name[..<dot], name[name.index(after: dot)...])
        }

        var isSidecar: Bool { extKey == "xmp" || extKey.hasSuffix(".xmp") }
        func name(_ stem: String) -> String { ext.isEmpty ? stem : stem + "." + ext }
    }

    /// The shots of what a source holds: the files of one folder and one stem, in the order of their first ones. Two that differ
    /// only in letter case are two shots, as most disks have no room for both under one name.
    private static func shots(_ files: [Named]) -> [[Named]] {
        var shots: [[Named]] = [], byStem: [String: Int] = [:], folder = Substring()
        shots.reserveCapacity(files.count)
        for file in files {
            let here = file.file.url.path.dropLast(file.file.name.count)
            if here != folder {
                byStem.removeAll(keepingCapacity: true)
                folder = here
            }
            if let n = byStem[file.stemKey], !shots[n].contains(where: { $0.extKey == file.extKey }) {
                shots[n].append(file)
            } else {
                byStem[file.stemKey] = shots.count
                shots.append([file])
            }
        }
        return shots
    }

    /// The sizes that tell no copy from another photo: some cameras write every RAW in one size. So those that several of `files`
    /// have, and that of a file which is the only one of its kind, as nothing says what the others would have.
    private static func vagueSizes(_ files: [Named]) -> Set<Int64> {
        var seen: Set<Int64> = [], vague: Set<Int64> = [], single: [String: Int64?] = [:]
        seen.reserveCapacity(files.count)
        for file in files {
            let size = file.file.byteSize
            if !seen.insert(size).inserted { vague.insert(size) }
            single[file.extKey] = .some(single[file.extKey] == nil ? size : nil)
        }
        return vague.union(single.values.compactMap { $0 })
    }

    /// One destination folder: what is there, and what the plan adds.
    private struct Stems {
        /// By stem, then by extension.
        var files: [String: [String: ImageFile]] = [:]
        /// The numbers in use after a stem: 2 and 3 for `IMG_0042 2` and `IMG_0042 3`.
        var numbers: [String: Set<Int>] = [:]
        /// The names of what is no visible file there: folders, links, hidden files. No photo can have them either.
        var others: Set<String> = []

        /// Something has the name of `stemKey` and `extKey`.
        func isTaken(_ stemKey: String, _ extKey: String) -> Bool {
            files[stemKey]?[extKey] != nil || !others.isEmpty && others.contains(extKey.isEmpty ? stemKey : stemKey + "." + extKey)
        }

        mutating func add(_ file: ImageFile, _ stemKey: String, _ extKey: String) {
            files[stemKey, default: [:]][extKey] = file
            if let space = stemKey.lastIndex(of: " "), let n = Int(stemKey[stemKey.index(after: space)...]), n > 1 {
                numbers[String(stemKey[..<space]), default: []].insert(n)
            }
        }
    }

    private struct Planner {
        let request: Request
        var compared: [Pair: Bool]
        var vague: Set<Int64> = []
        var items: [Item] = []
        /// The folder and the name of the first file, new or not.
        var first: (String, String)?
        /// By folder inside a destination, one for each destination.
        private var there: [String: [Stems]] = [:]
        /// By source, the folder of a day.
        private var folders: [Int: [Int: String]] = [:]
        private let zone = TimeZone.current

        init(request: Request, compared: [Pair: Bool]) {
            self.request = request
            self.compared = compared
        }

        /// The folder of a shot of `source`: the day of its oldest file, so that a RAW and its JPEG do not part at midnight.
        private mutating func folder(for time: Double, from source: Int) throws -> String {
            let day = Int(((time + Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: time)))) / 86_400).rounded(.down))
            if let known = folders[source]?[day] { return known }
            let folder = try request.folder.path(for: time, card: request.sources[source].label)
            folders[source, default: [:]][day] = folder
            return folder
        }

        /// What the folder `folder` of each destination holds.
        private mutating func list(_ folder: String) throws -> [Stems] {
            try request.destinations.map { to in
                let url = folder.isEmpty ? to : to.appendingPathComponent(folder, isDirectory: true)
                var stems = Stems(), info = stat(), own = stat()
                // Nothing is ever written into a source, by whatever way To or a folder in it leads there.
                try ImportPlan.checkIsOutside(url, request.sources)
                if stat(url.path, &info) != 0 {
                    if errno == ENOENT { return stems }
                } else if stat(to.path, &own) == 0, info.st_dev != own.st_dev {
                    throw Refused(description: "\(url.lastPathComponent) is on another disk than \(to.lastPathComponent): choose it instead.")
                }
                var entries: FolderScanner.FolderEntries?
                let files: [ImageFile], names: [String]
                do {
                    files = try FolderScanner.listBulk(url, entries: &entries, links: false)
                        ?? FolderScanner.listWithFileManager(url, entries: &entries, links: false)
                    names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                } catch {
                    throw Refused(description: "Cannot look into \(url.lastPathComponent): \(FileOperations.reason(error))")
                }
                let named = files.map(Named.init)
                vague.formUnion(ImportPlan.vagueSizes(named))
                for file in named { stems.add(file.file, file.stemKey, file.extKey) }
                if names.count > files.count {
                    let visible = Set(files.map(\.name))
                    for name in names where !visible.contains(name) { stems.others.insert(FileOperations.folded(name)) }
                }
                return stems
            }
        }

        /// The two files, of one name, are the same: one on a card, the other in the folder or on another card.
        private mutating func isCopy(_ a: ImageFile, _ b: ImageFile) -> Bool {
            guard a.byteSize == b.byteSize else { return false }
            if a.modified == b.modified, !vague.contains(a.byteSize) { return true }
            let pair = Pair(a: a.url, aTime: a.modified, b: b.url, bTime: b.modified)
            if let known = compared[pair] { return known }
            let same = FileOperations.sameSamples(.init(a.url, name: a.name), .init(b.url, name: b.name), size: Int(a.byteSize))
            compared[pair] = same
            return same
        }

        /// Gives what the destinations lack of `shot` one stem, which nothing there has but its own files.
        mutating func add(_ shot: [Named], from source: Int) throws {
            guard let time = shot.map(\.file.modified).min() else { return }
            let folder = try folder(for: time, from: source), key = FileOperations.folded(folder)
            if first == nil { first = (folder, shot[0].file.name) }
            var there = try self.there[key] ?? list(folder)
            self.there[key] = nil  // so that `there` is changed in place
            defer { self.there[key] = there }
            let stemKey = shot[0].stemKey
            func keyed(_ n: Int) -> String { n == 1 ? stemKey : "\(stemKey) \(n)" }
            func holds(_ d: Int, _ n: Int) -> Bool {
                guard let others = there[d].files[keyed(n)] else { return false }
                return shot.contains { file in others[file.extKey].map { isCopy(file.file, $0) } ?? false }
            }
            let used = [1] + Set(there.flatMap { $0.numbers[stemKey] ?? [] }).sorted()
            let lacks = there.indices.map { d in
                shot.filter { file in
                    !used.contains { n in
                        guard let other = there[d].files[keyed(n)]?[file.extKey] else { return false }
                        return isCopy(file.file, other) || file.isSidecar && holds(d, n)  // the sidecar of a photo that is there stays
                    }
                }
            }
            guard lacks.contains(where: { !$0.isEmpty }) else { return }
            /// A number fits where nothing that is lacking finds its name taken, and what is there is this shot's, or its partner's
            /// from another card (the JPEG of its RAW).
            func fits(_ n: Int) -> Bool {
                there.indices.allSatisfy { d in
                    let key = keyed(n)
                    guard !lacks[d].contains(where: { there[d].isTaken(key, $0.extKey) }) else { return false }
                    guard !lacks[d].isEmpty, let others = there[d].files[key] else { return true }
                    return holds(d, n) || others.values.contains { abs($0.modified - time) <= 3 }
                }
            }
            let number = used.first { n in there.indices.contains { holds($0, n) } && fits(n) } ?? (1...).first(where: fits)!
            for file in shot {
                let needs = lacks.map { $0.contains { $0.extKey == file.extKey } }
                guard needs.contains(true) else { continue }
                items.append(Item(source: source, file: file.file, folder: folder,
                                  name: file.name(number == 1 ? file.stem : "\(file.stem) \(number)"), needs: needs))
                for d in needs.indices where needs[d] { there[d].add(file.file, keyed(number), file.extKey) }
            }
        }
    }
}
