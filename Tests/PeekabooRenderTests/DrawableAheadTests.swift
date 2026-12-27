import Metal
import QuartzCore
import XCTest
@testable import PeekabooRender

/// The drawable taken ahead for the next frame (#188): a frame never waits for two takes, a take for another size is
/// not waited for, and an idle or trimmed renderer holds none of its own.
final class DrawableAheadTests: XCTestCase {
    /// A layer whose `nextDrawable` can be held up (`delay`) or give none (`throttled`, as a throttled layer does after
    /// its second), and that counts the calls made on the main thread.
    private final class SlowLayer: CAMetalLayer, @unchecked Sendable {
        private let lock = NSLock()
        private var _delay = 0.0, _throttled = false, _mainCalls = 0, _calls = 0
        var delay: Double { get { lock.withLock { _delay } } set { lock.withLock { _delay = newValue } } }
        var throttled: Bool { get { lock.withLock { _throttled } } set { lock.withLock { _throttled = newValue } } }
        var mainCalls: Int { lock.withLock { _mainCalls } }
        var calls: Int { lock.withLock { _calls } }

        override func nextDrawable() -> CAMetalDrawable? {
            let (delay, throttled) = lock.withLock {
                _calls += 1
                if Thread.isMainThread { _mainCalls += 1 }
                return (_delay, _throttled)
            }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return throttled ? nil : super.nextDrawable()
        }
    }

    private var layer: SlowLayer!
    private var renderer: Renderer!

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        layer = SlowLayer()
        renderer = Renderer(layer: layer, monitorsMemoryPressure: false, context: .makeForTests())
        renderer.setViewSize(CGSize(width: 64, height: 48), backingScale: 1)
    }

    override func tearDown() {
        renderer = nil
        layer = nil
    }

    private func spin(_ seconds: Double, until done: () -> Bool) {
        let deadline = giveUp(after: seconds)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    }

    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Renders a frame; returns the ms the main thread spent in it.
    private func frame() -> Double {
        let start = Date()
        renderer.render()
        return Date().timeIntervalSince(start) * 1000
    }

    /// Two frames of a size on the main thread, then the next one's taken ahead.
    private func warmUp() {
        _ = frame()
        _ = frame()
        XCTAssertEqual(layer.mainCalls, 2, "the first two frames of a size take theirs on the main thread")
        spin(1) { self.layer.calls == 3 }
        XCTAssertEqual(layer.calls, 3, "the next frame's drawable is taken on the queue")
    }

    func testAFrameUsesTheDrawableTakenAhead() {
        warmUp()
        _ = frame()
        XCTAssertEqual(layer.mainCalls, 2, "the frame took the drawable taken ahead")
    }

    /// A throttled layer: a frame waits for the rest of the take on its way, not for a second take on the main thread;
    /// it is skipped, later frames do not wait at all, and the renderer asks for a frame once a drawable comes.
    func testAThrottledLayerNeverMakesAFrameWaitTwice() {
        warmUp()
        layer.throttled = true
        layer.delay = 0.3
        _ = frame()   // takes the one held; the take started after it gets none, after 0.3 s
        var asked = 0
        renderer.onNeedsDisplay = { asked += 1 }
        let first = frame()
        XCTAssertLessThan(first, 450, "waited once, for the take on its way")
        XCTAssertGreaterThan(first, 150, "the take on its way was waited for")
        XCTAssertEqual(layer.mainCalls, 2, "no take on the main thread after the one that came to nothing")
        XCTAssertLessThan(frame(), 50, "a frame while the retry is on its way is skipped at once")
        XCTAssertEqual(layer.mainCalls, 2)
        layer.throttled = false
        layer.delay = 0
        spin(2) { asked > 0 }
        XCTAssertEqual(asked, 1, "the skipped frame is asked for once a drawable comes")
        let calls = layer.calls
        _ = frame()
        XCTAssertEqual(layer.mainCalls, 2, "and drawn with it")
        spin(1) { self.layer.calls > calls }
    }

    /// After a resize the take ahead for the old size is not waited for: the frame takes its own at once.
    func testAResizeDoesNotWaitForTheTakeOfTheOldSize() {
        warmUp()
        layer.delay = 0.3   // the take started after this frame is slow
        _ = frame()
        spin(0.05)
        renderer.setViewSize(CGSize(width: 80, height: 60), backingScale: 1)
        layer.delay = 0
        XCTAssertLessThan(frame(), 150, "the take for the old size was waited for")
        XCTAssertEqual(layer.mainCalls, 3)
        spin(0.5)
    }

    /// A trim (memory pressure, the window closed) lets go of the drawable held: the next frame takes its own on the
    /// main thread, and so does the one after it (the first two frames after a trim, as after a resize).
    func testATrimLetsGoOfTheDrawableHeld() {
        warmUp()
        spin(0.3)
        _ = frame()
        XCTAssertEqual(layer.mainCalls, 2, "held however long the next frame takes")
        spin(1) { self.layer.calls == 4 }
        renderer.trim(critical: false)
        _ = frame()
        XCTAssertEqual(layer.mainCalls, 3, "a trim let go of the drawable held")
        spin(0.1)
        XCTAssertEqual(layer.calls, 5, "nothing taken ahead after the first frame since the trim")
    }
}
