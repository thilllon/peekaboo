import CoreGraphics
import XCTest
@testable import PeekabooCore

/// Where photos lie on the pages of a print (#133).
final class SheetLayoutTests: XCTestCase {
    private let a4 = CGSize(width: 595, height: 842)

    /// The layout of `crops` and `turns`.
    private func layout(crops: Bool = false, turns: Bool = false) -> SheetLayout {
        var layout = SheetLayout()
        (layout.crops, layout.turns) = (crops, turns)
        return layout
    }

    /// Contact sheets of `columns` × `rows`.
    private func sheet(_ columns: Int, _ rows: Int, names: Bool = false, marks: Bool = false, crops: Bool = false,
                       turns: Bool = false) -> SheetLayout {
        var layout = layout(crops: crops, turns: turns)
        (layout.columns, layout.rows, layout.names, layout.marks) = (columns, rows, names, marks)
        return layout
    }

    func testEveryPhotoIsOnOnePage() {
        XCTAssertEqual((0..<8).map { SheetLayout().photos(on: $0, of: 7) }, [0..<1, 1..<2, 2..<3, 3..<4, 4..<5, 5..<6, 6..<7, 7..<7])
        XCTAssertEqual((0..<4).map { sheet(4, 5).photos(on: $0, of: 43) }, [0..<20, 20..<40, 40..<43, 43..<43])
        for (columns, rows) in [(1, 1), (4, 5), (5, 4), (1, 12), (12, 12)] {
            let layout = sheet(columns, rows)
            for count in [0, 1, 19, 20, 21, 143, 144, 145, 5000] {
                let pages = (0..<layout.pages(of: count)).map { layout.photos(on: $0, of: count) }
                XCTAssertEqual(pages.flatMap { $0 }, Array(0..<count), "\(columns) × \(rows), \(count)")
                XCTAssertTrue(pages.allSatisfy { $0.count <= columns * rows && ($0.isEmpty == (count == 0)) }, "a blank page")
                XCTAssertGreaterThan(pages.count, 0)
            }
        }
    }

    /// Equal cells over all of the area, from the top left, 12 points apart; one photo a page has all of it.
    func testCellsFillTheAreaInReadingOrder() {
        let area = CGRect(x: 18, y: 36, width: 560, height: 770), layout = sheet(4, 5)
        let cells = (0..<20).map { layout.cell($0, in: area) }
        XCTAssertEqual(cells[0], CGRect(x: 24, y: 658, width: 128, height: 142))
        XCTAssertEqual(cells[1], cells[0].offsetBy(dx: 140, dy: 0))
        XCTAssertEqual(cells[4], cells[0].offsetBy(dx: 0, dy: -154))
        XCTAssertEqual(cells[19], CGRect(x: 444, y: 42, width: 128, height: 142))
        for (a, b) in zip(cells, cells.dropFirst()) {
            XCTAssertTrue(b.minX > a.maxX && b.minY == a.minY || b.minX == 24 && b.maxY < a.minY, "\(a), then \(b)")
        }
        XCTAssertEqual(SheetLayout().cell(0, in: area), area)
    }

    /// On the smallest label, with the most cells and every option, each cell is on the paper and has room for a photo of any
    /// shape and its caption.
    func testLabelPaperHasNoEmptyCell() {
        for paper in [CGSize(width: 176, height: 82), CGSize(width: 82, height: 176), a4] {
            let area = CGRect(origin: .zero, size: paper)
            for (columns, rows) in [(1, 1), (12, 1), (1, 12), (12, 12), (4, 5)] {
                for (crops, turns) in [(false, false), (true, false), (false, true), (true, true)] {
                    let layout = sheet(columns, rows, names: true, marks: true, crops: crops, turns: turns)
                    let what = "\(columns) × \(rows) on \(paper), crops \(crops), turns \(turns)"
                    let cells = (0..<columns * rows).map { layout.cell($0, in: area) }
                    XCTAssertTrue(cells.allSatisfy { $0.width > 4 && $0.height > 4 && area.contains($0) }, what)
                    for size in [CGSize(width: 3, height: 2), CGSize(width: 2, height: 3), CGSize(width: 7, height: 1)] {
                        let place = layout.place(size, in: cells[0].size), box = place.box
                        let cell = place.isTurned ? CGSize(width: cells[0].height, height: cells[0].width) : cells[0].size
                        XCTAssertGreaterThan(min(place.picture.width, place.picture.height), 0.4, what)
                        XCTAssertGreaterThan(box.height, cell.height / 2, what)
                        XCTAssertEqual(box.maxY, cell.height / 2, accuracy: 1e-6, what)
                        XCTAssertEqual(box.minY - place.font * 1.7, -cell.height / 2, accuracy: 1e-6, what)
                    }
                }
            }
        }
    }

    /// Without captions a photo has all of its cell. Their letters have 6 to 11 points.
    func testACaptionTakesALineOfTheCell() {
        let size = CGSize(width: 128, height: 142)
        XCTAssertEqual(sheet(4, 5).place(CGSize(width: 2, height: 3), in: size).box.height, 142)
        for layout in [sheet(4, 5, names: true), sheet(4, 5, marks: true)] {
            let place = layout.place(CGSize(width: 2, height: 3), in: size)
            XCTAssertEqual(place.font, 128 / 14, accuracy: 1e-6)
            XCTAssertEqual(place.box.height, 142 - 1.7 * 128 / 14, accuracy: 1e-6)
        }
        XCTAssertEqual(sheet(1, 1, names: true).place(CGSize(width: 3, height: 2), in: a4).font, 11)
        XCTAssertEqual(sheet(12, 12, names: true).place(CGSize(width: 3, height: 2), in: CGSize(width: 37, height: 58)).font, 6)
    }

    /// As much is left out on opposite sides, however uneven the printer's own margins are, so that a photo is in the middle of
    /// the paper; a borderless paper is used whole, also one whose printable part is larger than it.
    func testTheAreaLeavesOutWhatThePrinterCannotPrint() {
        let uneven = CGRect(x: 18, y: 36, width: 595 - 18 - 12, height: 842 - 36 - 9)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: uneven), CGRect(x: 18, y: 36, width: 559, height: 770))
        let whole = CGRect(origin: .zero, size: a4)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: whole), whole)
        XCTAssertEqual(SheetLayout.area(paper: a4, imageable: whole.insetBy(dx: -8, dy: -8)), whole)
    }

    /// The photo keeps its shape, in the middle of the cell: as large as fits in it, or as small as covers it.
    func testAPhotoIsWholeOrCoversItsCell() {
        for size in [CGSize(width: 3000, height: 2000), CGSize(width: 2000, height: 3000), CGSize(width: 900, height: 100)] {
            for crops in [false, true] {
                let place = layout(crops: crops).place(size, in: a4), picture = place.picture
                XCTAssertFalse(place.isTurned)
                XCTAssertEqual(place.box, CGRect(x: -297.5, y: -421, width: 595, height: 842))
                XCTAssertEqual(picture.width / picture.height, size.width / size.height, accuracy: 1e-6)
                XCTAssertEqual(picture.midX, 0, accuracy: 1e-6)
                XCTAssertEqual(picture.midY, 0, accuracy: 1e-6)
                let across = picture.width / place.box.width, up = picture.height / place.box.height
                XCTAssertEqual(crops ? min(across, up) : max(across, up), 1, accuracy: 1e-6, "\(size), crops \(crops)")
            }
        }
    }

    func testAPhotoIsTurnedOnlyWhenThatShowsMoreOfIt() {
        let landscape = CGSize(width: 3000, height: 2000), portrait = CGSize(width: 2000, height: 3000)
        let square = CGSize(width: 1000, height: 1000)
        for crops in [false, true] {
            let layout = layout(crops: crops, turns: true)
            XCTAssertTrue(layout.place(landscape, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(portrait, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(square, in: a4).isTurned, "crops \(crops)")
            XCTAssertFalse(layout.place(landscape, in: square).isTurned, "crops \(crops)")
            XCTAssertTrue(layout.place(portrait, in: CGSize(width: 842, height: 595)).isTurned, "crops \(crops)")
        }
        // Turned, the photo is in a cell on its side.
        let turned = layout(turns: true).place(landscape, in: a4)
        XCTAssertEqual(turned.box, CGRect(x: -421, y: -297.5, width: 842, height: 595))
        XCTAssertEqual(turned.picture.width, 842, accuracy: 1e-6)
    }

    /// Those of the preview suit a photo of any shape; those on paper are its own: a landscape photo on a portrait page has
    /// fewer than the page, on its side as many, a panorama that covers it more.
    func testThePixelsAreThoseOnPaper() {
        let landscape = CGSize(width: 3000, height: 2000)
        XCTAssertEqual(layout().pixels(in: a4, dpi: 300), 3509)
        XCTAssertEqual(layout(crops: true).pixels(in: a4, dpi: 300), 5263)
        XCTAssertEqual(layout().pixels(of: landscape, in: a4, dpi: 300), 2480)
        XCTAssertEqual(layout(turns: true).pixels(of: landscape, in: a4, dpi: 300), 3509)
        XCTAssertEqual(layout(crops: true).pixels(of: landscape, in: a4, dpi: 72), 1263)
        XCTAssertEqual(layout(crops: true).pixels(of: CGSize(width: 7000, height: 1000), in: a4, dpi: 72), 5894)
        XCTAssertEqual(layout(crops: true).pixels(of: CGSize(width: 90_000, height: 100), in: a4, dpi: 300), 16_384)
    }

    // MARK: Captions

    /// What `name` has for the photo's number.
    private func number(_ name: SheetName) -> String? {
        name.numbers.first.map { run in
            let range = SheetName.digits(in: name.file)[run].range
            return (name.file as NSString).substring(with: NSRange(location: range.lowerBound, length: range.count))
        }
    }

    /// A name that is too long is cut where its number stays, and no other number is cut in two. It fills the room it has, from
    /// its first letters to its last.
    func testALongNameKeepsItsNumber() {
        for (name, number) in [
            ("DSC_8124.NEF", "8124"), ("IMG_0043.jpg", "0043"), ("0077 Anna und Ben vor der Kirche am Abend.jpg", "0077"),
            ("Hochzeit von Anna und Ben, die Torte_0043.jpg", "0043"), ("20261224_153012_0043.jpg", "0043"),
            ("IMG_0042-bearbeitet_fuer_das_album_version2.jpg", "0042"), ("Trauung vor der grossen Kirche 7.jpg", "7"),
            ("웨딩촬영_본식_신부대기실_0043_보정본_최종_수정.jpg", "0043"), ("Wedding_0043_(c)_Studio_Smith_2026.jpg", "0043"),
            ("👩‍👩‍👧‍👦👩‍👩‍👧‍👦👩‍👩‍👧‍👦👩‍👩‍👧‍👦👩‍👩‍👧‍👦0012👩‍👩‍👧‍👦👩‍👩‍👧‍👦👩‍👩‍👧‍👦.jpg", "0012"), ("صورة العرس الجميل جدا في الحديقة_0043.jpg", "0043"),
            ("صورة العرس الجميل ٠٠٤٣ في الحديقة.jpg", "٠٠٤٣"), ("0043_Anna_and_Ben_85mm_f1.4_ISO1600.jpg", "0043"),
        ] {
            let whole = SheetName(name), caption = CaptionName(whole)
            XCTAssertEqual(self.number(whole), number)
            XCTAssertEqual(caption.cut(to: caption.width * (1 - 1e-12)), caption.text, "rounding cuts it")
            XCTAssertLessThan(caption.least, caption.width + 0.001, name)
            let numbers = SheetName.digits(in: name).map(\.value)
            for step in 0...40 {
                let room = caption.least + (caption.width - caption.least) * CGFloat(step) / 41
                let cut = caption.cut(to: room), width = CaptionName(SheetName(cut)).width
                XCTAssertTrue(cut.contains(number), "\(cut), of \(name) in \(room)")
                XCTAssertTrue(cut.contains("…"), cut)
                XCTAssertTrue(cut.split(separator: "…").allSatisfy { caption.text.contains($0) }, cut)
                XCTAssertTrue(cut.split(separator: "…").flatMap { SheetName.digits(in: $0 + "/") }.allSatisfy { numbers.contains($0.value) },
                              "a part of a number in \(cut), of \(name)")
                // (Arabic letters are wider at the end of a word: such a caption is drawn smaller.)
                XCTAssertLessThan(width, room + (name.hasPrefix("ص") ? 6 : 0.5), cut)
                // (The widest letter here, a family, has 12 points, and there can be one at either end; a date has 46.)
                if step > 5 { XCTAssertGreaterThan(width, room - 48, "\(cut), of \(name) in \(room)") }
            }
        }
        let both = CaptionName(SheetName("Hochzeit von Anna und Ben, die Torte_0043.jpg")), middle = both.cut(to: both.width * 0.6)
        XCTAssertTrue(middle.hasPrefix("Hochz") && middle.hasSuffix("orte_0043.jpg"), middle)
        // One cut where that is enough, in what is shorter.
        let short = CaptionName(SheetName("Trauung 0043-2.jpg")), end = short.cut(to: short.width * 0.9)
        XCTAssertTrue(end.hasPrefix("Trauung 0043"), end)
        // Without a number both ends stay too.
        let caption = CaptionName(SheetName("Hochzeit von Anna und Ben, die Torte.jpg")), cut = caption.cut(to: caption.width / 2)
        XCTAssertTrue(cut.hasPrefix("Hoch") && cut.hasSuffix(".jpg") && cut.contains("…"), cut)
        XCTAssertGreaterThanOrEqual(CaptionName(SheetName(caption.cut(to: caption.least))).width, caption.least / 2)
        XCTAssertEqual(CaptionName(SheetName("a\nb\t1.jpg")).text, "a b 1.jpg", "one line")
    }

    /// On sheets of four by five, plain and beside marks, no two photos of a print have one caption, and each has its number at
    /// the size of the others, whatever else in the names is a number: a year before or after it, a date, a size, a camera, an
    /// ISO value. Nor where it takes two or three numbers to tell them apart: a day and an index, a roll and a frame.
    func testTheCaptionsOfASheetAllDiffer() {
        let speeds = [100, 200, 400, 800, 1600, 3200, 6400, 2000]
        func padded(_ i: Int, _ digits: Int = 4) -> String { String(format: "%0\(digits)d", i) }
        let prints: [(name: (Int) -> String, number: (Int) -> String)] = [
            ({ "\(padded($0)) Anna and Ben Wedding 2026.jpg" }, { padded($0) }),
            ({ "2026 Anna and Ben Wedding Berlin-\($0).jpg" }, { "\($0)" }),
            ({ "\(padded($0, 3))_ceremony_20261224.jpg" }, { padded($0, 3) }),
            ({ "\(padded($0, 3))_ceremony_in_Berlin_2026122\($0 % 2 + 4).jpg" }, { padded($0, 3) }),
            ({ "\(padded($0))_retouched_by_studio_2048px.jpg" }, { padded($0) }),
            ({ "\(padded($0))_FUJIFILM X100V_Anna_Ben.jpg" }, { padded($0) }),
            ({ "\(padded($0))_Anna_and_Ben_85mm_f1.4_ISO\(speeds[$0 % 8]).jpg" }, { padded($0) }),
            ({ "Wedding_\(padded($0))_(c)_Studio_Smith_2026.jpg" }, { padded($0) }),
            ({ "Hochzeit von Anna und Ben, die Torte_\(padded($0)).jpg" }, { padded($0) }),
            ({ "웨딩촬영_본식_신부대기실_\(padded($0))_보정본_최종_2026.jpg".decomposedStringWithCanonicalMapping }, { padded($0) }),
            ({ "20261224_1530\($0)_\(padded($0)).jpg" }, { padded($0) }),
            // (From 11 to 30, ten and ten.)
            ({ "2026-12-\(22 + ($0 - 1) / 10)_Canon EOS R5_\(padded(($0 - 1) % 10 + 1, 3)).jpg" }, { padded(($0 - 1) % 10 + 1, 3) }),
            ({ "2026-12-\(22 + ($0 - 1) / 10)_Canon EOS R6 Mark II_\(padded(($0 - 1) % 10 + 1, 3)).jpg" }, { padded(($0 - 1) % 10 + 1, 3) }),
            ({ "202612\(22 + ($0 - 1) / 10)_Anna_and_Ben_Berlin_\(padded(($0 - 1) % 10 + 1, 3)).jpg" }, { padded(($0 - 1) % 10 + 1, 3) }),
            ({ "Wedding Anna and Ben roll \(padded(($0 - 1) / 10, 3)) frame \(padded(($0 - 1) % 10 + 1, 3)).jpg" },
             { padded(($0 - 1) % 10 + 1, 3) }),
            ({ "Klasse \(($0 - 1) / 10)b Kind \(padded(($0 - 1) % 10 + 1, 2)) Portrait 2026.jpg" }, { padded(($0 - 1) % 10 + 1, 2) }),
            ({ "Auftrag \($0 < 16 ? 1004 : 989 + $0) Familie Schneider Bild \($0 < 16 ? $0 - 10 : 1).jpg" },
             { "\($0 < 16 ? 1004 : 989 + $0)" }),
            ({ "Hochzeit_Anna_und_Ben_\(padded($0 / 4))-\($0 % 4 + 1).jpg" }, { padded($0 / 4) }),
            ({ "Day \($0 % 2 + 1) Card \($0 / 2 % 2 + 1) Anna and Ben Berlin_\(padded($0 / 4)).jpg" }, { padded($0 / 4) }),
        ]
        let marks = CullMarks(pick: true, rating: 3, labels: ColorLabels(color: "red")!)
        for (name, number) in prints {
            let names = SheetName.names(of: (11..<31).map(name))
            XCTAssertEqual(names.map { self.number($0) }, (11..<31).map(number))
            for area in [CGSize(width: 559, height: 806), CGSize(width: 576, height: 756)] {  // A4 and Letter
                for marks in [nil, marks] {
                    let layout = sheet(4, 5, names: true, marks: marks != nil)
                    let place = layout.place(CGSize(width: 3, height: 2), in: layout.cell(0, in: CGRect(origin: .zero, size: area)).size)
                    let captions = names.map {
                        layout.caption(of: SheetPhoto(url: URL(fileURLWithPath: "/a.jpg"), name: $0, marks: marks ?? CullMarks()),
                                       in: place)
                    }
                    XCTAssertEqual(Set(captions.map(\.name)).count, 20, "\(captions.map(\.name))")
                    for (caption, i) in zip(captions, 11...) {
                        XCTAssertTrue(caption.name.contains(number(i)), caption.name)
                        XCTAssertEqual(caption.size, place.font / 9, accuracy: 1e-6, "smaller: \(caption.name)")
                    }
                }
            }
        }
    }

    /// Among other photos: some of a camera, a photo in several versions, a second year.
    func testTheNumberTellsThePhotosOfAPrintApart() {
        func numbers(_ names: [String]) -> [String?] { SheetName.names(of: names).map(number) }
        let camera = (0..<9).map { "DSC_81\($0 + 20).NEF" }
        XCTAssertEqual(numbers(camera + ["0011 Anna 2026.jpg", "DSC_8121-2.NEF", "DSC_8121-3.NEF", "none.jpg"]).suffix(5),
                       ["8128", "0011", "8121", "8121", nil])
        XCTAssertEqual(numbers((11..<31).map { "202\($0 % 2 + 5) Berlin-\($0).jpg" }), (11..<31).map { "\($0)" })
        XCTAssertEqual(numbers(["2026 Anna-1.jpg", "2026 Anna-2.jpg"]), ["1", "2"])
        XCTAssertEqual(numbers(["DSC_8121-2.NEF"]), ["8121"])
        XCTAssertEqual(numbers(["20261224_153012_DSC08124.jpg", "20261224_153013_DSC08125.jpg"]), ["08124", "08125"])
        XCTAssertEqual(numbers(["IMG_2043-2.jpg"]), ["2043"], "no year")
        XCTAssertEqual(numbers(["Wedding_2026.jpg", "", ".jpg"]), ["2026", nil, nil])
        XCTAssertEqual(numbers([]), [])
        func all(_ names: [String]) -> [[Int]] { SheetName.names(of: names).map(\.numbers) }
        XCTAssertEqual(all(["IMG_0012.jpg", "IMG_0012-2.jpg", "IMG_0012-3.jpg", "IMG_0013-2.jpg"]), [[0], [0, 1], [0, 1], [0]],
                       "a second one where the first is another's too, no other")
        XCTAssertEqual(all(["Anna 2026 Canon 0008.jpg", "Anna 2026 Nikon 0008.jpg", "Anna 2026 Nikon 0009.jpg"]), [[1], [1], [1]])
        XCTAssertEqual(CaptionName(SheetName("a\u{11F50}\u{301}.jpg")).text, "a\u{1F54}.jpg", "composed it has no digit")
    }

    /// Photos of one name are called by what tells their folders apart, of which a cut keeps enough too.
    func testPhotosOfOneNameHaveTheirFolders() {
        for (folders, labels) in [
            (["/Pictures/Card A", "/Pictures/Card B"], ["Card A", "Card B"]),
            (["/Volumes/A/DCIM/100CANON", "/Volumes/B/DCIM/100CANON"], ["A", "B"]),
            (["/Wedding/Ceremony/100CANON", "/Wedding/Party/100CANON"], ["Ceremony", "Party"]),
            (["/Wedding/Ceremony/Card 1", "/Wedding/Ceremony/Card 2", "/Wedding/Party/Card 1"],
             ["Ceremony/Card 1", "Ceremony/Card 2", "Party/Card 1"]),
            (["/Wedding", "/Wedding/Wedding"], ["Wedding", "Wedding/Wedding"]),
            (["/Wedding/Ceremony at the old church of the village", "/Wedding/Ceremony at the old lake of the village"],
             ["Ceremony at the old church of the village", "Ceremony at the old lake of the village"]),
            (["/Cards/Card of the camera 100", "/Cards/Card of the camera 101"], ["Card of the camera 100", "Card of the camera 101"]),
        ] {
            for file in ["IMG_0001.jpg", "Hochzeit von Anna und Ben, die Torte_0001.jpg"] {
                let paths = folders.map { $0 + "/" + file }
                let names = SheetName.names(of: paths.map { _ in file } + ["IMG_0002.jpg"]) { (paths + ["/Wedding/IMG_0002.jpg"])[$0] }
                XCTAssertEqual(names.map(\.text), labels.map { $0 + " › " + file } + ["IMG_0002.jpg"])
                for (columns, rows) in [(4, 5), (12, 12)] {
                    let layout = sheet(columns, rows, names: true)
                    let place = layout.place(CGSize(width: 3, height: 2), in: layout.cell(0, in: CGRect(origin: .zero, size: a4)).size)
                    let captions = names.map { layout.caption(of: SheetPhoto(url: URL(fileURLWithPath: "/a.jpg"), name: $0), in: place) }
                    XCTAssertEqual(Set(captions.map(\.name)).count, names.count, "\(captions.map(\.name))")
                    XCTAssertTrue(captions.dropLast().allSatisfy { $0.name.contains("0001") }, "\(captions)")
                    if columns == 4 {
                        XCTAssertTrue(captions.allSatisfy { $0.size == place.font / 9 }, "smaller: \(captions.map(\.name))")
                    }
                }
            }
        }
        XCTAssertEqual(SheetName.names(of: ["a.jpg", "a.jpg"]).map(\.text), ["a.jpg", "a.jpg"], "of one folder")
    }

    func testTheMarksOfACaption() {
        func text(_ marks: CullMarks, afterAName: Bool = true) -> String {
            SheetLayout.runs(of: marks, afterAName: afterAName).map(\.text).joined()
        }
        let labels = ColorLabels(color: "gray")!.union(ColorLabels(color: "red")!)
        XCTAssertEqual(text(CullMarks()), "")
        XCTAssertEqual(text(CullMarks(pick: true, rating: 3, labels: labels)), "  ★3  ⚑  ●●")
        XCTAssertEqual(text(CullMarks(pick: true, rating: 3, labels: labels), afterAName: false), "★3  ⚑  ●●")
        XCTAssertEqual(text(CullMarks(reject: true, fileRating: 5)), "  ★5  ✗", "the rating the file itself carries")
        XCTAssertEqual(text(CullMarks(labels: labels), afterAName: false), "●●")
        let colours = SheetLayout.runs(of: CullMarks(labels: labels), afterAName: true).suffix(2).map(\.color)
        XCTAssertEqual(colours, [CGColor(srgbRed: 1, green: 66 / 255, blue: 69 / 255, alpha: 1),
                                 CGColor(srgbRed: 152 / 255, green: 152 / 255, blue: 157 / 255, alpha: 1)], "in Finder's order")
    }

    /// The pixels of a page of 150 × 150 points, 3 pixels each, with a photo without its picture in `cell`: rows from the top, each
    /// pixel as red, green and blue from its lowest byte on.
    private func page(_ layout: SheetLayout, _ name: String, _ marks: CullMarks = CullMarks(), in cell: CGRect) throws -> [UInt32] {
        let context = try XCTUnwrap(CGContext(data: nil, width: 450, height: 450, bitsPerComponent: 8, bytesPerRow: 1800,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 450, height: 450))
        context.scaleBy(x: 3, y: 3)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)  // as one left behind
        layout.draw(SheetPhoto(url: URL(fileURLWithPath: "/a.jpg"), name: SheetName(name), marks: marks), nil, in: cell, into: context)
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt32.self)
        return UnsafeBufferPointer(start: pixels, count: 450 * 450).map { $0 & 0xFF_FFFF }
    }

    /// The caption is in its cell, right below the photo and in its middle, however long the name and however many the marks,
    /// which are all there; turned, it is at the photo's side.
    func testACaptionStaysInItsCellWhenTurned() throws {
        let all = Action.labels.compactMap(ColorLabels.init(color:)).reduce(ColorLabels()) { $0.union($1) }
        let full = CullMarks(pick: true, reject: true, rating: 5, labels: all)
        for (size, turns) in [(CGSize(width: 128, height: 142), false), (CGSize(width: 128, height: 142), true),
                              (CGSize(width: 60, height: 40), false), (CGSize(width: 40, height: 60), true)] {
            let cell = CGRect(x: 10, y: 4, width: size.width, height: size.height)
            for (name, marks) in [("DSC_8124.NEF", CullMarks()), ("صورة العرس الجميل ٠٠٤٣ في الحديقة.jpg", CullMarks()), ("Hochzeit von Anna und Ben, die Torte_0043.jpg", CullMarks()),
                                  ("Hochzeit von Anna und Ben, die Torte_0043.jpg", full), ("DSC_8124.NEF", full)] {
                let layout = sheet(2, 2, names: true, marks: true, turns: turns), what = "\(name) in \(size), turns \(turns)"
                let place = layout.place(CGSize(width: 3, height: 2), in: size), page = try page(layout, name, marks, in: cell)
                XCTAssertEqual(place.isTurned, turns)
                // Letters and dots are darker than the photo's grey box in one colour at least.
                var (left, right, top, bottom) = (450, -1, 450, -1)
                for (p, pixel) in page.enumerated() where min(pixel & 0xFF, pixel >> 8 & 0xFF, pixel >> 16) < 200 {
                    (left, right) = (min(left, p % 450), max(right, p % 450))
                    (top, bottom) = (min(top, p / 450), max(bottom, p / 450))
                }
                let caption = CGRect(x: CGFloat(left) / 3, y: CGFloat(449 - bottom) / 3, width: CGFloat(right + 1 - left) / 3,
                                     height: CGFloat(bottom + 1 - top) / 3)
                XCTAssertTrue(cell.insetBy(dx: -0.5, dy: -0.5).contains(caption), "\(caption) is not in \(cell): \(what)")
                // (Turned, down is right.)
                let below = turns ? caption.minX - cell.midX : cell.midY - caption.maxY
                XCTAssertGreaterThan(below, -place.picture.minY, what)
                XCTAssertLessThan(below, -place.picture.minY + place.font, "far from its photo: \(what)")
                XCTAssertEqual(turns ? caption.midY : caption.midX, turns ? cell.midY : cell.midX, accuracy: 1.5, what)
                guard marks == full else { continue }
                let colours = Set(page)
                for (label, color) in ColorLabels.paint {
                    let rgb = (color.components ?? []).prefix(3).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32(($1 * 255).rounded()) }
                    XCTAssertTrue(colours.contains(rgb), "no label \(label) in \(what)")
                }
            }
        }
    }

    /// Finder's decomposed Hangul names and composed ones are one text in a PDF, and look the same.
    func testAHangulNameIsDrawnTheSameInBothForms() throws {
        let name = "웨딩_0043.jpg", cell = CGRect(x: 10, y: 4, width: 128, height: 142), layout = sheet(4, 5, names: true)
        let apart = name.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(apart.utf16), Array(name.utf16))
        XCTAssertEqual(Array(CaptionName(SheetName(apart)).text.utf16), Array(name.utf16))
        XCTAssertEqual(try page(layout, apart, in: cell), try page(layout, name, in: cell))
    }

    // MARK: The layout remembered

    /// A print starts as the last one did; without one, or with what no print can have left, one photo is alone on its page and
    /// several are four by five with their names.
    func testADamagedRememberedLayoutIsTheFirstOne() throws {
        let first = [false: SheetLayout(), true: sheet(4, 5, names: true)]
        for several in [false, true] {
            XCTAssertEqual(SheetLayout(remembered: nil, several: several), first[several])
            var damaged = [Data(), Data("no JSON".utf8), Data("{\"columns\":4,\"rows\":5}".utf8)]
            for (columns, rows) in [(0, 5), (4, 0), (13, 1), (1, 13), (-1, -1), (Int.max, Int.max)] {
                damaged.append(try JSONEncoder().encode(sheet(columns, rows, marks: true)))
            }
            // (One photo has its page to itself, and turns that instead: the panel could not undo either.)
            if !several { damaged += [try JSONEncoder().encode(sheet(2, 1)), try JSONEncoder().encode(sheet(1, 1, turns: true))] }
            for data in damaged {
                XCTAssertEqual(SheetLayout(remembered: data, several: several), first[several], String(decoding: data, as: UTF8.self))
            }
            let last = sheet(several ? 12 : 1, several ? 3 : 1, marks: true, crops: true, turns: several)
            XCTAssertEqual(SheetLayout(remembered: try JSONEncoder().encode(last), several: several), last)
        }
    }

    // MARK: A page

    /// Without its picture a photo is a grey box of 3:2; a picture is cut at its cell's edge, and lies on its left side when it
    /// is turned.
    func testAPageIsDrawn() throws {
        /// A page of 60 × 90 points, 1 pixel each, white.
        func page(_ layout: SheetLayout, _ picture: CGImage?, in cell: CGRect) throws -> (Int, Int) -> [UInt8] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 90, bitsPerComponent: 8, bytesPerRow: 240,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 90))
            layout.draw(SheetPhoto(url: URL(fileURLWithPath: "/a.jpg"), name: SheetName("a.jpg")), picture, in: cell, into: context)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            let pixels = Array(UnsafeBufferPointer(start: bytes, count: 240 * 90))
            return { x, y in Array(pixels[(y * 240 + x * 4)..<(y * 240 + x * 4 + 3)]) }  // y down
        }
        let white: [UInt8] = [255, 255, 255]
        let grey = try page(layout(), nil, in: CGRect(x: 0, y: 0, width: 60, height: 90))
        XCTAssertEqual(grey(30, 45), [235, 235, 235], "0.9 of Core Graphics' gray")
        XCTAssertEqual(grey(30, 20), white)
        XCTAssertEqual(grey(30, 70), white)
        // Left half red, right half blue.
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 150, height: 200))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 150, y: 0, width: 150, height: 200))
        let picture = try XCTUnwrap(context.makeImage())
        let cell = CGRect(x: 0, y: 0, width: 60, height: 60)  // the lower part of the page
        let cropped = try page(layout(crops: true), picture, in: cell)
        XCTAssertEqual(cropped(1, 60), [255, 0, 0])
        XCTAssertEqual(cropped(58, 60), [0, 0, 255])
        XCTAssertEqual(cropped(30, 28), white, "past the cell")
        let middle = try page(layout(crops: true), picture, in: CGRect(x: 15, y: 30, width: 30, height: 30))
        XCTAssertEqual([10, 16, 43, 50].map { middle($0, 45) }, [white, [255, 0, 0], [0, 0, 255], white], "over the next cell")
        // What is cut off is not in the picture, which is drawn as before.
        XCTAssertTrue(layout().cut(picture, to: cell.size) === picture)
        for (turns, shape) in [(false, [134, 200]), (true, [300, 200])] {
            let layout = layout(crops: true, turns: turns), size = CGSize(width: 60, height: 90)
            let cut = layout.cut(picture, to: size), page = try page(layout, cut, in: CGRect(origin: .zero, size: size))
            XCTAssertEqual([cut.width, cut.height], shape, "turns \(turns)")
            XCTAssertEqual(turns ? page(30, 88) : page(1, 45), [255, 0, 0], "turns \(turns)")
            XCTAssertEqual(turns ? page(30, 2) : page(58, 45), [0, 0, 255], "turns \(turns)")
        }
        let turned = try page(layout(turns: true), picture, in: CGRect(x: 0, y: 0, width: 60, height: 90))
        XCTAssertEqual(turned(30, 88), [255, 0, 0], "its left side is at the bottom")
        XCTAssertEqual(turned(30, 2), [0, 0, 255])
    }
}

extension SheetName {
    /// The name of a photo printed alone.
    init(_ file: String) { self = SheetName.names(of: [file])[0] }

    /// All of the caption's text: `IMG_0043.jpg`, or `Card B › IMG_0043.jpg`.
    var text: String { CaptionName(self).text }
}
