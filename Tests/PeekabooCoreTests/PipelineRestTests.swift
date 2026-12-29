import XCTest
@testable import PeekabooCore

/// What is decoded ahead for a user who rests on a photo (`PrefetchTuning.restIntervalMs`, #262).
final class PipelineRestTests: PipelineTestCase {
    /// The pipeline's times a tenth as long, so that a rest begins after 0.25 s. After a jump the pace is 1 s, beyond these
    /// horizons: nothing is planned ahead before the rest.
    private func makeResting(_ decoder: ImageDecoder, configure: (inout PipelineConfig) -> Void = { _ in }) -> ImagePipeline {
        makePipeline(decoder) {
            Self.shorten(&$0.tuning)
            configure(&$0)
        }
    }

    private static func shorten(_ tuning: inout PrefetchTuning) {
        tuning.screenHorizonMs = 250
        tuning.previewHorizonMs = 150
        tuning.restIntervalMs = 80
        tuning.reversalMs = 60
        tuning.behindMinIntervalMs = 30
        tuning.fullMaxCostMs = 0  // no full tier
    }

    /// How far from `index` the files with a sharp tier are.
    private func sharp(_ pipeline: ImagePipeline, _ files: [ImageFile], around index: Int) -> [Int] {
        files.indices.filter { has(pipeline, files[$0], .screen) }.map { $0 - index }
    }

    private let window = [-2, -1, 0, 1, 2, 3]

    /// Wait until no decode has begun for a second (one of a few ms takes 200 on slow cores); false when they go on.
    private func comesToRest(_ decoder: FakeDecoder) -> Bool { comesToRest([decoder]) }

    private func comesToRest(_ decoders: [FakeDecoder]) -> Bool {
        let decodes = { decoders.reduce(0) { $0 + $1.calls.count } }
        var count = decodes(), last = Trace.now()
        let start = last
        while Trace.ms(since: last) < 1000 {
            guard Trace.ms(since: start) < 10_000 else { return false }
            spin(for: 0.02)
            if decodes() != count { (count, last) = (decodes(), Trace.now()) }
        }
        return true
    }

    /// 3 ahead and 2 behind are decoded, one after another, once the user rests; then the pipeline rests too: no plan (and so
    /// no timer), no decode.
    func testTheNeighboursOfARestingUserAreDecodedAndThenNothingGoesOn() {
        let decoder = FakeDecoder(), pipeline = makeResting(decoder), files = makeFiles(40)
        var plans = 0
        pipeline.prefetchHints = { _ in plans += 1; return [] }
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == self.window }, "\(sharp(pipeline, files, around: 20))")
        XCTAssertTrue(comesToRest(decoder), "decodes went on")
        let planned = plans
        spin(for: 1)
        XCTAssertEqual(plans, planned, "plans while the user rests")
        XCTAssertEqual(decoder.calls(.screen).count, window.count, "a photo was decoded twice")
        XCTAssertEqual(decoder.maxInFlight(.hardware), 1, "not one after another")
        XCTAssertEqual(pipeline.stats.evictions, 0)
    }

    /// A photo that takes longer to decode than the look at which the rest begins (a card, a network volume) holds its
    /// neighbours back, no longer than that.
    func testTheNeighboursOfAPhotoThatDecodesSlowlyFollowIt() {
        let decoder = FakeDecoder(latencyMs: [.preview: 2, .screen: 400, .full: 400])
        let pipeline = makeResting(decoder), files = makeFiles(40)
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin(timeout: 10) { self.sharp(pipeline, files, around: 20) == self.window },
                      "\(sharp(pipeline, files, around: 20))")
    }

    /// Budgets that hold less than the windows: the nearest neighbours stay, by the time the user would take to get there (one
    /// step ahead, one behind, two ahead, two behind) and whatever the pace before the rest kept, and nothing is decoded, let
    /// go of and decoded again for as long as the user rests, whatever else asks for plans: bursts made again, folders of a tree
    /// still listing, photos imported far away.
    func testARestOnASmallBudgetDecodesNothingInTurns() {
        let all = makeFiles(100)
        // All at once: each has seconds to wait for.
        let cases = (1...5).flatMap { tiers in [0, 6].map { (tiers: tiers, steps: $0) } }.map { tiers, steps in
            let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4])
            let pipeline = makeResting(decoder) { $0.screenBudget = tiers << 20 }
            pipeline.setFiles(Array(all[0..<60]), index: 26 - steps)
            return (what: "\(tiers) tiers, \(steps) steps", steps: steps, decoder: decoder, pipeline: pipeline,
                    nearest: [0, 1, -1, 2, -2].prefix(tiers).sorted())
        }
        for step in 0..<6 {
            spin(for: 0.03)
            for c in cases where step < c.steps { c.pipeline.navigate(to: 21 + step, isRepeat: false) }
        }
        spin(for: 0.25)  // the rest begins
        let before = cases.map { $0.decoder.calls(.screen).count }
        for c in cases {
            XCTAssertTrue(spin { self.sharp(c.pipeline, all, around: 26) == c.nearest },
                          "\(c.what): \(sharp(c.pipeline, all, around: 26))")
        }
        XCTAssertTrue(comesToRest(cases.map(\.decoder)), "decodes went on")
        let decoded = cases.map { $0.decoder.calls(.screen).count }
        for k in 0..<30 {
            for c in cases {
                switch k % 3 {
                case 0: c.pipeline.prefetchHintsChanged()
                case 1: c.pipeline.appendFiles([all[60 + k]])
                default: c.pipeline.setFiles(c.pipeline.files + [all[60 + k]], index: 26, keepingDirection: true, oneOfMany: true)
                }
            }
            spin(for: 0.02)
        }
        XCTAssertTrue(comesToRest(cases.map(\.decoder)), "decodes went on")
        for (n, c) in cases.enumerated() {
            XCTAssertLessThanOrEqual(decoded[n] - before[n], 2 * window.count, "\(c.what): decoded in turns")
            XCTAssertEqual(c.decoder.calls(.screen).count, decoded[n], "\(c.what): decoded again for a plan that changed nothing")
            XCTAssertEqual(sharp(c.pipeline, all, around: 26), c.nearest, c.what)
        }
    }

    /// The first photos of the bursts nearby (`prefetchHints`) are unknown after each listing until the bursts are made for it:
    /// on a small budget nothing is decoded again for that either.
    func testBurstsMadeAgainDecodeNothingInTurns() {
        let all = makeFiles(200)
        let cases = (3...5).map { tiers in
            let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4])
            let pipeline = makeResting(decoder) { $0.screenBudget = tiers << 20 }
            let hints = LockedValue([10, 90])
            pipeline.prefetchHints = { _ in hints.value }
            pipeline.setFiles(Array(all[0..<120]), index: 50)
            return (what: "\(tiers) tiers", decoder: decoder, pipeline: pipeline, hints: hints)
        }
        spin(for: 0.3)  // the rest begins
        XCTAssertTrue(comesToRest(cases.map(\.decoder)), "decodes went on")
        let decoded = cases.map { $0.decoder.calls(.screen).count }, kept = cases.map { sharp($0.pipeline, all, around: 50) }
        for k in 0..<10 {
            for c in cases {
                c.hints.mutate { $0 = [] }
                c.pipeline.appendFiles([all[120 + k]])
            }
            spin(for: 0.02)
            for c in cases {
                c.hints.mutate { $0 = [10, 90] }
                c.pipeline.prefetchHintsChanged()
            }
            spin(for: 0.05)
        }
        XCTAssertTrue(comesToRest(cases.map(\.decoder)), "decodes went on")
        for (n, c) in cases.enumerated() {
            XCTAssertEqual(c.decoder.calls(.screen).count, decoded[n], "\(c.what): decoded again")
            XCTAssertEqual(sharp(c.pipeline, all, around: 50), kept[n], c.what)
        }
    }

    /// A step to a photo that a small budget let go of decodes it at once, also while the order of the steps is not known (the
    /// burst view of merged folders, its bursts being made again).
    func testAStepToAPhotoLetGoOfDecodesItWhateverTheOrder() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4]), files = makeFiles(40)
        let pipeline = makeResting(decoder) { $0.screenBudget = 3 << 20 }
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { decoder.calls(.screen).contains { $0.url == files[22].url } })  // decoded and let go of
        XCTAssertTrue(comesToRest(decoder))
        XCTAssertEqual(sharp(pipeline, files, around: 20), [-1, 0, 1])
        pipeline.browsingOrder = { .unknown }
        for i in [21, 22] { pipeline.navigate(to: i, isRepeat: false) }
        XCTAssertTrue(spin(timeout: 5) { self.has(pipeline, files[22], .screen) }, "the photo on screen is not decoded")
    }

    /// What a small budget let go of is planned again when the photos next to the one on screen are others, or the budget is.
    func testWhatASmallBudgetLetGoComesBackWithTheRoomForIt() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4])
        let pipeline = makeResting(decoder) { $0.screenBudget = 3 << 20 }
        var files = makeFiles(40)
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { decoder.calls(.screen).contains { $0.url == files[22].url } })  // decoded and let go of
        XCTAssertTrue(comesToRest(decoder))
        XCTAssertEqual(sharp(pipeline, files, around: 20), [-1, 0, 1])
        files.remove(at: 21)
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == [-1, 0, 1] }, "\(sharp(pipeline, files, around: 20))")
        var config = pipeline.config
        config.screenBudget = 6 << 20
        pipeline.updateConfig(config)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == self.window }, "\(sharp(pipeline, files, around: 20))")
    }

    /// The total budget, which every tier shares, is no other way into the loop.
    func testARestOnASmallMemoryBudgetDecodesNothingInTurns() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4])
        let pipeline = makeResting(decoder) { $0.memoryBudget = 5 << 20 }
        let files = makeFiles(40)
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { decoder.calls(.screen).contains { $0.url == files[19].url } })
        XCTAssertTrue(comesToRest(decoder), "decodes went on")
        for _ in 0..<10 {
            pipeline.prefetchHintsChanged()
            spin(for: 0.02)
        }
        XCTAssertTrue(comesToRest(decoder), "decodes went on")
        XCTAssertLessThanOrEqual(decoder.calls.count, 2 * window.count, "decoded in turns")
        // How many more there is room for depends on how many previews came before the sharp tiers.
        XCTAssertTrue(sharp(pipeline, files, around: 20).contains(1), "\(sharp(pipeline, files, around: 20))")
    }

    /// Memory given back is not taken again at once, and the end of the pressure brings the neighbours back without a step.
    /// The first photos of the bursts before and after (`prefetchHints`), which no plan asks for under pressure, change nothing
    /// in that.
    func testTheEndOfThePressureBringsTheNeighboursBack() {
        for hints in [[], [5, 35]] {
            let decoder = FakeDecoder(), pipeline = makeResting(decoder), files = makeFiles(40)
            let all = (window + hints.map { $0 - 20 }).sorted()
            pipeline.pressureHold = 700_000_000
            pipeline.prefetchHints = { _ in hints }
            pipeline.setFiles(files, index: 20)
            XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == all }, "\(sharp(pipeline, files, around: 20))")
            spin(for: 0.1)
            let decoded = decoder.calls(.screen).count
            let start = Trace.now()
            pipeline.handleMemoryPressure(critical: true)
            XCTAssertEqual(sharp(pipeline, files, around: 20), [0])
            while Trace.ms(since: start) < 600 { spin(for: 0.01) }
            if Trace.ms(since: start) < 690 {  // else this Mac held the test up past the pressure's end
                XCTAssertEqual(decoder.calls(.screen).count, decoded, "decoded under pressure, hints \(hints)")
            }
            XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == all }, "\(sharp(pipeline, files, around: 20))")
        }
    }

    /// Under pressure the neighbours of a user who rests are decoded within half the budgets: those a slow decoder had not come
    /// to when it began, and the new ones of a filter, a batch or the end of a shuffled show.
    func testNeighboursAreDecodedDuringThePressure() {
        let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 60, .full: 60]), files = makeFiles(200)
        let pipeline = makeResting(decoder) { $0.screenBudget = 8 << 20 }
        pipeline.setFiles(files, index: 100)
        XCTAssertTrue(spin { self.has(pipeline, files[101], .screen) })
        pipeline.handleMemoryPressure(critical: false)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 100) == [-1, 0, 1, 2] }, "\(sharp(pipeline, files, around: 100))")
        for critical in [false, true] {
            pipeline.handleMemoryPressure(critical: critical)
            let view = files.indices.filter { $0 % (critical ? 10 : 20) == 0 }.map { files[$0] }, at = critical ? 10 : 5
            pipeline.setFiles(view, index: at)
            XCTAssertTrue(spin { self.sharp(pipeline, view, around: at) == [-1, 0, 1, 2] }, "\(sharp(pipeline, view, around: at))")
        }
        XCTAssertTrue(comesToRest(decoder), "decodes went on")
    }

    /// The other neighbours a filter, a batch, the end of a shuffled show or an import brings after a look: the next photo, the
    /// previous one and the second ahead decode side by side, as after a step.
    func testNewNeighboursDecodeSideBySide() {
        let general: [Tier: DecodeLane] = [.preview: .general, .screen: .general, .full: .general]
        let files = makeFiles(200), view = stride(from: 0, to: 200, by: 10).map { files[$0] }
        let spread = (0..<200).map { $0 * 10 % 200 + $0 / 20 }  // the view first, then as many again, each one photo on
        let next = [9, 11, 12].map { view[$0].url }
        let cases: [(what: String, look: Double, change: (ImagePipeline) -> Void)] = [
            ("a filter", 2.7, { $0.setFiles(view, index: 10) }),
            ("a filter soon", 1.9, { $0.setFiles(view, index: 10) }),
            ("an import", 2.7, { $0.setFiles(view, index: 10, oneOfMany: true) }),
            ("another order", 2.7, { $0.permute(spread) }),
        ]
        let running = cases.map { c in
            let decoder = FakeDecoder(latencyMs: [.preview: 1, .screen: 4, .full: 4], lanes: general), begun = LockedValue(Set<URL>())
            // Each of the three waits for the other two.
            decoder.hold = { url, tier in
                guard tier == .screen, next.contains(url) else { return false }
                begun.mutate { $0.insert(url) }
                let deadline = Date().addingTimeInterval(15)
                while begun.value.count < 3, Date() < deadline { usleep(1000) }
                return begun.value.count == 3
            }
            let pipeline = makePipeline(decoder) { $0.tuning.fullMaxCostMs = 0 }  // no full tier
            pipeline.setFiles(files, index: 100)
            return (c, decoder, pipeline, Trace.now())
        }
        for (c, _, pipeline, start) in running.sorted(by: { $0.0.look < $1.0.look }) {
            while Trace.ms(since: start) < c.look * 1000 { spin(for: 0.01) }
            c.change(pipeline)
        }
        for (c, decoder, pipeline, _) in running {
            XCTAssertTrue(spin { next.allSatisfy { url in decoder.calls(.screen).contains { $0.url == url && $0.end != nil } } }, c.what)
            let calls = decoder.calls(.screen).filter { next.contains($0.url) }
            XCTAssertLessThan(calls.compactMap { $0.end.map { end in Double(end - calls[0].start) / 1e6 } }.max() ?? .infinity, 10_000,
                              "\(c.what): one after another")
            _ = pipeline
        }
    }

    /// A closed window (horizons of 0) decodes nothing ahead however long it stays closed, and wakes for nothing; opened
    /// again on the photo it was closed on, it has the photo's neighbours decoded without a step.
    func testAClosedWindowDecodesNothingAheadUntilItOpens() {
        let decoder = FakeDecoder(), files = makeFiles(40)
        let pipeline = makeResting(decoder) { ($0.tuning.screenHorizonMs, $0.tuning.previewHorizonMs) = (0, 0) }
        var plans = 0
        pipeline.prefetchHints = { _ in plans += 1; return [] }
        pipeline.setFiles(files, index: 20)
        XCTAssertTrue(spin { self.has(pipeline, files[20], .screen) })
        spin(for: 0.3)
        let planned = plans
        spin(for: 1)
        XCTAssertEqual(sharp(pipeline, files, around: 20), [0])
        XCTAssertEqual(plans, planned, "a closed window plans")
        var open = pipeline.config
        Self.shorten(&open.tuning)
        pipeline.updateConfig(open)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 20) == self.window }, "\(sharp(pipeline, files, around: 20))")
    }

    /// A neighbour that changes on disk while the user rests is decoded again, and nothing else is.
    func testANeighbourThatChangesDuringARestIsDecodedAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-rest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ i: Int, bytes: Int) throws {
            let url = folder.appendingPathComponent("\(i + 10).jpg")
            try Data(repeating: 0x5A, count: bytes).write(to: url)
            // Not written just now: that would be decoded again once it is quiet.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: url.path)
        }
        for i in 0..<20 { try write(i, bytes: 1000) }
        let decoder = FakeDecoder(), pipeline = makeResting(decoder)
        var files = try FolderScanner.scan(folder)
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 10) == self.window }, "\(sharp(pipeline, files, around: 10))")
        spin(for: 0.1)
        let before = decoder.calls(.screen).count
        try write(11, bytes: 2000)
        files = try FolderScanner.scan(folder)
        pipeline.setFiles(files, index: 10)
        XCTAssertFalse(has(pipeline, files[11], .screen), "the old version's pixels")
        XCTAssertTrue(spin { self.has(pipeline, files[11], .screen) }, "the new version was not decoded")
        XCTAssertEqual(decoder.calls(.screen).dropFirst(before).map(\.url), [files[11].url])
    }

    /// Listings that may be one of many (an import) bring a photo next to the one on screen each: for a user who rests they
    /// are decoded once the folder is quiet, the ones still next to it alone. A set that is no such listing is not waited with.
    func testPhotosThatComeOneAfterAnotherAreDecodedOnceTheFolderIsQuiet() {
        let decoder = FakeDecoder(), all = makeFiles(40)
        let pipeline = makeResting(decoder) { $0.tuning.quietMs = 1000 }
        var files = Array(all[0...10] + all[30...])
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 10) == self.window }, "\(sharp(pipeline, files, around: 10))")
        spin(for: 0.1)
        let before = decoder.calls(.screen).count
        let decoded = { Set(decoder.calls(.screen).dropFirst(before).map(\.url)) }
        var last = Trace.now(), waited = false
        for k in (15...20).reversed() {  // each in front of the one before
            waited = waited || Trace.ms(since: last) > 900  // this Mac held the test up: the folder was quiet meanwhile
            files.insert(all[k], at: 11)
            pipeline.setFiles(files, index: 10, keepingDirection: true, oneOfMany: true)
            last = Trace.now()
            spin(for: 0.1)
        }
        waited = waited || Trace.ms(since: last) > 900
        if !waited { XCTAssertEqual(decoded(), [], "a photo was decoded as it came") }
        XCTAssertTrue(spin { self.sharp(pipeline, files, around: 10).starts(with: self.window) }, "not decoded once quiet")
        if !waited {
            XCTAssertGreaterThanOrEqual(Trace.ms(since: last), 990, "decoded before the folder was quiet")
            XCTAssertEqual(decoded(), Set(all[15...17].map(\.url)))
        }

        files.insert(all[14], at: 11)
        pipeline.setFiles(files, index: 10, keepingDirection: true, oneOfMany: true)
        files.insert(all[13], at: 11)
        last = Trace.now()
        pipeline.setFiles(files, index: 10)
        XCTAssertTrue(spin { self.has(pipeline, all[13], .screen) })
        XCTAssertLessThan(Trace.ms(since: last), 900, "a set of the app's own waited for the folder")

        // A step ends the wait: from there on the pace is the step's.
        files.insert(all[12], at: 11)
        pipeline.setFiles(files, index: 10, keepingDirection: true, oneOfMany: true)
        pipeline.navigate(to: 11, isRepeat: false)
        spin(for: 1.1)
        XCTAssertEqual(pipeline.navigation.neighboursSince, pipeline.navigation.lastNav)
    }
}
