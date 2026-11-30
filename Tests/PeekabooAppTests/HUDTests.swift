import AppKit
import Metal
import QuartzCore
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
import PeekabooRender

final class HUDTests: XCTestCase {
    /// The info overlay's boxes are Metal textures (`HUD` takes the render context's device).
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
    }

    private func text(_ hud: HUD, _ box: String) -> String? {
        guard let box = Mirror(reflecting: hud).children.first(where: { $0.label == box })?.value,
              let layer = Mirror(reflecting: box).children.first(where: { $0.label == "text" })?.value as? CATextLayer
        else { return nil }
        return (layer.string as? NSAttributedString)?.string
    }

    private func rows(_ n: Int) -> [HUDContent.Row] {
        [.init(label: "Camera", value: "FUJIFILM X100V"), .init(label: "Lens", value: "23 mm f/2"),
         .init(label: "Exposure", value: "23 mm  f/5.6  1/500 s  ISO 160"), .init(label: "Date", value: "2026-11-24 14:03"),
         .init(label: "Profile", value: "Display P3"), .init(label: "Format", value: "HEIC · HDR gain map"),
         .init(label: "Pixels", value: "6240×4160 (26.0 MP)"), .init(label: "Size", value: "\(n) MB"),
         .init(label: "Shown", value: "screen 3456×2304")]
    }

    /// Runs the main run loop until the boxes being drawn off the main thread have landed.
    @discardableResult
    private func settle(_ hud: HUD, _ seconds: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) } while hud.isDrawing && Date() < deadline
        return !hud.isDrawing
    }

    /// A zoom gesture changes only the info line (its zoom %), at every event: the details box (full mode) is drawn
    /// once per rows, never again for a zoom; each box is drawn off the main thread, which only looks it up.
    func testZoomUpdatesDoNotDrawUnchangedDetails() throws {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 1200, height: 800), topInset: 0, scale: 2)
        hud.mode = .full
        func line(_ zoom: Int) -> String { "IMG_0042.HEIC  ·  42/120  ·  6240×4160  ·  Zoom \(zoom)%" }
        hud.setContent(HUDContent(line: line(50), details: rows(1)))
        XCTAssertTrue(settle(hud))
        XCTAssertEqual(hud.shownText.line, line(50))
        XCTAssertEqual(hud.shownText.details, rows(1))
        let drawn = hud.boxesDrawn
        var times: [Double] = []
        for zoom in 51...70 {
            let started = Trace.now()
            hud.setContent(HUDContent(line: line(zoom), details: rows(1)))
            times.append(Trace.ms(since: started) * 1000)
            XCTAssertTrue(settle(hud))
            XCTAssertEqual(hud.shownText.line, line(zoom), "the new zoom % is shown once drawn")
        }
        XCTAssertEqual(hud.boxesDrawn - drawn, 20, "one line drawn per zoom, the details never again")
        print(String(format: "HUD update on the main thread: %.1f µs (median of a zoom-%% change, its box drawn off it)",
                     times.sorted()[times.count / 2]))
        // A zoom back to a value drawn before draws nothing: it is still there.
        hud.setContent(HUDContent(line: line(60), details: rows(1)))
        XCTAssertFalse(hud.isDrawing, "a line drawn before was drawn again")
        XCTAssertEqual(hud.shownText.line, line(60), "shown in the same turn")

        // The boxes still show the latest content, also after a resize and a mode round trip.
        hud.setContent(HUDContent(line: "b.jpg  ·  2/3  ·  50 %", details: [rows(7)[7]]))
        XCTAssertTrue(settle(hud))
        XCTAssertEqual(hud.shownText.line, "b.jpg  ·  2/3  ·  50 %")
        XCTAssertEqual(hud.shownText.details, [rows(7)[7]])
        hud.layout(size: CGSize(width: 900, height: 700), topInset: 0, scale: 2)
        hud.mode = .minimal
        XCTAssertNil(hud.shownText.details, "minimal: no details")
        hud.setContent(HUDContent(line: "c.jpg  ·  3/3  ·  50 %", details: [rows(9)[7]]))
        hud.mode = .full
        XCTAssertTrue(settle(hud))
        XCTAssertEqual(hud.shownText.line, "c.jpg  ·  3/3  ·  50 %")
        XCTAssertEqual(hud.shownText.details, [rows(9)[7]])
        hud.mode = .off
        XCTAssertNil(hud.shownText.line, "off: nothing")
        hud.mode = .minimal
        hud.hidesAll = true
        XCTAssertNil(hud.shownText.line, "hidden: nothing")
        hud.hidesAll = false
        XCTAssertEqual(hud.shownText.line, "c.jpg  ·  3/3  ·  50 %", "shown again at once (drawn before)")
    }

    /// Another backing scale (the window moved to another screen): the boxes drawn for the old one stay in the frame,
    /// scaled to the new one, so the line never leaves it, until the boxes drawn at the new scale land.
    func testAScaleChangeDrawsTheBoxesAgain() throws {
        let hud = HUD(parent: CALayer())
        var overlay: [Renderer.OverlayBox] = []
        hud.onOverlay = { overlay = $0 }
        hud.layout(size: CGSize(width: 800, height: 600), topInset: 0, scale: 2)
        hud.setContent(HUDContent(line: "a.jpg  ·  1/3  ·  4000×3000  ·  Zoom 20%"))
        XCTAssertTrue(settle(hud))
        XCTAssertEqual(overlay.first?.text.width, Int((hud.shownFrames.line?.width ?? 0) * 2))
        hud.layout(size: CGSize(width: 800, height: 600), topInset: 0, scale: 1)
        // Until the box of the new scale lands, the one of the old scale shows, scaled to where the new one goes.
        let before = try XCTUnwrap(overlay.first, "the line left the frame")
        XCTAssertEqual(before.text.width, Int((hud.shownFrames.line?.width ?? 0) * 2), "the box drawn at scale 2")
        XCTAssertEqual(before.textScale, 2)
        XCTAssertEqual(before.rect.maxY, 600 - 12, accuracy: 0.01)
        XCTAssertTrue(settle(hud))
        let frame = try XCTUnwrap(hud.shownFrames.line)
        XCTAssertEqual(overlay.first?.text.width, Int(frame.width), "drawn at scale 1")
        XCTAssertEqual(overlay.first?.textScale, 1)
        XCTAssertEqual(overlay.first?.rect.maxY ?? 0, 600 - 12, accuracy: 0.01)
    }

    private func box(_ hud: HUD, _ name: String) -> CALayer? {
        guard let box = Mirror(reflecting: hud).children.first(where: { $0.label == name })?.value else { return nil }
        return Mirror(reflecting: box).children.first { $0.label == "box" }?.value as? CALayer
    }

    /// The badge (auto-advance, #101) sits at the other end of the info line's row, and the line keeps clear of it; it
    /// shows with the line only (not while the HUD is off or hidden, nor without an image).
    func testTheBadgeSitsAtTheOtherEndOfTheLineAndHidesWithIt() throws {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 600, height: 400), topInset: 0, scale: 2)
        let long = String(repeating: "IMG_0042.jpg  ·  42/5000  ·  ", count: 6)
        hud.setContent(HUDContent(line: long))
        XCTAssertTrue(settle(hud))
        let badge = try XCTUnwrap(box(hud, "badge"))
        XCTAssertTrue(badge.isHidden)
        var info = try XCTUnwrap(hud.shownFrames.line)
        XCTAssertEqual(info.maxX, 600 - 12, accuracy: 1, "the long line takes the row")
        hud.setContent(HUDContent(line: long, badge: "Auto-advance →"))
        XCTAssertTrue(settle(hud))
        info = try XCTUnwrap(hud.shownFrames.line)
        XCTAssertEqual(text(hud, "badge"), "Auto-advance →")
        XCTAssertFalse(badge.isHidden)
        XCTAssertEqual(badge.frame.maxX, 600 - 12, accuracy: 0.5)
        XCTAssertEqual(badge.frame.minY, info.minY, accuracy: 0.5, "on the line's row")
        XCTAssertLessThanOrEqual(info.maxX, badge.frame.minX - 8, "the line keeps clear of the badge")
        for (mode, hidesAll, hidden) in [(AppConfig.HUDMode.off, false, true), (.full, false, false), (.minimal, true, true),
                                         (.minimal, false, false)] {
            hud.mode = mode
            hud.hidesAll = hidesAll
            XCTAssertEqual(badge.isHidden, hidden, "\(mode), hides all \(hidesAll)")
            XCTAssertEqual(hud.shownText.line == nil, hidden, "the line with the badge: \(mode), hides all \(hidesAll)")
        }
        hud.setContent(HUDContent(line: "", badge: "Auto-advance →"))
        XCTAssertTrue(badge.isHidden, "no image, no badge")
        XCTAssertNil(hud.shownText.line, "no image, no line")
        hud.setContent(HUDContent(line: "b.jpg", badge: "Auto-advance ←"))
        XCTAssertEqual(text(hud, "badge"), "Auto-advance ←")
        hud.setContent(HUDContent(line: "b.jpg"))
        XCTAssertTrue(badge.isHidden)
    }

    /// The text layer of the badge box `name` (`badge`: the one shown last; `spareBadge`: the other).
    private func badgeText(_ hud: HUD, _ name: String) -> CATextLayer? {
        guard var box = Mirror(reflecting: hud).children.first(where: { $0.label == name })?.value else { return nil }
        // An optional box (the spare) reflects as its one child.
        if Mirror(reflecting: box).displayStyle == .optional {
            guard let some = Mirror(reflecting: box).children.first?.value else { return nil }
            box = some
        }
        return Mirror(reflecting: box).children.first { $0.label == "text" }?.value as? CATextLayer
    }

    private func string(_ layer: CATextLayer?) -> String? { (layer?.string as? NSAttributedString)?.string }

    /// The badge is measured and drawn only when its text is new to it, never at an update that keeps it: a badge that
    /// turns back and forth (`Auto-advance ←` / `→` at each step of an A/B comparison) swaps two boxes, drawn once
    /// each. Sentinel strings stand in the text layers, and only a new drawing would replace them. The µs are printed,
    /// not asserted.
    func testTheBadgeIsDrawnOnlyWhenItsTextIsNew() throws {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 1200, height: 800), topInset: 0, scale: 2)
        var n = 0
        func update(_ badge: String?) {
            n += 1
            hud.setContent(HUDContent(line: "IMG_\(4000 + n).jpg  ·  \(n)/5000  ·  Picks 37/40  ·  Zoom 25%", badge: badge))
        }
        let right = "Auto-advance →", left = "Auto-advance ←"
        update(right)
        let first = try XCTUnwrap(badgeText(hud, "badge"))
        XCTAssertEqual(string(first), right)
        first.string = NSAttributedString(string: "sentinel →")
        for _ in 0..<20 { update(right) }
        XCTAssertEqual(string(first), "sentinel →", "the badge was drawn again for the same text")
        XCTAssertTrue(badgeText(hud, "badge") === first)
        XCTAssertNil(badgeText(hud, "spareBadge"), "a second box for one text")
        // Turned: the other box takes the text, the first one hides and keeps its own.
        update(left)
        let second = try XCTUnwrap(badgeText(hud, "badge"))
        XCTAssertFalse(second === first, "one box for both texts: it is drawn again at every turn")
        XCTAssertEqual(string(second), left)
        XCTAssertEqual(first.superlayer?.isHidden, true)
        XCTAssertEqual(second.superlayer?.isHidden, false)
        second.string = NSAttributedString(string: "sentinel ←")
        for _ in 0..<5 {
            update(right)
            XCTAssertTrue(badgeText(hud, "badge") === first)
            XCTAssertEqual(string(first), "sentinel →", "turned back: drawn again")
            XCTAssertEqual([first.superlayer?.isHidden, second.superlayer?.isHidden], [false, true])
            update(left)
            XCTAssertTrue(badgeText(hud, "badge") === second)
            XCTAssertEqual(string(second), "sentinel ←", "turned back: drawn again")
            XCTAssertEqual([first.superlayer?.isHidden, second.superlayer?.isHidden], [true, false])
        }
        // Hidden with the line and shown again: nothing to draw.
        hud.mode = .off
        XCTAssertEqual(second.superlayer?.isHidden, true)
        hud.mode = .minimal
        XCTAssertEqual(second.superlayer?.isHidden, false)
        XCTAssertEqual(string(second), "sentinel ←")
        // A third text goes into the box of the text before the last; another width measures the badge again.
        update("Auto-advance ↓")
        XCTAssertTrue(badgeText(hud, "badge") === first)
        XCTAssertEqual(string(first), "Auto-advance ↓")
        XCTAssertEqual(string(second), "sentinel ←")
        first.string = NSAttributedString(string: "sentinel ↓")
        hud.layout(size: CGSize(width: 900, height: 700), topInset: 0, scale: 2)
        XCTAssertEqual(string(first), "Auto-advance ↓", "another width: the badge is measured again")
        update(left)
        XCTAssertTrue(badgeText(hud, "badge") === second)
        XCTAssertEqual(string(second), left, "measured for the old width: drawn again")

        // The cost of an update (a detached HUD, nothing committed): printed only, as timing asserts fail under load.
        func time(_ badge: (Int) -> String?) -> Double {
            var times: [Double] = []
            for i in 0..<300 {
                let started = Trace.now()
                hud.setContent(HUDContent(line: "IMG_\(4000 + i).jpg  ·  \(42 + i)/5000  ·  Picks 37/40  ·  6240×4160",
                                          badge: badge(i)))
                times.append(Trace.ms(since: started) * 1000)
            }
            return times.dropFirst(50).sorted()[125]
        }
        _ = time { _ in nil }
        let without = time { _ in nil }, constant = time { _ in right }, turning = time { $0 % 2 == 0 ? right : left }
        print(String(format: "HUD update: %.1f µs without the badge, %.1f µs with it, %.1f µs with it turning at "
                     + "every update (medians)", without, constant, turning))
    }
}
