import XCTest
@testable import PeekabooCore

/// The tiers of files that leave the browsing set are set aside and come back with them (#149): a filter or the
/// picks-only view that ends finds the photos around the one on screen decoded, within the budgets, where those tiers go
/// first.
final class PipelineSetAsideTests: PipelineTestCase {
    /// On `files[20]` of 40 with its neighbours 19, 21 and 22 sharp, as after browsing there.
    private func browse(_ pipeline: ImagePipeline, _ files: [ImageFile], line: UInt = #line) {
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { [19, 20, 21, 22].allSatisfy { self.has(pipeline, files[$0], .screen) } },
                      "the neighbours were not prefetched", line: line)
        spin(for: 0.05)
    }

    /// The bytes per tier add up to the total, and the bytes counted as set aside are those its entries hold.
    private func assertBytesAddUp(_ pipeline: ImagePipeline, line: UInt = #line) {
        XCTAssertEqual(pipeline.stats.cachedBytes, Tier.allCases.reduce(0) { $0 + pipeline.cachedBytes(for: $1) },
                       line: line)
        let setAside = pipeline.setAsideBytesCounted
        XCTAssertEqual(setAside.counted, setAside.held, "the bytes set aside are miscounted", line: line)
    }

    /// Into a view of three files and back: the files that left with pixels are set aside (their bytes still counted),
    /// the nearest to the photo on screen last in line, and the folder that comes back has them at once: the next
    /// photo is a hit, and nothing is decoded again.
    func testFilesThatLeaveTheSetComeBackDecoded() {
        let decoder = FakeDecoder()
        let pipeline = makePipeline(decoder)
        let files = makeFiles(40)
        browse(pipeline, files)
        let bytes = pipeline.stats.cachedBytes
        let screenDecodes = decoder.calls(.screen).count

        pipeline.setFiles([files[5], files[20], files[35]], index: 1)
        XCTAssertTrue(pipeline.cachedTiers(for: files[21]).isEmpty, "a file outside the set")
        for k in [19, 21, 22] { XCTAssertTrue(pipeline.setAsideTiers(for: files[k]).contains(.screen), files[k].name) }
        XCTAssertEqual(pipeline.setAsideFiles.first, files[22], "the farthest goes first")
        XCTAssertEqual(Set(pipeline.setAsideFiles.suffix(2)), [files[19], files[21]], "the nearest go last")
        XCTAssertEqual(pipeline.stats.cachedBytes, bytes, "what is set aside counts against the budgets")
        assertBytesAddUp(pipeline)
        XCTAssertTrue(spin { self.has(pipeline, files[35], .screen) }, "the view's next file was not prefetched")

        pipeline.setFiles(files, index: 20)
        for k in [19, 21, 22] { XCTAssertTrue(has(pipeline, files[k], .screen), "\(files[k].name) was not kept") }
        XCTAssertEqual(pipeline.setAsideFiles, [], "every file set aside came back")
        assertBytesAddUp(pipeline)
        let hits = pipeline.stats.hits
        pipeline.navigate(to: 21, isRepeat: false)
        XCTAssertEqual(pipeline.stats.hits, hits + 1, "the next photo is not a hit")
        spin(for: 0.1)
        let again = decoder.calls(.screen).dropFirst(screenDecodes).filter { call in
            [19, 21, 22].contains { files[$0].url == call.url }
        }
        XCTAssertTrue(again.isEmpty, "decoded again: \(again.map(\.url.lastPathComponent))")
    }

    /// What is set aside goes first when a budget is exceeded, the farthest of a change first, before any tier of a file
    /// of the set; the budgets hold, the total one too.
    func testWhatIsSetAsideGoesFirstAndTheBudgetsHold() {
        let decoder = FakeDecoder()
        // Six screen tiers (the pool rounds each up to 1 MB).
        let pipeline = makePipeline(decoder) { $0.screenBudget = 6 << 20 }
        let files = makeFiles(40)
        browse(pipeline, files)
        // 19, 21 and 22 set aside; in the view, 10, 30 and 39 are decoded around 20: seven screen tiers.
        pipeline.setFiles([files[0], files[10], files[20], files[30], files[39]], index: 2)
        XCTAssertTrue(spin { [10, 30, 39].allSatisfy { self.has(pipeline, files[$0], .screen) } },
                      "the view's files were not prefetched")
        spin(for: 0.1)
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .screen), 6 << 20)
        XCTAssertFalse(pipeline.setAsideTiers(for: files[22]).contains(.screen), "the farthest set aside goes first")
        for k in [19, 21] { XCTAssertTrue(pipeline.setAsideTiers(for: files[k]).contains(.screen), files[k].name) }
        for k in [10, 20, 30, 39] { XCTAssertTrue(has(pipeline, files[k], .screen), "\(files[k].name) of the set lost") }
        assertBytesAddUp(pipeline)

        // A smaller total budget: what is set aside goes before any file of the set.
        let inSet = pipeline.stats.cachedBytes - pipeline.setAsideFiles.reduce(0) { total, file in
            total + pipeline.setAsideTiers(for: file).count << 20
        }
        var smaller = pipeline.config
        smaller.memoryBudget = inSet
        pipeline.updateConfig(smaller)
        XCTAssertEqual(pipeline.setAsideFiles, [])
        XCTAssertEqual(pipeline.stats.cachedBytes, inSet, "a file of the set lost a tier to what was set aside")
        for k in [10, 20, 30, 39] { XCTAssertTrue(has(pipeline, files[k], .screen), "\(files[k].name) of the set lost") }
        assertBytesAddUp(pipeline)
    }

    /// Memory pressure drops everything set aside, and so does another folder (`settingAside: false`), but a file of
    /// the new set still comes back with its tiers.
    func testMemoryPressureAndAnotherFolderReleaseWhatIsSetAside() {
        let pipeline = makePipeline(FakeDecoder())
        let files = makeFiles(40)
        browse(pipeline, files)
        let view = [files[5], files[20], files[35]]
        pipeline.setFiles(view, index: 1)
        XCTAssertFalse(pipeline.setAsideFiles.isEmpty)
        pipeline.handleMemoryPressure(critical: false)
        XCTAssertEqual(pipeline.setAsideFiles, [])
        assertBytesAddUp(pipeline)
        pipeline.setFiles(files, index: 20)
        XCTAssertFalse(has(pipeline, files[21], .screen), "kept through memory pressure")

        browse(pipeline, files)
        pipeline.setFiles(view, index: 1)
        XCTAssertTrue(pipeline.setAsideTiers(for: files[21]).contains(.screen))
        let other = (0..<5).map { i in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/other/b\(i).jpg"), name: "b\(i).jpg", byteSize: 1000,
                      modified: 1, fileID: UInt64(100 + i))
        }
        pipeline.setFiles(other + [files[21]], index: 0, settingAside: false)
        XCTAssertEqual(pipeline.setAsideFiles, [], "another folder keeps nothing set aside")
        XCTAssertTrue(has(pipeline, files[21], .screen), "a file of the new set lost its tiers")
        XCTAssertEqual(pipeline.cachedBest.count, (other + [files[21]]).compactMap { pipeline.best(for: $0) }.count)
        assertBytesAddUp(pipeline)
    }

    /// A file that comes back changed (another size and date), or another file under its name (another file ID), is
    /// decoded again; the others keep their tiers.
    func testAFileThatChangedWhileSetAsideIsDecodedAgain() {
        let pipeline = makePipeline(FakeDecoder())
        let files = makeFiles(40)
        browse(pipeline, files)
        pipeline.setFiles([files[5], files[20], files[35]], index: 1)
        let changed = ImageFile(url: files[21].url, name: files[21].name, byteSize: 2000, modified: 2,
                                fileID: files[21].fileID)
        let replaced = ImageFile(url: files[22].url, name: files[22].name, byteSize: files[22].byteSize,
                                 modified: files[22].modified, fileID: 999)
        var back = files
        back[21] = changed
        back[22] = replaced
        let changedOnDisk = pipeline.stats.changedOnDisk
        pipeline.setFiles(back, index: 20)
        XCTAssertFalse(has(pipeline, changed, .screen), "the tiers of the old version came back")
        XCTAssertFalse(has(pipeline, replaced, .screen), "another file's tiers came back")
        XCTAssertTrue(has(pipeline, files[19], .screen))
        XCTAssertEqual(pipeline.stats.changedOnDisk, changedOnDisk + 2)
        assertBytesAddUp(pipeline)
        XCTAssertTrue(spin { self.has(pipeline, changed, .screen) }, "not decoded again")
    }

    /// A decoder setting that changes some tiers (`[decode] hdr`) drops them from what is set aside too: a file that
    /// comes back is decoded again rather than shown in the old rendition. Entries left without pixels go.
    func testRedecodeDropsTheStaleTiersSetAside() {
        let pipeline = makePipeline(FakeDecoder())
        let files = makeFiles(40)
        browse(pipeline, files)
        pipeline.setFiles([files[5], files[20], files[35]], index: 1)
        XCTAssertTrue(pipeline.setAsideTiers(for: files[22]).contains(.screen))
        pipeline.redecode { _, tier in tier != .preview }
        for file in pipeline.setAsideFiles {
            XCTAssertEqual(pipeline.setAsideTiers(for: file), [.preview], "\(file.name) kept a stale tier, or nothing")
        }
        assertBytesAddUp(pipeline)
        pipeline.setFiles(files, index: 20)
        XCTAssertFalse(has(pipeline, files[22], .screen), "a stale tier came back")
    }

    /// A photo that leaves a filtered set in place as the user moves on (`removeFile`) is set aside, the last to go,
    /// and back with its tiers when the filter ends.
    func testAFileRemovedInPlaceIsSetAside() {
        let pipeline = makePipeline(FakeDecoder())
        let files = makeFiles(40)
        browse(pipeline, files)
        let bytes = pipeline.stats.cachedBytes
        pipeline.navigate(to: 21, isRepeat: false)
        pipeline.removeFile(at: 20)
        XCTAssertEqual(pipeline.currentFile, files[21])
        XCTAssertEqual(pipeline.setAsideFiles.last, files[20])
        XCTAssertTrue(pipeline.setAsideTiers(for: files[20]).contains(.screen))
        XCTAssertGreaterThanOrEqual(pipeline.stats.cachedBytes, bytes)
        assertBytesAddUp(pipeline)
        pipeline.setFiles(files, index: 21)
        XCTAssertTrue(has(pipeline, files[20], .screen), "the photo left behind lost its tiers")
        XCTAssertEqual(pipeline.setAsideFiles, [])
    }

    /// The RAW or the JPEG chosen for a photo (`setDecodesRAW`) stays while a view leaves it out, also once its pixels are gone,
    /// and `rawChoices` has it meanwhile.
    func testARAWChoiceOutlivesThePixelsSetAside() {
        for embedded in [true, false] {
            let pipeline = makePipeline(FakeDecoder()) { $0.embeddedJPEG = embedded }
            // Of a pair (2, 21) and of a RAW alone (3, 22); 2 and 3 were never decoded.
            var files = makeFiles(40, ext: "nef")
            for k in [2, 21] { files[k] = files[k].with(companions: ["img\(k).nef"]) }
            let chosen = [2, 3, 21, 22], others = [1, 20, 23], view = [files[5], files[20], files[35]]
            func decodesRAW(_ k: Int) -> Bool { pipeline.rawChoices.decodesRAW(files[k]) }
            func assertChoices(_ step: String, line: UInt = #line) {
                XCTAssertEqual(chosen.map(decodesRAW), [true, embedded, true, embedded], step, line: line)
                XCTAssertEqual(others.map(decodesRAW), others.map { _ in !embedded }, step, line: line)
                assertBytesAddUp(pipeline, line: line)
            }
            browse(pipeline, files)
            for k in chosen { pipeline.setDecodesRAW(files[k].pairedRAW != nil || embedded, for: files[k]) }
            assertChoices("in the set")
            XCTAssertEqual(files.map(pipeline.rawChoices.decodesRAW), files.map(pipeline.decodesRAW))

            pipeline.setFiles(view, index: 1)
            assertChoices("left out")
            XCTAssertTrue(pipeline.setAsideTiers(for: files[21]).contains(.screen))
            pipeline.redecode { _, _ in true }
            XCTAssertEqual(pipeline.setAsideFiles, [])
            assertChoices("decoded anew")
            pipeline.setFiles([view[1]], index: 0)
            assertChoices("in a view of another")
            pipeline.handleMemoryPressure(critical: true)
            assertChoices("without memory")
            XCTAssertEqual(pipeline.setAsideEntries, chosen.count, "only for the choices")

            // Another file of the name has none; and the photo's own goes with another folder.
            let replaced = ImageFile(url: files[22].url, name: files[22].name, byteSize: 1000, modified: 1, fileID: 999)
            XCTAssertEqual(pipeline.rawChoices.decodesRAW(replaced), !embedded)
            pipeline.setFiles(files, index: 20)
            XCTAssertEqual(pipeline.setAsideEntries, 0)
            assertChoices("back")
            XCTAssertEqual(chosen.map { pipeline.decodesRAW(files[$0]) }, [true, embedded, true, embedded])
            pipeline.navigate(to: 21, isRepeat: false)
            pipeline.navigate(to: 3, isRepeat: false)
            pipeline.removeFile(at: 2)
            assertChoices("taken out")
            pipeline.setFiles(makeFiles(3), index: 0, settingAside: false)
            XCTAssertEqual(chosen.map(decodesRAW), [false, !embedded, false, !embedded])
        }
    }

    /// Files of a name several folders share come back to their own place, each with its own tiers.
    func testFilesOfASharedNameComeBackToTheirOwnPlace() {
        let pipeline = makePipeline(FakeDecoder())
        let files = ["a", "b", "c"].enumerated().map { i, folder in
            ImageFile(url: URL(fileURLWithPath: "/peekaboo-test/\(folder)/x.jpg"), name: "x.jpg", byteSize: 1000,
                      modified: 1, fileID: UInt64(i + 1))
        }
        pipeline.setFiles(files, index: 1)
        XCTAssertTrue(spin { files.allSatisfy { self.has(pipeline, $0, .screen) } })
        let pixels = files.map { pipeline.best(for: $0).map { ObjectIdentifier($0.pixels) } }
        pipeline.setFiles([files[1]], index: 0)
        XCTAssertEqual(Set(pipeline.setAsideFiles.map(\.url)), [files[0].url, files[2].url])
        assertBytesAddUp(pipeline)
        pipeline.setFiles([files[2], files[1]], index: 1)
        XCTAssertEqual(pipeline.best(for: files[2]).map { ObjectIdentifier($0.pixels) }, pixels[2])
        XCTAssertEqual(pipeline.setAsideFiles.map(\.url), [files[0].url])
        assertBytesAddUp(pipeline)
        pipeline.setFiles(files, index: 1)
        for (i, file) in files.enumerated() {
            XCTAssertEqual(pipeline.best(for: file).map { ObjectIdentifier($0.pixels) }, pixels[i], file.url.path)
        }
        assertBytesAddUp(pipeline)
    }

    /// The sweep counts the previews set aside as room (they go first as its own land), so the set it sweeps gets its
    /// previews as before; the preview budget holds.
    func testPreviewsSetAsideMakeRoomForTheSweep() {
        let pipeline = makePipeline(FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])) { config in
            config.sweepLanes = 4
            config.previewBudget = 160 << 20
            // As in `testSweepFillsPreviewsOnUtilityLanes`: every preview counts as cheap, however slow the machine.
            config.tuning.cheapPreviewMs = .infinity
        }
        let files = makeFiles(400)
        pipeline.setFiles(files, index: 200)
        // The sweep stops once the budget, less the prefetch windows' reserve of 52 previews, is full: ~108 previews.
        XCTAssertTrue(spin(timeout: 15) { pipeline.stats.sweepDecodes >= 100 }, "sweep decodes: \(pipeline.stats.sweepDecodes)")
        spin(for: 0.3)
        // A view of every fourth file: three in four swept previews leave it, set aside.
        let view = stride(from: 0, to: 400, by: 4).map { files[$0] }
        pipeline.setFiles(view, index: 50)
        let setAside = pipeline.setAsideFiles.count
        XCTAssertGreaterThan(setAside, 60)
        let swept = { view.filter { self.has(pipeline, $0, .preview) || self.has(pipeline, $0, .screen) }.count }
        XCTAssertTrue(spin(timeout: 15) { swept() >= 90 }, "the view's previews were not swept: \(swept()) of 100")
        spin(for: 0.3)
        XCTAssertLessThanOrEqual(pipeline.cachedBytes(for: .preview), 160 << 20)
        XCTAssertLessThan(pipeline.setAsideFiles.count, setAside, "the sweep's previews did not take the place of those set aside")
        assertBytesAddUp(pipeline)
    }

    /// An eviction that leaves an entry set aside without pixels (as each of the sweep's previews that takes the place
    /// of one does) leaves it in place: the entries so emptied are taken out together once they are half of them, so a
    /// landing never pays a pass that moves every entry after the one it emptied. What goes next is still the next in
    /// line, and the bytes add up throughout.
    func testEntriesEmptiedByEvictionsAreTakenOutTogether() {
        let pipeline = makePipeline(FakeDecoder(latencyMs: [.preview: 1, .screen: 5, .full: 10])) { config in
            config.sweepLanes = 4
            config.previewBudget = 160 << 20
            config.tuning.cheapPreviewMs = .infinity  // as in `testPreviewsSetAsideMakeRoomForTheSweep`
        }
        let files = makeFiles(400)
        pipeline.setFiles(files, index: 200)
        XCTAssertTrue(spin(timeout: 15) { pipeline.stats.sweepDecodes >= 100 }, "sweep decodes: \(pipeline.stats.sweepDecodes)")
        spin(for: 0.3)
        pipeline.setFiles([files[0], files[200], files[399]], index: 1)
        XCTAssertTrue(spin { self.has(pipeline, files[0], .screen) && self.has(pipeline, files[399], .screen) },
                      "the view's files were not prefetched")
        spin(for: 0.6)  // and the speculative full resolution of the photo on screen
        let order = pipeline.setAsideFiles
        let tiers = order.map { pipeline.setAsideTiers(for: $0) }
        let entries = pipeline.setAsideEntries
        XCTAssertEqual(entries, order.count)
        let fewerThanHalf = (entries - 1) / 2
        // The farthest of the sweep's previews, in front of the neighbours' screen tiers.
        XCTAssertTrue(order.prefix(fewerThanHalf + 1).allSatisfy { pipeline.setAsideTiers(for: $0) == [.preview] },
                      "\(entries) set aside")
        /// A preview budget `count` previews below what is cached: as many previews set aside go, one entry each.
        func evictPreviews(_ count: Int) {
            var config = pipeline.config
            config.previewBudget = pipeline.cachedBytes(for: .preview) - count << 20
            pipeline.updateConfig(config)
        }
        evictPreviews(fewerThanHalf)
        XCTAssertEqual(pipeline.setAsideFiles, Array(order.dropFirst(fewerThanHalf)), "not the first in line went")
        XCTAssertEqual(pipeline.setAsideEntries, entries, "emptied entries were taken out before half of them were")
        assertBytesAddUp(pipeline)
        evictPreviews(1)
        XCTAssertEqual(pipeline.setAsideFiles, Array(order.dropFirst(fewerThanHalf + 1)), "not the next in line went")
        XCTAssertEqual(pipeline.setAsideEntries, entries - fewerThanHalf - 1, "half of them emptied, still there")
        assertBytesAddUp(pipeline)
        pipeline.setFiles(files, index: 200)
        XCTAssertEqual(pipeline.setAsideEntries, 0)
        for (file, held) in zip(order, tiers).dropFirst(fewerThanHalf + 1) {
            XCTAssertEqual(pipeline.cachedTiers(for: file), held, "\(file.name) did not come back with its tiers")
        }
        assertBytesAddUp(pipeline)
    }
}
