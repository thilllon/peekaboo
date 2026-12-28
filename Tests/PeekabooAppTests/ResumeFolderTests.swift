import AppKit
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Resuming a cull (#100): a folder opened again starts at the photo last shown in it, if that photo is still there as
/// it was; a file opens as itself. The photo on screen is remembered at a pause, when the window closes, before another
/// folder opens and at quit, never during navigation. The positions live in memory (`ResumeMemory`), never in the
/// defaults.
final class ResumeFolderTests: ViewerTestCase {
    private var memory: ResumeMemory!
    private var store: ResumeStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        memory = ResumeMemory()
    }

    /// A viewer of the next launch: a new store on the test's memory, short pauses; `volume` is the identity its
    /// folders' volume has (none: as the startup disk's).
    private func resumingViewer(toml: String? = nil, volume: String? = nil,
                                decoder: ImageDecoder = ImageIODecoder()) throws -> ViewerWindowController {
        store = memory.store()
        let viewer = try makeViewer(toml: toml, resumeStore: store, decoder: decoder)
        viewer.pauseDelay = 0.2
        viewer.quietTime = 0.1
        if let volume { viewer.volumeIdentifier = .init { _ in volume } }
        return viewer
    }

    /// The next launch: this viewer's window closes (which remembers its photo), and a new viewer opens.
    private func relaunch(_ viewer: ViewerWindowController, toml: String? = nil, volume: String? = nil,
                          decoder: ImageDecoder = ImageIODecoder()) throws -> ViewerWindowController {
        viewer.window?.close()
        store.flush()
        spin(0.05)
        return try resumingViewer(toml: toml, volume: volume, decoder: decoder)
    }

    /// Past the pause of what was opened or shown last (`resumingViewer`'s pause and quiet time, with room for a loaded
    /// machine), with the writes done.
    private func pastAPause() {
        spin(0.8)
        store.flush()
    }

    /// The values written so far, once the writes in flight are done.
    private var writes: [Data] {
        store.flush()
        return memory.writes
    }

    /// The files whose frames `viewer` commits from now on, in order.
    private func recordFrames(_ viewer: ViewerWindowController) -> () -> [String] {
        final class Box { var names: [String] = [] }
        let box = Box()
        viewer.tracksFrames = true
        viewer.onFrameCommitted = { record in
            if let name = record.file?.name, box.names.last != name { box.names.append(name) }
        }
        return { box.names }
    }

    private func go(_ viewer: ViewerWindowController, to name: String, line: UInt = #line) {
        guard let index = viewer.pipeline.files.firstIndex(where: { $0.name == name }) else {
            return XCTFail("no \(name)", line: line)
        }
        viewer.perform(.jump(index - viewer.pipeline.index))
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == name && viewer.shownTierForTests != nil }, name, line: line)
    }

    // MARK: Opening

    func testAFolderOpensAgainAtThePhotoItWasLeftOn() throws {
        let viewer = try resumingViewer()
        writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")

        // The next launch: the first frame is the photo the folder was left on, and a toast says where browsing resumed
        // and how to go to the first image.
        let next = try relaunch(viewer)
        XCTAssertEqual(writes.count, 1, "the window's close remembered the photo")
        XCTAssertEqual(memory.position(of: folder)?.name, "img07.jpg")
        let frames = recordFrames(next)
        openAndWait(next, [folder], file: "img07.jpg")
        XCTAssertEqual(frames().first, "img07.jpg", "\(frames())")
        XCTAssertEqual(next.pipeline.index, 7)
        XCTAssertTrue(spin(2) { self.toastText(next) == "Resumed at 8/12 · ⌘↑ goes to the first image" },
                      toastText(next) ?? "no toast")
        XCTAssertEqual(writes.count, 1, "the photo resumed at is the one remembered: nothing to write")
        next.perform(.first)
        XCTAssertEqual(next.pipeline.currentFile?.name, "img00.jpg")
    }

    /// At launch the folder is listed in `open`'s own turn, where the first frame is presented: the set starts at the
    /// photo the folder was left on before anything is decoded.
    func testALaunchWithTheFolderStartsAtThePhotoItWasLeftOn() throws {
        let viewer = try resumingViewer()
        writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img09.jpg")
        let next = try relaunch(viewer)
        let frames = recordFrames(next)
        next.presentsSynchronously = true
        next.open([folder])
        next.presentsSynchronously = false
        XCTAssertEqual(next.pipeline.currentFile?.name, "img09.jpg", "in the open's turn")
        XCTAssertFalse(next.isListingPendingForTests)
        XCTAssertEqual(toastText(next), nil, "nothing of the toast before the first frame")
        XCTAssertTrue(spin(5) { next.displayedFile?.name == "img09.jpg" })
        XCTAssertEqual(frames().first, "img09.jpg")
        XCTAssertTrue(spin(2) { self.toastText(next)?.hasPrefix("Resumed at 10/12") == true }, toastText(next) ?? "no toast")
    }

    /// The app runs on and another folder's photo is on screen: the toast waits for the first frame of the photo the
    /// folder resumes at, however long that photo takes to decode, and never covers the photo before.
    func testTheToastFollowsTheFirstFrameOfThePhotoResumedAt() throws {
        var viewer = try resumingViewer()
        writeSequence(12)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(2, in: other, prefix: "o")
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        let decoder = SlowDecoder(slow: "img07.jpg", delay: 0.4)
        viewer = try relaunch(viewer, decoder: decoder)
        openAndWait(viewer, [other], file: "o00.jpg")
        viewer.open([folder])
        var covered: [String] = []
        XCTAssertTrue(spin(5) {
            let shown = viewer.displayedFile?.name
            if shown != "img07.jpg", self.toastText(viewer)?.hasPrefix("Resumed") == true { covered.append(shown ?? "nothing") }
            return shown == "img07.jpg"
        })
        XCTAssertEqual(Set(covered), [], "the toast came over another photo")
        XCTAssertTrue(spin(2) { self.toastText(viewer) == "Resumed at 8/12 · ⌘↑ goes to the first image" },
                      toastText(viewer) ?? "no toast")
    }

    func testAFileOpensAsItself() throws {
        let viewer = try resumingViewer()
        let urls = writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        let next = try relaunch(viewer)
        openAndWait(next, [urls[3]])
        XCTAssertEqual(next.pipeline.index, 3)
        // Browsing from a file is browsing its folder: the folder is left on the photo on screen.
        go(next, to: "img05.jpg")
        let third = try relaunch(next)
        openAndWait(third, [folder], file: "img05.jpg")
    }

    /// A file opened on its own (from Finder to send it, from Open Recent, a drop) is not where the cull stopped: until
    /// the user moves on from it, the folder's position stays as it is, at the next launch and with the app running on.
    /// Its folder's first photo does not forget it either.
    func testAFileOpenedAloneLeavesItsFolderWhereItWas() throws {
        var viewer = try resumingViewer()
        let urls = writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        for url in [urls[3], urls[0]] {
            viewer = try relaunch(viewer)
            openAndWait(viewer, [url])
            pastAPause()
            viewer.window?.close()
            store.flush()
            XCTAssertEqual(memory.position(of: folder)?.name, "img07.jpg", "after a look at \(url.lastPathComponent)")
        }
        viewer = try relaunch(viewer)
        openAndWait(viewer, [folder], file: "img07.jpg")
        // The app runs on with the folder's set: Finder opens another of its files, in the window or after it closed.
        for url in [urls[2], urls[0]] {
            openAndWait(viewer, [url])
            pastAPause()
            viewer.window?.close()
            store.flush()
            XCTAssertEqual(memory.position(of: folder)?.name, "img07.jpg", "after a look at \(url.lastPathComponent)")
        }
        let written = writes.count
        // Moving on from the file is browsing its folder.
        openAndWait(viewer, [urls[4]])
        viewer.perform(.next)
        viewer.window?.close()
        XCTAssertEqual(writes.count, written + 1)
        XCTAssertEqual(memory.position(of: folder)?.name, "img05.jpg")
    }

    /// Fail safe: a photo that is gone or was edited, or another folder at the path (the folder renamed, a new one made
    /// there with the same file names), opens the folder at its first photo. A photo renamed in its folder is found by
    /// its file ID.
    func testThePhotoMustStillBeThereAsItWas() throws {
        var viewer = try resumingViewer()
        let urls = writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        /// Leave the folder on `name` (then the next launch), let `change` happen, and open the folder again.
        func leave(on name: String, then change: () throws -> Void, opensAt expected: String, line: UInt = #line) throws {
            go(viewer, to: name, line: line)
            viewer = try relaunch(viewer)
            try change()
            openAndWait(viewer, [folder], file: expected, line: line)
        }
        // Renamed: under its new name, the last in Finder order.
        try leave(on: "img04.jpg", then: {
            try FileManager.default.moveItem(at: urls[4], to: folder.appendingPathComponent("wedding-04.jpg"))
        }, opensAt: "wedding-04.jpg")
        XCTAssertEqual(viewer.pipeline.index, 11)
        try leave(on: "img06.jpg", then: { try FileManager.default.removeItem(at: urls[6]) }, opensAt: "img00.jpg")
        try leave(on: "img08.jpg", then: { writeImage(urls[8], width: 1300, height: 700, gray: 0.9) }, opensAt: "img00.jpg")
        let moved = root.appendingPathComponent("images-old", isDirectory: true)
        try leave(on: "img09.jpg", then: {
            try FileManager.default.moveItem(at: folder, to: moved)
            writeSequence(12)
        }, opensAt: "img00.jpg")
        // The folder renamed has another path: it opens at its first photo too.
        openAndWait(viewer, [moved], file: "img00.jpg")
    }

    /// Another folder at the path (the next shoot imported into the folder; on a volume without an identity, another
    /// card) opens at its first photo and leaves the position for the folder that was there: a look at it, a quit or a
    /// close forget nothing, and that folder back opens where it was left. Browsed, it is the folder at that path.
    func testAnotherFolderAtThePathLeavesThePositionOfTheOneThatWasThere() throws {
        var viewer = try resumingViewer()
        writeSequence(12)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        let away = root.appendingPathComponent("away", isDirectory: true)
        /// The other folder's files (the same names, other photos) at the path, or the first folder's back.
        func swap() throws {
            let other = root.appendingPathComponent("swap", isDirectory: true)
            try FileManager.default.moveItem(at: folder, to: other)
            if FileManager.default.fileExists(atPath: away.path) {
                try FileManager.default.moveItem(at: away, to: folder)
            } else {
                writeSequence(12)
            }
            try FileManager.default.moveItem(at: other, to: away)
        }
        viewer = try relaunch(viewer)
        try swap()
        openAndWait(viewer, [folder], file: "img00.jpg")
        pastAPause()
        viewer = try relaunch(viewer)
        XCTAssertEqual(memory.position(of: folder)?.name, "img07.jpg", "the look forgot it")
        try swap()
        openAndWait(viewer, [folder], file: "img07.jpg")
        // The other folder browsed takes the path's position.
        viewer = try relaunch(viewer)
        try swap()
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img03.jpg")
        viewer = try relaunch(viewer)
        openAndWait(viewer, [folder], file: "img03.jpg")
    }

    /// Two cards a camera names alike, mounted in turn at the same path: the key holds the volume's identity, so each
    /// card keeps its own position.
    func testTwoCardsAtTheSameMountPointKeepTheirOwnPositions() throws {
        let cards = ["CARD-A", "CARD-B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for card in cards { writeSequence(12, in: card) }
        try FileManager.default.removeItem(at: folder)
        var mounted: Int?
        /// Card `k` at the mount point, the other one out.
        func insert(_ k: Int) throws {
            if let mounted { try FileManager.default.moveItem(at: folder, to: cards[mounted]) }
            try FileManager.default.moveItem(at: cards[k], to: folder)
            mounted = k
        }
        let names = ["CARD-A", "CARD-B"]
        var viewer = try resumingViewer(volume: names[0])
        try insert(0)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        viewer = try relaunch(viewer, volume: names[1])
        try insert(1)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img03.jpg")
        viewer = try relaunch(viewer, volume: names[0])
        XCTAssertEqual(memory.position(of: folder, volume: names[0])?.name, "img07.jpg")
        XCTAssertEqual(memory.position(of: folder, volume: names[1])?.name, "img03.jpg")
        XCTAssertNil(memory.position(of: folder))
        try insert(0)
        openAndWait(viewer, [folder], file: "img07.jpg")
        viewer = try relaunch(viewer, volume: names[1])
        try insert(1)
        openAndWait(viewer, [folder], file: "img03.jpg")
    }

    /// A name stored composed (copied from Windows or a NAS) comes spelled two ways: `URL(fileURLWithPath:)` decomposes
    /// it (`Peekaboo <folder>`), a URL from Finder may keep it as stored. It is one folder either way, also at the first
    /// open of a launch (the lookup in the stored value), and its pause keeps the position.
    func testAFolderSpelledInTheOtherUnicodeFormIsTheSameFolder() throws {
        let name = "결혼식"
        let decomposed = URL(fileURLWithPath: root.path + "/" + name, isDirectory: true)
        let path = root.path + "/" + name.precomposedStringWithCanonicalMapping + "/"
        let composed = try XCTUnwrap(URL(string: "file://" + path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!))
        XCTAssertNotEqual(Array(composed.path.utf8), Array(decomposed.path.utf8), "the two forms")
        writeSequence(12, in: decomposed)
        var viewer = try resumingViewer()
        openAndWait(viewer, [decomposed], file: "img00.jpg")
        go(viewer, to: "img07.jpg")
        viewer = try relaunch(viewer)
        openAndWait(viewer, [composed], file: "img07.jpg")
        pastAPause()
        XCTAssertEqual(memory.position(of: decomposed)?.name, "img07.jpg")
        go(viewer, to: "img09.jpg")
        viewer = try relaunch(viewer)
        openAndWait(viewer, [decomposed], file: "img09.jpg")
    }

    // MARK: Remembering

    /// The photo on screen is written once it has been there a moment: never while the user steps on, and once for a
    /// run of steps.
    func testThePhotoIsRememberedAtAPauseAndNeverWhileNavigating() throws {
        let viewer = try resumingViewer()
        viewer.quietTime = 1  // far longer than the steps below take (50 ms)
        writeSequence(30, width: 400, height: 300)
        openAndWait(viewer, [folder], file: "img00.jpg")
        spin(0.6)
        XCTAssertTrue(writes.isEmpty, "the first photo needs no position")
        var steps = QuickSteps()
        for i in 1...20 {
            steps.willStep(to: viewer.pipeline.files[i].name)
            viewer.perform(.next)
            spin(0.05)
        }
        let paused = steps.paused(for: viewer.quietTime), last = "img20.jpg"
        XCTAssertEqual(viewer.pipeline.currentFile?.name, last)
        XCTAssertTrue(spin(10) { self.memory.names(of: self.folder).last == last })
        let names = memory.names(of: folder).map { $0 ?? "nothing" }
        XCTAssertEqual(names.filter { $0 != last && !paused.contains($0) }, [], "written while navigating")
        XCTAssertEqual(Set(names).count, names.count, "\(names)")
        // Nothing more while the photo stays (a zoom changes no position), nor at the close.
        viewer.perform(.zoomIn)
        spin(0.6)
        viewer.window?.close()
        XCTAssertEqual(writes.count, names.count)
    }

    func testLeavingAFolderForAnotherRemembersIt() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(4, in: other, prefix: "o")
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        openAndWait(viewer, [other], file: "o00.jpg")
        openAndWait(viewer, [folder], file: "img05.jpg")
    }

    /// Back on its first photo, a folder needs no position: its own is forgotten.
    func testAFolderLeftOnItsFirstPhotoForgetsItsPosition() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        let next = try relaunch(viewer)
        openAndWait(next, [folder], file: "img05.jpg")
        next.perform(.first)
        let third = try relaunch(next)
        XCTAssertEqual(writes.count, 2)
        XCTAssertNil(memory.position(of: folder))
        openAndWait(third, [folder], file: "img00.jpg")
        spin(0.1)
        XCTAssertNotEqual(toastText(third)?.hasPrefix("Resumed"), true)
    }

    /// The picks-only view left on a pick: the folder opens again on it, among every photo.
    func testThePicksOnlyViewIsLeftOnItsPhoto() throws {
        let viewer = try resumingViewer()
        let urls = writeSequence(20, width: 400, height: 300)
        let ops = FileOperations()
        for url in [urls[3], urls[11], urls[15]] {
            try ops.setTags(FileOperations.flag("pick", in: FileOperations.tags(of: url)), of: url)
        }
        guard FileOperations.isPicked(urls[3]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [folder], file: "img00.jpg")
        XCTAssertTrue(spin(10) {
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return listing?.isEmpty == false
        }, "the picks were not read")
        viewer.perform(.picksOnly)
        viewer.perform(.next)
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img11.jpg" })
        let next = try relaunch(viewer)
        openAndWait(next, [folder], file: "img11.jpg")
        XCTAssertFalse(next.isPicksOnly)
        XCTAssertEqual(next.pipeline.files.count, 20)
    }

    /// Any filter (#98) the same: the folder opens again on the photo it was left on, among every photo; a photo the
    /// filter left out (moved on from after its label changed) is not where the cull stopped.
    func testAFilterIsLeftOnItsPhoto() throws {
        let viewer = try resumingViewer()
        let urls = writeSequence(20, width: 400, height: 300)
        let ops = FileOperations()
        for url in [urls[4], urls[9], urls[13]] {
            try ops.setTags(FileOperations.label("yellow", in: FileOperations.tags(of: url)), of: url)
        }
        guard !FileOperations.tags(of: urls[4]).names.isEmpty else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [folder], file: "img00.jpg")
        XCTAssertTrue(spin(10) {
            let listing: [ImageFile]? = self.property(viewer, "picksListing")
            return listing?.isEmpty == false
        }, "the tags were not read")
        viewer.perform(.filter("label:yellow"))
        viewer.perform(.next)
        viewer.perform(.label("none"))
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { viewer.displayedFile?.name == "img09.jpg" })
        XCTAssertEqual(viewer.pipeline.files.map(\.name), ["img09.jpg", "img13.jpg"])
        let next = try relaunch(viewer)
        openAndWait(next, [folder], file: "img09.jpg")
        XCTAssertFalse(next.isPicksOnly)
        XCTAssertEqual(next.pipeline.files.count, 20)
        XCTAssertEqual(next.menuState(for: .filter("label:yellow")), .off)
    }

    // MARK: Not resumed

    func testSeveralFoldersOpenedTogetherNeitherResumeNorRemember() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        let other = root.appendingPathComponent("other", isDirectory: true)
        writeSequence(4, in: other, prefix: "o")
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        openAndWait(viewer, [folder, other], file: "img00.jpg")
        XCTAssertEqual(writes.count, 1, "leaving the folder remembered it")
        go(viewer, to: "o02.jpg")
        spin(0.6)
        let next = try relaunch(viewer)
        XCTAssertEqual(writes.count, 1, "a set of several folders remembers nothing")
        openAndWait(next, [folder, other], file: "img00.jpg")
        openAndWait(next, [other], file: "o00.jpg")
        openAndWait(next, [folder], file: "img05.jpg")
    }

    /// `[view] resume = false`: every folder opens at its first photo, and nothing is remembered; turned on again, the
    /// positions from before it was off still count.
    func testResumeOffOpensAtTheFirstPhotoAndRemembersNothing() throws {
        let viewer = try resumingViewer()
        writeSequence(10)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img05.jpg")
        let off = try relaunch(viewer, toml: "[view]\nresume = false\n")
        XCTAssertEqual(writes.count, 1)
        openAndWait(off, [folder], file: "img00.jpg")
        go(off, to: "img07.jpg")
        spin(0.6)
        let on = try relaunch(off, toml: "[view]\nresume = true\n")
        XCTAssertEqual(writes.count, 1, "remembered with resume off")
        openAndWait(on, [folder], file: "img05.jpg")
    }

    /// No store (tests that give none, the self-test, scripted runs): a folder always opens at its first photo.
    func testAViewerWithoutAStoreRemembersNothing() throws {
        let viewer = try makeViewer()
        writeSequence(6)
        openAndWait(viewer, [folder], file: "img00.jpg")
        go(viewer, to: "img03.jpg")
        viewer.window?.close()
        spin(0.05)
        openAndWait(viewer, [folder], file: "img00.jpg")
    }
}

/// ImageIO, `delay` slower for the file named `slow` (every tier, on any thread).
private final class SlowDecoder: ImageDecoder, @unchecked Sendable {
    private let base = ImageIODecoder()
    private let slow: String
    private let delay: TimeInterval

    init(slow: String, delay: TimeInterval) {
        self.slow = slow
        self.delay = delay
    }

    func probe(_ url: URL) throws -> ImageInfo { try base.probe(url) }

    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { base.lane(for: url, info: info, tier: tier) }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: nil)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
        -> DecodedImage {
        if url.lastPathComponent == slow { Thread.sleep(forTimeInterval: delay) }
        return try base.decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: partial)
    }
}
