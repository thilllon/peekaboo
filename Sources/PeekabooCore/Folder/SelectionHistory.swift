import Foundation

/// Photos that were selected in the thumbnail grid (#115), to find them again whatever has become of the set since. Nothing is
/// copied to remember 100,000 of them, and nothing looked up before they are wanted (`find`).
struct EarlierSelection {
    /// Their places in `former`, or, while that is nil, in the pipeline's own, along with which they move.
    private(set) var places: PhotoSelection
    /// The set they were selected in, once the pipeline has another one. Never the one it has: with a second reference to that,
    /// each change of it in place, as the step off a photo that a filter no longer keeps, would copy it all.
    private(set) var former: [ImageFile]?
    /// Those that left the pipeline's set one by one, or that were not found in it.
    private(set) var away: [ImageFile] = []
    /// The names the app gave files since they had those in `former` and `away`, one renaming after the other.
    private var renames: [[URL: URL]] = []
    /// How many were selected.
    let count: Int
    /// How many are other versions of their files by now.
    private(set) var changed = 0
    /// A copy of it is the same selection.
    let serial: Int
    /// The set has none of `away`.
    private var isFound = true

    init(_ selection: PhotoSelection, serial: Int) {
        places = selection.bare
        count = selection.count
        self.serial = serial
    }

    /// Every photo of it is in the pipeline's set, at `places`.
    var isWhole: Bool { former == nil && away.isEmpty }

    // MARK: The set changed

    /// The set `old` was replaced, by one with the files `renamed` since.
    mutating func detach(_ old: [ImageFile], renamed: [URL: URL], changed: Int = 0) {
        if former == nil, count > 0 { former = old }  // of nothing there is nothing to find
        if !renamed.isEmpty { renames.append(renamed) }
        self.changed += changed
        isFound = false
    }

    mutating func removed(_ file: ImageFile, at i: Int) {
        guard former == nil else { return }
        if places.contains(i) { away.append(file) }
        places.removed(at: i)
    }

    mutating func appended(_ count: Int) {
        guard former == nil else { return }
        places.appended(count)
        isFound = away.isEmpty
    }

    /// Another version than `file` is at `i` now.
    mutating func replaced(_ file: ImageFile, at i: Int) {
        guard former == nil, places.contains(i) else { return }
        away.append(file)
        changed += 1
        places.replaced(at: i)
    }

    /// Look for them in the pipeline's set of `size` photos. `place`: where one is, listed as it was, and whether that is the same
    /// version of it; nil: nowhere.
    mutating func find(among size: Int, _ place: (ImageFile) -> (place: Int, isSame: Bool)?) {
        guard !isFound else { return }
        isFound = true
        var photos = away
        if let former {
            photos.reserveCapacity(photos.count + places.count)
            places.forEach { photos.append(former[$0]) }
            places = PhotoSelection(size: size)
        }
        for names in renames { photos = photos.map { $0.following(names) } }
        (former, away, renames, changed) = (nil, [], [], 0)
        var found: [Int] = []
        found.reserveCapacity(photos.count)
        for photo in photos {
            let there = place(photo)
            if let there, there.isSame {
                found.append(there.place)
            } else {
                if there != nil { changed += 1 }
                away.append(photo)
            }
        }
        places.insert(found)
    }
}

/// The way back to photos selected before (#115): what a click, a key or a set that changed took out of the selection.
///
/// It keeps the last few selections that took some work (`many` photos). `select.again` goes from the newest to the oldest, one
/// a press, and round again; what is selected as the first press comes is one of them from then on.
struct SelectionHistory {
    /// So many photos are worth a way back that a toast tells of. Fewer are clicked again as fast as it is read: they are kept
    /// only while there is nothing else, and never take the place of so many.
    static let many = 10
    /// Selections kept.
    static let most = 8

    /// Oldest first.
    private(set) var entries: [EarlierSelection] = []
    /// `again` selected this one (`serial`), and nobody has selected or let go anything since.
    private var walk: Int?
    /// Photos selected left the set, or are other versions now, and nobody has selected anything since: all that were before the
    /// first one went.
    private(set) var left: EarlierSelection?
    /// Those selected as the mouse was pressed.
    private var pressed: EarlierSelection?
    /// Extensions one after another, on top of `start`. `widest`: the last selection of theirs that did not only take photos back;
    /// whether each is among `entries`.
    private var extending: (start: EarlierSelection, keepsStart: Bool, widest: EarlierSelection, keepsWidest: Bool)?
    private var serial = 0
    /// Entries let go: large arrays, perhaps, to be freed off the main thread.
    private(set) var dropped: [EarlierSelection] = []

    typealias Finder = (ImageFile) -> (place: Int, isSame: Bool)?

    /// A change of the set has nothing to move.
    var isIdle: Bool { entries.isEmpty && left == nil && pressed == nil && extending == nil }

    private mutating func make(_ selection: PhotoSelection) -> EarlierSelection {
        serial += 1
        return EarlierSelection(selection, serial: serial)
    }

    /// What is selected now, with those that left since.
    private mutating func now(_ selection: PhotoSelection) -> EarlierSelection {
        if let walk, let entry = entries.first(where: { $0.serial == walk }) { return entry }
        return left ?? make(selection)
    }

    private mutating func drop(_ entry: EarlierSelection?) {
        if let entry, !entry.isWhole { dropped.append(entry) }
    }

    mutating func takeDropped() -> [EarlierSelection] {
        defer { dropped = [] }
        return dropped
    }

    private mutating func push(_ entry: EarlierSelection) {
        guard entry.count > 0 else { return }
        let isMany = entry.count >= Self.many
        guard isMany || !entries.contains(where: { $0.count >= Self.many }) else { return }
        removeCopies(of: entry) { !isMany || $0.count < Self.many }
        append(entry)
    }

    private mutating func append(_ entry: EarlierSelection) {
        entries.append(entry)
        if entries.count > Self.most { drop(entries.removeFirst()) }
    }

    /// Also those that `or` says.
    private mutating func removeCopies(of entry: EarlierSelection, or: (EarlierSelection) -> Bool = { _ in false }) {
        entries.removeAll { other in
            let isCopy = other.serial == entry.serial || other.isWhole && entry.isWhole && other.places.hasSame(as: entry.places)
            guard isCopy || or(other) else { return false }
            if !other.isWhole, other.serial != entry.serial { dropped.append(other) }
            return true
        }
    }

    // MARK: The selection changes

    /// Somebody selected photos or let some go; `extends`: by an extension.
    mutating func touched(extends: Bool) {
        if walk == nil, let left { push(left) }
        (left, walk) = (nil, nil)
        if !extends { extending = nil }
    }

    /// All of `selection` is about to go, or to be added to by many. Returns how many the way back leads to; nil: too few to say.
    mutating func remember(_ selection: PhotoSelection) -> Int? {
        let entry = now(selection)
        push(entry)
        return selection.count >= Self.many ? selection.count : nil
    }

    mutating func forget() {
        for entry in entries { drop(entry) }
        for entry in [left, pressed, extending?.start, extending?.widest] { drop(entry) }
        (entries, left, pressed, extending, walk) = ([], nil, nil, nil, nil)
    }

    // MARK: The mouse

    /// The mouse is pressed; nil: it is not any more, and nothing will ask.
    mutating func press(_ selection: PhotoSelection?) {
        drop(pressed)
        pressed = selection.map { now($0) }
    }

    /// Those of the photos selected as the mouse was pressed that the set still has.
    mutating func atPress(among size: Int, _ find: Finder) -> PhotoSelection? {
        pressed?.find(among: size, find)
        return pressed?.places
    }

    /// The mouse made `selection` of what was selected as it was pressed (a rectangle). `replaces`: in its place, not on top.
    /// Returns how many the way back leads to, if so many are others now.
    mutating func rememberPress(_ selection: PhotoSelection, replaces: Bool, among size: Int, _ find: Finder) -> Int? {
        guard let before = atPress(among: size, find), let pressed else { return nil }
        let others = before.count(without: selection) + selection.count(without: before), isMany = others >= Self.many
        guard others > 0, replaces || isMany else { return nil }
        push(pressed)
        return isMany && before.count >= Self.many ? before.count : nil
    }

    // MARK: Extensions

    /// An extension is about to change `selection`, `begins`: the first one from its anchor. Asked before the change, as `touched`
    /// comes with it.
    mutating func extends(_ selection: PhotoSelection, begins: Bool) {
        guard begins || extending == nil else { return }
        drop(extending?.start)
        drop(extending?.widest)
        extending = (now(selection), false, make(selection), false)
    }

    /// It made `selection` of it. An extension adds photos and takes them back, so a key too many may add a thousand to a few, or
    /// let go of as many. Returns how many the way back leads to, once for each.
    mutating func extended(_ selection: PhotoSelection, among size: Int, _ find: Finder) -> Int? {
        guard var now = extending else { return nil }
        now.start.find(among: size, find)
        now.widest.find(among: size, find)
        var said: Int?
        if !now.keepsStart, now.start.places.count >= Self.many,
           selection.count(without: now.start.places) >= Self.many {
            push(now.start)
            now.keepsStart = true
            said = now.start.places.count
        }
        if !now.keepsWidest, now.widest.places.count(without: selection) >= Self.many {
            push(now.widest)
            now.keepsWidest = true
            said = now.widest.places.count
        }
        if selection.count(without: now.widest.places) > 0 { (now.widest, now.keepsWidest) = (make(selection), false) }
        extending = now
        return said
    }

    // MARK: The way back

    /// The photos to select, in place of `selection`, and what to say of them.
    mutating func again(_ selection: PhotoSelection, among size: Int,
                        _ find: Finder) -> (ImagePipeline.SelectedAgain, PhotoSelection?) {
        var first = entries.count - 1
        if let walk, let i = entries.firstIndex(where: { $0.serial == walk }) {
            first = i
        } else {
            let entry = now(selection)
            if entry.count > 0, entry.count >= Self.many || !entries.contains(where: { $0.count >= Self.many }) {
                removeCopies(of: entry)
                append(entry)
            }
            first = entries.count - 1
        }
        var hasOthers = false, isChanged = false
        for k in 0..<entries.count {
            let i = (first - k + entries.count) % entries.count
            entries[i].find(among: size, find)
            let isNow = entries[i].places.hasSame(as: selection)
            if isNow, entries[i].isWhole { continue }
            hasOthers = true
            if entries[i].changed > 0 { isChanged = true }
            if isNow || entries[i].places.isEmpty { continue }
            (walk, left, extending) = (entries[i].serial, nil, nil)
            let entry = entries[i]
            var next: Int?
            for k in 1..<max(entries.count, 1) where next == nil {
                let j = (i - k + entries.count) % entries.count
                entries[j].find(among: size, find)
                if !entries[j].places.isEmpty, !entries[j].places.hasSame(as: entry.places) { next = entries[j].places.count }
            }
            return (.selected(count: entry.places.count, of: entry.count, changed: entry.changed, next: next), entry.places)
        }
        return (hasOthers ? .noneHere(changed: isChanged) : .nothingBefore, nil)
    }

    /// Of the photos that were selected before some of them left the set, and how many they were, those that it has now. nil:
    /// none left, or somebody has changed the selection since.
    mutating func back(among size: Int, _ find: Finder) -> (PhotoSelection, of: Int)? {
        left?.find(among: size, find)
        guard let entry = left else { return nil }
        if entry.isWhole { left = nil }
        return (entry.places, entry.count)
    }

    // MARK: The set changed (one test while there is nothing to move)

    private mutating func each(_ change: (inout EarlierSelection) -> Void) {
        for i in entries.indices { change(&entries[i]) }
        if left != nil { change(&left!) }
        if pressed != nil { change(&pressed!) }
        if extending != nil {
            change(&extending!.start)
            change(&extending!.widest)
        }
    }

    /// The set `old` was replaced, in which `selection` was selected; `gone` of these are not any more, of which `changed` as they
    /// are other versions of their files now.
    mutating func replaced(_ old: [ImageFile], renamed: [URL: URL] = [:], _ selection: PhotoSelection, gone: Int, changed: Int) {
        if gone > 0, left == nil { left = make(selection) }
        if !isIdle { each { $0.detach(old, renamed: renamed) } }
        if changed > 0 { left?.detach(old, renamed: [:], changed: changed) }
    }

    /// `file` left the set, from place `i`. `selection`: as it was, if the file was selected.
    mutating func removed(_ file: ImageFile, at i: Int, _ selection: PhotoSelection?) {
        if let selection, left == nil { left = make(selection) }
        if !isIdle { each { $0.removed(file, at: i) } }
    }

    mutating func appended(_ count: Int) {
        if !isIdle { each { $0.appended(count) } }
    }

    /// The set lists another version than `file` at `i` now. `selection`: as it was, if the file was selected.
    mutating func replaced(_ file: ImageFile, at i: Int, _ selection: PhotoSelection?) {
        if let selection, left == nil { left = make(selection) }
        if !isIdle { each { $0.replaced(file, at: i) } }
    }
}
