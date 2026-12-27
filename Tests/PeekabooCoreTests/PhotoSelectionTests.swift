import XCTest
@testable import PeekabooCore

/// The grid's selection (#115): one bit per position, against a set of numbers that does the same the slow way.
final class PhotoSelectionTests: XCTestCase {
    /// What `PhotoSelection` is to do, spelled out.
    private struct Model {
        var size = 0
        var photos: Set<Int> = [], base: Set<Int> = []
        var anchor: Int?

        mutating func begin(_ photo: Int) { (anchor, base) = (photo, photos) }
        mutating func toggle(_ photo: Int) {
            photos.formSymmetricDifference([photo])
            begin(photo)
        }
        mutating func extend(_ photo: Int) {
            if anchor == nil { begin(photo) }
            photos = base.union(min(anchor!, photo)...max(anchor!, photo))
        }
        mutating func take(_ ranges: [Range<Int>], toggling: Bool) {
            let held = Set(ranges.joined()).filter { (0..<size).contains($0) }
            photos = toggling ? base.symmetricDifference(held) : base.union(held)
        }
        mutating func moved(_ count: Int, _ to: (Int) -> Int?) {
            (size, photos, base, anchor) = (count, Set(photos.compactMap(to)), Set(base.compactMap(to)), anchor.flatMap(to))
        }
    }

    private func selected(_ selection: PhotoSelection) -> [Int] {
        var photos: [Int] = []
        selection.forEach { photos.append($0) }
        return photos
    }

    /// 20,000 random operations, selecting and the set changing underneath, at sizes around the edges of the words.
    func testEveryOperationDoesWhatItDoesToASetOfNumbers() {
        var random = SplitMix(state: 115)
        var selection = PhotoSelection(), model = Model()
        var used: [Int: Int] = [:]
        for step in 0..<20_000 {
            let size = model.size
            func number(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
            let kind = number(0..<16), any = number(-2..<size + 3), inside = (0..<size).contains(any)
            used[kind, default: 0] += 1
            switch kind {
            case 0, 1:
                selection.toggle(any)
                if inside { model.toggle(any) }
            case 2:
                selection.begin(at: any)
                if inside { model.begin(any) }
            case 3, 4, 5:
                selection.extend(to: any)
                if inside { model.extend(any) }
            case 6, 7, 8:
                // A rectangle: ranges one after the other, some of them empty or beyond the ends.
                var ranges: [Range<Int>] = [], from = number(-3..<size + 1)
                for _ in 0..<number(0..<5) {
                    ranges.append(from..<from + number(0..<70))
                    from = ranges.last!.upperBound + number(0..<20)
                }
                let toggling = number(0..<2) == 0
                selection.take(ranges, toggling: toggling)
                model.take(ranges, toggling: toggling)
            case 9:
                selection.invert()
                model.photos = Set(0..<size).subtracting(model.photos)
                model.base = model.photos
            case 10 where number(0..<3) == 0:
                selection.selectAll()
                model.photos = Set(0..<size)
                model.base = model.photos
            case 11 where number(0..<3) == 0:
                selection.clear()
                model = Model(size: size)
            case 12 where inside:
                selection.removed(at: any)
                model.moved(size - 1) { $0 == any ? nil : $0 > any ? $0 - 1 : $0 }
            case 13:
                let more = number(0..<4) == 0 ? number(0..<130) : number(0..<3)
                selection.appended(more)
                model.size += more
            case 14 where inside:
                selection.replaced(at: any)
                model.moved(size) { $0 == any ? nil : $0 }
            case 15:
                // Another order, and some of them gone; now and then a set of a size at the edge of a word, or another one.
                if number(0..<20) == 0 {
                    let count = [0, 1, 63, 64, 65, 127, 128, 129].randomElement(using: &random)!
                    selection = PhotoSelection(size: count)
                    model = Model(size: count)
                    break
                }
                let count = [size, size, size + 3, 63, 64, 65, 127, 128, 129].randomElement(using: &random)!
                let places = Array(0..<max(size, count)).shuffled(using: &random)
                let to: (Int) -> Int? = { places[$0] < count ? places[$0] : nil }
                selection.moved(count: count, to)
                model.moved(count, to)
            default:
                break
            }
            let photos = selected(selection)
            guard photos == model.photos.sorted(), selection.count == model.photos.count,
                  selection.isEmpty == model.photos.isEmpty, selection.anchor == model.anchor,
                  (-2..<model.size + 70).allSatisfy({ selection.contains($0) == model.photos.contains($0) }) else {
                return XCTFail("step \(step), operation \(kind) at \(any) of \(size): \(photos), \(selection.anchor as Any), not "
                               + "\(model.photos.sorted()), \(model.anchor as Any)")
            }
            guard selection.isIdle == (model.photos.isEmpty && model.base.isEmpty && model.anchor == nil) else {
                return XCTFail("step \(step), operation \(kind): bits are kept for nothing")
            }
        }
        XCTAssertEqual(used.count, 16)
    }

    /// Shift and the arrows, back and forth across the anchor: what was selected before stays, what only the longer
    /// extension reached goes.
    func testAnExtensionTakesBackWhatItNoLongerReaches() {
        var selection = PhotoSelection(size: 200)
        selection.toggle(66)
        selection.toggle(100)
        selection.extend(to: 130)
        XCTAssertEqual(selected(selection), [66] + Array(100...130))
        selection.extend(to: 102)
        XCTAssertEqual(selected(selection), [66, 100, 101, 102])
        selection.extend(to: 60)
        XCTAssertEqual(selected(selection), Array(60...100))
        selection.extend(to: 98)
        XCTAssertEqual(selected(selection), [66, 98, 99, 100], "photo 66 was selected before")
        XCTAssertEqual(selection.anchor, 100)
        // Command-click starts anew from there: what is selected stays.
        selection.toggle(99)
        selection.extend(to: 97)
        XCTAssertEqual(selected(selection), [66, 97, 98, 99, 100])
    }

    /// A rectangle that grows and shrinks, over photos selected before: added to them, or with command their opposite.
    func testARectangleTakesBackWhatItNoLongerHolds() {
        for toggling in [false, true] {
            var selection = PhotoSelection(size: 100)
            selection.toggle(11)
            selection.toggle(50)
            selection.begin(at: 50)
            selection.take([10..<13, 20..<23, 30..<33], toggling: toggling)
            XCTAssertEqual(selected(selection), (toggling ? [10, 12] : [10, 11, 12]) + [20, 21, 22, 30, 31, 32, 50])
            selection.take([10..<12], toggling: toggling)
            XCTAssertEqual(selected(selection), (toggling ? [10] : [10, 11]) + [50])
            selection.take([], toggling: toggling)
            XCTAssertEqual(selected(selection), [11, 50])
        }
    }
}
