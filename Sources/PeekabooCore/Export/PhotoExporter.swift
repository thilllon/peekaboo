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

    /// The file that is read.
    public var source: URL { fromRAW ? file.pairedRAW ?? file.url : file.url }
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
            var properties = Self.metadata(of: photo.source, recipe.metadata)
            properties[kCGImageDestinationLossyCompressionQuality] = Double(recipe.quality) / 100
            let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
            if let destination { CGImageDestinationAddImage(destination, image, Self.ordered(properties)) }
            guard let destination, CGImageDestinationFinalize(destination) else {
                throw FileOperations.Failure("macOS cannot write it as \(recipe.format.rawValue.uppercased())")
            }
            return data as Data
        }
    }

    // MARK: Pixels

    /// The picture of `photo` at the size of the recipe (internal for tests).
    func image(for photo: ExportPhoto) throws -> CGImage {
        let decoded = try decode(photo), pixels = decoded.pixels
        let orientation = decoded.orientation.turned(by: photo.turn)
        // vImage scales opaque pixels of 8 or 16 bits, which most are. (A half float is one of 16 bits to `PixelLayout` alone.)
        let scales = pixels.alpha == .opaque && ![.bgr10a2, .rgba16f].contains(pixels.layout)
        let made = Self.reading(pixels) {
            scales ? shrunk(pixels, of: decoded).flatMap { drawn($0, orientation) }
                : drawn(pixels, orientation).flatMap { shrunk($0, of: decoded) }
        }
        guard let made, let info = Thumbnail.bitmapInfo(made.layout, made.alpha),
              let image = Thumbnail.image(over: made, bitmapInfo: info) else { throw DecodeError.outOfMemory }
        return image
    }

    /// What `read` makes of `pixels`: a surface that ImageIO decoded into is read on the CPU while it is locked.
    private static func reading<T>(_ pixels: PixelBuffer, _ read: () -> T) -> T {
        guard case .surface(let surface) = pixels.storage else { return read() }
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        return read()
    }

    /// `photo` with at least twice the pixels that it is to have, if it has them: from fewer, fine patterns get false rings. A RAW
    /// comes from the picture that the camera put into it, when that has as many as asked for; ImageIO makes it smaller cheaply
    /// only to less than half its size.
    private func decode(_ photo: ExportPhoto) throws -> DecodedImage {
        let url = photo.source, info = try decoder.probe(url)
        guard info.isCameraRAW else { return try decode(photo, url, info) }
        return try Self.notBlank { try decode(photo, url, info) }
    }

    /// `decode`, a second time when nothing came of the first: Apple's RAW decoder has given a black picture for a healthy file,
    /// and the right one a moment later. Throws when the second is blank too.
    static func notBlank(_ decode: () throws -> DecodedImage) throws -> DecodedImage {
        if let decoded = try? decode(), !reading(decoded.pixels, { decoded.pixels.isBlank }) { return decoded }
        let decoded = try decode()
        guard !reading(decoded.pixels, { decoded.pixels.isBlank }) else { throw DecodeError.unreadable("") }
        return decoded
    }

    private func decode(_ photo: ExportPhoto, _ url: URL, _ info: ImageInfo) throws -> DecodedImage {
        let long = max(info.pixelWidth, info.pixelHeight), size = min(recipe.size ?? long, long)
        // (`fromRAW` is true of any file with `[decode] embedded_jpeg` off.)
        if photo.fromRAW, info.isCameraRAW {
            return try decoder.decode(url, tier: .full, targetLongSide: 0, pool: pool, partial: nil, fromRAW: true)
        }
        let camera = info.isCameraRAW ? try decoder.cameraPicture(url) : 0
        if size == long, camera < size { return try decoder.decode(url, tier: .full, targetLongSide: 0, pool: pool, hdr: false) }
        return try decoder.reduced(url, longSide: (size..<4 * size).contains(camera) ? camera : 2 * size, pool: pool)
    }

    /// `pixels`, decoded from `photo`, with the long side of the recipe (Lanczos, on this thread alone: the other cores are the
    /// viewer's); themselves when they have no more.
    private func shrunk(_ pixels: PixelBuffer, of photo: DecodedImage) -> PixelBuffer? {
        let long = max(pixels.width, pixels.height)
        guard let size = recipe.size, size < long else { return pixels }
        var ratio = Double(min(pixels.width, pixels.height)) / Double(long)
        // The photo's own, where these are its sides made smaller, and rounded once already. (The picture in a RAW may have
        // another shape by some pixels.)
        let whole = Double(min(photo.fullWidth, photo.fullHeight)) / Double(max(photo.fullWidth, photo.fullHeight))
        if abs(whole - ratio) * Double(long) < 2 { ratio = whole }
        let other = max(1, Int((ratio * Double(size)).rounded())), isWide = pixels.width >= pixels.height
        guard let small = pool.make(width: isWide ? size : other, height: isWide ? other : size, layout: pixels.layout,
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
        // Of a Canon EOS R5 Mark II's CR3 ImageIO lists the ISO by the names of EXIF 2.3 alone, not by the old one, which other
        // programs look for.
        if var values = found[kCGImagePropertyExifDictionary] as? [CFString: Any],
           values[kCGImagePropertyExifISOSpeedRatings] == nil,
           let iso = (values[kCGImagePropertyExifRecommendedExposureIndex] ?? values[kCGImagePropertyExifISOSpeed]) as? Int,
           (1...65_535).contains(iso) {
            values[kCGImagePropertyExifISOSpeedRatings] = [iso]
            found[kCGImagePropertyExifDictionary] = values
        }
        take(kCGImagePropertyIPTCDictionary, kept == .all ? nil : iptc)
        // ImageIO writes a list of structures (the places created and shown, artworks) without any of them.
        if let values = found[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            found[kCGImagePropertyIPTCDictionary] = values.filter { !($0.value is [[CFString: Any]]) }
        }
        if kept == .all { take(kCGImagePropertyGPSDictionary, nil) }
        return found
    }

    /// `dictionary`, and those in it, in one order, which ImageIO writes them in: a Swift dictionary has another one in every
    /// process, and the bytes of the same export would be others after a launch (internal for tests).
    static func ordered(_ dictionary: [CFString: Any]) -> NSDictionary {
        let made = NSMutableDictionary()
        for (key, value) in dictionary.sorted(by: { ($0.key as String) < ($1.key as String) }) {
            made[key] = (value as? [CFString: Any]).map(ordered) ?? value
        }
        return made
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
