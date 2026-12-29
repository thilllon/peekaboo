import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import UniformTypeIdentifiers

/// The box a thumbnail is shown in, in pixels: its picture is as large as the box holds.
public struct PictureBox: Hashable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = max(width, 1)
        self.height = max(height, 1)
    }

    /// The longest a picture in it can be.
    public var longSide: Int { max(width, height) }

    /// The size of a picture of a photo of `width`×`height`: the photo's shape, as large as the box holds (a small photo's is
    /// scaled up), in whole pixels.
    public func fit(_ width: Int, _ height: Int) -> (width: Int, height: Int) {
        let w = Double(max(width, 1)), h = Double(max(height, 1))
        let scale = min(Double(self.width) / w, Double(self.height) / h)
        return (max(1, Int((w * scale).rounded())), max(1, Int((h * scale).rounded())))
    }
}

/// Thumbnails for lists and grids of photos (the viewer's image list): pictures of exactly the size their box holds
/// (`PictureBox.fit`), turned the way the photo is shown, 8-bit BGRA (premultiplied) in Display P3, which Core Animation
/// composites as it is (a layer's `contents` in another format is converted on the main thread when the layer tree is
/// committed) and a tile of the grid copies (`TilePainter`: scaling or converting it there costs four to ten times as much).
///
/// From the cheapest source there is:
/// - a decoded tier the viewer holds (`make(from:)`): no file read, no decode, 0.1–1.5 ms (a large one is sampled);
/// - a small rendition in the file (`embedded`): the EXIF thumbnail of a JPEG (without the black bars cameras add to fit a
///   3:2 photo into 4:3) or one of the previews cameras append to it (MPF), the thumbnail item of a HEIC, the preview of a
///   camera RAW, the container rendition of a CR3, for which ImageIO has no preview (asking it runs a RAW decode);
/// - the image itself (`decode`), through the viewer's decoder, for a file with nothing embedded, or nothing large enough
///   (PNG, WebP, a HEIC without thumbnail item, a JPEG with only its EXIF thumbnail in a large box).
/// Times: `peekaboo-bench thumbs`. Blocking: call them off the main thread.
public enum Thumbnail {
    /// What a file gives without decoding its image.
    public enum Embedded {
        /// A picture for the box; `isSharp`: made from enough pixels for it (`sharpness`), or from all the photo has.
        case picture(CGImage, isSharp: Bool)
        /// The file has none (none sharp, when one was asked for): only decoding the image makes one (`decode`).
        case needsDecode
        /// Not an image ImageIO reads, or its preview cannot be read.
        case unreadable
    }

    /// A picture made from at least this share of its own size in pixels passes for sharp: another one is not worth a decode.
    static let sharpness = 0.7

    /// The picture of `url` from a rendition embedded in the file, never decoding the image: the smallest, or with `sharp` the
    /// smallest of those large enough for `box`.
    public static func embedded(_ url: URL, in box: PictureBox, sharp: Bool = false) -> Embedded {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return .unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let type = CGImageSourceGetType(source) as String? ?? ""
        let made: Embedded
        if type == UTType.jpeg.identifier {
            guard let scan = JPEGScan.scan(url: url) else { return .needsDecode }
            made = embeddedInJPEG(url, scan, source: source, index: index, box: box, sharp: sharp)
        } else if type == cr3Type {
            made = containerPreview(url, raw: source, index: index, box: box, sharp: sharp)
        } else if DecodeProbe.heifTypes.contains(type) ? hasThumbnailItem(source, index)
                    : UTType(type)?.conforms(to: .rawImage) ?? false {
            guard let image = thumbnail(source, index, in: box) else { return .unreadable }
            made = picture(image, photo: Photo(source, index), in: box)
        } else {
            return .needsDecode
        }
        if sharp, case .picture(_, isSharp: false) = made { return .needsDecode }
        return made
    }

    /// The picture of `url` from its image, decoded by the viewer's decoder at the smallest size that covers `box`
    /// (`ImageDecoder.reduced`); nil when it cannot be.
    public static func decode(_ url: URL, in box: PictureBox, decoder: ImageDecoder, pool: PixelBufferPool) -> CGImage? {
        (try? decoder.reduced(url, longSide: box.longSide, pool: pool)).flatMap { drawn($0, in: box) }
    }

    /// The picture of a decoded tier of the file (the viewer's): no file read and no decode, its pixels drawn smaller.
    /// A tier more than four times the picture's size (a screen tier, a large preview) is first reduced to twice its
    /// size by averaging a few samples per block (`sampled`), which CoreGraphics' filter then finishes: 0.6–1.5 ms on a
    /// utility thread for a 15–24 MP screen tier at 96 px, where that filter over every pixel took 25–55 ms, and 0.1–0.9 ms
    /// for previews (`peekaboo-bench thumbs`, the corpus's `nav/`). Nil for HDR and half-float pixels, which the file then
    /// gives.
    public static func make(from decoded: DecodedImage, in box: PictureBox) -> CGImage? {
        canMake(from: decoded) ? drawn(decoded, in: box) : nil
    }

    /// `make(from:)` draws a picture from `decoded`: an SDR tier of 8, 10 or 16 bits (not HDR, not half floats).
    public static func canMake(from decoded: DecodedImage) -> Bool {
        !decoded.isHDR && bitmapInfo(decoded.pixels.layout, decoded.pixels.alpha) != nil
    }

    /// `decoded` has the pixels for a sharp picture in `box` (`Embedded.picture`).
    public static func isSharp(_ decoded: DecodedImage, in box: PictureBox) -> Bool {
        let full = max(decoded.fullWidth, decoded.fullHeight)
        return isSharp(max(decoded.pixels.width, decoded.pixels.height), of: full,
                       for: box.fit(decoded.fullWidth, decoded.fullHeight))
    }

    /// `pixels` along the long side of a rendition are enough for a picture of `size`, or all that the photo (`full`) has.
    private static func isSharp(_ pixels: Int, of full: Int, for size: (width: Int, height: Int)) -> Bool {
        pixels >= full || Double(pixels) >= sharpness * Double(max(size.width, size.height))
    }

    /// `decoded` drawn for `box`, in any layout (half floats are clamped to SDR).
    static func drawn(_ decoded: DecodedImage, in box: PictureBox) -> CGImage? {
        let pixels = decoded.pixels
        // A surface ImageIO decoded into is read on the CPU while it is locked (read only: the renderer's GPU reads go on).
        var surface: IOSurfaceRef?
        if case .surface(let decodedInto) = pixels.storage { surface = decodedInto }
        if let surface { IOSurfaceLock(surface, .readOnly, nil) }
        defer { if let surface { IOSurfaceUnlock(surface, .readOnly, nil) } }
        let info = bitmapInfo(pixels.layout, pixels.alpha) ?? pixels.layout.cgBitmapInfo
        let size = box.fit(decoded.fullWidth, decoded.fullHeight)
        let target = max(size.width, size.height), longSide = max(pixels.width, pixels.height)
        var source: CGImage?
        if longSide > 4 * target {
            let scale = Double(2 * target) / Double(longSide)
            source = sampled(pixels, width: max(1, Int((Double(pixels.width) * scale).rounded())),
                             height: max(1, Int((Double(pixels.height) * scale).rounded())), bitmapInfo: info)
        }
        guard let image = source ?? image(over: pixels, bitmapInfo: info) else { return nil }
        return draw(image, size: size, orientation: decoded.orientation)
    }

    /// An image that reads `pixels` in place (no copy) and keeps them alive until it is let go (a pooled buffer is reused
    /// once released). A surface must stay locked while it is read on the CPU. `rows`: of these alone.
    static func image(over pixels: PixelBuffer, bitmapInfo info: UInt32, rows: Range<Int>? = nil) -> CGImage? {
        let retained = Unmanaged.passRetained(pixels), rows = rows ?? 0..<pixels.height, bytes = pixels.bytesPerRow
        guard let provider = CGDataProvider(dataInfo: retained.toOpaque(), data: pixels.baseAddress + rows.lowerBound * bytes,
                                            size: rows.count * bytes,
                                            releaseData: { info, _, _ in
                                                if let info { Unmanaged<PixelBuffer>.fromOpaque(info).release() }
                                            }) else {
            retained.release()
            return nil
        }
        return CGImage(width: pixels.width, height: rows.count, bitsPerComponent: pixels.layout.bitsPerComponent,
                       bitsPerPixel: pixels.layout.bytesPerPixel * 8, bytesPerRow: bytes,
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
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// A photo's size as shown and its orientation, from its properties (0.1 ms).
    struct Photo {
        var width = 0
        var height = 0
        var orientation = CGImagePropertyOrientation.up

        init?(_ source: CGImageSource, _ index: Int) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, DecodeProbe.sourceOptions) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
            orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
            (self.width, self.height) = Thumbnail.swapsAxes(orientation) ? (height, width) : (width, height)
        }
    }

    /// The HEIF's primary image has a thumbnail item.
    private static func hasThumbnailItem(_ source: CGImageSource, _ index: Int) -> Bool {
        guard let properties = CGImageSourceCopyProperties(source, DecodeProbe.sourceOptions) as? [CFString: Any],
              let contents = properties[kCGImagePropertyFileContentsDictionary] as? [CFString: Any],
              let images = contents[kCGImagePropertyImages] as? [[CFString: Any]], !images.isEmpty else { return false }
        let image = index < images.count ? images[index] : images[0]
        return !((image[kCGImagePropertyThumbnailImages] as? [Any])?.isEmpty ?? true)
    }

    /// The thumbnail ImageIO takes from the file, turned like the photo and scaled down to `box` if it is larger. ImageIO takes
    /// the embedded one when there is one, and otherwise makes one from the image, with or without `…FromImageIfAbsent`
    /// (macOS 26): ask only for a file that has one.
    private static func thumbnail(_ source: CGImageSource, _ index: Int, in box: PictureBox) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceThumbnailMaxPixelSize: box.longSide,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary)
    }

    /// A JPEG's smallest rendition: its EXIF thumbnail (160×120), else the smallest preview of the photo's shape a camera
    /// appended to it (MPF: 640 to 1,920 px). `sharp`: the smallest of these previews that is large enough; the EXIF thumbnail
    /// was not, or none would be asked for.
    private static func embeddedInJPEG(_ url: URL, _ scan: JPEGScan, source: CGImageSource, index: Int, box: PictureBox,
                                       sharp: Bool) -> Embedded {
        if scan.hasEXIFThumbnail, !sharp {
            guard let image = thumbnail(source, index, in: box) else { return .unreadable }
            let photo = Photo(source, index)
            return picture(photo.map { trimmed(image, to: $0) } ?? image, photo: photo, in: box)
        }
        let shape = Double(scan.width) / Double(scan.height), size = box.fit(scan.width, scan.height)
        let previews = scan.mpfPreviews.filter {
            abs(Double($0.width) / Double($0.height) - shape) <= ImageIODecoder.previewAspectTolerance * shape
                && (!sharp || isSharp(max($0.width, $0.height), of: max(scan.width, scan.height), for: size))
        }
        guard let pick = previews.min(by: { $0.width * $0.height < $1.width * $1.height }), let photo = Photo(source, index),
              let bytes = ImageIODecoder.preview(pick, url: url),
              let image = reduced(bytes, in: box) else { return .needsDecode }
        // It is stored like the photo: the photo's orientation and colours apply.
        let space = CGImageSourceCreateImageAtIndex(source, index, DecodeProbe.sourceOptions)?.colorSpace
        return picture(space.flatMap { image.copy(colorSpace: $0) } ?? image, photo: photo, turned: photo.orientation, in: box)
    }

    /// The smallest rendition of a CR3's container (`CR3Preview`: a 1620×1080 JPEG, or HEVC from bodies shooting HDR PQ, as
    /// ImageIO's tone-mapped SDR rendition), scaled by ImageIO and turned by the RAW's orientation (the rendition carries
    /// none of its own). `sharp`: the smallest that is large enough.
    private static func containerPreview(_ url: URL, raw: CGImageSource, index: Int, box: PictureBox, sharp: Bool) -> Embedded {
        let candidates = CR3Preview.candidates(url: url)
        guard let pick = candidates.first(where: {
            !sharp || isSharp(max($0.width, $0.height), of: .max, for: box.fit($0.width, $0.height))
        }) else { return candidates.isEmpty ? .unreadable : .needsDecode }
        guard let bytes = CR3Preview.bytes(url: url, pick),
              let image = reduced(bytes, in: box, request: pick.isHEVC ? kCGImageSourceDecodeToSDR : nil) else { return .unreadable }
        let photo = Photo(raw, index)
        return picture(image, photo: photo, turned: photo?.orientation ?? .up, in: box)
    }

    /// The image in `bytes` (a rendition cut from a file) as it is stored, scaled down to `box` by ImageIO.
    private static func reduced(_ bytes: Data, in box: PictureBox, request: CFString? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, DecodeProbe.sourceOptions) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: box.longSide,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCache: false,
        ]
        if let request { options[kCGImageSourceDecodeRequest] = request }
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
    }

    /// `image`, a rendition of `photo` that is still to be turned by `turned`, as the picture in `box`. It takes the photo's
    /// shape: a rendition's own is a pixel off, and the picture would change its size when the next one replaces it. One of
    /// another shape (a RAW whose preview is cropped) keeps its own.
    private static func picture(_ image: CGImage, photo: Photo?, turned: CGImagePropertyOrientation = .up,
                                in box: PictureBox) -> Embedded {
        let (width, height) = swapsAxes(turned) ? (image.height, image.width) : (image.width, image.height)
        var size = box.fit(width, height)
        if let photo {
            let shape = box.fit(photo.width, photo.height)
            if abs(shape.width - size.width) <= 2, abs(shape.height - size.height) <= 2 { size = shape }
        }
        guard let drawn = draw(image, size: size, orientation: turned) else { return .unreadable }
        return .picture(drawn, isSharp: isSharp(max(width, height), of: photo.map { max($0.width, $0.height) } ?? .max, for: size))
    }

    /// A JPEG's EXIF thumbnail letterboxed to another shape than the photo's (cameras store 160×120 with black bars above and
    /// below a 3:2 photo): its middle, in the photo's shape.
    static func trimmed(_ thumbnail: CGImage, to photo: Photo) -> CGImage {
        let shape = Double(photo.width) / Double(photo.height)
        let w = Double(thumbnail.width), h = Double(thumbnail.height)
        guard abs(w / h - shape) > 0.01 * shape else { return thumbnail }
        let rect: CGRect
        if shape > w / h {
            let kept = max((w / shape).rounded(), 1)
            rect = CGRect(x: 0, y: ((h - kept) / 2).rounded(), width: w, height: kept)
        } else {
            let kept = max((h * shape).rounded(), 1)
            rect = CGRect(x: ((w - kept) / 2).rounded(), y: 0, width: kept, height: h)
        }
        return thumbnail.cropping(to: rect) ?? thumbnail
    }

    static func swapsAxes(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .leftMirrored, .right, .rightMirrored, .left: return true
        default: return false
        }
    }

    /// `picture`, made for a larger box, drawn smaller for `box`: the file is not read again.
    public static func redraw(_ picture: CGImage, in box: PictureBox) -> CGImage? {
        draw(picture, size: box.fit(picture.width, picture.height))
    }

    /// `image` drawn into an 8-bit BGRA bitmap (premultiplied, Display P3) of `size`, turned by `orientation` (EXIF).
    static func draw(_ image: CGImage, size: (width: Int, height: Int),
                     orientation: CGImagePropertyOrientation = .up) -> CGImage? {
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: displayP3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        turn(context, by: orientation)
        let turned = swapsAxes(orientation)
        context.draw(image, in: CGRect(x: 0, y: 0, width: turned ? size.height : size.width,
                                       height: turned ? size.width : size.height))
        return context.makeImage()
    }

    /// What is drawn into `context` from now on is turned by `orientation` (EXIF), about all of it.
    static func turn(_ context: CGContext, by orientation: CGImagePropertyOrientation) {
        let w = CGFloat(context.width), h = CGFloat(context.height)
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
    }
}
