import Accelerate
import CoreGraphics
import ImageIO

/// What the samples of a gray image are in sRGB, for the fast paths, which hand them over as the file stores them
/// (`DecodeProbe.hasGrayCurve`). A table for them takes 2 ms more at 24 MP, where ImageIO's public path converts them in many
/// (24 MP HEIC 16 ms instead of 165, progressive JPEG 128 instead of 168).
struct GrayTones: Sendable {
    private let table: [UInt8]

    init(_ probe: DecodeProbe) throws {
        guard let space = CGImageSourceCreateImageAtIndex(probe.source, probe.index, DecodeProbe.sourceOptions)?.colorSpace,
              space.model == .monochrome,
              let stored = CGContext(data: nil, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 256, space: space,
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let shown = CGContext(data: nil, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 1024,
                                    space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let from = stored.data?.assumingMemoryBound(to: UInt8.self),
              let to = shown.data?.assumingMemoryBound(to: UInt8.self) else { throw DecodeError.outOfMemory }
        for i in 0..<256 { from[i] = UInt8(i) }
        guard let ramp = stored.makeImage() else { throw DecodeError.outOfMemory }
        shown.interpolationQuality = .none
        shown.draw(ramp, in: CGRect(x: 0, y: 0, width: 256, height: 1))
        table = (0..<256).map { to[$0 * 4] }
    }

    /// Converts `pixels` where they are; false when they have more than 8 bits, or none could be converted.
    func convert(_ pixels: PixelBuffer) -> Bool {
        guard pixels.layout == .bgra8, case .metal = pixels.storage else { return false }
        var buffer = vImage_Buffer(data: pixels.baseAddress, height: UInt(pixels.height), width: UInt(pixels.width),
                                   rowBytes: pixels.bytesPerRow)
        return vImageTableLookUp_ARGB8888(&buffer, &buffer, table, table, table, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
    }
}
