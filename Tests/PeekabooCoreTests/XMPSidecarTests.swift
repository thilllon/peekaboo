import CoreServices
import ImageIO
import XCTest
@testable import PeekabooCore

/// `[rating] xmp` (#108) in the core: a camera RAW's XMP sidecar read and written (`XMPSidecar`), the rating a file
/// carries in the marks, counts and filters (`CullMarks.fileRating`), the folder-wide read of the sidecars, the ratings
/// the metadata sweep hands over, and the watchers that leave the app's own sidecar writes alone.
final class XMPSidecarTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("peekaboo-xmp-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func make(_ name: String, _ contents: String = "RAW") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// A sidecar as Lightroom Classic writes it: attributes, a sequence, a structure, a bag.
    private static let lightroom = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0-c000 1.000000">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
           xmp:Rating="2"
           xmp:Label="Blue"
           crs:Version="16.2"
           crs:Exposure2012="+0.35">
           <crs:ToneCurvePV2012>
            <rdf:Seq>
             <rdf:li>0, 0</rdf:li>
             <rdf:li>255, 255</rdf:li>
            </rdf:Seq>
           </crs:ToneCurvePV2012>
           <crs:Look>
            <rdf:Description crs:Name="Adobe Color" crs:Amount="1"/>
           </crs:Look>
           <dc:subject>
            <rdf:Bag>
             <rdf:li>wedding</rdf:li>
            </rdf:Bag>
           </dc:subject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    private func metadata(_ url: URL) throws -> CGImageMetadata {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(CGImageMetadataCreateFromXMPData(data as CFData), "\(url.lastPathComponent) is no XMP")
    }

    private func value(_ metadata: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?
    }

    // MARK: Reading

    func testOnlyProprietaryRAWsTakeASidecarNamedByTheirStem() {
        for name in ["IMG_0001.CR3", "a.nef", "b.ARW", "c.raf", "d.orf", "e.rw2"] {
            XCTAssertTrue(XMPSidecar.takesSidecar(URL(fileURLWithPath: "/p/\(name)")), name)
        }
        for name in ["a.dng", "b.jpg", "c.heic", "d.png", "e.xmp"] {
            XCTAssertFalse(XMPSidecar.takesSidecar(URL(fileURLWithPath: "/p/\(name)")), name)
        }
        XCTAssertEqual(XMPSidecar.url(for: URL(fileURLWithPath: "/p/IMG_0001.CR3")).path, "/p/IMG_0001.xmp")
    }

    func testTheRatingIsReadAsAnAttributeOrAnElement() {
        func rating(_ text: String) -> Int? { XMPSidecar.rating(in: Data(text.utf8)) }
        XCTAssertEqual(rating(Self.lightroom), 2)
        XCTAssertEqual(rating("<rdf:Description xmp:Rating = '4' xmp:Label=\"Red\"/>"), 4)
        XCTAssertEqual(rating("<xmp:Rating>5</xmp:Rating>"), 5)
        XCTAssertEqual(rating("<x xap:Rating=\"3\"/>"), 3, "the namespace's old prefix")
        XCTAssertEqual(rating("<x xmp:Rating=\"-1\"/>"), 0, "rejected (Bridge): no stars")
        XCTAssertEqual(rating("<x xmp:Rating=\"0\"/>"), 0)
        XCTAssertNil(rating("<x xmp:RatingPercent=\"60\" MicrosoftPhoto:Rating=\"60\" myxmp:Rating=\"2\"/>"))
        XCTAssertNil(rating("<x xmp:Label=\"Red\"/>"))
        XCTAssertNil(rating(""))
        XCTAssertNil(rating("xmp:Rating"), "cut short")
    }

    func testAPhotoWithoutASidecarHasNoRating() throws {
        let raw = try make("a.nef")
        XCTAssertNil(XMPSidecar.rating(for: raw))
        try Data(Self.lightroom.utf8).write(to: XMPSidecar.url(for: raw))
        XCTAssertEqual(XMPSidecar.rating(for: raw), 2)
    }

    // MARK: Writing

    func testAWriteChangesOnlyWhatItSetsAndKeepsTheRest() throws {
        let raw = try make("IMG_0001.CR3")
        let sidecar = XMPSidecar.url(for: raw)
        try Data(Self.lightroom.utf8).write(to: sidecar)
        let first = try XMPSidecar.write(XMPSidecar.Edit(rating: 4, pick: .some(1)), for: raw)
        XCTAssertFalse(first.created)
        XCTAssertEqual(first.rating, 4)
        XCTAssertEqual(first.replaced, XMPSidecar.Edit(rating: 2, pick: .some(nil)), "what Lightroom had, for the undo")
        var xmp = try metadata(sidecar)
        XCTAssertEqual(value(xmp, "xmp:Rating"), "4")
        XCTAssertEqual(value(xmp, "xmpDM:pick"), "1")
        XCTAssertEqual(value(xmp, "xmp:Label"), "Blue", "the label was not set: Lightroom's stays")
        XCTAssertEqual(value(xmp, "crs:Exposure2012"), "+0.35", "the develop settings stay")
        XCTAssertEqual(value(xmp, "crs:Look.crs:Name"), "Adobe Color")
        XCTAssertEqual(value(xmp, "dc:subject[0]"), "wedding")
        XCTAssertEqual(value(xmp, "crs:ToneCurvePV2012[1]"), "255, 255")
        XCTAssertEqual(XMPSidecar.rating(for: raw), 4, "the byte scan reads what ImageIO writes")

        try XMPSidecar.write(XMPSidecar.Edit(rating: 0, label: .some(nil), pick: .some(nil)), for: raw)
        xmp = try metadata(sidecar)
        XCTAssertEqual(value(xmp, "xmp:Rating"), "0")
        XCTAssertNil(value(xmp, "xmp:Label"))
        XCTAssertNil(value(xmp, "xmpDM:pick"))
        XCTAssertEqual(value(xmp, "crs:Exposure2012"), "+0.35")
        let names = try fm.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertEqual(names, ["IMG_0001.CR3", "IMG_0001.xmp"], "no temporary file left")
        XCTAssertEqual(try String(contentsOf: raw, encoding: .utf8), "RAW", "the RAW itself is never written")
    }

    func testAWriteMakesTheSidecarWhenThereIsNone() throws {
        let raw = try make("b.nef")
        let written = try XMPSidecar.write(XMPSidecar.Edit(rating: 3, label: .some("Red"), pick: .some(-1)), for: raw)
        XCTAssertEqual(written.sidecar, XMPSidecar.url(for: raw))
        XCTAssertTrue(written.created)
        XCTAssertEqual(written.replaced, XMPSidecar.Edit(rating: 0, label: .some(nil), pick: .some(nil)))
        let xmp = try metadata(written.sidecar)
        XCTAssertEqual(value(xmp, "xmp:Rating"), "3")
        XCTAssertEqual(value(xmp, "xmp:Label"), "Red")
        XCTAssertEqual(value(xmp, "xmpDM:pick"), "-1")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), ["b.nef", "b.xmp"], "no temporary file left")
    }

    /// A sidecar made for a label or a flag alone holds a rating too, the photo's own (0 for none): Lightroom reads the
    /// sidecar instead of the RAW.
    func testASidecarMadeForALabelHoldsThePhotosOwnRating() throws {
        let raw = try make("e.nef")
        let written = try XMPSidecar.write(XMPSidecar.Edit(label: .some("Green")), for: raw)
        XCTAssertTrue(written.created)
        XCTAssertEqual(written.rating, 0)
        XCTAssertEqual(value(try metadata(written.sidecar), "xmp:Rating"), "0")
        XCTAssertEqual(written.replaced, XMPSidecar.Edit(rating: 0, label: .some(nil)))
        // A RAW the camera rated: its rating (ImageIO reads a JPEG under a RAW's name by its bytes).
        let rated = root.appendingPathComponent("f.nef")
        try Self.jpeg(rating: 4).write(to: rated)
        guard CaptureMetadata.read(rated)?.rating == 4 else { throw XCTSkip("ImageIO does not read this stand-in's rating") }
        let seeded = try XMPSidecar.write(XMPSidecar.Edit(pick: .some(1)), for: rated)
        XCTAssertEqual(seeded.rating, 4)
        XCTAssertEqual(value(try metadata(seeded.sidecar), "xmp:Rating"), "4")
        XCTAssertEqual(XMPSidecar.rating(for: rated), 4)
    }

    /// A small JPEG the camera rated `rating`.
    private static func jpeg(rating: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCStarRating: rating],
        ] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// Writing back what a write replaced undoes it: Lightroom's rating, label and flag return, what it lacked goes.
    func testWritingBackWhatAWriteReplacedUndoesIt() throws {
        let raw = try make("g.nef")
        let sidecar = XMPSidecar.url(for: raw)
        try Data(Self.lightroom.utf8).write(to: sidecar)
        let written = try XMPSidecar.write(XMPSidecar.Edit(rating: 5, label: .some("Red"), pick: .some(-1)), for: raw)
        XCTAssertEqual(written.replaced, XMPSidecar.Edit(rating: 2, label: .some("Blue"), pick: .some(nil)))
        let undone = try XMPSidecar.write(written.replaced, for: raw)
        XCTAssertEqual(undone.rating, 2)
        let xmp = try metadata(sidecar)
        XCTAssertEqual(value(xmp, "xmp:Rating"), "2")
        XCTAssertEqual(value(xmp, "xmp:Label"), "Blue")
        XCTAssertNil(value(xmp, "xmpDM:pick"))
        XCTAssertEqual(value(xmp, "crs:Exposure2012"), "+0.35")
        // A sidecar without a rating gets none back.
        try Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\" xmp:Label=\"Red\"/></rdf:RDF></x:xmpmeta>".utf8).write(to: sidecar)
        let rated = try XMPSidecar.write(XMPSidecar.Edit(rating: 3), for: raw)
        XCTAssertEqual(rated.replaced, XMPSidecar.Edit(rating: .some(nil)))
        XCTAssertNil(try XMPSidecar.write(rated.replaced, for: raw).rating)
        XCTAssertNil(XMPSidecar.rating(for: raw))
    }

    /// A RAW+JPEG pair, shown as its JPEG, takes its RAW's sidecar; a JPEG alone and a DNG pair take none.
    func testAPairTakesItsRAWsSidecar() {
        let folder = URL(fileURLWithPath: "/p")
        func file(_ name: String, _ companions: [String] = []) -> ImageFile {
            ImageFile(url: folder.appendingPathComponent(name), name: name, byteSize: 1, modified: 1, fileID: 1,
                      companions: companions)
        }
        XCTAssertEqual(XMPSidecar.subject(of: file("IMG_1.JPG", ["IMG_1.NEF", "IMG_1.xmp"]))?.lastPathComponent, "IMG_1.NEF")
        XCTAssertEqual(XMPSidecar.subject(of: file("IMG_2.CR3"))?.lastPathComponent, "IMG_2.CR3")
        XCTAssertNil(XMPSidecar.subject(of: file("IMG_3.JPG")))
        XCTAssertNil(XMPSidecar.subject(of: file("IMG_4.JPG", ["IMG_4.DNG"])))
    }

    func testASidecarThatIsNoXMPIsLeftAsItIs() throws {
        let raw = try make("c.nef")
        let sidecar = XMPSidecar.url(for: raw)
        try Data("not xmp at all <<<".utf8).write(to: sidecar)
        XCTAssertThrowsError(try XMPSidecar.write(XMPSidecar.Edit(rating: 5), for: raw))
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), "not xmp at all <<<")
        // A symbolic link is not followed either.
        let other = try make("d.nef")
        try fm.createSymbolicLink(at: XMPSidecar.url(for: other), withDestinationURL: sidecar)
        XCTAssertThrowsError(try XMPSidecar.write(XMPSidecar.Edit(rating: 5), for: other))
        XCTAssertNil(XMPSidecar.rating(for: other))
    }

    /// A RAW renamed or moved before the write's turn (#125) gets no sidecar under its old name.
    func testARAWThatIsGoneGetsNoSidecar() throws {
        let raw = try make("e.nef")
        try fm.removeItem(at: raw)
        XCTAssertThrowsError(try XMPSidecar.write(XMPSidecar.Edit(rating: 5), for: raw)) {
            XCTAssertEqual("\($0)", "Cannot write e.xmp: e.nef is no longer there")
        }
        XCTAssertFalse(fm.fileExists(atPath: XMPSidecar.url(for: raw).path))
    }

    /// An action writes what changed in the tags, and its own property whether it changed or not.
    func testAnEditIsWhatTheTagsChangedPlusTheActionsOwnProperty() {
        let before = FileOperations.Tags(names: ["★★", "Blue"], label: 4, colors: ["Blue": 4])
        var after = FileOperations.flag("pick", in: before)
        XCTAssertEqual(XMPSidecar.Edit(from: before, to: after, star: "★"), XMPSidecar.Edit(pick: .some(1)))
        XCTAssertEqual(XMPSidecar.Edit(from: before, to: after, star: "★", setting: .rating),
                       XMPSidecar.Edit(rating: 2, pick: .some(1)))
        after = FileOperations.label("red", in: before)
        XCTAssertEqual(XMPSidecar.Edit(from: before, to: after, star: "★"), XMPSidecar.Edit(label: .some("Red")))
        after = FileOperations.label("none", in: before)
        XCTAssertEqual(XMPSidecar.Edit(from: before, to: after, star: "★"), XMPSidecar.Edit(label: .some(nil)))
        after = FileOperations.rating(0, star: "★", in: before)
        XCTAssertEqual(XMPSidecar.Edit(from: before, to: after, star: "★"), XMPSidecar.Edit(rating: 0))
        XCTAssertTrue(XMPSidecar.Edit(from: before, to: before, star: "★").isEmpty)
        let rejected = FileOperations.flag("reject", in: before)
        XCTAssertEqual(XMPSidecar.Edit(from: rejected, to: before, star: "★"), XMPSidecar.Edit(pick: .some(nil)),
                       "the undo of a reject")
    }

    // MARK: Marks

    /// The Finder tag's rating wins; without one the file's own counts and filters like it.
    func testTheFilesOwnRatingCountsAndFiltersUnlessATagRatingWins() {
        var set = PickSet()
        let a = URL(fileURLWithPath: "/p/a.nef"), b = URL(fileURLWithPath: "/p/b.jpg"), c = URL(fileURLWithPath: "/p/c.jpg")
        set.set(a, marks: CullMarks(fileRating: 4, fromSidecar: true))
        set.set(b, marks: CullMarks(rating: 2, fileRating: 5))
        set.set(c, marks: CullMarks(fileRating: 3))
        XCTAssertEqual(set.ratedCount(atLeast: 3), 2, "a's 4 and c's 3; b's tag says 2")
        XCTAssertEqual(set.ratedCount(atLeast: 1), 3)
        XCTAssertTrue(BrowseFilter(rating: .atLeast(4)).matches(set.marks(of: a)))
        XCTAssertFalse(BrowseFilter(rating: .atLeast(4)).matches(set.marks(of: b)))
        XCTAssertFalse(BrowseFilter(rating: .unrated).matches(set.marks(of: c)))
        // The tag cleared: the file's own rating counts again.
        set.set(b, marks: CullMarks(fileRating: 5))
        XCTAssertEqual(set.ratedCount(atLeast: 5), 1)
        set.set(b, marks: CullMarks())
        XCTAssertEqual(set.ratedCount(atLeast: 1), 2)
        XCTAssertEqual(MemoryLayout<CullMarks>.size, 16)
    }

    func testTagMarksKeepTheFilesOwnRatingUnlessASidecarWasWritten() {
        let known = CullMarks(rating: 1, fileRating: 3)
        XCTAssertEqual(CullMarks(pick: true).keepingFileRating(of: known), CullMarks(pick: true, fileRating: 3))
        let written = CullMarks(rating: 0).sidecarSays(XMPSidecar.Edit(rating: 0))
        XCTAssertEqual(written, CullMarks(fromSidecar: true))
        XCTAssertEqual(written.keepingFileRating(of: known), written, "the sidecar now says 0")
        XCTAssertEqual(CullMarks(pick: true).sidecarSays(XMPSidecar.Edit(pick: .some(1))), CullMarks(pick: true),
                       "a flag alone says nothing of the rating")
    }

    /// A photo that leaves the set while the folder's read runs, which had met it, leaves no rating behind (#266): it is no
    /// photo whose tags were cleared, which keeps the file's own.
    func testAPhotoThatLeavesDuringAReadLeavesNoRating() {
        let files = ["a", "b"].map {
            ImageFile(url: URL(fileURLWithPath: "/p/\($0).nef"), name: "\($0).nef", byteSize: 1, modified: 1, fileID: 1)
        }
        let rated = CullMarks(fileRating: 4, fromSidecar: true)
        var set = PickSet(), found = PickSet()
        for file in files {
            set.set(file, marks: rated)
            found.set(file, marks: rated)
        }
        set.beginRead()
        set.set(files[0], marks: CullMarks())
        set.remove(files[1])
        XCTAssertEqual(set.ratedCount(atLeast: 1), 0)
        set.finishRead(PicksRead(marks: found, listing: files, read: 2))
        XCTAssertEqual(files.map { set.marks(of: $0) }, [rated, CullMarks()])
        XCTAssertEqual(set.ratedCount(atLeast: 1), 1)
    }

    /// A tag read for one file that lands while the folder's read runs keeps its tags, and takes the file's own rating
    /// from the folder's read.
    func testAChangeDuringAReadKeepsTheRatingTheReadFoundInTheFile() {
        let a = URL(fileURLWithPath: "/p/a.nef"), b = URL(fileURLWithPath: "/p/b.nef")
        var set = PickSet()
        set.beginRead()
        set.set(a, marks: CullMarks(pick: true))
        set.set(b, marks: CullMarks(rating: 1).sidecarSays(XMPSidecar.Edit(rating: 1)))
        var found = PickSet()
        found.set(a, marks: CullMarks(fileRating: 4, fromSidecar: true))
        found.set(b, marks: CullMarks(fileRating: 5, fromSidecar: true))
        set.finishRead(PicksRead(marks: found, listing: [], read: 2))
        XCTAssertEqual(set.marks(of: a), CullMarks(pick: true, fileRating: 4, fromSidecar: true))
        XCTAssertEqual(set.marks(of: b), CullMarks(rating: 1, fileRating: 1, fromSidecar: true), "the write is newer")
        XCTAssertEqual(set.ratedCount(atLeast: 4), 1)
    }

    /// A read that replaces the marks (copying the filtered photos) keeps the ratings the sweep found in the files, but
    /// where a sidecar has one.
    func testAReadTakesTheFileRatingsTheViewerKnows() {
        let a = URL(fileURLWithPath: "/p/a.jpg"), b = URL(fileURLWithPath: "/p/b.nef"), c = URL(fileURLWithPath: "/p/c.jpg")
        var known = PickSet()
        known.set(a, marks: CullMarks(fileRating: 4))
        known.set(b, marks: CullMarks(fileRating: 5))
        known.set(c, marks: CullMarks(fileRating: 3, fromSidecar: true))
        var read = PickSet()
        read.set(a, marks: CullMarks(pick: true))
        read.set(b, marks: CullMarks(fileRating: 1, fromSidecar: true))
        read.takeFileRatings(from: known)
        XCTAssertEqual(read.marks(of: a), CullMarks(pick: true, fileRating: 4))
        XCTAssertEqual(read.marks(of: b), CullMarks(fileRating: 1, fromSidecar: true), "the sidecar's, read now")
        XCTAssertEqual(read.marks(of: c), CullMarks(), "a sidecar's rating is the read's to find")
        XCTAssertEqual(read.ratedCount(atLeast: 3), 1)
    }

    /// The folder-wide read takes a pair's rating from its RAW's sidecar.
    func testTheFolderWideReadTakesAPairsSidecar() throws {
        let jpeg = try make("IMG_7.JPG", "jpeg")
        _ = try make("IMG_7.NEF")
        try Data("<x xmp:Rating=\"3\"/>".utf8).write(to: root.appendingPathComponent("IMG_7.xmp"))
        let pair = FileOperations.imageFile(at: jpeg).with(companions: ["IMG_7.NEF", "IMG_7.xmp"])
        XCTAssertEqual(FileOperations.readPicks(of: [pair], sidecars: true).marks.marks(of: pair),
                       CullMarks(fileRating: 3, fromSidecar: true))
    }

    /// The folder-wide read takes the RAWs' sidecar ratings with the setting, and only then.
    func testTheFolderWideReadTakesTheSidecarsRatings() throws {
        let raws = try ["a.nef", "b.nef", "c.nef", "d.dng"].map { try make($0) }
        try Data(Self.lightroom.utf8).write(to: XMPSidecar.url(for: raws[0]))
        try Data("<x xmp:Rating=\"5\"/>".utf8).write(to: XMPSidecar.url(for: raws[1]))
        try Data("<x xmp:Rating=\"4\"/>".utf8).write(to: XMPSidecar.url(for: raws[3]))  // a DNG's: not its own
        let files = raws.map(FileOperations.imageFile(at:))
        let off = FileOperations.readPicks(of: files)
        XCTAssertEqual(off.marks.ratedCount(atLeast: 1), 0)
        let on = FileOperations.readPicks(of: files, sidecars: true)
        XCTAssertEqual(on.marks.marks(of: files[0]), CullMarks(fileRating: 2, fromSidecar: true))
        XCTAssertEqual(on.marks.marks(of: files[1]), CullMarks(fileRating: 5, fromSidecar: true))
        XCTAssertEqual(on.marks.marks(of: files[2]), CullMarks())
        XCTAssertEqual(on.marks.marks(of: files[3]), CullMarks())
        XCTAssertEqual(on.marks.ratedCount(atLeast: 1), 2)
    }

    // MARK: The metadata sweep

    /// Thread-safe state the sweep's reader and its batches share with the test.
    private final class SweepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var ratings: [URL: Int] = [:]
        private var batches: [MetadataSweep.Batch] = []

        func setRating(_ stars: Int?, of url: URL) { lock.withLock { ratings[url] = stars } }
        func rating(of url: URL) -> Int? { lock.withLock { ratings[url] } }
        func add(_ batch: MetadataSweep.Batch) { lock.withLock { batches.append(batch) } }
        func take() -> [MetadataSweep.Batch] { lock.withLock { defer { batches = [] }; return batches } }
    }

    private func waitForPass(_ log: SweepLog, generation: Int) -> [CapturedRating] {
        var ratings: [CapturedRating] = []
        let deadline = giveUp(after: 10)
        while Date() < deadline {
            let batches = log.take()
            for batch in batches where batch.generation == generation { ratings += batch.ratings }
            if batches.contains(where: { $0.generation == generation && $0.isComplete }) { return ratings }
            usleep(2000)
        }
        XCTFail("the pass of generation \(generation) did not end")
        return ratings
    }

    /// Each batch hands over the ratings it found or found changed; the first batch of a set, every rated file of it.
    func testTheSweepHandsOverTheRatingsItFinds() {
        let log = SweepLog()
        let files = (0..<12).map { i in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/f\(i).jpg"), name: "f\(i).jpg", byteSize: 100, modified: 1,
                      fileID: UInt64(i + 1))
        }
        for (i, file) in files.enumerated() { log.setRating(i % 4 == 0 ? nil : i % 4 + 2, of: file.url) }
        log.setRating(-1, of: files[4].url)  // rejected: no stars
        let sweep = MetadataSweep(reader: { url in CaptureMetadata(rating: log.rating(of: url)) },
                                  publish: { log.add($0) })
        defer { sweep.stop() }
        sweep.batchInterval = 0
        _ = sweep.sweep(files, from: nil, generation: 1)
        sweep.setAllowed(true)
        func rated(_ ratings: [CapturedRating]) -> [URL: Int8] {
            Dictionary(ratings.map { ($0.url, $0.stars) }, uniquingKeysWith: { $1 })
        }
        let expected = Dictionary(uniqueKeysWithValues: files.enumerated().compactMap { i, file in
            i % 4 == 0 ? nil : (file.url, Int8(i % 4 + 2))
        })
        XCTAssertEqual(rated(waitForPass(log, generation: 1)), expected)

        // The same set again (a rescan): its first batch names every rated file, nothing is read.
        _ = sweep.sweep(files, from: nil, generation: 2)
        XCTAssertEqual(rated(waitForPass(log, generation: 2)), expected)

        // One file rewritten without its rating: the index forgets the version it had, and names it with no stars (the
        // viewer reads its tags again, which starts its marks anew).
        var next = files
        next[1] = ImageFile(url: files[1].url, name: files[1].name, byteSize: 200, modified: 2, fileID: files[1].fileID)
        log.setRating(nil, of: files[1].url)
        _ = sweep.sweep(next, from: nil, generation: 3)
        var after = expected
        after[files[1].url] = nil
        let ratings = waitForPass(log, generation: 3)
        XCTAssertEqual(rated(ratings.filter { $0.stars > 0 }), after)
        XCTAssertNil(ratings.first { $0.url == files[1].url && $0.stars > 0 })
    }

    // MARK: Watching

    /// Writes a sidecar as the app does: announced, written, reported with the folder's times around it.
    private func ownWrite(_ watcher: FolderWatcher, _ edit: XMPSidecar.Edit, for raw: URL) throws {
        watcher.ownChangeBegins()
        let before = FolderWatcher.modificationTime(of: root)
        try XMPSidecar.write(edit, for: raw)
        watcher.ownChange(from: before, left: FolderWatcher.modificationTime(of: root))
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// The app's own sidecar write, reported, calls nothing; another app's change after it does.
    func testTheFolderWatcherLeavesTheAppsOwnChangeAlone() throws {
        var fired = 0
        let watcher = try XCTUnwrap(FolderWatcher(directory: root, debounce: 0.03) { fired += 1 })
        defer { watcher.cancel() }
        let raw = try make("a.nef")
        run(0.2)
        fired = 0
        try ownWrite(watcher, XMPSidecar.Edit(rating: 3), for: raw)
        run(0.25)
        XCTAssertEqual(fired, 0, "the app's own sidecar started a rescan")
        XCTAssertEqual(watcher.ownChangesIgnored, 1)
        // Written again (renamed over the one there): the same.
        try ownWrite(watcher, XMPSidecar.Edit(rating: 4), for: raw)
        run(0.25)
        XCTAssertEqual(fired, 0)
        _ = try make("b.nef")
        let deadline = giveUp(after: 1)
        while fired == 0, Date() < deadline { run(0.01) }
        XCTAssertEqual(fired, 1, "another app's change is listed")
    }

    /// Another app's change in the same burst as the app's own write is listed: one made just before it (an import
    /// adding a photo), and one between two of the app's writes.
    func testTheFolderWatcherListsAnotherAppsChangeInTheSameBurst() throws {
        var fired = 0
        let watcher = try XCTUnwrap(FolderWatcher(directory: root, debounce: 0.05) { fired += 1 })
        defer { watcher.cancel() }
        let raw = try make("a.nef")
        run(0.2)
        fired = 0
        _ = try make("IMG_0042.NEF")
        run(0.005)  // its event arrives, the burst has begun
        try ownWrite(watcher, XMPSidecar.Edit(rating: 3), for: raw)
        run(0.3)
        XCTAssertEqual(fired, 1, "the photo added just before the write was not listed")

        // One write, then another app's change and a second write in the same burst, events delivered after both.
        fired = 0
        try ownWrite(watcher, XMPSidecar.Edit(rating: 4), for: raw)
        _ = try make("IMG_0043.NEF")
        try ownWrite(watcher, XMPSidecar.Edit(rating: 5), for: raw)
        run(0.3)
        XCTAssertEqual(fired, 1, "the photo added between two writes was not listed")

        // A burst that holds the app's writes alone stays quiet.
        fired = 0
        try ownWrite(watcher, XMPSidecar.Edit(rating: 1), for: raw)
        try ownWrite(watcher, XMPSidecar.Edit(rating: 2), for: raw)
        run(0.3)
        XCTAssertEqual(fired, 0)
    }

    /// The tree's stream drops the sidecars the app writes itself, and lists another app's.
    func testTheTreeWatcherDropsTheAppsOwnSidecars() {
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRenamed)
        let folder = "/peekaboo-xmp-\(UUID().uuidString)"
        XCTAssertEqual(TreeWatcher.folder(changedBy: "\(folder)/IMG_0001.xmp", flags: flags), folder, "another app's")
        TreeWatcher.expectOwnWrite(at: URL(fileURLWithPath: "\(folder)/IMG_0001.xmp"))
        XCTAssertNil(TreeWatcher.folder(changedBy: "\(folder)/IMG_0001.xmp", flags: flags))
        XCTAssertEqual(TreeWatcher.folder(changedBy: "\(folder)/IMG_0002.XMP", flags: flags), folder)
        XCTAssertEqual(TreeWatcher.folder(changedBy: "\(folder)/IMG_0001.CR3", flags: flags), folder)
        XCTAssertNil(TreeWatcher.folder(changedBy: "\(folder)/.IMG_0001.xmp.peekaboo-1-2", flags: flags), "hidden")
    }
}
