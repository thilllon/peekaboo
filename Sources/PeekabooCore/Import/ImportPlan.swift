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
        /// To, and a second place for the same photos when there is to be one.
        public var destinations: [URL]
        public var folder: ImportFolder
        /// Import Anyway: the sources, by their place in `sources`, of which also those files come that To had before.
        public var anyway: Set<Int>

        public init(sources: [ImportSource], destinations: [URL], folder: ImportFolder, anyway: Set<Int> = []) {
            self.sources = sources
            self.destinations = destinations
            self.folder = folder
            self.anyway = anyway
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
        /// Which destinations are to get it.
        public let needs: [Bool]
        /// To had it before and lacks it now.
        let wasBefore: Bool
        /// To is not to get it again: only the second place is to have it.
        var isGone: Bool { wasBefore && !needs[0] }
        /// To gets it again.
        var isAgain: Bool { wasBefore && needs[0] }
    }

    /// A folder that photos are copied to.
    public struct Place: Equatable, Sendable {
        /// The folder's name. Where there are two, what tells them apart: the names of their disks, or, when one has both, the
        /// ends of their paths.
        public let name: String
        /// What its disk and its folder are called, each told apart from the other place's.
        public let disk: String
        public let folder: String
        /// How many files it is to get.
        public let needs: Int
        /// The folder itself: another one at its path, or none, means that its disk is gone or that somebody moved it.
        let device: dev_t
        let inode: ino_t
        /// What the record of imports knows it by, also under another name; nil: not at all.
        let id: UInt64?
    }

    /// The free space of one or more destinations.
    public struct Space: Equatable, Sendable {
        /// Its volumes.
        public let volume: String
        /// What the import takes there, and what it can take.
        public let needed: Int64
        public let free: Int64
        public var isEnough: Bool { needed <= free }
    }

    public struct Count: Equatable, Sendable {
        public let files: Int
        public let bytes: Int64
        /// Neither there already nor on a source before it, nor in To before.
        public let new: Int
        /// Not there either, but on a source before it, which they are copied from: none of them is anywhere until that is done.
        public var shared = 0
        /// Those sources, by their place in the request.
        public var others: [Int] = []
        /// To had them before and lacks them now, whether they are left out or not.
        public var before = 0
    }

    /// Two files whose content was compared: their paths and times.
    public struct Pair: Hashable, Sendable {
        public let a: URL
        let aTime: Double
        public let b: URL
        let bTime: Double
    }

    /// Why nothing can be imported as requested.
    public struct Refused: Error, Equatable, CustomStringConvertible {
        public let description: String
        public init(description: String) { self.description = description }
    }

    public let request: Request
    public let items: [Item]
    /// Where the first photo goes, inside To: `2026-12-26/IMG_0042.CR3`.
    public let example: String?
    /// By source.
    public let counts: [Count]
    /// By source: the items of other sources that files of its own are copies of. Those files are there once these items are.
    let relies: [Set<Int>]
    /// By destination.
    public let places: [Place]
    /// By disk: destinations that share their space are one.
    public let spaces: [Space]
    /// Whether two destinations lie on one drive, also as two volumes of it; nil when nothing tells, and for one.
    public let isOneDisk: Bool?
    /// What To had before (`ImportRecord`), lacks now and does not get again: it was trashed, moved, renamed or edited there since, or
    /// `folder` was another one. Nothing says whether it is anywhere else. A file on two cards is one for each folder it would go to.
    public let before: Int
    /// The only folder where those were looked for, the one they would go to: `Pictures/2026-12-26`; nil: there are several.
    public let beforeFolder: String?
    /// How many files a destination lacks or To had before, each once.
    public let lacking: Int
    /// How many of the items To had before and gets again (Import Anyway).
    let again: Int
    /// The disks have room for these too, as Import Anyway copies them.
    public let hasSpaceForBefore: Bool
    /// The record knows some of these by name, size and time only, as the card was not read (`make` without `reads`): one may be new.
    public let isUnread: Bool

    /// Of all items.
    public let bytes: Int64

    /// The plan for `files`, what each source holds. A file is there already when its folder has one of its name (or
    /// `IMG_0042 2.CR3`), size and time; only when those cannot tell are the first and last 64 KB of both read, once for the
    /// life of `compared`. What the `record` knows of To is left out, by its name, size and time and by what the card then gives of it;
    /// without `reads` such a file counts as known until it is read. nil once `isStopped` says so. Throws `Refused` and
    /// `RenameTemplate.Invalid`. Reads the disks: never on the main thread. `disk` tells of the disks of the destinations, and `mounts`
    /// is where those that come and go are mounted.
    public static func make(_ request: Request, files: [[ImageFile]], compared: inout [Pair: Bool], record: ImportRecord? = nil,
                            reads: Bool = true, mounts: String = "/Volumes/",
                            disk: (URL) -> ImportDisk? = { ImportDisk(folder: $0) }, isStopped: () -> Bool = { false }) throws -> ImportPlan? {
        try ImportSource.withoutAccessTimes {
            let found = try check(request, mounts, disk), folders = ImportSource.ends(of: request.destinations.map(\.path))
            var disks = found.map(\.disk)
            for (d, name) in names(of: disks, folders).enumerated() { disks[d].name = name }
            // (One disk has both: the folders tell them apart.)
            let names = disks.count > 1 && disks[0].name != disks[1].name ? disks.map(\.name) : folders
            var planner = Planner(request: request, places: names, ids: found.map(\.id), compared: compared, record: record, reads: reads)
            defer { compared = planner.compared }
            let named = files.map { $0.map(Named.init) }
            for list in named { planner.vague.formUnion(vagueSizes(list)) }
            // (Those of Import Anyway first: what they bring is there for the others, which would leave it out.)
            for n in named.indices.filter(request.anyway.contains) + named.indices.filter({ !request.anyway.contains($0) }) {
                for shot in shots(named[n]) {
                    if isStopped() { return nil }
                    try planner.add(shot, from: n)
                }
            }
            let items = planner.items, example = items.first.map { ($0.folder, $0.name) } ?? planner.first
            return ImportPlan(
                request: request, items: items, example: example.map { $0.0.isEmpty ? $0.1 : $0.0 + "/" + $0.1 },
                counts: files.enumerated().map { n, list in
                    Count(files: list.count, bytes: list.reduce(0) { $0 + $1.byteSize }, new: items.count { $0.source == n && !$0.wasBefore },
                          shared: planner.shared[n]?.files ?? 0, others: planner.shared[n]?.others.sorted() ?? [],
                          before: planner.before[n] ?? 0)
                },
                relies: files.indices.map { planner.relies[$0] ?? [] },
                places: found.enumerated().map { d, found in
                    Place(name: names[d], disk: disks[d].name, folder: folders[d], needs: items.count { $0.needs[d] },
                          device: found.device, inode: found.inode, id: found.id)
                },
                spaces: spaces(for: items, on: disks), isOneDisk: disks.count == 2 ? areOne(disks[0], disks[1]) : nil,
                before: planner.gone.count,
                beforeFolder: planner.goneFolders.count == 1 ? planner.goneFolders.first.map { folders[0] + ($0.isEmpty ? "" : "/" + $0) } : nil,
                lacking: items.count { !$0.isGone } + planner.gone.count, again: items.count(where: \.isAgain),
                hasSpaceForBefore: spaces(for: items + planner.left, on: disks).allSatisfy(\.isEnough), isUnread: planner.isUnread,
                bytes: items.reduce(0) { $0 + $1.file.byteSize })
        }
    }

    // MARK: Where to

    /// Each destination is a folder that may be written into, outside the sources, and two lie outside each other. One that is
    /// missing is never made: that could fill the wrong disk. What is wrong with the second place is said with what to do, as the
    /// first one is still there.
    private static func check(_ request: Request, _ mounts: String,
                              _ disk: (URL) -> ImportDisk?) throws -> [(disk: ImportDisk, device: dev_t, inode: ino_t, id: UInt64?)] {
        var first: ImportDisk?
        return try request.destinations.enumerated().map { d, to in
            let name = to.lastPathComponent
            // (Before the disk: so this is the folder on that disk, or none that is there later.)
            var own = stat(), link = stat()
            let isThere = stat(to.path, &own) == 0
            if isThere, own.st_mode & S_IFMT != S_IFDIR {
                throw d > 0 ? second("\(name) is no folder") : Refused(description: "\(name) is no folder.")
            }
            guard isThere, let found = disk(to) else {
                let away = "\(name) is not there. Its disk may not be connected"
                guard d > 0 else { throw Refused(description: away + ".") }
                guard let start = to.path.range(of: mounts, options: [.anchored, .caseInsensitive]) else {
                    // (Something is there: a link that leads to a disk.)
                    throw second(lstat(to.path, &link) == 0 ? away : "\(name) is not there")
                }
                let volume = String(to.path[start.upperBound...].prefix { $0 != "/" })
                if disk(URL(fileURLWithPath: mounts + volume, isDirectory: true)) != nil { throw second("\(name) is not there") }
                throw Refused(description: "\(volume) is not connected. Connect it, choose another folder, or untick it.")
            }
            if d > 0 {
                let first = request.destinations[0]
                switch (ImportSource.isFolder(to, in: first), ImportSource.isFolder(first, in: to)) {
                case (true, true): throw second("The second place is the same folder as To")
                case (true, false): throw second("The second place is inside To")
                case (false, true): throw second("To is inside the second place")
                case (false, false): break
                }
            }
            try checkIsOutside(to, d, request.sources)
            if let first, found.isReadOnly {
                throw second("\(names(of: [first, found], ImportSource.ends(of: request.destinations.map(\.path)))[1]) can only be read")
            }
            guard access(to.path, W_OK) == 0 else {
                throw d > 0 ? second("Peekaboo may not write into \(name)") : Refused(description: "Peekaboo may not write into \(name).")
            }
            first = first ?? found
            return (found, own.st_dev, own.st_ino, ImportRecord.place(volume: found.volume, own))
        }
    }

    private static func second(_ problem: String) -> Refused {
        Refused(description: problem + ". Choose another folder, or untick it.")
    }

    private static func checkIsOutside(_ folder: URL, _ d: Int, _ sources: [ImportSource]) throws {
        guard !sources.contains(where: { $0.holds(folder) }) else {
            throw d > 0 ? second("The second place is inside a folder the photos come from")
                : Refused(description: "Choose a folder outside the ones the photos come from.")
        }
    }

    /// What the disks of two destinations are called: their names, or of two disks of one name (a pair of one model) the folders,
    /// as the names say of neither which one is full.
    private static func names(of disks: [ImportDisk], _ folders: [String]) -> [String] {
        disks.count > 1 && disks[0].name == disks[1].name && disks[0].pool != disks[1].pool ? folders : disks.map(\.name)
    }

    private static func areOne(_ a: ImportDisk, _ b: ImportDisk) -> Bool? {
        if a.pool == b.pool { return true }
        return a.drives.isEmpty || b.drives.isEmpty ? nil : !a.drives.isDisjoint(with: b.drives)
    }

    /// What `items` take on the disks of the destinations, in whole blocks, and what is free there.
    private static func spaces(for items: [Item], on disks: [ImportDisk]) -> [Space] {
        var spaces: [(pool: String, space: Space)] = []
        for (d, disk) in disks.enumerated() {
            let needed = items.reduce(Int64(0)) { $1.needs[d] ? $0 + ($1.file.byteSize + disk.block - 1) / disk.block * disk.block : $0 }
            if let n = spaces.firstIndex(where: { $0.pool == disk.pool }) {
                let known = spaces[n].space
                spaces[n].space = Space(volume: known.volume == disk.name ? disk.name : "\(known.volume) and \(disk.name)",
                                        needed: known.needed + needed, free: min(known.free, disk.free))
            } else {
                spaces.append((disk.pool, Space(volume: disk.name, needed: needed, free: disk.free)))
            }
        }
        return spaces.map(\.space)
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
        /// By stem, then by extension; `item`: it is not there yet, but one of the plan's.
        var files: [String: [String: (file: ImageFile, item: Int?)]] = [:]
        /// The numbers in use after a stem: 2 and 3 for `IMG_0042 2` and `IMG_0042 3`.
        var numbers: [String: Set<Int>] = [:]
        /// The names of what is no visible file there: folders, links, hidden files. No photo can have them either.
        var others: Set<String> = []

        /// Something has the name of `stemKey` and `extKey`.
        func isTaken(_ stemKey: String, _ extKey: String) -> Bool {
            files[stemKey]?[extKey] != nil || !others.isEmpty && others.contains(extKey.isEmpty ? stemKey : stemKey + "." + extKey)
        }

        mutating func add(_ file: ImageFile, _ stemKey: String, _ extKey: String, item: Int? = nil) {
            files[stemKey, default: [:]][extKey] = (file, item)
            if let space = stemKey.lastIndex(of: " "), let n = Int(stemKey[stemKey.index(after: space)...]), n > 1 {
                numbers[String(stemKey[..<space]), default: []].insert(n)
            }
        }
    }

    private struct Planner {
        let request: Request
        /// What each destination is called, and what the record knows it by.
        private let places: [String], ids: [UInt64?]
        var compared: [Pair: Bool]
        private let record: ImportRecord?, reads: Bool
        /// What the record says; read once a file is lacking.
        private var known: ImportRecord.Known?
        /// A file for a folder: the photo of two cards goes to two when `folder` has the card's name in it.
        struct Gone: Hashable { let file: ImportRecord.Entry, folder: String }
        /// What To had before and lacks now, by source. What of it does not come again: each file once for a folder, those folders, and
        /// the files with the destinations that they are kept from.
        private(set) var before: [Int: Int] = [:], gone: Set<Gone> = [], goneFolders: Set<String> = [], left: [Item] = []
        private(set) var isUnread = false
        /// By source: the items of others that its files are copies of, and how many files come only so, from which sources.
        private(set) var relies: [Int: Set<Int>] = [:], shared: [Int: (files: Int, others: Set<Int>)] = [:]
        var vague: Set<Int64> = []
        var items: [Item] = []
        /// The folder and the name of the first file, new or not.
        var first: (String, String)?
        /// By folder inside a destination, one for each destination.
        private var there: [String: [Stems]] = [:]
        /// By source, the folder of a day.
        private var folders: [Int: [Int: String]] = [:]
        private let zone = TimeZone.current

        init(request: Request, places: [String], ids: [UInt64?], compared: [Pair: Bool], record: ImportRecord?, reads: Bool) {
            self.request = request
            self.places = places
            self.ids = ids
            self.compared = compared
            self.record = record
            self.reads = reads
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
            var before: stat?
            return try request.destinations.enumerated().map { d, to in
                let url = folder.isEmpty ? to : to.appendingPathComponent(folder, isDirectory: true)
                var stems = Stems(), info = stat(), own = stat()
                // Nothing is ever written into a source, by whatever way To or a folder in it leads there.
                try ImportPlan.checkIsOutside(url, d, request.sources)
                if stat(url.path, &info) != 0 {
                    if errno == ENOENT { return stems }
                } else if stat(to.path, &own) == 0, info.st_dev != own.st_dev {
                    throw Refused(description: "\(url.lastPathComponent) is on another disk than \(to.lastPathComponent): choose it instead.")
                }
                // A link in one place leads into the other: a photo there would count as two copies.
                if let before, before.st_dev == info.st_dev, before.st_ino == info.st_ino {
                    throw ImportPlan.second("\(url.lastPathComponent) is one folder in both places")
                }
                before = info
                var entries: FolderScanner.FolderEntries?
                let files: [ImageFile], names: [String]
                do {
                    files = try FolderScanner.listBulk(url, entries: &entries, links: false)
                        ?? FolderScanner.listWithFileManager(url, entries: &entries, links: false)
                    names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                } catch {
                    let place = places.count > 1 ? " on \(places[d])" : ""
                    throw Refused(description: "Cannot look into \(url.lastPathComponent)\(place): \(FileOperations.reason(error))")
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

        /// The destination `d` lacks `file`, but had it before: what the record knows of that, else nil. A file that comes all the same
        /// (`isAnyway`) is not read for it: if it was not yet, its name, size and time say so.
        private mutating func hadBefore(_ file: ImageFile, _ d: Int, isAnyway: Bool = false) -> ImportRecord.Entry? {
            guard let record, let id = ids[d] else { return nil }
            let known = known ?? record.read(), key = ImportRecord.key(file, in: id)
            self.known = known
            guard let entry = known.entry(key) else { return nil }
            switch record.content(of: file, reads: reads && !isAnyway) {
            case .content(let content): return known.entry(key, content)
            case .cannotBeRead: return nil  // it is copied, or named by the copier
            case .notYet:
                if !isAnyway { isUnread = true }
                return entry  // that of the same photo on another card, which may be read
            }
        }

        /// Gives what the destinations lack of `shot` a stem that nothing there has but its own files.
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
                return shot.contains { file in others[file.extKey].map { isCopy(file.file, $0.file) } ?? false }
            }
            let used = [1] + Set(there.flatMap { $0.numbers[stemKey] ?? [] }).sorted()
            /// What the place `d` has of the photo `file` under the number `n`; the sidecar of a photo that is there stays as it is.
            func has(_ d: Int, _ n: Int, _ file: Named) -> Bool {
                guard let other = there[d].files[keyed(n)]?[file.extKey] else { return false }
                return isCopy(file.file, other.file) || file.isSidecar && holds(d, n)
            }
            /// What of the shot is only there once another source's item is.
            var copies: [(extKey: String, item: Int)] = []
            var lacks = there.indices.map { d in
                shot.filter { file in
                    guard let n = used.first(where: { has(d, $0, file) }) else { return true }
                    if let item = there[d].files[keyed(n)]?[file.extKey]?.item, items[item].source != source { copies.append((file.extKey, item)) }
                    return false
                }
            }
            // What To had before does not come back to it by itself. The second place gets it all the same, as if it had been there from the
            // start, unless it had it before as well.
            func isLacking(_ file: Named, _ d: Int) -> Bool { lacks[d].contains { $0.extKey == file.extKey } }
            var wereBefore: Set<String> = []
            let isAnyway = request.anyway.contains(source)
            for file in lacks[0] {
                guard let entry = hadBefore(file.file, 0, isAnyway: isAnyway) else { continue }
                wereBefore.insert(file.extKey)
                before[source, default: 0] += 1
                guard !isAnyway else { continue }
                let isLeft = lacks.indices.map { d in d == 0 || isLacking(file, d) && hadBefore(file.file, d) != nil }
                for d in lacks.indices where isLeft[d] { lacks[d].removeAll { $0.extKey == file.extKey } }
                if gone.insert(Gone(file: entry, folder: key)).inserted {
                    if left.last?.folder != folder { goneFolders.insert(folder) }
                    left.append(Item(source: source, file: file.file, folder: folder, name: file.file.name, needs: isLeft, wasBefore: true))
                }
            }
            let new = shot.filter { file in there.indices.contains { isLacking(file, $0) } }
            if !copies.isEmpty {
                relies[source, default: []].formUnion(copies.map(\.item))
                let own = Set(new.map(\.extKey)).union(wereBefore), only = copies.filter { !own.contains($0.extKey) }
                shared[source, default: (0, [])].files += Set(only.map(\.extKey)).count
                shared[source]!.others.formUnion(only.map { items[$0.item].source })
            }
            guard !new.isEmpty else { return }
            /// The number `n` fits `files` where nothing that is lacking finds its name taken, and what is there is this shot's, or its
            /// partner's from another card (the JPEG of its RAW). Also in a place that lacks less, so that a name is one photo's in both.
            func fits(_ n: Int, _ files: [Named]) -> Bool {
                let key = keyed(n)
                return there.indices.allSatisfy { d in
                    let others = there[d].files[key]
                    func isAnothers(_ file: Named) -> Bool { others?[file.extKey].map { !file.isSidecar && !isCopy(file.file, $0.file) } ?? false }
                    guard files.allSatisfy({ isLacking($0, d) ? !there[d].isTaken(key, $0.extKey) : !isAnothers($0) }) else { return false }
                    guard let others, !holds(d, n) else { return true }
                    return !lacks[d].isEmpty && others.values.contains { abs($0.file.modified - time) <= 3 } && !shot.contains(where: isAnothers)
                }
            }
            // What one place has keeps that name in the other, where it fits: so does a RAW whose JPEG was edited there since, and comes
            // from the card again with a number. The others share one. (Most shots are new everywhere.)
            var own: [Int?] = [], rest = new
            if lacks.contains(where: { $0.count < shot.count }) {
                own = new.map { file in
                    there.indices.allSatisfy { isLacking(file, $0) } ? nil
                        : used.first { n in there.indices.contains { has($0, n, file) } && fits(n, [file]) }
                }
                rest = zip(new, own).filter { $1 == nil }.map(\.0)
            }
            let shared = rest.isEmpty ? 1 : used.first { n in there.indices.contains { holds($0, n) } && fits(n, rest) }
                ?? (1...).first { fits($0, rest) }!
            for (index, file) in new.enumerated() {
                let number = own.isEmpty ? shared : own[index] ?? shared
                let needs = there.indices.map { isLacking(file, $0) }
                items.append(Item(source: source, file: file.file, folder: folder,
                                  name: file.name(number == 1 ? file.stem : "\(file.stem) \(number)"), needs: needs,
                                  wasBefore: wereBefore.contains(file.extKey)))
                for d in needs.indices where needs[d] { there[d].add(file.file, keyed(number), file.extKey, item: items.count - 1) }
            }
        }
    }
}
