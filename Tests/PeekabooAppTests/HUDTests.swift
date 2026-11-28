import AppKit
import QuartzCore
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

final class HUDTests: XCTestCase {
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

    /// Seconds for `count` HUD updates in full mode.
    private func time(_ hud: HUD, count: Int, rowsChange: Bool) -> Double {
        let start = Trace.now()
        for i in 0..<count {
            hud.setContent(HUDContent(line: "IMG_0042.HEIC  ·  42/120  ·  6240×4160  ·  \(i % 2 == 0 ? 50 : 51) %",
                                      details: rows(rowsChange ? i : 0)))
        }
        return Trace.ms(since: start) / 1000
    }

    /// A zoom gesture changes only the info line (its zoom %), at every event: the multi-line details box (the
    /// costly TextKit measurement) is laid out only when its rows change, or the HUD's size does.
    func testZoomUpdatesDoNotLayOutUnchangedDetails() throws {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 1200, height: 800), topInset: 0, scale: 2)
        hud.mode = .full
        _ = time(hud, count: 20, rowsChange: true)  // warm up fonts and TextKit
        let changing = time(hud, count: 200, rowsChange: true)
        let zoomOnly = time(hud, count: 200, rowsChange: false)
        print(String(format: "HUD update: %.1f µs with new details rows, %.1f µs for a zoom-%% change",
                     changing / 200 * 1e6, zoomOnly / 200 * 1e6))
        XCTAssertLessThan(zoomOnly, changing / 2, "unchanged details were laid out again at every update")

        // The boxes still show the latest content, also after a resize and a mode round trip.
        hud.setContent(HUDContent(line: "b.jpg  ·  2/3  ·  50 %", details: [rows(7)[7]]))
        XCTAssertEqual(text(hud, "info"), "b.jpg  ·  2/3  ·  50 %")
        XCTAssertEqual(text(hud, "details"), "Size  7 MB")
        hud.layout(size: CGSize(width: 900, height: 700), topInset: 0, scale: 2)
        hud.mode = .minimal
        hud.setContent(HUDContent(line: "c.jpg  ·  3/3  ·  50 %", details: [rows(9)[7]]))
        hud.mode = .full
        XCTAssertEqual(text(hud, "details"), "Size  9 MB")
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
        let info = try XCTUnwrap(box(hud, "info")), badge = try XCTUnwrap(box(hud, "badge"))
        XCTAssertTrue(badge.isHidden)
        XCTAssertEqual(info.frame.maxX, 600 - 12, accuracy: 1, "the long line takes the row")
        hud.setContent(HUDContent(line: long, badge: "Auto-advance →"))
        XCTAssertEqual(text(hud, "badge"), "Auto-advance →")
        XCTAssertFalse(badge.isHidden)
        XCTAssertEqual(badge.frame.maxX, 600 - 12, accuracy: 0.5)
        XCTAssertEqual(badge.frame.minY, info.frame.minY, accuracy: 0.5, "on the line's row")
        XCTAssertLessThanOrEqual(info.frame.maxX, badge.frame.minX - 8, "the line keeps clear of the badge")
        for (mode, hidesAll, hidden) in [(AppConfig.HUDMode.off, false, true), (.full, false, false), (.minimal, true, true),
                                         (.minimal, false, false)] {
            hud.mode = mode
            hud.hidesAll = hidesAll
            XCTAssertEqual(badge.isHidden, hidden, "\(mode), hides all \(hidesAll)")
        }
        hud.setContent(HUDContent(line: "", badge: "Auto-advance →"))
        XCTAssertTrue(badge.isHidden, "no image, no badge")
        hud.setContent(HUDContent(line: "b.jpg", badge: "Auto-advance ←"))
        XCTAssertEqual(text(hud, "badge"), "Auto-advance ←")
        hud.setContent(HUDContent(line: "b.jpg"))
        XCTAssertTrue(badge.isHidden)
    }

    /// The badge is measured when its text changes, not at every update: a navigation with the badge on costs what one
    /// without it does.
    func testTheBadgeCostsNothingPerUpdate() {
        let hud = HUD(parent: CALayer())
        hud.layout(size: CGSize(width: 1200, height: 800), topInset: 0, scale: 2)
        func time(badge: String?) -> Double {
            var times: [Double] = []
            for i in 0..<300 {
                let started = Trace.now()
                hud.setContent(HUDContent(line: "IMG_\(4000 + i).jpg  ·  \(42 + i)/5000  ·  Picks 37/40  ·  6240×4160  ·  Zoom 25%",
                                          badge: badge))
                times.append(Trace.ms(since: started) * 1000)
            }
            return times.dropFirst(50).sorted()[125]
        }
        _ = time(badge: nil)
        let without = time(badge: nil), with = time(badge: "Auto-advance →")
        print(String(format: "HUD update: %.1f µs without the badge, %.1f µs with it (medians)", without, with))
        XCTAssertLessThan(with, 1.25 * without + 3, "the badge was measured again at every update")
    }
}
