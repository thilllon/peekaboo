import CoreGraphics

/// Finder's colour labels of a file, a bit per label number (1 gray, 2 green, 3 purple, 4 blue, 5 yellow, 6 red,
/// 7 orange): the colours of its tags and that of its label number (which is all a label set through
/// `NSURLLabelNumberKey` carries), read with its flags and rating (`FileOperations.marks(of:star:)`). A colour means
/// what the user makes it mean.
public struct ColorLabels: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The colour of Finder label number `number` (1–7); none for any other number.
    public init(number: Int) { self.init(rawValue: (1...7).contains(number) ? 1 << UInt8(number) : 0) }

    /// The colour `meta.label` names (`red` … `gray`); nil for any other name, `none` included.
    public init?(color: String) {
        guard let number = FileOperations.labelNumbers[color], number > 0 else { return nil }
        self.init(number: number)
    }

    /// The colours' names, in Finder's order (`Action.labels`: red, orange, yellow, green, blue, purple, gray).
    public var colors: [String] { Action.labels.filter { ColorLabels(color: $0).map(contains) ?? false } }

    /// The colours' label numbers, in the same order.
    public var numbers: [Int] { isEmpty ? [] : colors.compactMap { FileOperations.labelNumbers[$0] } }

    /// Each label with its colour as the system draws it on a dark ground, in Finder's order: the dots of the thumbnail grid
    /// and of a contact sheet.
    static let paint: [(label: ColorLabels, color: CGColor)] = [
        (6, 255, 66, 69), (7, 255, 146, 48), (5, 255, 214, 0), (2, 48, 209, 88), (4, 0, 145, 255), (3, 219, 52, 242),
        (1, 152, 152, 157),
    ].map { number, red, green, blue in
        (ColorLabels(number: number), CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1))
    }
}

/// What the browsing set is narrowed to (#98): an AND of optional criteria on what a photo's Finder tags say (its flag,
/// its rating, its colours), evaluated from the marks the viewer reads off the main thread once per listing and keeps
/// current (`PickSet`). No state is special: a colour is a plain colour, whatever the user makes it mean. The
/// picks-only view (`view.picks_only`) is the filter `.picks`.
public struct BrowseFilter: Hashable, Sendable {
    /// The flag a photo must have.
    public enum Flag: String, Hashable, Sendable, CaseIterable {
        case picks
        /// Neither Pick nor Reject.
        case unflagged
        case rejects
        /// Anything but Reject: the rejects are hidden.
        case noRejects = "no_rejects"
    }

    /// The rating a photo must have.
    public enum Rating: Hashable, Sendable {
        /// `stars` (1–5) or more.
        case atLeast(Int)
        case unrated
    }

    public var flag: Flag?
    public var rating: Rating?
    /// A photo with any of these colours matches; none: any colour, or none.
    public var labels: ColorLabels

    public init(flag: Flag? = nil, rating: Rating? = nil, labels: ColorLabels = []) {
        self.flag = flag
        self.rating = rating
        self.labels = labels
    }

    /// The filter of `criteria`, those of `view.filter` joined by commas (`rating:4, label:red`); nil for an unknown or
    /// an empty one (`picks,`: a script's variable had nothing in it), or when one turns another off (`picks,rejects`).
    public init?(criteria: String) {
        let parts = criteria.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var filter = BrowseFilter()
        for part in parts where !filter.includes(part) {
            guard let next = filter.toggling(part) else { return nil }
            filter = next
        }
        guard parts.allSatisfy(filter.includes) else { return nil }
        self = filter
    }

    /// The picks-only view.
    public static let picks = BrowseFilter(flag: .picks)

    /// No criterion: every photo.
    public var isEmpty: Bool { flag == nil && rating == nil && labels.isEmpty }

    /// A few comparisons: what a navigation pays for the photo it leaves.
    public func matches(_ marks: CullMarks) -> Bool {
        switch flag {
        case nil: break
        case .picks?: if !marks.pick { return false }
        case .unflagged?: if marks.pick || marks.reject { return false }
        case .rejects?: if !marks.reject { return false }
        case .noRejects?: if marks.reject { return false }
        }
        switch rating {
        case nil: break
        case .atLeast(let stars)?: if marks.stars < stars { return false }
        case .unrated?: if marks.stars != 0 { return false }
        }
        return labels.isEmpty || !labels.isDisjoint(with: marks.labels)
    }

    /// What the HUD and the toasts call it: `Picks`, `★3+`, `Yellow`, `Red or Yellow`, `Unflagged, ★3+, Yellow` (flag,
    /// rating, colours).
    public var name: String {
        var parts: [String] = []
        switch flag {
        case .picks?: parts.append("Picks")
        case .unflagged?: parts.append("Unflagged")
        case .rejects?: parts.append("Rejects")
        case .noRejects?: parts.append("Not rejected")
        case nil: break
        }
        switch rating {
        case .atLeast(let stars)?: parts.append("★\(stars)+")
        case .unrated?: parts.append("Unrated")
        case nil: break
        }
        if !labels.isEmpty { parts.append(labels.colors.map(\.capitalized).joined(separator: " or ")) }
        return parts.joined(separator: ", ")
    }

    /// `view.filter:same`: the photo's colours, else its flag (the picks, the rejects or the unflagged photos).
    public static func same(as marks: CullMarks) -> BrowseFilter {
        if !marks.labels.isEmpty { return BrowseFilter(labels: marks.labels) }
        return BrowseFilter(flag: marks.pick ? .picks : marks.reject ? .rejects : .unflagged)
    }

    /// The filter with one criterion turned on or off (`view.filter:<criterion>`, `Action.filters`; `picks` for
    /// `view.picks_only`): a flag or a rating replaces the one there is, or turns it off when it is the one there is; a
    /// colour joins the colours, or leaves them. nil for anything else (`same`, `none`).
    public func toggling(_ criterion: String) -> BrowseFilter? {
        var next = self
        if let flag = Flag(rawValue: criterion) {
            next.flag = self.flag == flag ? nil : flag
        } else if let rating = Self.rating(criterion) {
            next.rating = self.rating == rating ? nil : rating
        } else if criterion.hasPrefix("label:"), let color = ColorLabels(color: String(criterion.dropFirst(6))) {
            next.labels = labels.symmetricDifference(color)
        } else {
            return nil
        }
        return next
    }

    /// Whether `criterion` is on: the check marks of View › Filter.
    public func includes(_ criterion: String) -> Bool {
        if let flag = Flag(rawValue: criterion) { return self.flag == flag }
        if let rating = Self.rating(criterion) { return self.rating == rating }
        if criterion.hasPrefix("label:"), let color = ColorLabels(color: String(criterion.dropFirst(6))) {
            return labels.contains(color)
        }
        return false
    }

    /// `rating:1` … `rating:5`, `unrated`.
    private static func rating(_ criterion: String) -> Rating? {
        if criterion == "unrated" { return .unrated }
        guard criterion.hasPrefix("rating:"), let stars = Int(criterion.dropFirst(7)), (1...5).contains(stars) else {
            return nil
        }
        return .atLeast(stars)
    }
}
