import CoreGraphics
import Metal
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// Which decoded tier replaces the one on screen once early renditions (`DecodedImage.isApproximate`) exist.
final class EarlyRenditionDisplayTests: XCTestCase {
    func testExactTierReplacesItsEarlyRendition() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        func image(_ tier: Tier, approximate: Bool) throws -> DecodedImage {
            let pixels = try XCTUnwrap(pool.make(width: 8, height: 8, layout: .bgra8, alpha: .opaque,
                                                 colorSpace: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))))
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: 64, fullHeight: 64, orientation: .up, isHDR: false,
                                decodeNanos: 1, isApproximate: approximate)
        }
        func improves(_ image: DecodedImage, _ tier: Tier, _ approximate: Bool) -> Bool {
            ViewerWindowController.improves(image, on: tier, approximate: approximate, rawSource: nil)
        }
        XCTAssertTrue(improves(try image(.screen, approximate: true), .preview, false), "an early screen tier beats a preview")
        XCTAssertTrue(improves(try image(.screen, approximate: false), .screen, true), "the exact tier replaces its rendition")
        XCTAssertFalse(improves(try image(.screen, approximate: true), .screen, false), "never the other way round")
        XCTAssertFalse(improves(try image(.screen, approximate: true), .screen, true))
        XCTAssertFalse(improves(try image(.screen, approximate: false), .screen, false))
        XCTAssertTrue(improves(try image(.full, approximate: true), .screen, false), "zoomed in: an early full tier beats the screen tier")
        XCTAssertFalse(improves(try image(.screen, approximate: false), .full, true), "a lower tier never replaces a higher one")
        XCTAssertFalse(improves(try image(.preview, approximate: false), .screen, true))
    }

    /// A camera RAW's full tier of the other kind (its full-size JPEG, or its RAW decode, #97) replaces the full tier on
    /// screen: the pipeline delivers one only once it is asked for. The same kind, or another tier, does not.
    func testARAWsFullTierOfTheOtherKindReplacesTheOneOnScreen() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let pool = PixelBufferPool(device: device)
        func image(_ tier: Tier, _ source: RAWSource?) throws -> DecodedImage {
            let pixels = try XCTUnwrap(pool.make(width: 8, height: 8, layout: .bgra8, alpha: .opaque,
                                                 colorSpace: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))))
            return DecodedImage(pixels: pixels, tier: tier, fullWidth: 64, fullHeight: 64, orientation: .up, isHDR: false,
                                decodeNanos: 1, rawSource: source)
        }
        func improves(_ image: DecodedImage, _ tier: Tier, _ shown: RAWSource?) -> Bool {
            ViewerWindowController.improves(image, on: tier, approximate: false, rawSource: shown)
        }
        XCTAssertTrue(improves(try image(.full, .raw), .full, .jpeg), "the RAW decode replaces the camera's JPEG")
        XCTAssertTrue(improves(try image(.full, .jpeg), .full, .raw), "and the other way round")
        XCTAssertFalse(improves(try image(.full, .jpeg), .full, .jpeg))
        XCTAssertFalse(improves(try image(.full, .rawOnly), .full, .rawOnly))
        XCTAssertFalse(improves(try image(.full, nil), .full, nil), "not a RAW")
        XCTAssertFalse(improves(try image(.screen, .jpeg), .screen, .rawOnly), "only the full tier")
        XCTAssertFalse(improves(try image(.screen, .jpeg), .full, .raw), "never a lower tier")
    }
}
