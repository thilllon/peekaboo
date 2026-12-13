import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import UniformTypeIdentifiers

/// Small thumbnails for lists (the viewer's image list): an 8-bit BGRA image (premultiplied, Display P3) whose long side
/// is at most the size asked for, turned the way the photo is shown, in the format Core Animation composites as it is (a
/// layer's `contents` in another format is converted on the main thread when the layer tree is committed).
///
/// From the cheapest source there is:
/// - a decoded tier the viewer holds (`make(from:)`): no file read, no decode, 0.1–1.5 ms (a large one is sampled);
/// - the file's embedded preview (`embedded`): the EXIF thumbnail of a JPEG (without the black bars cameras add to fit a
///   3:2 photo into 4:3; 0.3–3 ms), the thumbnail item of a HEIC (1–3 ms), the preview of a camera RAW (11–33 ms), the
///   container rendition of a CR3 (13 ms), for which ImageIO has no preview (asking it runs a RAW decode);
/// - QuickLook's thumbnail cache (`quickLook`: ≈ 1.2 ms for a file seen before);
/// - the image itself (`fromImage`) for a file without an embedded preview (PNG, WebP, a HEIC without thumbnail item, a
///   JPEG without EXIF thumbnail), which decodes the whole file: 24 MP JPEG 34–69 ms, HEIC 48–77 ms (on the HEVC engine,
///   which the viewer's decodes need), PNG 119–288 ms, WebP 327–386 ms.
/// Times: `peekaboo-bench thumbs`, 96 px, warm. Blocking: call them off the main thread.
public enum Thumbnail {
    /// Where the pixels came from.
    public enum Source: String, Sendable {
        /// The file's embedded thumbnail or preview.
        case embedded
        /// A rendition in the file's container that ImageIO does not expose (CR3).
        case container
        /// The image itself (no embedded preview).
        case image
    }

    /// What a file gives without decoding its image.
    public enum Embedded {
        /// Its embedded preview (or a CR3's container rendition) as a thumbnail.
        case image(CGImage, Source)
        /// It has none: only decoding the image makes one (`fromImage`).
        case needsDecode
        /// Not an image ImageIO reads, or its preview cannot be read.
        case unreadable
    }

    /// The thumbnail of `url`: its embedded preview, else the image decoded (`embedded`, then `fromImage`).
    public static func make(_ url: URL, maxPixelSize: Int) -> (image: CGImage, source: Source)? {
        switch embedded(url, maxPixelSize: maxPixelSize) {
        case .image(let image, let source): return (image, source)
        case .needsDecode: return fromImage(url, maxPixelSize: maxPixelSize).map { ($0, .image) }
        case .unreadable: return nil
        }
    }

    /// The thumbnail of `url` from its embedded preview, never decoding the image: `.needsDecode` when it has none.
    public static func embedded(_ url: URL, maxPixelSize: Int) -> Embedded {
        let size = max(maxPixelSize, 1)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return .unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let type = CGImageSourceGetType(source) as String? ?? ""
        if type == cr3Type {
            return containerPreview(url, raw: source, index: index, size: size).map { .image($0, .container) } ?? .unreadable
        }
        // ImageIO takes the embedded thumbnail when there is one, and otherwise makes one from the image, with or
        // without `…FromImageIfAbsent` (macOS 26). What the file holds says which it would be.
        let embedded: Bool
        let exifThumbnail = type == UTType.jpeg.identifier && JPEGScan.scan(url: url)?.hasEXIFThumbnail == true
        if type == UTType.jpeg.identifier {
            embedded = exifThumbnail
        } else if heifTypes.contains(type) {
            embedded = hasThumbnailItem(source, index)
        } else {
            embedded = UTType(type)?.conforms(to: .rawImage) ?? false
        }
        guard embedded else { return .needsDecode }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceShouldCache: false,
        ]
        guard let made = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return .unreadable }
        let thumbnail = exifThumbnail ? trimmed(made, source: source, index: index) : made
        return redraw(thumbnail, maxPixelSize: size).map { .image($0, .embedded) } ?? .unreadable
    }

    /// The thumbnail of `url` made from its image: the whole file is decoded (ImageIO: a HEIC or AVIF on the hardware
    /// engines, anything else on this thread; `decodeLane`). For a file without an embedded preview.
    public static func fromImage(_ url: URL, maxPixelSize: Int) -> CGImage? {
        let size = max(maxPixelSize, 1)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCache: false,
        ]
        guard let made = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                             options as CFDictionary) else { return nil }
        return redraw(made, maxPixelSize: size)
    }

    /// QuickLook's thumbnail of `url` (turned like the photo), from its persistent cache when QuickLook has seen the file
    /// (≈ 1.2 ms, any app's view of it counts), else made by QuickLook in its own processes (≈ 85 ms, which decode it as
    /// `fromImage` would); nil when it has none or `timeout` passes.
    public static func quickLook(_ url: URL, maxPixelSize: Int, timeout: TimeInterval) -> CGImage? {
        let size = max(maxPixelSize, 1)
        return QuickLookPreview.image(url, longSide: size, timeout: timeout).flatMap { redraw($0, maxPixelSize: size) }
    }

    /// The resource decoding `url`'s image for a thumbnail occupies (`fromImage`, or QuickLook making it): the hardware
    /// engines for HEIC and AVIF (HEVC, AV1: 73 ms of engine time for 6 ms of CPU on a 12 MP HEIC), a CPU core for the
    /// rest (ImageIO reduces a JPEG in software: 38 ms of CPU in 38 ms on the corpus's 12 MP photos).
    public static func decodeLane(for url: URL) -> DecodeLane {
        switch url.pathExtension.lowercased() {
        case "heic", "heif", "hif", "heics", "avif", "avis", "avci": return .hardware
        default: return .cpu
        }
    }

    /// A decoded tier of the file (the viewer's) as a thumbnail: no file read and no decode, its pixels drawn smaller.
    /// A tier more than four times the thumbnail's size (a screen tier, a large preview) is first reduced to twice its
    /// size by averaging a few samples per block (`sampled`), which CoreGraphics' filter then finishes: 0.6–1.5 ms on a
    /// utility thread for a 15–24 MP screen tier, where that filter over every pixel took 25–55 ms, and 0.1–0.9 ms for
    /// previews (`peekaboo-bench thumbs`, the corpus's `nav/`). Nil for HDR and half-float pixels, which the file then
    /// gives.
    public static func make(from decoded: DecodedImage, maxPixelSize: Int) -> CGImage? {
        let pixels = decoded.pixels
        guard !decoded.isHDR, let info = bitmapInfo(pixels.layout, pixels.alpha) else { return nil }
        // A surface ImageIO decoded into is read on the CPU while it is locked (read only: the renderer's GPU reads go on).
        var surface: IOSurfaceRef?
        if case .surface(let decodedInto) = pixels.storage { surface = decodedInto }
        if let surface { IOSurfaceLock(surface, .readOnly, nil) }
        defer { if let surface { IOSurfaceUnlock(surface, .readOnly, nil) } }
        let size = max(maxPixelSize, 1)
        let longSide = max(pixels.width, pixels.height)
        if longSide > 4 * size {
            let scale = Double(2 * size) / Double(longSide)
            let width = max(1, Int((Double(pixels.width) * scale).rounded()))
            let height = max(1, Int((Double(pixels.height) * scale).rounded()))
            guard let reduced = sampled(pixels, width: width, height: height, bitmapInfo: info) else { return nil }
            return redraw(reduced, maxPixelSize: size, orientation: decoded.orientation)
        }
        guard let image = image(over: pixels, bitmapInfo: info) else { return nil }
        return redraw(image, maxPixelSize: size, orientation: decoded.orientation)
    }

    /// An image that reads `pixels` in place (no copy) and keeps them alive until it is let go (a pooled buffer is reused
    /// once released). A surface must stay locked while it is read on the CPU.
    static func image(over pixels: PixelBuffer, bitmapInfo info: UInt32) -> CGImage? {
        let retained = Unmanaged.passRetained(pixels)
        guard let provider = CGDataProvider(dataInfo: retained.toOpaque(), data: pixels.baseAddress, size: pixels.byteCount,
                                            releaseData: { info, _, _ in
                                                if let info { Unmanaged<PixelBuffer>.fromOpaque(info).release() }
                                            }) else {
            retained.release()
            return nil
        }
        return CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: pixels.layout.bitsPerComponent,
                       bitsPerPixel: pixels.layout.bytesPerPixel * 8, bytesPerRow: pixels.bytesPerRow,
                       space: pixels.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// `pixels` reduced to `width`×`height` (in its own layout and colour space, as stored: not turned) by averaging up
    /// to 4×4 samples spread over each pixel's block of the source: some 400,000 reads for a thumbnail's 192 px, however
    /// large the source. Channels are averaged one by one, so the channel order does not matter; the padding byte of
    /// an opaque buffer is averaged too and stays padding. Nil for half floats.
    static func sampled(_ pixels: PixelBuffer, width: Int, height: Int, bitmapInfo: UInt32) -> CGImage? {
        let layout = pixels.layout
        guard layout != .rgba16f, width > 0, height > 0 else { return nil }
        /// The sample positions of each of `count` blocks along `total` source pixels: up to 4, spread evenly.
        func positions(_ count: Int, _ total: Int) -> [[Int]] {
            (0..<count).map { i in
                let start = i * total / count, end = max((i + 1) * total / count, start + 1)
                let n = min(4, end - start)
                return (0..<n).map { j in min(start + (2 * j + 1) * (end - start) / (2 * n), total - 1) }
            }
        }
        let rows = positions(height, pixels.height)
        // The byte offset of each sample in a row, block by block (a block's samples end where the next block's start).
        let columns = positions(width, pixels.width)
        let offsets = columns.flatMap { $0.map { $0 * layout.bytesPerPixel } }
        let ends = columns.reduce(into: [Int]()) { ends, block in ends.append((ends.last ?? 0) + block.count) }
        // Four sums per output pixel of one output row; 10-bit fields and 16-bit channels fit in 32 bits for 16 samples.
        var sums = [UInt32](repeating: 0, count: 4 * width)
        let bytesPerPixel = layout.bytesPerPixel, outRowBytes = width * bytesPerPixel
        var out = [UInt8](repeating: 0, count: outRowBytes * height)
        let source = UnsafeRawPointer(pixels.baseAddress), sourceRowBytes = pixels.bytesPerRow
        out.withUnsafeMutableBytes { destination in
            sums.withUnsafeMutableBufferPointer { sums in
                guard let base = destination.baseAddress else { return }
                for y in 0..<height {
                    for i in sums.indices { sums[i] = 0 }
                    // Row by row of the source, left to right: sequential reads.
                    for row in rows[y] {
                        let line = source + row * sourceRowBytes
                        var sample = 0
                        for x in 0..<width {
                            let s = 4 * x
                            while sample < ends[x] {
                                let pixel = line + offsets[sample]
                                switch layout {
                                case .rgba16:
                                    let w = pixel.loadUnaligned(as: UInt64.self)
                                    sums[s] += UInt32(w & 0xFFFF); sums[s + 1] += UInt32(w >> 16 & 0xFFFF)
                                    sums[s + 2] += UInt32(w >> 32 & 0xFFFF); sums[s + 3] += UInt32(w >> 48)
                                case .bgr10a2:
                                    let w = pixel.loadUnaligned(as: UInt32.self)
                                    sums[s] += w & 0x3FF; sums[s + 1] += w >> 10 & 0x3FF; sums[s + 2] += w >> 20 & 0x3FF
                                default:
                                    let w = pixel.loadUnaligned(as: UInt32.self)
                                    sums[s] += w & 0xFF; sums[s + 1] += w >> 8 & 0xFF
                                    sums[s + 2] += w >> 16 & 0xFF; sums[s + 3] += w >> 24
                                }
                                sample += 1
                            }
                        }
                    }
                    let line = base + y * outRowBytes
                    for x in 0..<width {
                        let count = UInt32(rows[y].count * columns[x].count), half = count / 2, s = 4 * x
                        let c = ((sums[s] + half) / count, (sums[s + 1] + half) / count, (sums[s + 2] + half) / count,
                                 (sums[s + 3] + half) / count)
                        switch layout {
                        case .rgba16:
                            let w = UInt64(c.0) | UInt64(c.1) << 16 | UInt64(c.2) << 32 | UInt64(c.3) << 48
                            (line + x * 8).storeBytes(of: w.littleEndian, as: UInt64.self)
                        case .bgr10a2:
                            (line + x * 4).storeBytes(of: (c.0 | c.1 << 10 | c.2 << 20).littleEndian, as: UInt32.self)
                        default:
                            (line + x * 4).storeBytes(of: (c.0 | c.1 << 8 | c.2 << 16 | c.3 << 24).littleEndian, as: UInt32.self)
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: layout.bitsPerComponent,
                       bitsPerPixel: bytesPerPixel * 8, bytesPerRow: outRowBytes, space: pixels.colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    /// `make(from:)` draws a thumbnail from `decoded`: an SDR tier of 8, 10 or 16 bits (not HDR, not half floats).
    public static func canMake(from decoded: DecodedImage) -> Bool {
        !decoded.isHDR && bitmapInfo(decoded.pixels.layout, decoded.pixels.alpha) != nil
    }

    /// CoreGraphics' description of `layout` with `alpha` (an opaque buffer's fourth byte is padding).
    static func bitmapInfo(_ layout: PixelLayout, _ alpha: AlphaMode) -> UInt32? {
        func info(last: Bool) -> CGImageAlphaInfo {
            switch alpha {
            case .opaque: return last ? .noneSkipLast : .noneSkipFirst
            case .premultiplied: return last ? .premultipliedLast : .premultipliedFirst
            case .straight: return last ? .last : .first
            }
        }
        switch layout {
        case .rgba8: return info(last: true).rawValue
        case .argb8: return info(last: false).rawValue
        case .bgra8: return info(last: false).rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        case .rgba16: return info(last: true).rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        // 10-bit HEIF and AVIF tiers (`YCbCrConverter`): always opaque.
        case .bgr10a2: return layout.cgBitmapInfo
        case .rgba16f: return nil
        }
    }

    private static let cr3Type = "com.canon.cr3-raw-image"
    private static let heifTypes: Set<String> = ["public.heic", "public.heif", "public.avif", "public.heics", "public.avci",
                                                 "public.avis"]
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// The HEIF's primary image has a thumbnail item.
    private static func hasThumbnailItem(_ source: CGImageSource, _ index: Int) -> Bool {
        guard let properties = CGImageSourceCopyProperties(source, DecodeProbe.sourceOptions) as? [CFString: Any],
              let contents = properties[kCGImagePropertyFileContentsDictionary] as? [CFString: Any],
              let images = contents[kCGImagePropertyImages] as? [[CFString: Any]], !images.isEmpty else { return false }
        let image = index < images.count ? images[index] : images[0]
        return !((image[kCGImagePropertyThumbnailImages] as? [Any])?.isEmpty ?? true)
    }

    /// A JPEG's EXIF thumbnail letterboxed to another aspect ratio than the photo's (cameras store 160×120 with black bars
    /// above and below a 3:2 photo): its middle, at the photo's aspect ratio. The photo's size and orientation come from
    /// its properties (0.1 ms).
    static func trimmed(_ thumbnail: CGImage, source: CGImageSource, index: Int) -> CGImage {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, DecodeProbe.sourceOptions) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return thumbnail }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init)
        let turned = orientation.map(swapsAxes) ?? false
        let photo = turned ? Double(height) / Double(width) : Double(width) / Double(height)
        let w = Double(thumbnail.width), h = Double(thumbnail.height)
        guard abs(w / h - photo) > 0.01 * photo else { return thumbnail }
        let rect: CGRect
        if photo > w / h {
            let kept = (w / photo).rounded()
            rect = CGRect(x: 0, y: ((h - kept) / 2).rounded(), width: w, height: kept)
        } else {
            let kept = (h * photo).rounded()
            rect = CGRect(x: ((w - kept) / 2).rounded(), y: 0, width: kept, height: h)
        }
        return thumbnail.cropping(to: rect) ?? thumbnail
    }

    /// The smallest rendition of a CR3's container (`CR3Preview`: a 1620×1080 JPEG, or HEVC from bodies shooting HDR PQ, as
    /// ImageIO's tone-mapped SDR rendition), scaled by ImageIO and turned by the RAW's orientation (the rendition carries
    /// none of its own).
    private static func containerPreview(_ url: URL, raw: CGImageSource, index: Int, size: Int) -> CGImage? {
        guard let candidate = CR3Preview.candidates(url: url).first,
              let bytes = CR3Preview.bytes(url: url, candidate),
              let preview = CGImageSourceCreateWithData(bytes as CFData, DecodeProbe.sourceOptions) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceShouldCache: false,
        ]
        if candidate.isHEVC { options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToSDR }
        guard let image = CGImageSourceCreateThumbnailAtIndex(preview, CGImageSourceGetPrimaryImageIndex(preview),
                                                              options as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(raw, index, DecodeProbe.sourceOptions) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init)
        return redraw(image, maxPixelSize: size, orientation: orientation ?? .up)
    }

    static func swapsAxes(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .leftMirrored, .right, .rightMirrored, .left: return true
        default: return false
        }
    }

    /// `image` drawn into an 8-bit BGRA bitmap (premultiplied, Display P3) at most `maxPixelSize` on its long side,
    /// turned by `orientation` (EXIF).
    static func redraw(_ image: CGImage, maxPixelSize: Int, orientation: CGImagePropertyOrientation = .up) -> CGImage? {
        let turned = swapsAxes(orientation)
        let storedWidth = Double(image.width), storedHeight = Double(image.height)
        let shownWidth = turned ? storedHeight : storedWidth, shownHeight = turned ? storedWidth : storedHeight
        guard shownWidth > 0, shownHeight > 0 else { return nil }
        let scale = min(1, Double(maxPixelSize) / max(shownWidth, shownHeight))
        let width = max(1, Int((shownWidth * scale).rounded())), height = max(1, Int((shownHeight * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: displayP3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        let w = CGFloat(width), h = CGFloat(height)
        // Stored pixels → shown ones, in the context's coordinates (origin bottom left).
        let transform: CGAffineTransform
        switch orientation {
        case .up: transform = .identity
        case .upMirrored: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: w, ty: h)
        case .right: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: h)
        case .rightMirrored: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: w, ty: 0)
        @unknown default: transform = .identity
        }
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: turned ? h : w, height: turned ? w : h))
        return context.makeImage()
    }
}
