import AppKit
import Carbon.HIToolbox
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore
@testable import PeekabooRender

/// The face zoom (#105): `zoom.face` (`shift+f`) zooms to 100 % on the first face of the photo, left to right, and again
/// on the next; faces are looked for in the background around the photo on screen (the viewer's detector is replaced
/// here: `FaceDetectorTests` runs Vision on real portraits), and `[view] face_zoom = false` looks for none.
final class FaceZoomTests: ViewerTestCase {
    private final class Detector: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let faces: [CGRect]
        init(_ faces: [CGRect]) { self.faces = faces }
        var searches: Int { lock.withLock { count } }
        var detect: FaceIndex.Detect {
            { _ in
                self.lock.withLock { self.count += 1 }
                return self.faces
            }
        }
    }

    /// Two faces near the middle of a 4000 × 3000 photo, where 100 % can centre either.
    private static let faces = [CGRect(x: 0.3, y: 0.4, width: 0.06, height: 0.08), CGRect(x: 0.58, y: 0.5, width: 0.05, height: 0.07)]

    private func makeFaceViewer(_ detector: Detector, toml: String? = nil) throws -> ViewerWindowController {
        let viewer = try makeViewer(toml: toml)
        viewer.detectFaces = detector.detect
        return viewer
    }

    private func index(_ viewer: ViewerWindowController) -> FaceIndex? { property(viewer, "faceIndexMade") }

    private func faces(_ viewer: ViewerWindowController, _ url: URL) -> [CGRect]? {
        guard let index = index(viewer), let file = viewer.pipeline.files.first(where: { $0.url == url }) else { return nil }
        return index.faces(of: file)
    }

    private func assertCentred(_ viewer: ViewerWindowController, on face: CGRect, line: UInt = #line) {
        let r = renderer(viewer)
        XCTAssertEqual(r.zoomMode, .scale(1), line: line)
        XCTAssertEqual(r.centerInPicture.x, face.midX, accuracy: 1e-6, line: line)
        XCTAssertEqual(r.centerInPicture.y, face.midY, accuracy: 1e-6, line: line)
    }

    /// `shift+f` zooms to the first face, then the next, round to the first; after fit it starts over. The faces stay
    /// where they are in the picture when the view is turned. View › Zoom to Next Face shows the key, the help lists it
    /// under Zoom.
    func testTheKeyZoomsToEachFaceInTurn() throws {
        XCTAssertEqual(KeyLabels.menuChord(for: .zoomFace, in: Keymap.default), KeyChord(key: "f", modifiers: .shift))
        XCTAssertEqual(KeyLabels.title(.zoomFace), "Zoom to Next Face")
        let help = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == "Zoom" })
        XCTAssertTrue(help.lines.contains { $0.title == "Zoom to Next Face" }, "\(help.lines)")
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let viewMenu = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        XCTAssertTrue(viewMenu.items.contains { ($0.representedObject as? ActionBox)?.action == .zoomFace })

        let detector = Detector(Self.faces)
        let viewer = try makeFaceViewer(detector)
        let url = writeImage(folder.appendingPathComponent("a.jpg"), width: 4000, height: 3000, gray: 0.4)
        openAndWait(viewer, [url])
        XCTAssertTrue(spin(10) { self.faces(viewer, url) != nil }, "the faces were not looked for")
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_F, characters: "F", modifiers: .shift)))
        assertCentred(viewer, on: Self.faces[0])
        XCTAssertEqual(toastText(viewer), "Face 1 of 2")
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_F, characters: "F", modifiers: .shift)),
                      "zoomed in: the zoomed table falls back to it")
        assertCentred(viewer, on: Self.faces[1])
        XCTAssertEqual(toastText(viewer), "Face 2 of 2")
        viewer.perform(.zoomFace)
        assertCentred(viewer, on: Self.faces[0])
        viewer.perform(.zoomFace)
        assertCentred(viewer, on: Self.faces[1])
        viewer.perform(.zoomFit)
        viewer.perform(.zoomFace)
        assertCentred(viewer, on: Self.faces[0])
        viewer.perform(.rotateClockwise)
        viewer.perform(.zoomFace)
        assertCentred(viewer, on: Self.faces[1])
        XCTAssertEqual(detector.searches, 1, "the photo was searched again")
    }

    /// The photo on screen and the two on each side are searched, once each, and no other; moving on searches the new
    /// ones only.
    func testFacesAreLookedForAroundThePhotoOnScreen() throws {
        let detector = Detector(Self.faces)
        let viewer = try makeFaceViewer(detector)
        let urls = writeSequence(10)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(10) { (0...2).allSatisfy { self.faces(viewer, urls[$0]) != nil } })
        spin(0.3)
        XCTAssertEqual(detector.searches, 3)
        XCTAssertTrue((3..<10).allSatisfy { faces(viewer, urls[$0]) == nil })
        viewer.perform(.jump(4))
        XCTAssertTrue(spin(10) { (2...6).allSatisfy { self.faces(viewer, urls[$0]) != nil } }, "around img04")
        spin(0.3)
        XCTAssertEqual(detector.searches, 7, "a photo searched twice, or one outside the window")
        XCTAssertTrue((7..<10).allSatisfy { faces(viewer, urls[$0]) == nil })
    }

    /// A key pressed before the faces were found looks for those of the photo on screen at once (other searches wait for
    /// the pipeline, which is held here) and zooms when they land.
    func testAKeyBeforeTheFacesAreFoundZoomsOnceTheyAre() throws {
        let detector = Detector(Self.faces)
        let viewer = try makeFaceViewer(detector)
        viewer.pipeline.holdsIdleWork = true
        let urls = writeSequence(5, width: 4000, height: 3000)
        openAndWait(viewer, [urls[1]])
        spin(0.3)
        XCTAssertEqual(detector.searches, 0, "a search while idle work is held")
        viewer.perform(.zoomFace)
        XCTAssertTrue(spin(10) { renderer(viewer).zoomMode == .scale(1) }, "the key's zoom did not follow")
        assertCentred(viewer, on: Self.faces[0])
        XCTAssertEqual(detector.searches, 1)
        XCTAssertNotNil(faces(viewer, urls[1]))
        XCTAssertNil(faces(viewer, urls[0]), "a search the pipeline holds ran")
        viewer.pipeline.holdsIdleWork = false
    }

    /// Searches still waiting for photos the user skimmed past are dropped: they never run; the photos around the one the
    /// skim stopped at are searched.
    func testASkimDropsTheSearchesItLeavesBehind() throws {
        let detector = Detector(Self.faces)
        let viewer = try makeFaceViewer(detector)
        viewer.pipeline.holdsIdleWork = true
        let urls = writeSequence(14)
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(10) { (self.index(viewer)?.waitingSearches ?? 0) == 3 }, "img00 to img02 were not queued")
        for _ in 0..<7 {
            viewer.perform(.next, isRepeat: true)
            spin(0.033)
        }
        XCTAssertTrue(spin(10) { !viewer.pipeline.isSkimming })
        XCTAssertTrue(spin(10) { (self.index(viewer)?.waitingSearches ?? 0) == 5 }, "img05 to img09 were not queued")
        viewer.pipeline.holdsIdleWork = false
        XCTAssertTrue(spin(10) { (5...9).allSatisfy { self.faces(viewer, urls[$0]) != nil } })
        spin(0.3)
        XCTAssertEqual(detector.searches, 5, "a search left behind ran")
        XCTAssertTrue((0...2).allSatisfy { faces(viewer, urls[$0]) == nil })
    }

    /// A photo without faces says so and stays as it is.
    func testAPhotoWithoutFacesSaysSo() throws {
        let viewer = try makeFaceViewer(Detector([]))
        let url = writeImage(folder.appendingPathComponent("a.jpg"), width: 4000, height: 3000, gray: 0.4)
        openAndWait(viewer, [url])
        XCTAssertTrue(spin(10) { self.faces(viewer, url) != nil })
        viewer.perform(.zoomFace)
        XCTAssertTrue(renderer(viewer).zoomMode.isFit)
        XCTAssertEqual(toastText(viewer), "No faces found")
    }

    /// `[view] face_zoom = false`: nothing is looked for (no index is even made), and the key says the setting is off.
    func testTheSettingTurnsTheSearchOff() throws {
        let detector = Detector(Self.faces)
        let viewer = try makeFaceViewer(detector, toml: "[view]\nface_zoom = false\n")
        let urls = writeSequence(3, width: 4000, height: 3000)
        openAndWait(viewer, [urls[0]])
        spin(0.5)
        viewer.perform(.zoomFace)
        XCTAssertEqual(toastText(viewer), "Face zoom is off ([view] face_zoom)")
        XCTAssertTrue(renderer(viewer).zoomMode.isFit)
        XCTAssertNil(index(viewer))
        XCTAssertEqual(detector.searches, 0)
    }
}
