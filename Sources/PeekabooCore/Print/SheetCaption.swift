import CoreGraphics
import CoreText
import Foundation

extension SheetLayout {
    /// The caption (#133): one line in the middle, right below the picture, the name and then the marks.
    func drawCaption(of photo: SheetPhoto, below place: Place, into context: CGContext) {
        guard names || marks else { return }
        // Set in the one font there is, and drawn as large as it is to be.
        let caption = caption(of: photo, in: place), before = Self.line([(caption.name, Self.ink)]), after = caption.marks
        // (Arabic letters are wider where a cut ends them.)
        let size = min(caption.size, place.box.width / max(1, before.width + after.width))
        context.translateBy(x: 0, y: max(place.box.minY, place.picture.minY) - place.font * 1.35)
        context.scaleBy(x: size, y: size)
        context.textMatrix = .identity
        var x = -(before.width + after.width) / 2
        for (line, width) in [before, after] {
            context.textPosition = CGPoint(x: x, y: 0)
            CTLineDraw(line, context)
            x += width
        }
    }

    /// What a caption says, and how much larger than `CaptionName.font` it is. A name too long is cut (`CaptionName`), the
    /// marks never are; where they leave no room for the name's number, all of the line is smaller than the place's font.
    func caption(of photo: SheetPhoto, in place: Place) -> (name: String, marks: (line: CTLine, width: CGFloat), size: CGFloat) {
        let size = place.font / CTFontGetSize(CaptionName.font), width = place.box.width / size
        let name = names ? CaptionName(photo.name) : nil
        let after = Self.line(marks ? Self.runs(of: photo.marks, afterAName: names) : [])
        let scale = min(1, width / max(1, (name?.least ?? 0) + after.width))
        return (name?.cut(to: width / scale - after.width) ?? "", after, size * scale)
    }

    /// `★3`, `⚑` (Pick), `✗` (Reject) and a dot per label in its colour, the dots side by side: each after two spaces, but for the
    /// first of a line without a name.
    static func runs(of marks: CullMarks, afterAName: Bool) -> [(text: String, color: CGColor)] {
        var runs: [(text: String, color: CGColor)] = []
        func add(_ mark: [(text: String, color: CGColor)]) {
            guard !mark.isEmpty else { return }
            if afterAName || !runs.isEmpty { runs.append(("  ", ink)) }
            runs += mark
        }
        if marks.stars > 0 { add([("★\(marks.stars)", ink)]) }
        if marks.pick { add([(flag, ink)]) }
        if marks.reject { add([("✗", ink)]) }
        add(ColorLabels.paint.filter { marks.labels.contains($0.label) }.map { ("●", $0.color) })
        return runs
    }

    private static let ink = CGColor(gray: 0, alpha: 1), flag = "⚑"
    /// The system font has no flag, and Core Text would look for one that has for every line.
    private static let flagFont = CTFontCreateForString(CaptionName.font, flag as CFString, CFRange(location: 0, length: flag.utf16.count))

    private static func line(_ runs: [(text: String, color: CGColor)]) -> (line: CTLine, width: CGFloat) {
        let text = NSMutableAttributedString()
        for run in runs {
            text.append(NSAttributedString(string: run.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): run.text == flag ? flagFont : CaptionName.font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): run.color]))
        }
        let line = CTLineCreateWithAttributedString(text)
        return (line, CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

/// What a caption calls a photo (#133). A client names a photo by its number, so the names of a print are looked at together,
/// once: a year or a size is the same in many of them, the number is not.
public struct SheetName: Sendable {
    /// The file's name, as the disk spells it.
    let file: String
    /// Which runs of digits in it tell the photo, from 0: its number, and before `103` in `Day 2 Berlin 103.jpg` the 2, where
    /// day 1 has a 103 too. None in a name without digits. (Not where they are: that is another place once a decomposed name is
    /// composed.)
    let numbers: [Int]
    /// For a name that several photos of the print have.
    let folder: Folder?

    struct Folder: Equatable {
        let label: String
        /// The letters by which it is not one of the others, in UTF-16.
        let telling: Range<Int>
    }

    private init(file: String, numbers: [Int], folder: Folder?) { (self.file, self.numbers, self.folder) = (file, numbers, folder) }

    /// The names of a print's photos, `files`. `path` gives the path of a photo, for those of several folders: photos of one
    /// name are called by their folders too.
    public static func names(of files: [String], path: ((Int) -> String)? = nil) -> [SheetName] {
        let numbers = numbers(in: files.map(digits)), folders = path.map { Self.folders(of: files, path: $0) } ?? [:]
        return files.indices.map { SheetName(file: files[$0], numbers: numbers[$0], folder: folders[$0]) }
    }

    // MARK: The number

    /// A run of digits in a name.
    struct Digits {
        /// In UTF-16.
        let range: Range<Int>
        /// With a 1 before it, as `0043` is not `43`.
        let value: UInt64
        /// Not a year or a date, a size, a model or a speed (`2048px`, `X100V`, `ISO1600`) by the looks of it.
        let isLikely: Bool
    }

    /// The runs of digits in `file`, but for its extension.
    static func digits(in file: String) -> [Digits] {
        var all: [Digits] = [], scalars = FolderScanner.stem(file).unicodeScalars.makeIterator()
        var end = 0, count = 0, value: UInt64 = 1, before: UInt32 = 0  // the last three letters
        while true {
            let scalar = scalars.next()
            if let scalar, let digit = digit(scalar) {
                (count, value) = (count + UTF16.width(scalar), value &* 10 &+ digit)
            } else if count > 0 {
                let isDate = count == 4 && (11_900..<12_100).contains(value)
                    || count == 8 && (119_000_000..<121_000_000).contains(value)
                let isUnit = (97...122).contains((scalar?.value ?? 0) | 32) || before == 0x69_73_6F  // "iso"
                all.append(Digits(range: end - count..<end, value: value, isLikely: !isDate && !isUnit))
                (count, value, before) = (0, 1, 0)
            }
            guard let scalar else { return all }
            end += UTF16.width(scalar)
            if count == 0 { before = before << 8 & 0xFF_FFFF | (scalar.value | 32) & 0xFF }
        }
    }

    /// The value of a digit of any script.
    static func digit(_ scalar: Unicode.Scalar) -> UInt64? {
        switch scalar.value {
        case 48...57: UInt64(scalar.value - 48)
        // Hangul, kana and Chinese characters, of which whole names consist: it costs something to look one up.
        case ..<0x660, 0x1100..<0x1200, 0x3000..<0xA620, 0xAC00..<0xFF10: nil
        default: scalar.properties.numericType == .decimal ? scalar.properties.numericValue.map { UInt64($0) } : nil
        }
    }

    /// Which runs tell each of the names, whose runs these are: the number, and where several names have the same one, the run
    /// that has most values among those (`23` and `24` in `2026-12-23_R5_001.jpg` and `2026-12-24_R5_001.jpg`), until each is told
    /// or no run is left that differs.
    ///
    /// The number has many values among the names, at its place from the front or from the back (`0043` in `0043 Anna 2026.jpg`):
    /// of the runs that have more than half as many as the one that has most, one of three digits or more, a likely one, the
    /// one that has more, the last.
    private static func numbers(in names: [[Digits]]) -> [[Int]] {
        guard names.contains(where: { $0.count > 1 }) else { return names.map { $0.isEmpty ? [] : [0] } }
        var numbers = [[Int]](repeating: [], count: names.count)
        let numbered = names.indices.filter { !names[$0].isEmpty }, values = values(in: names, of: numbered)
        for i in numbered {
            let runs = names[i], values = values(runs.count), most = values.max() ?? 0
            let number = runs.indices.filter { values[$0] * 2 > most }.max {
                let ranks = [$0, $1].map { (runs[$0].range.count > 2 ? 1 : 0, runs[$0].isLikely ? 1 : 0, values[$0], $0) }
                return ranks[0] < ranks[1]
            }
            numbers[i] = number.map { [$0] } ?? []
        }
        /// Those of `photos` that have one value in the run kept last.
        func alike(_ photos: [Int]) -> [[Int]] {
            var first: [UInt64: Int] = [:], groups: [Int: [Int]] = [:]
            for i in photos {
                if let k = first.updateValue(first[names[i][numbers[i].last!].value] ?? i, forKey: names[i][numbers[i].last!].value) {
                    groups[k, default: [k]].append(i)
                }
            }
            return Array(groups.values)
        }
        var left = alike(numbered)
        while let photos = left.popLast() {
            let values = Self.values(in: names, of: photos)
            let told = photos.filter { i in
                let values = values(names[i].count)
                let next = names[i].indices.filter { values[$0] > 1 && !numbers[i].contains($0) }.max { (values[$0], $0) < (values[$1], $1) }
                if let next { numbers[i].append(next) }
                return next != nil
            }
            left += alike(told)
        }
        return numbers
    }

    /// How many values the runs of `photos` have, each at its place from the front or, if they are more, from the back: for a
    /// name of so many runs.
    private static func values(in names: [[Digits]], of photos: [Int]) -> (_ runs: Int) -> [Int] {
        var front = [Set<UInt64>](repeating: [], count: photos.map { names[$0].count }.max() ?? 0), back = front
        for runs in photos.lazy.map({ names[$0] }) {
            for (i, run) in runs.enumerated() {
                front[i].insert(run.value)
                back[runs.count - 1 - i].insert(run.value)
            }
        }
        return { runs in (0..<runs).map { max(front[$0].count, back[runs - 1 - $0].count) } }
    }

    // MARK: The folder

    /// The folders of those of `files` whose name another one has too.
    private static func folders(of files: [String], path: (Int) -> String) -> [Int: Folder] {
        var first: [String: Int] = [:], shared: [Int: [Int]] = [:]
        for (i, file) in files.enumerated() {
            if let k = first.updateValue(first[file] ?? i, forKey: file) { shared[k, default: [k]].append(i) }
        }
        // (Two cards have hundreds of names in common, and of twenty any few.)
        var known: [String: Int] = [:], paths: [[String]] = [], made: [[Int]: [Folder]] = [:], folders: [Int: Folder] = [:]
        for photos in shared.values {
            let at = photos.map { photo in
                let path = path(photo), folder = path.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(path[..<$0]) } ?? ""
                if let i = known[folder] { return i }
                paths.append(folder.split(separator: "/").map { oneLine(String($0)) })
                known[folder] = paths.count - 1
                return paths.count - 1
            }
            let those = made[at] ?? Self.folders(at: at.map { paths[$0] })
            made[at] = those
            for (photo, folder) in zip(photos, those) { folders[photo] = folder }
        }
        return folders
    }

    /// What tells the folders at these paths, each its names, apart: the last of them, without those in which all of them end (`Ceremony` and
    /// `Party`, each with a `100CANON`); two or more where one is not enough.
    private static func folders(at names: [[String]]) -> [Folder] {
        let shortest = names.map(\.count).min() ?? 0
        var ends = 0, depth = 0, labels: [String] = []
        while ends + 1 < shortest, Set(names.map { $0[$0.count - 1 - ends] }).count == 1 { ends += 1 }
        repeat {
            depth += 1
            labels = names.map { $0.dropLast(ends).suffix(depth).joined(separator: "/") }
        } while Set(labels).count < labels.count && names.contains { $0.count > ends + depth }
        // The first letters that are not the same in all, as many as it takes, and never a part of a number.
        let letters = labels.map(Array.init), longest = letters.map(\.count).max() ?? 0
        let start = (0..<longest).first { i in Set(letters.map { $0.dropFirst(i).first }).count > 1 } ?? 0
        let end = (start + 1..<max(longest, start + 2)).first { i in Set(letters.map { $0.prefix(i) }).count == letters.count }
            ?? longest
        return zip(labels, letters).map { label, letters in
            var (from, to) = (max(0, min(start, letters.count - 1)), min(end, letters.count))
            func isOne(_ i: Int) -> Bool { i > 0 && letters[i].isWholeNumber && letters[i - 1].isWholeNumber }
            while isOne(from) { from -= 1 }
            while to > 0, to < letters.count, isOne(to) || letters[to - 1].isWhitespace { to += 1 }
            let before = letters[..<from].reduce(0) { $0 + $1.utf16.count }
            return Folder(label: label, telling: before..<before + letters[from..<to].reduce(0) { $0 + $1.utf16.count })
        }
    }

    /// `name` in one line, and composed: a decomposed one (Finder's Hangul) would be broken up in a PDF's text.
    static func oneLine(_ name: String) -> String {
        if name.utf8.allSatisfy({ (0x20..<0x7F).contains($0) }) { return name }
        return String(name.precomposedStringWithCanonicalMapping.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    }
}

/// A name set in `font`. Where there is no room for all of it, it keeps its numbers and what tells its folder.
struct CaptionName {
    /// Of the size that four columns on A4 or Letter have. One for all captions: a line in a font just made costs six times as
    /// much. Any thread, as Core Text allows for a font.
    static let font = CTFontCreateUIFontForLanguage(.system, 9, nil)!
    private static let ellipsis = width(typesetter("…"))

    let text: String
    let width: CGFloat
    private let typesetter: CTTypesetter
    /// What stays, in UTF-16 and in their order.
    private let kept: [Range<Int>]

    init(_ name: SheetName) {
        let file = SheetName.oneLine(name.file), folder = name.folder.map { $0.label + " › " } ?? "", before = folder.utf16.count
        // (Composed, a name may have one digit less, in a script or two.)
        let digits = name.numbers.isEmpty ? [] : SheetName.digits(in: file)
        kept = [name.folder?.telling].compactMap { $0 } + name.numbers.sorted().filter(digits.indices.contains).map {
            before + digits[$0].range.lowerBound..<before + digits[$0].range.upperBound
        }
        text = folder + file
        typesetter = Self.typesetter(text)
        width = Self.width(typesetter)
    }

    /// What it needs: what stays, and `…` for the rest; without a number a few letters.
    var least: CGFloat {
        let needed = kept.reduce(0) { $0 + Self.width(typesetter, $1) } + gaps.reduce(0) { $0 + min($1.width, Self.ellipsis) }
        return min(width, max(needed, kept.isEmpty ? 4 * Self.ellipsis : 0))
    }

    /// What can go: the text before, between and after what stays.
    private var gaps: [(range: Range<Int>, width: CGFloat)] {
        zip([0] + kept.map(\.upperBound), kept.map(\.lowerBound) + [text.utf16.count]).map {
            ($0..<$1, $0 < $1 ? Self.width(typesetter, $0..<$1) : 0)
        }
    }

    /// As much of it as `room` points hold, its first and its last letters too. It is cut once where that is enough, in the
    /// middle of the shortest gap that makes the room, and neither in a number nor in the extension.
    func cut(to room: CGFloat) -> String {
        guard width > room + 0.01 else { return text }
        let gaps = gaps, units = Array(text.utf16), stem = FolderScanner.stem(text).utf16.count
        var holes: [Int] = [], width = width
        while width > room {
            let left = gaps.indices.filter { !holes.contains($0) && gaps[$0].width > Self.ellipsis }
                .sorted { gaps[$0].width < gaps[$1].width }
            guard let next = left.first(where: { width - gaps[$0].width + Self.ellipsis <= room }) ?? left.last else { break }
            holes.append(next)
            width += Self.ellipsis - gaps[next].width
        }
        func isInside(_ i: Int) -> Bool {
            i > stem || i > 0 && i < stem && units[i - 1...i].allSatisfy { Unicode.Scalar($0).flatMap(SheetName.digit) != nil }
        }
        var cut = "", from = 0, spare = max(0, room - width)
        for (n, hole) in holes.sorted().enumerated() {
            let gap = gaps[hole], share = spare / CGFloat(holes.count - n)
            /// Where the first letters of the gap end and its last begin, these with `room` and those with the rest of the share.
            func ends(_ room: CGFloat) -> (first: Int, last: Int, width: CGFloat) {
                let start = gap.range.lowerBound, end = gap.range.upperBound
                // Past the letters that take the rest of its width, and the one there.
                let past = fitting(from: start, gap.width - room)
                var last = past < end ? min(end, NSMaxRange((text as NSString).rangeOfComposedCharacterSequence(at: past))) : end
                while last < end, isInside(last) { last += 1 }
                let after = last < end ? Self.width(typesetter, last..<end) : 0
                var first = min(last, fitting(from: start, share - after))
                while first > start, isInside(first) { first -= 1 }
                return (first, last, after + (first > start ? Self.width(typesetter, start..<first) : 0))
            }
            var kept = ends(share / 2)
            if kept.first == gap.range.lowerBound { kept = ends(share) }
            cut += String(decoding: units[from..<kept.first], as: UTF16.self) + "…"
            spare -= kept.width
            from = kept.last
        }
        return cut + String(decoding: units[from...], as: UTF16.self)
    }

    /// The end of the letters from `start` on that fit in `room`.
    private func fitting(from start: Int, _ room: CGFloat) -> Int {
        guard room > 0 else { return start }
        let end = start + CTTypesetterSuggestClusterBreak(typesetter, start, Double(room))
        // (It breaks after one letter at least.)
        return Self.width(typesetter, start..<end) > room + 0.01 ? start : end
    }

    private static func typesetter(_ text: String) -> CTTypesetter {
        CTTypesetterCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
    }

    private static func width(_ typesetter: CTTypesetter, _ range: Range<Int> = 0..<0) -> CGFloat {
        CTLineGetTypographicBounds(CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count)),
                                   nil, nil, nil)
    }
}
