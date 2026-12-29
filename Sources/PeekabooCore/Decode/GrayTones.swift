import Accelerate
import CoreGraphics
import ImageIO
import IOSurface

/// What the samples of a gray image are in sRGB, for the fast paths, which hand them over as the file stores them
/// (`DecodeProbe.hasGrayCurve`). `YCbCrConverter` looks them up in the pass that it makes anyway; a table for pixels of 8 bits
/// takes 2 ms at 24 MP. ImageIO's public path, which converts them itself, takes many (24 MP: HEIC 165 ms instead of 14, one of
/// 10 bits 225 instead of 23, progressive JPEG 168 instead of 128).
struct GrayTones: Sendable {
    /// The tones of samples evenly spaced from 0 to 1, four steps for each of 8 bits: what fits in the 4 KB that a Metal
    /// encoder takes without a buffer.
    let curve: [Float]
    private let table: [UInt8]

    init(_ probe: DecodeProbe) throws {
        let steps = 255 * 4, count = steps + 1, sixteen = CGBitmapInfo.byteOrder16Little.rawValue
        guard let space = CGImageSourceCreateImageAtIndex(probe.source, probe.index, DecodeProbe.sourceOptions)?.colorSpace,
              space.model == .monochrome,
              let stored = CGContext(data: nil, width: count, height: 1, bitsPerComponent: 16, bytesPerRow: count * 2, space: space,
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue | sixteen),
              let shown = CGContext(data: nil, width: count, height: 1, bitsPerComponent: 16, bytesPerRow: count * 8,
                                    space: TurboJPEG.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | sixteen),
              let from = stored.data?.assumingMemoryBound(to: UInt16.self),
              let to = shown.data?.assumingMemoryBound(to: UInt16.self) else { throw DecodeError.outOfMemory }
        for i in 0...steps { from[i] = UInt16((i * 65535 + steps / 2) / steps) }
        guard let ramp = stored.makeImage() else { throw DecodeError.outOfMemory }
        shown.interpolationQuality = .none
        shown.draw(ramp, in: CGRect(x: 0, y: 0, width: count, height: 1))
        curve = (0...steps).map { Float(to[$0 * 4]) / 65535 }
        table = (0...255).map { UInt8((Int(to[$0 * 16]) * 255 + 32767) / 65535) }
    }

    /// Converts `pixels`, of 8 bits, where they are; false when it cannot.
    func convert(_ pixels: PixelBuffer) -> Bool {
        guard case .metal = pixels.storage else { return false }
        return look(up: pixels, into: pixels)
    }

    /// `pixels` of a surface, which is ImageIO's to use again, converted into a buffer of `pool`; nil when they have more than 8
    /// bits, or there is no room.
    func converted(_ pixels: PixelBuffer, pool: PixelBufferPool) -> PixelBuffer? {
        guard case .surface(let surface) = pixels.storage,
              let toned = pool.make(width: pixels.width, height: pixels.height, layout: pixels.layout, alpha: pixels.alpha,
                                    colorSpace: pixels.colorSpace) else { return nil }
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        return look(up: pixels, into: toned) ? toned : nil
    }

    private func look(up pixels: PixelBuffer, into toned: PixelBuffer) -> Bool {
        // Colors that alpha has been multiplied into are not the samples.
        guard pixels.layout == .bgra8, pixels.alpha != .premultiplied else { return false }
        func buffer(_ of: PixelBuffer) -> vImage_Buffer {
            vImage_Buffer(data: of.baseAddress, height: UInt(of.height), width: UInt(of.width), rowBytes: of.bytesPerRow)
        }
        var from = buffer(pixels), to = buffer(toned)
        return vImageTableLookUp_ARGB8888(&from, &to, table, table, table, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
    }
}
