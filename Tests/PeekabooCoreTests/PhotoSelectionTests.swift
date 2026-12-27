import XCTest
@testable import PeekabooCore

/// The grid's selection (#115): one bit per position, against a set of numbers that does the same the slow way.
final class PhotoSelectionTests: XCTestCase {
    /// What `PhotoSelection` is to do, spelled out.
    private struct Model {
        var size = 0
        var photos: Set<Int> = [], base: Set<Int> = []
        var anchor: Int?
        var hasRectangle = false

        mutating func begin(_ photo: Int?) { (anchor, base, hasRectangle) = (photo ?? anchor, photos, false) }
        mutating func toggle(_ photo: Int) {
            photos.formSymmetricDifference([photo])
            begin(photo)
        }
        mutating func extend(_ photo: Int) {
            if anchor == nil || hasRectangle { begin(anchor ?? photo) }
            photos = base.union(min(anchor!, photo)...max(anchor!, photo))
        }
        mutating func take(_ ranges: [Range<Int>], toggling: Bool) {
            let held = Set(ranges.joined()).filter { (0..<size).contains($0) }
            photos = toggling ? base.symmetricDifference(held) : base.union(held)
            hasRectangle = true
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
        var used: [Int: Int] = [:], emptied = 0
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
                let photo = number(0..<4) == 0 ? nil : any
                selection.begin(at: photo)
                model.begin(inside ? photo : nil)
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
                var toggling = number(0..<2) == 0
                if number(0..<4) == 0 {
                    // With command, over everything selected: nothing is, but the rectangle may still shrink.
                    selection.begin(at: nil)
                    model.begin(nil)
                    (ranges, toggling) = (model.photos.sorted().map { $0..<$0 + 1 }, true)
                }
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
            if model.photos.isEmpty, !model.base.isEmpty { emptied += 1 }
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
        XCTAssertGreaterThan(emptied, 1_000, "nothing selected, but a rectangle that can give photos back")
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

    /// With command, a rectangle over everything selected takes it all out. What it took out still goes along with the set,
    /// and comes back when the rectangle shrinks, but not another photo in its place, nor once something else has begun.
    func testARectangleOverEverythingSelectedLeavesNothing() {
        var taken = PhotoSelection(size: 10)
        taken.toggle(5)
        taken.begin(at: 0)
        taken.take([5..<6], toggling: true)
        XCTAssertEqual(selected(taken), [])
        XCTAssertTrue(taken.isEmpty)
        let cases: [(String, (inout PhotoSelection) -> Void, [Range<Int>], [Int])] = [
            ("it shrinks", { _ in }, [], [5]),
            ("another one begins", { $0.begin(at: 8) }, [8..<9], [8]),
            ("another photo has its place", { $0.replaced(at: 5) }, [], []),
            ("it left the set", { $0.removed(at: 5) }, [], []),
            ("a photo before it left", { $0.removed(at: 0) }, [], [4]),
            ("another order", { $0.moved(count: 10) { 9 - $0 } }, [], [4]),
            ("more photos", { $0.appended(100) }, [], [5]),
        ]
        for (story, change, ranges, photos) in cases {
            var selection = taken
            change(&selection)
            XCTAssertEqual(selected(selection), [], story)
            selection.take(ranges, toggling: true)
            XCTAssertEqual(selected(selection), photos, story)
        }
    }

    /// Once drawn, a rectangle stays: an extension after it adds photos and takes back only those, from the photo the
    /// rectangle began at.
    func testAnExtensionKeepsTheRectangleBeforeIt() {
        var selection = PhotoSelection(size: 60)
        selection.begin(at: 0)
        selection.extend(to: 29)
        selection.begin(at: 11)
        selection.take([11..<14, 21..<24], toggling: true)
        let left = Array(0...10) + Array(14...20) + Array(24...29)
        XCTAssertEqual(selected(selection), left)
        selection.extend(to: 13)
        XCTAssertEqual(selected(selection), Array(0...20) + Array(24...29), "21 to 23 were taken out")
        selection.extend(to: 12)
        XCTAssertEqual(selected(selection), (left + [11, 12]).sorted())

        selection = PhotoSelection(size: 60)
        selection.begin(at: 1)
        selection.take([1..<4, 11..<14, 21..<24], toggling: false)
        selection.extend(to: 5)
        selection.extend(to: 2)
        XCTAssertEqual(selected(selection), [1, 2, 3, 11, 12, 13, 21, 22, 23])
    }

    /// A rectangle may begin on the ground, at no photo: on top of what is selected then, with the anchor where it was.
    func testARectangleBeginsOnTheGround() {
        for ground in [nil, -1, 60] {
            var selection = PhotoSelection(size: 60)
            selection.toggle(5)
            selection.extend(to: 10)
            selection.begin(at: ground)
            selection.take([40..<42], toggling: false)
            XCTAssertEqual(selected(selection), Array(5...10) + [40, 41])
            selection.take([50..<52], toggling: false)
            XCTAssertEqual(selected(selection), Array(5...10) + [50, 51])
            XCTAssertEqual(selection.anchor, 5)
            selection.extend(to: 4)
            XCTAssertEqual(selected(selection), Array(4...10) + [50, 51])
        }
        // The first thing selected: the photo Shift is used at becomes the anchor, as without a rectangle.
        var selection = PhotoSelection(size: 60)
        selection.begin(at: nil)
        selection.take([40..<42], toggling: false)
        selection.extend(to: 30)
        XCTAssertEqual(selected(selection), [30, 40, 41])
        selection.extend(to: 32)
        XCTAssertEqual(selected(selection), [30, 31, 32, 40, 41])
    }
}
