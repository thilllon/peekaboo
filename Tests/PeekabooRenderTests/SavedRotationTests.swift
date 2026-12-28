import ImageIO
import Metal
import QuartzCore
import XCTest
@testable import PeekabooCore
@testable import PeekabooRender

/// A photo whose file took the rotation it is shown with (#126): not a pixel of the view changes, and nothing is drawn anew.
final class SavedRotationTests: XCTestCase {
    private var pool: PixelBufferPool!
    private static let orientations = (1...8).map { CGImagePropertyOrientation(rawValue: $0)! }

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        pool = PixelBufferPool(device: device)
    }

    /// No two of its eight orientations look the same.
    private func image(_ orientation: CGImagePropertyOrientation = .up, rawSource: RAWSource? = nil) -> DecodedImage {
        let width = 600, height = 400
        let pixels = pool.make(width: width, height: height, layout: .bgra8, alpha: .opaque,
                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
        let base = pixels.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let at = y * pixels.bytesPerRow + x * 4
                base[at] = UInt8(x * 255 / width)
                base[at + 1] = UInt8(y * 255 / height)
                base[at + 2] = x / 20 % 2 == y / 20 % 3 ? 220 : 30
                base[at + 3] = 255
            }
        }
        let isOnItsSide = orientation.rawValue >= 5
        return DecodedImage(pixels: pixels, tier: .full, fullWidth: isOnItsSide ? height : width,
                            fullHeight: isOnItsSide ? width : height, orientation: orientation, isHDR: false, decodeNanos: 0,
                            rawSource: rawSource)
    }

    private func renderer() -> Renderer {
        let renderer = Renderer(layer: CAMetalLayer(), monitorsMemoryPressure: false)
        renderer.setViewSize(CGSize(width: 330, height: 210), backingScale: 1)
        return renderer
    }

    private func spin(until condition: () -> Bool) -> Bool {
        let deadline = giveUp(after: 5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return condition()
    }

    private func picture(_ renderer: Renderer) throws -> [UInt8] {
        let texture = try XCTUnwrap(renderer.renderOffscreen(format: .bgra8Unorm))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&bytes, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        return bytes
    }

    /// Every rotation and flip of every orientation a file can have, at fit and zoomed in off the middle.
    func testNothingOnScreenChanges() throws {
        for orientation in Self.orientations {
            let image = image(orientation), renderer = renderer()
            for zoomed in [false, true] {
                for user in 0..<16 {
                    renderer.setImage(nil, key: nil)
                    renderer.setImage(image, key: "photo")
                    XCTAssertTrue(spin { renderer.isPyramidComplete(for: image) })
                    renderer.setOrientation(quarterTurns: user % 4, flippedHorizontally: user & 4 != 0, flippedVertically: user & 8 != 0)
                    if zoomed { renderer.setZoom(.scale(0.8), anchor: CGPoint(x: 60, y: 50)) }
                    let before = try picture(renderer), size = renderer.sharedView, turn = renderer.userOrientation
                    let state = "\(orientation.rawValue), \(user), zoomed \(zoomed)"

                    renderer.imageTook(turn)
                    XCTAssertEqual(renderer.userOrientation, .up, state)
                    let shown = try XCTUnwrap(renderer.image)
                    XCTAssertEqual(shown.orientation, orientation.turned(by: turn), state)
                    XCTAssertEqual(shown.fullWidth > shown.fullHeight, shown.orientation.rawValue < 5, state)
                    XCTAssertTrue(shown.pixels === image.pixels, state)
                    XCTAssertEqual(try picture(renderer), before, state)
                    XCTAssertFalse(renderer.lastFrameRasterised, state)
                    XCTAssertEqual(renderer.sharedView, size, state)

                    // Taken back, the view has the rotation again.
                    renderer.imageTook(turn.inverse)
                    XCTAssertEqual(renderer.userOrientation, turn, state)
                    XCTAssertEqual(renderer.image?.orientation, orientation, state)
                    XCTAssertEqual(try picture(renderer), before, state)
                    XCTAssertFalse(renderer.lastFrameRasterised, state)

                    // The file opened again looks as it was saved.
                    guard !zoomed else { continue }
                    let reopened = self.renderer(), decoded = image.turned(by: turn)
                    reopened.setImage(decoded, key: "photo")
                    XCTAssertTrue(spin { reopened.isPyramidComplete(for: decoded) })
                    XCTAssertEqual(try picture(reopened), before, state)
                }
            }
        }
    }

    /// The user turned it on while its file took the first rotation: what came since is still the view's own.
    func testARotationMeanwhileIsLeft() throws {
        for first in 0..<16 {
            for then in 0..<16 {
                let image = image(), renderer = renderer()
                renderer.setImage(image, key: "photo")
                func turn(_ user: Int) {
                    if user & 4 != 0 { renderer.flip(horizontal: true) }
                    for _ in 0..<user % 4 { renderer.rotate(clockwise: true) }
                    if user & 8 != 0 { renderer.flip(horizontal: false) }
                }
                turn(first)
                let saved = renderer.userOrientation
                turn(then)
                let whole = renderer.userOrientation
                renderer.imageTook(saved)
                XCTAssertEqual(saved.turned(by: renderer.userOrientation), whole, "\(first), \(then)")
                XCTAssertEqual(renderer.image?.orientation.turned(by: renderer.userOrientation), whole, "\(first), \(then)")
            }
        }
    }

    /// Not turned by the user since it came on screen: it is shown as its file has it, from the next frame on. Turned and turned
    /// back it stays, also in the renderer that shows it next.
    func testAPhotoShownAgainTurnsWithItsFile() throws {
        for orientation in Self.orientations {
            for turn in Self.orientations {
                let image = image(orientation), renderer = renderer()
                renderer.setImage(image, key: "photo")
                renderer.rotate(clockwise: true)
                renderer.setImage(self.image(), key: "another")
                renderer.setImage(image, key: "photo")
                XCTAssertFalse(renderer.isTurnedByUser)
                let before = try picture(renderer), state = "\(orientation.rawValue), \(turn.rawValue)"
                XCTAssertEqual(renderer.imageTook(turn), turn != .up, state)
                XCTAssertEqual(renderer.userOrientation, .up, state)
                XCTAssertEqual(renderer.image?.orientation, orientation.turned(by: turn), state)
                let fresh = self.renderer()
                fresh.setImage(image.turned(by: turn), key: "photo")
                XCTAssertEqual(try picture(renderer), try picture(fresh), state)
                XCTAssertEqual(try picture(renderer) == before, turn == .up, state)

                renderer.rotate(clockwise: true)
                renderer.rotate(clockwise: false)
                let next = self.renderer(), turned = try picture(renderer)
                next.setImage(renderer.image, key: "photo")
                next.setOrientation(quarterTurns: renderer.quarterTurns, flippedHorizontally: renderer.flippedHorizontally,
                                    flippedVertically: renderer.flippedVertically, byUser: renderer.isTurnedByUser)
                for renderer in [renderer, next] {
                    XCTAssertFalse(renderer.imageTook(turn), state)
                    XCTAssertEqual(try picture(renderer), turned, state)
                }
            }
        }
    }

    /// With the RAW of a pair on screen, which keeps its orientation when the JPEG takes one or gives it back, the view's rotation
    /// changes all the same: the RAW turns about its middle, as if the user had turned it.
    func testThePictureOfAPairsRAWTurnsWithTheView() throws {
        let raw = image(rawSource: .raw)
        for zoomed in [false, true] {
            for user in 1..<8 {
                func shown(_ take: (Renderer, CGImagePropertyOrientation) -> Void) throws -> [UInt8] {
                    let renderer = self.renderer()
                    renderer.setImage(raw, key: "photo")
                    XCTAssertTrue(spin { renderer.isPyramidComplete(for: raw) })
                    if zoomed { renderer.setZoom(.scale(0.8), anchor: CGPoint(x: 60, y: 50)) }
                    renderer.setOrientation(quarterTurns: user % 4, flippedHorizontally: user & 4 != 0, flippedVertically: false)
                    take(renderer, renderer.userOrientation)
                    XCTAssertEqual(renderer.image?.orientation, .up)
                    XCTAssertEqual(renderer.image?.fullWidth, raw.fullWidth)
                    return try picture(renderer)
                }
                var turned = CGImagePropertyOrientation.up
                let taken = try shown { renderer, turn in
                    turned = turn
                    renderer.imageTook(turn)
                    XCTAssertEqual(renderer.userOrientation, .up)
                }
                let reset = try shown { renderer, _ in
                    renderer.setOrientation(quarterTurns: 0, flippedHorizontally: false, flippedVertically: false)
                }
                XCTAssertEqual(taken, reset, "\(user), zoomed \(zoomed)")
                // And back, as an undo has it; a photo that was left since has nothing to get back, and its RAW is as it was.
                for wasLeft in [false, true] {
                    let renderer = renderer()
                    renderer.setImage(raw, key: "photo")
                    renderer.setOrientation(quarterTurns: 0, flippedHorizontally: false, flippedVertically: false, byUser: !wasLeft)
                    XCTAssertEqual(renderer.imageTook(turned.inverse), !wasLeft)
                    XCTAssertEqual(renderer.userOrientation, wasLeft ? .up : turned)
                    XCTAssertEqual(renderer.image?.orientation, .up)
                }
            }
        }
    }

    /// The user went on meanwhile: what is prepared of the photo is shown as its file is by now, and is not made again.
    func testAPreparedImageIsTurned() throws {
        let photo = image(), other = image(.down), renderer = renderer()
        renderer.setImage(other, key: "other")
        renderer.prepare(photo)
        XCTAssertTrue(spin { renderer.isPyramidComplete(for: photo) })
        let made = renderer.preparedStats.made
        for turned in [photo.turned(by: .right), photo.turned(by: .upMirrored)] {
            renderer.prepare(turned)
            renderer.setImage(turned, key: "photo")
            let shown = try picture(renderer)
            XCTAssertEqual(renderer.preparedStats.made, made)
            let own = self.renderer()
            own.setImage(turned, key: "photo")
            XCTAssertTrue(spin { own.isPyramidComplete(for: turned) })
            XCTAssertEqual(shown, try picture(own))
            renderer.setImage(other, key: "other")
        }
    }
}
