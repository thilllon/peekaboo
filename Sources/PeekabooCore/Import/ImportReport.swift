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
    public internal(set) var seconds = 0.0
    /// The files that were not copied, each with the reason: `EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3: Input/output error`.
    public internal(set) var failures: [String] = []
    /// What else is to be known, a sentence each: photos without their Finder tags, a folder of a card that could not be listed.
    public var notes: [String] = []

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

    public var isAllWell: Bool { missing == 0 && notes.isEmpty && !isStopped && refused == nil }

    /// What the import window says at the end: what was copied, then disks, cards and files.
    public var text: String {
        if let refused { return refused }
        var lines: [String] = []
        if isStopped {
            lines.append("Stopped: \(copied.formatted()) of \(Self.files(total)) copied and checked. Import goes on where it stopped.")
        } else {
            lines.append("\(Self.files(copied)) copied and checked in \(Self.duration(seconds)).")
        }
        for end in ended { lines.append("\(end.name) \(end.reason): \(Self.files(end.files)) \(end.files == 1 ? "is" : "are") not on it.") }
        for card in gone {
            lines.append("\(card.source) was taken out: \(Self.files(card.files)) not copied. Put it back and press Import: what is there "
                + "already is skipped.")
        }
        if !failures.isEmpty {
            lines.append("\(Self.files(failures.count)) \(failures.count == 1 ? "was" : "were") not copied:")
            lines += failures
        }
        return (lines + notes).joined(separator: "\n")
    }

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
