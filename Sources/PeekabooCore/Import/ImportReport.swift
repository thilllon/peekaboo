import Foundation

/// What an import did (#131). Everything that went wrong is in it by name.
public struct ImportReport: Sendable {
    /// Files that got their names, checked, and their bytes: on every destination, but for one that is in `ended`.
    public internal(set) var copied = 0
    public internal(set) var bytes: Int64 = 0
    /// How many there were to copy.
    public internal(set) var total = 0
    /// How many of them a destination still lacks, each counted once whatever the reasons; without those that Stop left.
    public internal(set) var missing = 0
    /// The same with those that Stop left, but without those of `before`, which only the second place was to get.
    public internal(set) var left = 0
    public internal(set) var seconds = 0.0
    /// How many files To had before and lacks now, which it did not get again, where they were looked for (`ImportPlan`), and what To is
    /// called.
    public internal(set) var before = 0
    public internal(set) var beforeFolder: String?
    public internal(set) var to = ""
    /// Import Anyway left some of the files that To had before: Import would not go on with those.
    var needsAnyway = false
    /// The files that were not copied, each with the reason: `EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3: Input/output error`. Those
    /// that one of two places alone did not get are in `places`.
    public internal(set) var failures: [String] = []
    /// What of the cards and folders could not even be listed, with the reason.
    public var unread: [String] = []
    /// What else is to be known, a sentence each: photos without their Finder tags, a disk that may not have kept everything.
    public var notes: [String] = []

    /// One of two places.
    public struct Place: Equatable, Sendable {
        public let name: String
        /// The files it lacked, and how many of them it got.
        public let needed: Int
        public let got: Int
        /// Those it did not get though the card gave them, each with the reason; without the ones that the end of its disk left.
        public let failures: [String]
        /// Its disk did not fail to keep what it got.
        public let isKept: Bool
        /// It has every file.
        public var isWhole: Bool { got == needed && isKept }
    }
    /// Where the files went, when there are two places.
    public internal(set) var places: [Place] = []
    /// The two are known to be on two drives.
    public internal(set) var areTwoDisks = false

    /// Cards that were taken out, with the files that were not copied from them.
    public struct Gone: Equatable, Sendable {
        public let source: String
        public var files: Int
    }
    public internal(set) var gone: [Gone] = []

    /// Destinations that stopped taking files, with all those that are not on them, for whatever reason: `Macintosh HD` `is full`.
    public struct Ended: Equatable, Sendable {
        public let name: String
        public let reason: String
        public var files: Int
        /// The folder that lacks them: that place, when the disk has both, or `it`, when the folder itself ended.
        public var folder: String?
    }
    public internal(set) var ended: [Ended] = []

    /// Somebody stopped it before its end.
    public internal(set) var isStopped = false
    /// Why nothing was begun.
    public internal(set) var refused: String?

    /// Where the time went, in seconds, summed over the cards: waiting for what they give, and the work on it.
    public struct Timing: Equatable, Sendable {
        public internal(set) var waiting = 0.0, hashing = 0.0, writing = 0.0, flushing = 0.0, checking = 0.0

        mutating func add(_ other: Timing) {
            waiting += other.waiting
            hashing += other.hashing
            writing += other.writing
            flushing += other.flushing
            checking += other.checking
        }
    }
    public internal(set) var timing = Timing()

    public var isAllWell: Bool { missing == 0 && unread.isEmpty && notes.isEmpty && !isStopped && refused == nil }

    /// Places that lacked files and have all of them now.
    private var whole: [Place] { places.filter { $0.isWhole && $0.got > 0 } }

    /// Which of two places have everything that was copied: ` to 2 disks` (` to 2 places` when nothing says that they are on two
    /// drives), or ` to Backup`, the only one that lacked files or that got them all; else empty. Both are never named when one
    /// lacks a file or may not have kept it, nor when a part of a card could not be read: somebody may format the cards because
    /// of it.
    public var destination: String {
        let whole = whole
        if whole.count == 1, whole[0].got >= copied { return " to \(whole[0].name)" }
        guard whole.count == 2, unread.isEmpty, whole.allSatisfy({ $0.got == copied }) else { return "" }
        return " to 2 \(areTwoDisks ? "disks" : "places")"
    }

    /// What the import window says at the end: what was copied, then disks, cards and files.
    public var text: String {
        if let refused { return refused }
        var lines: [String] = []
        let button = needsAnyway ? Self.anyway : "Import"
        if isStopped {
            lines.append("Stopped: \(copied.formatted()) of \(Self.files(total)) copied and checked. \(button) goes on where it stopped.")
        } else {
            let whole = whole, destination = destination
            // (A file that one place alone did not get does not count as copied.)
            let count = whole.count == 1 && !destination.isEmpty ? whole[0].got : copied
            let each = whole.count == 2 && unread.isEmpty && destination.isEmpty
                ? ": " + whole.map { "\($0.got.formatted()) to \($0.name)" }.joined(separator: ", ") : ""
            lines.append("\(Self.files(count)) copied\(destination) and checked in \(Self.duration(seconds))\(each).")
        }
        // (In the first line, which is what stays of an import when the window shows the next card.)
        if before > 0 {
            lines[0] += " \(Self.before(before, to, beforeFolder, isPast: true)), and \(before == 1 ? "was" : "were") not copied again."
        }
        for end in ended {
            lines.append("\(end.name) \(end.reason): \(Self.files(end.files)) \(end.files == 1 ? "is" : "are") not "
                + (end.folder.map { "in \($0)." } ?? "on it."))
        }
        for card in gone {
            lines.append("\(card.source) was taken out: \(Self.files(card.files)) not copied. Put it back and press \(button): what is there "
                + "already is skipped.")
        }
        for (failures, place) in [(failures, "")] + places.map({ ($0.failures, " to \($0.name)") }) where !failures.isEmpty {
            lines.append("\(Self.files(failures.count)) \(failures.count == 1 ? "was" : "were") not copied\(place):")
            lines += failures
        }
        lines += notes
        if !unread.isEmpty {
            lines.append(unread.count == 1 ? "This could not be read, and nothing of it was copied:"
                : "These could not be read, and nothing of them was copied:")
            lines += unread
        }
        return lines.joined(separator: "\n")
    }

    /// The button that copies also what To had before.
    public static let anyway = "Import Anyway"

    /// `84 files were imported into Pictures before, but are not found in Pictures/2026-12-26, the only folder looked into`. That is all
    /// that is known: nobody may take them for being there or anywhere, nor for being gone, as another folder of To may have them.
    /// `folder` nil: there are several; `isPast`: when an import began.
    public static func before(_ count: Int, _ to: String, _ folder: String?, isPast: Bool = false) -> String {
        let were = count == 1 ? "was" : "were", are = isPast ? were : count == 1 ? "is" : "are"
        return "\(files(count)) \(were) imported into \(to) before, but \(are) not found in \(folder ?? anyFolder), the only "
            + (folder == nil ? "ones looked into" : "folder looked into")
    }

    /// Where files of before were looked for, when that is no single folder.
    public static let anyFolder = "the folders they would go to"

    /// `1 file`, `2,226 files`.
    public static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }

    /// `42 s`, `11 min`, `1 h 5 min`.
    public static func duration(_ seconds: Double) -> String {
        if seconds < 59.5 { return "\(max(1, Int(seconds.rounded()))) s" }
        let minutes = Int((seconds / 60).rounded())
        guard minutes >= 60 else { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}
