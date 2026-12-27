import CoreGraphics
import CoreImage
import ImageIO
import XCTest
@testable import PeekabooCore

/// Which frame of a burst is the best (#132): the rule on made-up looks, and what a look sees in pixels.
final class BestFramesTests: PipelineTestCase {
    // MARK: The rule

    /// A scene in 24 × 16 cells: smooth, and like no other `scene`.
    private func cells(_ scene: Int = 0, movedBy move: (x: Int, y: Int) = (0, 0), light: Double = 1) -> [UInt8] {
        (0..<FrameLook.rows * FrameLook.columns).map { cell in
            let x = Double(cell % FrameLook.columns - move.x), y = Double(cell / FrameLook.columns - move.y)
            let wave = scene == 0 ? sin(x * 0.7) + cos(y * 0.9 + x * 0.2) : sin(y * 1.3 - x * 0.4) + cos(x * 1.1)
            return UInt8((100 + 40 * wave) * light)
        }
    }

    private func look(faces: Int = 0, closed: Int = 0, detail: Float = 0, whole: Float = 1, small: [UInt8]? = nil) -> FrameLook {
        FrameLook(faces: faces, closed: closed, detail: detail, whole: whole, wide: 1500, high: 1000, small: small ?? cells())
    }

    func testTheFewestClosedEyesWinAmongTheSharpFrames() {
        // Three people: the sharpest frame has two of them with closed eyes, the blurred one none.
        let looks = [look(faces: 3, closed: 2, detail: 1), look(faces: 3, closed: 1, detail: 0.72),
                     look(faces: 3, closed: 1, detail: 0.8), look(faces: 3, closed: 0, detail: 0.69)]
        XCTAssertEqual(BestFrames.judge(looks), [.outdone, .outdone, .best(of: 4), .outdone])
        // Open faces do not count, as how many are found goes up and down by itself.
        XCTAssertEqual(BestFrames.judge([look(faces: 2, detail: 0.9), look(faces: 5, detail: 0.8)]), [.best(of: 2), .outdone])
        // Of the frames all sharp, one with everybody's eyes open.
        XCTAssertEqual(BestFrames.judge([look(faces: 3, closed: 1, detail: 1), look(faces: 3, detail: 0.71)]), [.outdone, .best(of: 2)])
    }

    func testEqualFramesGoToTheEarlier() {
        XCTAssertEqual(BestFrames.judge([look(), look(), look()]), [.best(of: 3), .outdone, .outdone])
        let withFaces = [look(faces: 1, detail: 0.5, whole: 1), look(faces: 1, detail: 0.5, whole: 2)]
        XCTAssertEqual(BestFrames.judge(withFaces), [.best(of: 2), .outdone])
    }

    /// A face in half of the frames may be the detector's mistake: the sharpest picture wins, whatever its eyes. In more
    /// than half, faces decide, and a frame without one is not the best however sharp its background is.
    func testFacesDecideWhenMoreThanHalfOfTheFramesHaveOne() {
        var looks = [look(faces: 1, detail: 3, whole: 0.8), look(whole: 1), look(faces: 1, closed: 1, detail: 2, whole: 1.1), look(whole: 0.7)]
        XCTAssertFalse(BestFrames.facesDecide(in: [0, 1, 2, 3], of: looks))
        XCTAssertEqual(BestFrames.judge(looks), [.outdone, .outdone, .best(of: 4), .outdone])
        looks[1] = look(whole: 5)
        looks[3] = look(faces: 1, detail: 1, whole: 0.7)
        XCTAssertTrue(BestFrames.facesDecide(in: [0, 1, 2, 3], of: looks))
        XCTAssertEqual(BestFrames.judge(looks), [.best(of: 4), .outdone, .outdone, .outdone])
    }

    /// A burst that shows two things has a best frame of each; a frame like no other and one that could not be decoded
    /// get no mark. The groups come from the sharpest picture on, the best of each first.
    func testOnlyFramesThatLookAlikeAreCompared() {
        let other = cells(1), looks = [look(whole: 1), look(whole: 9, small: other), nil, look(whole: 2), look(whole: 8, small: other)]
        XCTAssertEqual(BestFrames.groups(looks), [[1, 4], [3, 0]])
        XCTAssertEqual(BestFrames.judge(looks), [.outdone, .best(of: 2), nil, .best(of: 2), .outdone])
        XCTAssertEqual(BestFrames.judge([look(), look(small: other), nil]), [nil, nil, nil])
        XCTAssertEqual(BestFrames.judge([]), [])
    }

    func testWhatLooksAlike() {
        let still = look()
        for move in [(0, 0), (2, 0), (-2, 1), (0, 2), (1, -2)] {
            XCTAssertTrue(still.looksLike(look(small: cells(movedBy: move))), "moved by \(move) of 24 x 16 cells")
        }
        XCTAssertFalse(still.looksLike(look(small: cells(movedBy: (5, 0)))), "moved by a fifth of the picture")
        XCTAssertFalse(still.looksLike(look(small: cells(1))), "another scene")
        // A bracket of two thirds of a stop is not compared, a third of a stop is, in both directions.
        for (light, alike) in [(1.15, true), (0.87, true), (1.26, false), (0.8, false)] {
            XCTAssertEqual(still.looksLike(look(small: cells(light: light))), alike, "\(light) times as bright")
        }
        // Pictures of two sizes are not reduced alike, and a blank wall looks like nothing, itself included.
        var portrait = look()
        (portrait.wide, portrait.high) = (1000, 1500)
        XCTAssertFalse(still.looksLike(portrait))
        let wall = look(small: (0..<384).map { 120 + UInt8($0 % 3) })
        XCTAssertFalse(wall.looksLike(wall))
    }

    // MARK: Pixels

    /// The green of pixel (x, y) of a picture with fine detail and light and dark regions; `blurred` over 3 × 3 pixels.
    private func green(_ x: Int, _ y: Int, blurred: Bool) -> Double {
        func sharp(_ x: Int, _ y: Int) -> Double { 90 + 60 * sin(Double(x / 40) + Double(y / 30)) + ((x / 2 + y / 2) % 2 == 0 ? 12 : -12) }
        guard blurred else { return sharp(x, y) }
        var sum = 0.0
        for dy in -1...1 { for dx in -1...1 { sum += sharp(x + dx, y + dy) } }
        return sum / 9
    }

    /// The picture of `green`, gray, 240 × 160 pixels in `layout`, packed by hand.
    private func picture(_ layout: PixelLayout, blurred: Bool = false, width: Int = 240, height: Int = 160) throws -> DecodedImage {
        let pool = PixelBufferPool(device: device)
        let pixels = try XCTUnwrap(pool.make(width: width, height: height, layout: layout, alpha: .opaque,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        for y in 0..<height {
            for x in 0..<width {
                let v = green(x, y, blurred: blurred), p = pixels.baseAddress + y * pixels.bytesPerRow + x * layout.bytesPerPixel
                let byte = UInt8(v.rounded()), word = UInt16(v / 255 * 65535), ten = UInt32(v / 255 * 1023)
                switch layout {
                // The padding byte, and the other colours of the 8-bit layouts, must not be read.
                case .rgba8, .bgra8: p.storeBytes(of: (0, byte, 0, 0), as: (UInt8, UInt8, UInt8, UInt8).self)
                case .argb8: p.storeBytes(of: (0, 0, byte, 0), as: (UInt8, UInt8, UInt8, UInt8).self)
                case .rgba16: p.storeBytes(of: (0, word, 0, 0), as: (UInt16, UInt16, UInt16, UInt16).self)
                case .rgba16f:
                    let half = Float16(v / 255)
                    p.storeBytes(of: (half, half, half, 1), as: (Float16, Float16, Float16, Float16).self)
                case .bgr10a2: p.storeBytes(of: (ten << 20 | ten << 10 | ten).littleEndian, as: UInt32.self)
                }
            }
        }
        return DecodedImage(pixels: pixels, tier: .screen, fullWidth: width, fullHeight: height, orientation: .up,
                            isHDR: layout == .rgba16f, decodeNanos: 0)
    }

    func testEveryLayoutGivesTheSameLook() throws {
        let first = try XCTUnwrap(FrameLook(picture(.rgba8), eyes: false))
        XCTAssertEqual([first.wide, first.high, first.small.count, first.faces], [240, 160, 384, 0])
        // Cell (3, 2) is the mean of columns 30 to 39 of every fourth row from 20 to 29.
        var sum = 0.0
        for y in [20, 24, 28] { for x in 30..<40 { sum += green(x, y, blurred: false) } }
        XCTAssertEqual(Double(first.small[2 * 24 + 3]), sum / 30, accuracy: 1)
        for layout in [PixelLayout.bgra8, .argb8, .rgba16, .rgba16f, .bgr10a2] {
            let look = try XCTUnwrap(FrameLook(picture(layout), eyes: false), "\(layout)")
            let off = zip(look.small, first.small).map { abs(Int($0) - Int($1)) }.max()!
            XCTAssertLessThanOrEqual(off, 3, "\(layout): a cell of 255")
            XCTAssertEqual(look.whole / first.whole, 1, accuracy: 0.2, "\(layout)")
        }
        XCTAssertNil(FrameLook(try picture(.rgba8, width: 23, height: 160), eyes: false), "under 24 pixels")
        XCTAssertNil(FrameLook(try picture(.rgba8, width: 240, height: 15), eyes: false), "under 16 pixels")
    }

    func testSharpnessFallsWithBlur() throws {
        let sharp = try XCTUnwrap(FrameLook(picture(.bgra8), eyes: false))
        let blurred = try XCTUnwrap(FrameLook(picture(.bgra8, blurred: true), eyes: false))
        XCTAssertGreaterThan(sharp.whole, 0)
        XCTAssertLessThan(blurred.whole, sharp.whole * 0.5)
        XCTAssertTrue(sharp.looksLike(blurred), "a blurred frame is compared")
        XCTAssertEqual(BestFrames.judge([blurred, sharp, blurred]), [.outdone, .best(of: 3), .outdone])
    }

    /// The corpus portrait of four (`$PEEKABOO_CORPUS/faces`, `mise run corpus`): its faces are found upright and turned,
    /// sharpness is taken in their boxes, small ones behind do not count, and painted lids close their eyes.
    func testTheFacesOfAPhotoAndTheirClosedEyes() throws {
        let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? (NSHomeDirectory() + "/Library/Caches/peekaboo-corpus")
        let url = URL(fileURLWithPath: corpus).appendingPathComponent("faces/faces_artemis2_crew_43mp.jpg")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no faces/ in the corpus (mise run corpus)") }
        let pool = PixelBufferPool(device: device)
        let decoded = try ImageIODecoder().decode(url, tier: .screen, targetLongSide: FrameLook.longSide, pool: pool)
        let photo = try XCTUnwrap(decoded.withPicture { $0.copy() })
        let size = CGSize(width: photo.width, height: photo.height), whole = CGRect(origin: .zero, size: size)
        /// The photo drawn into a decoded image, `draw` over it (from the bottom left); `turned`: stored on its side.
        func image(turned: Bool = false, _ draw: (CGContext) -> Void = { _ in }) throws -> DecodedImage {
            let pixels = try XCTUnwrap(pool.make(width: turned ? photo.height : photo.width, height: turned ? photo.width : photo.height,
                                                 layout: .bgra8, alpha: .opaque, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
            let context = try XCTUnwrap(pixels.makeContext())
            if turned {  // counterclockwise, which EXIF orientation 6 (`.right`) turns back
                context.translateBy(x: size.height, y: 0)
                context.rotate(by: .pi / 2)
            }
            context.draw(photo, in: whole)
            draw(context)
            return DecodedImage(pixels: pixels, tier: .screen, fullWidth: photo.width, fullHeight: photo.height,
                                orientation: turned ? .right : .up, isHDR: false, decodeNanos: 0)
        }
        let upright = try XCTUnwrap(FrameLook(image()))
        XCTAssertEqual([upright.faces, upright.closed], [4, 0])
        XCTAssertEqual(Double(upright.faceWidth), Double(photo.width) * 0.09, accuracy: Double(photo.width) * 0.03)
        let turned = try XCTUnwrap(FrameLook(image(turned: true)))
        XCTAssertEqual([turned.faces, turned.closed, turned.wide, turned.high], [4, 0, photo.height, photo.width])
        XCTAssertEqual(turned.detail / upright.detail, 1, accuracy: 0.15)
        XCTAssertEqual(FrameLook(try image(), eyes: false)?.faces, 0, "not looked for")

        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeFace, context: nil, options: [
            CIDetectorAccuracy: CIDetectorAccuracyHigh, CIDetectorMinFeatureSize: 0.03]))
        let faces = detector.features(in: CIImage(cgImage: photo)).compactMap { $0 as? CIFaceFeature }
        XCTAssertEqual(faces.count, 4)
        // Guests far behind, here the same four at 0.47 times their size, are found and do not count.
        let crowd = try image { $0.draw(photo, in: CGRect(x: 0, y: 0, width: size.width * 0.47, height: size.height * 0.47)) }
        XCTAssertGreaterThan(crowd.withPicture { detector.features(in: CIImage(cgImage: $0)).count } ?? 0, 4)
        XCTAssertEqual(FrameLook(crowd)?.faces, 4)
        // All but the faces blank: they are as sharp as before, turned too, and the picture is not.
        for turned in [false, true] {
            let look = try XCTUnwrap(FrameLook(image(turned: turned) { context in
                context.addRect(whole)
                for face in faces { context.addRect(face.bounds.insetBy(dx: -30, dy: -30)) }
                context.setFillColor(gray: 0.5, alpha: 1)
                context.fillPath(using: .evenOdd)
            }))
            XCTAssertEqual(look.faces, 4, "turned: \(turned)")
            XCTAssertEqual(look.detail / upright.detail, 1, accuracy: 0.15, "turned: \(turned)")
            XCTAssertLessThan(look.whole, upright.whole * 0.5)
        }
        /// Skin from the cheek over an eye.
        func close(_ eye: CGPoint, of face: CIFaceFeature, in context: CGContext) {
            let width = face.bounds.width, lid = CGSize(width: width * 0.24, height: width * 0.12)
            let place = CGRect(x: eye.x - lid.width / 2, y: eye.y - lid.height / 2, width: lid.width, height: lid.height)
            // `cropping` counts from the top left.
            let cheek = photo.cropping(to: CGRect(x: place.minX, y: size.height - place.maxY + width * 0.16, width: lid.width, height: lid.height))!
            context.saveGState()
            context.addEllipse(in: place)
            context.clip()
            context.draw(cheek, in: place)
            context.restoreGState()
        }
        for count in 1...4 {
            let look = try XCTUnwrap(FrameLook(image { context in
                for face in faces.prefix(count) {
                    close(face.leftEyePosition, of: face, in: context)
                    close(face.rightEyePosition, of: face, in: context)
                }
            }))
            XCTAssertEqual([look.faces, look.closed], [4, count])
        }
    }
}
