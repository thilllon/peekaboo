import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import Metal

/// A photo to export (#127), as it was when that was asked for.
public struct ExportPhoto: Sendable {
    public let file: ImageFile
    /// From the RAW data, as it is on screen: of a RAW+JPEG pair, its RAW's.
    public let fromRAW: Bool
    /// The turn and flips it has on screen.
    public let turn: CGImagePropertyOrientation

    public init(file: ImageFile, fromRAW: Bool = false, turn: CGImagePropertyOrientation = .up) {
        self.file = file
        self.fromRAW = fromRAW
        self.turn = turn
    }
}

/// Makes the JPEG or the HEIC of an export (#127): SDR whatever `[decode] hdr` says, its pixels turned, transparent parts white,
/// 8 bits. Its decoder and its buffers are its own. One photo at a time, off the main thread.
public struct PhotoExporter: Sendable {
    private let recipe: ExportRecipe
    private let decoder = ImageIODecoder()
    private let pool: PixelBufferPool

    public init(_ recipe: ExportRecipe, device: MTLDevice) {
        self.recipe = recipe
        pool = PixelBufferPool(device: device, maxRetainedBytes: 0)
    }

    /// The bytes of the file. The same photo and recipe always give the same ones.
    public func data(for photo: ExportPhoto) throws -> Data {
        try autoreleasepool {
            let image = try image(for: photo), type = recipe.format.type
            // Room for all of it from the start (pages without a byte cost nothing): the allocator keeps the blocks that data
            // which grows leaves behind, 10 MB more after each export of 24 MP.
            guard let data = NSMutableData(capacity: image.bytesPerRow * image.height) else { throw DecodeError.outOfMemory }
            var properties = Self.metadata(of: source(of: photo), recipe.metadata)
            properties[kCGImageDestinationLossyCompressionQuality] = Double(recipe.quality) / 100
            let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
            if let destination { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
            guard let destination, CGImageDestinationFinalize(destination) else {
                throw FileOperations.Failure("macOS cannot write it as \(recipe.format.rawValue.uppercased())")
            }
            return data as Data
        }
    }

    private func source(of photo: ExportPhoto) -> URL { photo.fromRAW ? photo.file.pairedRAW ?? photo.file.url : photo.file.url }

    // MARK: Pixels

    /// The picture of `photo` at the size of the recipe (internal for tests).
    func image(for photo: ExportPhoto) throws -> CGImage {
        let decoded = try decode(photo), pixels = decoded.pixels
        // A surface ImageIO decoded into is read on the CPU while it is locked.
        var surface: IOSurfaceRef?
        if case .surface(let decodedInto) = pixels.storage { surface = decodedInto }
        if let surface { IOSurfaceLock(surface, .readOnly, nil) }
        defer { if let surface { IOSurfaceUnlock(surface, .readOnly, nil) } }
        let orientation = decoded.orientation.turned(by: photo.turn)
        // vImage scales opaque pixels of 8 or 16 bits, which most are. (A half float is one of 16 bits to `PixelLayout` alone.)
        let scales = pixels.alpha == .opaque && ![.bgr10a2, .rgba16f].contains(pixels.layout)
        let made = scales ? shrunk(pixels).flatMap { drawn($0, orientation) } : drawn(pixels, orientation).flatMap(shrunk)
        guard let made, let info = Thumbnail.bitmapInfo(made.layout, made.alpha),
              let image = Thumbnail.image(over: made, bitmapInfo: info) else { throw DecodeError.outOfMemory }
        return image
    }

    /// `photo` with at least twice the pixels that it is to have, if it has them: from fewer, fine patterns get false rings. A RAW
    /// comes from the picture that the camera put into it, when that has as many as asked for; ImageIO makes it smaller cheaply
    /// only to less than half its size.
    private func decode(_ photo: ExportPhoto) throws -> DecodedImage {
        let url = source(of: photo), info = try decoder.probe(url)
        let long = max(info.pixelWidth, info.pixelHeight), size = min(recipe.size ?? long, long)
        // (`fromRAW` is true of any file with `[decode] embedded_jpeg` off.)
        if photo.fromRAW, info.isCameraRAW {
            return try decoder.decode(url, tier: .full, targetLongSide: 0, pool: pool, partial: nil, fromRAW: true)
        }
        let camera = info.isCameraRAW ? try decoder.cameraPicture(url) : 0
        if size == long, camera < size { return try decoder.decode(url, tier: .full, targetLongSide: 0, pool: pool, hdr: false) }
        return try decoder.reduced(url, longSide: (size..<4 * size).contains(camera) ? camera : 2 * size, pool: pool)
    }

    /// `pixels` with the long side of the recipe (Lanczos, on this thread alone: the other cores are the viewer's); themselves
    /// when they have no more.
    private func shrunk(_ pixels: PixelBuffer) -> PixelBuffer? {
        let long = max(pixels.width, pixels.height)
        guard let size = recipe.size, size < long else { return pixels }
        func scaled(_ side: Int) -> Int { max(1, Int((Double(side) * Double(size) / Double(long)).rounded())) }
        guard let small = pool.make(width: scaled(pixels.width), height: scaled(pixels.height), layout: pixels.layout,
                                    alpha: .opaque, colorSpace: pixels.colorSpace) else { return nil }
        func buffer(_ pixels: PixelBuffer) -> vImage_Buffer {
            vImage_Buffer(data: pixels.baseAddress, height: UInt(pixels.height), width: UInt(pixels.width),
                          rowBytes: pixels.bytesPerRow)
        }
        var from = buffer(pixels), to = buffer(small)
        let scale = pixels.layout == .rgba16 ? vImageScale_ARGB16U : vImageScale_ARGB8888
        return scale(&from, &to, nil, vImage_Flags(kvImageDoNotTile)) == kvImageNoError ? small : nil
    }

    /// `pixels` turned by `orientation`, on white, in 8 bits: in sRGB, or in their own space, but for one that has no bitmap. Drawn
    /// 16 rows at a time: Core Graphics keeps its converted copies of the last 32 images that it drew, 94 MB each for whole ones of
    /// 24 MP.
    private func drawn(_ pixels: PixelBuffer, _ orientation: CGImagePropertyOrientation) -> PixelBuffer? {
        let stored = Thumbnail.bitmapInfo(pixels.layout, pixels.alpha) ?? pixels.layout.cgBitmapInfo
        guard let info = Thumbnail.bitmapInfo(.bgra8, .opaque) else { return nil }
        let (width, height) = Thumbnail.swapsAxes(orientation) ? (pixels.height, pixels.width) : (pixels.width, pixels.height)
        for space in recipe.keepsColor ? [pixels.colorSpace, TurboJPEG.sRGB] : [TurboJPEG.sRGB] {
            guard let made = pool.make(width: width, height: height, layout: .bgra8, alpha: .opaque, colorSpace: space) else {
                return nil
            }
            guard let context = CGContext(data: made.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: made.bytesPerRow, space: space, bitmapInfo: info) else { continue }
            memset(made.baseAddress, 0xFF, made.byteCount)
            context.interpolationQuality = .none
            Thumbnail.turn(context, by: orientation)
            for top in stride(from: 0, to: pixels.height, by: 16) {
                let rows = top..<min(top + 16, pixels.height)
                guard let image = Thumbnail.image(over: pixels, bitmapInfo: stored, rows: rows) else { return nil }
                context.draw(image, in: CGRect(x: 0, y: pixels.height - rows.upperBound, width: pixels.width, height: rows.count))
            }
            return made
        }
        return nil
    }

    // MARK: Metadata

    /// What the file at `url` says of itself that goes into its export: only what is named here. So nothing of the place is in it
    /// unless `all` asks for that, wherever a camera or a phone wrote it (GPS, XMP, maker notes, previews, gain maps), and
    /// nothing that is no longer true of the new pixels.
    private static func metadata(of url: URL, _ kept: ExportRecipe.Metadata) -> [CFString: Any] {
        guard kept != .none, let source = CGImageSourceCreateWithURL(url as CFURL, DecodeProbe.sourceOptions),
              let all = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                           DecodeProbe.sourceOptions) as? [CFString: Any] else { return [:] }
        var found: [CFString: Any] = [:]
        func take(_ dictionary: CFString, _ names: [CFString]?) {
            guard var values = all[dictionary] as? [CFString: Any] else { return }
            if let names { values = values.filter { names.contains($0.key) } }
            if !values.isEmpty { found[dictionary] = values }
        }
        take(kCGImagePropertyTIFFDictionary, tiff)
        // Apps fill the comment with anything.
        take(kCGImagePropertyExifDictionary, kept == .all ? exif + [kCGImagePropertyExifUserComment] : exif)
        take(kCGImagePropertyIPTCDictionary, kept == .all ? nil : iptc)
        if kept == .all { take(kCGImagePropertyGPSDictionary, nil) }
        return found
    }

    private static let tiff = [
        kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright,
        kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFImageDescription, kCGImagePropertyTIFFSoftware,
        kCGImagePropertyTIFFHostComputer,
    ]

    private static let exif = [
        kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal,
        kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifSubsecTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized,
        kCGImagePropertyExifSubsecTime, kCGImagePropertyExifOffsetTime,
        kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber, kCGImagePropertyExifExposureProgram,
        kCGImagePropertyExifExposureMode, kCGImagePropertyExifExposureBiasValue, kCGImagePropertyExifExposureIndex,
        kCGImagePropertyExifShutterSpeedValue, kCGImagePropertyExifApertureValue, kCGImagePropertyExifMaxApertureValue,
        kCGImagePropertyExifBrightnessValue, kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifISOSpeed,
        kCGImagePropertyExifSensitivityType, kCGImagePropertyExifStandardOutputSensitivity,
        kCGImagePropertyExifRecommendedExposureIndex, kCGImagePropertyExifMeteringMode, kCGImagePropertyExifLightSource,
        kCGImagePropertyExifFlash, kCGImagePropertyExifWhiteBalance, kCGImagePropertyExifFocalLength,
        kCGImagePropertyExifFocalLenIn35mmFilm, kCGImagePropertyExifDigitalZoomRatio, kCGImagePropertyExifSubjectDistance,
        kCGImagePropertyExifSubjectDistRange, kCGImagePropertyExifSceneCaptureType, kCGImagePropertyExifSceneType,
        kCGImagePropertyExifFileSource, kCGImagePropertyExifSensingMethod, kCGImagePropertyExifCustomRendered,
        kCGImagePropertyExifGainControl, kCGImagePropertyExifContrast, kCGImagePropertyExifSaturation,
        kCGImagePropertyExifSharpness, kCGImagePropertyExifLensSpecification, kCGImagePropertyExifLensMake,
        kCGImagePropertyExifLensModel, kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifBodySerialNumber,
        kCGImagePropertyExifCameraOwnerName,
    ]

    private static let iptc = [
        kCGImagePropertyIPTCByline, kCGImagePropertyIPTCBylineTitle, kCGImagePropertyIPTCCopyrightNotice,
        kCGImagePropertyIPTCRightsUsageTerms, kCGImagePropertyIPTCCredit, kCGImagePropertyIPTCSource,
        kCGImagePropertyIPTCObjectName, kCGImagePropertyIPTCHeadline, kCGImagePropertyIPTCCaptionAbstract,
        kCGImagePropertyIPTCKeywords,
    ]
}
